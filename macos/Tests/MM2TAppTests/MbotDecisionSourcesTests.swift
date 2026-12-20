import Foundation
@testable import MM2TApp
@testable import MM2TCore
import Testing

@MainActor @Suite struct MbotDecisionSourcesTests {
    @Test func syncedDecisionsAndActionsKeepResolvableUtteranceIDs() async throws {
        let world = try World()
        var meeting = try await world.recordedMeeting()
        let original = try #require(meeting.utterances.first)
        let source = original.id
        meeting.outputs.summary = Summary(decisions: [.init(text: "B 方案", sources: [source])],
            discussionPoints: [.init(text: "先比較預算", sources: [source])],
            actionItems: [.init(text: "寄報價單", owner: nil, sources: [source]),
                          .init(text: "通知採購", owner: nil, sources: [])])
        let view = CloudSyncView(meeting, done: [0], names: [:], me: "本人")
        let encoded = try CloudSync.encoder().encode(view)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let lines = try #require(object["transcript"] as? [[String: Any]])
        let first = try #require(lines.first)
        #expect(first["id"] as? String == source.rawValue)
        #expect(first["start"] as? Double == original.range.start)
        let summary = try #require(object["summary"] as? [String: Any])
        #expect(summary["decisions"] as? [String] == ["B 方案"])
        #expect(summary["decisionSources"] as? [[String]] == [[source.rawValue]])
        #expect(summary["discussionSources"] as? [[String]] == [[source.rawValue]])
        let actions = try #require(summary["actionItems"] as? [[String: Any]])
        #expect(actions[0]["sources"] as? [String] == [source.rawValue])
        #expect((actions[1]["sources"] as? [String] ?? []).isEmpty)
        #expect(actions[0]["done"] as? Bool == true)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("voiceprint"))
    }
}
