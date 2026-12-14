import Foundation
import MM2TCore

package struct CloudRealtime: StreamingTranscriptionProvider {
    let endpoint: CloudEndpoint
    let key: Secret

    package init(endpoint: CloudEndpoint, key: Secret) {
        self.endpoint = endpoint
        self.key = key
    }

    func handshake(for request: StreamingTranscriptionRequest) -> URLRequest {
        let grok = endpoint.service == .grok
        let url: URL
        if grok {
            var items = [URLQueryItem(name: "sample_rate", value: String(request.sampleRate)),
                         .init(name: "encoding", value: "pcm"), .init(name: "interim_results", value: "true")]
            if let code = request.languageCode { items.append(.init(name: "language", value: code)) }
            items += ElevenLabsScribe.keyterms(from: request.hints).map { .init(name: "keyterm", value: $0) }
            url = URL(string: "wss://api.x.ai/v1/stt")!.appending(queryItems: items)
        } else { url = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")! }
        var handshake = URLRequest(url: url, timeoutInterval: 30)
        endpoint.authorize(&handshake, key: key)
        return handshake
    }

    func sonioxFrame(for request: StreamingTranscriptionRequest) throws -> String {
        var config: [String: Any] = ["model": endpoint.model, "audio_format": "pcm_s16le", "num_channels": 1,
                                      "sample_rate": request.sampleRate, "enable_endpoint_detection": true]
        if let code = request.languageCode { config["language_hints"] = [code] }
        let context = SonioxContext.make(terms: request.hints)
        if !context.isEmpty { config["context"] = context }
        return String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
    }

    package func open(_ request: StreamingTranscriptionRequest) async throws -> any StreamingTranscriptionSession {
        let grok = endpoint.service == .grok
        let handshake = handshake(for: request)
        let socket = URLSession.shared.webSocketTask(with: handshake)
        socket.resume()
        do {
            if grok {
                let first = try await CaptionFrame.read(socket)
                guard first.type == "transcript.created" else { throw ProviderError(.grok, .serviceError) }
            } else {
                try await socket.send(.string(sonioxFrame(for: request)))
            }
            return SocketCaptions(socket: socket, service: endpoint.service)
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            throw Self.failure(error, socket, endpoint.service)
        }
    }

    fileprivate static func failure(_ error: Error, _ socket: URLSessionWebSocketTask, _ service: Service) -> Error {
        if Task.isCancelled || (error as? URLError)?.code == .cancelled { return CancellationError() }
        if let error = error as? ProviderError { return error.asTranscriptionError }
        let status = (socket.response as? HTTPURLResponse)?.statusCode
        let kind: ProviderError.Kind = if let status, status >= 400 { HTTPResponse(status: status, body: Data()).commonFailure }
            else if error is DecodingError { .malformedResponse } else { .unreachable }
        return ProviderError(service, kind).asTranscriptionError
    }
}

struct CaptionFrame: Decodable {
    struct Token: Decodable { let text: String; let is_final: Bool }
    let type, text: String?
    let is_final, finished: Bool?
    let tokens: [Token]?
    let error_code: Int?

    static func read(_ socket: URLSessionWebSocketTask) async throws -> Self {
        let data: Data
        switch try await socket.receive() {
        case .data(let bytes): data = bytes
        case .string(let text): data = Data(text.utf8)
        @unknown default: throw URLError(.cannotParseResponse)
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func events(service: Service, committed: inout String) throws -> [StreamingTranscriptEvent] {
        if let error_code { throw ProviderError(service, HTTPResponse(status: error_code, body: Data()).commonFailure) }
        if type == "error" { throw ProviderError(service, .serviceError) }
        if service == .grok {
            guard type == "transcript.partial", let text, !text.isEmpty else { return [] }
            return [is_final == true ? .final(text) : .partial(text)]
        }
        var partial = ""
        var result: [StreamingTranscriptEvent] = []
        for token in tokens ?? [] {
            if token.text == "<end>" || token.text == "<fin>" {
                if !committed.isEmpty { result.append(.final(committed)) }
                committed = ""
            } else if token.is_final { committed += token.text }
            else { partial += token.text }
        }
        if finished == true {
            if !committed.isEmpty { result.append(.final(committed)); committed = "" }
        } else if !(committed + partial).isEmpty { result.append(.partial(committed + partial)) }
        return result
    }
}

private final class SocketCaptions: StreamingTranscriptionSession, Sendable {
    let events: AsyncThrowingStream<StreamingTranscriptEvent, Error>
    let socket: URLSessionWebSocketTask
    let service: Service
    let reader: Task<Void, Never>

    init(socket: URLSessionWebSocketTask, service: Service) {
        self.socket = socket
        self.service = service
        let (events, output) = AsyncThrowingStream<StreamingTranscriptEvent, Error>.makeStream()
        self.events = events
        reader = Task {
            defer { socket.cancel(with: .normalClosure, reason: nil) }
            var committed = ""
            do {
                while !Task.isCancelled {
                    let frame = try await CaptionFrame.read(socket)
                    for event in try frame.events(service: service, committed: &committed) { output.yield(event) }
                    if frame.finished == true || frame.type == "transcript.done" { break }
                }
                output.finish()
            } catch { output.finish(throwing: CloudRealtime.failure(error, socket, service)) }
        }
    }

    func send(_ samples: [Float]) async throws {
        guard !samples.isEmpty else { return }
        do { try await socket.send(.data(pcm16(samples))) }
        catch { throw CloudRealtime.failure(error, socket, service) }
    }

    func close() async {
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }
        do { try await socket.send(.string(service == .grok ? #"{"type":"audio.done"}"# : "")) }
        catch { await discard(); return }
        await reader.value
    }

    func discard() async {
        reader.cancel()
        socket.cancel(with: .goingAway, reason: nil)
    }
}
