import Foundation
import XCTest
@testable import AntiJamRecorder

final class EvidenceStoreTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        let manager = FileManager.default
        root = manager.temporaryDirectory.appendingPathComponent("EvidenceTests-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testSealsPersistedSessionAndDoesNotOverwriteHistory() throws {
        var session = try makeSession()
        let manifest = session.directory.appendingPathComponent("evidence.json")
        XCTAssertFalse(try EvidenceStore.verify(session).isValid)

        try EvidenceStore.seal(session)
        let manifestBytes = try Data(contentsOf: manifest)
        let initial = try EvidenceStore.verify(session)
        XCTAssertTrue(initial.isValid)
        XCTAssertEqual(initial.manifestSHA256?.count, 64)

        session.events[0] = RecordingEvent(time: session.startedAt, offset: 0, kind: "start", detail: "已变化")
        try session.write()
        try EvidenceStore.seal(session)
        XCTAssertEqual(try Data(contentsOf: manifest), manifestBytes)
        let changed = try EvidenceStore.verify(session)
        XCTAssertFalse(changed.isValid)
        XCTAssertEqual(changed.manifestSHA256, initial.manifestSHA256)
        XCTAssertTrue(changed.details.contains("文件内容已变化：session.json"))
    }

    func testDistinguishesChangesMissingAudioAndMissingAtSeal() throws {
        let session = try makeSession()
        let second = session.directory.appendingPathComponent(session.segments[1].fileName)
        try FileManager.default.removeItem(at: second)
        try EvidenceStore.seal(session)

        let missingAtSeal = try EvidenceStore.verify(session)
        XCTAssertFalse(missingAtSeal.isValid)
        XCTAssertTrue(missingAtSeal.details.contains("创建存证时文件已缺失：segment-000002.wav"))
        XCTAssertThrowsError(try EvidenceStore.export(session))

        let another = try makeSession()
        try EvidenceStore.seal(another)
        let first = another.directory.appendingPathComponent(another.segments[0].fileName)
        let last = another.directory.appendingPathComponent(another.segments[1].fileName)
        try Data("abd".utf8).write(to: first)
        try FileManager.default.removeItem(at: last)
        let changed = try EvidenceStore.verify(another)
        XCTAssertFalse(changed.isValid)
        XCTAssertTrue(changed.details.contains("文件内容已变化：segment-000001.wav"))
        XCTAssertTrue(changed.details.contains("文件缺失：segment-000002.wav"))
        XCTAssertThrowsError(try EvidenceStore.export(another))
    }

    func testRecoveredPackageUsesZipSnapshotWithoutChangingSources() throws {
        let session = try makeSession(state: "recovered")
        try EvidenceStore.seal(session)
        let audio = session.directory.appendingPathComponent(session.segments[0].fileName)
        let raw = try Data(contentsOf: audio)
        let result = try EvidenceStore.verify(session)
        XCTAssertTrue(result.isValid)
        XCTAssertTrue(result.details.contains { $0.contains("恢复后生成") })

        let archive = try EvidenceStore.export(session)
        defer { try? EvidenceStore.discardExport(archive) }
        XCTAssertEqual(archive.pathExtension, "zip")
        XCTAssertEqual(try Data(contentsOf: archive).prefix(4), Data([0x50, 0x4b, 0x03, 0x04]))
        XCTAssertEqual(try Data(contentsOf: audio), raw)
        XCTAssertEqual(try EvidenceStore.verify(session).manifestSHA256, result.manifestSHA256)
        try EvidenceStore.discardExport(archive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
    }

    func testRejectsActiveSessionAndUnsafeSegmentName() throws {
        let active = try makeSession(state: "recording")
        XCTAssertThrowsError(try EvidenceStore.seal(active))
        var unsafe = try makeSession()
        unsafe.segments = [.init(fileName: "../segment.wav", sampleRate: 48_000, channels: 1, frames: 3)]
        try unsafe.write()
        XCTAssertThrowsError(try EvidenceStore.seal(unsafe))
    }

    func testDeferredSealLabelsPartialSessionAndBindsRawReceiptAfterReload() throws {
        let session = try makeSession(state: "partial", playableWAV: true)
        let original = try Data(contentsOf: session.manifestURL)
        let loaded = try RecordingSession.load(from: session.directory)
        XCTAssertTrue(EvidenceStore.isDeferredSealCandidate(loaded))
        try EvidenceStore.seal(loaded, mode: .deferred)

        let manifest = session.directory.appendingPathComponent("evidence.json")
        let bytes = try Data(contentsOf: manifest)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(saved["sealMode"] as? String, "deferred")
        XCTAssertEqual(saved["recordingState"] as? String, "partial")
        XCTAssertEqual(try Data(contentsOf: session.manifestURL), original)

        let verified = try EvidenceStore.verify(loaded)
        XCTAssertTrue(verified.isValid)
        XCTAssertTrue(verified.details.contains { $0.contains("部分保存") })
        XCTAssertTrue(verified.details.contains { $0.contains("只能从补做时核对") })
        XCTAssertFalse(EvidenceStore.isDeferredSealCandidate(loaded))
        try EvidenceStore.seal(loaded)
        XCTAssertEqual(try Data(contentsOf: manifest), bytes)
    }

    func testDeferredSealDoesNotReplaceDamagedRecordOrSealMissingOrPendingAudio() throws {
        let existing = try makeSession(playableWAV: true)
        let damaged = Data("unreadable manifest".utf8)
        let damagedURL = existing.directory.appendingPathComponent("evidence.json")
        try damaged.write(to: damagedURL)
        XCTAssertFalse(EvidenceStore.isDeferredSealCandidate(existing))
        try EvidenceStore.seal(existing, mode: .deferred)
        XCTAssertEqual(try Data(contentsOf: damagedURL), damaged)

        let missing = try makeSession(playableWAV: true)
        try FileManager.default.removeItem(at: missing.directory.appendingPathComponent(missing.segments[1].fileName))
        XCTAssertThrowsError(try EvidenceStore.seal(missing, mode: .deferred))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.directory.appendingPathComponent("evidence.json").path))

        let pending = try makeSession(state: "partial", playableWAV: true)
        let staged = pending.directory.appendingPathComponent("segment-000003.wav.partial")
        try Data(repeating: 0, count: Int(PCMFile.headerSize) + 2).write(to: staged)
        XCTAssertThrowsError(try EvidenceStore.seal(pending, mode: .deferred))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.directory.appendingPathComponent("evidence.json").path))
    }

    private func makeSession(state: String = "complete", playableWAV: Bool = false) throws -> RecordingSession {
        let clock = Date(timeIntervalSince1970: 1_798_500_001.123456)
        let segments = (1...2).map { index in
            RecordingSegment(
                fileName: String(format: "segment-%06d.wav", index),
                sampleRate: 48_000, channels: 1, frames: 3
            )
        }
        let session = RecordingSession(
            startedAt: clock, endedAt: clock, duration: 6.0 / 48_000, segments: segments,
            events: [RecordingEvent(time: clock, offset: 0, kind: "start", detail: "开始")],
            state: state, root: root
        )
        try session.write()
        let audio: Data
        if playableWAV {
            let format = try PCMFormat(sampleRate: 48_000, channels: 1)
            audio = format.header(bytes: 6) + Data([1, 0, 2, 0, 3, 0])
        } else {
            audio = Data("abc".utf8)
        }
        for segment in segments {
            try audio.write(to: session.directory.appendingPathComponent(segment.fileName))
        }
        return session
    }
}
