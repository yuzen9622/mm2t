import Foundation
import Testing
@testable import MM2TCore
@testable import MM2TProviders

@Suite struct CleanupBriefTests {
    private func transcript(_ lines: [String], glossary: [String] = []) -> LLMTranscript {
        var transcript = LLMTranscript(utterances: lines.enumerated().map { utterance("u\($0.offset + 1)", "r1", Double($0.offset) * 5, $0.element) })
        transcript.glossary = glossary
        return transcript
    }

    @Test(arguments: [("課群", "客群"), ("受種", "受眾"), ("通錄", "通路"), ("前移", "遷移"), ("移到素", "胰島素"),
                      ("肌酸肝", "肌酸酐"), ("實驗主", "實驗組"), ("顯住", "顯著"), ("毛粒率", "毛利率"), ("轉換綠", "轉換率")])
    func acceptsMandarinSoundAlikes(_ pair: (String, String)) {
        #expect(CleanupBrief.soundsAlike(pair.0, pair.1))
    }

    @Test(arguments: [("跟", "與"), ("後面", "後續"), ("沒辦法", "無法"), ("晶華", "寒舍"), ("課群", "客戶群")])
    func rejectsRewritesThatDoNotSoundAlike(_ pair: (String, String)) {
        #expect(!CleanupBrief.soundsAlike(pair.0, pair.1))
    }

