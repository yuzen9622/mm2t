import Foundation
@testable import MM2TApp
import MM2TCore
import MM2TProviders
import Testing

/// Runs the real CollabService and relay against a live mm2t API, signed in with an in-memory login (never the
/// keychain). Opt in with MBOT_LIVE_API (a dev API with AUTH_DEV) and MBOT_LIVE_EMAIL; an agent queues the commands.
@MainActor @Suite struct MbotRelayLiveTests {
    private nonisolated static let api = ProcessInfo.processInfo.environment["MBOT_LIVE_API"].flatMap(URL.init(string:))
    private nonisolated static let email = ProcessInfo.processInfo.environment["MBOT_LIVE_EMAIL"]

    private final class Log {
        var handled: [String] = []
    }

    private func signIn() async throws -> (CollabService, String) {
        let api = try #require(Self.api), email = try #require(Self.email)
        var request = URLRequest(url: api.appending(path: "v1/auth/dev"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["email": email, "name": "小林"])
        let (data, _) = try await URLSession.shared.data(for: request)
        let login = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let user = try #require(login["user"] as? [String: Any])
        let stored = try JSONSerialization.data(withJSONObject: [
            "apiURL": api.absoluteString,
            "tokens": ["accessToken": login["accessToken"], "refreshToken": login["refreshToken"]],
            "user": user,
        ])
        let secret = Secret(String(decoding: stored, as: UTF8.self))
        let service = CollabService(baseURL: api, load: { secret }, save: { _ in })
        let owner = try #require(user["id"] as? String)

        return (service, owner)
    }

    private final class StopAtCallback: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    @Test(.enabled(if: api?.host == "127.0.0.1" && email != nil && ProcessInfo.processInfo.environment["MBOT_CALENDAR_FIXTURE"] == "1"))
    func calendarAndMeetThroughLiveAPI() async throws {
        let api = try #require(Self.api)
        let (service, owner) = try await signIn()
        let world = try World()
        let local = FakeCalendar(.google, .disconnected)
        let count = Box(0)
        let source = LinkedGoogleCalendar(local: local, http: service, owner: { owner }) { url in
            count.update { $0 += 1 }
            let state = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
            let callback = api.appending(path: "v1/mbot/google/callback").appending(queryItems: [
                URLQueryItem(name: "state", value: state), URLQueryItem(name: "code", value: "test")])
            let (_, response) = try await URLSession.shared.data(for: URLRequest(url: callback), delegate: StopAtCallback())
            let location = try #require((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"))
            return try #require(URL(string: location))
        }
        let dashboard = DashboardModel(library: world.library, voiceprints: world.app.voiceprints, settings: world.app.settings,
                                       calendars: [source], todosFile: world.root.appending(path: "todos.json"), now: Date.init)
        let model = MbotAttendances(http: service, owner: { owner })
        await dashboard.reloadCalendar()
        #expect(!dashboard.hasConnectedCalendar)
        await dashboard.connect(.google)
        #expect(count.get == 1)
        #expect(dashboard.hasConnectedCalendar)
        #expect(dashboard.monthEvents.map(\.title) == ["Test calendar"])
        let accounts = try #require(await model.meetAccounts())
        #expect(accounts.linked == ["google"])
        #expect(accounts.accounts.first?.id == dashboard.calendarSources.first?.meetingAccountID)
        #expect(await local.status() == .disconnected)
        await dashboard.disconnect(.google)
        #expect(!dashboard.hasConnectedCalendar)
        #expect(dashboard.monthEvents.isEmpty)
        #expect(await model.meetAccounts()?.accounts.isEmpty == true)
    }

    @Test(.enabled(if: api != nil && email != nil && ProcessInfo.processInfo.environment["MBOT_APPROVAL_ATTENDANCE"] != nil))
    func allowOnceThroughLiveAPI() async throws {
        let attendance = try #require(ProcessInfo.processInfo.environment["MBOT_APPROVAL_ATTENDANCE"])
        let (service, owner) = try await signIn()
        let model = MbotAttendances(http: service, owner: { owner })
        let accounts = await model.meetAccounts()
        #expect(accounts?.linked == ["google"])
        let pending = await model.approvals(attendance)
        let item = try #require(pending.first)
        #expect(pending.count == 1 && item.question == "Mbot，打開白板")
        #expect(await model.decide(item, attendance: attendance, allow: true))
        #expect(await model.approvals(attendance).isEmpty)
        #expect(await !model.decide(item, attendance: attendance, allow: true))
    }

    /// The isolated browser fixture opens the owner window for the direct action.
    /// Only the test attendance and request ID cross process boundaries.
    @Test(.enabled(if: api != nil && email != nil && ProcessInfo.processInfo.environment["MBOT_PRIVATE_ATTENDANCE"] != nil))
    func privateWorkspaceThroughLiveAPI() async throws {
        let env = ProcessInfo.processInfo.environment
        let attendance = try #require(env["MBOT_PRIVATE_ATTENDANCE"])
        let (service, owner) = try await signIn()
        let model = MbotAttendances(http: service, owner: { owner })
        let unavailable: () throws -> LLMBuild = { throw CollabError.invalidBatch }
        if let raw = env["MBOT_PRIVATE_OPEN"] {
            let id = try #require(UUID(uuidString: raw))
            let answer = try await model.operate(attendance, requestID: id, question: "幫我開啟白板", useAppModel: false,
                build: unavailable, progress: { _ in }) { room, board in
                    !room.isEmpty && !board.isEmpty
                }
            #expect(answer == "已開啟白板。")
            return
        }
        let chat = LiveAssistant()
        let rename = env["MBOT_PRIVATE_RENAME"] == "1"
        chat.draft = rename ? "請把第三張卡片的名稱改成「完成驗收」。" : "請放三張卡片，依序命名為「需求」、「設計」、「驗收」。"
        #expect(MbotAttendances.workspaceQuestion(chat.draft))
        chat.askPrivately(operation: { id, question in
            try await model.operate(attendance, requestID: id, question: question, useAppModel: false,
                build: unavailable, progress: { _ in }, open: { _, _ in false })
        }, build: unavailable)
        for _ in 0..<800 where chat.isRunning { try await Task.sleep(for: .milliseconds(100)) }
        let reply = try #require(chat.turns.last)
        #expect(!reply.failed)
        #expect(reply.answer?.contains(rename ? "更新卡片" : "新增卡片 3 張") == true)
    }

    @Test(.enabled(if: api != nil && email != nil && ProcessInfo.processInfo.environment["MBOT_IMPORT_TEST"] == "1"))
    func mbotCatchUpThroughLiveAPI() async throws {
        let (service, owner) = try await signIn()
        let model = MbotAttendances(http: service, owner: { owner })
        var signals = model.changes().makeAsyncIterator()
        _ = await signals.next()
        _ = await signals.next()
        let app = try World()
        app.app.settings.settings.localSpeechModel = .whisperCPU
        app.catalog.offlineDownloaded[OfflineModel(.whisperCPU)]?.set(true)
        var ids: [MeetingID] = []
        let imports = MbotImports(http: service, mac: UUID().uuidString, available: { owner }, changes: { model.changes() }) { item, owner in
            try await app.app.processMbot(item, accountURL: Self.api!, valid: { true }, speakers: {
                let (data, _) = try await service.mbotRequest("GET", path: ["mbot", "attendances", item.id, "speakers"], query: [], body: nil, owner: owner)
                return try JSONDecoder().decode([MeetingSpeakerTurn].self, from: data)
            }, download: { try await service.downloadMbotRecording(item.id, owner: owner, to: $0) })
            ids.append(MeetingID(try #require(UUID(uuidString: item.id))))
        }
        #expect(await imports.drain(owner) == nil)
        #expect(await imports.drain(owner) == nil)
        #expect(ids.count == 1)
        let meeting = try await app.library.meeting(try #require(ids.first))
        #expect(meeting.transcription != nil)
        #expect(meeting.speakers.contains { $0.label == "主持人" })
        #expect(!app.catalog.onDeviceSTT.calls.get.isEmpty)
        #expect(await model.dispatch(url: "https://meet.google.com/abc-defg-hij", instructions: "", joinAt: Date().addingTimeInterval(900)))
        _ = await signals.next()
        await model.refresh()
        let future = try #require(model.items.first(where: { $0.status == "scheduled" }))
        await model.leave(future.id)
    }

    @Test(.enabled(if: api != nil && email != nil && ProcessInfo.processInfo.environment["MBOT_AUDIO_ID"] != nil))
    func savesARecordedMeetingFromTheLiveBackend() async throws {
        let (service, owner) = try await signIn()
        let id = try #require(ProcessInfo.processInfo.environment["MBOT_AUDIO_ID"])
        let model = MbotAttendances(http: service, owner: { owner })
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".webm")
        defer { try? FileManager.default.removeItem(at: file) }
        await model.saveAudio(id, to: file)
        #expect(model.error == nil)
        let bytes = try Data(contentsOf: file)
        #expect(bytes.starts(with: [0x1a, 0x45, 0xdf, 0xa3]))
        await model.saveAudio(UUID().uuidString, to: file)
        #expect(model.error != nil)
        let unchanged = try Data(contentsOf: file)
        #expect(unchanged == bytes)
    }

    @Test(.enabled(if: api != nil && email != nil))
    func managesAnIsolatedMCPConnectionThroughTheLiveBackend() async throws {
        let (service, owner) = try await signIn()
        let api = try #require(Self.api)
        let connections = MCPConnections(http: service, apiURL: api, user: owner, owner: { owner })
        await connections.create(name: "Codex", permissions: [.dispatch], folderIds: [])
        let grant = try #require(connections.grants.first)
        #expect(connections.token != nil)
        connections.forgetToken()
        await connections.refresh()
        #expect(!connections.failed && connections.token == nil)
        let loaded = connections.grants.first { $0.id == grant.id }
        #expect(loaded?.name == "Codex")
        #expect(loaded?.folderIds == [])
        #expect(loaded?.scopes.sorted() == ["mbot:dispatch", "meetings:read"])
        await connections.revoke(grant.id)
        #expect(!connections.failed)
        await connections.refresh()
        #expect(!connections.failed && !connections.grants.contains { $0.id == grant.id })
    }

    @Test(.enabled(if: api != nil && email != nil))
    func scheduleAndCancelFollowUpThroughTheLiveBackend() async throws {
        let (service, owner) = try await signIn()
        let model = MbotAttendances(http: service, owner: { owner })
        let date = Date(timeIntervalSinceNow: 7200)
        let link = "https://meet.google.com/sch-test-abc"
        let job = "整理會後決議"
        let scheduled = await model.dispatch(url: link, instructions: "", afterMeeting: job, joinAt: date)
        try #require(scheduled)
        let item = try #require(model.items.first { $0.live && $0.meetingUrl == link })
        #expect(item.status == "scheduled")
        let time = try #require(item.scheduledDate)
        #expect(abs(time.timeIntervalSince(date)) < 1)
        let repeated = await model.dispatch(url: link, instructions: "", afterMeeting: job, joinAt: date)
        #expect(repeated)
        #expect(model.items.filter { $0.live && $0.meetingUrl == link }.count == 1)
        #expect(model.followUps.filter { $0.attendanceId == item.id }.map(\.instructions) == [job])
        let conflict = await model.dispatch(url: link, instructions: "", afterMeeting: "另一個任務", joinAt: date)
        #expect(!conflict)
        await model.refresh()
        #expect(model.error != nil)
        await model.leave(item.id)
        #expect(model.error == nil)
        #expect(model.items.first { $0.id == item.id }?.status == "cancelled")
        #expect(model.followUps.first { $0.attendanceId == item.id }?.status == "cancelled")
        let zoom = await model.dispatch(url: "https://zoom.us/j/1234567890", instructions: "")
        #expect(!zoom && model.error != nil)
    }

    @Test(.enabled(if: api != nil && email != nil), .timeLimit(.minutes(3)))
    func relaysAgentCommandsThroughTheLiveBackend() async throws {
        let (service, owner) = try await signIn()
        let log = Log()
        let handlers = MacCommandHandlers(
            recordingStart: { title in log.handled.append("recording_start:\(title ?? "")"); return ["recording": .bool(true)] },
            recordingStop: { log.handled.append("recording_stop"); return ["recording": .bool(false)] },
            recordingStatus: { log.handled.append("recording_status"); return ["recording": .bool(true)] },
            speakerRename: { _, speaker, name in log.handled.append("speaker_rename:\(speaker.rawValue)=\(name)"); return ["name": .string(name)] },
            speakerLearnVoice: { _, _, _ in throw MacRefusal("not_in_live_test") },
            vocabularyAdd: { term in log.handled.append("vocabulary_add:\(term)"); return ["added": .bool(true)] },
            transcriptCorrect: { _, _, from, to in log.handled.append("transcript_correct:\(from)>\(to)"); return ["changedUtterances": .int(5)] },
            actionItemCreate: { _, text, _, due in
                log.handled.append("action_item_create:\(text):\(due.map { "\($0.dateComponents.month!)/\($0.dateComponents.day!)" } ?? "-")")
                return ["index": .int(3)]
            },
            folder: { _ in nil })
        let relay = MbotRelay(http: service, owner: { owner }, handlers: handlers, device: "Live test Mac", interval: .milliseconds(500))
        let deadline = Date().addingTimeInterval(150)
        while !log.handled.contains(where: { $0.hasPrefix("transcript_correct") }), Date() < deadline {
            await relay.poll()
            try await Task.sleep(for: .milliseconds(500))
        }
        print("MBOT_LIVE handled:", log.handled)
        // The agent sends the start twice under one requestId; the Mac runs it once.
        #expect(log.handled.filter { $0.hasPrefix("recording_start") } == ["recording_start:客戶訪談"])
        #expect(log.handled.contains("action_item_create:週五前寄新版報價給客戶:12/19"))
        #expect(log.handled.contains("transcript_correct:星河二號>星河二代"))
    }
}
