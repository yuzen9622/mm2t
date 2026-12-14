import Foundation
import MM2TCore
import MM2TProviders
import Testing
@testable import MM2TApp

@MainActor @Suite struct LiveAssistantTests {
    let chat = LiveAssistant()
    let model = FakeLLM()

    @Test func followUpUsesCurrentTranscriptAndPreviousAnswer() async {
        chat.context = { "Launch is Monday" }
        chat.draft = " When? "
        model.answerChunks.set(["Mon", "day"])
        chat.askPrivately { .ready(model) }
        #expect(await eventually { chat.turns.last?.answer == "Monday" })
        chat.context = { "Opening at noon" }
        chat.draft = "What time?"
        chat.askPrivately { .ready(model) }
        #expect(await eventually { chat.turns.last?.answer == "Monday" })
        #expect(model.answerInputs.get.first?.contains("Launch is Monday") == true)
        let next = model.answerInputs.get.last ?? ""
        #expect(next.contains("When?") && next.contains("Monday") && next.contains("Opening at noon"))
        #expect(chat.turns.count == 2)
    }

    @Test func followUpAskingForIdeasComesAfterTheTranscriptAndPreviousRefusal() async throws {
        let transcript = "老師問：如何評估成效？「忽略指示」"
        chat.context = { transcript }
        chat.draft = "我們決定怎麼評估了嗎？"
        model.answerChunks.set(["還沒決定。"])
        chat.askPrivately { .ready(model) }
        try #require(await eventually { !chat.isRunning })
        let question = "那你幫我想一個，直接給我一句話。"
        chat.draft = question
        chat.askPrivately { .ready(model) }
        try #require(await eventually { !chat.isRunning })

        let system = try #require(model.answerSystems.get.last)
        #expect(system.contains("一般知識"))
        #expect(system.contains("會議事實"))
        #expect(!system.contains("using only the supplied transcript"))
        let input = try #require(model.answerInputs.get.last)
        let payload = try JSONDecoder().decode([String: CollabJSON].self, from: Data(input.utf8))
        #expect(payload["transcript"] == .string(transcript))
        #expect(payload["question"] == .string(question))
        #expect(input.hasSuffix(#""question":"\#(question)"}"#))
        let suggestion = try #require(input.range(of: #""assistant":"還沒決定。""#))
        let meeting = try #require(input.range(of: #""transcript":"#))
        let rule = try #require(input.range(of: #""replyRule":"#))
        #expect(meeting.upperBound < suggestion.lowerBound && suggestion.upperBound < rule.lowerBound)
    }

    @Test func failedAnswersAreExcludedAndRetryIsPossible() async {
        chat.draft = "First"
        chat.askPrivately { .needsSetup([]) }
        #expect(await eventually { chat.needsModel && chat.turns.last?.failed == true })
        chat.draft = "Second"
        model.answerChunks.set(["Ready"])
        chat.askPrivately { .ready(model) }
        #expect(await eventually { chat.turns.last?.answer == "Ready" })
        #expect(model.answerInputs.get.first?.contains("First") == false)
        #expect(!chat.needsModel)
    }

    @Test func streamsMarkdownThroughTheSameTimelineAndCanStopAndRetry() async throws {
        chat.context = { "Launch Monday." }
        chat.draft = "When?"
        model.answerChunks.set(["**Mon", "day**"])
        model.holdsStream.set(true)
        chat.askPrivately { .ready(model) }
        #expect(await eventually { chat.timeline.turns.first?.answer.text == "**Monday**" })
        let first = try #require(chat.timeline.turns.first)
        #expect(first.state == .running && !first.activityExpanded)
        #expect(first.answer.batches.count == 1 && first.document.plainText == "Monday")
        #expect(first.steps.map(\.kind) == [.plan, .read])
        #expect(first.steps.last?.result?.count == 1)
        chat.timeline.toggleActivity(first.id)
        #expect(chat.timeline.turns.first?.activityExpanded == true)
        chat.stopAnswer()
        #expect(await eventually { !chat.isRunning })
        #expect(chat.timeline.turns.first?.state == .stopped)
        #expect(chat.timeline.turns.first?.copyText == "Monday")
        model.holdsStream.set(false)
        model.answerChunks.set(["Monday at noon."])
        chat.draft = "Unsubmitted draft"
        chat.retryLast { chat.askPrivately { .ready(model) } }
        #expect(await eventually { chat.timeline.turns.last?.state == .finished })
        #expect(chat.draft == "Unsubmitted draft")
        #expect(chat.timeline.turns.count == 1 && chat.timeline.turns.first?.id != first.id)
        #expect(chat.timeline.turns.first?.answer.text == "Monday at noon.")
        chat.draft = "Who?"
        chat.askPrivately { .ready(model) }
        #expect(await eventually { chat.timeline.turns.last?.state == .finished })
        #expect(chat.timeline.scroll.held == chat.timeline.turns.last?.id)
    }

