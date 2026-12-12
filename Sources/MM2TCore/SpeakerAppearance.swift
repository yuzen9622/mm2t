import Foundation

/// Stable across views, localized labels, renames and app launches.
public struct SpeakerAppearance: Hashable, Sendable {
    public let key: String
    public let portraitID: String?

    public init(key: String, portraitID: String? = nil) {
        self.key = key
        self.portraitID = portraitID
    }

    public init(person: PersonID, portraitID: String?) {
        self.init(key: person.description, portraitID: portraitID)
    }

    public var hue: Double {
        var hash = key.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
        hash ^= hash >> 16
        hash = hash &* 0x85ebca6b
        hash ^= hash >> 13
        return Double(hash) / 4294967296
    }
}

public struct SpeakerAppearanceDirectory: Sendable {
    private let known: [PersonID: SpeakerAppearance]
    private let user: SpeakerAppearance?

    public init(_ people: [Person]) {
        known = Dictionary(uniqueKeysWithValues: people.map { ($0.id, SpeakerAppearance(person: $0.id, portraitID: $0.portraitID)) })
        user = people.first { $0.isUser == true }.map { SpeakerAppearance(person: $0.id, portraitID: $0.portraitID) }
    }

    public func appearance(for speaker: SpeakerID, in meeting: Meeting) -> SpeakerAppearance {
        let id = meeting.resolve(speaker)
        let linked = id == .me ? user : meeting.speaker(id)?.person.flatMap { known[$0] }
        return linked ?? SpeakerAppearance(key: id.rawValue)
    }
}
