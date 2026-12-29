import Foundation

struct RecordingSegment: Codable, Equatable, Sendable, Identifiable {
    let fileName: String
    let sampleRate: Double
    let channels: Int
    let frames: Int64

    var id: String { fileName }
    var duration: TimeInterval { sampleRate > 0 ? Double(frames) / sampleRate : 0 }
}

struct RecordingEvent: Codable, Equatable, Sendable {
    let time: Date
    let offset: TimeInterval
    let kind: String
    let detail: String

    init(time: Date = Date(), offset: TimeInterval, kind: String, detail: String) {
        self.time = time
        self.offset = offset
        self.kind = kind
        self.detail = detail
    }
}

struct RecordingSession: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let startedAt: Date
    var endedAt: Date?
    var duration: TimeInterval
    var segments: [RecordingSegment]
    var events: [RecordingEvent]
    var state: String
    private var locatedDirectory: URL? = nil

    private enum CodingKeys: String, CodingKey {
        case id, startedAt, endedAt, duration, segments, events, state
    }

    static var recordingsRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
    }

    var directory: URL {
        locatedDirectory ?? Self.recordingsRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    var manifestURL: URL { directory.appendingPathComponent("session.json") }

    init(
        id: UUID = UUID(),
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        duration: TimeInterval = 0,
        segments: [RecordingSegment] = [],
        events: [RecordingEvent] = [],
        state: String = "recording",
        root: URL = RecordingSession.recordingsRoot
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.duration = duration
        self.segments = segments
        self.events = events
        self.state = state
        self.locatedDirectory = root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.startedAt == rhs.startedAt && lhs.endedAt == rhs.endedAt &&
            lhs.duration == rhs.duration && lhs.segments == rhs.segments && lhs.events == rhs.events &&
            lhs.state == rhs.state
    }

    static func loadAll() throws -> [Self] {
        try loadAll(in: recordingsRoot)
    }

    static func loadAll(in root: URL) throws -> [Self] {
        try sessionDirectories(in: root).compactMap { try? load(from: $0) }.sorted {
            if $0.startedAt == $1.startedAt { return $0.id.uuidString < $1.id.uuidString }
            return $0.startedAt > $1.startedAt
        }
    }

    static func load(from directory: URL) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let data = try Data(contentsOf: directory.appendingPathComponent("session.json"))
        var session = try decoder.decode(Self.self, from: data)
        guard UUID(uuidString: directory.lastPathComponent) == session.id else {
            throw CocoaError(.fileReadCorruptFile)
        }
        session.locatedDirectory = directory
        return session
    }

    func url(for segment: RecordingSegment) throws -> URL {
        let name = segment.fileName
        guard segments.contains(segment), !name.isEmpty, !name.hasPrefix("."),
              !name.contains("/"), !name.contains("\\"), name.hasSuffix(".wav") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let url = directory.appendingPathComponent(name)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return url
    }

    func write() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        try Self.createDirectory(directory)
        #if os(iOS)
        try data.write(to: manifestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: manifestURL, options: .atomic)
        #endif
        let handle = try FileHandle(forUpdating: manifestURL)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    static func createDirectory(_ url: URL) throws {
        #if os(iOS)
        let attributes: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        #else
        let attributes: [FileAttributeKey: Any]? = nil
        #endif
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
    }

    static func sessionDirectories(in root: URL) throws -> [URL] {
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: .skipsHiddenFiles
            )
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return []
        }
        return contents.filter { url in
            guard UUID(uuidString: url.lastPathComponent) != nil,
                  let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                return false
            }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
    }
}
