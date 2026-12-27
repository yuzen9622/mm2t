import Foundation
import Testing
@testable import MM2TApp

private actor IdentityHTTP: MbotHTTP {
    var decisions: [Bool] = []

    func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
        #expect(owner == "owner")
        if path == ["mbot", "accounts"] {
            return (Data(#"{"accounts":[{"id":"1","provider":"teams","email":"a@example.org"}],"providers":["google","teams"]}"#.utf8), 200)
        }
        if path.last == "connect" {
            let host = path[1] == "google" ? "accounts.google.com" : "wrong.example.org"
            return (Data("{\"url\":\"https://\(host)/consent\"}".utf8), 200)
        }
        let root = ["mbot", "attendances", "meeting", "approvals"]
        if method == "GET" {
            #expect(path == root)
            return (Data(#"{"approvals":[{"id":"request","sender":"同名","question":"開啟白板","expiresAt":"2099-12-01T00:00:00.000Z"},{"id":"old","sender":"A","question":"舊要求","expiresAt":"2020-12-01T00:00:00.000Z"}]}"#.utf8), 200)
        }
        #expect(method == "POST" && path == root + ["request"])
        let payload = try JSONDecoder().decode([String: Bool].self, from: #require(body))
        #expect(payload.count == 1)
        let allow = try #require(payload["allow"])
        decisions.append(allow)
        return (Data("{\"accepted\":\(allow)}".utf8), 200)
    }
}

@MainActor @Suite struct MbotIdentityTests {
    @Test(arguments: [true, false]) func decisionOnlyAppliesToOneLiveRequest(allow: Bool) async throws {
        let http = IdentityHTTP()
        let model = MbotAttendances(http: http, owner: { "owner" })
        let pending = await model.approvals("meeting")
        #expect(pending.count == 2)
        let first = try #require(pending.first)
        #expect(first.question == "開啟白板")
        #expect(await model.decide(first, attendance: "meeting", allow: allow))
        let expired = try #require(pending.last)
        #expect(await !model.decide(expired, attendance: "meeting", allow: true))
        #expect(await http.decisions == [allow])
    }

    @Test func onlyOpensTheConfiguredProvider() async throws {
        let model = MbotAttendances(http: IdentityHTTP(), owner: { "owner" })
        let page = await model.meetAccounts()
        #expect(page?.accounts.first?.provider == "teams")
        #expect(await model.connectMeet("google")?.host == "accounts.google.com")
        #expect(await model.connectMeet("teams") == nil)
    }
}
