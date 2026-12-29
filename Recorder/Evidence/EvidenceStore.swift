import CryptoKit
import Foundation

struct VerificationResult: Sendable {
    let isValid: Bool
    let summary: String
    let details: [String]
    let manifestSHA256: String?
}

enum EvidenceStore {
    enum SealMode: String, Codable {
        case finalization
        case deferred
    }

    private static let sessionName = "session.json"
    private static let manifestName = "evidence.json"
    private static let instructionsName = "怎样核验.txt"
    private static let exportPrefix = "清音录音存证-"
    private static let maxMetadataBytes = 16 * 1024 * 1024
    private static let chunkSize = 1024 * 1024
    private static let finalStates = ["complete", "partial", "recovered"]
    private static let clockDescription = "本地存证使用设备时钟，未取得第三方可信时间戳。"

    private struct FileDigest: Codable, Equatable {
        let byteCount: Int64
        let sha256: String
    }

    private struct Entry: Codable {
        let fileName: String
        let digest: FileDigest?
    }

    private struct Manifest: Codable {
        let version: Int
        let recordingID: UUID
        let sealedAtUTC: String
        let timeSource: String
        let recordingState: String
        let sealMode: SealMode?
        let files: [Entry]
    }

    private struct ReviewedFiles {
        let manifest: Manifest?
        let bytes: Data?
        let result: VerificationResult
    }

    private struct EvidenceError: LocalizedError {
        let errorDescription: String?

        init(_ message: String) {
            errorDescription = message
        }
    }

    /// Binds only finalized files already written by the recording engine.
    static func seal(_ session: RecordingSession, mode: SealMode = .finalization) throws {
        let directory = session.directory
        let manifestURL = directory.appendingPathComponent(manifestName)
        if try isRegularFile(manifestURL) { return }

        let rawSession = try readMetadata(directory.appendingPathComponent(sessionName))
        let saved = try decodeSession(rawSession)
        guard saved.id == session.id, saved.state == session.state, finalStates.contains(saved.state) else {
            throw EvidenceError("只可为已保存的录音创建本地存证。")
        }
        if mode == .deferred {
            guard saved.segments == session.segments, canCreateDeferredSeal(session) else {
                throw EvidenceError("分段缺失或还有录制残件待恢复，暂时无法补做本地存证。")
            }
        }

        let names = try fileNames(saved)
        var entries = [Entry(fileName: sessionName, digest: digest(rawSession))]
        for name in names.dropFirst() {
            let url = directory.appendingPathComponent(name)
            let fileDigest: FileDigest?
            if try isRegularFile(url) {
                fileDigest = try digestFile(url)
            } else if mode == .deferred {
                throw EvidenceError("补做期间音频分段缺失：\(name)")
            } else {
                fileDigest = nil
            }
            entries.append(Entry(fileName: name, digest: fileDigest))
        }

        let manifest = Manifest(
            version: 1,
            recordingID: saved.id,
            sealedAtUTC: ISO8601DateFormatter.withMilliseconds.string(from: Date()),
            timeSource: "device-clock-only",
            recordingState: saved.state,
            sealMode: mode,
            files: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(manifest)
        guard bytes.count <= maxMetadataBytes else {
            throw EvidenceError("存证记录超过可核验大小。")
        }
        try publish(bytes, at: manifestURL)
    }

    static func isDeferredSealCandidate(_ session: RecordingSession) -> Bool {
        let manifestURL = session.directory.appendingPathComponent(manifestName)
        // An unreadable or damaged record still belongs to the recording's evidence history.
        return (try? isRegularFile(manifestURL)) == false
            && finalStates.contains(session.state)
            && (session.endedAt != nil || session.state == "recovered")
            && !session.segments.isEmpty
            && !(session.state == "partial" && session.events.contains { $0.kind == "recovery_pending" })
    }

    private static func canCreateDeferredSeal(_ session: RecordingSession) -> Bool {
        guard isDeferredSealCandidate(session),
              !RecordingRecovery.hasPendingPCM(for: session, allowingRecoveredOriginals: session.state == "recovered") else {
            return false
        }
        return session.segments.allSatisfy { segment in
            guard let url = try? session.url(for: segment),
                  let observed = try? PCMFile.inspectFinal(url) else { return false }
            return observed == segment
        }
    }

    static func verify(_ session: RecordingSession) throws -> VerificationResult {
        try review(session).result
    }

    /// Shares a snapshot of the files matching the original manifest. Staging never modifies them.
    static func export(_ session: RecordingSession) throws -> URL {
        let reviewed = try review(session)
        guard reviewed.result.isValid, let manifest = reviewed.manifest, let bytes = reviewed.bytes else {
            let summary = ([reviewed.result.summary] + reviewed.result.details).joined(separator: "\n")
            throw EvidenceError(summary)
        }

        let manager = FileManager.default
        let token = UUID().uuidString
        let staging = manager.temporaryDirectory.appendingPathComponent("EvidenceStage-\(token)", isDirectory: true)
        let destination = manager.temporaryDirectory.appendingPathComponent("\(exportPrefix)\(token).zip")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }

        for file in manifest.files {
            let source = session.directory.appendingPathComponent(file.fileName)
            let staged = staging.appendingPathComponent(file.fileName)
            try manager.copyItem(at: source, to: staged)
            guard let expected = file.digest, try digestFile(staged) == expected else {
                throw EvidenceError("导出期间文件无法复核：\(file.fileName)")
            }
        }
        try bytes.write(to: staging.appendingPathComponent(manifestName))
        try instructions(manifest, manifestHash: digest(bytes).sha256)
            .write(to: staging.appendingPathComponent(instructionsName), atomically: false, encoding: .utf8)

        try makeZip(from: staging, at: destination)
        return destination
    }

