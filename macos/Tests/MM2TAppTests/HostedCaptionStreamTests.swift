import Foundation
import MM2TCore
import Testing
@testable import MM2TApp
@testable import MM2TProviders

@MainActor
struct HostedCaptionStreamTests {
    @Test func socketFailureReconnectsWithANewKeyAndPreservesDisplayedCaptions() async throws {
        let first = CaptionSocket(), second = CaptionSocket()
        let sockets = Box([first, second])
        let (provider, local) = try makeRoute(socket: { handshake in
            var result: CaptionSocket?
            sockets.update { if !$0.isEmpty { result = $0.removeFirst() } }
            result?.authorization.set(handshake.value(forHTTPHeaderField: "Authorization"))
            return result ?? CaptionSocket()
        })
        let captions = LiveCaptions()
        let stream = CaptionStream(provider: provider, languageCode: nil, hints: [], captions: captions, sleep: { _ in })
        let (audio, feed) = AsyncStream<CaptionAudioChunk>.makeStream()
        await stream.start(audio: audio, sampleRate: 16_000)
        #expect(await eventually { captions.status == .live && first.configured.get })
        first.reply(#"{"tokens":[{"text":"第一条","is_final":true}]}"#)
        #expect(await eventually { captions.segments.map(\.text) == ["第一條"] })
        #expect(captions.segments.first?.confirmed == false)
        first.drop()
        #expect(await eventually { captions.status == .live && second.configured.get })
        second.reply(#"{"tokens":[{"text":"第二条","is_final":true}]}"#)
        #expect(await eventually { captions.segments.map(\.text) == ["第一條", "第二條"] })
        feed.yield(.init(start: 0, samples: Array(repeating: 0.1, count: 3_200)))
        #expect(await eventually { second.received.get.count == 6_400 })
        let firstKey = try #require(first.authorization.get)
        let secondKey = try #require(second.authorization.get)
        #expect(firstKey.hasPrefix("Bearer "))
        #expect(secondKey.hasPrefix("Bearer "))
        #expect(firstKey != secondKey)
        #expect(local.requests.get.isEmpty)
        await stream.stop()
        feed.finish()
    }

    @Test func plannedRotationKeepsPartialAndReplaysOnlyTheNewestFifteenSeconds() async throws {
        let first = CaptionSocket(), second = CaptionSocket()
        let sockets = Box([first, second])
        let (route, _) = try makeRoute { _ in
            var next: CaptionSocket?
            sockets.update { if !$0.isEmpty { next = $0.removeFirst() } }
            return next ?? CaptionSocket()
        }
        let provider = GatedRotation(route: route)
        let time = Box(ContinuousClock.now)
        let waits = Box<[Duration]>([])
        let captions = LiveCaptions()
        let stream = CaptionStream(provider: provider, languageCode: nil, hints: [], captions: captions,
                                   now: { time.get }, sleep: { duration in waits.update { $0.append(duration) } })
        let (audio, input) = AsyncStream<CaptionAudioChunk>.makeStream()
        await stream.start(audio: audio, sampleRate: 100)
        #expect(await eventually { captions.status == .live })
        first.reply(#"{"tokens":[{"text":"partial","is_final":false}]}"#)
        #expect(await eventually { captions.partial == "partial" })
        #expect(captions.partialUsesWordClock)
        time.update { $0 = $0.advanced(by: .seconds(30)) }
        // Hold the final server acknowledgement while the old socket is already rejecting audio.
        first.holdClose.set(true)
        let session = try #require(provider.first.get)
        let closing = Task { await session.close() }
        #expect(await eventually { first.closing.get })
        await stream.feed(.init(start: 0, samples: Array(repeating: 0.25, count: 100)))
        first.reply(#"{"finished":true}"#)
        await closing.value
        #expect(await eventually { provider.reopening.get })
        #expect(captions.status == .live)
        #expect(captions.partial == "partial")
        #expect(waits.get.isEmpty)
        let gap = (0..<1451).map { Float($0) / 2000 }
        await stream.feed(.init(start: 100, samples: gap))
        await provider.gate.open(true)
        let retained = Array(repeating: Float(0.25), count: 49) + gap
        #expect(await eventually { second.received.get == pcm16(retained) })
        input.yield(.init(start: 1551, samples: Array(repeating: -0.5, count: 10)))
        #expect(await eventually { second.received.get == pcm16(retained + Array(repeating: -0.5, count: 10)) })
        #expect(first.received.get.isEmpty)
        await stream.stop()
        input.finish()
    }

    @Test(arguments: [false, true])
    func earlyNormalCloseAndRateLimitedTicketUseBackoff(rateLimited: Bool) async throws {
        let socket = CaptionSocket()
        let (route, _) = try makeRoute(rateLimited: rateLimited) { _ in socket }
        let hostedOnly = StreamingTranscriptionChain([try #require(route.routes.first)])
        let time = Box(ContinuousClock.now)
        let captions = LiveCaptions()
        let waits = Box<[Duration]>([])
        let gate = Gate<Bool>()
        let stream = CaptionStream(provider: hostedOnly, languageCode: nil, hints: [], captions: captions,
                                   now: { time.get }, sleep: { duration in
                                       waits.update { $0.append(duration) }
                                       _ = await gate.wait()
                                   })
        let (audio, input) = AsyncStream<CaptionAudioChunk>.makeStream()
        await stream.start(audio: audio, sampleRate: 16_000)
        if !rateLimited {
            #expect(await eventually { captions.status == .live })
            time.update { $0 = $0.advanced(by: .seconds(29)) }
            socket.reply(#"{"finished":true}"#)
        }
        #expect(await eventually { waits.get == [.seconds(1)] })
        #expect(captions.status == .reconnecting)
        if rateLimited { #expect(!socket.configured.get) }
        await stream.stop()
        await gate.open(true)
        input.finish()
    }

    @Test func paidAutomaticIgnoresLegacyLocalOnlyOrderAndTriesCloudLast() throws {
        let world = try World()
        let api = URL(string: "https://captions.invalid")!
        try world.credentials.save(Secret(#"{"apiURL":"\#(api.absoluteString)","tokens":{"accessToken":"fixture","refreshToken":"fixture"}}"#), for: .collabAccount)
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"captionSourceOrder":["local"],"transcriptionService":"local"}"#.utf8))
        settings.localCaptionModel = .nemotron
        world.catalog.offlineDownloaded[.nemotron]!.set(true)
        #expect(setup.buildCaptions(settings, accountURL: api)?.routes.map(\.source) == [.mm2t, .local, .cloud])
        #expect(setup.buildCaptions(settings, accountURL: api, hostedCaptionsAllowed: false)?.routes.map(\.source) == [.local])
    }

    @Test(arguments: [false, true]) func installedLocalOpensWithoutHostedOrBYOK(paid: Bool) async throws {
        let world = try World()
        let api = URL(string: "https://captions.invalid")!
        try world.credentials.save(Secret(#"{"apiURL":"\#(api.absoluteString)","tokens":{"accessToken":"fixture","refreshToken":"fixture"}}"#), for: .collabAccount)
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        var settings = AppSettings()
        settings.transcriptionService = .mm2t
        settings.captionService = paid ? .local : .automatic
        settings.localCaptionModel = .nemotron
        world.catalog.offlineDownloaded[.nemotron]!.set(true)
        let chain = try #require(setup.buildCaptions(settings, accountURL: api, hostedCaptionsAllowed: paid))
        let session = try await chain.open(.init(languageCode: nil, hints: [], sampleRate: 16_000))
        #expect(chain.routes.map(\.source) == [.local])
        #expect(world.catalog.localStreaming.sessions.get.count == 1)
        #expect(world.catalog.hostedStreaming.requests.get.isEmpty)
        #expect(world.catalog.streaming.requests.get.isEmpty)
        await session.close()
        await chain.stop(retainingLeaseFor: nil)
    }

    @Test func freeRecordingUsesOnlyAnInstalledLocalModel() throws {
        let world = try World()
        let api = URL(string: "https://captions.invalid")!
        try world.credentials.save(Secret(#"{"apiURL":"\#(api.absoluteString)","tokens":{"accessToken":"fixture","refreshToken":"fixture"}}"#), for: .collabAccount)
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        var settings = AppSettings()
        settings.transcriptionService = .mm2t
        func routes() -> [TranscriptionSource]? {
            setup.buildCaptions(settings, accountURL: api, hostedCaptionsAllowed: false,
                                hostedMeeting: "meeting")?.routes.map(\.source)
        }
        #expect(routes() == nil)
        settings.localCaptionModel = .nemotron
        #expect(routes() == nil)
        world.catalog.offlineDownloaded[.nemotron]!.set(true)
        #expect(routes() == [.local])
    }

    @Test func freePlanFallsThroughSilentlyToLocal() async throws {
        let (provider, local) = try makeRoute(free: true) { _ in
            Issue.record("Free must not attempt a Soniox connection")
            return CaptionSocket()
        }
        let captions = LiveCaptions()
        let stream = CaptionStream(provider: provider, languageCode: nil, hints: [], captions: captions)
        let (audio, feed) = AsyncStream<CaptionAudioChunk>.makeStream()
        await stream.start(audio: audio, sampleRate: 16_000)
        #expect(await eventually { captions.status == .live && local.last != nil })
        local.last?.say(.final("本機字幕"))
        #expect(await eventually { captions.segments.map(\.text) == ["本機字幕"] })
        await stream.stop()
        feed.finish()
    }

    @Test(arguments: [false, true])
    func automaticFallsBackToLocalWhenHostedCannotOpen(rateLimited: Bool) async throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(
            #"{"transcriptionService":"mm2t","captionSourceOrder":["cloud"]}"#.utf8))
        let (chain, local) = try makeRoute(free: !rateLimited, rateLimited: rateLimited, settings: settings) { _ in
            Issue.record("An ineligible or rate-limited account opened a caption socket")
            return CaptionSocket()
        }
        let request = StreamingTranscriptionRequest(languageCode: nil, hints: [], sampleRate: 16_000)
        let session = try await chain.open(request)
        #expect(local.last != nil)
        await session.close()
        await chain.stop(retainingLeaseFor: nil)
    }

    private func makeRoute(free: Bool = false, rateLimited: Bool = false, settings initial: AppSettings = AppSettings(), socket: @escaping @Sendable (URLRequest) -> any CaptionWebSocket) throws
        -> (StreamingTranscriptionChain, FakeStreamingSTT) {
        let plan = rateLimited ? "limited" : (free ? "free" : "paid")
        let api = URL(string: "https://captions.invalid/\(plan)")!
        let world = try World()
        try world.credentials.save(Secret(#"{"apiURL":"\#(api.absoluteString)","tokens":{"accessToken":"fixture","refreshToken":"fixture"}}"#), for: .collabAccount)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CaptionHTTP.self]
        let session = URLSession(configuration: config)
        world.catalog.makeHostedCaptions.set { url, authorization, traditionalChinese in
            HostedCaptions(url: url, authorization: authorization, traditionalChinese: traditionalChinese,
                           leases: HostedLeases(), http: session, socket: socket)
        }
        var settings = initial
        settings.transcriptionService = .mm2t
        settings.localCaptionModel = .nemotron
        world.catalog.offlineDownloaded[.nemotron]!.set(true)
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        let provider = try #require(setup.buildCaptions(settings, accountURL: api, interfaceLanguage: "zh-TW"))
        #expect(provider.routes.map(\.source).prefix(2) == [.mm2t, .local])
        return (provider, world.catalog.localStreaming)
    }
}

private final class GatedRotation: StreamingTranscriptionProvider, Sendable {
    let route: StreamingTranscriptionChain
    let first = Box<(any StreamingTranscriptionSession)?>(nil)
    let reopening = Box(false)
    let gate = Gate<Bool>()

    init(route: StreamingTranscriptionChain) { self.route = route }

    func open(_ request: StreamingTranscriptionRequest) async throws -> any StreamingTranscriptionSession {
        if first.get != nil {
            reopening.set(true)
            _ = await gate.wait()
            return try await route.open(request)
        }
        let session = try await route.open(request)
        first.set(session)
        return session
    }
}

private final class CaptionHTTP: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "captions.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let body: String
        let status: Int
        switch url.lastPathComponent {
        case "sessions":
            status = 200
            body = #"{"id":"lease","expiresAt":"2099-01-01T00:00:00Z","maxSeconds":7200,"features":{"liveCaptions":\#(!url.path.hasPrefix("/free/"))}}"#
        case "captions":
            status = url.path.hasPrefix("/limited/") ? 429 : 200
            body = #"{"apiKey":"\#(UUID())","expiresAt":"2099-01-01T00:00:00Z","websocketUrl":"wss://stt-rt.soniox.com/transcribe-websocket","model":"stt-rt-v6","maxSessionSeconds":7200}"#
        case "finish":
            status = 204
            body = ""
        default:
            status = 404
            body = ""
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class CaptionSocket: CaptionWebSocket, Sendable {
    private let input = AsyncThrowingStream<URLSessionWebSocketTask.Message, Error>.makeStream()
    let authorization = Box<String?>(nil)
    let configured = Box(false)
    let holdClose = Box(false)
    let closing = Box(false)
    let received = Box(Data())

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        switch message {
        case .string(""):
            closing.set(true)
            if !holdClose.get { reply(#"{"finished":true}"#) }
        case .string(let json):
            let payload = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            #expect(payload["api_key"] == nil)
            configured.set(true)
        case .data(let data): received.update { $0.append(data) }
        @unknown default: break
        }
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        var iterator = input.stream.makeAsyncIterator()
        guard let message = try await iterator.next() else { throw URLError(.networkConnectionLost) }
        return message
    }
    func reply(_ json: String) { input.continuation.yield(.string(json)) }
    func drop() { input.continuation.finish(throwing: URLError(.networkConnectionLost)) }
    func closeSocket() { input.continuation.finish() }
}
