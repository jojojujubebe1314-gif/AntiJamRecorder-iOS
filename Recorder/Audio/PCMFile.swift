import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum PCMFileError: LocalizedError, Equatable {
    case format, corrupt, noSpace, backlog, sampleClock

    var errorDescription: String? {
        switch self {
        case .format: return "当前麦克风提供的音频格式无法保存。"
        case .corrupt: return "音轨不完整，保留残件供后续恢复。"
        case .noSpace: return "存储空间不足，已停止采集并保留可写入的录音。"
        case .backlog: return "录音写入来不及，已停止采集并保留写入的录音。"
        case .sampleClock: return "系统采样时间出现回退，已在重叠前停止并保留已收到的音频。"
        }
    }
}

struct PCMFormat: Codable, Equatable, Sendable {
    let sampleRate: UInt32
    let channels: UInt16
    var bytesPerFrame: Int { Int(channels) * 2 }
    private var isSupported: Bool { (1...768_000).contains(sampleRate) && (1...32).contains(channels) }

    init(sampleRate: Double, channels: Int) throws {
        guard sampleRate.isFinite, sampleRate >= 1, sampleRate <= 768_000,
              abs(sampleRate.rounded() - sampleRate) < 0.001, (1...32).contains(channels) else {
            throw PCMFileError.format
        }
        self.sampleRate = UInt32(sampleRate.rounded())
        self.channels = UInt16(channels)
    }

    func header(bytes: UInt32) -> Data {
        var result = Data("RIFF".utf8)
        result.appendLE(bytes + 36)
        result.append(contentsOf: "WAVEfmt ".utf8)
        result.appendLE(UInt32(16))
        result.appendLE(UInt16(1))
        result.appendLE(channels)
        result.appendLE(sampleRate)
        result.appendLE(sampleRate * UInt32(bytesPerFrame))
        result.appendLE(UInt16(bytesPerFrame))
        result.appendLE(UInt16(16))
        result.append(contentsOf: "data".utf8)
        result.appendLE(bytes)
        return result
    }

    static func fromWAVHeader(_ data: Data) throws -> Self {
        guard data.count == 44,
              String(bytes: data[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: data[8..<16], encoding: .ascii) == "WAVEfmt ",
              data.le32(at: 16) == 16, data.le16(at: 20) == 1, data.le16(at: 34) == 16,
              String(bytes: data[36..<40], encoding: .ascii) == "data" else {
            throw PCMFileError.corrupt
        }
        let sampleRate = data.le32(at: 24)
        let channels = data.le16(at: 22)
        let format = try Self(sampleRate: Double(sampleRate), channels: Int(channels))
        guard Int(data.le16(at: 32)) == format.bytesPerFrame,
              data.le32(at: 28) == sampleRate * UInt32(format.bytesPerFrame) else {
            throw PCMFileError.corrupt
        }
        return format
    }

    static func loadHint(_ url: URL) throws -> Self {
        let format = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard format.isSupported else { throw PCMFileError.corrupt }
        return format
    }
}

final class PCMFile {
    static let headerSize: UInt64 = 44
    static let byteLimit: Int64 = 512 * 1024 * 1024
    static let maximumPayload: UInt64 = UInt64(UInt32.max - 36)
    private let handle: FileHandle
    private let directory: URL
    private let index: Int
    let format: PCMFormat
    private(set) var bytes: Int64 = 0

    static func stem(_ index: Int) -> String {
        "segment-" + String(repeating: "0", count: max(0, 6 - String(index).count)) + String(index)
    }

    static func url(in directory: URL, index: Int, suffix: String) -> URL {
        directory.appendingPathComponent(stem(index) + suffix)
    }

    static func index(of name: String, suffix: String) -> Int? {
        guard name.hasPrefix("segment-"), name.hasSuffix(suffix) else { return nil }
        let digits = name.dropFirst("segment-".count).dropLast(suffix.count)
        guard let number = Int(digits), number > 0, stem(number) + suffix == name else { return nil }
        return number
    }

    init(directory: URL, index: Int, format: PCMFormat) throws {
        self.directory = directory
        self.index = index
        self.format = format
        let hint = Self.url(in: directory, index: index, suffix: ".format.json")
        let hintData = try JSONEncoder().encode(format)
        let hintHandle = try Self.createExclusive(at: hint)
        defer { try? hintHandle.close() }
        try hintHandle.write(contentsOf: hintData)
        try hintHandle.synchronize()

        let partial = Self.url(in: directory, index: index, suffix: ".wav.partial")
        let file = try Self.createExclusive(at: partial)
        do {
            try file.write(contentsOf: format.header(bytes: 0))
            try file.synchronize()
        } catch {
            try? file.close()
            throw error
        }
        self.handle = file
    }

    deinit { try? handle.close() }

    func append(_ data: Data) throws {
        guard data.count.isMultiple(of: format.bytesPerFrame),
              UInt64(bytes) + UInt64(data.count) <= Self.maximumPayload else {
            throw PCMFileError.format
        }
        try handle.write(contentsOf: data)
        bytes += Int64(data.count)
    }

    func checkpoint() throws {
        try handle.synchronize()
    }

