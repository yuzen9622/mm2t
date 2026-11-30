import Foundation
@testable import MM2TApp
@testable import MM2TCore
import MM2TProviders
import Testing

/// Two Macs on one account against a real local backend. Opt-in: MM2T_SYNC_LIVE=1, MM2T_SYNC_API_URL.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MM2T_SYNC_LIVE"] == "1", "Set MM2T_SYNC_LIVE=1"))
struct CloudSyncLiveE2E {
    private struct Login: Codable {
        let accessToken: String
        let refreshToken: String
        let user: CollabUser
    }

    @MainActor private final class Mac {
        let root: URL
        let folders: MeetingFolders
        let library: MeetingLibrary
        let todos: TodoStatus
        let sync: CloudSync
        init(service: CollabService, owner: String) async throws {
            root = try temporaryDirectory()
            folders = try MeetingFolders(file: root.appending(path: "folders.json"))
            library = MeetingLibrary(root: root.appending(path: "meetings"))
            todos = TodoStatus(file: root.appending(path: "todos.json"))
            let library = library
            sync = try CloudSync(http: service, file: root.appending(path: "cloud-sync.json"), library: library,
                                 folders: folders, todos: todos, access: { .init(owner: owner, limit: 200) },
                                 names: { [:] }, me: { "我" }, busy: { _ in false },
                                 remove: { try await library.deleteCloudDocument($0, replacing: $1) }, refresh: {})
            await sync.start()
        }
        func run() async { sync.trigger(); await sync.waitForIdle() }
    }

    private func meeting(_ title: String) -> Meeting {
        var meeting = Meeting(id: MeetingID(), metadata: .init(title: title, startedAt: Date(timeIntervalSinceNow: -3600),
                                                               duration: 1800, platform: .googleMeet),
                              audio: .init(micFile: "mic.wav", remoteFile: "remote.wav"), highlights: [])
        meeting.utterances = [.init(id: UtteranceID("u1"), speaker: .me, range: .init(start: 1, end: 3),
                                    isOverlapping: false, text: "先確認發布時間", words: [])]
        meeting.outputs.summary = .init(headline: "確定發布日", decisions: [.init(text: "12 月 15 日發布", sources: [])],
                                        discussionPoints: [], actionItems: [.init(text: "寫發布說明", owner: .me, sources: [])])
        meeting.status = .completed
        return meeting
    }

    @Test func twoMacsSyncThroughTheRealBackend() async throws {
        let env = ProcessInfo.processInfo.environment
        let api = try #require(URL(string: env["MM2T_SYNC_API_URL"] ?? "http://127.0.0.1:4191"))
        let login = try JSONDecoder().decode(Login.self, from: Data(contentsOf: URL(fileURLWithPath: try #require(env["MM2T_SYNC_LOGIN"]))))
        func service() -> CollabService {
            let credentials = MemoryCredentials()
            struct Stored: Encodable {
                struct Tokens: Encodable { let accessToken: String; let refreshToken: String }
                let apiURL: URL; let tokens: Tokens; let user: CollabUser
            }
            let data = try! JSONEncoder().encode(Stored(apiURL: api, tokens: .init(accessToken: login.accessToken, refreshToken: login.refreshToken), user: login.user))
            try! credentials.save(Secret(String(decoding: data, as: UTF8.self)), for: .collabAccount)
            return CollabService(baseURL: api, load: { try credentials.read(.collabAccount) },
                                 save: { try credentials.save($0, for: .collabAccount) })
        }
        func view(_ id: MeetingID) async throws -> [String: Any]? {
            var request = URLRequest(url: api.appending(path: "v1/sync/meetings/\(id.description)/view"))
            request.setValue("Bearer \(login.accessToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["view"] as? [String: Any]
        }

        let a = try await Mac(service: service(), owner: login.user.id)
        let b = try await Mac(service: service(), owner: login.user.id)

        // 1. A files two meetings into a cloud folder and uploads them.
        let folder = try #require(a.folders.create("產品週會"))
        #expect(a.sync.enableFolder(folder))
        let first = meeting("第四季發布時程"), second = meeting("客戶訪談")
        try await a.library.save(first)
        try await a.library.save(second)
        #expect(a.folders.move([first.id: folder, second.id: folder], origin: .manual))
        await a.run()
        #expect(a.sync.status(of: first.id) == .synced, "A uploaded first")
        #expect(a.sync.status(of: second.id) == .synced, "A uploaded second")
        let uploaded = try await view(first.id)
        #expect(uploaded?["title"] as? String == "第四季發布時程", "web view has the title")

        // 2. B pulls the folder and both meetings, with no audio.
        await b.run()
        #expect(b.folders.folders.first { $0.id == folder }?.cloud == true, "B has the cloud folder")
        let downloaded = try? await b.library.meeting(first.id)
        #expect(downloaded?.metadata.title == "第四季發布時程", "B downloaded the meeting")
        #expect(b.folders.folder(of: first.id) == folder, "B placed it in the folder")

        // 3. B ticks the todo; A receives it.
        let key = TodoStatus.id(meeting: first.id, index: 0)
        b.todos.toggle(key, anchor: AssistantTaskRef.fingerprint(first.outputs.summary!.actionItems[0]))
        try await Task.sleep(for: .seconds(4))
        await b.run()
        await a.run()
        #expect(a.todos.isDone(key), "A sees B's ticked todo")
        #expect((try await view(first.id)).flatMap { (($0["summary"] as? [String: Any])?["actionItems"] as? [[String: Any]])?.first?["done"] as? Bool } == true, "web shows done")

        // 4. A moves the second meeting out of the cloud folder; B keeps it unfiled.
        #expect(a.folders.move([second.id: nil], origin: .manual))
        await a.run()
        await b.run()
        let kept = try? await b.library.meeting(second.id)
        #expect(kept != nil, "B keeps the moved-out meeting")
        #expect(b.folders.folder(of: second.id) == nil, "B unfiles it")
        #expect(try await view(second.id) == nil, "cloud copy removed")

        // 5. B deletes the first meeting; A moves it to the Trash.
        try await b.library.delete(first.id)
        await b.run()
        await a.run()
        let removed = try? await a.library.meeting(first.id)
        #expect(removed == nil, "A removed the deleted meeting")

        // 6. A stops syncing the folder; B keeps the folder as a local one.
        #expect(a.folders.setCloud(false, for: folder, owner: nil))
        await a.run()
        await b.run()
        let bFolder = b.folders.folders.first { $0.id == folder }
        #expect(bFolder != nil && bFolder?.cloud == false, "B's folder turned local")
    }
}
