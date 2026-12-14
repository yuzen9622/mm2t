import Foundation
import Testing
@testable import MM2TCore
@testable import MM2TProviders

struct WholeMeetingTests {
    private func run(provider: OpenAICompatibleLLM, retryWithEditedSummary: Bool = false) async throws -> Meeting {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = MeetingLibrary(root: root)
        let pipeline = MeetingProcessingPipeline(library: library, voiceprints: try VoiceprintStore(fileURL: root.appending(path: "voices.json")),
            diarizer: nil, embedder: nil, transcription: TranscriptionChain([]), llm: provider,
            thresholds: MatchThresholds(autoName: 0.9, suggest: 0.8), vocabulary: [], runsConcurrently: true)
        let meta = MeetingMetadata(title: "測試會議", startedAt: Date(), duration: 18_000)
        var meeting = Meeting(id: MeetingID(), metadata: meta, audio: RecordingAudio(micFile: "mic.wav", remoteFile: "remote.wav"), highlights: [])
        if retryWithEditedSummary {
            meeting.status = .failed(step: .cleanTranscript, reason: "rate limited")
            meeting.summaryMarkdown = "使用者已編輯的摘要"
        } else {
            meeting.status = .pending(next: .inferNames)
        }
        meeting.utterances = (0..<1500).map { index in
            let text = index == 1499 ? "最後決議由我整理中英文測試結果，星期五前交付 RPT-5831 驗收報告。" :
                "議程第\(index)項。我們討論會議資料的來源，確認需要逐項核對引用，保留發言順序。整理完後會交由測試團隊確認。"
            return Utterance(id: UtteranceID("u\(index)"), speaker: .me, range: TimeRange(start: Double(index * 12), end: Double(index * 12 + 8)),
                             isOverlapping: false, text: text, words: [])
        }
        try await library.save(meeting)
        _ = try await pipeline.process(meeting.id)
        return try await library.meeting(meeting.id)
    }

