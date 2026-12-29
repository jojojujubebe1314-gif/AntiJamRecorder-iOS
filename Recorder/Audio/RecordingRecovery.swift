import Foundation

enum RecordingRecovery {
    struct Report: Sendable {
        var sessions: [RecordingSession] = []
        var warnings: [String] = []
    }

    static func scan(root: URL) throws -> Report {
        var report = Report()
        for directory in try RecordingSession.sessionDirectories(in: root) {
            do {
                let result = try inspect(directory: directory)
                if let session = result.sessions.first { report.sessions.append(session) }
                report.warnings.append(contentsOf: result.warnings)
            } catch {
                report.warnings.append(directory.lastPathComponent + " 恢复待重试：" + error.localizedDescription)
            }
        }
        return report
    }

    static func hasPendingPCM(for session: RecordingSession, allowingRecoveredOriginals: Bool = false) -> Bool {
        let directory = session.directory
        guard session.segments.allSatisfy({ (try? session.url(for: $0)) != nil }) else { return true }
        let published = Set(session.segments.map(\.fileName))
        let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: .skipsHiddenFiles
        )
        return files?.contains { file in
            let name = file.lastPathComponent
            guard !published.contains(name) else { return false }
            let originalIndex = PCMFile.index(of: name, suffix: ".wav.partial") ?? PCMFile.index(of: name, suffix: ".wav")
            let derivativeIndex = PCMFile.index(of: name, suffix: "-recovered.wav")
            guard originalIndex != nil || derivativeIndex != nil else { return false }
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  let size = values.fileSize, values.isRegularFile == true, values.isSymbolicLink != true else { return true }
            guard size > Int(PCMFile.headerSize) else { return false }
            guard allowingRecoveredOriginals, let originalIndex else { return true }

            let stem = PCMFile.stem(originalIndex)
            return !session.segments.contains { segment in
                guard segment.fileName == stem + ".wav" || segment.fileName == stem + "-recovered.wav" else { return false }
                return (try? matchesPublishedPCM(file, index: originalIndex, segment: segment, session: session)) == true
            }
        } ?? true
    }

    private static func matchesPublishedPCM(_ source: URL, index: Int, segment: RecordingSegment,
                                            session: RecordingSession) throws -> Bool {
        let destination = try session.url(for: segment)
        guard try PCMFile.inspectFinal(destination) == segment else { return false }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        guard size > PCMFile.headerSize else { return false }
        try input.seek(toOffset: 0)
        let header = try input.read(upToCount: Int(PCMFile.headerSize)) ?? Data()
        let formatFromHeader = try? PCMFormat.fromWAVHeader(header)
        let hint = PCMFile.url(in: session.directory, index: index, suffix: ".format.json")
        let formatFromHint = try? PCMFormat.loadHint(hint)
        guard let format = formatFromHeader ?? formatFromHint,
              formatFromHeader == nil || formatFromHint == nil || formatFromHeader == formatFromHint,
              Double(format.sampleRate) == segment.sampleRate, Int(format.channels) == segment.channels,
              segment.frames > 0 else { return false }

        let frameBytes = UInt64(format.bytesPerFrame)
        let payload = size - PCMFile.headerSize
        var remaining = payload - payload % frameBytes
        guard remaining / frameBytes == UInt64(segment.frames) else { return false }
        let output = try FileHandle(forReadingFrom: destination)
        defer { try? output.close() }
        try input.seek(toOffset: PCMFile.headerSize)
        try output.seek(toOffset: PCMFile.headerSize)
        while remaining > 0 {
            let count = Int(min(remaining, 256 * 1024))
            guard let original = try input.read(upToCount: count), !original.isEmpty,
                  let published = try output.read(upToCount: count), original == published else { return false }
            remaining -= UInt64(original.count)
        }
        return true
    }

    static func inspect(directory: URL) throws -> Report {
        var result = Report()
        let fileManager = FileManager.default
        guard let id = UUID(uuidString: directory.lastPathComponent) else { return result }
        let manifest = directory.appendingPathComponent("session.json")
        let existing = try? RecordingSession.load(from: directory)
        // A sealed receipt remains an immutable snapshot. Repair never rewrites its bound bytes.
        if fileManager.fileExists(atPath: directory.appendingPathComponent("evidence.json").path) {
            return result
        }
        if let existing, existing.state == "complete" || existing.state == "recovered",
           existing.segments.allSatisfy({ segment in
               guard let url = try? existing.url(for: segment) else { return false }
               return (try? PCMFile.inspectFinal(url)) == segment
           }) {
            return result
        }

        let files = try fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: .skipsHiddenFiles
        )
        var segments: [String: RecordingSegment] = [:]
        var sources: [(index: Int, url: URL)] = []
        var repairedSources = Set<String>()
        var framesTrimmed: [String] = []
        var sawFile = false
        for file in files {
            let name = file.lastPathComponent
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true && values.isSymbolicLink != true else { continue }
            if let index = PCMFile.index(of: name, suffix: ".wav") {
                sawFile = true
                if let segment = try? PCMFile.inspectFinal(file) { segments[name] = segment }
                else { sources.append((index, file)) }
            } else if let index = PCMFile.index(of: name, suffix: ".wav.partial") {
                sawFile = true
                if (values.fileSize ?? 0) > Int(PCMFile.headerSize) { sources.append((index, file)) }
            } else if PCMFile.index(of: name, suffix: "-recovered.wav") != nil {
                sawFile = true
                if let segment = try? PCMFile.inspectFinal(file) { segments[name] = segment }
            }
        }
        guard existing != nil || sawFile else { return result }

        for source in sources.sorted(by: { $0.url.lastPathComponent < $1.url.lastPathComponent }) {
            let original = PCMFile.url(in: directory, index: source.index, suffix: ".wav")
            let derivative = PCMFile.url(in: directory, index: source.index, suffix: "-recovered.wav")
            let hint = PCMFile.url(in: directory, index: source.index, suffix: ".format.json")
            do {
                // A duplicate staging name may survive external changes. Exact payload matching
                // keeps one playable segment and never removes the staging file.
                if source.url != original, segments[original.lastPathComponent] != nil,
                   (try? PCMFile.recover(source.url, destination: original, hint: hint)) != nil { continue }
                if source.url != original, segments[original.lastPathComponent] != nil {
                    result.warnings.append(source.url.lastPathComponent + " 与同段成品内容不同，可能重叠；两份原件均保留")
                }
                if let recovered = try PCMFile.recover(source.url, destination: derivative, hint: hint) {
                    segments[recovered.fileName] = recovered
                    repairedSources.insert(source.url.lastPathComponent)
                    if let size = try? source.url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        let trailing = Int64(size) - Int64(PCMFile.headerSize) -
                            recovered.frames * Int64(recovered.channels) * 2
                        if trailing > 0 {
                            framesTrimmed.append(source.url.lastPathComponent + " 留存 \(trailing) 个字节的不完整末帧")
                        }
                    }
                } else {
                    result.warnings.append(source.url.lastPathComponent + " 没有完整 PCM 帧，已留原件")
                }
            } catch {
                result.warnings.append(source.url.lastPathComponent + " 已留原件，恢复待重试：" + error.localizedDescription)
            }
        }
        let playableCount = segments.count
        for declared in existing?.segments ?? [] {
            let name = declared.fileName
            guard segments[name] == nil, !repairedSources.contains(name) else { continue }
            segments[name] = declared
            result.warnings.append("原会话回执中的分段 \(name) 缺失或无法读取，已保留原分段记录")
        }
        let sorted = segments.values.sorted { lhs, rhs in
            let left = PCMFile.index(of: lhs.fileName, suffix: ".wav") ??
                PCMFile.index(of: lhs.fileName, suffix: "-recovered.wav") ?? 0
            let right = PCMFile.index(of: rhs.fileName, suffix: ".wav") ??
                PCMFile.index(of: rhs.fileName, suffix: "-recovered.wav") ?? 0
            if left != right { return left < right }
            let leftRecovered = lhs.fileName.hasSuffix("-recovered.wav")
            let rightRecovered = rhs.fileName.hasSuffix("-recovered.wav")
            if leftRecovered != rightRecovered { return !leftRecovered }
            return lhs.fileName < rhs.fileName
        }
        let alreadyPartial = existing?.state == "partial"
        let hadPendingRecovery = existing?.events.contains(where: { $0.kind == "recovery_pending" }) == true
        if alreadyPartial, existing?.segments == sorted, sources.isEmpty, result.warnings.isEmpty, !hadPendingRecovery {
            return result
        }
        let recordedWarnings = Set((existing?.events ?? [])
            .filter { $0.kind == "recovery_warning" }.map(\.detail))
        let newWarnings = result.warnings.filter { !recordedWarnings.contains($0) }
        if alreadyPartial, existing?.segments == sorted, !result.warnings.isEmpty, newWarnings.isEmpty, hadPendingRecovery {
            return result
        }

        var session: RecordingSession
        if let existing {
            session = existing
        } else {
            if fileManager.fileExists(atPath: manifest.path) {
                // Copy and sync the original metadata before replacing a damaged manifest.
                let preserved = directory.appendingPathComponent("session-unreadable-" + UUID().uuidString + ".json")
                try fileManager.copyItem(at: manifest, to: preserved)
                let handle = try FileHandle(forUpdating: preserved)
                defer { try? handle.close() }
                try handle.synchronize()
            }
            let date = (try? directory.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            session = RecordingSession(id: id, startedAt: date, root: directory.deletingLastPathComponent())
            session.events.append(RecordingEvent(offset: 0, kind: "receipt_missing",
                                                 detail: "原会话回执不可用，开始时间取自目录信息"))
        }
        session.segments = sorted
        session.duration = sorted.reduce(0) { $0 + $1.duration }
        session.state = !sorted.isEmpty && result.warnings.isEmpty ? "recovered" : "partial"
        session.events.append(RecordingEvent(
            offset: session.duration,
            kind: result.warnings.isEmpty ? "recovered" : "recovery_pending",
            detail: "读取到 \(playableCount) 个可播放分段；已保留现有录制残件，缺失的音频无法从回执恢复"
        ))
        for warning in newWarnings {
            session.events.append(RecordingEvent(offset: session.duration, kind: "recovery_warning", detail: warning))
        }
        for note in framesTrimmed {
            session.events.append(RecordingEvent(offset: session.duration, kind: "tail_trimmed", detail: note))
        }
        try session.write()
        result.sessions.append(session)
        return result
    }
}
