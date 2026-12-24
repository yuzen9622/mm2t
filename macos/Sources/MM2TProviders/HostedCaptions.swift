import Foundation
import MM2TCore

/// One instance per recording. The lease outlives its single-use Soniox connections.
public actor HostedCaptions: StreamingTranscriptionProvider {
    private struct Lease: Decodable, Sendable {
        let id: String
        let expiresAt: Date
        let features: HostedSessionFeatures
    }

    private struct Ticket: Decodable {
        let apiKey: String
        let expiresAt: Date
        let websocketUrl: URL
        let model: String
        let maxSessionSeconds: Int
    }

    private struct Configuration: Encodable {
        let model: String
        let audio_format = "pcm_s16le"
        let sample_rate: Int
        let num_channels = 1
        let enable_endpoint_detection = true
        let enable_speaker_diarization = true
        let language_hints: [String]
    }

    private struct API: Sendable {
        let url: URL
        let authorization: HostedAuthorization
        let http: URLSession
        let leases: HostedLeases

        func post(_ path: String..., recordingOffsetMs: Int? = nil) async throws -> HTTPResponse {
            let endpoint = path.reduce(url) { $0.appending(component: $1) }
            let response: HTTPResponse
            do {
                response = try await authorization.send(http) { token in
                    var request = URLRequest(url: endpoint, timeoutInterval: 10)
                    request.httpMethod = "POST"
                    if let recordingOffsetMs {
                        request.setValue(String(recordingOffsetMs), forHTTPHeaderField: "X-MM2T-Caption-Offset-Ms")
                    }
                    request.setValue("Bearer \(token.revealed)", forHTTPHeaderField: "Authorization")
                    return request
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ProviderError where error.kind == .invalidCredential {
                throw StreamingTranscriptionAvailability.ineligible
            } catch {
                throw TranscriptionError.unreachable("Hosted captions could not connect")
            }
            return response
        }

        func body(_ response: HTTPResponse) throws -> Data {
            switch response.status {
            case 200..<300: return response.body
            case 401, 402, 403, 404, 409: throw StreamingTranscriptionAvailability.ineligible
            default: throw TranscriptionError.unreachable("Hosted captions are unavailable")
            }
        }

        func begin() async throws -> Lease {
            let first = try await post()
            guard first.status == 409, first.hostedCode == "session_active" else {
                return try HostedCaptions.decode(Lease.self, from: body(first))
            }
            let abandoned = await leases.unassignedLeases()
            guard !abandoned.isEmpty else { throw StreamingTranscriptionAvailability.ineligible }
            for id in abandoned { await finish(id) }
            return try HostedCaptions.decode(Lease.self, from: body(await post()))
        }

        func finish(_ id: String) async {
            if let response = try? await post(id, "finish"),
               (200..<300).contains(response.status) || response.status == 404
                   || (response.status == 409 && response.hostedCode == "session_closed") {
                await leases.finished(id)
            } else {
                await leases.rememberForCleanup(id)
            }
        }
    }

    private static let endpoint = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    private let api: API
    private let socket: @Sendable (URLRequest) -> any CaptionWebSocket
    private let traditionalChinese: Bool
    private let leases: HostedLeases
    private var leaseTask: Task<Lease, Error>?
    private let meeting: String?
    private var stopped = false

    public init(url: URL, authorization: HostedAuthorization, traditionalChinese: Bool, leases: HostedLeases, meeting: String? = nil) {
        self.init(url: url, authorization: authorization, traditionalChinese: traditionalChinese,
                  leases: leases, meeting: meeting, http: .shared, socket: { handshake in
                      let task = URLSession.shared.webSocketTask(with: handshake)
                      task.resume()
                      return task
                  })
    }

    init(url: URL, authorization: HostedAuthorization, traditionalChinese: Bool, leases: HostedLeases, meeting: String? = nil, http: URLSession,
         socket: @escaping @Sendable (URLRequest) -> any CaptionWebSocket) {
        api = API(url: url, authorization: authorization, http: http, leases: leases)
        self.traditionalChinese = traditionalChinese
        self.leases = leases
        self.meeting = meeting
        self.socket = socket
    }

    private func lease() async throws -> Lease {
        guard !stopped else { throw CancellationError() }
        if let leaseTask { return try await leaseTask.value }
        let task = Task { [api] in
            let lease = try await api.begin()
            if !lease.features.liveCaptions { await api.finish(lease.id) }
            return lease
        }
        leaseTask = task
        do {
            return try await task.value
        } catch {
            leaseTask = nil
            throw error
        }
    }

    public func open(_ request: StreamingTranscriptionRequest) async throws -> any StreamingTranscriptionSession {
        let leaseID: String
        let expiresAt: Date
        if let meeting {
            leaseID = try await leases.lease(for: meeting) { [api, leases] in
                let lease = try await api.begin()
                await leases.setFeatures(lease.features, for: lease.id)
                return lease.id
            }
            guard await leases.allowsCaptions(leaseID) else { throw StreamingTranscriptionAvailability.ineligible }
            expiresAt = .distantFuture // The backend caps every ticket at the remaining lease duration.
        } else {
            let lease = try await lease()
            guard lease.features.liveCaptions else { throw StreamingTranscriptionAvailability.ineligible }
            leaseID = lease.id
            expiresAt = lease.expiresAt
        }
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard expiresAt > Date() else {
            throw StreamingTranscriptionAvailability.ineligible
        }
        let ticket = try Self.decode(Ticket.self, from: api.body(await api.post(
            leaseID, "captions", recordingOffsetMs: request.recordingOffsetMs)))
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        guard ticket.websocketUrl == Self.endpoint else {
            throw TranscriptionError.unreachable("Invalid hosted captions endpoint")
        }
        // The ticket's expiry is the deadline to authenticate, not the lifetime of the open socket.
        guard ticket.expiresAt > Date(), ticket.maxSessionSeconds > 0 else { throw SonioxConnection.Interrupted() }
        // A soft prior helps on a noisy, short opening. Keep multilingual detection enabled.
        let languages = request.languageCode.map { [$0] } ?? (traditionalChinese ? ["zh", "en"] : [])
        let configuration = Configuration(model: ticket.model, sample_rate: request.sampleRate, language_hints: languages)
        let frame = String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self)
        var handshake = URLRequest(url: ticket.websocketUrl, timeoutInterval: 10)
        handshake.setValue("Bearer \(ticket.apiKey)", forHTTPHeaderField: "Authorization")
        let transport = socket(handshake)
        do {
            try await withTaskCancellationHandler {
                try await transport.send(.string(frame))
                try Task.checkCancellation()
            } onCancel: {
                transport.closeSocket()
            }
        } catch {
            transport.closeSocket()
            try Task.checkCancellation()
            throw SonioxConnection.Interrupted()
        }
        let duration = min(Double(ticket.maxSessionSeconds), expiresAt.timeIntervalSinceNow)
        let renewAfter = max(duration / 2, duration - 5)
        let connection = SonioxConnection(socket: transport, traditionalChinese: traditionalChinese || request.languageCode == "zh")
        await connection.start(renewAfter: .seconds(max(0, renewAfter)))
        return connection
    }

    public func stop(retainingLeaseFor meeting: MeetingID?) async {
        guard !stopped else { return }
        stopped = true
        if let shared = self.meeting {
            if meeting == nil, let id = await leases.end(shared) { await api.finish(id) }
            return
        }
        defer { leaseTask = nil }
        guard let leaseTask, let lease = try? await leaseTask.value, lease.features.liveCaptions else { return }
        if let meeting, lease.expiresAt > Date(), await leases.adopt(lease.id, for: meeting.description) { return }
        await api.finish(lease.id)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = iso.date(from: value) { return date }
            iso.formatOptions = [.withInternetDateTime]
            guard let date = iso.date(from: value) else {
                throw TranscriptionError.unreachable("Invalid hosted captions date")
            }
            return date
        }
        do { return try decoder.decode(type, from: data) }
        catch { throw TranscriptionError.unreachable("Invalid hosted captions response") }
    }
}

