import Foundation

public struct Person: Codable, Hashable, Sendable, Identifiable {
    public let id: PersonID
    public internal(set) var name: String
    public internal(set) var portraitID: String?
    public internal(set) var embeddings: [Embedding]
    /// The app's user, enrolled by reading a passage aloud. At most one person has this set.
    public internal(set) var isUser: Bool?

    /// Where this person's stored vectors were heard. Someone known only from the room may score too
    /// low to be named on a call until they are named once there.
    public var channels: Set<VoiceChannel> { Set(embeddings.compactMap(\.channel)) }
}

public struct MatchThresholds: Hashable, Sendable {
    public let autoName: Double
    public let suggest: Double
    /// Telling whether a voice is the enrolled user's, which compares it with one person rather than
    /// everyone known, on vectors averaged from short turns rather than a stored voiceprint.
    public let user: Double

    /// Minimum self similarity used to anchor microphone level filtering on a call.
    public let callMicAnchor: Double

    /// `user` defaults to `suggest`.
    public init(autoName: Double, suggest: Double, user: Double? = nil, callMicAnchor: Double? = nil) {
        precondition(suggest <= autoName, "suggest threshold must not exceed autoName threshold")
        self.autoName = autoName
        self.suggest = suggest
        self.user = user ?? suggest
        self.callMicAnchor = callMicAnchor ?? suggest
    }
}

public enum VoiceprintMatch: Hashable, Sendable {
    case autoName(PersonID, similarity: Double)
    case suggest(PersonID, similarity: Double)
    case none
}

public enum VoiceprintError: Error, Equatable {
    case unknownPerson(PersonID)
}

