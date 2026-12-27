import Foundation

public struct MeetingID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try UUID(from: decoder) }
    public func encode(to encoder: Encoder) throws { try rawValue.encode(to: encoder) }
    public var description: String { rawValue.uuidString }
}

public struct PersonID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try UUID(from: decoder) }
    public func encode(to encoder: Encoder) throws { try rawValue.encode(to: encoder) }
    public var description: String { rawValue.uuidString }
}

/// Stable within one meeting. `.me` is the mic track; remote speakers are `r1`, `r2`, ...
public struct SpeakerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try String(from: decoder) }
    public func encode(to encoder: Encoder) throws { try rawValue.encode(to: encoder) }
    public var description: String { rawValue }

    public static let me = SpeakerID("me")
    static func remote(_ index: Int) -> SpeakerID { SpeakerID("r\(index)") }
}

public struct UtteranceID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try String(from: decoder) }
    public func encode(to encoder: Encoder) throws { try rawValue.encode(to: encoder) }
    public var description: String { rawValue }
}

/// Seconds from the start of the recording.
public struct TimeRange: Hashable, Codable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        precondition(end >= start, "TimeRange end precedes start")
        self.start = start
        self.end = end
    }

    public var duration: TimeInterval { end - start }

    public func overlap(with other: TimeRange) -> TimeInterval {
        max(0, min(end, other.end) - max(start, other.start))
    }

    // Nemotron turn boundaries are on a 10 ms grid and can move by a frame on reruns.
    static let speakerTurnTolerance: TimeInterval = 0.02

    func hasBoundaries(of other: TimeRange, within tolerance: TimeInterval) -> Bool {
        abs(start - other.start) <= tolerance && abs(end - other.end) <= tolerance
    }

    func subtracting(_ cut: TimeRange) -> [TimeRange] {
        guard overlap(with: cut) > 0 else { return [self] }
        var pieces: [TimeRange] = []
        if start < cut.start { pieces.append(TimeRange(start: start, end: cut.start)) }
        if end > cut.end { pieces.append(TimeRange(start: cut.end, end: end)) }
        return pieces
    }

    public func intersects(_ other: TimeRange) -> Bool {
        start < other.end && other.start < end
    }

    public func distance(to other: TimeRange) -> TimeInterval {
        if intersects(other) { return 0 }
        return other.start >= end ? other.start - end : start - other.end
    }
}

public enum Track: String, Codable, Sendable, CaseIterable {
    case me
    case remote
}

/// Where a voice was heard. A call's codec changes how a voice sounds, so one person's vectors from
/// the room and from calls score lower against each other than vectors heard the same way.
public enum VoiceChannel: String, Codable, Hashable, Sendable {
    /// The Mac's microphone, the speaker in the room with it.
    case room
    /// A call's remote audio.
    case call
}

/// A speaker embedding vector from the diarizer.
public struct Embedding: Hashable, Codable, Sendable {
    public let values: [Float]
    /// nil for vectors stored before the channel was recorded.
    public let channel: VoiceChannel?

    /// Identifies the embedding space. Older files have no model identifier.
    public let modelID: String?

    public init(_ values: [Float], channel: VoiceChannel? = nil, modelID: String? = nil) {
        self.values = values
        self.modelID = modelID
        self.channel = channel
    }

    /// The same vector, marked as heard on `channel`.
    public func heard(on channel: VoiceChannel) -> Embedding { Embedding(values, channel: channel, modelID: modelID) }

    private enum CodingKeys: String, CodingKey { case values, channel, modelID }

    /// A bare array is a vector stored before channels were recorded.
    public init(from decoder: Decoder) throws {
        if let values = try? [Float](from: decoder) {
            self.init(values)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(try container.decode([Float].self, forKey: .values),
                  channel: try container.decodeIfPresent(VoiceChannel.self, forKey: .channel),
                  modelID: try container.decodeIfPresent(String.self, forKey: .modelID))
    }

    public func encode(to encoder: Encoder) throws {
        if channel == nil && modelID == nil { return try values.encode(to: encoder) }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(values, forKey: .values)
        try container.encodeIfPresent(channel, forKey: .channel)
        try container.encodeIfPresent(modelID, forKey: .modelID)
    }

    func belongs(to modelID: String?, dimensions: Int) -> Bool {
        self.modelID == modelID && values.count == dimensions
    }

    public func cosineSimilarity(to other: Embedding) -> Double {
        guard belongs(to: other.modelID, dimensions: other.values.count), !values.isEmpty else { return 0 }
        var dot = 0.0, a = 0.0, b = 0.0
        for (x, y) in zip(values, other.values) {
            dot += Double(x) * Double(y)
            a += Double(x) * Double(x)
            b += Double(y) * Double(y)
        }
        guard a > 0, b > 0 else { return 0 }
        return dot / (a.squareRoot() * b.squareRoot())
    }
}

public struct TimedWord: Hashable, Codable, Sendable {
    public let text: String
    public let range: TimeRange
    public init(text: String, range: TimeRange) {
        self.text = text
        self.range = range
    }
    public init(_ text: String, _ start: TimeInterval, _ end: TimeInterval) {
        self.init(text: text, range: TimeRange(start: start, end: end))
    }
}

enum JSONFile {
    static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: Data(contentsOf: url))
    }

    static func write<T: Encodable>(_ value: T, to url: URL, modified: Date? = nil) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(value)
        guard let modified else { try data.write(to: url, options: .atomic); return }
        let files = FileManager.default
        let temporary = url.deletingLastPathComponent().appending(path: ".cloud-\(UUID())")
        defer { try? files.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try files.setAttributes([.modificationDate: modified], ofItemAtPath: temporary.path)
        try Task.checkCancellation()
        if rename(temporary.path, url.path) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