    func finish() throws -> RecordingSegment? {
        try checkpoint()
        // Only the two length fields change. The original format and PCM remain in place.
        var length = Data()
        length.appendLE(UInt32(bytes) + 36)
        try handle.seek(toOffset: 4)
        try handle.write(contentsOf: length)
        length = Data()
        length.appendLE(UInt32(bytes))
        try handle.seek(toOffset: 40)
        try handle.write(contentsOf: length)
        try checkpoint()
        try handle.close()
        guard bytes > 0 else { return nil }

        let staging = Self.url(in: directory, index: index, suffix: ".wav.partial")
        let final = Self.url(in: directory, index: index, suffix: ".wav")
        // The same-directory rename keeps a single copy of all samples and refuses a collision.
        try FileManager.default.moveItem(at: staging, to: final)
        return try Self.inspectFinal(final)
    }

    static func inspectFinal(_ url: URL) throws -> RecordingSegment {
        let handle = try openRegular(url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: Int(headerSize)) ?? Data()
        let format = try PCMFormat.fromWAVHeader(header)
        let bytes = UInt64(header.le32(at: 40))
        let physicalSize = try handle.seekToEnd()
        guard bytes > 0, bytes <= maximumPayload, header.le32(at: 4) == UInt32(bytes) + 36,
              physicalSize == headerSize + bytes, bytes.isMultiple(of: UInt64(format.bytesPerFrame)) else {
            throw PCMFileError.corrupt
        }
        return RecordingSegment(fileName: url.lastPathComponent, sampleRate: Double(format.sampleRate),
                                channels: Int(format.channels), frames: Int64(bytes) / Int64(format.bytesPerFrame))
    }

    // Recovered audio is staged, synced and then published. The source is never edited or removed.
    static func recover(_ source: URL, destination: URL, hint: URL) throws -> RecordingSegment? {
        let input = try openRegular(source)
        defer { try? input.close() }
        let physicalSize = try input.seekToEnd()
        guard physicalSize > headerSize else { return nil }
        try input.seek(toOffset: 0)
        let header = try input.read(upToCount: Int(headerSize)) ?? Data()
        let format: PCMFormat
        let savedHint = try? PCMFormat.loadHint(hint)
        if let fromHeader = try? PCMFormat.fromWAVHeader(header) {
            if let savedHint, savedHint != fromHeader { throw PCMFileError.corrupt }
            format = fromHeader
        } else if let savedHint {
            format = savedHint
        } else {
            throw PCMFileError.corrupt
        }
        let frameBytes = UInt64(format.bytesPerFrame)
        let payload = physicalSize - headerSize
        let bytes = payload - payload % frameBytes
        guard bytes > 0 else { return nil }
        guard bytes <= maximumPayload else { throw PCMFileError.corrupt }
        if FileManager.default.fileExists(atPath: destination.path) {
            let existing = try inspectFinal(destination)
            guard existing.frames == Int64(bytes / frameBytes), existing.channels == Int(format.channels),
                  existing.sampleRate == Double(format.sampleRate),
                  try payloadMatches(input, destination: destination, count: bytes) else {
                throw CocoaError(.fileWriteFileExists)
            }
            return existing
        }

        let staging = destination.deletingLastPathComponent().appendingPathComponent(".repair-" + UUID().uuidString)
        let output = try createExclusive(at: staging)
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: staging) // This attempt's derivative only.
        }
        try output.write(contentsOf: format.header(bytes: UInt32(bytes)))
        var remaining = bytes
        while remaining > 0 {
            let request = Int(min(remaining, 256 * 1024))
            guard let chunk = try input.read(upToCount: request), !chunk.isEmpty else {
                throw PCMFileError.corrupt
            }
            try output.write(contentsOf: chunk)
            remaining -= UInt64(chunk.count)
        }
        try output.synchronize()
        try output.close()
        _ = try inspectFinal(staging)
        try FileManager.default.moveItem(at: staging, to: destination)
        return try inspectFinal(destination)
    }

    private static func payloadMatches(_ input: FileHandle, destination: URL, count: UInt64) throws -> Bool {
        let existing = try openRegular(destination)
        defer { try? existing.close() }
        try input.seek(toOffset: headerSize)
        try existing.seek(toOffset: headerSize)
        var remaining = count
        while remaining > 0 {
            let length = Int(min(remaining, 256 * 1024))
            guard let a = try input.read(upToCount: length), let b = try existing.read(upToCount: length),
                  !a.isEmpty, a == b else { return false }
            remaining -= UInt64(a.count)
        }
        return true
    }

    private static func openRegular(_ url: URL) throws -> FileHandle {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw PCMFileError.corrupt }
        return try FileHandle(forReadingFrom: url)
    }

    private static func createExclusive(at url: URL) throws -> FileHandle {
        #if canImport(Darwin)
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        #if os(iOS)
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path
            )
        } catch {
            try? handle.close()
            throw error
        }
        #endif
        return handle
        #else
        try Data().write(to: url, options: .withoutOverwriting)
        return try FileHandle(forWritingTo: url)
        #endif
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ source: T) {
        var value = source.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }

    func le16(at index: Int) -> UInt16 {
        UInt16(self[index]) | (UInt16(self[index + 1]) << 8)
    }

    func le32(at index: Int) -> UInt32 {
        UInt32(le16(at: index)) | (UInt32(le16(at: index + 2)) << 16)
    }
}