protocol CaptionWebSocket: Sendable {
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func closeSocket()
}

extension URLSessionWebSocketTask: CaptionWebSocket {
    func closeSocket() { cancel(with: .normalClosure, reason: nil) }
}

/// Sessions that rotate credentials can replay audio rejected during their closing handshake.
package protocol RotatingCaptionSession: StreamingTranscriptionSession {}
package struct CaptionSessionClosing: Error {}

private actor SonioxConnection: RotatingCaptionSession {
    struct Interrupted: Error {}

    private struct Response: Decodable {
        struct Token: Decodable {
            let text: String
            let is_final: Bool
            let start_ms: Int?
            let end_ms: Int?
            let speaker: String?
        }
        let tokens: [Token]?
        let finished: Bool?
        let error_code: Int?
        let error_message: String?
    }

    nonisolated let events: AsyncThrowingStream<StreamingTranscriptEvent, Error>
    private let output: AsyncThrowingStream<StreamingTranscriptEvent, Error>.Continuation
    private let socket: any CaptionWebSocket
    private let traditionalChinese: Bool
    private var reader: Task<Void, Never>?
    private var renewal: Task<Void, Never>?
    private var closing = false
    private var closed = false

    init(socket: any CaptionWebSocket, traditionalChinese: Bool) {
        (events, output) = AsyncThrowingStream.makeStream()
        self.socket = socket
        self.traditionalChinese = traditionalChinese
    }

    func start(renewAfter: Duration) {
        reader = Task { await read() }
        renewal = Task {
            do { try await Task.sleep(for: renewAfter) } catch { return }
            await close()
        }
    }

    func send(_ samples: [Float]) async throws {
        guard !closing, !closed else { throw CaptionSessionClosing() }
        guard !samples.isEmpty else { return }
        do { try await socket.send(.data(pcm16(samples))) }
        catch {
            finish(throwing: Interrupted())
            throw Interrupted()
        }
    }

    func close() async {
        guard !closing, !closed else { return }
        closing = true
        let timeout = Task { [socket] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            socket.closeSocket()
        }
        defer { timeout.cancel() }
        do {
            try await socket.send(.string(""))
            await reader?.value
        } catch { finish(throwing: Interrupted()) }
    }

    private func read() async {
        do {
            while !closed {
                let data: Data
                switch try await socket.receive() {
                case .string(let value): data = Data(value.utf8)
                case .data(let value): data = value
                @unknown default: throw Interrupted()
                }
                guard !closed else { return }
                let response = try JSONDecoder().decode(Response.self, from: data)
                if let tokens = response.tokens {
                    if tokens.contains(where: { $0.start_ms != nil && $0.end_ms != nil }) {
                        output.yield(.timed(final: spans(tokens.filter(\.is_final)),
                                            partial: spans(tokens.filter { !$0.is_final })))
                    } else {
                        var final = ""
                        var partial = ""
                        for token in tokens where token.text != "<end>" && token.text != "<fin>" {
                            if token.is_final { final += token.text } else { partial += token.text }
                        }
                        if !final.isEmpty { output.yield(.final(convert(final))) }
                        output.yield(.partial(convert(partial)))
                    }
                }
                if response.error_code != nil || response.error_message != nil { throw Interrupted() }
                if response.finished == true {
                    finish()
                    return
                }
            }
        } catch { finish(throwing: Interrupted()) }
    }

    private func spans(_ tokens: [Response.Token]) -> [CaptionSpan] {
        var spans: [CaptionSpan] = []
        for token in tokens where token.text != "<end>" && token.text != "<fin>" {
            // Keep token boundaries through time mapping. A network gap can split two
            // adjacent provider tokens even when their speaker labels agree.
            if let last = spans.last, token.text.allSatisfy({ $0.isPunctuation || $0.isWhitespace }),
               token.speaker == nil || token.speaker == last.speaker,
               token.start_ms == nil || token.start_ms == token.end_ms {
                spans[spans.count - 1].text += token.text
                continue
            }
            let start = token.start_ms ?? -1, end = token.end_ms ?? -1
            let valid = start >= 0 && end >= start
            let range = valid ? TimeRange(start: Double(start) / 1000, end: Double(end) / 1000) : TimeRange(start: -1, end: -1)
            spans.append(CaptionSpan(text: token.text, range: range, speaker: token.speaker))
        }
        return spans.map {
            var span = $0
            span.text = convert($0.text)
            if span.text != $0.text { span.originalText = $0.text }
            return span
        }
    }

    private func convert(_ text: String) -> String {
        traditionalChinese ? TraditionalChinese.convert(text) : text
    }

    private func finish(throwing error: Interrupted? = nil) {
        guard !closed else { return }
        closed = true
        output.finish(throwing: error)
        renewal?.cancel()
        reader?.cancel()
        socket.closeSocket()
    }
}
