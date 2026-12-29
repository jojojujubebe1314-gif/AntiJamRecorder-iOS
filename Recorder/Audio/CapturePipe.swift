import AVFoundation
import Foundation

// The tap copies borrowed samples before returning. A bounded queue moves synchronization off
// the tap callback. The lock only gates enqueuing and never covers disk I/O.
final class CapturePipe: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private let slots = DispatchSemaphore(value: 12)
    private let queue: DispatchQueue
    private let run: RecordingHandle
    private let format: PCMFormat
    private let onProgress: (Float, TimeInterval) -> Void
    private let onFailure: (Error) -> Void
    private var accepting = true
    private var latestInput = ProcessInfo.processInfo.systemUptime
    private var expectedSampleTime: AVAudioFramePosition?
    private var updatedAt: TimeInterval = 0

    init(queue: DispatchQueue, run: RecordingHandle, format: PCMFormat,
         onProgress: @escaping (Float, TimeInterval) -> Void, onFailure: @escaping (Error) -> Void) {
        self.queue = queue
        self.run = run
        self.format = format
        self.onProgress = onProgress
        self.onFailure = onFailure
    }

    var idleFor: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return ProcessInfo.processInfo.systemUptime - latestInput
    }

    func close() {
        lock.lock()
        accepting = false
        lock.unlock()
    }

    func receive(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, buffer.frameLength > 0 else { return }
        guard slots.wait(timeout: .now()) == .success else {
            accepting = false
            queue.async { self.reportFailure(PCMFileError.backlog) }
            return
        }
        guard let (pcm, level) = Self.encode(buffer, as: format) else {
            slots.signal()
            accepting = false
            queue.async { self.reportFailure(PCMFileError.format) }
            return
        }
        let previous = expectedSampleTime
        if time.isSampleTimeValid {
            if let previous, time.sampleTime < previous {
                slots.signal()
                accepting = false
                queue.async { self.reportFailure(PCMFileError.sampleClock) }
                return
            }
            expectedSampleTime = time.sampleTime + AVAudioFramePosition(buffer.frameLength)
        } else {
            expectedSampleTime = nil
        }
        // A forward discontinuity is reported without inserting fabricated samples.
        let gap = time.isSampleTimeValid && previous.map { $0 != time.sampleTime } == true
        latestInput = ProcessInfo.processInfo.systemUptime
        queue.async {
            defer { self.slots.signal() }
            do {
                let elapsed = try self.run.withRun { run -> TimeInterval? in
                    guard run.failure == nil else { return nil }
                    try run.append(pcm, format: self.format, precededByGap: gap)
                    return run.elapsed
                }
                guard let elapsed else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.updatedAt >= 0.075 {
                    self.updatedAt = now
                    self.onProgress(level, elapsed)
                }
            } catch {
                self.close()
                self.reportFailure(error)
            }
        }
    }

    private func reportFailure(_ error: Error) {
        let failed = run.withRun { run in
            guard run.failure == nil else { return false }
            run.failCapture(error)
            return true
        }
        if failed { onFailure(error) }
    }

    private static func encode(_ buffer: AVAudioPCMBuffer, as format: PCMFormat) -> (Data, Float)? {
        let frames = Int(buffer.frameLength)
        let channels = Int(format.channels)
        let byteCount = frames * format.bytesPerFrame
        let stride = Int(buffer.stride)
        guard Int(buffer.format.channelCount) == channels,
              abs(buffer.format.sampleRate - Double(format.sampleRate)) < 0.001,
              byteCount > 0, byteCount <= 1024 * 1024, stride > 0 else { return nil }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let samples = buffer.floatChannelData else { return nil }
            return interleave(samples, frames: frames, channels: channels, stride: stride,
                              isInterleaved: buffer.format.isInterleaved) { sample in
                guard sample.isFinite else { return 0 }
                let bounded = max(-1, min(1, sample))
                return Int16(clamping: Int((bounded * 32768).rounded()))
            }
        case .pcmFormatInt16:
            guard let samples = buffer.int16ChannelData else { return nil }
            return interleave(samples, frames: frames, channels: channels, stride: stride,
                              isInterleaved: buffer.format.isInterleaved) { $0 }
        case .pcmFormatInt32:
            guard let samples = buffer.int32ChannelData else { return nil }
            return interleave(samples, frames: frames, channels: channels, stride: stride,
                              isInterleaved: buffer.format.isInterleaved) { Int16($0 >> 16) }
        default: return nil
        }
    }

    private static func interleave<Sample>(
        _ samples: UnsafePointer<UnsafeMutablePointer<Sample>>, frames: Int, channels: Int,
        stride: Int, isInterleaved: Bool, pcm16: (Sample) -> Int16
    ) -> (Data, Float) {
        var audio = Data(count: frames * channels * MemoryLayout<Int16>.size)
        var peak = 0
        audio.withUnsafeMutableBytes { storage in
            let destination = storage.bindMemory(to: Int16.self)
            for frame in 0..<frames {
                for channel in 0..<channels {
                    let plane = isInterleaved ? 0 : channel
                    let index = frame * stride + (isInterleaved ? channel : 0)
                    let sample = pcm16(samples[plane][index])
                    destination[frame * channels + channel] = sample.littleEndian
                    peak = max(peak, abs(Int(sample)))
                }
            }
        }
        return (audio, Float(peak) / 32768)
    }
}
