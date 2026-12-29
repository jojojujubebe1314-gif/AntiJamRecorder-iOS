import Foundation
import os

struct RecordingHandle: Sendable {
    let id: UUID
    private let storage: OSAllocatedUnfairLock<RecordingRun>

    init(root: URL, requested: Date) throws {
        let run = try RecordingRun(root: root, requested: requested)
        id = run.session.id
        storage = OSAllocatedUnfairLock(uncheckedState: run)
    }

    // The disk queue orders operations. Keep access to the mutable run within the lock.
    func withRun<Result: Sendable>(_ work: @Sendable (RecordingRun) throws -> Result) rethrows -> Result {
        try storage.withLock { try work($0) }
    }
}

// Accessed only by the recorder's serial storage queue.
final class RecordingRun {
    private(set) var session: RecordingSession
    private(set) var failure: String?
    private var interrupted = false
    private var writer: PCMFile?
    private var nextIndex = 1
    private var lastSync: TimeInterval = 0
    private var lastSpaceCheck: TimeInterval = 0
    private var firstAudioSaved = false
    private var finalReceipt: RecordingSession?
    private let segmentByteLimit: Int64

    init(root: URL, requested: Date, segmentByteLimit: Int64 = PCMFile.byteLimit) throws {
        self.session = RecordingSession(startedAt: requested, root: root)
        self.segmentByteLimit = segmentByteLimit
        try RecordingSession.createDirectory(root)
        try Self.checkSpace(in: root)
        event("start_requested", "请求开始录音", at: requested)
        try session.write()
    }

    var elapsed: TimeInterval {
        guard let writer else { return session.duration }
        return session.duration + Double(writer.bytes / Int64(writer.format.bytesPerFrame)) /
            Double(writer.format.sampleRate)
    }

    @discardableResult
    func addEvent(_ kind: String, _ detail: String, at date: Date = Date()) -> String? {
        event(kind, detail, at: date)
        return persist()
    }

    @discardableResult
    func beginSegment(_ detail: String, at date: Date) -> String? {
        session.state = "recording"
        return addEvent("capture_started", detail, at: date)
    }

    func append(_ pcm: Data, format: PCMFormat, precededByGap: Bool = false) throws {
        guard failure == nil else { return }
        let frameBytes = Int64(format.bytesPerFrame)
        let limit = min(segmentByteLimit, Int64(PCMFile.maximumPayload)) / frameBytes * frameBytes
        guard limit >= frameBytes, pcm.count.isMultiple(of: Int(frameBytes)) else { throw PCMFileError.format }
        if precededByGap {
            interrupted = true
            event("input_gap", "系统麦克风采样时钟出现不连续，音轨只包含实际收到的采样")
        }
        var offset = pcm.startIndex
        while offset < pcm.endIndex {
            if writer == nil {
                writer = try PCMFile(directory: session.directory, index: nextIndex, format: format)
                nextIndex += 1
                lastSync = 0
            }
            guard let current = writer, current.format == format else { throw PCMFileError.format }
            let writable = Int(min(Int64(pcm.endIndex - offset), limit - current.bytes))
            try current.append(pcm.subdata(in: offset..<(offset + writable)))
            offset += writable
            let now = ProcessInfo.processInfo.systemUptime
            let syncInterval: TimeInterval = elapsed < 5 ? 0.5 : 1
            if lastSync == 0 || now - lastSync >= syncInterval {
                try current.checkpoint()
                lastSync = now
                if !firstAudioSaved {
                    firstAudioSaved = true
                    event("first_audio_saved", "首批音频已写入并同步")
                    try session.write()
                }
            }
            if current.bytes == limit {
                try closeWriter()
                event("segment_saved", "达到单段大小上限，继续写入下一段")
                try session.write()
            }
            if now - lastSpaceCheck >= 2 {
                lastSpaceCheck = now
                try Self.checkSpace(in: session.directory)
            }
        }
        if precededByGap { try session.write() }
    }

    // The file may contain a partially successful write. Recover using its complete physical frames.
    func failCapture(_ error: Error) {
        guard failure == nil else { return }
        failure = error.localizedDescription
        let source = error as? PCMFileError
        if source != .noSpace && source != .backlog && source != .format && source != .sampleClock {
            writer = nil
        }
        let kind: String
        switch source {
        case .noSpace: kind = "storage_low"
        case .sampleClock, .format: kind = "input_gap"
        default: kind = "write_failed"
        }
        event(kind, error.localizedDescription)
        _ = persist()
    }

    @discardableResult
    func pause(state: String, kind: String, detail: String, at date: Date, gap: Bool) -> String? {
        event(kind, detail, at: date)
        interrupted = interrupted || gap
        finishWriter()
        session.state = state
        return persist()
    }

    func stop(requested: Date?, captureEnded: Date, failureMessage: String?) -> RecordingSession {
        if let finalReceipt { return finalReceipt }
        if let requested {
            event("stop_requested", "用户请求停止录音", at: requested)
            _ = persist()
        }
        if let failureMessage, failure == nil {
            failure = failureMessage
            event("input_gap", failureMessage, at: captureEnded)
        }
        event("capture_stopped", "停止接收麦克风采样", at: captureEnded)
        finishWriter()
        session.endedAt = captureEnded
        let fullySaved = requested != nil && failure == nil && !interrupted && !session.segments.isEmpty
        session.state = fullySaved ? "complete" : "partial"
        let detail: String
        if session.segments.isEmpty {
            detail = "没有已确认可播放的音轨；若有残件，保留供恢复"
        } else if let failure {
            detail = "保留可播放部分；" + failure
        } else {
            detail = interrupted ? "已保存到文件的采样；中断期间存在空档" : "已确认音轨长度与完整 WAV 帧"
        }
        event("saved", detail)
        if let problem = persist() {
            session.state = "partial"
            event("write_failed", problem)
        }
        finalReceipt = session
        return session
    }

    private func event(_ kind: String, _ detail: String, at date: Date = Date()) {
        session.events.append(RecordingEvent(time: date, offset: elapsed, kind: kind, detail: detail))
    }

    private func closeWriter() throws {
        guard let closing = writer else { return }
        writer = nil
        if let segment = try closing.finish() {
            session.segments.append(segment)
            session.duration += segment.duration
        }
    }

    private func finishWriter() {
        do {
            try closeWriter()
        } catch {
            failure = error.localizedDescription
            event("write_failed", error.localizedDescription)
        }
    }

    private func persist() -> String? {
        do {
            try session.write()
            return nil
        } catch {
            let problem = "会话回执写入失败：" + error.localizedDescription
            if failure == nil { failure = problem }
            return problem
        }
    }

    private static func checkSpace(in directory: URL) throws {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        if let free = attributes?[.systemFreeSize] as? NSNumber, free.int64Value < 16 * 1024 * 1024 {
            throw PCMFileError.noSpace
        }
    }
}
