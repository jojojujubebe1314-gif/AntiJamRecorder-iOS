import AVFoundation
import Foundation
import XCTest
@testable import AntiJamRecorder

final class SpeechPreviewTests: XCTestCase {
    func testFilterRemovesSteadyOffsetAndPassesMidbandSignal() {
        var constantFilter = SpeechBandFilter(sampleRate: 48_000)
        var constantResult: Float = 0
        for _ in 0..<4_800 { constantResult = constantFilter.process(0.6) }
        XCTAssertLessThan(abs(constantResult), 0.001)

        var speechFilter = SpeechBandFilter(sampleRate: 48_000)
        var peak: Float = 0
        for frame in 0..<4_800 {
            let signal = Float(sin(2 * Double.pi * 1_000 * Double(frame) / 48_000)) * 0.5
            let result = speechFilter.process(signal)
            if frame > 480 { peak = max(peak, abs(result)) }
        }
        XCTAssertGreaterThan(peak, 0.35)
        XCTAssertLessThan(peak, 0.5)
    }

    func testPreviewPreservesFrameCountAndSourceBytes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Source.wav")
        let frameCount: AVAudioFrameCount = 8_193
        try makeSource(source, frameCount: frameCount)
        let sourceBytes = try Data(contentsOf: source)

        let preview = try await SpeechPreview.render(source) { _ in }
        defer { try? SpeechPreview.discard(preview) }
        let audio = try AVAudioFile(forReading: preview.url)
        XCTAssertEqual(audio.length, AVAudioFramePosition(frameCount))
        XCTAssertEqual(audio.fileFormat.channelCount, 2)
        XCTAssertEqual(audio.fileFormat.sampleRate, 48_000)
        XCTAssertNotEqual(try Data(contentsOf: preview.url), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: source), sourceBytes)

        try SpeechPreview.discard(preview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: preview.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    private func makeSource(_ url: URL, frameCount: AVAudioFrameCount) throws {
        let sampleRate = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let source = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let samples = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(frameCount) {
            samples[0][frame] = 0.3 + 0.25 * Float(sin(2 * Double.pi * 1_000 * Double(frame) / sampleRate))
            samples[1][frame] = 0.2 * Float(cos(2 * Double.pi * 900 * Double(frame) / sampleRate))
        }
        try source.write(from: buffer)
    }
}