    static func discardExport(_ url: URL) throws {
        let manager = FileManager.default
        let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
        let root = manager.temporaryDirectory.resolvingSymlinksInPath()
        let stem = url.deletingPathExtension().lastPathComponent
        guard url.isFileURL, parent.path == root.path, url.pathExtension == "zip",
              stem.hasPrefix(exportPrefix), UUID(uuidString: String(stem.dropFirst(exportPrefix.count))) != nil,
              try isRegularFile(url) else { return }
        try manager.removeItem(at: url)
    }

    private static func review(_ session: RecordingSession) throws -> ReviewedFiles {
        let directory = session.directory
        let manifestURL = directory.appendingPathComponent(manifestName)
        guard try isRegularFile(manifestURL) else {
            return failure("没有本地存证记录", details: ["可直接播放已有音频。"])
        }
        let bytes = try readMetadata(manifestURL)
        let sha256 = digest(bytes).sha256
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes),
              manifest.version == 1, manifest.timeSource == "device-clock-only",
              manifest.sealedAtUTC.hasSuffix("Z"),
              ISO8601DateFormatter.withMilliseconds.date(from: manifest.sealedAtUTC) != nil,
              manifest.recordingID == session.id, finalStates.contains(manifest.recordingState),
              isValidFileList(manifest.files) else {
            return failure("存证记录格式无效或无法识别", sha256: sha256)
        }

        var problems = [String]()
        var stateDetails = [clockDescription]
        if manifest.recordingState == "partial" {
            stateDetails.append("原始会话标记为部分保存，请结合会话事件判断录音范围。")
        }
        if manifest.recordingState == "recovered" {
            stateDetails.append("这份存证在恢复后生成，记录的是当时可恢复的文件。")
        }
        if let timing = sealTiming(manifest) {
            stateDetails.append(timing)
        }
        if manifest.files.count == 1 {
            problems.append("会话没有可核验的音频分段。")
        }

        for file in manifest.files {
            let url = directory.appendingPathComponent(file.fileName)
            guard let expected = file.digest else {
                problems.append("创建存证时文件已缺失：\(file.fileName)")
                continue
            }
            do {
                guard try isRegularFile(url) else {
                    problems.append("文件缺失：\(file.fileName)")
                    continue
                }
                if file.fileName == sessionName {
                    let raw = try readMetadata(url)
                    guard digest(raw) == expected else {
                        problems.append("文件内容已变化：\(file.fileName)")
                        continue
                    }
                    let saved = try decodeSession(raw)
                    let savedFileNames = try fileNames(saved)
                    if saved.id != manifest.recordingID || saved.state != manifest.recordingState
                        || savedFileNames != manifest.files.map(\.fileName) {
                        problems.append("存证中的会话信息或分段清单不一致。")
                    }
                } else if try digestFile(url) != expected {
                    problems.append("文件内容已变化：\(file.fileName)")
                }
            } catch {
                problems.append("文件无法读取或核验：\(file.fileName)")
            }
        }

