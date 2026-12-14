import Foundation
import MM2TCore

/// The four LLM tasks on a self-hosted OpenAI-compatible server (vLLM, Ollama, LM Studio, llama.cpp):
/// `POST {baseURL}/chat/completions` with a JSON response format. The bearer token is optional.
public struct OpenAICompatibleLLM: LLMProvider, StructuredGenerator {
    public struct Limits: Sendable {
        /// Utterance text per cleaned-transcript request.
        public var cleanChunkCharacters: Int
        /// Transcript text sent whole to the other three tasks. Self-hosted models usually have a
        /// far smaller context window than a hosted one, so this stays well under 32k tokens.
        public var maxInputCharacters: Int
        public init(cleanChunkCharacters: Int = 2_000, maxInputCharacters: Int = 40_000) {
            self.cleanChunkCharacters = cleanChunkCharacters
            self.maxInputCharacters = maxInputCharacters
        }
    }

    package let service: Service
    let baseURL: URL
    let apiKey: Secret?
    /// Hosted plan only: per-request account tokens and the purpose header.
    let hosted: HostedAuthorization?
    private var purpose = HostedPurpose.ask
    let model: String
    let session: URLSession
    var limits: Limits
    let timeout: TimeInterval
    private let responseCache = StructuredResponseCache()
    private let rejectedFields = RejectedFields()
    private var summaryUpdates: SummaryCheckpointStore?
    private var digestUpdates: DigestCheckpointStore?
    private var cleanedCheckpoints: CleanedCheckpointStore?
    private var normalizationSnapshot: CleanedCheckpointStore.Snapshot?

    /// `baseURL` is the API root the user copies from their server, e.g. `http://host:8000/v1`.
    public init(
        baseURL: URL, apiKey: Secret?, model: String, session: URLSession = .shared,
        limits: Limits = Limits(), timeout: TimeInterval = 900, authorization: HostedAuthorization? = nil,
        cloudService: Service = .openAICompatible
    ) {
        self.hosted = authorization
        self.service = authorization == nil ? cloudService : .mm2tPlan
        self.baseURL = Self.apiRoot(baseURL)
        self.apiKey = authorization == nil ? apiKey.flatMap { $0.isEmpty ? nil : $0 } : nil
        self.model = model
        self.session = session
        self.limits = limits
        self.timeout = timeout
    }

    /// A bare server origin uses the standard /v1 API. Explicit paths are preserved for
    /// reverse proxies and nonstandard API roots; an existing /v1 is never appended twice.
    public static func apiRoot(_ url: URL) -> URL {
        url.path.isEmpty || url.path == "/" ? url.appending(path: "v1") : url
    }

    public enum ModelListingError: Error { case unsupported }

