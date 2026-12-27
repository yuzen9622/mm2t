import Foundation
import Testing
@testable import MM2TApp
@testable import MM2TCore

@MainActor @Suite struct SummaryCitationTests {
    @Test func opensLegacySummaryWithoutCitationSuffixesAndKeepsSourceNavigation() async throws {
        let world = try World()
        var meeting = try await world.recordedMeeting()
        try #require(meeting.utterances.count >= 4)
        let sources = Array(meeting.utterances.prefix(2).map(\.id))
        #expect(sources == [UtteranceID("u1"), UtteranceID("u2")])
        meeting.utterances[0].text = "測試型號 U2 與 U7"
        let markdown = """
        ## 氣溫
        北部週末降溫。 (u1、u2、u4)
        中南部回溫（u3）。

        """
        let literal = "測試 U7、型號（u2）、[文件](u1)、[u1](https://example.com)、`[u1]`。"
        let expected = markdown.replacingOccurrences(of: " (u1、u2、u4)", with: "")
            .replacingOccurrences(of: "（u3）", with: "") + literal
        meeting.outputs.summary = Summary(headline: "預報 [u1]", title: "天氣 [u1]",
            formattedMarkdown: markdown + literal + " 型號 (u2) [u1]", decisions: [.init(text: "確認【u1】", sources: sources)],
            discussionPoints: [.init(text: "回溫。 u3、u4", sources: sources)],
            actionItems: [.init(text: "通知 (u1) [u3]", owner: .me, sources: sources)])
        meeting.metadata.title = "天氣 [u1]"
        try await world.library.save(meeting)

        let detail = world.detail(meeting.id)
        await detail.load()
        let loaded = try #require(detail.meeting)
        #expect(loaded.metadata.title == "天氣")
        #expect(loaded.outputs.summary?.headline == "預報")
        #expect(loaded.outputs.summary?.discussionPoints.first?.text == "回溫。")
        #expect(loaded.outputs.summary?.decisions.first == SourcedText(text: "確認", sources: sources))
        #expect(loaded.outputs.summary?.actionItems.first == .init(text: "通知", owner: .me, sources: sources))
        #expect(detail.presentation?.summary?.decisions.first?.jump?.utterance == sources.first)
        #expect(detail.export(.summary, as: .markdown) == expected + " 型號 (u2)")
        #expect(detail.export(.summary, as: .plainText)?.contains("北部週末降溫。") == true)
        #expect(detail.export(.summary, as: .plainText)?.contains("u3") == false)
        let manual = "我的備註 [u1]"
        try await detail.saveDocument(manual, kind: .summary, editing: loaded)
        await detail.load()
        #expect(detail.export(.summary, as: .markdown) == manual)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_CLI_FIXTURE"] == "codexCLI"))
    func codexByTopicSummaryThroughProcessingQueue() async throws {
        let world = try World()
        var meeting = try await world.recordedMeeting()
        try #require(meeting.utterances.count >= 4)
        meeting.utterances[0].text = "週五北部有零星小雨。"
        meeting.utterances[1].text = "週末中南部回溫。"
        meeting.utterances[2].text = "我提議發起投票。"
        meeting.utterances[3].text = "已決定明天由我發起這份投票。"
        meeting.status = .pending(next: .summarize)
        meeting.outputs.summary = nil
        try await world.library.save(meeting)
        world.app.settings.settings.summaryService = .codexCLI
        world.app.settings.settings.summaryTemplateID = "byTopic"
        await world.queue.run(.process, on: meeting.id)

        let detail = world.detail(meeting.id)
        await detail.load()
        let summary = try #require(detail.meeting?.outputs.summary)
        let document = try #require(detail.export(.summary, as: .markdown))
        #expect(summary.formattedMarkdown?.isEmpty == false)
        #expect(["投票", "vote", "voting", "poll"].contains { document.localizedCaseInsensitiveContains($0) })
        #expect(document.range(of: #"\bu[0-9]+\b"#, options: .regularExpression) == nil)
        #expect(summary.actionItems.contains { !$0.sources.isEmpty })
    }
}

