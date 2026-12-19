import Foundation

/// Stable across views, localized labels, renames and app launches.
public struct SpeakerAppearance: Hashable, Sendable {
    public let key: String
    public let portraitID: String?
    public let isUser: Bool
    public fileprivate(set) var meetingPhoto: Data?

    public static let me = SpeakerAppearance(key: SpeakerID.me.rawValue, isUser: true)

    public init(key: String, portraitID: String? = nil, isUser: Bool = false) {
        self.key = key
        // Earlier builds could store an explicit initial. It now follows the account.
        self.portraitID = isUser && portraitID == "initial" ? nil : portraitID
        self.isUser = isUser
    }

    public init(person: PersonID, portraitID: String?, isUser: Bool = false) {
        self.init(key: person.description, portraitID: portraitID, isUser: isUser)
    }

    public init(_ person: Person) {
        self.init(person: person.id, portraitID: person.portraitID, isUser: person.isUser == true)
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
    private let user: SpeakerAppearance

    public init(_ people: [Person]) {
        known = Dictionary(uniqueKeysWithValues: people.map { ($0.id, SpeakerAppearance($0)) })
        user = known.values.first(where: \.isUser) ?? .me
    }

    public func appearance(for speaker: SpeakerID, in meeting: Meeting) -> SpeakerAppearance {
        let id = meeting.resolve(speaker)
        if id == .me { return user }
        let linked = meeting.speaker(id)?.person.flatMap { known[$0] }
        if let linked { return linked }
        var appearance = SpeakerAppearance(key: id.rawValue)
        appearance.meetingPhoto = meeting.speaker(id)?.meetingPhoto
        return appearance
    }
}
