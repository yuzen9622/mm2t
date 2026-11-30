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
    enum Status: String, Codable { case synced, pending, notInCloud, evicted }
    enum Reason: String, Codable { case moved, deleted }
    enum Tombstone { case keep, unfile, delete, evict }
    struct Access: Equatable { let owner: String; let limit: Int }
    struct Record: Codable, Equatable {
        var version: Int?
        var editedAt: Date?
        var syncedHash: String?
        var state: Status = .pending
        var todoEditedAt: Date?
        var placementEditedAt: Date?
        var removal: Reason?
        var acknowledgedRemoval: Reason?
        var mayExistRemotely: Bool?
    }
    private struct FolderWrite: Codable, Equatable {
        let name: String?
        let editedAt: Date
        let deviceId: UUID
    }
    private struct State: Codable {
        var deviceId = UUID()
        var owner: String?
        var cursor: Int64 = 0
        var meetings: [String: Record] = [:]
        var folders: [String: FolderWrite] = [:]
        var knownFolders: Set<UUID> = []

    }
    private struct FolderChange: Decodable {
        let id: UUID
        let name: String?
        let editedAt: Date
        let deleted: Bool?
    }
    private struct MeetingChange: Decodable {
        let id: MeetingID
        let folderId: UUID?
        let editedAt: Date
        let version: Int
        let deleted: Bool?
        let evicted: Bool?
        let reason: Reason?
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
    private struct Deletion: Encodable { let editedAt: Date; let deviceId: UUID; let reason: Reason }
    private struct Payload: Encodable {
        let folderId: UUID
        let doc: CloudSyncDocument
        let view: CloudSyncView
    }
    private struct Upload: Encodable {
        let folderId: UUID
        let editedAt: Date
        let deviceId: UUID
        let title: String
        let startedAt: Date
        let duration: Int
        let doc: CloudSyncDocument
        let view: CloudSyncView
    }
    private enum SyncError: Error { case response, persistence, plan }
    enum Notice: Equatable {
        case plan, storage, network
        var message: String {
            switch self {
            case .plan: String(localized: "Your plan doesn't include cloud sync", bundle: .main)
            case .storage: String(localized: "Cloud storage is full; this meeting wasn't uploaded", bundle: .main)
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
    private let now: () -> Date
    private var state: State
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
         refresh: @escaping () async -> Void, now: @escaping () -> Date = { Date() }) throws {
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
        self.now = now
        state = FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) : State()
        folders.onChange = { [weak self] in self?.foldersChanged($0, moves: $1) }
        todos.onLocalChange = { [weak self] in self?.todoChanged($0) }
    }

    var canEnable: Bool { permitted != nil }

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

    func accountChanged() {
        if permitted == nil {
            debounce?.cancel()
            run?.cancel()
            if folders.errorMessage == notice?.message { folders.errorMessage = nil }
            notice = nil
        } else { trigger() }
    }

    private var permitted: Access? {
        guard let access = access(), access.limit > 0, state.owner == nil || state.owner == access.owner else { return nil }
        return access
    }

    func trigger() {
        guard permitted != nil else { return }
        debounce?.cancel()
        if run != nil { followUp = true; return }
        run = Task { [weak self] in
            guard let self else { return }
            defer {
                run = nil
                if followUp { trigger() }
            }
            repeat {
                followUp = false
                guard let access = permitted else { return }
                let oldMessage = notice?.message
                notice = nil
                do {
                    try await synchronize(access.owner)
                    if notice == nil, let oldMessage, folders.errorMessage == oldMessage { folders.errorMessage = nil }
                }
                catch is CancellationError { return }
                catch CollabError.notSignedIn { return }
                catch SyncError.plan { report(.plan) }
                catch { report(.network) }
            } while followUp && !Task.isCancelled
        }
    }

    func waitForIdle() async { await run?.value }

    private func schedule() {
        guard permitted != nil else { return }
        if run != nil { followUp = true; return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.debounce = nil
            self?.trigger()
        }
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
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
        let time = now()
        if state.owner == nil { state.owner = permitted?.owner }
        for edit in edits {
            guard let id = edit.after?.id ?? edit.before?.id, edit.before?.cloud == true || edit.after?.cloud == true else { continue }
            state.folders[id.uuidString] = FolderWrite(name: edit.after?.cloud == true ? edit.after?.name : nil,
                                                      editedAt: time, deviceId: state.deviceId)
            if edit.before?.cloud != edit.after?.cloud {
                for key in state.meetings.keys {
                    guard let uuid = UUID(uuidString: key), folders.folder(of: MeetingID(uuid)) == id else { continue }
                    state.meetings[key]?.syncedHash = nil
                    state.meetings[key]?.placementEditedAt = time
                }
            }
        }
        let cloud = Set(folders.folders.filter(\.cloud).map(\.id))
        let closed = Set(edits.compactMap { $0.before?.cloud == true && $0.after?.cloud != true ? $0.before?.id : nil })
        for move in moves {
            let key = move.id.description
            if let after = move.after, cloud.contains(after) {
                guard state.meetings[key]?.state != .evicted else { continue }
                var record = state.meetings[key] ?? Record()
                if record.state == .notInCloud { record.syncedHash = nil }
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

    private func meetingChanged(_ id: MeetingID, deleted: Bool) {
        let key = id.description
        if deleted, isCloud(folders.folder(of: id)) || state.meetings[key]?.removal == .moved {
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
        guard let prefix = key.split(separator: "#", maxSplits: 1).first,
              let uuid = UUID(uuidString: String(prefix)), isCloud(folders.folder(of: MeetingID(uuid))) else { return }
        var record = state.meetings[uuid.uuidString] ?? Record()
        record.todoEditedAt = now()
        if record.state == .synced { record.state = .pending }
        state.meetings[uuid.uuidString] = record
        storeLocalChange()
    }

    private func markRemoval(_ id: MeetingID, reason: Reason, at time: Date) {
        let key = id.description
        guard var record = state.meetings[key], record.state != .evicted,
              record.mayExistRemotely ?? (record.version != nil) else { return }
        record.removal = reason
        record.placementEditedAt = time
        state.meetings[key] = record
    }

    private func isCloud(_ folder: UUID?) -> Bool {
        folders.folders.contains { $0.id == folder && $0.cloud }
    }

    private func synchronize(_ owner: String) async throws {
        if state.owner == nil { state.owner = owner }
        try save()
        let names = await names()
        try await pull(owner, names: names)
        for folder in folders.folders where folder.cloud && !state.knownFolders.contains(folder.id) {
            if state.folders[folder.id.uuidString] == nil {
                state.folders[folder.id.uuidString] = FolderWrite(name: folder.name, editedAt: now(), deviceId: state.deviceId)
            }
        }
        try save()
        try await pushRemovals(owner, names: names)
        try await pushFolders(owner)
        guard folders.folders.contains(where: \.cloud) else { return }
        let meetings = try await library.list()
        for meeting in meetings where meeting.status == .completed && !busy(meeting.id) {
            guard let folder = folders.folder(of: meeting.id), isCloud(folder), state.knownFolders.contains(folder),
                  state.folders[folder.uuidString] == nil else { continue }
            try await push(meeting.id, folder: folder, owner: owner, names: names)
        }
    }

    private func pushFolders(_ owner: String) async throws {
        let writes = state.folders.sorted { left, right in
            if (left.value.name == nil) != (right.value.name == nil) { return left.value.name == nil }
            return left.key < right.key
        }
        for (id, write) in writes where state.folders[id] == write {
            let response = try await call(write.name == nil ? "DELETE" : "PUT", ["folders", id], owner: owner,
                                          body: write.name == nil ? nil : Self.encoder().encode(write))
            if response.1 == 409, errorCode(response) == "stale" {
                if state.folders[id] == write {
                    state.folders[id] = nil
                    state.cursor = 0
                    try save()
                }
                followUp = true
                continue
            }
            try check(response)
            if let uuid = UUID(uuidString: id) {
                if write.name == nil { state.knownFolders.remove(uuid) }
                else { state.knownFolders.insert(uuid) }
            }
            if state.folders[id] == write { state.folders[id] = nil }
            try save()
        }
    }

    private func pushRemovals(_ owner: String, names: [PersonID: String]) async throws {
        for (key, record) in state.meetings where record.removal != nil && state.meetings[key] == record {
            guard let uuid = UUID(uuidString: key), let reason = record.removal, let time = record.placementEditedAt else { continue }
            let response = try await call("DELETE", ["meetings", key], owner: owner,
                                          body: Self.encoder().encode(Deletion(editedAt: time, deviceId: state.deviceId, reason: reason)))
            if response.1 == 409, errorCode(response) == "stale" {
                if state.meetings[key] == record {
                    state.meetings[key]?.removal = nil
                    _ = try await download(MeetingID(uuid), owner: owner, names: names, force: true)
                    revision += 1
                    await refresh()
                }
            } else { try check(response) }
            if state.meetings[key] == record {
                var cleared = record
                cleared.removal = nil
                cleared.acknowledgedRemoval = reason
                cleared.editedAt = time
                cleared.syncedHash = nil
                cleared.version = nil
                cleared.mayExistRemotely = false
                if cleared.state != .evicted { cleared.state = .pending }
                state.meetings[key] = cleared
            }
            try save()
        }
    }

    private func push(_ id: MeetingID, folder: UUID, owner: String, names: [PersonID: String]) async throws {
        guard let local = try await library.indexRecord(id), local.meeting.status == .completed,
              !busy(id), !failed(id), folders.folder(of: id) == folder, isCloud(folder) else { return }
        let key = id.description
        var previous = state.meetings[key] ?? Record()
        guard previous.state != .evicted, previous.state != .notInCloud, previous.removal == nil else { return }
        let payload = payload(local.meeting, folder: folder, names: names)
        let hash = try Self.hash(payload)
        if previous.syncedHash == hash {
            if previous.state == .pending { state.meetings[key]?.state = .synced; try save() }
            return
        }
        let time = editedAt(local.modified, previous)
        let upload = Upload(folderId: folder, editedAt: time, deviceId: state.deviceId, title: payload.view.title,
                            startedAt: local.meeting.metadata.startedAt, duration: payload.view.duration, doc: payload.doc, view: payload.view)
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
            result.editedAt = time
            result.syncedHash = hash
            if current == previous { result.state = .synced }
            state.meetings[key] = result
        case (409, "stale"):
            if current == previous, try await download(id, owner: owner, names: names, force: true, expected: local.modified) {
                revision += 1
                await refresh()
            }
        case (409, "storage_full"), (413, _):
            if current == previous {
                state.meetings[key] = current
                state.meetings[key]?.state = .notInCloud
                state.meetings[key]?.mayExistRemotely = current.version != nil
            }
            report(.storage)
        case (409, "evicted"):
            state.meetings[key] = current
            state.meetings[key]?.state = .evicted
        default: try check(response)
        }
        try save()
    }

    private func pull(_ owner: String, names: [PersonID: String]) async throws {
        var cursor = state.cursor
        var folderChanges: [UUID: FolderChange] = [:]
        var meetingChanges: [MeetingID: MeetingChange] = [:]
        while true {
            let response = try await call("GET", ["changes"], owner: owner,
                                          query: [.init(name: "since", value: String(cursor)), .init(name: "limit", value: "200")])
            try check(response)
            let page = try Self.decoder().decode(Changes.self, from: response.0)
            guard page.cursor >= cursor, !page.hasMore || page.cursor > cursor else { throw SyncError.response }
            for change in page.folders { folderChanges[change.id] = change }
            for change in page.meetings { meetingChanges[change.id] = change }
            cursor = page.cursor
            if !page.hasMore { break }
        }
        var changed = false
        do {
            if try await apply(folderChanges, meetings: meetingChanges, owner: owner, names: names, changed: &changed) {
                state.cursor = cursor
            }
            try save()
        } catch {
            if changed { revision += 1; await refresh() }
            throw error
        }
        if changed { revision += 1; await refresh() }
    }

    private func apply(_ folderChanges: [UUID: FolderChange], meetings meetingChanges: [MeetingID: MeetingChange],
                       owner: String, names: [PersonID: String], changed: inout Bool) async throws -> Bool {
        for (id, change) in folderChanges.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            let key = id.uuidString
            if let pending = state.folders[key], pending.editedAt >= change.editedAt { continue }
            state.folders[key] = nil
            if change.deleted == true {
                state.knownFolders.remove(id)
                if let prior = folders.folders.first(where: { $0.id == id && $0.cloud }) {
                    guard folders.applyCloudFolder(.init(id: id, name: prior.name)) else { throw SyncError.persistence }
                    changed = true
                }
            } else if let name = change.name {
                let unique = Self.uniqueName(name, id: id, folders: folders.folders)
                let folder = MeetingFolders.Folder(id: id, name: unique, cloud: true)
                if !folders.folders.contains(folder) {
                    guard folders.applyCloudFolder(folder) else { throw SyncError.persistence }
                    changed = true
                }
                state.knownFolders.insert(id)
            }
        }
        var blocked = false
        for change in meetingChanges.values {
            try validate(owner)
            let id = change.id
            let key = id.description
            let local = try await library.indexRecord(id)
            try validate(owner)
            var record = state.meetings[key] ?? Record()
            if record.removal != nil {
                guard change.deleted == true || change.evicted == true,
                      Self.isNewer(change.editedAt, than: record.placementEditedAt ?? .distantPast) else { continue }
                record.removal = nil
            }
            if change.deleted == true, let reason = change.reason, reason == record.acknowledgedRemoval,
               let time = record.editedAt, Self.timestamp(time) == Self.timestamp(change.editedAt) {
                record.acknowledgedRemoval = nil
                record.version = change.version
                state.meetings[key] = record
                continue
            }
            let placement = folders.folder(of: id)
            let folderClosed = placement != nil && !isCloud(placement)
                && (placement == change.folderId || placement.map { folderChanges[$0]?.deleted == true } == true)
            if let action = Self.tombstone(deleted: change.deleted == true, evicted: change.evicted == true,
                                            reason: change.reason, folderClosed: folderClosed) {
                if busy(id), action == .delete { blocked = true; continue }
                if action != .evict, let local, Self.isNewer(editedAt(local.modified, record), than: change.editedAt) { continue }
                switch action {
                case .delete:
                    if let local {
                        guard try await remove(id, local.modified) else { blocked = true; continue }
                        changed = true
                        try validate(owner)
                    }
                    guard folders.applyCloudPlacement(id, folder: nil) else { throw SyncError.persistence }
                case .unfile:
                    if placement != nil {
                        guard folders.applyCloudPlacement(id, folder: nil) else { throw SyncError.persistence }
                        changed = true
                    }
                case .keep, .evict: break
                }
                var next = record
                next.state = action == .evict || record.state == .evicted ? .evicted : .pending
                next.version = change.version
                next.acknowledgedRemoval = nil
                next.editedAt = change.editedAt
                next.syncedHash = nil
                next.mayExistRemotely = false
                state.meetings[key] = next
                continue
            }
            if busy(id) { blocked = true; continue }
            if local == nil || (record.version != change.version && Self.shouldDownload(remote: change.editedAt,
                    local: local.map { editedAt($0.modified, record) })) {
                if let folder = change.folderId, !isCloud(folder) { continue }
                let applied = try await download(id, owner: owner, names: names)
                changed = changed || applied
            }
        }
        return !blocked
    }

    private func download(_ id: MeetingID, owner: String, names: [PersonID: String], force: Bool = false,
                          expected: Date? = nil) async throws -> Bool {
        let key = id.description
        let before = state.meetings[key] ?? Record()
        let response = try await call("GET", ["meetings", key], owner: owner)
        try check(response)
        let received = try Self.decoder().decode(Download.self, from: response.0)
        guard received.doc.meeting.id == id, received.doc.meeting.status == .completed else { throw SyncError.response }
        let local = try await library.indexRecord(id)
        try validate(owner)
        guard isCloud(received.folderId), !busy(id), before == (state.meetings[key] ?? Record()),
              expected == nil || expected == local?.modified,
              force || Self.shouldDownload(remote: received.editedAt, local: local.map { editedAt($0.modified, before) })
        else { return false }
        guard try await library.restoreCloudDocument(received.doc.meeting, editedAt: received.editedAt, replacing: local?.modified) else { return false }
        try validate(owner)
        guard isCloud(received.folderId), before == (state.meetings[key] ?? Record()) else { return true }
        guard folders.applyCloudPlacement(id, folder: received.folderId) else { throw SyncError.persistence }
        try restoreTodos(received.doc)
        guard let stored = try await library.indexRecord(id) else { return false }
        try validate(owner)
        guard before == (state.meetings[key] ?? Record()), !Self.isNewer(stored.modified, than: received.editedAt) else { return true }
        let rendered = payload(stored.meeting, folder: received.folderId, names: names)
        state.meetings[key] = Record(version: received.version, editedAt: received.editedAt,
                                     syncedHash: try Self.hash(rendered), state: .synced, mayExistRemotely: true)
        try save()
        return true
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

    private func editedAt(_ modified: Date, _ record: Record) -> Date {
        max(modified, record.todoEditedAt ?? .distantPast, record.placementEditedAt ?? .distantPast)
    }

    static func shouldDownload(remote: Date, local: Date?) -> Bool {
        guard let local else { return true }
        return !isNewer(local, than: remote)
    }

    private static func isNewer(_ date: Date, than other: Date) -> Bool {
        timestamp(date) > timestamp(other)
    }

    private nonisolated static func timestamp(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    static func tombstone(deleted: Bool, evicted: Bool, reason: Reason?, folderClosed: Bool) -> Tombstone? {
        if evicted { return .evict }
        guard deleted else { return nil }
        switch reason {
        case .deleted: return .delete
        case .moved: return folderClosed ? .keep : .unfile
        case nil: return .keep
        }
    }

    static func uniqueName(_ name: String, id: UUID, folders: [MeetingFolders.Folder]) -> String {
        var result = name
        var suffix = 2
        while folders.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(result) == .orderedSame }) {
            result = "\(name) \(suffix)"
            suffix += 1
        }
        return result
    }

    private func validate(_ owner: String) throws {
        try Task.checkCancellation()
        guard permitted?.owner == owner else { throw CancellationError() }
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
