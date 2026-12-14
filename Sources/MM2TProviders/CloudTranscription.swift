import Foundation
import MM2TCore

/// Soniox rejects the whole job above 8,000 context tokens. Keep complete terms,
/// using UTF-8 bytes as a conservative budget when no provider tokenizer is available.
enum SonioxContext {
    static func make(terms: [String], previous: String? = nil) -> [String: Any] {
        var remaining = 7900
        var kept: [String] = []
        for term in terms {
            let size = term.utf8.count + 3
            guard size <= remaining else { continue }
            kept.append(term)
            remaining -= size
        }
        var context: [String: Any] = [:]
        if !kept.isEmpty { context["terms"] = kept }
        if let previous, previous.utf8.count <= remaining { context["text"] = previous }
        return context
    }
}

public struct CloudTranscription: TranscriptionProvider {
    let endpoint: CloudEndpoint
    let key: Secret
    let language: TranscriptionLanguage
    let session: URLSession

    package init(endpoint: CloudEndpoint, key: Secret, language: TranscriptionLanguage, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.key = key
        self.language = language
        self.session = session
    }

    public func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
        do {
            let file: AudioFile.Upload
            if endpoint.service == .microsoft, !endpoint.model.isEmpty, audio.pathExtension.lowercased() == "wav" {
                // MAI expects WAV rather than the usual AAC upload.
                file = .init(data: try AudioFile.read(audio, for: .microsoft), filename: audio.lastPathComponent, mimeType: "audio/wav")
            } else {
                file = try AudioFile.upload(audio, for: endpoint.service)
            }
            return try await transcribe(file, hints: hints, speakers: labelSpeakers)
        } catch let error as ProviderError { throw error.asTranscriptionError }
    }

    private struct Token {
        let word: TimedWord
        let speaker: String?
        init(_ text: String, _ start: Double, _ end: Double, _ speaker: String?) {
            self.word = TimedWord(text, start, max(start, end))
            self.speaker = speaker
        }
    }

    private struct GrokResult: Decodable {
        struct Word: Decodable { let text: String; let start, end: Double; let speaker: Int? }
        let text: String
        let words: [Word]?
    }

    private struct AzureResult: Decodable {
        struct Phrase: Decodable {
            struct Word: Decodable { let text: String; let offsetMilliseconds, durationMilliseconds: Double }
            let text: String
            let offsetMilliseconds, durationMilliseconds: Double
            let speaker: Int?
            let words: [Word]?
        }
        let phrases: [Phrase]
    }

    func transcribe(_ file: AudioFile.Upload, hints: [String], speakers: Bool) async throws -> TranscribedWords {
        let tokens: [Token]
        var form = MultipartForm()
        switch endpoint.service {
        case .grok:
            form.add("model", endpoint.model)
            form.add("diarize", speakers ? "true" : "false")
            if let code = language.code { form.add("language", code) }
            for hint in ElevenLabsScribe.recordingKeyterms(hints) { form.add("keyterm", hint) }
            form.addFile("file", filename: file.filename, mimeType: file.mimeType, data: file.data)
            let result: GrokResult = try await post(form, to: endpoint.url.appending(path: "stt"))
            guard result.words != nil || result.text.isEmpty else { throw ProviderError(.grok, .malformedResponse) }
            tokens = (result.words ?? []).map { Token($0.text, $0.start, $0.end, $0.speaker.map(String.init)) }
        case .microsoft:
            var definition: [String: Any] = [:]
            if speakers { definition["diarization"] = ["enabled": true, "maxSpeakers": 35] as [String: Any] }
            if !endpoint.model.isEmpty {
                definition["enhancedMode"] = [
                    "enabled": true, "model": endpoint.model, "modelOptions": ["timestamps": "word"]
                ] as [String: Any]
                if let code = language.code { definition["locales"] = [code] }
            } else if language != .auto {
                definition["locales"] = [language == .english ? "en-US" : "zh-TW"]
            }
            let phrases = hints + [TranscriptionContext.current?.previousText].compactMap { $0 }
            if !phrases.isEmpty {
                var remaining = 10_000
                let limit = endpoint.model == "MAI-Transcribe-2" ? 200 : phrases.count
                let selected = phrases.prefix(limit).filter { phrase in
                    guard endpoint.model == "MAI-Transcribe-2.5" else { return true }
                    let words = phrase.split(whereSeparator: \.isWhitespace).count
                    guard words <= remaining else { return false }
                    remaining -= words
                    return true
                }
                if !selected.isEmpty { definition["phraseList"] = ["phrases": selected] }
            }
            form.add("definition", String(decoding: try JSONSerialization.data(withJSONObject: definition), as: UTF8.self))
            form.addFile("audio", filename: file.filename, mimeType: file.mimeType, data: file.data)
            let url = endpoint.url.appending(path: "speechtotext/transcriptions:transcribe")
                .appending(queryItems: [.init(name: "api-version", value: "2025-10-15")])
            let result: AzureResult = try await post(form, to: url)
            tokens = result.phrases.flatMap { phrase in
                let words = phrase.words ?? []
                return (words.isEmpty ? [.init(text: phrase.text, offsetMilliseconds: phrase.offsetMilliseconds,
                                               durationMilliseconds: phrase.durationMilliseconds)] : words).map {
                    Token($0.text, $0.offsetMilliseconds / 1000, ($0.offsetMilliseconds + $0.durationMilliseconds) / 1000,
                          phrase.speaker.map(String.init))
                }
            }
        case .soniox:
            tokens = try await soniox(file, hints: hints, speakers: speakers)
        default: throw ProviderError(endpoint.service, .rejectedInput)
        }
        let spoken = tokens.filter { !$0.word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if speakers && !spoken.isEmpty {
            let labeled = spoken.compactMap { token in token.speaker.map { LabeledWord(token.word, speaker: ClusterID($0)) } }
            if labeled.count == spoken.count { return .labeled(labeled) }
        }
        return .unlabeled(spoken.map(\.word))
    }

    private func send(_ method: String, _ url: URL, type: String? = nil, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 1800)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(type, forHTTPHeaderField: "Content-Type")
        endpoint.authorize(&request, key: key)
        let response = try await session.send(request, for: endpoint.service)
        guard (200..<300).contains(response.status) else { throw ProviderError(endpoint.service, response.commonFailure) }
        return response.body
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        guard let value = try? JSONDecoder().decode(T.self, from: data) else { throw ProviderError(endpoint.service, .malformedResponse) }
        return value
    }

    private func post<T: Decodable>(_ form: MultipartForm, to url: URL) async throws -> T {
        try decode(await send("POST", url, type: form.contentType, body: form.finished()))
    }

    private struct Resource: Decodable { let id: String }
    private struct JobStatus: Decodable { let status: String }
    private struct SonioxResult: Decodable {
        struct Piece: Decodable { let text: String; let start_ms, end_ms: Double; let speaker: String? }
        let tokens: [Piece]
    }

    private func soniox(_ file: AudioFile.Upload, hints: [String], speakers: Bool) async throws -> [Token] {
        let files = endpoint.url.appending(path: "files")
        let jobs = endpoint.url.appending(path: "transcriptions")
        var form = MultipartForm()
        form.addFile("file", filename: file.filename, mimeType: file.mimeType, data: file.data)
        let uploaded: Resource = try await post(form, to: files)
        var resources = [files.appending(component: uploaded.id)]
        do {
            var config: [String: Any] = ["file_id": uploaded.id, "model": endpoint.model, "enable_speaker_diarization": speakers]
            if let code = language.code { config["language_hints"] = [code] }
            let context = SonioxContext.make(terms: hints, previous: TranscriptionContext.current?.previousText)
            if !context.isEmpty { config["context"] = context }
            let job: Resource = try decode(await send("POST", jobs, type: "application/json", body: JSONSerialization.data(withJSONObject: config)))
            let url = jobs.appending(component: job.id)
            resources.insert(url, at: 0)
            let deadline = ContinuousClock.now + .seconds(3600)
            while true {
                let poll: JobStatus = try decode(await send("GET", url))
                if poll.status == "completed" { break }
                guard ["queued", "processing"].contains(poll.status), ContinuousClock.now < deadline else {
                    throw ProviderError(.soniox, .serviceError)
                }
                try await Task.sleep(for: .seconds(1))
            }
            let result: SonioxResult = try decode(await send("GET", url.appending(path: "transcript")))
            await cleanup(resources)
            // Soniox can split a Latin word into several tokens. The core inserts a
            // space between Latin words, so preserve the provider's word boundaries here.
            var words: [Token] = []
            var separated = true
            for piece in result.tokens {
                if piece.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    separated = true
                    continue
                }
                let start = piece.start_ms / 1000
                let end = piece.end_ms / 1000
                if !separated, let previous = words.last, previous.speaker == piece.speaker,
                   let last = previous.word.text.last, last.isASCII && (last.isLetter || last.isNumber),
                   let first = piece.text.first, first.isASCII && (first.isLetter || first.isNumber) {
                    words[words.count - 1] = Token(previous.word.text + piece.text, previous.word.range.start, end, piece.speaker)
                } else {
                    let needsSpace = separated && !words.isEmpty && piece.text.first?.isWhitespace == false
                    words.append(Token(needsSpace ? " " + piece.text : piece.text, start, end, piece.speaker))
                }
                separated = piece.text.last?.isWhitespace == true
            }
            return words
        } catch {
            await cleanup(resources)
            throw error
        }
    }

    private func cleanup(_ urls: [URL]) async {
        // A cancelled recording still needs to release its provider-side file and job.
        await Task {
            for url in urls { _ = try? await send("DELETE", url) }
        }.value
    }
}

/// Send each settled utterance to Azure once, including the tail on a graceful close.
package struct AzureCaptionClips: ClipTranscriber {
    let endpoint: CloudEndpoint
    let key: Secret
    package init(endpoint: CloudEndpoint, key: Secret) { self.endpoint = endpoint; self.key = key }
    package func prepare() async throws {}
    package func transcribe(clip samples: [Float], request: StreamingTranscriptionRequest) async throws -> String {
        let language: TranscriptionLanguage = request.languageCode == "zh" ? .chinese : request.languageCode == "en" ? .english : .auto
        let client = CloudTranscription(endpoint: endpoint, key: key, language: language)
        let file = AudioFile.Upload(data: wav(samples, sampleRate: request.sampleRate), filename: "caption.wav", mimeType: "audio/wav")
        do {
            let result = try await client.transcribe(file, hints: request.hints, speakers: false)
            return Alignment.joined(result.words)
        } catch let error as ProviderError { throw error.asTranscriptionError }
    }
}
