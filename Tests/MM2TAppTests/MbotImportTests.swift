import Foundation
import Testing
@testable import MM2TApp

@MainActor @Suite struct MbotImportTests {
    private actor Store: MbotHTTP {
        var attempts = 0
        var completed = false
        var reports: [String] = []

        func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
            #expect(owner == "owner")
            if path.last == "claim" {
                attempts += 1
                if attempts == 1 { throw URLError(.notConnectedToInternet) }
                if completed { return (Data("{}".utf8), 200) }
                return (Data(#"{"recording":{"attendanceId":"6f9864c1-65ea-4179-a2cd-1a09d641945d","postMode":"local","platform":"meet","meetingUrl":"https://example.test","botName":"Mbot","status":"left","capture":"recording"}}"#.utf8), 200)
            }
            let report = try JSONDecoder().decode([String: String].self, from: body ?? Data())
            reports.append(report["result"] ?? "")
            if reports.count == 1 { throw URLError(.networkConnectionLost) }
            completed = true
            return (Data("{}".utf8), 200)
        }
    }

    @Test func signInAndReconnectRecoverALostReportWithoutCreatingAnotherMeeting() async throws {
        let backend = Store()
        let stream = AsyncStream<Void>.makeStream()
        var created = Set<String>()
        var owner: String? = "owner"
        let imports = MbotImports(http: backend, mac: UUID().uuidString, available: { owner }, changes: { stream.stream }) { item, _ in
            #expect(item.postMode == "local")
            created.insert(item.id)
        }
        imports.connect(owner: owner)
        for count in 1...3 {
            stream.continuation.yield(())
            for _ in 0..<100 {
                if await backend.attempts >= count { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        for _ in 0..<100 {
            if await backend.completed { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.completed)
        #expect(await backend.reports == ["done", "done"])
        #expect(created.count == 1)
        owner = nil
        imports.connect(owner: nil)
        let count = await backend.attempts
        await imports.drain("owner")
        #expect(await backend.attempts == count)
    }
}
