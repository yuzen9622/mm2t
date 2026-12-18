import AppKit
import CryptoKit
import Foundation
import MM2TCore
import MM2TProviders
import Observation
import zlib

protocol CloudSyncHTTP: Sendable {
    func syncRequest(_ method: String, path: [String], query: [URLQueryItem],
                     body: Data?, gzip: Bool, owner: String) async throws -> (Data, Int)
}

extension CollabService: CloudSyncHTTP {}

@MainActor @Observable final class CloudSync {
    enum Status: String, Codable { case synced, pending, notInCloud, evicted, tooLarge }
    enum Reason: String, Codable { case moved, deleted }
    enum Tombstone { case keep, unfile, delete, evict }
    struct Access: Equatable { let owner: String; let limit: Int }
    struct Record: Codable, Equatable {
        var version: Int?
        var editedAt: Date?
        var syncedHash: String?
        var readyHash: String?
        var downloadedHash: String?
        var candidate: Candidate?
        var remoteFolder: UUID?
        var possibleRemoteFolders: Set<UUID>?
        var applyingVersion: Int?
        var state: Status = .pending
        var todoEditedAt: Date?
        var placementEditedAt: Date?
        var removal: Reason?
        var acknowledgedRemoval: Reason?
        var mayExistRemotely: Bool?
    }
    struct Candidate: Codable, Equatable {
        let hash: String
        let modified: Date
        let editedAt: Date
    }
    private struct Stamp: Codable, Equatable, Comparable {
        let editedAt: Date
        let deviceId: String

        static func < (lhs: Self, rhs: Self) -> Bool {
            let left = milliseconds(lhs.editedAt), right = milliseconds(rhs.editedAt)
            return left == right ? lhs.deviceId.utf16.lexicographicallyPrecedes(rhs.deviceId.utf16) : left < right
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            milliseconds(lhs.editedAt) == milliseconds(rhs.editedAt) && lhs.deviceId.utf16.elementsEqual(rhs.deviceId.utf16)
        }


    }
    private struct FolderWrite: Codable, Equatable {
        let name: String?
        let editedAt: Date
        let deviceId: String
    }
    private struct State: Codable {
        var deviceId = UUID().uuidString
        var owner: String?
        var cursor: Int64 = 0
        var meetings: [String: Record] = [:]
        var folders: [String: FolderWrite] = [:]
        var knownFolders: Set<UUID> = []
        var folderStamps: [String: Stamp]?
        var detachedFolders: Set<UUID>?
        var pendingPulls: [String: MeetingChange]?
        var agentMeetings: Set<String>?
    }
    private struct FolderChange: Decodable {
        let id: UUID
        let name: String?
        let editedAt: Date
        let deleted: Bool?
        let deviceId: String
    }
    private struct MeetingChange: Codable {
        let id: MeetingID
        let folderId: UUID?
        let editedAt: Date
        let version: Int
        let deleted: Bool?
        let evicted: Bool?
        let reason: Reason?
        let deviceId: String
    }
    private struct Changes: Decodable {
        let folders: [FolderChange]
        let meetings: [MeetingChange]
        let cursor: Int64
        let hasMore: Bool
    }
    private struct Download: Decodable {
        let version: Int
        let editedAt: Date
        let folderId: UUID
        let doc: CloudSyncDocument
    }
    private struct Version: Decodable { let version: Int }
    private struct Failure: Decodable { let error: String }
    private struct Deletion: Encodable { let editedAt: Date; let deviceId: String; let reason: Reason }
    private struct Payload: Encodable {
        let folderId: UUID
        let doc: CloudSyncDocument
        let view: CloudSyncView
    }
    private struct Upload: Encodable {
        let folderId: UUID
        let editedAt: Date
        let deviceId: String
        let title: String
        let startedAt: Date
        let duration: Int
        let doc: CloudSyncDocument
        let view: CloudSyncView
    }
    private enum SyncError: Error { case response, persistence, plan, stale }
    enum Notice: Equatable {
        case plan, storage, network, tooLarge
        var message: String {
            switch self {
            case .plan: String(localized: "Your plan doesn't include cloud sync", bundle: .main)
            case .storage: String(localized: "Cloud storage is full; this meeting wasn't uploaded", bundle: .main)
            case .tooLarge: String(localized: "This meeting is too large to upload", bundle: .main)
            case .network: String(localized: "Can't reach the cloud; will try again later", bundle: .main)
            }
        }
    }

    private let http: any CloudSyncHTTP
    private let file: URL
    private let library: MeetingLibrary
    private let folders: MeetingFolders
    private let todos: TodoStatus
    private let access: () -> Access?
    private let names: () async -> [PersonID: String]
    private let me: () -> String
    private let busy: (MeetingID) -> Bool
    private let failed: (MeetingID) -> Bool
    private let remove: (MeetingID, Date) async throws -> Bool
    private let refresh: () async -> Void
    private let debounceDelay: Duration?
    private let now: () -> Date
    private var state: State
    private var accountGeneration = 0
    private var runGeneration = 0
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var followUp = false
    private(set) var notice: Notice?
    private(set) var revision = 0