    @Test func keepsOnlyCorrectionsGroundedInTheTranscript() {
        let meeting = transcript(["今天討論目標課群", "酷伯內提斯的 node 要擴到五台", "我們用 Kubernetes"])
        let terms = CleanupBrief.validated([
            ("課群", "客群", ["u1", "u9"]), ("酷伯內提斯", "Kubernetes", ["u2"]), ("族群", "主群", ["u1"]), ("課群", "課程", ["u1"]),
            ("目標", "預算", ["u1"]), ("五台", "5 台", ["u2"]), ("酷伯內提斯", "Docker", ["u2"]), ("node", "nodes", ["u3"]),
        ], transcript: meeting)
        #expect(terms == [.init(heard: "課群", correct: "客群", sources: [UtteranceID("u1")]),
                          .init(heard: "酷伯內提斯", correct: "Kubernetes", sources: [UtteranceID("u2")])])
    }

    @Test func citationsCopiedWithTheTranscriptsBracketsStillCount() {
        let terms = CleanupBrief.validated([("血唐", "血糖", ["[u1]"])], transcript: transcript(["昨天血唐飆到三百二"]))
        #expect(terms == [.init(heard: "血唐", correct: "血糖", sources: [UtteranceID("u1")])])
    }

    @Test func briefOfATraditionalMeetingStaysTraditional() async throws {
        let padding = String(repeating: "細節", count: 80)
        let lines = ["智慧門市的會原點數改版。", "推撥頻率要降。"].map { $0 + padding }
        let brief = #"{"topic":"智慧门市App规划会议","terms":[{"heard":"會原","correct":"会员","sources":["u1"]}]}"#
        let server = StubServer { request in
            if request.geminiInput.contains("會議脈絡卡") { return .status(200, Fixture.gemini(brief)) }
            return GeminiLLMTests.echo(request)
        }
        _ = try await GeminiLLM(apiKey: "test", session: server.session).forRecording().cleanTranscript(transcript(lines))
        let chunk = try #require(server.chunkRequests.first { $0.utteranceIDs.contains("u1") })
        #expect(chunk.geminiInput.contains("主題：智慧門市App規劃會議"))
        #expect(chunk.geminiInput.contains("會原→會員（u1）"))
    }

    @Test func glossarySpellingIsAcceptedWithoutASoundCheck() {
        let terms = CleanupBrief.validated([("舒立", "蘇里", ["u1"])], transcript: transcript(["請舒立確認"], glossary: ["蘇里"]))
        #expect(terms == [.init(heard: "舒立", correct: "蘇里", sources: [UtteranceID("u1")])])
    }

    @Test func chunkSeesTheTopicAndOnlyTheCorrectionsCitedInIt() throws {
        let brief = CleanupBrief(topic: "系統搬遷會議", terms: [
            .init(heard: "城市", correct: "程式", sources: [UtteranceID("u23")]),
            .init(heard: "全線", correct: "權限", sources: [UtteranceID("u26")]),
        ])
        let wrong = try #require(brief.lines(for: [utterance("u23", "r3", 0, "這個城市上線前要壓測")]))
        #expect(wrong == "主題：系統搬遷會議\n已確認的辨識錯字（括號內是寫錯的發言）：城市→程式（u23）")
        // 各城市 is right in u12: the chunk is told the topic, not to rewrite it.
        #expect(brief.lines(for: [utterance("u12", "r2", 0, "想看各城市的會員分布")]) == "主題：系統搬遷會議")
        #expect(CleanupBrief.empty.lines(for: [utterance("u1", "r1", 0, "目標課群")]) == nil)
    }

    @Test func laterBriefsKeepConfirmedCorrections() {
        let u1 = UtteranceID("u1"), u9 = UtteranceID("u9"), u5 = UtteranceID("u5")
        let early = CleanupBrief(topic: "行銷", terms: [.init(heard: "課群", correct: "客群", sources: [u1])])
        let later = CleanupBrief(topic: "行銷與通路", terms: [.init(heard: "課群", correct: "客群", sources: [u1, u9]),
                                                         .init(heard: "通錄", correct: "通路", sources: [u5])])
        let conflicting = CleanupBrief(topic: "", terms: [.init(heard: "課群", correct: "課程", sources: [UtteranceID("u12")])])
        let merged = early.merging(later).merging(conflicting)
        #expect(merged.topic == "行銷")
        #expect(merged.terms == [.init(heard: "課群", correct: "客群", sources: [u1, u9]), .init(heard: "通錄", correct: "通路", sources: [u5])])
    }

    @Test func recordingTopicFollowsTheMeetingUntilItSettles() async {
        let store = CleanedCheckpointStore()
        // A brief that failed on a long transcript leaves no topic to freeze.
        _ = await store.merge(CleanupBrief(topic: "", terms: []), settled: true)
        _ = await store.merge(CleanupBrief(topic: "開場寒暄", terms: []), settled: false)
        #expect(await store.merge(CleanupBrief(topic: "新品行銷", terms: []), settled: true).topic == "新品行銷")
        #expect(await store.merge(CleanupBrief(topic: "預算討論", terms: []), settled: true).topic == "新品行銷")
    }

    @Test func cleanupReadsTheWholeMeetingAndAppliesConfirmedCorrections() async throws {
        // Each line fills half a recording chunk, so the last chunk's context no longer reaches the first line.
        let padding = String(repeating: "細節", count: 80)
        let lines = ["我們今天討論目標課群跟行銷方向。", "預算三百萬。", "網紅找科技類。", "電信業者下週三約。",
                     "還要看通路。", "報告我整理。", "開學季做促銷。", "門市要培訓。", "另外課群裡學生很多。", "通路也要看。"].map { $0 + padding }
        let meeting = transcript(Array(lines.dropLast()))
        let briefJSON = #"{"topic":"手機新品上市的行銷會議","terms":[{"heard":"課群","correct":"客群","sources":["u1","u9"]}]}"#
        let server = StubServer { request in
            if request.geminiInput.contains("會議脈絡卡") { return .status(200, Fixture.gemini(briefJSON)) }
            // The chunk keeps the misheard word, as a model that ignores the brief would.
            let ids = request.utteranceIDs
            let paragraphs = ids.map { id in ["speaker": "r1", "text": lines[Int(id.dropFirst())! - 1], "sources": [id]] as [String: Any] }
            let output = String(decoding: try! JSONSerialization.data(withJSONObject: ["paragraphs": paragraphs]), as: UTF8.self)
            return .status(200, Fixture.gemini(output))
        }
        let provider = GeminiLLM(apiKey: "test", session: server.session).forRecording()
        let cleaned = try await provider.cleanTranscript(meeting)
        #expect(cleaned.paragraphs.count == 9)
        let chunkRequests = server.requests.filter { !$0.geminiInput.contains("會議脈絡卡") }
        let last = try #require(chunkRequests.first { $0.utteranceIDs.contains("u9") })
        #expect(!last.geminiInput.contains("[u1]"))
        // The last chunk is far from the first line, yet it is told the meeting's topic and the correction.
        #expect(last.geminiInput.contains("主題：手機新品上市的行銷會議"))
        #expect(last.geminiInput.contains("課群→客群（u9）"))
        let middle = try #require(chunkRequests.first { $0.utteranceIDs.contains("u5") })
        #expect(!middle.geminiInput.contains("課群→客群"))

        // A later checkpoint re-reads the meeting, but finished chunks keep their cached requests.
        let before = server.chunkRequests.count
        let longer = LLMTranscript(utterances: meeting.utterances + [utterance("u10", "r1", 45, lines[9])])
        _ = try await provider.cleanTranscript(longer)
        #expect(server.chunkRequests.count == before + 1)
    }

    @Test func simplifiedDriftFromATraditionalSourceIsConverted() async throws {
        let server = StubServer { _ in .status(200, Fixture.gemini(#"{"paragraphs":[{"speaker":"r1","text":"我们讨论目标客群","sources":["u1"]}]}"#)) }
        let cleaned = try await GeminiLLM(apiKey: "test", session: server.session).cleanTranscript(transcript(["我們討論目標課群"]))
        #expect(cleaned.paragraphs.map(\.text) == ["我們討論目標客群"])
    }
}
