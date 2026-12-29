import AVFoundation
import Foundation

enum SpeechPreview {
    struct Output: Sendable {
        fileprivate let directory: URL
        let url: URL
    }

    static func render(
        _ source: URL,
        progress: @Sendable (Double) async -> Void
    ) async throws -> Output {
        try Task.checkCancellation()
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = input.processingFormat
        let frameCount = input.length
        let channels = Int(format.channelCount)
        guard frameCount > 0, (8_000...192_000).contains(format.sampleRate), (1...8).contains(channels) else {
            throw PreviewError.unsupportedFormat
        }
        let (bytes, overflow) = frameCount.multipliedReportingOverflow(by: Int64(channels * 2))
        let reserve: Int64 = 32 * 1024 * 1024
        guard !overflow, bytes <= Int64(UInt32.max) - 4096 else { throw PreviewError.tooLarge }

        let fileManager = FileManager.default
        let temporary = fileManager.temporaryDirectory
        let capacity = try temporary.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        guard let capacity, Int64(capacity) >= bytes + reserve else {
            throw PreviewError.insufficientSpace
        }

        let directory = temporary.appendingPathComponent("SpeechPreview-\(UUID().uuidString)", isDirectory: true)
        let output = Output(directory: directory, url: directory.appendingPathComponent("SpeechPreview.wav"))
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])
        do {
            try await render(input: input, output: output.url, frameCount: frameCount, progress: progress)
            try Task.checkCancellation()
            let check = try AVAudioFile(forReading: output.url)
            guard check.length == frameCount, check.fileFormat.sampleRate == format.sampleRate,
                  check.fileFormat.channelCount == format.channelCount else {
                throw PreviewError.incompleteOutput
            }
            return output
        } catch {
            try? discard(output)
            throw error
        }
    }

    static func discard(_ output: Output) throws {
        let fileManager = FileManager.default
        let parent = output.directory.deletingLastPathComponent().standardizedFileURL
        let temporary = fileManager.temporaryDirectory.standardizedFileURL
        let name = output.directory.lastPathComponent
        let prefix = "SpeechPreview-"
        guard parent.path == temporary.path, name.hasPrefix(prefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              output.url == output.directory.appendingPathComponent("SpeechPreview.wav") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let entries: [URL]
        do {
            let values = try output.directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            entries = try fileManager.contentsOfDirectory(at: output.directory, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return
        }
        if entries.contains(where: { $0.lastPathComponent == output.url.lastPathComponent }) {
            try fileManager.removeItem(at: output.url)
        }
        if entries.allSatisfy({ $0.lastPathComponent == output.url.lastPathComponent }) {
            try fileManager.removeItem(at: output.directory)
        }
    }

    private static func render(
        input: AVAudioFile,
        output url: URL,
        frameCount: AVAudioFramePosition,
        progress: @Sendable (Double) async -> Void
    ) async throws {
        let format = input.processingFormat
        let channelCount = Int(format.channelCount)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: channelCount,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let block: AVAudioFrameCount = 4096
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block) else {
            throw PreviewError.unsupportedFormat
        }
        var filters = Array(repeating: SpeechBandFilter(sampleRate: format.sampleRate), count: channelCount)
        var written: AVAudioFramePosition = 0
        var previousPercent = 0
        while written < frameCount {
            try Task.checkCancellation()
            let nextSize = AVAudioFrameCount(min(AVAudioFramePosition(block), frameCount - written))
            try input.read(into: buffer, frameCount: nextSize)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                throw PreviewError.incompleteOutput
            }
            for channel in filters.indices {
                var filter = filters[channel]
                let samples = channels[channel]
                for frame in 0..<Int(buffer.frameLength) {
                    samples[frame] = filter.process(samples[frame])
                }
                filters[channel] = filter
            }
            try output.write(from: buffer)
            written += AVAudioFramePosition(buffer.frameLength)
            let fraction = Double(written) / Double(frameCount)
            let percent = Int(fraction * 100)
            if percent > previousPercent {
                previousPercent = percent
                await progress(fraction)
            }
        }
    }

    private enum PreviewError: LocalizedError {
        case unsupportedFormat, tooLarge, insufficientSpace, incompleteOutput

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat: return "此音频分段的格式无法用于人声试听。"
            case .tooLarge: return "此分段超出临时 WAV 的文件大小限制。"
            case .insufficientSpace: return "设备没有足够的可用存储空间来准备试听。"
            case .incompleteOutput: return "试听文件的音频长度校验失败。"
            }
        }
    }
}

struct SpeechBandFilter {
    private let highCoefficient: Float
    private let lowCoefficient: Float
    private var previousInput: Float = 0
    private var highState: Float = 0
    private var lowState: Float = 0

    init(sampleRate: Double) {
        highCoefficient = Float(exp(-2 * Double.pi * 120 / sampleRate))
        let ceiling = min(6_500, sampleRate * 0.42)
        lowCoefficient = Float(-expm1(-2 * Double.pi * ceiling / sampleRate))
    }

    mutating func process(_ sample: Float) -> Float {
        let input = sample.isFinite ? min(max(sample, -1), 1) : 0
        highState = highCoefficient * (highState + input - previousInput)
        previousInput = input
        lowState += lowCoefficient * (highState - lowState)
        let value = lowState * 0.84
        return min(max(value, -0.98), 0.98)
    }
}
