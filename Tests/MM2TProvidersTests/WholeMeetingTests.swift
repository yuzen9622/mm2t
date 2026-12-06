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
        let meta = MeetingMetadata(title: "測試會議", startedAt: Date(), duration: 7200)
        var meeting = Meeting(id: MeetingID(), metadata: meta, audio: RecordingAudio(micFile: "mic.wav", remoteFile: "remote.wav"), highlights: [])
        if retryWithEditedSummary {
            meeting.status = .failed(step: .cleanTranscript, reason: "rate limited")
            meeting.summaryMarkdown = "使用者已編輯的摘要"
        } else {
            meeting.status = .pending(next: .inferNames)
        }
        meeting.utterances = (0..<600).map { index in
            let text = index == 599 ? "最後決議由我整理中英文測試結果，星期五前交付驗收報告。" :
                "議程第\(index)項。我們討論會議資料的來源，確認需要逐項核對引用，保留發言順序。整理完後會交由測試團隊確認。"
            return Utterance(id: UtteranceID("u\(index)"), speaker: .me, range: TimeRange(start: Double(index * 12), end: Double(index * 12 + 8)),
                             isOverlapping: false, text: text, words: [])
        }
        try await library.save(meeting)
        _ = try await pipeline.process(meeting.id)
        return try await library.meeting(meeting.id)
    }

    @Test func fullTranscriptUsesOneCompletionAndKeepsEverySource() async throws {
        let content = #"{"summary":{"headline":"驗收","title":"會議","decisions":[],"discussionPoints":[],"actionItems":[]},"names":{"guesses":[]},"people":{"digests":[]},"edits":[{"source":"u1","text":"已校正。"}]}"#
        let body = try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": content]]]])
        let server = StubServer(status: 200, body: String(decoding: body, as: UTF8.self))
        let meeting = try await run(provider: OpenAICompatibleLLM(baseURL: URL(string: "https://example.test/v1/hosted/llm")!,
                                     apiKey: nil, model: "mm2t", session: server.session, authorization: .fixed("test")))
        #expect(meeting.status == .completed)
        #expect(meeting.outputs.summary?.headline == "驗收")
        #expect(meeting.outputs.cleaned?.paragraphs.flatMap(\.sources) == meeting.utterances.map(\.id))
        #expect(meeting.outputs.cleaned?.paragraphs[1].text == "已校正。")
        #expect(server.requests.count == 1)
        let request = try #require(server.requests.first)
        #expect(request.headers.contains { $0.key.lowercased() == "x-mm2t-purpose" && $0.value == "auto" })
        let payload = try #require(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let messages = try #require(payload["messages"] as? [[String: String]])
        let input = try #require(messages.last?["content"])
        for line in meeting.utterances {
            #expect(input.contains(line.text))
        }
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
        login.httpBody = Data(#"{"name":"測試","email":"whole-meeting@example.test"}"#.utf8)
        let (body, _) = try await URLSession.shared.data(for: login)
        struct Session: Decodable { let accessToken: String }
        let token = try JSONDecoder().decode(Session.self, from: body).accessToken
        let meeting = try await run(provider: OpenAICompatibleLLM(baseURL: base.appending(path: "v1/hosted/llm"), apiKey: nil,
                                     model: "mm2t", authorization: .fixed(Secret(token))))
        #expect(meeting.status == .completed)
        #expect(meeting.outputs.summary?.actionItems.isEmpty == false)
        #expect(meeting.outputs.cleaned?.paragraphs.flatMap(\.sources) == meeting.utterances.map(\.id))
    }
}
