import Foundation
import MM2TCore
@testable import MM2TProviders
import Testing
@testable import MM2TApp

@MainActor @Suite struct LiveRoomAgentTests {
    let model = FakeLLM()
    private static let edit = #"{"ops":[{"op":"upsertItem","id":"board","collection":"nodes","item":{"id":"n","label":"週五上線"}}]}"#
    private static func snapshot(_ version: String = "v1", label: String = "週四上線") throws -> CollabRoomComponents {
        let json = #"{"version":"\#(version)","status":"live","components":[{"id":"board","kind":"whiteboard","title":"上市計畫","building":false,"updatedAt":"2026-12-18T10:00:00Z","source":"command","nodes":{"n":{"id":"n","shape":"card","label":"\#(label)"}}}]}"#
        return try CollabComponent.snapshotDecoder().decode(CollabRoomComponents.self, from: Data(json.utf8))
    }
    private static func receipt(_ count: Int) throws -> CollabOpsResult {
        try JSONDecoder().decode(CollabOpsResult.self, from: Data(#"{"applied":\#(count),"duplicate":false}"#.utf8))
    }

    @Test func shortCorrectionsCoalesceAndNewCaptionsDuringGenerationAreNotLost() async throws {
        let gate = Gate<Bool>()
        model.holds.set(["answer": gate])
        model.answerChunks.set([Self.edit])
        var writes: [CollabOpBatch] = []
        var stages: [String] = []
        let agent = LiveRoomAgent(delay: .milliseconds(15), read: { try Self.snapshot(label: writes.isEmpty ? "週四上線" : "週五上線") }, write: {
            writes.append($0)
            // The stream records its input before it reads the scripted response.
            if writes.count == 1 { model.answerChunks.set([#"{"comment":"確認時間"}"#]) }
            return try Self.receipt($0.ops.count)
        }, activity: { stages.append($0) }, build: { .ready(model) })
        agent.observe("上市計畫")
        agent.observe("改成週五")
        try #require(await eventually { model.answerInputs.get.count == 1 })
        agent.observe("留言確認時間")
        await gate.open(true)
        try #require(await eventually { writes.count == 2 && stages.last == "saved" })
        #expect(writes[0].ops.count == 2)
        #expect(writes[1].agent?.comment == "確認時間")
        #expect(model.answerInputs.get[1].contains("改成週五"))
        #expect(model.answerInputs.get[1].contains("留言確認時間"))
        #expect(stages == ["reviewing","saving","saved","reviewing","saving","saved"])
        agent.setEnabled(false)
        agent.observe("留言確認時間")
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.answerInputs.get.count == 2)
        agent.stop()
    }

    @Test func hostInterruptsObservationAndStaleVersionReplansWithoutReplayingTheOldPatch() async throws {
        model.answerChunks.set([Self.edit])
        model.holdsStream.set(true)
        var writes: [CollabOpBatch] = []
        var reads = 0
        let agent = LiveRoomAgent(delay: .milliseconds(10), read: {
            reads += 1
            return try Self.snapshot("v" + String(reads), label: writes.count == 2 ? "週五上線" : "週四上線")
        }, write: {
            writes.append($0)
            if writes.count == 1 { throw CollabError.server(status: 409) }
            return try Self.receipt($0.ops.count)
        }, activity: { _ in }, build: { .ready(model) })
        agent.observe("改成週五")
        try #require(await eventually { model.answerInputs.get.count == 1 })
        model.holdsStream.set(false)
        let id = UUID()
        let answer = try await agent.request(id: id, question: "把白板改成週五上線", context: "先前的決議", provider: model)
        agent.stop()
        #expect(answer.contains("已更新"))
        #expect(writes.map(\.batchId) == [id, id])
        #expect(writes.map { $0.agent?.version } == ["v2", "v3"])
        #expect(model.answerInputs.get.last?.contains("其他人剛編輯過") == true)
    }

    @Test func checksBeforeContinuingAndStopsOnDivergence() async throws {
        model.answerChunks.set([#"{"more":true,"ops":[{"op":"upsertItem","id":"board","collection":"nodes","item":{"id":"n","label":"週五上線"}}]}"#])
        var writes = 0
        var stages: [String] = []
        let agent = LiveRoomAgent(read: { try Self.snapshot() }, write: {
            writes += 1
            return try Self.receipt($0.ops.count)
        }, activity: { stages.append($0) }, build: { .ready(model) })
        let message = try await agent.request(id: UUID(), question: "改成週五上線，再接到下張卡", context: "", provider: model)
        #expect(writes == 1)
        #expect(model.answerInputs.get.count == 1)
        #expect(message.contains("已停止"))
        #expect(stages.last == "failed")
        #expect(!LiveRoomAgent.readOnlyQuestion("可以把第一張和第三張連起來嗎？"))
    }

    @Test func captionStepsSeeCommittedChangesAndStopWhenModelRepeats() async throws {
        model.answerChunks.set([#"{"more":true,"comment":"確認時間"}"#])
        var writes = 0
        var stages: [String] = []
        let agent = LiveRoomAgent(delay: .milliseconds(10), read: { try Self.snapshot() }, write: {
            writes += 1
            return try Self.receipt($0.ops.count)
        }, activity: { stages.append($0) }, build: { .ready(model) })
        agent.observe("請留言確認時間，再更新卡片")
        try #require(await eventually { stages.last == "failed" })
        #expect(writes == 1)
        #expect(model.answerInputs.get.count == 2)
        #expect(model.answerInputs.get.last?.contains("已留言") == true)
        agent.stop()
    }

    @Test func limitsRunawayStepsAndUsesDistinctBatchIDs() async throws {
        var writes: [UUID] = []
        model.answerChunks.set([#"{"more":true,"comment":"0"}"#])
        let agent = LiveRoomAgent(read: { try Self.snapshot() }, write: {
            writes.append($0.batchId)
            model.answerChunks.set([#"{"more":true,"comment":"\#(writes.count)"}"#])
            return try Self.receipt($0.ops.count)
        }, activity: { _ in }, build: { .ready(model) })
        let message = try await agent.request(id: UUID(), question: "請留言", context: "", provider: model)
        #expect(message.contains("上限"))
        #expect(Set(writes).count == 6)
        #expect(model.answerInputs.get.count == 6)
    }

    @Test func invalidOrDestructiveBackgroundOpsRejectTheWholeTurn() throws {
        let components = try Self.snapshot().components
        for response in [
            #"{"ops":[{"op":"removeItem","id":"board","collection":"nodes","itemId":"n"}],"comment":"已刪除"}"#,
            #"{"ops":[{"op":"set","id":"board","field":"title","value":"OK"},{"op":"remove","id":"board"}]}"#,
            #"{"ops":[{"op":"set","id":"wrong","field":"title","value":"更名"}]}"#,
            #"{"ops":[{"op":"upsertItem","id":"board","collection":"nodes","item":{"id":"wrong","label":"錯誤"}}]}"#,
            #"{"answer":"已經改好"}"#,
        ] {
            #expect(throws: (any Error).self) { try RoomAgentPlan(response, components: components, question: nil) }
        }
        #expect(throws: (any Error).self) { try RoomAgentPlan(Self.edit, components: components, question: "不要改") }
        #expect(try RoomAgentPlan("{}", components: components, question: nil).ops.isEmpty)
    }
}

// Run against the isolated backend seeded by apps/web/e2e/services.ts. Only the model is scripted.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_ROOM_AGENT_E2E"] == "1"))
func liveRoomAgentRoundTrip() async throws {
    let api = URL(string: "http://127.0.0.1:4091")!
    let web = URL(string: "http://127.0.0.1:4090")!
    let urlSession = URLSession(configuration: .ephemeral)
    defer { urlSession.finishTasksAndInvalidate() }
    var login = URLRequest(url: api.appending(path: "v1/auth/dev"))
    login.httpMethod = "POST"
    login.setValue("application/json", forHTTPHeaderField: "Content-Type")
    login.httpBody = Data(#"{"email":"host@example.test","name":"主持人"}"#.utf8)
    let (data, _) = try await urlSession.data(for: login)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let token = try #require(body["accessToken"] as? String)
    let stored = try JSONSerialization.data(withJSONObject: [
        "apiURL": api.absoluteString, "user": body["user"] as Any,
        "tokens": ["accessToken": token, "refreshToken": body["refreshToken"] as Any]
    ])
    let credentials = MemoryCredentials()
    try credentials.save(Secret(String(decoding: stored, as: UTF8.self)), for: .collabAccount)
    let account = CollabAccount(configuration: .init(apiURL: api, webURL: web), credentials: credentials,
                                pendingEndsFile: try temporaryDirectory().appending(path: "pending.json"), session: urlSession)
    await account.refreshProfile()
    let owner = try #require(account.user?.id)
    var scripted = FakeLLM()
    let cards = "創建三個卡片，需求、設計、驗收，然後把新增的第一張連到第二張，再把第二張連到第三張"
    // The next decision cannot be produced without the real, server-assigned board ID and saved order.
    scripted.answerForInput = { input in
        guard let data = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any],
              data["question"] as? String == cards, let steps = data["completedSteps"] as? [String],
              !steps.isEmpty, let board = (data["workspace"] as? [[String: Any]])?.first,
              let id = board["id"] as? String, let nodes = board["nodesOrder"] as? [String],
              nodes == ["launch", "z", "a", "c"], let edges = board["edges"] as? [[String: Any]] else { return nil }
        if steps.count == 1 && edges.isEmpty {
            return #"{"more":true,"ops":[{"op":"upsertItem","id":"\#(id)","collection":"edges","item":{"id":"first","from":"\#(nodes[1])","to":"\#(nodes[2])"}}]}"#
        }
        guard steps.count == 2, edges.first?["id"] as? String == "first" else { return "{}" }
        return #"{"ops":[{"op":"upsertItem","id":"\#(id)","collection":"edges","item":{"id":"second","from":"\#(nodes[2])","to":"\#(nodes[3])"}}]}"#
    }
    let model = scripted
    let session = CollabSession(account: account, title: "Agent test", now: Date.init) { (.own, { .ready(model) }) }
    let captions = LiveCaptions(now: Date.init)
    captions.set(.live)
    session.captionsActive = { captions.isActive }
    captions.onFinalized = { [weak session] in session?.finalized($0) }
    session.assistantContext = { "上市計畫" }
    session.confirmSharing()
    session.startSharing()
    defer { _ = session.end() }
    try #require(await eventually { session.assistant?.ready == true })
    let chat = try #require(session.assistant)
    let room = try #require(session.room)
    func ask(_ question: String, response: String) async throws {
        let before = chat.turns.count
        model.answerChunks.set([response])
        chat.draft = question
        chat.send()
        try #require(await eventually { chat.turns.count == before + 1 && chat.turns.last?.answer != nil })
    }
    try await ask("建立上市白板", response: #"{"ops":[{"op":"create","id":"board","kind":"whiteboard","title":"上市","source":"command"},{"op":"upsertItem","id":"board","collection":"nodes","item":{"id":"launch","label":"週四","shape":"card"}}]}"#)
    let board = try #require(try await account.service.components(in: room.roomId, owner: owner).components.first)
    try await ask("第一個改成週五", response: #"{"ops":[{"op":"upsertItem","id":"\#(board.id)","collection":"nodes","item":{"id":"launch","label":"週五"}}]}"#)
    #expect(model.answerInputs.get.last?.contains("建立上市白板") == true)
    let revised = try #require(try await account.service.components(in: room.roomId, owner: owner).components.first)
    #expect(revised.itemsByWireID[.nodes]?[Data("launch".utf8)]?["label"] == .string("週五"))
    model.answerChunks.set([#"{"comment":"確認週五時段"}"#])
    captions.receive(.partial("請留言"))
    try await Task.sleep(for: .milliseconds(100))
    #expect(model.answerInputs.get.count == 2)
    let start = ContinuousClock.now
    captions.receive(.final("請留言確認週五時段"))
    while start.duration(to: .now) < .seconds(5) && (model.answerInputs.get.count < 3 || chat.agentStage != "saved") {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(model.answerInputs.get.count == 3 && chat.agentStage == "saved")
    var request = URLRequest(url: api.appending(path: "v1/rooms/\(room.roomId)/workspace"))
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    let (workspace, _) = try await urlSession.data(for: request)
    #expect(String(decoding: workspace, as: UTF8.self).contains("確認週五時段"))
    print("Final caption to confirmed workspace comment (scripted model):", start.duration(to: .now))
    model.answerChunks.set([#"{"comment":"請行銷組確認"}"#])
    session.run(command: "請留言提醒行銷組確認")
    try #require(await eventually { session.commandStatus == .completed("已留言「請行銷組確認」") })
    let (afterShortcut, _) = try await urlSession.data(for: request)
    #expect(String(decoding: afterShortcut, as: UTF8.self).contains("請行銷組確認"))
    let before = model.answerInputs.get.count
    try await ask(cards, response: #"{"ops":[{"op":"upsertItem","id":"\#(board.id)","collection":"nodes","item":{"id":"z","label":"需求","shape":"card"}},{"op":"upsertItem","id":"\#(board.id)","collection":"nodes","item":{"id":"a","label":"設計","shape":"card"}},{"op":"upsertItem","id":"\#(board.id)","collection":"nodes","item":{"id":"c","label":"驗收","shape":"card"}},{"op":"upsertItem","id":"\#(board.id)","collection":"edges","item":{"id":"guess","from":"a","to":"z"}}]}"#)
    #expect(model.answerInputs.get.count == before + 3)
    #expect(chat.turns.last?.answer?.contains("需求 → 設計") == true)
    #expect(chat.turns.last?.answer?.contains("設計 → 驗收") == true)
    let linked = try #require(try await account.service.components(in: room.roomId, owner: owner).components.first)
    #expect(linked.itemsByWireID[.nodes]?.count == 4)
    #expect(linked.itemsByWireID[.edges]?.count == 2)
    #expect(linked.itemsByWireID[.edges]?[Data("first".utf8)]?["from"] == .string("z"))
    #expect(linked.itemsByWireID[.edges]?[Data("first".utf8)]?["to"] == .string("a"))
    #expect(linked.itemsByWireID[.edges]?[Data("second".utf8)]?["from"] == .string("a"))
    #expect(linked.itemsByWireID[.edges]?[Data("second".utf8)]?["to"] == .string("c"))
    await session.end()?.value
}
