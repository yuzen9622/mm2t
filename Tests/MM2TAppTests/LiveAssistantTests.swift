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
        await session.end()?.value
        #expect(!assistant.canSend && session.assistant == nil)
    }
}
