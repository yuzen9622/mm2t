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
        private var heldPath: [String]?

        func script(_ text: String, status: Int = 200) { scripted.append((Data(text.utf8), status)) }
        func script(_ data: Data, status: Int = 200) { scripted.append((data, status)) }
        func holdRequest(path: [String] = ["changes"]) { heldPath = path }
        func waitUntilHeld() async {
            if gate != nil { return }
            await withCheckedContinuation { entered = $0 }
        }
        func release() { gate?.resume(); gate = nil }
        func syncRequest(_ method: String, path: [String], query: [URLQueryItem],
                         body: Data?, gzip: Bool, owner: String) async throws -> (Data, Int) {
            requests.append(Request(method: method, path: path, query: query, body: body, gzip: gzip, owner: owner))
            if heldPath == path {
                heldPath = nil
                await withCheckedContinuation { gate = $0; entered?.resume(); entered = nil }
            }
            if !scripted.isEmpty { return scripted.removeFirst() }
            if path == ["changes"] { return (Data(CloudSyncTests.empty.replacingOccurrences(of: #""cursor":0"#, with: #""cursor":\#(query.first?.value ?? "0")"#).utf8), 200) }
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
        var busyIDs: Set<MeetingID> = []
        var names: [PersonID: String]
        var clock: Date?

        init(limit: Int? = 200, names: [PersonID: String] = [:]) throws {
            root = try temporaryDirectory()
            file = root.appending(path: "cloud-sync.json")
            folders = try MeetingFolders(file: root.appending(path: "folders.json"))
            library = MeetingLibrary(root: root.appending(path: "meetings"))
            todos = TodoStatus(file: root.appending(path: "todos.json"))
            self.names = names
            access = limit.map { .init(owner: "test-owner", limit: $0) }
            try restart()
        }

        var accountFile: URL { root.appending(path: "cloud-sync-\(access!.owner).json") }

        func restart() throws {
            sync = try CloudSync(http: server, file: file, library: library, folders: folders, todos: todos,
                                 access: { [weak self] in self?.access }, names: { [weak self] in self?.names ?? [:] }, me: { "本人" },
                                 busy: { [weak self] in self?.busyIDs.contains($0) == true },
                                 remove: { [library] in try await library.deleteCloudDocument($0, replacing: $1) },
                                 refresh: { [weak self] in self?.reloads += 1 }, debounceDelay: nil, now: { [weak self] in self?.clock ?? Date() })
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
        #expect(world.sync.enableFolder(destination))
        try await world.library.save(meeting)
        #expect(world.folders.move([meeting.id: destination], origin: .manual))
        return destination
    }

    @Test func selectingOneMeetingInALocalFolderOnlyUploadsThatMeeting() async throws {
        let world = try World()
        let chosen = try meeting(), sibling = try meeting()
        let local = try #require(world.folders.create("Cloud Meetings"))
        try await world.library.save(chosen)
        try await world.library.save(sibling)
        #expect(world.folders.move([chosen.id: local, sibling.id: local], origin: .manual))
        let destination = try #require(world.sync.fileMeeting(chosen.id, in: nil, newFolderName: "Cloud Meetings"))
        #expect(destination != local)
        try world.restart()
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script(#"{"version":1}"#)
        await world.run()
        let uploads = await world.server.requests.filter { $0.method == "PUT" && $0.path.first == "meetings" }
        #expect(uploads.map(\.path) == [["meetings", chosen.id.description]])
        #expect(world.folders.folder(of: sibling.id) == local)
        #expect(world.sync.status(of: chosen.id) == .synced)

        #expect(world.folders.move([chosen.id: nil], origin: .manual))
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.run()
        let removals = await world.server.requests.filter { $0.method == "DELETE" }
        #expect(removals.map(\.path) == [["meetings", chosen.id.description]])
        #expect(try await world.library.meeting(chosen.id).id == chosen.id)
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
                        reason: String? = nil, folderDeleted: Bool = false, cursor: Int = 1, more: Bool = false,
                        device: String = "remote", time: String? = nil) -> String {
        let editedAt = time ?? future
        let fields = reason.map { #", "reason":"\#($0)""# } ?? ""
        let folders = folderDeleted ? #"{"id":"\#(folder)","editedAt":"\#(editedAt)","deviceId":"\#(device)","deleted":true}"# : ""
        return #"{"folders":[\#(folders)],"meetings":[{"id":"\#(meeting)","folderId":"\#(folder)","editedAt":"\#(editedAt)","deviceId":"\#(device)","version":\#(version),"deleted":\#(deleted),"evicted":\#(evicted)\#(fields)}],"cursor":\#(cursor),"hasMore":\#(more)}"#
    }

    private struct Reply: Encodable {
        let version: Int
        let editedAt: Date
        let folderId: UUID
        let doc: CloudSyncDocument
    }

    @Test func legacyFoldersJSONPreservesCloudFlag() throws {
        let root = try temporaryDirectory()
        let id = UUID(), file = root.appending(path: "folders.json")
        try Data(#"{"folders":[{"id":"\#(id)","name":"Old"}],"placements":[],"batches":[]}"#.utf8).write(to: file)
        let folders = try MeetingFolders(file: file)
        #expect(folders.folders == [.init(id: id, name: "Old", cloud: false)])
        #expect(folders.setCloud(true, for: id, owner: "test-owner"))
        #expect(try MeetingFolders(file: file).folders.first?.cloud == true)
    }

    @Test(arguments: ["free", "standard", "pro"])
    func cloudFolderUsesProfileCapacityWithoutAStoredCount(tier: String) throws {
        let limit = try #require(["free": 10, "standard": 200, "pro": 1000][tier])
        let encoded = #"{"name":"\#(tier)","status":"active","period":{"end":"2026-12-31T00:00:00Z"},"minutes":{"limit":300,"usedSeconds":0},"ai":{"asksUsed":0},"storedMeetings":{"limit":\#(limit)}}"#
        let plan = try JSONDecoder().decode(CollabPlan.self, from: Data(encoded.utf8))
        #expect(plan.storedMeetings?.limit == limit)
        #expect(plan.storedMeetings?.used == nil)
        let world = try World(limit: plan.storedMeetings?.limit)
        let folder = try #require(world.folders.create("Cloud"))
        #expect(world.sync.canEnable && world.sync.enableFolder(folder))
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
        let persisted = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: world.accountFile)) as? [String: Any])
        #expect(object["deviceId"] as? String == persisted["deviceId"] as? String)
    }

    @Test func stalePushDownloadsMeetingAndRestoresTodosWithoutAudio() async throws {
        let world = try World(names: [person: "王小明"])
        let meeting = try meeting()
        let folder = try await file(meeting, in: world)
        let remote = try self.meeting(id: meeting.id, title: "Remote")
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script(#"{"error":"stale","version":2,"editedAt":"\#(future)","deviceId":"remote"}"#, status: 409)
        await world.server.script(change(folder: folder, meeting: meeting.id))
        await world.server.script(try CloudSync.encoder().encode(Reply(version: 2, editedAt: Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(future), folderId: folder,
                                  doc: .init(meeting: remote.cloudDocument(names: [person: "王小明"]), todoDone: [1]))))
        await world.run()
        let pulled = try await world.library.meeting(meeting.id)
        #expect(pulled.metadata.title == "Remote")
        #expect(pulled.speakers[0].embeddings == meeting.speakers[0].embeddings)
        #expect(!(await world.library.hasAudio(pulled)))
        #expect(world.todos.isDone(TodoStatus.id(meeting: meeting.id, index: 1)))
        #expect(world.reloads == 1)
        let requests = await world.server.requests
        let meetingRequests = requests.filter { $0.path == ["meetings", meeting.id.description] }
        #expect(meetingRequests.map(\.method) == ["PUT", "GET"])
        let download = try #require(requests.lastIndex { $0.path == ["meetings", meeting.id.description] })
        #expect(requests.dropFirst(download + 1).allSatisfy { $0.method == "GET" && $0.path == ["changes"] })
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
        #expect(world.sync.status(of: meeting.id) == (code == "evicted" ? .evicted : (code == "meeting_too_large" ? .tooLarge : .notInCloud)))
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
        await world.server.script(#"{"folders":[{"id":"\#(folder)","editedAt":"\#(future)","deviceId":"remote","deleted":true}],"meetings":[],"cursor":2,"hasMore":false}"#)
        await world.run()
        #expect(world.folders.folders.first?.cloud == false)
        #expect(world.folders.folder(of: meeting.id) == folder)
        #expect(try await world.library.meeting(meeting.id).id == meeting.id)
        #expect(await world.server.requests.last?.query.first == URLQueryItem(name: "since", value: "1"))
    }

    @Test(arguments: ["moved", "evicted"])
    func movedAndEvictedTombstonesKeepLocalMeeting(_ kind: String) async throws {
        let world = try World()
        let entry = try meeting()
        let folder = try await uploadFirst(entry, in: world)
        await world.server.script(change(folder: folder, meeting: entry.id, deleted: kind == "moved", evicted: kind == "evicted",
                                        reason: kind == "moved" ? kind : nil))
        await world.run()
        #expect(try await world.library.indexRecord(entry.id) != nil)
        #expect(world.folders.folder(of: entry.id) == (kind == "evicted" ? folder : nil))
        if kind == "evicted" { #expect(world.sync.status(of: entry.id) == .evicted) }
    }

    @Test(arguments: [false, true])
    func remoteDeletionMovesBothRecordingTracksToTrash(_ evicted: Bool) async throws {
        let world = try World()
        let entry = try meeting()
        let folder = try await uploadFirst(entry, in: world)
        let files = FileManager.default
        let mic = await world.library.audioURL(entry, track: .me)
        let remote = await world.library.audioURL(entry, track: .remote)
        let micData = Data("microphone fixture".utf8), remoteData = Data("remote fixture".utf8)
        try micData.write(to: mic)
        try remoteData.write(to: remote)
        let trash = try files.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: mic, create: false)
            .appending(path: entry.id.description)
        defer { try? files.removeItem(at: trash) }
        await world.server.script(change(folder: folder, meeting: entry.id, deleted: true, evicted: evicted, reason: "deleted"))
        await world.run()
        #expect(try await world.library.indexRecord(entry.id) == nil)
        #expect(try Data(contentsOf: trash.appending(path: mic.lastPathComponent)) == micData)
        #expect(try Data(contentsOf: trash.appending(path: remote.lastPathComponent)) == remoteData)
    }

    @Test func purgeLeavesFolderLocalUntilExplicitlyEnabledAndReuploadsUntouchedContent() async throws {
        let world = try World()
        let entry = try meeting()
        let folder = try await uploadFirst(entry, in: world)
        world.access = .init(owner: "test-owner", limit: 0)
        await world.server.script(change(folder: folder, meeting: entry.id, deleted: true, reason: "moved", folderDeleted: true))
        await world.run()
        #expect(world.folders.folders.first?.cloudOwner == nil)
        #expect(world.folders.folder(of: entry.id) == folder)
        try world.restart()
        world.access = .init(owner: "test-owner", limit: 200)
        await world.run()
        #expect(await world.server.requests.last?.path == ["changes"])
        world.clock = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(future).addingTimeInterval(1)
        #expect(world.sync.enableFolder(folder))
        await world.server.script(#"{"folders":[],"meetings":[],"cursor":1,"hasMore":false}"#)
        await world.server.script("{}")
        await world.server.script(#"{"version":3}"#)
        await world.run()
        let uploads = await world.server.requests.filter { $0.method == "PUT" }
        #expect(uploads.suffix(2).map(\.path) == [["folders", folder.uuidString], ["meetings", entry.id.description]])
    }

    @Test(arguments: ["meeting_too_large", "payload_too_large"])
    func oversizedMeetingRetriesAfterAnEditWithoutRefiling(_ code: String) async throws {
        let world = try World()
        var entry = try meeting()
        _ = try await file(entry, in: world)
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script(#"{"error":"\#(code)"}"#, status: 413)
        await world.run()
        #expect(world.sync.status(of: entry.id) == .tooLarge)
        #expect(world.sync.notice == .tooLarge)
        await world.run()
        #expect(await world.server.requests.filter { $0.path.first == "meetings" }.count == 1)
        entry.metadata.title = "Smaller replacement"
        try await world.library.save(entry)
        await world.server.script(Self.empty)
        await world.server.script(#"{"version":1}"#)
        await world.run()
        #expect(world.sync.status(of: entry.id) == .synced)
        #expect(world.sync.notice == nil)
        #expect(await world.server.requests.filter { $0.path.first == "meetings" }.count == 2)
    }

    @Test func pullCreatesNewTextOnlyMeetingAndDeduplicatesNames() async throws {
        let world = try World()
        let local = try #require(world.folders.create("Work"))
        _ = world.folders.create("Work 2")
        let folder = UUID()
        let meeting = try meeting(title: "Downloaded")
        let time = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(future)
        await world.server.script(#"{"folders":[{"id":"\#(folder)","name":"work","editedAt":"\#(future)","deviceId":"remote","deleted":false}],"meetings":[{"id":"\#(meeting.id)","folderId":"\#(folder)","version":1,"editedAt":"\#(future)","deviceId":"remote"}],"cursor":1,"hasMore":false}"#)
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
        #expect(world.folders.setCloud(false, for: folder, owner: nil))
        await world.server.script(Self.empty)
        await world.server.script("{}", status: 204)
        await world.run()
        let last = await world.server.requests.last
        #expect(last?.method == "DELETE" && last?.path == ["folders", folder.uuidString])
        let data = try #require(last?.body)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(Set(body.keys) == ["editedAt", "deviceId"])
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
        await world.server.script(change(folder: cloud, meeting: meeting.id, deleted: true, reason: "moved",
                                         device: try #require(body["deviceId"]), time: timestamp))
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
        await world.server.holdRequest()
        world.sync.trigger()
        await world.server.waitUntilHeld()
        for _ in 0..<8 { world.sync.trigger() }
        #expect(await world.server.requests.count == 1)
        await world.server.release()
        await world.sync.waitForIdle()
        #expect(await world.server.requests.map(\.path) == [["changes"], ["changes"]])
    }

    @Test(arguments: [0, nil] as [Int?])
    func onlyWritesRequirePlanAndReadsDoNotReportForbidden(_ limit: Int?) async throws {
        let world = try World(limit: limit)
        let folder = try #require(world.folders.create("Local"))
        #expect(!world.sync.enableFolder(folder))
        await world.server.script("{}", status: 403)
        await world.run()
        #expect(world.sync.notice == nil)
        #expect(await world.server.requests.map(\.method) == (limit == nil ? [] : ["GET"]))
    }

    @Test func switchingAccountsDetachesFoldersAndDiscardsOfflineAndQueuedChanges() async throws {
        let world = try World()
        let existing = try meeting()
        let folder = try await uploadFirst(existing, in: world)
        let removed = try #require(world.folders.create("Removed"))
        #expect(world.sync.enableFolder(removed))
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.run()
        #expect(world.folders.setCloud(false, for: removed, owner: nil))
        world.access = nil
        world.sync.accountChanged()
        let offline = try meeting()
        try await world.library.save(offline)
        #expect(world.folders.move([offline.id: folder], origin: .manual))
        world.access = .init(owner: "different-owner", limit: 200)
        try world.restart()
        await world.run()
        #expect(world.sync.canEnable)
        #expect(world.folders.folders.first(where: { $0.id == folder }) == .init(id: folder, name: "Work"))
        #expect(FileManager.default.fileExists(atPath: world.accountFile.path))
        let other = try meeting()
        try await world.library.save(other)
        #expect(world.folders.move([other.id: folder], origin: .manual))
        let before = await world.server.requests.count
        world.access = .init(owner: "test-owner", limit: 200)
        await world.server.script(#"{"folders":[{"id":"\#(folder)","name":"Work","editedAt":"\#(future)","deviceId":"remote"}],"meetings":[],"cursor":1,"hasMore":false}"#)
        await world.run()
        #expect(await world.server.requests.dropFirst(before).map(\.method) == ["GET"])
        #expect(world.folders.folders.first(where: { $0.id == folder })?.cloud == false)
        #expect(world.sync.enableFolder(folder))
        #expect(world.folders.folders.first(where: { $0.id == folder })?.cloudOwner == "test-owner")
    }

    @Test func switchingInFlightDoesNotApplyOldAccountsResponse() async throws {
        let world = try World()
        let folder = UUID()
        await world.server.script(#"{"folders":[{"id":"\#(folder)","name":"A only","editedAt":"\#(future)","deviceId":"remote"}],"meetings":[],"cursor":1,"hasMore":false}"#)
        await world.server.holdRequest()
        world.sync.trigger()
        await world.server.waitUntilHeld()
        world.access = .init(owner: "different-owner", limit: 200)
        world.sync.accountChanged()
        await world.server.release()
        await world.sync.waitForIdle()
        #expect(!world.folders.folders.contains { $0.id == folder })
        #expect(await world.server.requests.map(\.owner) == ["test-owner", "different-owner"])
    }

    @Test func deferredDownloadSurvivesRestartAndCursorProgress() async throws {
        let world = try World()
        let existing = try meeting()
        let folder = try await uploadFirst(existing, in: world)
        let remote = try meeting(id: existing.id, title: "Recovered after busy")
        let body = try reply(remote, folder: folder, version: 2)
        await world.server.script(change(folder: folder, meeting: existing.id))
        await world.server.script(body)
        await world.server.holdRequest(path: ["meetings", existing.id.description])
        world.sync.trigger()
        await world.server.waitUntilHeld()
        world.busyIDs.insert(existing.id)
        await world.server.release()
        await world.sync.waitForIdle()
        #expect(try await world.library.meeting(existing.id).metadata.title == "Local")
        try world.restart()
        world.busyIDs.removeAll()
        await world.server.script(#"{"folders":[],"meetings":[],"cursor":2,"hasMore":false}"#)
        await world.server.script(body)
        await world.run()
        #expect(try await world.library.meeting(existing.id).metadata.title == "Recovered after busy")
        let requests = await world.server.requests
        #expect(requests.dropLast().last?.query.first?.value == "1")
    }

    @Test func downloadResumesAfterDocumentWasWrittenButPlacementWasNotSaved() async throws {
        let world = try World()
        let entry = try meeting(title: "Imported")
        let folder = UUID()
        await world.server.script(#"{"folders":[{"id":"\#(folder)","name":"Cloud","editedAt":"\#(future)","deviceId":"remote"}],"meetings":[{"id":"\#(entry.id)","folderId":"\#(folder)","version":1,"editedAt":"\#(future)","deviceId":"remote"}],"cursor":1,"hasMore":false}"#)
        await world.server.script("{}", status: 403)
        await world.run()
        let time = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(future)
        let state = try Data(contentsOf: world.accountFile)
        var checkpoint = try #require(JSONSerialization.jsonObject(with: state) as? [String: Any])
        checkpoint["meetings"] = [entry.id.description: ["state": "pending", "applyingVersion": 1]]
        try JSONSerialization.data(withJSONObject: checkpoint).write(to: world.accountFile)
        #expect(try await world.library.restoreCloudDocument(entry, editedAt: time, replacing: nil))
        #expect(world.folders.folder(of: entry.id) == nil)
        try world.restart()
        await world.server.script(#"{"folders":[],"meetings":[],"cursor":1,"hasMore":false}"#)
        await world.server.script(try reply(entry, folder: folder, version: 1))
        await world.run()
        #expect(world.folders.folder(of: entry.id) == folder)
        #expect(world.sync.status(of: entry.id) == .synced)
    }

    @Test func unknownSourcePutOutcomeStillProtectsSourceFolderUntilMoveCommits() async throws {
        let world = try World()
        let entry = try meeting()
        let source = try await file(entry, in: world)
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script("{}", status: 500)
        await world.run()
        let destination = try #require(world.folders.create("Destination"))
        #expect(world.sync.enableFolder(destination))
        #expect(world.folders.move([entry.id: destination], origin: .manual))
        #expect(world.folders.setCloud(false, for: source, owner: nil))
        try world.restart()
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script("{}", status: 500)
        await world.run()
        #expect(!(await world.server.requests.contains { $0.method == "DELETE" }))
        await world.server.script(Self.empty)
        await world.server.script(#"{"version":2}"#)
        await world.server.script("{}", status: 204)
        await world.run()
        #expect(await world.server.requests.suffix(2).map(\.method) == ["PUT", "DELETE"])
    }

    @Test(arguments: [204, 404, 500])
    func failedOrIdempotentDeletesDoNotBlockAndOnlyFailuresRetry(_ status: Int) async throws {
        let world = try World()
        let ordered = try [meeting(), meeting()].sorted { $0.id.description < $1.id.description }
        let folder = try await uploadFirst(ordered[0], in: world)
        _ = try await file(ordered[1], in: world, folder: folder)
        await world.server.script(Self.empty)
        await world.server.script(#"{"version":1}"#)
        await world.run()
        for entry in ordered { #expect(world.folders.move([entry.id: nil], origin: .manual)) }
        world.access = .init(owner: "test-owner", limit: 0)
        await world.server.script("{}", status: 403)
        await world.server.script("{}", status: status)
        await world.server.script("{}", status: 204)
        await world.run()
        let firstRun = await world.server.requests.filter { $0.method == "DELETE" }
        #expect(firstRun.map { $0.path.last } == ordered.map { $0.id.description })
        if status != 500 { #expect(world.sync.notice == nil) }
        if status == 500 {
            await world.server.script(Self.empty)
            await world.server.script("{}", status: 204)
        }
        await world.run()
        #expect(await world.server.requests.filter { $0.method == "DELETE" }.count == (status == 500 ? 3 : 2))
    }

    @Test func movePutSucceedsBeforeSourceFolderDeleteEvenAfterFailure() async throws {
        let world = try World()
        let existing = try meeting()
        let source = try await uploadFirst(existing, in: world)
        let destination = try #require(world.folders.create("Destination"))
        #expect(world.sync.enableFolder(destination))
        #expect(world.folders.move([existing.id: destination], origin: .manual))
        #expect(world.folders.setCloud(false, for: source, owner: nil))
        await world.server.script(Self.empty)
        await world.server.script("{}")
        await world.server.script("{}", status: 500)
        await world.run()
        #expect(!(await world.server.requests.contains { $0.method == "DELETE" }))
        world.access = .init(owner: "test-owner", limit: 0)
        await world.run()
        #expect(!(await world.server.requests.contains { $0.method == "DELETE" }))
        world.access = .init(owner: "test-owner", limit: 200)
        await world.server.script(Self.empty)
        await world.server.script(#"{"version":2}"#)
        await world.server.script("{}", status: 404)
        await world.run()
        let operations = await world.server.requests.suffix(2)
        #expect(operations.map(\.method) == ["PUT", "DELETE"])
        #expect(operations.map { $0.path.last } == [existing.id.description, source.uuidString])
        await world.run()
        #expect(await world.server.requests.filter { $0.method == "DELETE" }.count == 1)
    }

    @Test func staleFolderDeleteReconcilesAgainstWinningDevice() async throws {
        let world = try World()
        let entry = try meeting()
        let folder = try await uploadFirst(entry, in: world)
        world.clock = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(future)
        #expect(world.folders.setCloud(false, for: folder, owner: nil))
        await world.server.script(Self.empty)
        await world.server.script(#"{"error":"stale","editedAt":"\#(future)","deviceId":"zzz-other"}"#, status: 409)
        await world.server.script(#"{"folders":[{"id":"\#(folder)","name":"Remote rename","editedAt":"\#(future)","deviceId":"zzz-other"}],"meetings":[],"cursor":1,"hasMore":false}"#)
        await world.run()
        #expect(world.folders.folders.first?.name == "Remote rename")
        #expect(world.folders.folders.first?.cloudOwner == "test-owner")
        #expect(world.folders.folder(of: entry.id) == folder)
        await world.run()
        #expect(await world.server.requests.filter { $0.method == "DELETE" }.count == 1)
        #expect(await world.server.requests.last?.path == ["changes"])
    }

    @Test(arguments: ["!other", "zzz-other"])
    func equalMillisecondUsesServerDeviceOrder(_ device: String) async throws {
        let world = try World()
        var existing = try meeting()
        let folder = try await uploadFirst(existing, in: world)
        existing.metadata.title = "Locally edited"
        try await world.library.save(existing)
        let url = world.root.appending(path: "meetings/\(existing.id)/meeting.json")
        let time = "2040-12-05T12:00:00.002Z"
        let edited = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(time)
        try FileManager.default.setAttributes([.modificationDate: edited], ofItemAtPath: url.path)
        await world.server.script(change(folder: folder, meeting: existing.id, device: device, time: time))
        let localWins = device == "!other"
        if localWins {
            await world.server.script(#"{"version":3}"#)
        } else {
            await world.server.script(try reply(meeting(id: existing.id, title: "Remote edit"), folder: folder, version: 2, time: time))
        }
        await world.run()
        #expect(try await world.library.meeting(existing.id).metadata.title == (localWins ? "Locally edited" : "Remote edit"))
        let request = try #require(await world.server.requests.last)
        #expect(request.method == (localWins ? "PUT" : "GET"))
        if localWins {
            let body = try uploadBody(request)
            #expect(body["editedAt"] as? String == time)
        }
    }

    @Test func peopleRenameWithUnchangedMeetingJSONRetriesAtDetectionTimeUntilAccepted() async throws {
        let world = try World(names: [person: "Before"])
        let entry = try meeting()
        _ = try await uploadFirst(entry, in: world)
        let modified = try await world.library.indexRecord(entry.id)?.modified
        let detection = "2040-12-05T12:00:00.002Z"
        world.clock = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(detection)
        world.names[person] = "After"
        await world.server.script(Self.empty)
        await world.server.script("{}", status: 500)
        await world.run()
        let rejected = try #require(await world.server.requests.last)
        #expect(try uploadBody(rejected)["editedAt"] as? String == detection)
        #expect((try uploadBody(rejected)["view"] as? [String: Any])?["summaryMarkdown"] as? String == "# Edited After")
        await world.server.script(Self.empty)
        await world.server.script(#"{"version":2}"#)
        await world.run()
        #expect(await world.server.requests.last?.body == rejected.body)
        #expect(try await world.library.indexRecord(entry.id)?.modified == modified)
        await world.run()
        #expect(await world.server.requests.last?.path == ["changes"])
    }

    @Test func downloadRestoresForegroundBackgroundMergedEmbeddingsAndOnlyUnnamedSuggestions() async throws {
        let world = try World()
        var local = try meeting()
        local.speakers[0].person = nil
        let background = SpeakerID("bg"), merged = SpeakerID("merged"), named = SpeakerID("named")
        let v1 = Embedding([1, 2]), v2 = Embedding([3, 4]), v3 = Embedding([5, 6])
        local.backgroundSpeakers = [.init(id: background, label: "BG", person: nil, embeddings: [v1], briefEmbeddings: [v2])]
        local.speakers += [.init(id: merged, label: "Merged", person: nil, embeddings: [v3], briefEmbeddings: [v3]),
                           .init(id: named, label: "Named", person: nil, embeddings: [], briefEmbeddings: nil)]
        for id in [background, merged, named] { local.suggestions.items.append(.init(speaker: id, source: .voiceprint(person, similarity: 0.8))) }
        let folder = try await uploadFirst(local, in: world)
        var remote = local
        remote.speakers.removeAll { $0.id == merged }
        remote.mergedSpeakers[merged] = speaker
        remote.speakers[1].person = person
        await world.server.script(change(folder: folder, meeting: local.id))
        await world.server.script(try reply(remote, folder: folder, version: 2))
        await world.run()
        let stored = try await world.library.meeting(local.id)
        #expect(stored.speakers[0].embeddings == local.speakers[0].embeddings + [v3])
        #expect(stored.speakers[0].briefEmbeddings == (local.speakers[0].briefEmbeddings ?? []) + [v3])
        #expect(stored.backgroundSpeakers == local.backgroundSpeakers)
        #expect(stored.suggestions.items == local.suggestions.items.filter { $0.speaker == speaker || $0.speaker == background })
    }

    private func reply(_ meeting: Meeting, folder: UUID, version: Int, time: String? = nil) throws -> Data {
        try CloudSync.encoder().encode(Reply(version: version,
            editedAt: Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(time ?? future),
            folderId: folder, doc: .init(meeting: meeting.cloudDocument(names: [:]), todoDone: [])))
    }

    private func uploadBody(_ request: Request) throws -> [String: Any] {
        let body = try #require(request.body)
        return try #require(JSONSerialization.jsonObject(with: gunzip(body)) as? [String: Any])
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
