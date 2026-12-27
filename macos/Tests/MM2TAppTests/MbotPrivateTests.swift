import Foundation
import Testing
@testable import MM2TApp

private actor PrivateHTTP: MbotHTTP {
    let request: String
    var bodies = [[String: String]]()
    var confirmations = 0

    init(_ id: UUID) { request = id.uuidString.lowercased() }

    func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
        let root = ["mbot", "attendances", "meeting", "assistant", "requests"]
        #expect(owner == "owner")
        if method == "POST" {
            #expect(path == root)
            bodies.append(try JSONDecoder().decode([String: String].self, from: #require(body)))
            if bodies.count == 1 { throw URLError(.networkConnectionLost) }
            return (Data("""
                {"requestId":"\(request)","status":"succeeded","clientAction":"open_component","roomId":"room","componentId":"original"}
                """.utf8), 200)
        }
        #expect(method == "GET" && path == root + [request])
        confirmations += 1
        return (Data("""
            {"requestId":"\(request)","status":"succeeded","opened":\(confirmations > 1)}
            """.utf8), 200)
    }
}

@MainActor @Suite struct MbotPrivateTests {
    @Test(arguments: [true, false]) func openRequiresBrowserConfirmation(browser: Bool) async throws {
        let id = UUID()
        let http = PrivateHTTP(id)
        let model = MbotAttendances(http: http, owner: { "owner" })
        let reply = try await model.operate("meeting", requestID: id, question: "幫我開啟白板", useAppModel: true,
            build: { Issue.record("Direct opens must bypass the model"); throw URLError(.badURL) }, progress: { _ in }) { room, board in
                #expect(room == "room" && board == "original")
                return browser
            }
        let expected = ["requestId": id.uuidString.lowercased(), "action": "open_whiteboard"]
        #expect(await http.bodies == [expected, expected])
        #expect(await http.confirmations == (browser ? 2 : 0))
        #expect(reply.contains("已開啟") == browser)
        #expect(model.reopenBoardAttendance == (browser ? nil : "meeting"))
    }

    @Test func selectiveRouting() {
        for text in ["有白板嗎", "請先不要打開白板", "放三張卡", "第三張改成驗收", "暫停持續整理", "更新甘特圖"] {
            #expect(MbotAttendances.workspaceQuestion(text))
            #expect(!MbotAttendances.openOnly(text))
        }
        #expect(!MbotAttendances.workspaceQuestion("這場會議討論了哪些風險？"))
    }
}