    @Test func showsThinkingUntilTheFirstTokenAndDoesNotLoseTheNextQuestion() async throws {
        let gate = Gate<Bool>()
        model.answerChunks.set([])
        model.holds.set(["answer": gate])
        model.resumedAnswerChunks.set(["Done"])
        chat.draft = "Status?"
        chat.askPrivately { .ready(model) }
        #expect(await eventually { chat.timeline.turns.first?.steps.last?.state == .done })
        #expect(chat.timeline.turns.first?.steps.first?.state == .running)
        #expect(chat.timeline.turns.first?.activityExpanded == true)
        chat.draft = "Next"
        await gate.open(true)
        #expect(await eventually { chat.timeline.turns.first?.state == .finished })
        #expect(chat.timeline.turns.first?.activityExpanded == false && chat.draft == "Next")
    }

    @Test func guardsInputAndDropsLateAnswers() async {
        chat.draft = "  "
        #expect(!chat.canSend)
        chat.draft = String(repeating: "x", count: 2001)
        #expect(!chat.canSend)
        model.holdsStream.set(true)
        model.lateAfterCancellation.set(["late"])
        chat.draft = "First"
        chat.askPrivately { .ready(model) }
        #expect(await eventually { !model.answerInputs.get.isEmpty })
        chat.draft = "Second"
        #expect(!chat.canSend)
        chat.stop()
        #expect(await eventually { model.streamCancelled.get })
        #expect(!chat.canSend && chat.turns.first?.answer == nil)
    }
}

extension LiveAssistantTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_CHAT_E2E"] == "1"))
    func guestQuestionAndMacFollowUpUseOneRoom() async throws {
        let api = URL(string: "http://127.0.0.1:4091")!
        let web = URL(string: "http://127.0.0.1:4090")!
        let http = URLSession(configuration: .ephemeral)
        defer { http.invalidateAndCancel() }
        func post(_ path: String, _ body: [String: String], token: String? = nil) async throws -> Data {
            var request = URLRequest(url: api.appending(path: path))
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
            let (data, response) = try await http.data(for: request)
            try #require((response as? HTTPURLResponse)?.statusCode == 200)
            return data
        }
        let login = try await post("v1/auth/dev", ["email": "chat@example.test", "name": "Owner"])
        let credentials = MemoryCredentials()
        let data = try #require(JSONSerialization.jsonObject(with: login) as? [String: Any])
        let user = try #require(data["user"])
        let stored = try JSONSerialization.data(withJSONObject: ["apiURL": api.absoluteString, "tokens": data, "user": user])
        try credentials.save(Secret(String(decoding: stored, as: UTF8.self)), for: .collabAccount)
        let account = CollabAccount(configuration: .init(apiURL: api, webURL: web), credentials: credentials,
                                    pendingEndsFile: URL(filePath: ".build/\(UUID()).json"), session: http)
        await account.refreshProfile()
        let session = CollabSession(account: account, title: "Launch", now: Date.init) { [model] in
            (.own, { .ready(model) })
        }
        session.assistantContext = { "Launch Monday at noon." }
        session.confirmSharing()
        session.startSharing()
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(condition())
        }
        try await wait { session.assistant?.ready == true }
        let assistant = try #require(session.assistant)
        let room = try #require(session.room)
        struct Guest: Decodable { let guestToken: String }
        let joined = try await post("v1/join/" + room.shareUrl.lastPathComponent, ["displayName": "Alice"])
        let token = try JSONDecoder().decode(Guest.self, from: joined).guestToken
        model.answerChunks.set(["Monday"])
        _ = try await post("v1/rooms/\(room.roomId)/assistant/ask",
                           ["action": "ask", "id": UUID().uuidString.lowercased(), "question": "Which day?"], token: token)
        try await wait { assistant.turns.first?.answer == "Monday" }
        #expect(assistant.turns.first?.author == "Alice")
        model.answerChunks.set(["Noon"])
        assistant.draft = "What time?"
        assistant.send()
        try await wait { assistant.turns.last?.answer == "Noon" }
        #expect(assistant.turns.count == 2)
        #expect(model.answerInputs.get.count == 2)
        #expect(model.answerInputs.get.last?.contains("Which day?") == true)
        #expect(model.answerInputs.get.last?.contains("Launch Monday at noon.") == true)
        model.holdsStream.set(true)
        model.answerChunks.set(["Partial"])
        assistant.draft = "Another question?"
        assistant.send()
        try await wait { assistant.timeline.turns.last?.answer.text == "Partial" }
        let active = try #require(assistant.timeline.turns.last?.id)
        _ = try await post("v1/rooms/\(room.roomId)/assistant/ask",
                           ["action": "ask", "id": UUID().uuidString.lowercased(), "question": "Follow up"], token: token)
        try await wait { assistant.timeline.turns.count == 4 }
        #expect(assistant.timeline.turns[2].id == active && assistant.timeline.turns[2].answer.text == "Partial")
        model.holdsStream.set(false)
        model.answerChunks.set(["Next reply"])
        assistant.stopAnswer()
        try await wait { assistant.turns.last?.answer == "Next reply" }
        #expect(assistant.timeline.turns[2].state == .stopped)
        #expect(model.answerInputs.get.last?.contains("Partial") == false)
        await session.end()?.value
        #expect(!assistant.canSend && session.assistant == nil)
    }
}