    /// Lists exact model IDs without running inference. The optional key stays in the header.
    public func availableModels() async throws -> [String] {
        var request = URLRequest(url: baseURL.appending(path: "models"), timeoutInterval: 15)
        request.httpMethod = "GET"
        let response = try await perform(request)
        if response.status == 404 || response.status == 405 { throw ModelListingError.unsupported }
        guard response.status == 200 else { throw ProviderError(service, failure(response)) }
        struct Listing: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        guard let listing = try? JSONDecoder().decode(Listing.self, from: response.body) else {
            throw ProviderError(service, .malformedResponse)
        }
        return Set(listing.data.map(\.id).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }).sorted()
    }

    // MARK: Tasks

    /// Recording checkpoints use shorter cleanup requests without changing the selected model.
    public func forRecording() -> Self {
        var recording = self
        recording.limits.cleanChunkCharacters = min(limits.cleanChunkCharacters, 300)
        recording.summaryUpdates = summaryUpdates ?? SummaryCheckpointStore()
        recording.digestUpdates = digestUpdates ?? DigestCheckpointStore()
        recording.cleanedCheckpoints = cleanedCheckpoints ?? CleanedCheckpointStore()
        return recording
    }

    public func forGeneration() async -> any LLMProvider {
        guard let cleanedCheckpoints else { return self }
        var generation = self
        generation.normalizationSnapshot = await cleanedCheckpoints.snapshot()
        return generation
    }

    /// Meeting processing; `rewrite` switches to its own purpose.
    private var tasks: LLMTasks { tasks(for: .auto) }

    private func tasks(for purpose: HostedPurpose) -> LLMTasks {
        var generator = self
        generator.purpose = purpose
        return LLMTasks(generator, cleanChunkCharacters: limits.cleanChunkCharacters, maxInputCharacters: limits.maxInputCharacters,
                 cleanConcurrency: 4, responseCache: responseCache, summaryUpdates: summaryUpdates, digestUpdates: digestUpdates,
                 cleanedCheckpoints: cleanedCheckpoints, normalizationSnapshot: normalizationSnapshot)
    }

    public func inferNames(_ request: NameInferenceRequest) async throws -> [NameGuess] { try await tasks.inferNames(request) }
    public func cleanTranscript(_ transcript: LLMTranscript) async throws -> CleanedTranscript { try await tasks.cleanTranscript(transcript) }
    public func digestPerPerson(_ transcript: LLMTranscript) async throws -> [PersonDigest] { try await tasks.digestPerPerson(transcript) }
    public func summarize(_ request: SummaryRequest) async throws -> Summary { try await tasks.summarize(request) }
    public func rewrite(_ text: String, instruction: String) async throws -> String { try await tasks(for: .rewrite).rewrite(text, instruction: instruction) }
    /// The assistant's own questions, which count as asks rather than rewrites.
    public func generateText(system: String, input: String) async throws -> String {
        try await tasks(for: .ask).rewrite(input, instruction: system)
    }
    public func vocabularyCorrections(from old: String, to new: String) async throws -> [VocabularyCorrection] {
        try await tasks.vocabularyCorrections(from: old, to: new)
    }

    /// `GET /models` costs no tokens and checks the token. Servers without that route answer 404 or
    /// 405, so those get a one-token completion instead, which also proves the model name works.
    public func validateKey() async -> KeyCheck {
        do {
            var request = URLRequest(url: baseURL.appending(path: "models"), timeoutInterval: 30)
            request.httpMethod = "GET"
            var response = try await perform(request)
            if service != .mm2tPlan, response.status == 404 || response.status == 405 {
                let body = Self.object([
                    ("model", JSON.text(model).serialized()),
                    ("messages", JSON.list([Self.message("user", "ping")]).serialized()),
                    ("max_completion_tokens", "1"),
                ])
                response = try await perform(completionRequest(body, timeout: 30))
            }
            if (200..<300).contains(response.status) { return .valid }
            return .from(ProviderError(service, failure(response)))
        } catch let error as ProviderError {
            return .from(error)
        } catch {
            return .inconclusive(ProviderError(service, .unreachable).description)
        }
    }

    // MARK: Transport

    package func generate(system: String, input: String, schema: JSON) async throws -> String {
        if service == .claude || service == .deepSeek || service == .qwen {
            let hint = "\(system)\n\nReply with one JSON object that matches this JSON Schema:\n\(schema.serialized())"
            let response = try await send(system: hint, input: input, format: service == .claude ? "" : #"{"type":"json_object"}"#)
            guard response.status == 200 else { throw ProviderError(service, failure(response)) }
            return try Self.messageText(response.body, service: service)
        }
        let preferred = try await send(system: system, input: input, format: Self.schemaFormat(schema))
        if preferred.status == 400 {
            // Not every server implements `json_schema`; `json_object` is the common denominator,
            // with the schema spelled out in the prompt instead.
            let hint = "\(system)\n\nReply with one JSON object that matches this JSON Schema:\n\(schema.serialized())"
            let fallback = try await send(system: hint, input: input, format: #"{"type":"json_object"}"#)
            guard fallback.status == 200 else { throw ProviderError(service, failure(fallback)) }
            return try Self.messageText(fallback.body, service: service)
        }
        guard preferred.status == 200 else { throw ProviderError(service, failure(preferred)) }
        return try Self.messageText(preferred.body, service: service)
    }

    /// `response_format` as serialized JSON.
    static func schemaFormat(_ schema: JSON) -> String {
        object([
            ("type", #""json_schema""#),
            ("json_schema", object([("name", #""result""#), ("schema", schema.serialized())])),
        ])
    }

    private func send(system: String, input: String, format: String, maxOutput: Int = 8192) async throws -> HTTPResponse {
        var fields = chatFields(system: system, input: input, format: format, maxOutput: maxOutput)
        var response = try await perform(completionRequest(Self.object(fields), timeout: timeout))
        // Optional extensions are not universal. Remove only explicitly rejected fields,
        // at most once each; never retry authentication, rate limits or server failures.
        for _ in 0..<3 {
            guard let accepted = withoutRejectedFields(fields, response) else { return response }
            fields = accepted
            response = try await perform(completionRequest(Self.object(fields), timeout: timeout))
        }
        return response
    }

    /// One request shape for structured and streamed text, so hosted OpenAI and local servers get the
    /// same negotiation. `format` nil streams plain text.
    private func chatFields(system: String, input: String, format: String?, maxOutput: Int = 8192) -> [(String, String)] {
        var fields: [(String, String)] = [
            ("model", JSON.text(model).serialized()),
            ("messages", JSON.list([Self.message("system", system), Self.message("user", input)]).serialized()),
        ]
        if let format, !format.isEmpty { fields.append(("response_format", format)) }
        if service != .openAICompatible && service != .mm2tPlan {
            fields.append(("stream", format == nil ? "true" : "false"))
            fields.append((service == .openAI ? "max_completion_tokens" : "max_tokens", "8192"))
            if service == .deepSeek { fields.append(("thinking", #"{"type":"disabled"}"#)) }
            return fields
        }
        fields += [
            ("temperature", "0.2"),
            ("stream", format == nil ? "true" : "false"),
            // Bound runaway generation, including hidden reasoning. Truncation is already
            // handled by LLMTasks, which splits cleaned-transcript chunks when possible.
            // OpenAI's reasoning models reject the older `max_tokens`.
            ("max_completion_tokens", String(maxOutput)),
            // llama.cpp uses a separate thinking budget; effort alone may be ignored by
            // the template. Keep the total cap larger so the final answer has room.
            ("reasoning_effort", #""low""#),
            ("reasoning_budget_tokens", "512"),
        ]
        let rejected = rejectedFields.names
        return fields.filter { !rejected.contains($0.0) }
    }

    /// The fields left after removing every optional field this failure explicitly rejects, or nil
    /// when the failure is not such a rejection. Rejections are remembered, so later requests to the
    /// same server skip the extra round trips.
    private func withoutRejectedFields(_ fields: [(String, String)], _ response: HTTPResponse) -> [(String, String)]? {
        let rejected = fields.filter { Self.rejectsOptionalParameter($0.0, response) }.map(\.0)
        guard !rejected.isEmpty else { return nil }
        rejectedFields.insert(rejected)
        return fields.filter { !rejected.contains($0.0) }
    }

    /// Opens the event stream, negotiating optional fields exactly like `send`.
    func openStream(system: String, input: String) async throws -> URLSession.AsyncBytes {
        var fields = chatFields(system: system, input: input, format: nil)
        for attempt in 0...3 {
            let request = completionRequest(Self.object(fields), timeout: timeout)
            let (bytes, status) = if let hosted {
                try await hosted.connect(session) { bearer($0, request) }
            } else {
                try await TextStreaming.connect(authorized(request), session: session, service: service)
            }
            if status == 200 { return bytes }
            let refused = HTTPResponse(status: status, body: await TextStreaming.errorBody(bytes))
            guard attempt < 3, let accepted = withoutRejectedFields(fields, refused) else {
                throw ProviderError(service, failure(refused))
            }
            fields = accepted
        }
        throw ProviderError(service, .serviceError)
    }

    private static func rejectsOptionalParameter(_ name: String, _ response: HTTPResponse) -> Bool {
        guard ["reasoning_effort", "reasoning_budget_tokens", "temperature"].contains(name),
              response.status == 400 || response.status == 422 else { return false }
        let error = String(decoding: response.body, as: UTF8.self).lowercased()
        return error.contains(name) &&
            ["unsupported", "not support", "unknown", "unrecognized", "extra",
             "invalid", "must be", "not permitted", "not allowed", "input should"].contains(where: error.contains)
    }

    /// `JSON` has no numbers or booleans, and the schema must keep its property order, so the
    /// request body is joined from already serialized values.
    private static func object(_ pairs: [(String, String)]) -> String {
        "{" + pairs.map { JSON.text($0.0).serialized() + ":" + $0.1 }.joined(separator: ",") + "}"
    }

    private static func message(_ role: String, _ content: String) -> JSON {
        .dict([("role", .text(role)), ("content", .text(content))])
    }

    private func completionRequest(_ body: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: "chat/completions"), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        return request
    }

    private func perform(_ request: URLRequest) async throws -> HTTPResponse {
        guard let hosted else { return try await session.send(authorized(request), for: service) }
        return try await hosted.send(session) { bearer($0, request) }
    }

    private func authorized(_ request: URLRequest) -> URLRequest {
        apiKey.map { bearer($0, request) } ?? request
    }

    private func bearer(_ token: Secret, _ request: URLRequest) -> URLRequest {
        var request = request
        request.setValue("Bearer \(token.revealed)", forHTTPHeaderField: "Authorization")
        if hosted != nil {
            request.setValue(purpose.rawValue, forHTTPHeaderField: "X-MM2T-Purpose")
            if let group = HostedRequestGroup.current {
                request.setValue(group.uuidString, forHTTPHeaderField: "X-MM2T-Request")
            }
        }
        return request
    }

    private struct Response: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String?; let refusal: String? }
            let message: Message?
            let finish_reason: String?
        }
        let choices: [Choice]?
    }

    static func messageText(_ body: Data, service: Service = .openAICompatible) throws -> String {
        guard let choice = (try? JSONDecoder().decode(Response.self, from: body))?.choices?.first else {
            throw ProviderError(service, .malformedResponse)
        }
        switch choice.finish_reason {
        case nil, "stop": break
        case "length": throw OutputTruncated()
        case "content_filter": throw ProviderError(service, .blocked)
        default: throw ProviderError(service, .malformedResponse)
        }
        if choice.message?.refusal?.isEmpty == false { throw ProviderError(service, .blocked) }
        let text = unwrapped(choice.message?.content ?? "")
        guard !text.isEmpty else { throw ProviderError(service, .malformedResponse) }
        return text
    }

    /// Local models often wrap the JSON in a reasoning block or a Markdown fence despite the format request.
    private static func unwrapped(_ content: String) -> String {
        var text = content
        if let end = text.range(of: "</think>") { text = String(text[end.upperBound...]) }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
            if let fence = text.range(of: "```", options: .backwards) { text = String(text[..<fence.lowerBound]) }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// A wrong base URL or model name answers 404; the model name is the usual culprit.
    static func failure(_ response: HTTPResponse) -> ProviderError.Kind {
        response.status == 404 ? .rejectedInput : response.commonFailure
    }

    private func failure(_ response: HTTPResponse) -> ProviderError.Kind {
        hosted == nil ? Self.failure(response) : response.hostedFailure
    }
}

/// Optional request fields one server has explicitly rejected, shared by copies of a provider.
private final class RejectedFields: @unchecked Sendable {
    private let lock = NSLock()
    private var rejected: Set<String> = []
    var names: Set<String> { lock.withLock { rejected } }
    func insert(_ names: [String]) { lock.withLock { rejected.formUnion(names) } }
}

extension OpenAICompatibleLLM: WholeMeetingGenerator {
    public var wholeMeetingGenerator: (any WholeMeetingGenerator)? { hosted == nil ? nil : self }

    public func generateMeeting(summary: SummaryRequest, names: NameInferenceRequest) async throws -> GeneratedMeeting {
        let outline: GeneratedMeeting
        do {
            outline = try await meetingCompletion(summary: summary, names: names, includeEdits: true)
            guard Self.needsSeparateCleanup(outline.cleaned) else { return outline }
        } catch is OutputTruncated {
            // Rewriting more utterances can exhaust the combined output even when the input fits.
            // Keep the full meeting for decisions and edit the transcript separately.
            try Task.checkCancellation()
            do {
                outline = try await meetingCompletion(summary: summary, names: names, includeEdits: false)
            } catch is OutputTruncated {
                throw ProviderError(service, .meetingTooLong)
            }
        }
        try Task.checkCancellation()
        let cleaned = try await tasks.cleanTranscript(summary.transcript, preservingLines: true)
        return GeneratedMeeting(names: outline.names, cleaned: cleaned, digests: outline.digests, summary: outline.summary)
    }

    // A valid summary can come with empty or punctuation-only edits. Repeated restarts
    // across several lines warrant a dedicated edit. Never rewrite words with the detector.
    private static func needsSeparateCleanup(_ cleaned: CleanedTranscript) -> Bool {
        let restart = #"([\p{Han}]{1,3})-+\1|(?:呃|欸|嗯|那個|就是|哎|齁|然後).{0,24}(?:呃|欸|嗯|那個|就是|哎|齁|然後)"#
        return cleaned.paragraphs.lazy.filter {
            $0.text.range(of: restart, options: .regularExpression) != nil
        }.prefix(3).count == 3
    }

    private func meetingCompletion(summary: SummaryRequest, names: NameInferenceRequest, includeEdits: Bool) async throws -> GeneratedMeeting {
        let transcript = summary.transcript
        let speakers = Set(transcript.utterances.map(\.speaker)).sorted { $0.rawValue < $1.rawValue }
        var fields: [(String, JSON)] = [
            ("summary", LLMPrompts.summarySchema(speakers, formatted: !summary.instructions.isEmpty)),
            ("people", LLMPrompts.digestSchema(speakers)),
            ("names", LLMPrompts.nameSchema(speakers))
        ]
        var task = LLMPrompts.summarize + "\n同時整理每位發言者的重點和有明確依據的姓名推測。指定的摘要格式只用於 formattedMarkdown。"
        if includeEdits {
            fields.append(("edits", .array(of: .object([("source", .string), ("text", .string)]))))
            task += "\nedits 保留原話的語言、人名和人稱，只用 source 標示來源。"
        }
        let schema = JSON.object(fields)
        let system = LLMPrompts.system(task, language: transcript.outputLanguage)
        // Highlights are already marked inline. Include each utterance exactly once.
        let request = SummaryRequest(transcript: transcript, prioritized: [], meetingStartedAt: summary.meetingStartedAt,
                                     timeZoneIdentifier: summary.timeZoneIdentifier, instructions: summary.instructions)
        let input = LLMPrompts.termCheck + "\n" + LLMPrompts.summaryRequest(request)
            + "\n詞彙表：" + transcript.glossary.joined(separator: "、")
            + "\n可推測姓名的說話者：" + names.unnamedSpeakers.map(\.rawValue).joined(separator: "、")
            + "\n已知姓名：" + names.knownNames.map { "\($0.key.rawValue)=\($0.value)" }.sorted().joined(separator: "、")
            + (summary.instructions.isEmpty ? "" : "\n摘要格式：" + summary.instructions)
            + "\n以上為完整逐字稿。請依指定 JSON 結構產生結果。逐一檢查各議題與最後發言中明確交付的工作，"
            + "即使只提到一次也要列入 summary.actionItems，保留交付物名稱、期限與發言 ID。同樣的討論可合併，個別決議和承諾不可省略。"
            + (includeEdits ? "\n\n" + LLMPrompts.wholeMeetingEdits : "")
        var auto = self
        auto.purpose = .auto
        let definition = schema.serialized().replacingOccurrences(
            of: #""type":"object""#, with: #""type":"object","additionalProperties":false"#)
        let prompt = system + "\nJSON Schema:\n" + definition
        var format = #"{"type":"json_schema","json_schema":{"name":"meeting","strict":true,"schema":\#(definition)}}"#
        func submit() async throws -> HTTPResponse {
            var response = try await auto.send(system: prompt, input: input, format: format, maxOutput: 65_536)
            if response.status == 400, format != #"{"type":"json_object"}"# {
                format = #"{"type":"json_object"}"#
                response = try await auto.send(system: prompt, input: input, format: format, maxOutput: 65_536)
            }
            return response
        }
        var response = try await submit()
        // A refused request produced no completion. Keep the job pending while its slot is unavailable.
        for _ in 0..<2 {
            guard let delay = response.hostedRetryDelay, delay <= 60 else { break }
            try await Task.sleep(for: .seconds(delay))
            response = try await submit()
        }
        guard response.status == 200 else { throw ProviderError(service, failure(response)) }
        let content = try Self.messageText(response.body, service: service)
        guard let result = try? JSONDecoder().decode(WholeMeetingReply.self, from: Data(content.utf8)) else {
            throw ProviderError(service, .malformedResponse)
        }
        return try result.outputs(for: summary, speakers: Set(speakers))
    }
}

private struct WholeMeetingReply: Decodable {
    struct Outline: Decodable {
        let headline, title: String
        let formattedMarkdown: String?
        let decisions, discussionPoints: [SourcedText]
        let actionItems: [SummaryDelta.Action]
    }
    struct People: Decodable { let digests: [PersonDigest] }
    struct Names: Decodable {
        struct Guess: Decodable { let speaker: SpeakerID; let name, reason: String }
        let guesses: [Guess]
    }
    struct Edit: Decodable { let source: UtteranceID; let text: String }
    let summary: Outline
    let people: People
    let names: Names?
    let edits: [Edit]?

    func outputs(for request: SummaryRequest, speakers: Set<SpeakerID>) throws -> GeneratedMeeting {
        let lines = request.transcript.utterances
        let ids = Set(lines.map(\.id))
        let malformed = ProviderError(.mm2tPlan, .malformedResponse)
        guard !summary.headline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.instructions.isEmpty || summary.formattedMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { throw malformed }
        var replacements: [UtteranceID: String] = [:]
        var seen = Set<UtteranceID>()
        for edit in edits ?? [] {
            let text = edit.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ids.contains(edit.source), !text.isEmpty else { continue }
            // Conflicting edits have no defined order. Keep the original utterance.
            replacements[edit.source] = seen.insert(edit.source).inserted ? text : nil
        }
        let cleaned = CleanedTranscript(paragraphs: lines.map {
            .init(speaker: $0.speaker, text: replacements[$0.id] ?? $0.text, sources: [$0.id])
        })
        func cited(_ points: [SourcedText]) -> [SourcedText] {
            points.map { SourcedText(text: $0.text, sources: $0.sources.filter(ids.contains)) }
        }
        let digests = people.digests.compactMap { digest -> PersonDigest? in
            guard speakers.contains(digest.speaker) else { return nil }
            return PersonDigest(speaker: digest.speaker, points: cited(digest.points))
        }
        let actions = summary.actionItems.map { action in
            let due = ActionDeadline.parse(action.dueDate, timeZoneIdentifier: request.timeZoneIdentifier)
            return Summary.ActionItem(text: action.text, owner: action.owner.map(SpeakerID.init).flatMap { speakers.contains($0) ? $0 : nil },
                                      sources: action.sources.map(UtteranceID.init).filter(ids.contains), due: due)
        }
        let title = summary.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return GeneratedMeeting(names: (names?.guesses ?? []).map { NameGuess(speaker: $0.speaker, name: $0.name, reason: $0.reason) },
                                cleaned: cleaned, digests: digests,
                                summary: Summary(headline: summary.headline, title: title.isEmpty || title.contains("{{") ? nil : title,
                                    formattedMarkdown: request.instructions.isEmpty ? nil : summary.formattedMarkdown,
                                    decisions: cited(summary.decisions), discussionPoints: cited(summary.discussionPoints), actionItems: actions))
    }
}
