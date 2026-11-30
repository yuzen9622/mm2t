import Foundation
@testable import MM2TApp
@testable import MM2TCore
import MM2TProviders
import Testing
import zlib

@MainActor @Suite struct CloudSyncTests {
    private struct Request: Sendable {
        let method: String
        let path: [String]
        let query: [URLQueryItem]
        let body: Data?
        let gzip: Bool
        let owner: String
    }

    private actor Server: CloudSyncHTTP {
        private(set) var requests: [Request] = []
        private var scripted: [(Data, Int)] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var entered: CheckedContinuation<Void, Never>?
        private var holdsFirstRequest = false

        func script(_ text: String, status: Int = 200) { scripted.append((Data(text.utf8), status)) }
        func script(_ data: Data, status: Int = 200) { scripted.append((data, status)) }
        func holdFirstRequest() { holdsFirstRequest = true }
        func waitUntilHeld() async {
            if gate != nil { return }
            await withCheckedContinuation { entered = $0 }
        }
        func release() { gate?.resume(); gate = nil }
        func syncRequest(_ method: String, path: [String], query: [URLQueryItem],
                         body: Data?, gzip: Bool, owner: String) async throws -> (Data, Int) {
            requests.append(Request(method: method, path: path, query: query, body: body, gzip: gzip, owner: owner))
            if holdsFirstRequest {
                holdsFirstRequest = false
                await withCheckedContinuation { gate = $0; entered?.resume(); entered = nil }
            }
            if !scripted.isEmpty { return scripted.removeFirst() }
            if path == ["changes"] { return (Data(CloudSyncTests.empty.utf8), 200) }
            throw URLError(.badServerResponse)
        }
    }

    nonisolated private static let empty = #"{"folders":[],"meetings":[],"cursor":0,"hasMore":false}"#
    private let future = "2090-12-05T12:00:00.000Z"
    private let speaker = SpeakerID("r1")
    private let person = PersonID()

    @MainActor private final class World {
        let server = Server()
        let root: URL
        let folders: MeetingFolders
        let library: MeetingLibrary
        let todos: TodoStatus
        let file: URL
        var access: CloudSync.Access?
        var sync: CloudSync!
        var reloads = 0

        init(limit: Int? = 200, names: [PersonID: String] = [:]) throws {
            root = try temporaryDirectory()
            file = root.appending(path: "cloud-sync.json")
            folders = try MeetingFolders(file: root.appending(path: "folders.json"))
            library = MeetingLibrary(root: root.appending(path: "meetings"))
            todos = TodoStatus(file: root.appending(path: "todos.json"))
            access = limit.map { .init(owner: "test-owner", limit: $0) }
            sync = try CloudSync(http: server, file: file, library: library, folders: folders, todos: todos,
                                 access: { [weak self] in self?.access }, names: { names }, me: { "本人" }, busy: { _ in false },
                                 remove: { [library] in try await library.deleteCloudDocument($0, replacing: $1) },
                                 refresh: { [weak self] in self?.reloads += 1 })
        }

        func run() async { sync.trigger(); await sync.waitForIdle() }
    }

    private func meeting(id: MeetingID = MeetingID(), title: String = "Local") throws -> Meeting {
        var meeting = Meeting(id: id, metadata: .init(title: title, startedAt: Date(timeIntervalSince1970: 1_768_000_000),
                                                     duration: 64.7, platform: .googleMeet),
                              audio: .init(micFile: "mic.wav", remoteFile: "remote.wav"), highlights: [])
        meeting.speakers = [.init(id: speaker, label: "Speaker 1", person: person,
                                  embeddings: [Embedding([0, 1])], briefEmbeddings: [Embedding([1, 0])])]
        meeting.suggestions.items = [.init(speaker: speaker, source: .voiceprint(person, similarity: 0.9))]
        let due = try #require(ActionDeadline.parse("2026-12-05", timeZoneIdentifier: "Asia/Taipei"))
        let cleaned = CleanedTranscript(paragraphs: [.init(speaker: speaker, text: "See {{speaker:me}}", sources: [])])
        meeting.outputs.cleaned = cleaned
        meeting.outputs.digests = [.init(speaker: speaker, points: [.init(text: "{{speaker:me}} memo", sources: [])])]
        meeting.outputs.summary = .init(headline: "{{speaker:r1}} meeting", decisions: [.init(text: "Ask {{speaker:r1}}", sources: [])],
                                        discussionPoints: [], actionItems: [.init(text: "Call {{speaker:me}}", owner: speaker, sources: [], due: due),
                                                                           .init(text: "Review", owner: .me, sources: [])])
        meeting.utterances = [.init(id: UtteranceID("line"), speaker: speaker, range: .init(start: 1.5, end: 3),
                                    isOverlapping: false, text: "{{speaker:r1}} here", words: [])]
        meeting.translation = .init(target: "en", source: cleaned, paragraphs: [10: "ten", 2: "two"])
        meeting.summaryMarkdown = "# Edited {{speaker:r1}}"
        meeting.perPersonMarkdown = "# Edited {{speaker:me}}"
        meeting.status = .completed
        return meeting
    }