    init(http: any CloudSyncHTTP, file: URL, library: MeetingLibrary, folders: MeetingFolders, todos: TodoStatus,
         access: @escaping () -> Access?, names: @escaping () async -> [PersonID: String], me: @escaping () -> String,
         busy: @escaping (MeetingID) -> Bool, failed: @escaping (MeetingID) -> Bool = { _ in false },
         remove: @escaping (MeetingID, Date) async throws -> Bool,
         refresh: @escaping () async -> Void, debounceDelay: Duration? = .seconds(3), now: @escaping () -> Date = { Date() }) throws {
        self.http = http
        self.file = file
        self.library = library
        self.folders = folders
        self.todos = todos
        self.access = access
        self.names = names
        self.me = me
        self.busy = busy
        self.failed = failed
        self.remove = remove
        self.refresh = refresh
        self.debounceDelay = debounceDelay
        self.now = now
        state = State()
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            let active = try JSONDecoder().decode(ActiveAccount.self, from: data)
            if let owner = active.owner {
                let destination = accountFile(owner)
                state = try JSONDecoder().decode(State.self, from: FileManager.default.fileExists(atPath: destination.path)
                    ? Data(contentsOf: destination) : data)
                state.owner = owner
                try save()
                try saveActiveAccount(owner)
            }
        }
        folders.onChange = { [weak self] in self?.foldersChanged($0, moves: $1) }
        todos.onLocalChange = { [weak self] in self?.todoChanged($0) }
    }

    var canEnable: Bool { (access()?.limit ?? 0) > 0 }

    func enableFolder(_ id: UUID) -> Bool {
        guard prepareAccount(), let current = access(), current.limit > 0 else { return false }
        return folders.setCloud(true, for: id, owner: current.owner)
    }

    func fileMeeting(_ id: MeetingID, in destination: UUID?, newFolderName: String) -> UUID? {
        guard prepareAccount(), let current = access(), current.limit > 0,
              !isCloud(folders.folder(of: id)) else { return nil }
        if let destination {
            guard isCloud(destination), folders.move([id: destination], origin: .manual) else { return nil }
            return destination
        }
        return folders.fileInNewCloudFolder(id, name: newFolderName, owner: current.owner)
    }

    func canWriteDeletes(for folder: MeetingFolders.Folder) -> Bool {
        guard let current = access() else { return false }
        return (folder.cloudOwner ?? state.owner) == current.owner
    }

    func status(of id: MeetingID) -> Status? { state.meetings[id.description]?.state }

    func start() async {
        guard timer == nil else { return }
        await library.observeLocalChanges { [weak self] id, deleted in
            Task { @MainActor in self?.meetingChanged(id, deleted: deleted) }
        }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                guard let self else { return }
                if NSApp?.isActive == true { trigger() }
            }
        }
        trigger()
    }

    func accountChanged() { trigger() }

    // The relay only signals a change. The normal pull validates and advances the persisted cursor.
    @ObservationIgnored private var lastSignal: (generation: Int, cursor: Int64)?
    func remoteChanges(through cursor: Int64, owner: String) {
        guard owner == state.owner, owner == access()?.owner, cursor > state.cursor else { return }
        if let lastSignal, lastSignal.generation == accountGeneration, lastSignal.cursor >= cursor { return }
        lastSignal = (accountGeneration, cursor)
        trigger()
    }

    private struct ActiveAccount: Codable { let owner: String? }

    private func accountFile(_ owner: String) -> URL {
        let component = owner.utf8.map { byte in
            switch byte {
            case 45, 48...57, 65...90, 95, 97...122: String(UnicodeScalar(byte))
            default: String(format: "%%%02X", byte)
            }
        }.joined()
        return file.deletingLastPathComponent().appending(path: "cloud-sync-\(component).json")
    }

    private func saveActiveAccount(_ owner: String) throws {
        try JSONEncoder().encode(ActiveAccount(owner: owner)).write(to: file, options: .atomic)
    }

    private func prepareAccount() -> Bool {
        guard let current = access() else { return false }
        do {
            let foreign = folders.folders.filter { $0.cloud && ($0.cloudOwner ?? state.owner) != current.owner }
            if state.owner != current.owner {
                accountGeneration += 1
                run?.cancel()
                let destination = accountFile(current.owner)
                var next = FileManager.default.fileExists(atPath: destination.path)
                    ? try JSONDecoder().decode(State.self, from: Data(contentsOf: destination)) : State()
                next.owner = current.owner
                if let prior = state.owner {
                    var detached = Set(foreign.filter { ($0.cloudOwner ?? prior) == prior }.map(\.id))
                    detached.formUnion(state.folders.compactMap { $0.value.name == nil ? UUID(uuidString: $0.key) : nil })
                    state.detachedFolders = (state.detachedFolders ?? []).union(detached)
                    state.folders.removeAll()
                    state.meetings.removeAll()
                    state.knownFolders.removeAll()
                    state.folderStamps = nil
                    state.pendingPulls = nil
                    state.cursor = 0
                    try save()
                }
                for folder in foreign {
                    guard folders.applyCloudFolder(.init(id: folder.id, name: folder.name)) else { throw SyncError.persistence }
                }
                state = next
                try save()
                try saveActiveAccount(current.owner)
                clearNotice()
                revision += 1
            }
            for folder in folders.folders where folder.cloud && folder.cloudOwner != current.owner {
                let migrated = folder.cloudOwner == nil && !foreign.contains(folder)
                guard folders.applyCloudFolder(.init(id: folder.id, name: folder.name, cloud: migrated,
                                                     cloudOwner: migrated ? current.owner : nil)) else { throw SyncError.persistence }
            }
            return true
        } catch { report(.network); return false }
    }

    private func clearNotice() {
        if let notice, folders.errorMessage == notice.message { folders.errorMessage = nil }
        notice = nil
    }

    func trigger() {
        debounce?.cancel()
        guard access() != nil else {
            accountGeneration += 1
            run?.cancel()
            clearNotice()
            return
        }
        guard prepareAccount() else { return }
        if run != nil { followUp = true; return }
        runGeneration = accountGeneration
        run = Task { [weak self] in
            guard let self else { return }
            defer {
                run = nil
                if followUp { trigger() }
            }
            repeat {
                followUp = false
                guard let current = access() else { return }
                clearNotice()
                do { try await synchronize(current.owner) }
                catch is CancellationError { return }
                catch CollabError.notSignedIn { return }
                catch { report(.network) }
            } while followUp && !Task.isCancelled
        }
    }

    func waitForIdle() async { while let task = run { await task.value } }

    private func schedule() {
        guard access()?.owner == state.owner, state.owner != nil else { return }
        if run != nil { followUp = true; return }
        debounce?.cancel()
        guard let debounceDelay else { return }
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: debounceDelay) } catch { return }
            self?.debounce = nil
            self?.trigger()
        }
    }

    private func save() throws {
        guard let owner = state.owner else { return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: accountFile(owner), options: .atomic)
    }

    private func report(_ notice: Notice) {
        if self.notice == notice { return }
        self.notice = notice
        folders.errorMessage = notice.message
    }

    private func storeLocalChange() {
        do { try save() } catch { report(.network) }
        schedule()
    }

    private func foldersChanged(_ edits: [MeetingFolders.FolderChange], moves: [MeetingFolders.Move]) {
        guard prepareAccount(), let owner = state.owner else { return }
        let time = now()
        for edit in edits {
            guard let id = edit.after?.id ?? edit.before?.id, edit.before?.cloudOwner == owner || edit.after?.cloudOwner == owner else { continue }
            if edit.after?.cloudOwner == owner { state.detachedFolders?.remove(id) }
            let key = id.uuidString
            let baseline = max(state.folderStamps?[key]?.editedAt ?? .distantPast,
                               state.folders[key]?.editedAt ?? .distantPast)
            state.folders[key] = FolderWrite(name: edit.after?.cloud == true ? edit.after?.name : nil,
                                             editedAt: Self.nextEdit(time, after: baseline), deviceId: state.deviceId)
            if edit.before?.cloud != true, edit.after?.cloud == true, !state.knownFolders.contains(id) {
                for key in state.meetings.keys {
                    guard let uuid = UUID(uuidString: key), folders.folder(of: MeetingID(uuid)) == id else { continue }
                    state.meetings[key]?.syncedHash = nil
                    state.meetings[key]?.downloadedHash = nil
                    state.meetings[key]?.placementEditedAt = time
                }
            }
        }
        let cloud = Set(folders.folders.filter { $0.cloudOwner == owner }.map(\.id))
        let closed = Set(edits.compactMap { $0.before?.cloud == true && $0.after?.cloud != true ? $0.before?.id : nil })
        for move in moves {
            let key = move.id.description
            if let after = move.after, cloud.contains(after) {
                guard state.meetings[key]?.state != .evicted else { continue }
                var record = state.meetings[key] ?? Record()
                if record.state == .notInCloud { record.syncedHash = nil; record.downloadedHash = nil }
                if let before = move.before, cloud.contains(before), record.remoteFolder == nil,
                   record.mayExistRemotely ?? (record.version != nil) {
                    record.possibleRemoteFolders = (record.possibleRemoteFolders ?? []).union([before])
                }
                record.removal = nil
                record.acknowledgedRemoval = nil
                record.placementEditedAt = time
                record.state = .pending
                state.meetings[key] = record
            } else if let before = move.before, cloud.contains(before), !closed.contains(before) {
                markRemoval(move.id, reason: .moved, at: time)
            }
        }
        storeLocalChange()
    }

    /// Keep track only of IDs already known to this account's agent service. The meeting
    /// itself can stay local while its interaction history needs deletion on the server.
    func noteAgentActivity(_ id: MeetingID, owner: String) {
        guard owner == state.owner, owner == access()?.owner, state.agentMeetings?.contains(id.description) != true else { return }
        if state.agentMeetings == nil { state.agentMeetings = [] }
        state.agentMeetings?.insert(id.description)
        do { try save() } catch { report(.network) }
    }

    private func meetingChanged(_ id: MeetingID, deleted: Bool) {
        guard prepareAccount() else { return }
        let key = id.description
        if deleted, state.agentMeetings?.remove(key) != nil {
            var record = state.meetings[key] ?? Record()
            record.mayExistRemotely = true
            state.meetings[key] = record
            markRemoval(id, reason: .deleted, at: now())
            storeLocalChange()
        } else if deleted, isCloud(folders.folder(of: id)) || state.meetings[key]?.removal == .moved {
            markRemoval(id, reason: .deleted, at: now())
            storeLocalChange()
        } else if !deleted, isCloud(folders.folder(of: id)) {
            if state.meetings[key]?.state == .synced {
                state.meetings[key]?.state = .pending
                storeLocalChange()
            } else { schedule() }
        }
    }

    private func todoChanged(_ key: String) {
        guard prepareAccount(), let prefix = key.split(separator: "#", maxSplits: 1).first,
              let uuid = UUID(uuidString: String(prefix)), isCloud(folders.folder(of: MeetingID(uuid))) else { return }
        var record = state.meetings[uuid.uuidString] ?? Record()
        record.todoEditedAt = now()
        if record.state == .synced { record.state = .pending }
        state.meetings[uuid.uuidString] = record
        storeLocalChange()
    }

    private func markRemoval(_ id: MeetingID, reason: Reason, at time: Date) {
        let key = id.description
        guard var record = state.meetings[key] else { return }
        if record.state == .evicted {
            guard reason == .deleted else { return }
        } else {
            guard record.mayExistRemotely ?? (record.version != nil) else { return }
        }
        record.removal = reason
        let baseline = max(record.editedAt ?? .distantPast, record.candidate?.editedAt ?? .distantPast,
                           record.placementEditedAt ?? .distantPast)
        record.placementEditedAt = Self.nextEdit(time, after: baseline)
        state.meetings[key] = record
    }

    private func isCloud(_ folder: UUID?) -> Bool {
        folders.folders.contains { $0.id == folder && $0.cloud && $0.cloudOwner == state.owner }
    }

    private func synchronize(_ owner: String) async throws {
        let names = await names()
        try validate(owner)
        try await pull(owner, names: names)
        var stale = false
        var putAllowed = access()?.limit ?? 0 > 0
        for folder in folders.folders where isCloud(folder.id) && !state.knownFolders.contains(folder.id) {
            if state.folders[folder.id.uuidString] == nil {
                state.folders[folder.id.uuidString] = FolderWrite(name: folder.name, editedAt: now(), deviceId: state.deviceId)
            }
        }
        try save()
        for (key, write) in state.folders.sorted(by: { $0.key < $1.key }) where write.name != nil {
            guard putAllowed, access()?.limit ?? 0 > 0, state.folders[key] == write else { continue }
            do { try await pushFolder(key, write: write, owner: owner) }
            catch SyncError.stale { stale = true }
            catch SyncError.plan { putAllowed = false; report(.plan) }
            catch { try handleItemError(error, owner: owner) }
        }
        for (key, record) in state.meetings.sorted(by: { $0.key < $1.key }) where record.removal != nil {
            guard state.meetings[key] == record else { continue }
            do { try await pushRemoval(key, record: record, owner: owner) }
            catch SyncError.stale { stale = true }
            catch { try handleItemError(error, owner: owner) }
        }
        if putAllowed, access()?.limit ?? 0 > 0, folders.folders.contains(where: { isCloud($0.id) }) {
            let meetings = try await library.list()
            try validate(owner)
            for meeting in meetings where meeting.status == .completed {
                guard putAllowed, access()?.limit ?? 0 > 0, let folder = folders.folder(of: meeting.id),
                      isCloud(folder), state.knownFolders.contains(folder), state.pendingPulls?[meeting.id.description] == nil else { continue }
                do { try await push(meeting.id, folder: folder, owner: owner, names: names) }
                catch SyncError.stale { stale = true }
                catch SyncError.plan { putAllowed = false; report(.plan) }
                catch { try handleItemError(error, owner: owner) }
            }
        }
        for (key, write) in state.folders.sorted(by: { $0.key < $1.key }) where write.name == nil {
            guard state.folders[key] == write, let id = UUID(uuidString: key), !hasPendingMove(from: id) else { continue }
            do { try await pushFolder(key, write: write, owner: owner) }
            catch SyncError.stale { stale = true }
            catch { try handleItemError(error, owner: owner) }
        }
        if stale { try await pull(owner, names: names) }
    }

    private func handleItemError(_ error: Error, owner: String) throws {
        try validate(owner)
        if error is CancellationError || (error as? CollabError) == .notSignedIn { throw error }
        report(.network)
    }

    private func hasPendingMove(from folder: UUID) -> Bool {
        state.meetings.contains { key, record in
            guard record.remoteFolder == folder || record.possibleRemoteFolders?.contains(folder) == true,
                  let uuid = UUID(uuidString: key) else { return false }
            let destination = folders.folder(of: MeetingID(uuid))
            return record.removal != nil || (destination != folder && isCloud(destination))
        }
    }

    private func pushFolder(_ key: String, write: FolderWrite, owner: String) async throws {
        let deleting = write.name == nil
        let response = try await call(deleting ? "DELETE" : "PUT", ["folders", key], owner: owner,
                                      body: Self.encoder().encode(write))
        if response.1 == 409, errorCode(response) == "stale" { throw SyncError.stale }
        if !deleting || response.1 != 404 { try check(response) }
        if let id = UUID(uuidString: key) {
            if deleting { forgetCloudFolder(id) }
            else { state.knownFolders.insert(id) }
        }
        state.folderStamps = (state.folderStamps ?? [:]).merging([key: .init(editedAt: write.editedAt, deviceId: write.deviceId)],
                                                               uniquingKeysWith: max)
        if state.folders[key] == write { state.folders[key] = nil }
        try save()
    }

    private func pushRemoval(_ key: String, record: Record, owner: String) async throws {
        guard let reason = record.removal, let time = record.placementEditedAt else { return }
        let response = try await call("DELETE", ["meetings", key], owner: owner,
                                      body: Self.encoder().encode(Deletion(editedAt: time, deviceId: state.deviceId, reason: reason)))
        if response.1 == 409, errorCode(response) == "stale" { throw SyncError.stale }
        if response.1 != 404 { try check(response) }
        if state.meetings[key] == record {
            state.meetings[key] = Record(editedAt: time, acknowledgedRemoval: reason, mayExistRemotely: false)
        } else {
            state.meetings[key]?.remoteFolder = nil
            state.meetings[key]?.possibleRemoteFolders = nil
            state.meetings[key]?.syncedHash = nil
            state.meetings[key]?.downloadedHash = nil
        }
        try save()
    }

    private func notifyReady(_ key: String, owner: String) async throws {
        guard let service = http as? any MbotHTTP, let current = state.meetings[key],
              current.state == .synced, let hash = current.syncedHash, current.readyHash != hash else { return }
        let body = try JSONEncoder().encode(["revision": hash])
        let result = try await service.mbotRequest("POST", path: ["mac", "meetings", key, "transcript-ready"],
                                                   query: [], body: body, owner: owner)
        try validate(owner)
        try check(result)
        if state.meetings[key]?.syncedHash == hash {
            state.meetings[key]?.readyHash = hash
            try save()
        }
    }

    private func push(_ id: MeetingID, folder: UUID, owner: String, names: [PersonID: String]) async throws {
        let local = try await library.indexRecord(id)
        try validate(owner)
        guard let local, local.meeting.status == .completed, access()?.limit ?? 0 > 0,
              !busy(id), !failed(id), folders.folder(of: id) == folder, isCloud(folder) else { return }
        let key = id.description
        var previous = state.meetings[key] ?? Record()
        guard previous.state != .evicted, previous.state != .notInCloud, previous.removal == nil else { return }
        let payload = payload(local.meeting, folder: folder, names: names)
        guard let candidate = try candidate(for: payload, modified: local.modified, record: previous) else {
            if previous.version != nil, previous.state != .synced || previous.candidate != nil {
                state.meetings[key]?.state = .synced
                state.meetings[key]?.candidate = nil
                try save()
            }
            try await notifyReady(key, owner: owner)
            return
        }
        if previous.state == .tooLarge && previous.candidate == candidate {
            if notice == nil { report(.tooLarge) }
            return
        }
        let upload = Upload(folderId: folder, editedAt: candidate.editedAt, deviceId: state.deviceId, title: payload.view.title,
                            startedAt: local.meeting.metadata.startedAt, duration: payload.view.duration, doc: payload.doc, view: payload.view)
        let alreadyPossible = previous.possibleRemoteFolders?.contains(folder) == true
        previous.possibleRemoteFolders = (previous.possibleRemoteFolders ?? []).union([folder])
        previous.candidate = candidate
        previous.state = .pending
        previous.mayExistRemotely = true
        state.meetings[key] = previous
        try save()
        let response = try await call("PUT", ["meetings", key], owner: owner,
                                      body: Self.gzip(Self.encoder().encode(upload)), gzip: true)
        let current = state.meetings[key] ?? Record()
        switch (response.1, errorCode(response)) {
        case (200, _):
            var result = current
            result.version = try Self.decoder().decode(Version.self, from: response.0).version
            result.editedAt = candidate.editedAt
            result.syncedHash = candidate.hash
            result.downloadedHash = nil
            result.remoteFolder = folder
            result.possibleRemoteFolders = nil
            if current == previous { result.state = .synced; result.candidate = nil }
            state.meetings[key] = result
        case (409, "stale"):
            if !alreadyPossible { state.meetings[key]?.possibleRemoteFolders?.remove(folder) }
            throw SyncError.stale
        case (409, "storage_full"), (413, _):
            let tooLarge = response.1 == 413
            if !alreadyPossible { state.meetings[key]?.possibleRemoteFolders?.remove(folder) }
            if current == previous {
                state.meetings[key]?.state = tooLarge ? .tooLarge : .notInCloud
                let possible = state.meetings[key]?.possibleRemoteFolders?.isEmpty == false
                state.meetings[key]?.mayExistRemotely = current.version != nil || possible
            }
            report(tooLarge ? .tooLarge : .storage)
        case (409, "evicted"):
            state.meetings[key]?.state = .evicted
        default: try check(response)
        }
        try save()
        if response.1 == 200 { try await notifyReady(key, owner: owner) }
    }

    private func pull(_ owner: String, names: [PersonID: String]) async throws {
        var cursor = state.cursor
        var folderChanges: [UUID: FolderChange] = [:]
        var pending = state.pendingPulls ?? [:]
        while true {
            let response = try await call("GET", ["changes"], owner: owner,
                                          query: [.init(name: "since", value: String(cursor)), .init(name: "limit", value: "200")])
            if response.1 == 403 {
                cursor = state.cursor
                folderChanges.removeAll()
                pending = state.pendingPulls ?? [:]
                break
            }
            try check(response)
            let page = try Self.decoder().decode(Changes.self, from: response.0)
            guard page.cursor >= cursor, !page.hasMore || page.cursor > cursor else { throw SyncError.response }
            for change in page.folders { folderChanges[change.id] = change }
            for change in page.meetings { pending[change.id.description] = change }
            cursor = page.cursor
            if !page.hasMore { break }
        }
        var changed = false
        do {
            for (id, change) in folderChanges.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                changed = try applyFolder(id, change: change, owner: owner) || changed
            }
            state.pendingPulls = pending
            state.cursor = cursor
            try save()
            for (key, change) in pending.sorted(by: { $0.key < $1.key }) {
                do {
                    switch try await applyMeeting(change, owner: owner, names: names) {
                    case .retry: continue
                    case .applied: changed = true
                    case .ignore: break
                    }
                    state.pendingPulls?[key] = nil
                    try save()
                } catch { try handleItemError(error, owner: owner) }
            }
        } catch {
            if changed { revision += 1; await refresh() }
            throw error
        }
        if changed { revision += 1; await refresh() }
        try validate(owner)
    }

    private func applyFolder(_ id: UUID, change: FolderChange, owner: String) throws -> Bool {
        let key = id.uuidString
        let remote = Stamp(editedAt: change.editedAt, deviceId: change.deviceId)
        if let accepted = state.folderStamps?[key], accepted > remote { return false }
        if let pending = state.folders[key], Stamp(editedAt: pending.editedAt, deviceId: pending.deviceId) > remote { return false }
        let prior = folders.folders.first { $0.id == id }
        state.folderStamps = (state.folderStamps ?? [:]).merging([key: remote], uniquingKeysWith: max)
        if state.detachedFolders?.contains(id) == true { return false }
        state.folders[key] = nil
        if change.deleted == true {
            if let prior, prior.cloudOwner == owner {
                guard folders.applyCloudFolder(.init(id: id, name: prior.name)) else { throw SyncError.persistence }
            }
            forgetCloudFolder(id)
            return prior?.cloudOwner == owner
        }
        guard let name = change.name, prior == nil || prior?.cloudOwner == owner || state.knownFolders.contains(id) else { return false }
        let unique = folders.uniqueName(name, id: id)
        let folder = MeetingFolders.Folder(id: id, name: unique, cloud: true, cloudOwner: owner)
        if prior != folder {
            guard folders.applyCloudFolder(folder) else { throw SyncError.persistence }
        }
        state.knownFolders.insert(id)
        return prior != folder
    }

    private func forgetCloudFolder(_ id: UUID) {
        state.knownFolders.remove(id)
        for key in state.meetings.keys {
            guard let uuid = UUID(uuidString: key), folders.folder(of: MeetingID(uuid)) == id else { continue }
            state.meetings[key]?.syncedHash = nil
            state.meetings[key]?.downloadedHash = nil
            state.meetings[key]?.candidate = nil
            state.meetings[key]?.state = .pending
        }
    }

    private enum PullResult { case retry, applied, ignore }

    private func applyMeeting(_ change: MeetingChange, owner: String, names: [PersonID: String]) async throws -> PullResult {
        let id = change.id, key = id.description
        let local = try await library.indexRecord(id)
        try validate(owner)
        var record = state.meetings[key] ?? Record()
        if let version = record.version, version >= change.version { return .ignore }
        let placement = folders.folder(of: id)
        if local != nil, record.version == nil, record.mayExistRemotely != true, record.acknowledgedRemoval == nil,
           record.applyingVersion == nil, !isCloud(placement) { return .ignore }
        let remote = Stamp(editedAt: change.editedAt, deviceId: change.deviceId)
        if let reason = change.reason, change.deleted == true, reason == record.acknowledgedRemoval,
           let time = record.editedAt, Stamp(editedAt: time, deviceId: state.deviceId) == remote {
            record.acknowledgedRemoval = nil
            record.version = change.version
            state.meetings[key] = record
            return .ignore
        }
        if busy(id) { return .retry }
        let resumingWrite = record.applyingVersion == change.version
            && local.map { Self.milliseconds($0.modified) == Self.milliseconds(change.editedAt) } == true
        let write: Date?
        if record.removal != nil {
            write = record.placementEditedAt
        } else if resumingWrite {
            write = nil
        } else if let local, let placement, isCloud(placement) {
            let next = try candidate(for: payload(local.meeting, folder: placement, names: names), modified: local.modified, record: record)
            if record.state != .tooLarge { record.candidate = next }
            state.meetings[key] = record
            write = next?.editedAt
        } else {
            write = record.applyingVersion == nil ? nil : local?.modified
        }
        if change.evicted != true || change.deleted == true {
            if let write, Stamp(editedAt: write, deviceId: state.deviceId) > remote { return .ignore }
        }
        let closed = placement != nil && !isCloud(placement) && placement == change.folderId
        if let action = Self.tombstone(deleted: change.deleted == true, evicted: change.evicted == true,
                                       reason: change.reason, folderClosed: closed) {
            if action == .delete {
                if let local {
                    guard try await remove(id, local.modified) else { return .retry }
                    try validate(owner)
                }
                guard folders.applyCloudPlacement(id, folder: nil) else { throw SyncError.persistence }
            } else if action == .unfile, placement != nil {
                guard folders.applyCloudPlacement(id, folder: nil) else { throw SyncError.persistence }
            }
            state.meetings[key] = Record(version: change.version, editedAt: change.editedAt,
                                         state: action == .evict ? .evicted : .pending, mayExistRemotely: false)
            return .applied
        }
        guard let folder = change.folderId else { return .ignore }
        let replacingLocal = local != nil || record.removal != nil
        guard canApplyMeeting(in: folder, replacingLocal: replacingLocal) else { return .ignore }
        let response = try await call("GET", ["meetings", key], owner: owner)
        if response.1 == 403 || response.1 == 404 { return .retry }
        try check(response)
        let received = try Self.decoder().decode(Download.self, from: response.0)
        guard received.version == change.version else { return .retry }
        guard received.folderId == folder, received.doc.meeting.id == id,
              received.doc.meeting.status == .completed else { throw SyncError.response }
        guard canApplyMeeting(in: folder, replacingLocal: replacingLocal), !busy(id),
              record == (state.meetings[key] ?? Record()) else { return .retry }
        record.applyingVersion = change.version
        state.meetings[key] = record
        try save()
        guard try await library.restoreCloudDocument(received.doc.meeting, editedAt: received.editedAt, replacing: local?.modified) else { return .retry }
        try validate(owner)
        guard canApplyMeeting(in: folder, replacingLocal: replacingLocal),
              record == (state.meetings[key] ?? Record()) else { return .retry }
        let destination = folders.folders.contains { $0.id == folder } ? folder : nil
        guard folders.applyCloudPlacement(id, folder: destination) else { throw SyncError.persistence }
        try restoreTodos(received.doc)
        // GET returns the document, not the accepted web view. Keep a separate local baseline.
        guard let stored = try await library.indexRecord(id) else { return .retry }
        try validate(owner)
        guard record == (state.meetings[key] ?? Record()),
              Self.timestamp(stored.modified) == Self.timestamp(received.editedAt) else { return .retry }
        let rendered = payload(stored.meeting, folder: folder, names: names)
        state.meetings[key] = Record(version: received.version, editedAt: received.editedAt,
                                     downloadedHash: try Self.hash(rendered), remoteFolder: folder,
                                     state: .synced, mayExistRemotely: true)
        return .applied
    }

    private func canApplyMeeting(in folder: UUID, replacingLocal: Bool) -> Bool {
        if isCloud(folder) { return true }
        guard replacingLocal, state.knownFolders.contains(folder), let write = state.folders[folder.uuidString] else { return false }
        return write.name == nil
    }

    private func restoreTodos(_ doc: CloudSyncDocument) throws {
        let id = doc.meeting.id
        let items = doc.meeting.outputs.summary?.actionItems ?? []
        let done = Set(doc.todoDone)
        let active = Set(items.indices.map { TodoStatus.id(meeting: id, index: $0) })
        for key in todos.done where key.hasPrefix("\(id)#") && !active.contains(key) {
            guard todos.set(key, done: false, cloudAnchor: nil) else { throw SyncError.persistence }
        }
        for (index, item) in items.enumerated() {
            guard todos.set(TodoStatus.id(meeting: id, index: index), done: done.contains(index),
                            cloudAnchor: AssistantTaskRef.fingerprint(item)) else { throw SyncError.persistence }
        }
    }

    private func payload(_ meeting: Meeting, folder: UUID, names: [PersonID: String]) -> Payload {
        let snapshot = todos.snapshot
        let done = (meeting.outputs.summary?.actionItems ?? []).enumerated().compactMap { index, item -> Int? in
            let key = TodoStatus.id(meeting: meeting.id, index: index)
            guard snapshot.done.contains(key), snapshot.anchorMarks[key] != false,
                  snapshot.anchors[key].map({ $0 == AssistantTaskRef.fingerprint(item) }) != false else { return nil }
            return index
        }
        return Payload(folderId: folder, doc: CloudSyncDocument(meeting: meeting.cloudDocument(names: names), todoDone: done),
                       view: CloudSyncView(meeting, done: Set(done), names: names, me: me()))
    }

    private func candidate(for payload: Payload, modified: Date, record: Record) throws -> Candidate? {
        let hash = try Self.hash(payload)
        guard hash != record.syncedHash, hash != record.downloadedHash else { return nil }
        let localEdit = max(modified, record.todoEditedAt ?? .distantPast, record.placementEditedAt ?? .distantPast)
        if let prior = record.candidate, prior.hash == hash, localEdit <= prior.editedAt {
            return Candidate(hash: hash, modified: modified, editedAt: prior.editedAt)
        }
        let baseline = max(record.editedAt ?? .distantPast, record.candidate?.editedAt ?? .distantPast)
        let time = Self.milliseconds(localEdit) > Self.milliseconds(baseline) ? localEdit : Self.nextEdit(now(), after: baseline)
        return Candidate(hash: hash, modified: modified, editedAt: time)
    }

    private static func nextEdit(_ time: Date, after baseline: Date) -> Date {
        if milliseconds(time) > milliseconds(baseline) { return time }
        return Date(timeIntervalSince1970: (milliseconds(baseline) + 1) / 1_000)
    }

    private nonisolated static func milliseconds(_ date: Date) -> Double {
        let raw = date.timeIntervalSince1970 * 1_000
        let nearest = raw.rounded()
        return abs(raw - nearest) < 0.0005 ? nearest : raw.rounded(.down)
    }

    private nonisolated static func timestamp(_ date: Date) -> String {
        let millis = milliseconds(date)
        let seconds = (millis / 1_000).rounded(.down)
        let whole = Date.ISO8601FormatStyle().format(Date(timeIntervalSince1970: seconds))
        return whole.dropLast() + String(format: ".%03dZ", Int(millis - seconds * 1_000))
    }

    static func tombstone(deleted: Bool, evicted: Bool, reason: Reason?, folderClosed: Bool) -> Tombstone? {
        guard deleted else { return evicted ? .evict : nil }
        switch reason {
        case .deleted: return .delete
        case .moved: return folderClosed ? .keep : .unfile
        case nil: return .keep
        }
    }

    private func validate(_ owner: String) throws {
        try Task.checkCancellation()
        guard access()?.owner == owner, state.owner == owner, runGeneration == accountGeneration else { throw CancellationError() }
    }

    private func call(_ method: String, _ path: [String], owner: String, query: [URLQueryItem] = [],
                      body: Data? = nil, gzip: Bool = false) async throws -> (Data, Int) {
        try validate(owner)
        let result = try await http.syncRequest(method, path: path, query: query, body: body, gzip: gzip, owner: owner)
        try validate(owner)
        return result
    }

    private func errorCode(_ result: (Data, Int)) -> String? {
        guard result.1 >= 400 else { return nil }
        return (try? JSONDecoder().decode(Failure.self, from: result.0))?.error
    }

    private func check(_ result: (Data, Int)) throws {
        if result.1 == 403, errorCode(result) == "plan_required" { throw SyncError.plan }
        guard (200..<300).contains(result.1) else { throw SyncError.response }
    }

    private static func hash(_ payload: Payload) throws -> String {
        let bytes = try encoder().encode(payload)
        let canonical = payload.doc.meeting.cloudDocumentHasUnorderedFields ? try normalizeUnorderedDocumentFields(bytes) : bytes
        return SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeUnorderedDocumentFields(_ bytes: Data) throws -> Data {
        guard var payload = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              var doc = payload["doc"] as? [String: Any], var meeting = doc["meeting"] as? [String: Any]
        else { throw SyncError.persistence }
        if let words = meeting["pendingPlaybackWords"] as? [[String: Any]] {
            let encoded = try words.map { (try JSONSerialization.data(withJSONObject: $0, options: .sortedKeys), $0) }
            meeting["pendingPlaybackWords"] = encoded.sorted { $0.0.lexicographicallyPrecedes($1.0) }.map(\.1)
        }
        for key in ["deletedSpeakerRanges", "deletedSpeakerSharedRanges"] {
            // Codable represents a dictionary keyed by Track as alternating key/value entries.
            if let entries = meeting[key] as? [Any] {
                meeting[key] = stride(from: 0, to: entries.count, by: 2).sorted {
                    (entries[$0] as? String ?? "") < (entries[$1] as? String ?? "")
                }.flatMap { [entries[$0], entries[$0 + 1]] }
            }
        }
        doc["meeting"] = meeting
        payload["doc"] = doc
        return try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(timestamp(date))
        }
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) { return date }
            return try Date.ISO8601FormatStyle().parse(value)
        }
        return decoder
    }

    static func gzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw SyncError.persistence }
        defer { deflateEnd(&stream) }
        return try data.withUnsafeBytes { source in
            guard let count = uInt(exactly: source.count) else { throw SyncError.persistence }
            stream.avail_in = count
            stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 32_768)
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { target in
                    stream.next_out = target.baseAddress
                    stream.avail_out = uInt(target.count)
                    return deflate(&stream, Z_FINISH)
                }
                result.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
                if status == Z_STREAM_END { return result }
                guard status == Z_OK else { throw SyncError.persistence }
            }
        }
    }
}