        let result = VerificationResult(
            isValid: problems.isEmpty,
            summary: problems.isEmpty ? "会话记录和分段文件与本地存证一致" : "本地存证核对未通过",
            details: problems + stateDetails,
            manifestSHA256: sha256
        )
        return ReviewedFiles(manifest: manifest, bytes: bytes, result: result)
    }

    private static func failure(_ summary: String, details: [String] = [], sha256: String? = nil) -> ReviewedFiles {
        let result = VerificationResult(
            isValid: false, summary: summary, details: details + [clockDescription], manifestSHA256: sha256
        )
        return ReviewedFiles(manifest: nil, bytes: nil, result: result)
    }

    private static func fileNames(_ session: RecordingSession) throws -> [String] {
        let names = [sessionName] + session.segments.map(\.fileName)
        guard names.dropFirst().allSatisfy({ isSafeFileName($0) }),
              Set(names.map(normalizedName)).count == names.count else {
            throw EvidenceError("会话分段文件名无效或重复。")
        }
        return names
    }

    private static func isValidFileList(_ entries: [Entry]) -> Bool {
        let names = entries.map(\.fileName)
        guard names.first == sessionName, entries.first?.digest != nil,
              names.dropFirst().allSatisfy({ isSafeFileName($0) }),
              Set(names.map(normalizedName)).count == names.count else { return false }
        return entries.allSatisfy { entry in
            guard let digest = entry.digest else { return true }
            return digest.byteCount >= 0 && digest.sha256.utf8.count == 64
                && digest.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    private static func isSafeFileName(_ name: String) -> Bool {
        let reserved = [sessionName, manifestName, instructionsName].map(normalizedName)
        return !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".")
            && name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
            && !reserved.contains(normalizedName(name))
    }

    private static func normalizedName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func decodeSession(_ bytes: Data) throws -> RecordingSession {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(RecordingSession.self, from: bytes)
    }

    private static func isRegularFile(_ url: URL) throws -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw EvidenceError("不是可核验的普通文件：\(url.lastPathComponent)")
            }
            return true
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
            return false
        }
    }

    private static func readMetadata(_ url: URL) throws -> Data {
        guard try isRegularFile(url) else {
            throw EvidenceError("文件缺失：\(url.lastPathComponent)")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var result = Data()
        while let block = try file.read(upToCount: chunkSize), !block.isEmpty {
            guard result.count <= maxMetadataBytes - block.count else {
                throw EvidenceError("文件超过可核验大小：\(url.lastPathComponent)")
            }
            result.append(block)
        }
        return result
    }

    private static func digest(_ bytes: Data) -> FileDigest {
        FileDigest(byteCount: Int64(bytes.count), sha256: hex(SHA256.hash(data: bytes)))
    }

    private static func digestFile(_ url: URL) throws -> FileDigest {
        guard try isRegularFile(url) else {
            throw EvidenceError("文件缺失：\(url.lastPathComponent)")
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var count: Int64 = 0
        while let block = try file.read(upToCount: chunkSize), !block.isEmpty {
            hash.update(data: block)
            count += Int64(block.count)
        }
        return FileDigest(byteCount: count, sha256: hex(hash.finalize()))
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", Int($0)) }.joined()
    }

    private static func publish(_ bytes: Data, at url: URL) throws {
        let manager = FileManager.default
        let pending = url.deletingLastPathComponent().appendingPathComponent(".evidence-\(UUID().uuidString).tmp")
        try bytes.write(to: pending, options: .withoutOverwriting)
        defer { try? manager.removeItem(at: pending) }
        let handle = try FileHandle(forWritingTo: pending)
        defer { try? handle.close() }
        try handle.synchronize()
        do {
            // A hard link publishes the complete file in the same directory without overwriting history.
            try manager.linkItem(at: pending, to: url)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            if try isRegularFile(url) { return }
            throw error
        }
    }

    private static func makeZip(from source: URL, at destination: URL) throws {
        // Foundation uses this option to create a local ZIP snapshot of the staging directory.
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: source, options: .forUploading, error: &coordinationError) { archive in
            do {
                try FileManager.default.copyItem(at: archive, to: destination)
            } catch {
                copyError = error
            }
        }
        let exportError: Error? = coordinationError
        if let error = exportError ?? copyError {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        guard try isRegularFile(destination) else {
            throw EvidenceError("系统未生成可分享的存证包。")
        }
    }

    private static func instructions(_ manifest: Manifest, manifestHash: String) -> String {
        let timing = sealTiming(manifest).map { $0 + "\n" } ?? ""
        return """
        清音录音本地存证核验

        会话编号：\(manifest.recordingID.uuidString)
        保存状态：\(manifest.recordingState)
        建立存证的设备时间（UTC）：\(manifest.sealedAtUTC)
        evidence.json 的 SHA-256：\(manifestHash)

        evidence.json 记录 session.json 和各音频分段的字节数与 SHA-256。
        session.json 保存应用落盘的会话、分段参数和事件原始数据。
        电脑上可用项目提供的工具核验：python verify_export.py "存证包.zip"
        也可解压后用 Windows 的 certutil -hashfile 文件路径 SHA256、macOS 的 shasum -a 256 文件路径
        或 Linux 的 sha256sum 文件路径逐项比对 evidence.json。

        文件与清单一致表示当前字节和已记录摘要相符。\(clockDescription)
        \(timing)如有从其他可信渠道保留的清单摘要，可同时比对以确认清单自身未被替换。
        partial 表示会话只保存了部分内容，recovered 表示存证是在恢复后生成。
        录制经过、参与者身份和音频范围需要结合会话事件及其他来源判断。
        """
    }

    private static func sealTiming(_ manifest: Manifest) -> String? {
        switch manifest.sealMode {
        case .deferred:
            return "缺少录音保存时的本地存证。这份清单于 \(manifest.sealedAtUTC)（设备 UTC）补做，只能从补做时核对文件。"
        case .finalization:
            return nil
        case nil:
            return "这份早期清单未记录建立阶段。"
        }
    }
}

private extension ISO8601DateFormatter {
    static var withMilliseconds: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}