    @Test func fullTranscriptUsesOneCompletionAndKeepsEverySource() async throws {
        let edits = (0..<1200).map { ["source": "u\($0)", "text": "第\($0)段已校正，保留此次會議的完整決議與後續追蹤事項。"] }
        let reply: [String: Any] = ["summary": ["headline": "驗收", "title": "會議", "decisions": [], "discussionPoints": [], "actionItems": []] as [String: Any],
                                    "names": ["guesses": []], "people": ["digests": []], "edits": edits]
        let content = String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
        let body = try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": content]]]])
        let server = StubServer(status: 200, body: String(decoding: body, as: UTF8.self))
        let meeting = try await run(provider: OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
                                     apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test")))
        #expect(meeting.status == .completed)
        #expect(meeting.outputs.summary?.headline == "驗收")
        #expect(meeting.outputs.cleaned?.paragraphs.flatMap(\.sources) == meeting.utterances.map(\.id))
        #expect(meeting.outputs.cleaned?.paragraphs[1199].text == edits[1199]["text"])
        #expect(meeting.outputs.cleaned?.paragraphs.last?.text == meeting.utterances.last?.text)
        #expect(server.requests.count == 1)
        let request = try #require(server.requests.first)
        #expect(request.headers.contains { $0.key.lowercased() == "x-mm2t-purpose" && $0.value == "auto" })
        let payload = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        #expect(payload["max_completion_tokens"] as? Int == 65_536)
        let format = try #require(payload["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "json_schema")
        let definition = try #require(format["json_schema"] as? [String: Any])
        #expect(definition["strict"] as? Bool == true)
        let schema = try #require(definition["schema"] as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
        let messages = try #require(payload["messages"] as? [[String: String]])
        let input = try #require(messages.last?["content"])
        #expect(input.contains("重排語序") && input.contains("詞彙表") && input.contains("近音錯詞"))
        #expect(input.contains(#"{"source":"u12","text":"#))
        #expect(!request.bodyText.contains("清稿優先修正影響理解的辨識錯誤"))
        #expect(meeting.utterances.count == 1500)
        #expect(meeting.utterances.allSatisfy { input.contains($0.text) })
    }

    @Test(arguments: [false, true])
    func truncatedMeetingSeparatesCleanupAndDoesNotLoop(truncateAgain: Bool) async throws {
        let transcript = LLMTranscript(utterances: [utterance("u1", "me", 0, "那個我們就是明天再看毛粒率。")])
        let server = StubServer { request in
            if request.bodyText.contains("重排語序") && request.bodyText.contains("逐行改成通順的書面對話") {
                return .status(200, Fixture.chatCompletion(#"{"u1":"我們明天再看毛利率。"}"#))
            }
            if request.bodyText.contains("edits") || truncateAgain {
                return .status(200, Fixture.chatCompletion("{", finishReason: "length"))
            }
            return .status(200, Fixture.chatCompletion(#"{"summary":{"headline":"毛利率","title":"財務","decisions":[],"discussionPoints":[],"actionItems":[]},"people":{"digests":[]},"names":{"guesses":[]}}"#))
        }
        let provider = OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
            apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test"))
        do {
            let result = try await provider.generateMeeting(summary: .init(transcript: transcript, prioritized: []),
                names: .init(transcript: transcript, unnamedSpeakers: [], knownNames: [:]))
            #expect(!truncateAgain)
            #expect(result.summary.headline == "毛利率")
            #expect(result.cleaned.paragraphs.map(\.text) == ["我們明天再看毛利率。"])
            #expect(result.cleaned.paragraphs.flatMap(\.sources) == [UtteranceID("u1")])
        } catch let error as ProviderError {
            #expect(truncateAgain && error.kind == .meetingTooLong)
        }
        #expect(server.requests.count == (truncateAgain ? 2 : 3))
        #expect(server.requests.allSatisfy { request in
            request.headers.contains { $0.key.lowercased() == "x-mm2t-purpose" && $0.value == "auto" }
        })
    }

    @Test(arguments: [false, true])
    func validOutlineWithRepeatedDisfluenciesReusesSummaryAndCleansSeparately(punctuationOnly: Bool) async throws {
        let transcript = LLMTranscript(utterances: [
            utterance("u1", "me", 0, "那個我就是想看訂單"),
            utterance("u2", "me", 3, "我想先確-確認數量。"),
            utterance("u3", "me", 5, "呃然後再通知客戶。")
        ])
        let edits = punctuationOnly ? #"[{"source":"u1","text":"那個我就是想看訂單。"}]"# : "[]"
        let server = StubServer { request in
            if request.bodyText.contains("逐行改成通順的書面對話") {
                return .status(200, Fixture.chatCompletion(#"{"u3":"再通知客戶。","u1":"我想看訂單。","u2":"我想先確認數量。","u4":"不存在。"}"#))
            }
            return .status(200, Fixture.chatCompletion(#"{"summary":{"headline":"訂單","title":"出貨","decisions":[],"discussionPoints":[],"actionItems":[]},"people":{"digests":[]},"names":{"guesses":[]},"edits":\#(edits)}"#))
        }
        let provider = OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
            apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test"))
        let result = try await provider.generateMeeting(summary: .init(transcript: transcript, prioritized: []),
            names: .init(transcript: transcript, unnamedSpeakers: [], knownNames: [:]))
        #expect(result.summary.headline == "訂單")
        #expect(result.cleaned.paragraphs.map(\.text) == ["我想看訂單。", "我想先確認數量。", "再通知客戶。"])
        #expect(result.cleaned.paragraphs.flatMap(\.sources) == transcript.utterances.map(\.id))
        #expect(server.requests.count == 2)
    }

    @Test func lineEditsSplitOnTruncationAndKeepUneditedRepliesWithTheirSpeakers() async throws {
        let lines = [utterance("u1", "r1", 0, "那個訂單確認好了嗎？"), utterance("u2", "me", 2, "還沒。")]
        let server = StubServer { request in
            if request.bodyText.contains("u2") && request.bodyText.contains(#""required":["u1","u2"]"#) {
                return .status(200, Fixture.chatCompletion("{", finishReason: "length"))
            }
            // The second request's context contains u1. It must never replace u2.
            return .status(200, Fixture.chatCompletion(#"{"u1":"訂單確認好了嗎？"}"#))
        }
        let provider = OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
            apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test"))
        let tasks = LLMTasks(provider, cleanChunkCharacters: 2000, maxInputCharacters: 40000)
        let result = try await tasks.cleanTranscript(.init(utterances: lines), preservingLines: true)
        #expect(server.requests.count == 3)
        #expect(result.paragraphs.map(\.text) == ["訂單確認好了嗎？", "還沒。"])
        #expect(result.paragraphs.map(\.speaker) == lines.map(\.speaker))
        #expect(result.paragraphs.flatMap(\.sources) == lines.map(\.id))
    }

    @Test func hostedMeetingKeepsValidResultsWhenOptionalDetailsAreInvalid() async throws {
        let content = #"""
        {"summary":{"headline":"驗收","title":"報告","decisions":[],"discussionPoints":[],"actionItems":[
            {"text":"明天交報告","owner":"me","dueDate":"明天","sources":["u0"]},
            {"text":"星期五交付驗收報告","owner":"me","dueDate":"2026-12-18T18:09:38+08:00","sources":["u1499"]}]},
         "people":{"digests":[{"speaker":"unknown","points":[]},{"speaker":"me","points":[{"text":"交報告","sources":["u0"]}]}]},
         "edits":[{"source":"u0","text":"正確修訂"},{"source":"u1","text":"甲"},{"source":"u1","text":"乙"},
                  {"source":"u9999","text":"不存在"},{"source":"u2","text":" "}]}
        """#
        let server = StubServer(status: 200, body: Fixture.chatCompletion(content))
        let meeting = try await run(provider: OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
                                     apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test")))
        #expect(meeting.status == .completed)
        #expect(meeting.outputs.summary?.headline == "驗收")
        let action = try #require(meeting.outputs.summary?.actionItems.first)
        #expect(action.text == "明天交報告")
        #expect(action.due == nil)
        let friday = try #require(meeting.outputs.summary?.actionItems.last?.due)
        #expect(!friday.hasTime)
        #expect(friday.dateComponents.hour == nil)
        #expect(meeting.outputs.digests?.map(\.speaker) == [.me])
        let paragraphs = try #require(meeting.outputs.cleaned?.paragraphs)
        #expect(paragraphs[0].text == "正確修訂")
        #expect(paragraphs[1].text == meeting.utterances[1].text)
        #expect(paragraphs[2].text == meeting.utterances[2].text)
        #expect(server.requests.count == 1)
    }

    @Test func unsupportedMeetingSchemaFallsBackButMissingSummaryStillFails() async throws {
        let server = StubServer { request in
            if request.bodyText.contains(#""type":"json_schema""#) {
                return .status(400, #"{"code":"invalid_request","message":"json_schema is not supported"}"#)
            }
            return .status(200, Fixture.chatCompletion(#"{"names":{"guesses":[]},"people":{"digests":[]},"edits":[]}"#))
        }
        let meeting = try await run(provider: OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
                                     apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test")))
        guard case .failed(let step, _) = meeting.status else { Issue.record("Missing summary was accepted"); return }
        #expect(step == .inferNames)
        #expect(server.requests.count == 2)
        #expect(server.requests.last?.bodyText.contains(#""type":"json_object""#) == true)
    }

    @Test func retryOfPartiallyCompletedMeetingKeepsEditedSummary() async throws {
        let content = #"{"summary":{"headline":"重新整理","title":"會議","decisions":[],"discussionPoints":[],"actionItems":[]},"names":{"guesses":[]},"people":{"digests":[]},"edits":[]}"#
        let body = try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": content]]]])
        let server = StubServer(status: 200, body: String(decoding: body, as: UTF8.self))
        let provider = OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
                                           apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test"))
        let meeting = try await run(provider: provider, retryWithEditedSummary: true)
        #expect(meeting.status == .completed)
        #expect(meeting.summaryMarkdown == "使用者已編輯的摘要")
        #expect(server.requests.count == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_WHOLE_MEETING_TEST_API"] != nil))
    func liveHostedMeeting() async throws {
        let base = URL(string: try #require(ProcessInfo.processInfo.environment["MM2T_WHOLE_MEETING_TEST_API"]))!
        // Only an isolated local test API with development sign-in can run this fixture.
        try #require(base.host == "127.0.0.1")
        var login = URLRequest(url: base.appending(path: "v1/auth/dev"))
        login.httpMethod = "POST"
        login.setValue("application/json", forHTTPHeaderField: "Content-Type")
        login.httpBody = Data(#"{"name":"測試","email":"host@example.test"}"#.utf8)
        let (body, _) = try await URLSession.shared.data(for: login)
        struct Session: Decodable { let accessToken: String }
        let token = try JSONDecoder().decode(Session.self, from: body).accessToken
        let meeting = try await run(provider: OpenAICompatibleLLM(baseURL: base.appending(path: "v1/hosted/llm"), apiKey: nil,
                                     model: "mm2t", authorization: .fixed(Secret(token))))
        #expect(meeting.status == .completed)
        let actions = try #require(meeting.outputs.summary?.actionItems)
        #expect(actions.contains { $0.text.contains("RPT-5831") || $0.sources.contains(UtteranceID("u1499")) }, "Final action items: \(actions)")
        #expect(meeting.outputs.cleaned?.paragraphs.flatMap(\.sources) == meeting.utterances.map(\.id))
    }
}
