import Foundation
import MM2TCore
import Observation

@MainActor @Observable public final class MeetingFolders {
    public struct Folder: Identifiable, Codable, Equatable, Sendable {
        public let id: UUID
        public var name: String
        public var cloud: Bool = false
        var cloudOwner: String?

        init(id: UUID, name: String, cloud: Bool = false, cloudOwner: String? = nil) {
            self.id = id
            self.name = name
            self.cloud = cloud
            self.cloudOwner = cloudOwner
        }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            cloud = try values.decodeIfPresent(Bool.self, forKey: .cloud) ?? false
            cloudOwner = try values.decodeIfPresent(String.self, forKey: .cloudOwner)
        }
    }
    public enum Origin: String, Codable, Sendable { case manual, assistant, automatic }
    private struct Placement: Codable {
        var folder: UUID?
        var origin: Origin
        var revision: UUID
    }
    private struct Change: Codable {
        var id: MeetingID
        var previous: Placement?
        var revision: UUID
    }
    private struct State: Codable {
        var pending: Set<MeetingID>?
        var folders: [Folder] = []
        var placements: [MeetingID: Placement] = [:]
        var batches: [[Change]] = []
    }
    private let file: URL
    private var state: State
    @ObservationIgnored var onChange: (([FolderChange], [Move]) -> Void)?
    struct FolderChange { let before: Folder?; let after: Folder? }
    struct Move { let id: MeetingID; let before: UUID?; let after: UUID? }

    public var selected: UUID?
    public var errorMessage: String?
    public var folders: [Folder] { state.folders }
    var searchPriority: SearchQuery.Priority {
        if let selected { return .init(ids: Set(state.placements.filter { $0.value.folder == selected }.keys)) }
        return .init(ids: Set(state.placements.filter { $0.value.folder != nil }.keys), inverted: true)
    }
    public var canUndo: Bool { !state.batches.isEmpty }
    public init(file: URL) throws {
        self.file = file
        state = FileManager.default.fileExists(atPath: file.path) ? try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) : State()
    }
    func recorded(_ id: MeetingID) {
        var next = state
        next.pending = (next.pending ?? []).union([id]); _ = save(next)
    }
    func claimRecording(_ id: MeetingID) -> Bool {
        var next = state
        guard next.pending?.remove(id) != nil else { return false }
        return save(next)
    }
    public func folder(of id: MeetingID) -> UUID? { state.placements[id]?.folder }
    public func isManuallyFiled(_ id: MeetingID) -> Bool { state.placements[id]?.origin == .manual }
    public func revision(of id: MeetingID) -> UUID? { state.placements[id]?.revision }
    @discardableResult public func create(_ name: String) -> UUID? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        if let existing = folders.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) { return existing.id }
        let folder = Folder(id: UUID(), name: name)
        var next = state; next.folders.append(folder)
        return save(next) ? folder.id : nil
    }
    /// Create the cloud destination and file just this meeting in one durable write.
    func fileInNewCloudFolder(_ id: MeetingID, name: String, owner: String) -> UUID? {
        var next = state
        let folderID = UUID()
        let folder = Folder(id: folderID, name: uniqueName(name, id: folderID), cloud: true, cloudOwner: owner)
        next.folders.append(folder)
        return persistMoves([id: folder.id], origin: .manual, joining: nil, startingFrom: next) == nil ? nil : folder.id
    }

    func uniqueName(_ name: String, id: UUID) -> String {
        var result = name
        var suffix = 2
        while folders.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(result) == .orderedSame }) {
            result = "\(name) \(suffix)"
            suffix += 1
        }
        return result
    }

    public func canRename(_ id: UUID, to name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && folders.contains { $0.id == id }
            && !folders.contains { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }
    public func rename(_ id: UUID, to name: String) -> Bool {
        guard canRename(id, to: name), let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        var next = state
        next.folders[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return save(next)
    }
    @discardableResult func setCloud(_ cloud: Bool, for id: UUID, owner: String?) -> Bool {
        guard !cloud || owner != nil else { return false }
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return false }
        guard folders[index].cloud != cloud else { return true }
        var next = state
        next.folders[index].cloud = cloud
        next.folders[index].cloudOwner = cloud ? owner : nil
        return save(next)
    }

    public func delete(_ id: UUID) {
        var next = state
        next.folders.removeAll { $0.id == id }
        for (meeting, placement) in next.placements where placement.folder == id {
            next.placements[meeting] = Placement(folder: nil, origin: .manual, revision: UUID())
        }
        if save(next), selected == id { selected = nil }
    }
    @discardableResult public func move(_ destinations: [MeetingID: UUID?], origin: Origin, joining batchID: UUID? = nil) -> Bool {
        persistMoves(destinations, origin: origin, joining: batchID, startingFrom: state) != nil
    }

    func canApply(_ proposal: FolderProposal) -> Bool {
        guard !proposal.meetings.isEmpty, Set(proposal.meetings).count == proposal.meetings.count,
              proposal.meetings.allSatisfy({ revision(of: $0) == proposal.revisions[$0] }) else { return false }
        if let destination = proposal.destination {
            return folders.contains { $0.id == destination && $0.name == proposal.name }
        }
        return !proposal.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !folders.contains { $0.name.localizedCaseInsensitiveCompare(proposal.name) == .orderedSame }
    }

    func apply(_ proposal: FolderProposal, joining batchID: UUID?) -> UUID? {
        guard canApply(proposal) else { return nil }
        var next = state
        let destination = proposal.destination ?? UUID()
        if proposal.destination == nil { next.folders.append(Folder(id: destination, name: proposal.name)) }
        let moves = Dictionary(uniqueKeysWithValues: proposal.meetings.map { ($0, Optional(destination)) })
        return persistMoves(moves, origin: .assistant, joining: batchID, startingFrom: next)
    }

    private func persistMoves(_ destinations: [MeetingID: UUID?], origin: Origin, joining batchID: UUID?, startingFrom state: State) -> UUID? {
        var next = state, changes: [Change] = []
        for (id, destination) in destinations {
            guard destination == nil || next.folders.contains(where: { $0.id == destination }) else { return nil }
            let prior = next.placements[id]
            guard prior?.folder != destination, origin != .automatic || prior == nil else { continue }
            let revision = UUID()
            changes.append(Change(id: id, previous: prior, revision: revision))
            next.placements[id] = Placement(folder: destination, origin: origin, revision: revision)
        }
        guard var batch = changes.first?.revision else { return nil }
        if let batchID, let index = next.batches.firstIndex(where: { $0.first?.revision == batchID }) {
            next.batches[index] += changes
            batch = batchID
        } else { next.batches.append(changes) }
        return save(next) ? batch : nil
    }
    public var latestBatchID: UUID? { state.batches.last?.first?.revision }
    public func undo(batchID: UUID? = nil) {
        var next = state
        guard let index = next.batches.lastIndex(where: { batchID == nil || $0.first?.revision == batchID }) else { return }
        let batch = next.batches.remove(at: index)
        for change in batch.reversed() where next.placements[change.id]?.revision == change.revision {
            var previous = change.previous
            if let folder = previous?.folder, !folders.contains(where: { $0.id == folder }) { previous?.folder = nil }
            next.placements[change.id] = previous
        }
        _ = save(next)
    }
    func applyCloudFolder(_ folder: Folder) -> Bool {
        var next = state
        if let index = next.folders.firstIndex(where: { $0.id == folder.id }) { next.folders[index] = folder }
        else { next.folders.append(folder) }
        return save(next, notify: false)
    }

    func applyCloudPlacement(_ id: MeetingID, folder: UUID?) -> Bool {
        guard folder == nil || folders.contains(where: { $0.id == folder }) else { return false }
        guard self.folder(of: id) != folder else { return true }
        var next = state
        next.placements[id] = Placement(folder: folder, origin: .manual, revision: UUID())
        return save(next, notify: false)
    }

    private func save(_ next: State, notify: Bool = true) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
            let previous = state
            state = next
            if notify, let onChange {
                let before = Dictionary(uniqueKeysWithValues: previous.folders.map { ($0.id, $0) })
                let after = Dictionary(uniqueKeysWithValues: next.folders.map { ($0.id, $0) })
                let changes = Set(before.keys).union(after.keys).compactMap { id -> FolderChange? in
                    guard before[id] != after[id] else { return nil }
                    return FolderChange(before: before[id], after: after[id])
                }
                let moves = Set(previous.placements.keys).union(next.placements.keys).compactMap { id -> Move? in
                    let from = previous.placements[id]?.folder, to = next.placements[id]?.folder
                    return from == to ? nil : Move(id: id, before: from, after: to)
                }
                if !changes.isEmpty || !moves.isEmpty { onChange(changes, moves) }
            }
            return true
        } catch { errorMessage = error.localizedDescription; return false }
    }
}
