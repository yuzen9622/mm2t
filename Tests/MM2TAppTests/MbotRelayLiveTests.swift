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

    @Test(.enabled(if: api != nil && email != nil), .timeLimit(.minutes(3)))
    func relaysAgentCommandsThroughTheLiveBackend() async throws {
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