/// Local biometric database. Only user actions write to it; automatic matches never add vectors.
public actor VoiceprintStore {
    private let fileURL: URL
    private var persons: [Person]

    /// Loads `fileURL` if it exists, otherwise starts empty.
    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        persons = FileManager.default.fileExists(atPath: fileURL.path)
            ? try JSONFile.read([Person].self, from: fileURL)
            : []
    }

    public func allPersons() -> [Person] { persons }

    public func person(_ id: PersonID) -> Person? { persons.first { $0.id == id } }

    public func names() -> [PersonID: String] {
        Dictionary(uniqueKeysWithValues: persons.map { ($0.id, $0.name) })
    }

    public func person(named name: String) -> Person? {
        persons.first { $0.name.compare(name, options: [.caseInsensitive]) == .orderedSame }
    }

    /// The user's own voiceprint, if they have enrolled.
    public func user() -> Person? { persons.first { $0.isUser == true } }

    /// Names worth telling speech recognition about; the user's entry is a label, not a name people say.
    public func spokenNames() -> [String] { persons.filter { $0.isUser != true }.map(\.name) }

    /// Replaces the user's voiceprint with a fresh enrollment, creating their entry the first time.
    public func enrollUser(name: String, embeddings: [Embedding]) throws {
        var next = persons
        if let index = next.firstIndex(where: { $0.isUser == true }) {
            next[index].embeddings = embeddings
        } else {
            next.append(Person(id: PersonID(), name: name, embeddings: embeddings, isUser: true))
        }
        try save(next)
    }

    /// Adds vectors the user confirmed are their own voice in a meeting. Nothing happens before they enroll.
    public func addUserEmbeddings(_ embeddings: [Embedding]) throws {
        guard let user = user() else { return }
        try addEmbeddings(embeddings, to: user.id)
    }

    /// How much a cluster sounds like the user: the best similarity between any of its vectors and
    /// any of theirs. nil when the user has not enrolled or the cluster has no vector.
    public func similarityToUser(_ embeddings: [Embedding]) -> Double? {
        guard let user = user() else { return nil }
        return user.embeddings.flatMap { stored in embeddings.map { $0.cosineSimilarity(to: stored) } }.max()
    }

    /// Best similarity between any of the cluster's vectors and any vector of any other person. The
    /// user is left out: on a call they are the mic track, and in a room `similarityToUser` finds them.
    public func match(_ embeddings: [Embedding], thresholds: MatchThresholds) -> VoiceprintMatch {
        var best: (PersonID, Double)?
        for person in persons where person.isUser != true {
            for stored in person.embeddings {
                for candidate in embeddings {
                    let similarity = candidate.cosineSimilarity(to: stored)
                    if similarity > (best?.1 ?? -.infinity) { best = (person.id, similarity) }
                }
            }
        }
        guard let (id, similarity) = best else { return .none }
        if similarity >= thresholds.autoName { return .autoName(id, similarity: similarity) }
        if similarity >= thresholds.suggest { return .suggest(id, similarity: similarity) }
        return .none
    }

    @discardableResult
    public func addPerson(name: String, embeddings: [Embedding] = []) throws -> PersonID {
        let person = Person(id: PersonID(), name: name, embeddings: embeddings, isUser: nil)
        try save(persons + [person])
        return person.id
    }

    public func addEmbeddings(_ embeddings: [Embedding], to id: PersonID) throws {
        try update(id) { person in
            person.embeddings += embeddings.filter { !$0.values.isEmpty && !person.embeddings.contains($0) }
        }
    }

    /// Takes back vectors a meeting taught. A person already deleted has nothing left to take back.
    public func removeEmbeddings(_ embeddings: [Embedding], from id: PersonID) throws {
        guard person(id) != nil else { return }
        try update(id) { person in person.embeddings.removeAll(where: embeddings.contains) }
    }

    public func editProfile(_ id: PersonID, name: String, portraitID: String?) throws {
        try update(id) { person in
            person.name = name
            person.portraitID = portraitID
        }
    }

    public func setPortrait(_ portraitID: String?, for id: PersonID) throws {
        try update(id) { $0.portraitID = portraitID }
    }

    public func rename(_ id: PersonID, to name: String) throws {
        try update(id) { $0.name = name }
    }

    /// Moves every vector of `source` into `target` and deletes `source`.
    public func merge(_ source: PersonID, into target: PersonID) throws {
        guard source != target else { return }
        guard let from = person(source) else { throw VoiceprintError.unknownPerson(source) }
        try update(target) { $0.embeddings += from.embeddings }
        try save(persons.filter { $0.id != source })
    }

    /// Swaps vectors a meeting taught for that voice as a newer model hears it, in every person
    /// holding any of `old`.
    public func replace(_ old: [Embedding], with new: [Embedding]) throws {
        guard persons.contains(where: { $0.embeddings.contains(where: old.contains) }) else { return }
        try save(persons.map { person in
            guard person.embeddings.contains(where: old.contains) else { return person }
            var next = person
            next.embeddings.removeAll(where: old.contains)
            next.embeddings += new.filter { !next.embeddings.contains($0) }
            return next
        })
    }

    /// Whether any vector belongs to a different embedding space.
    public func hasVectors(otherThan dimensions: Int, modelID: String? = nil) -> Bool {
        persons.contains { $0.embeddings.contains { !$0.belongs(to: modelID, dimensions: dimensions) } }
    }

    /// Drops vectors outside the active embedding space.
    /// Returns how many were dropped.
    @discardableResult
    public func dropVectors(otherThan dimensions: Int, modelID: String? = nil) throws -> Int {
        let dropped = persons.reduce(0) { $0 + $1.embeddings.filter { !$0.belongs(to: modelID, dimensions: dimensions) }.count }
        guard dropped > 0 else { return 0 }
        try save(persons.map { person in
            var next = person
            next.embeddings.removeAll { !$0.belongs(to: modelID, dimensions: dimensions) }
            return next
        })
        return dropped
    }

    /// Removes the person and all their vectors from disk.
    public func delete(_ id: PersonID) throws {
        guard person(id) != nil else { throw VoiceprintError.unknownPerson(id) }
        try save(persons.filter { $0.id != id })
    }

    private func update(_ id: PersonID, _ change: (inout Person) -> Void) throws {
        guard let index = persons.firstIndex(where: { $0.id == id }) else {
            throw VoiceprintError.unknownPerson(id)
        }
        var next = persons
        change(&next[index])
        try save(next)
    }

    private func save(_ next: [Person]) throws {
        try JSONFile.write(next, to: fileURL)
        persons = next
    }
}