    private func file(_ meeting: Meeting, in world: World, folder: UUID? = nil) async throws -> UUID {
        let destination = try #require(folder ?? world.folders.create("Work"))
        #expect(world.folders.setCloud(true, for: destination))
        try await world.library.save(meeting)
        #expect(world.folders.move([meeting.id: destination], origin: .manual))
        return destination
    }

    private func uploadFirst(_ meeting: Meeting, in world: World) async throws -> UUID {
        let folder = try await file(meeting, in: world)
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script(#"{"version":1}"#)
        await world.run()
        return folder
    }

    private func change(folder: UUID, meeting: MeetingID, version: Int = 2, deleted: Bool = false, evicted: Bool = false,
                        reason: String? = nil, folderDeleted: Bool = false, cursor: Int = 1, more: Bool = false) -> String {
        let fields = reason.map { #", "reason":"\#($0)""# } ?? ""
        let folders = folderDeleted ? #"{"id":"\#(folder)","editedAt":"\#(future)","deleted":true}"# : ""
        return #"{"folders":[\#(folders)],"meetings":[{"id":"\#(meeting)","folderId":"\#(folder)","editedAt":"\#(future)","version":\#(version),"deleted":\#(deleted),"evicted":\#(evicted)\#(fields)}],"cursor":\#(cursor),"hasMore":\#(more)}"#
    }

    private struct Reply: Encodable {
        let version: Int
        let editedAt: Date
        let folderId: UUID
        let doc: CloudSyncDocument
    }

    @Test func legacyFoldersJSONAndQuotaWithoutUsedDecode() throws {
        let root = try temporaryDirectory()
        let id = UUID(), file = root.appending(path: "folders.json")
        try Data(#"{"folders":[{"id":"\#(id)","name":"Old"}],"placements":[],"batches":[]}"#.utf8).write(to: file)
        let folders = try MeetingFolders(file: file)
        #expect(folders.folders == [.init(id: id, name: "Old", cloud: false)])
        #expect(folders.setCloud(true, for: id))
        #expect(try MeetingFolders(file: file).folders.first?.cloud == true)
        let encoded = #"{"name":"standard","status":"active","period":{"end":"2026-12-31T00:00:00Z"},"minutes":{"limit":300,"usedSeconds":0},"ai":{"asksUsed":0},"storedMeetings":{"limit":200}}"#
        let plan = try JSONDecoder().decode(CollabPlan.self, from: Data(encoded.utf8))
        #expect(plan.storedMeetings?.limit == 200)
        #expect(plan.storedMeetings?.used == nil)
    }

    @Test func viewUsesNamesDatesFlagsEditedMarkdownAndTranslationOrder() throws {
        let meeting = try meeting()
        let view = CloudSyncView(meeting, done: [0], names: [person: "王小明"], me: "本人")
        let object = try #require(JSONSerialization.jsonObject(with: CloudSync.encoder().encode(view)) as? [String: Any])
        #expect(object["platform"] as? String == "meet")
        #expect(object["duration"] as? Int == 65)
        #expect(object["summaryMarkdown"] as? String == "# Edited 王小明")
        #expect(object["perPersonMarkdown"] as? String == "# Edited 本人")
        #expect((object["speakers"] as? [[String: String]])?.first == ["id": "me", "name": "本人"])
        let summary = try #require(object["summary"] as? [String: Any])
        #expect(summary["decisions"] as? [String] == ["Ask 王小明"])
        let items = try #require(summary["actionItems"] as? [[String: Any]])
        #expect(items[0]["owner"] as? String == "王小明")
        #expect(items[0]["due"] as? String == "2026-12-05")
        #expect(items[0]["text"] as? String == "Call 本人")
        #expect(items[0]["done"] as? Bool == true)
        #expect(items[1]["owner"] as? String == "本人")
        #expect(items[1]["done"] as? Bool == false)
        #expect((object["translation"] as? [String: Any])?["paragraphs"] as? [String] == ["two", "ten"])
        #expect((object["transcript"] as? [[String: Any]])?.first?["text"] as? String == "王小明 here")
        var updated = meeting
        updated.outputs.cleaned = .init(paragraphs: [])
        #expect(CloudSyncView(updated, done: [], names: [:], me: "本人").translation == nil)
    }

    @Test func uploadGzipOmitsVoiceprintsAndUnchangedHashSkipsUpload() async throws {
        let world = try World(names: [person: "王小明"])
        let meeting = try meeting()
        _ = try await uploadFirst(meeting, in: world)
        #expect(world.sync.status(of: meeting.id) == .synced)
        await world.run()
        let requests = await world.server.requests
        #expect(requests.map(\.method) == ["GET", "PUT", "PUT", "GET"])
        let request = requests[2]
        #expect(request.path == ["meetings", meeting.id.description])
        #expect(request.gzip && request.owner == "test-owner")
        let body = try gunzip(#require(request.body))
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let doc = try #require(object["doc"] as? [String: Any])
        let uploaded = try #require(doc["meeting"] as? [String: Any])
        let speakers = try #require(uploaded["speakers"] as? [[String: Any]])
        #expect(speakers[0]["label"] as? String == "王小明")
        #expect((speakers[0]["embeddings"] as? [Any])?.isEmpty == true)
        #expect(speakers[0]["briefEmbeddings"] == nil)
        #expect((uploaded["suggestions"] as? [String: Any])?["items"] as? [String] == [])
        let persisted = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: world.file)) as? [String: Any])
        #expect(object["deviceId"] as? String == persisted["deviceId"] as? String)
    }

    @Test func stalePushDownloadsMeetingAndRestoresTodosWithoutAudio() async throws {
        let world = try World(names: [person: "王小明"])
        let meeting = try meeting()
        let folder = try await file(meeting, in: world)
        let remote = try self.meeting(id: meeting.id, title: "Remote")
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script(#"{"error":"stale","version":2,"editedAt":"\#(future)"}"#, status: 409)
        await world.server.script(try CloudSync.encoder().encode(Reply(version: 2, editedAt: Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(future), folderId: folder,
                                  doc: .init(meeting: remote.cloudDocument(names: [person: "王小明"]), todoDone: [1]))))
        await world.run()
        let pulled = try await world.library.meeting(meeting.id)
        #expect(pulled.metadata.title == "Remote")
        #expect(pulled.speakers[0].embeddings == meeting.speakers[0].embeddings)
        #expect(!(await world.library.hasAudio(pulled)))
        #expect(world.todos.isDone(TodoStatus.id(meeting: meeting.id, index: 1)))
        #expect(world.reloads == 1)
        #expect(await world.server.requests.last?.path == ["meetings", meeting.id.description])
        #expect(world.sync.status(of: meeting.id) == .synced)
    }

    @Test(arguments: ["storage_full", "evicted", "meeting_too_large"])
    func rejectedMeetingsDoNotRetryUntilEligibleAgain(_ code: String) async throws {
        let world = try World()
        let meeting = try meeting()
        let folder = try await file(meeting, in: world)
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script(#"{"error":"\#(code)"}"#, status: code == "meeting_too_large" ? 413 : 409)
        await world.run()
        #expect(world.sync.status(of: meeting.id) == (code == "evicted" ? .evicted : .notInCloud))
        await world.run()
        #expect(await world.server.requests.filter { $0.path.first == "meetings" }.count == 1)
        let noFolder: UUID? = nil
        world.folders.move([meeting.id: noFolder], origin: .manual)
        world.folders.move([meeting.id: folder], origin: .manual)
        await world.server.script(Self.empty)
        if code != "evicted" { await world.server.script(#"{"version":1}"#) }
        await world.run()
        #expect(await world.server.requests.filter { $0.path.first == "meetings" }.count == (code == "evicted" ? 1 : 2))
    }

    @Test func folderTombstoneTakesPrecedenceOverMovedAcrossPages() async throws {
        let world = try World()
        let meeting = try meeting()
        let folder = try await uploadFirst(meeting, in: world)
        await world.server.script(change(folder: folder, meeting: meeting.id, deleted: true, reason: "moved", more: true))
        await world.server.script(#"{"folders":[{"id":"\#(folder)","editedAt":"\#(future)","deleted":true}],"meetings":[],"cursor":2,"hasMore":false}"#)
        await world.run()
        #expect(world.folders.folders.first?.cloud == false)
        #expect(world.folders.folder(of: meeting.id) == folder)
        #expect(try await world.library.meeting(meeting.id).id == meeting.id)
        #expect(await world.server.requests.last?.query.first == URLQueryItem(name: "since", value: "1"))
    }

    @Test(arguments: ["moved", "deleted", "evicted"])
    func meetingTombstonesKeepUnfileOrDelete(_ kind: String) async throws {
        let world = try World()
        let meeting = try meeting()
        let folder = try await uploadFirst(meeting, in: world)
        await world.server.script(change(folder: folder, meeting: meeting.id, deleted: kind != "evicted", evicted: kind == "evicted",
                                        reason: kind == "evicted" ? nil : kind))
        await world.run()
        let local = try await world.library.indexRecord(meeting.id)
        #expect((local != nil) == (kind != "deleted"))
        #expect(world.folders.folder(of: meeting.id) == (kind == "evicted" ? folder : nil))
        if kind == "evicted" { #expect(world.sync.status(of: meeting.id) == .evicted) }
    }

    @Test func pullCreatesNewTextOnlyMeetingAndDeduplicatesNames() async throws {
        let world = try World()
        let local = try #require(world.folders.create("Work"))
        _ = world.folders.create("Work 2")
        let folder = UUID()
        let meeting = try meeting(title: "Downloaded")
        let time = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(future)
        await world.server.script(#"{"folders":[{"id":"\#(folder)","name":"work","editedAt":"\#(future)","deleted":false}],"meetings":[{"id":"\#(meeting.id)","folderId":"\#(folder)","version":1,"editedAt":"\#(future)"}],"cursor":1,"hasMore":false}"#)
        await world.server.script(try CloudSync.encoder().encode(Reply(version: 1, editedAt: time, folderId: folder,
                                  doc: .init(meeting: meeting.cloudDocument(names: [:]), todoDone: [0]))))
        await world.run()
        #expect(world.folders.folders.first(where: { $0.id == folder })?.name == "work 3")
        #expect(world.folders.folders.first(where: { $0.id == local })?.cloud == false)
        #expect(world.folders.folder(of: meeting.id) == folder)
        let stored = try await world.library.meeting(meeting.id)
        #expect(!(await world.library.hasAudio(stored)))
        #expect(stored.speakers[0].embeddings.isEmpty)
        #expect(world.todos.isDone(TodoStatus.id(meeting: meeting.id, index: 0)))
        #expect(await world.server.requests.map(\.method) == ["GET", "GET"])
    }

    @Test func localMoveDeleteAndStopUseDifferentRequests() async throws {
        let world = try World()
        let first = try meeting(), second = try meeting()
        let folder = try await uploadFirst(first, in: world)
        _ = try await file(second, in: world, folder: folder)
        await world.server.script(Self.empty)
        await world.server.script(#"{"version":1}"#)
        await world.run()
        await world.sync.start()
        await world.sync.waitForIdle()
        let noFolder: UUID? = nil
        #expect(world.folders.move([first.id: noFolder], origin: .manual))
        try await world.library.delete(second.id)
        // The library hands its notifications from its actor to the main actor.
        await world.server.script(Self.empty)
        await world.server.script("{}", status: 204)
        await world.server.script("{}", status: 204)
        await world.run()
        let deletes = await world.server.requests.filter { $0.method == "DELETE" }
        let reasons = try Dictionary(uniqueKeysWithValues: deletes.map { request in
            let body = try #require(request.body)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
            return (request.path.last!, json["reason"])
        })
        #expect(reasons == [first.id.description: "moved", second.id.description: "deleted"])
        #expect(world.folders.setCloud(false, for: folder))
        await world.server.script(Self.empty)
        await world.server.script("{}", status: 204)
        await world.run()
        let last = await world.server.requests.last
        #expect(last?.method == "DELETE" && last?.path == ["folders", folder.uuidString] && last?.body == nil)
        #expect(try await world.library.indexRecord(first.id) != nil)
    }

    @Test func ownMoveTombstoneDoesNotUnfileTheNewLocalPlacement() async throws {
        let world = try World()
        let meeting = try meeting()
        let cloud = try await uploadFirst(meeting, in: world)
        let local = try #require(world.folders.create("Local"))
        #expect(world.folders.move([meeting.id: local], origin: .manual))
        await world.server.script(Self.empty)
        await world.server.script("{}", status: 204)
        await world.run()
        let removal = try #require(await world.server.requests.last?.body)
        let body = try #require(JSONSerialization.jsonObject(with: removal) as? [String: String])
        let timestamp = try #require(body["editedAt"])
        await world.server.script(change(folder: cloud, meeting: meeting.id, deleted: true, reason: "moved")
            .replacingOccurrences(of: future, with: timestamp))
        await world.run()
        #expect(world.folders.folder(of: meeting.id) == local)
    }

    @Test func planRequiredStopsFurtherUploads() async throws {
        let world = try World()
        let first = try meeting(), second = try meeting()
        let folder = try await file(first, in: world)
        _ = try await file(second, in: world, folder: folder)
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script(#"{"error":"plan_required"}"#, status: 403)
        await world.run()
        #expect(world.sync.notice == .plan)
        #expect(await world.server.requests.filter { $0.path.first == "meetings" }.count == 1)
    }

    @Test func simultaneousTriggersScheduleExactlyOneFollowUp() async throws {
        let world = try World()
        await world.server.holdFirstRequest()
        world.sync.trigger()
        await world.server.waitUntilHeld()
        for _ in 0..<8 { world.sync.trigger() }
        #expect(await world.server.requests.count == 1)
        await world.server.release()
        await world.sync.waitForIdle()
        #expect(await world.server.requests.map(\.path) == [["changes"], ["changes"]])
    }

    @Test(arguments: [0, nil] as [Int?])
    func noRequestsWithoutPlanOrSignIn(_ limit: Int?) async throws {
        let world = try World(limit: limit)
        _ = try await file(meeting(), in: world)
        await world.run()
        #expect(await world.server.requests.isEmpty)
    }

    @Test func switchingAccountsNeverRepublishesAnotherAccountsFolders() async throws {
        let world = try World()
        let meeting = try meeting()
        _ = try await uploadFirst(meeting, in: world)
        let count = await world.server.requests.count
        world.access = .init(owner: "different-owner", limit: 200)
        world.sync.accountChanged()
        await world.run()
        #expect(!world.sync.canEnable)
        #expect(await world.server.requests.count == count)
    }

    @Test func newerLocalEditsDoNotGetOverwrittenByAnOlderPull() throws {
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = older.addingTimeInterval(3)
        #expect(!CloudSync.shouldDownload(remote: older, local: newer))
        #expect(CloudSync.shouldDownload(remote: newer, local: older))
        #expect(CloudSync.shouldDownload(remote: newer, local: nil))
    }

    private func gunzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        try #require(inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK)
        defer { inflateEnd(&stream) }
        return try data.withUnsafeBytes { source in
            stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(source.count)
            var output = [UInt8](repeating: 0, count: 65_536)
            let status = output.withUnsafeMutableBufferPointer { target in
                stream.next_out = target.baseAddress
                stream.avail_out = uInt(target.count)
                return inflate(&stream, Z_FINISH)
            }
            try #require(status == Z_STREAM_END)
            return Data(output.prefix(Int(stream.total_out)))
        }
    }
}
