import Foundation
import Testing
@testable import MM2TCore
@testable import MM2TProviders

@Suite struct CloudSpeechTests {
    @Test func oversizedSonioxContextKeepsWholeTerms() {
        let huge = String(repeating: "會議", count: 2000)
        let context = SonioxContext.make(terms: [huge, "台北"], previous: huge)
        #expect(context["terms"] as? [String] == ["台北"])
        #expect(context["text"] == nil)
    }

    @Test(arguments: [("MAI-Transcribe-2", 200), ("MAI-Transcribe-2.5", 5000)])
    func maiBoundsThePhraseList(model: String, limit: Int) async throws {
        let server = StubServer(status: 200, body: #"{"phrases":[]}"#)
        let client = CloudTranscription(endpoint: .init(service: .microsoft, url: root, model: model),
                                        key: "test", language: .english, session: server.session)
        _ = try await client.transcribe(file, hints: (0...5000).map { "project \($0)" }, speakers: false)
        let text = try #require(server.requests.first?.field("definition").first)
        let definition = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect((definition["phraseList"] as? [String: [String]])?["phrases"]?.count == limit)
    }

    @Test func realtimeTermsUseProviderFields() throws {
        let terms = ["中教大", "Zentavio"]
        let request = StreamingTranscriptionRequest(languageCode: "zh", hints: terms, sampleRate: 16000)
        let grok = CloudRealtime(endpoint: .init(service: .grok, url: root, model: ""), key: "test")
        let url = try #require(grok.handshake(for: request).url)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.filter { $0.name == "keyterm" }.compactMap(\.value) == terms)
        let soniox = CloudRealtime(endpoint: .init(service: .soniox, url: root, model: "stt-rt-v6"), key: "test")
        let frame = try soniox.sonioxFrame(for: request)
        let config = try #require(JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
        #expect((config["context"] as? [String: [String]])?["terms"] == terms)
    }

    @Test(arguments: ["MAI-Transcribe-2", "MAI-Transcribe-2.5"])
    func maiUsesEnhancedModeAndWordTimestamps(model: String) async throws {
        let server = StubServer(status: 200, body: #"{"phrases":[]}"#)
        let client = CloudTranscription(endpoint: .init(service: .microsoft, url: root, model: model),
                                        key: "test", language: .chinese, session: server.session)
        _ = try await client.transcribe(audio: try audioFile("meeting.wav"), hints: ["mm2t"], labelSpeakers: true)
        let request = try #require(server.requests.first)
        #expect(request.bodyText.contains("meeting.wav"))
        let text = try #require(request.field("definition").first)
        let definition = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let mode = try #require(definition["enhancedMode"] as? [String: Any])
        #expect((definition["phraseList"] as? [String: [String]])?["phrases"] == ["mm2t"])
        #expect(mode["enabled"] as? Bool == true)
        #expect(mode["model"] as? String == model)
        #expect((mode["modelOptions"] as? [String: String])?["timestamps"] == "word")
        #expect(definition["locales"] as? [String] == ["zh"])
    }

    let root = URL(string: "https://provider.example/v1")!
    let file = AudioFile.Upload(data: Data([0]), filename: "test.wav", mimeType: "audio/wav")

    @Test func grokAndAzureConvertSpeakerTimes() async throws {
        for service in [Service.grok, .microsoft] {
            let body = service == .grok
                ? #"{"text":"Hello","words":[{"text":"Hello","start":1,"end":1.5,"speaker":2}]}"#
                : #"{"phrases":[{"text":"Hello","offsetMilliseconds":1000,"durationMilliseconds":500,"speaker":2}]}"#
            let server = StubServer(status: 200, body: body)
            let client = CloudTranscription(endpoint: .init(service: service, url: root, model: ""), key: Secret("test"),
                                            language: .english, session: server.session)
            let result = try await TranscriptionContext.$current.withValue(.init(meeting: "meeting", track: .me, previousText: "上一句")) {
                try await client.transcribe(file, hints: ["mm2t"], speakers: true)
            }
            #expect(result == .labeled([.init(.init("Hello", 1, 1.5), speaker: ClusterID("2"))]))
            let request = try #require(server.requests.first)
            if service == .grok { #expect(request.field("keyterm") == ["上一句", "mm2t"]); #expect(request.url.lastPathComponent == "stt") }
            else {
                let definition = try #require(request.field("definition").first)
                #expect(definition.contains("en-US") && definition.contains("上一句"))
            }
        }
    }

    @Test(arguments: [true, false]) func sonioxReleasesJobAndFile(success: Bool) async throws {
        let server = StubServer { request in
            if request.method == "DELETE" { return .status(204, "") }
            switch request.url.lastPathComponent {
            case "files": return .status(201, #"{"id":"audio"}"#)
            case "transcriptions": return .status(201, #"{"id":"job"}"#)
            case "job": return .status(200, success ? #"{"status":"completed"}"# : #"{"status":"error"}"#)
            default: return .status(200, #"{"tokens":[{"text":"trans","start_ms":0,"end_ms":200},{"text":"cript","start_ms":200,"end_ms":500},{"text":" ready","start_ms":600,"end_ms":800}]}"#)
            }
        }
        let client = CloudTranscription(endpoint: .init(service: .soniox, url: root, model: "stt-async-v6"), key: Secret("test"),
                                        language: .auto, session: server.session)
        if success {
            let result = try await TranscriptionContext.$current.withValue(.init(meeting: "meeting", track: .remote, previousText: "上一句")) {
                try await client.transcribe(file, hints: ["中教大", "Zentavio"], speakers: false)
            }
            let job = try #require(server.requests.first { $0.method == "POST" && $0.url.lastPathComponent == "transcriptions" })
            let body = try #require(JSONSerialization.jsonObject(with: job.body) as? [String: Any])
            let context = try #require(body["context"] as? [String: Any])
            #expect(context["text"] as? String == "上一句")
            #expect(context["terms"] as? [String] == ["中教大", "Zentavio"])
            #expect(result == .unlabeled([TimedWord("transcript", 0, 0.5), TimedWord(" ready", 0.6, 0.8)]))
        } else {
            await #expect(throws: ProviderError.self) { try await client.transcribe(file, hints: [], speakers: false) }
        }
        #expect(server.requests.filter { $0.method == "DELETE" }.map(\.url.lastPathComponent) == ["job", "audio"])
    }

    @Test func sonioxReplacesInterimAndCommitsOnceAtEndpoint() throws {
        var committed = ""
        func events(_ body: String) throws -> [StreamingTranscriptEvent] {
            try JSONDecoder().decode(CaptionFrame.self, from: Data(body.utf8)).events(service: .soniox, committed: &committed)
        }
        #expect(try events(#"{"tokens":[{"text":"今天","is_final":true},{"text":"好","is_final":false}]}"#) == [.partial("今天好")])
        #expect(try events(#"{"tokens":[{"text":"開會","is_final":true},{"text":"<end>","is_final":true}]}"#) == [.final("今天開會")])
        #expect(try events(#"{"finished":true}"#).isEmpty)
    }
}

@Suite struct CloudLanguageModelTests {
    @Test(arguments: [Service.openAI, .claude, .grok, .deepSeek, .qwen])
    func cloudRequestsUseTheSelectedModelAndItsStructuredFormat(service: Service) async throws {
        let server = StubServer(status: 200, body: #"{"choices":[{"message":{"content":"{}"},"finish_reason":"stop"}]}"#)
        let client = OpenAICompatibleLLM(baseURL: URL(string: "https://llm.example/v1")!, apiKey: Secret("selected"),
                                         model: "chosen", session: server.session, cloudService: service)
        #expect(try await client.generate(system: "Return JSON", input: "sample", schema: .dict([])) == "{}")
        let request = try #require(server.requests.first)
        #expect(request.url.path == "/v1/chat/completions")
        #expect(request.headers["Authorization"] == "Bearer selected")
        let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        #expect(body["model"] as? String == "chosen")
        let format = body["response_format"] as? [String: Any]
        switch service {
        case .claude: #expect(format == nil && request.bodyText.contains("JSON Schema"))
        case .qwen, .deepSeek: #expect(format?["type"] as? String == "json_object")
        default: #expect(format?["type"] as? String == "json_schema")
        }
        #expect(body["stream"] as? Bool == false)
    }
}
