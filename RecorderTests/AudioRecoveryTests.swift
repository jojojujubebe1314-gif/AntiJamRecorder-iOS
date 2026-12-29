import AVFoundation
import Foundation
import XCTest
@testable import AntiJamRecorder

final class AudioRecoveryTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("AudioTests-" + UUID().uuidString)
        try RecordingSession.createDirectory(root)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testWAVRotationRetainsEverySampleAndRepeatedStopKeepsOneReceipt() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let run = try RecordingRun(root: root, requested: now, segmentByteLimit: 8)
        let format = try PCMFormat(sampleRate: 48_000, channels: 1)
        let pcm = Data((0..<22).map(UInt8.init))
        XCTAssertNil(run.beginSegment("内置输入", at: now))
        try run.append(pcm, format: format)
        let receipt = run.stop(requested: now, captureEnded: now, failureMessage: nil)
        let repeated = run.stop(requested: now, captureEnded: now, failureMessage: nil)
        XCTAssertEqual(receipt, repeated)
        XCTAssertEqual(receipt.state, "complete")
        XCTAssertEqual(receipt.segments.map(\.frames), [4, 4, 3])
        XCTAssertEqual(receipt.events.filter { $0.kind == "stop_requested" }.count, 1)
        var recoveredPCM = Data()
        for segment in receipt.segments {
            let file = try receipt.url(for: segment)
            XCTAssertEqual(try PCMFile.inspectFinal(file), segment)
            recoveredPCM.append(contentsOf: try Data(contentsOf: file).dropFirst(44))
        }
        XCTAssertEqual(recoveredPCM, pcm)
    }

    func testEmptyWAVNeverAppearsAsSavedAudio() throws {
        let session = RecordingSession(root: root)
        try session.write()
        let format = try PCMFormat(sampleRate: 48_000, channels: 1)
        let file = try PCMFile(directory: session.directory, index: 1, format: format)
        XCTAssertNil(try file.finish())
        let report = try RecordingRecovery.inspect(directory: session.directory)
        let receipt = try XCTUnwrap(report.sessions.first)
        XCTAssertEqual(receipt.state, "partial")
        XCTAssertTrue(receipt.segments.isEmpty)
        XCTAssertEqual(receipt.duration, 0)
    }

    func testRecoveryUsesCompleteFramesAndDoesNotModifyTailOrRepeat() throws {
        let session = RecordingSession(root: root)
        try session.write()
        let format = try PCMFormat(sampleRate: 48_000, channels: 2)
        let source = PCMFile.url(in: session.directory, index: 1, suffix: ".wav.partial")
        let audio = Data((1...9).map(UInt8.init)) // Two complete stereo frames and one orphan byte.
        var unfinalized = format.header(bytes: 0)
        unfinalized.append(audio)
        try unfinalized.write(to: source)
        let report = try RecordingRecovery.scan(root: root)
        let recovered = try XCTUnwrap(report.sessions.first)
        XCTAssertEqual(recovered.state, "recovered")
        XCTAssertNil(recovered.endedAt)
        let segment = try XCTUnwrap(recovered.segments.first)
        XCTAssertEqual(segment.frames, 2)
        XCTAssertTrue(recovered.events.contains { $0.kind == "tail_trimmed" })
        XCTAssertEqual(try Data(contentsOf: source), unfinalized)
        let derivative = try recovered.url(for: segment)
        XCTAssertEqual(Data(try Data(contentsOf: derivative).dropFirst(44)), Data(audio.prefix(8)))
        XCTAssertTrue(RecordingRecovery.hasPendingPCM(for: recovered))
        XCTAssertFalse(RecordingRecovery.hasPendingPCM(for: recovered, allowingRecoveredOriginals: true))
        let savedManifest = try Data(contentsOf: recovered.manifestURL)
        XCTAssertTrue(try RecordingRecovery.scan(root: root).sessions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: recovered.manifestURL), savedManifest)

        unfinalized[44] ^= 0xff
        try unfinalized.write(to: source)
        XCTAssertTrue(RecordingRecovery.hasPendingPCM(for: recovered, allowingRecoveredOriginals: true))
        XCTAssertEqual(Data(try Data(contentsOf: derivative).dropFirst(44)), Data(audio.prefix(8)))
    }

    func testFinalFileWithTruncatedPayloadIsRecoveredWithoutOverwritingFinal() throws {
        let session = RecordingSession(root: root)
        try session.write()
        let format = try PCMFormat(sampleRate: 48_000, channels: 1)
        let source = PCMFile.url(in: session.directory, index: 1, suffix: ".wav")
        let original = format.header(bytes: 8) + Data([1, 2, 3, 4])
        try original.write(to: source)
        XCTAssertThrowsError(try PCMFile.inspectFinal(source))
        let result = try RecordingRecovery.inspect(directory: session.directory)
        let receipt = try XCTUnwrap(result.sessions.first)
        let segment = try XCTUnwrap(receipt.segments.first)
        XCTAssertEqual(segment.fileName, "segment-000001-recovered.wav")
        XCTAssertEqual(segment.frames, 2)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testTruncatedHeaderStaysRecoverableWithFormatHint() throws {
        let session = RecordingSession(root: root)
        try session.write()
        let format = try PCMFormat(sampleRate: 16_000, channels: 1)
        let hint = PCMFile.url(in: session.directory, index: 1, suffix: ".format.json")
        try JSONEncoder().encode(format).write(to: hint)
        let source = PCMFile.url(in: session.directory, index: 1, suffix: ".wav.partial")
        let damagedHeader = Data(repeating: 0, count: 44)
        let pcm = Data([1, 2, 3, 4])
        try (damagedHeader + pcm).write(to: source)
        let receipt = try XCTUnwrap(try RecordingRecovery.inspect(directory: session.directory).sessions.first)
        let segment = try XCTUnwrap(receipt.segments.first)
        XCTAssertEqual(segment.sampleRate, 16_000)
        XCTAssertEqual(segment.frames, 2)
        XCTAssertEqual(try Data(contentsOf: source), damagedHeader + pcm)
    }

    func testWithoutFormatHintDamageIsReportedAndSourceRemains() throws {
        let session = RecordingSession(root: root)
        try session.write()
        let source = PCMFile.url(in: session.directory, index: 1, suffix: ".wav.partial")
        let original = Data(repeating: 7, count: 49)
        try original.write(to: source)
        let report = try RecordingRecovery.inspect(directory: session.directory)
        XCTAssertFalse(report.warnings.isEmpty)
        let receipt = try XCTUnwrap(report.sessions.first)
        XCTAssertEqual(receipt.state, "partial")
        XCTAssertTrue(receipt.segments.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertTrue(try RecordingRecovery.inspect(directory: session.directory).sessions.isEmpty)
    }

    func testRecoveryRetainsMissingSegmentDeclarationAndRefusesEvidenceExport() throws {
        let original = try makeSavedTwoSegmentSession()
        let surviving = try original.url(for: original.segments[0])
        let survivingBytes = try Data(contentsOf: surviving)
        let missing = original.segments[1]
        try FileManager.default.removeItem(at: original.url(for: missing))

        XCTAssertTrue(RecordingRecovery.hasPendingPCM(for: original))
        let report = try RecordingRecovery.inspect(directory: original.directory)
        let partial = try XCTUnwrap(report.sessions.first)
        XCTAssertEqual(partial.state, "partial")
        XCTAssertEqual(partial.segments, original.segments)
        XCTAssertEqual(partial.startedAt, original.startedAt)
        XCTAssertEqual(partial.endedAt, original.endedAt)
        XCTAssertEqual(Array(partial.events.prefix(original.events.count)), original.events)
        XCTAssertTrue(report.warnings.contains { $0.contains(missing.fileName) })
        XCTAssertTrue(partial.events.contains { $0.kind == "recovery_pending" })
        XCTAssertThrowsError(try partial.url(for: missing))
        XCTAssertEqual(try Data(contentsOf: surviving), survivingBytes)
        XCTAssertFalse(EvidenceStore.isDeferredSealCandidate(partial))
        XCTAssertThrowsError(try EvidenceStore.seal(partial, mode: .deferred))
        XCTAssertThrowsError(try EvidenceStore.export(partial))

        let savedPartial = try Data(contentsOf: partial.manifestURL)
        let secondScan = try RecordingRecovery.inspect(directory: partial.directory)
        XCTAssertTrue(secondScan.sessions.isEmpty)
        XCTAssertTrue(secondScan.warnings.contains { $0.contains(missing.fileName) })
        XCTAssertEqual(try Data(contentsOf: partial.manifestURL), savedPartial)
    }

    func testRecoveryDoesNotReplaceSealedReceiptWhenSegmentGoesMissing() throws {
        let original = try makeSavedTwoSegmentSession()
        try EvidenceStore.seal(original)
        let manifest = original.directory.appendingPathComponent("evidence.json")
        let originalReceiptBytes = try Data(contentsOf: original.manifestURL)
        let originalEvidenceBytes = try Data(contentsOf: manifest)
        let missing = original.segments[1]
        try FileManager.default.removeItem(at: original.url(for: missing))

        let report = try RecordingRecovery.inspect(directory: original.directory)
        XCTAssertTrue(report.sessions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original.manifestURL), originalReceiptBytes)
        XCTAssertEqual(try Data(contentsOf: manifest), originalEvidenceBytes)
        let verification = try EvidenceStore.verify(original)
        XCTAssertFalse(verification.isValid)
        XCTAssertTrue(verification.details.contains { $0.contains(missing.fileName) })
        XCTAssertThrowsError(try EvidenceStore.export(original))
    }

    func testAudibleGapAndFormatChangeKeepActualFramesAndPartialState() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let run = try RecordingRun(root: root, requested: now)
        let stereo = try PCMFormat(sampleRate: 48_000, channels: 2)
        let mono = try PCMFormat(sampleRate: 16_000, channels: 1)
        try run.append(Data([1, 2, 3, 4, 5, 6, 7, 8]), format: stereo)
        XCTAssertNil(run.pause(state: "interrupted", kind: "interruption_began", detail: "A", at: now, gap: true))
        XCTAssertNil(run.beginSegment("B", at: now.addingTimeInterval(10)))
        try run.append(Data([9, 10, 11, 12]), format: mono)
        let receipt = run.stop(requested: now, captureEnded: now, failureMessage: nil)
        XCTAssertEqual(receipt.state, "partial")
        XCTAssertEqual(receipt.segments.map(\.sampleRate), [48_000, 16_000])
        XCTAssertEqual(receipt.segments.map(\.channels), [2, 1])
        XCTAssertEqual(receipt.segments.map(\.frames), [2, 2])
        XCTAssertEqual(receipt.duration, 2 / 48_000 + 2 / 16_000, accuracy: 0.000_000_01)
    }

    func testFullTapQueueSavesAllAcceptedPacksThenRecordsPartialFailure() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let run = try RecordingHandle(root: root, requested: now)
        let wav = try PCMFormat(sampleRate: 48_000, channels: 1)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<4 { channel[index] = Float(index) / 4 }

        let queue = DispatchQueue(label: "com.clearvoice.recorder.tap.test")
        let block = DispatchSemaphore(value: 0)
        queue.async { block.wait() }
        let failed = expectation(description: "backlog reported")
        let stopped = expectation(description: "accepted buffers flushed")
        let pipe = CapturePipe(queue: queue, run: run, format: wav, onProgress: { _, _ in }, onFailure: { error in
            XCTAssertEqual(error as? PCMFileError, .backlog)
            failed.fulfill()
        })
        for index in 0..<15 {
            pipe.receive(buffer, at: AVAudioTime(sampleTime: Int64(index * 4), atRate: 48_000))
        }
        pipe.close()
        queue.async {
            let receipt = run.withRun { $0.stop(requested: now, captureEnded: now, failureMessage: nil) }
            XCTAssertEqual(receipt.segments.map(\.frames), [48])
            XCTAssertEqual(receipt.state, "partial")
            XCTAssertEqual(receipt.events.filter { $0.kind == "write_failed" }.count, 1)
            stopped.fulfill()
        }
        block.signal()
        wait(for: [failed, stopped], timeout: 5, enforceOrder: true)
    }

    func testQueuedSamplesStayWithTheirRecordingAcrossStopAndRestart() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let first = try RecordingHandle(root: root, requested: now)
        let second = try RecordingHandle(root: root, requested: now)
        XCTAssertNotEqual(first.id, second.id)
        let wav = try PCMFormat(sampleRate: 48_000, channels: 1)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        let queue = DispatchQueue(label: "com.clearvoice.recorder.tap-restart.test")
        let gate = DispatchSemaphore(value: 0)
        let firstSaved = expectation(description: "first recording saved")
        let secondSaved = expectation(description: "second recording saved")

        func enqueueStop(_ run: RecordingHandle, expecting payload: Data, completed: XCTestExpectation) {
            queue.async {
                defer { completed.fulfill() }
                let receipt = run.withRun { $0.stop(requested: now, captureEnded: now, failureMessage: nil) }
                XCTAssertEqual(receipt.id, run.id)
                XCTAssertEqual(receipt.state, "complete")
                XCTAssertEqual(receipt.segments.map(\.frames), [4])
                if let segment = receipt.segments.first {
                    do {
                        let wav = try Data(contentsOf: receipt.url(for: segment))
                        XCTAssertEqual(wav.dropFirst(44), payload)
                    } catch {
                        XCTFail("Could not read captured audio for recording \(run.id): \(error)")
                    }
                }
            }
        }

        let firstPipe = CapturePipe(queue: queue, run: first, format: wav, onProgress: { _, _ in }, onFailure: {
            XCTFail("Unexpected first capture failure: \($0)")
        })
        let secondPipe = CapturePipe(queue: queue, run: second, format: wav, onProgress: { _, _ in }, onFailure: {
            XCTFail("Unexpected second capture failure: \($0)")
        })

        queue.async { gate.wait() }
        for frame in 0..<4 { samples[frame] = 0.25 }
        firstPipe.receive(buffer, at: AVAudioTime(sampleTime: 0, atRate: 48_000))
        firstPipe.close()
        enqueueStop(first, expecting: Data([0, 0x20, 0, 0x20, 0, 0x20, 0, 0x20]), completed: firstSaved)

        for frame in 0..<4 { samples[frame] = -0.25 }
        firstPipe.receive(buffer, at: AVAudioTime(sampleTime: 4, atRate: 48_000))
        secondPipe.receive(buffer, at: AVAudioTime(sampleTime: 0, atRate: 48_000))
        secondPipe.close()
        enqueueStop(second, expecting: Data([0, 0xe0, 0, 0xe0, 0, 0xe0, 0, 0xe0]), completed: secondSaved)

        gate.signal()
        wait(for: [firstSaved, secondSaved], timeout: 5, enforceOrder: true)
    }

    func testGapReceiptFailureStopsCaptureOnceAndKeepsReceivedFrames() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let run = try RecordingHandle(root: root, requested: now)
        let wav = try PCMFormat(sampleRate: 48_000, channels: 1)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<4 { channel[index] = Float(index) / 4 }

        let queue = DispatchQueue(label: "com.clearvoice.recorder.tap-receipt.test")
        let failed = expectation(description: "receipt failure notified the controller")
        failed.assertForOverFulfill = true
        let directory = run.withRun { $0.session.directory }
        let pipe = CapturePipe(queue: queue, run: run, format: wav, onProgress: { _, _ in }, onFailure: { error in
            XCTAssertNil(error as? PCMFileError)
            failed.fulfill()
        })
        pipe.receive(buffer, at: AVAudioTime(sampleTime: 0, atRate: 48_000))

        let manager = FileManager.default
        let savedDirectory = root.appendingPathComponent("before-gap", isDirectory: true)
        let blocker = URL(fileURLWithPath: directory.path, isDirectory: false)
        try queue.sync {
            XCTAssertNil(run.withRun { $0.failure })
            // The open PCM descriptor remains valid while the receipt path is unavailable.
            try manager.moveItem(at: directory, to: savedDirectory)
            try Data([0]).write(to: blocker, options: .withoutOverwriting)
        }

        pipe.receive(buffer, at: AVAudioTime(sampleTime: 8, atRate: 48_000))
        wait(for: [failed], timeout: 5)
        pipe.receive(buffer, at: AVAudioTime(sampleTime: 12, atRate: 48_000))

        try queue.sync {
            XCTAssertNotNil(run.withRun { $0.failure })
            try manager.removeItem(at: blocker)
            try manager.moveItem(at: savedDirectory, to: directory)
            let (stopped, repeated) = run.withRun { run in
                let stopped = run.stop(requested: now, captureEnded: now, failureMessage: nil)
                return (stopped, run.stop(requested: now, captureEnded: now, failureMessage: nil))
            }
            XCTAssertEqual(stopped, repeated)
            XCTAssertEqual(stopped.state, "partial")
            XCTAssertEqual(stopped.events.filter { $0.kind == "input_gap" }.count, 1)
            XCTAssertEqual(stopped.events.filter { $0.kind == "write_failed" }.count, 1)

            let recovery = try RecordingRecovery.inspect(directory: stopped.directory)
            let recovered = try XCTUnwrap(recovery.sessions.first)
            XCTAssertEqual(recovered.segments.map(\.frames), [8])
        }
    }

    private func makeSavedTwoSegmentSession() throws -> RecordingSession {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let run = try RecordingRun(root: root, requested: now, segmentByteLimit: 4)
        let format = try PCMFormat(sampleRate: 48_000, channels: 1)
        try run.append(Data((0..<8).map(UInt8.init)), format: format)
        let stopped = run.stop(requested: now, captureEnded: now, failureMessage: nil)
        let session = try RecordingSession.load(from: stopped.directory)
        XCTAssertEqual(session.state, "complete")
        XCTAssertEqual(session.segments.count, 2)
        return session
    }
}
