import Foundation
import MM2TCore
import MM2TProviders
import MM2TLocal
import MM2TSystem

/// Something the user has to configure before a meeting can be processed. The UI routes each
/// one to the setup screen that fixes it instead of letting processing fail midway.
public enum SetupIssue: Hashable, Sendable {
    case transcriptionServiceNotConfigured(TranscriptionService)
    case summaryServiceNotConfigured(SummaryService)
    case hostedPlanCheck(HostedPlanJob, String)
    case diarizationModelsMissing

    public var service: ModelService? {
        switch self {
        case .transcriptionServiceNotConfigured(let source): source.connection
        case .summaryServiceNotConfigured(let source): source.connection
        case .hostedPlanCheck: .mm2t
        case .diarizationModelsMissing: nil
        }
    }
}

public enum HostedPlanJob: String, CaseIterable, Sendable {
    case transcription = "stt"
    case summaries = "llm"
}

public enum OfflineModel: String, Hashable, Sendable, CaseIterable {
    case transcription, parakeet, nemotron, whisperCPU, qwenASR, cohere

    public init(_ speech: LocalSpeechModel) {
        switch speech {
        case .whisperCPU: self = .whisperCPU
        case .breeze: self = .transcription
        case .parakeet: self = .parakeet
        case .nemotron: self = .nemotron
        }
    }
}

public protocol CredentialStoring: Sendable {
    func read(_ credential: Credential) throws -> Secret?
    func save(_ secret: Secret, for credential: Credential) throws
}

extension KeychainCredentialStore: CredentialStoring {}

/// The on-device diarizer and embedder, or nothing when the models are not downloaded.
public struct LocalSpeakerModels: Sendable {
    public let diarizer: any Diarizer
    public let embedder: any SpeakerEmbedder
    public init(diarizer: any Diarizer, embedder: any SpeakerEmbedder) {
        self.diarizer = diarizer
        self.embedder = embedder
    }
}

/// Makes the providers behind the pipeline's interfaces. The live catalog builds the network
/// clients and the on-device models; tests substitute scripted ones.
public protocol ProviderCatalog: Sendable {
    func cloudTranscription(apiKey: Secret, model: String, language: TranscriptionLanguage) -> any TranscriptionProvider
    func selfHostedTranscription(url: URL, token: Secret?, language: TranscriptionLanguage) -> any TranscriptionProvider
    /// Live captions while recording; display only.
    func streamingTranscription(apiKey: Secret, model: String) -> any StreamingTranscriptionProvider
    func selfHostedStreamingTranscription(url: URL, token: Secret?) -> any StreamingTranscriptionProvider
    func hostedCaptions(url: URL, authorization: HostedAuthorization, traditionalChinese: Bool, meeting: String?) -> any StreamingTranscriptionProvider
    /// nil until the model is on disk.
    func localStreamingTranscription(model: LocalSpeechModel, alongsideBreeze: Bool) -> (any StreamingTranscriptionProvider)?
    func llm(apiKey: Secret, model: String) -> any LLMProvider
    func openAICompatibleLLM(baseURL: URL, apiKey: Secret?, model: String) -> any LLMProvider
    /// nil until the models are on disk.
    func localSpeakerModels() -> LocalSpeakerModels?
    func hostedTranscription(url: URL, authorization: HostedAuthorization, language: TranscriptionLanguage) -> any TranscriptionProvider
    func hostedTranscription(url: URL, authorization: HostedAuthorization, language: TranscriptionLanguage,
                             pieceSeconds: Int) -> any TranscriptionProvider
    func hostedLLM(url: URL, authorization: HostedAuthorization) -> any LLMProvider
    func cohere(language: TranscriptionLanguage) -> (any TranscriptionProvider)?
    func qwenASR(language: TranscriptionLanguage) -> (any TranscriptionProvider)?
    func localTranscription(model: LocalSpeechModel, language: TranscriptionLanguage) -> (any TranscriptionProvider)?
    /// Live caption translation into `target` on this Mac; nil until the models it needs are on disk.
    func captionTranslator(for target: CaptionTarget, engine: CaptionEngine, source: CaptionLanguage?) async -> (any CaptionTranslator)?
    var thresholds: MatchThresholds { get }
}

public extension ProviderCatalog {
    func cohere(language: TranscriptionLanguage) -> (any TranscriptionProvider)? { nil }
    func qwenASR(language: TranscriptionLanguage) -> (any TranscriptionProvider)? { nil }

    func hostedTranscription(url: URL, authorization: HostedAuthorization, language: TranscriptionLanguage,
                             pieceSeconds: Int) -> any TranscriptionProvider {
        hostedTranscription(url: url, authorization: authorization, language: language)
    }
}

public enum PipelineBuild: Sendable {
    case ready(MeetingProcessingPipeline)
    case needsSetup([SetupIssue])
}

public enum LLMBuild: Sendable {
    case ready(any LLMProvider)
    case needsSetup([SetupIssue])
}

/// Turns settings and stored secrets into a pipeline, or into the list of what is missing.
public struct PipelineSetup: Sendable {
    public let library: MeetingLibrary
    public let voiceprints: VoiceprintStore
    public let credentials: any CredentialStoring
    public let catalog: any ProviderCatalog
    /// Renews the hosted token before it expires and after a 401; without it the stored token is used as is.
    public let account: CollabService?
    private let includesSummaries: Bool

    public init(library: MeetingLibrary, voiceprints: VoiceprintStore, credentials: any CredentialStoring,
                catalog: any ProviderCatalog, account: CollabService? = nil, includesSummaries: Bool = true) {
        self.library = library
        self.voiceprints = voiceprints
        self.credentials = credentials
        self.catalog = catalog
        self.account = account
        self.includesSummaries = includesSummaries
    }

    public static func hostedURL(_ apiURL: URL, job: String) -> URL {
        apiURL.appending(path: "v1/hosted").appending(component: job)
    }

    /// Throws only when the Keychain cannot be read.
    public func build(_ settings: AppSettings, accountURL: URL? = nil,
                      hostedPieceSeconds: Int = HostedTranscription.offlinePieceSeconds, mbotAttendance: String? = nil) throws -> PipelineBuild {
        var issues: [SetupIssue] = []
        var route = try transcriptionRoute(settings, accountURL: accountURL, hostedPieceSeconds: hostedPieceSeconds)
        if let mbotAttendance, settings.transcriptionService == .mm2t {
            guard var hosted = route?.provider as? HostedTranscription else { return .needsSetup([.transcriptionServiceNotConfigured(.mm2t)]) }
            hosted.mbotAttendance = mbotAttendance
            route = .init(.selfHosted, hosted)
        }
        if route == nil { issues.append(.transcriptionServiceNotConfigured(settings.transcriptionService)) }

        let llm: (any LLMProvider)?
        switch try buildLLM(settings, accountURL: accountURL) {
        case .ready(let provider): llm = provider
        case .needsSetup(let missing):
            llm = nil
            if includesSummaries, settings.summaryService != .mm2t { issues += missing }
        }

        let models = catalog.localSpeakerModels()
        if models == nil { issues.append(.diarizationModelsMissing) }

        guard issues.isEmpty, let route, let models else { return .needsSetup(issues) }
        return pipeline(models: models, routes: [route], llm: llm, vocabulary: settings.vocabulary,
                        summaryInstructions: settings.activeSummaryTemplate.markdown)
    }

    func speakerSeparationPipeline() -> PipelineBuild {
        guard let models = catalog.localSpeakerModels() else { return .needsSetup([.diarizationModelsMissing]) }
        return pipeline(models: models, routes: [], llm: nil, vocabulary: [])
    }

    private func pipeline(models: LocalSpeakerModels, routes: [TranscriptionChain.Route], llm: (any LLMProvider)?,
                          vocabulary: [String], summaryInstructions: String = "") -> PipelineBuild {
        .ready(MeetingProcessingPipeline(
            library: library, voiceprints: voiceprints,
            diarizer: models.diarizer, embedder: models.embedder,
            diarizationOrder: AppSettings.diarizationOrder,
            transcription: TranscriptionChain(routes), llm: llm,
            thresholds: catalog.thresholds, vocabulary: vocabulary, summaryInstructions: summaryInstructions,
            runsConcurrently: true, transcribesConcurrently: !(routes.first?.provider is CohereTranscription), micCleaner: EchoRemover(),
            recordingRecognition: { id, mic, remote, hints in
                guard let chain = LiveTranscriber.recordingChain(TranscriptionChain(routes)),
                      let rate = try? WAVFormat.read(mic, frames: 0..<1).sampleRate,
                      rate == (try? WAVFormat.read(remote, frames: 0..<1).sampleRate) else { return nil }
                let frames = try max(WAVFormat.frameCount(mic), WAVFormat.frameCount(remote))
                if frames <= Int(LiveTranscriber.pieceSeconds) * rate {
                    guard frames > 0, let provider = chain.routes.first?.provider as? HostedTranscription,
                          !WAVFormat.isDigitalSilence(mic), !WAVFormat.isDigitalSilence(remote),
                          try await provider.suppressesTrackBleed(for: id.description) else { return nil }
                }
                let scratch = mic.deletingLastPathComponent().appending(path: "asr-\(UUID().uuidString)")
                let hosted = chain.routes.first?.provider is HostedTranscription
                let reader = LiveTranscriber(mic: mic, remote: remote, chain: chain, hints: hints, scratch: scratch,
                                             hostedMeeting: hosted ? id.description : nil, keepsPlayback: true)
                return try await reader.recognizeSavedRecording()
            },
            isSilentTrack: WAVFormat.isDigitalSilence))
    }

    func transcriptionRoute(_ settings: AppSettings, accountURL: URL?,
                            hostedPieceSeconds: Int = HostedTranscription.offlinePieceSeconds) throws -> TranscriptionChain.Route? {
        let language = TranscriptionLanguage.auto
        func localRoute() -> TranscriptionChain.Route? {
            guard let model = settings.localSpeechModel,
                  let provider = catalog.localTranscription(model: model, language: language) else { return nil }
            return .init(.local, provider)
        }
        switch settings.transcriptionService {
        case .local: return localRoute()
        case .cohere: return catalog.cohere(language: language).map { .init(.local, $0) }
        case .qwenASR: return catalog.qwenASR(language: language).map { .init(.local, $0) }
        case .grok, .soniox, .microsoft:
            let service = settings.transcriptionService.connection
            guard let endpoint = service.cloudEndpoint(settings, speechLive: false), let credential = service.credential,
                  let key = try nonEmpty(credential) else { return nil }
            return .init(.cloud, CloudTranscription(endpoint: endpoint, key: key, language: language))
        case .elevenLabs:
            guard let key = try nonEmpty(.elevenLabsAPIKey) else { return nil }
            return .init(.cloud, catalog.cloudTranscription(apiKey: key, model: settings.speechModelID(for: .elevenLabs, live: false), language: language))
        case .server:
            guard let url = settings.selfHostedURL else { return nil }
            return .init(.selfHosted, catalog.selfHostedTranscription(url: url, token: try nonEmpty(.selfHostedToken), language: language))
        case .mm2t:
            guard let accountURL, let token = try accountToken(for: accountURL) else {
                return localRoute()
            }
            return .init(.selfHosted, catalog.hostedTranscription(url: Self.hostedURL(accountURL, job: "stt"),
                                                                  authorization: authorization(token), language: language, pieceSeconds: hostedPieceSeconds))
        }
    }

    public func buildCaptions(_ settings: AppSettings, accountURL: URL? = nil, hostedCaptionsAllowed: Bool = true, hostedMeeting: String? = nil,
                              interfaceLanguage: String = InterfaceLanguage.locale?.identifier ?? Bundle.main.preferredLocalizations.first ?? "en") -> StreamingTranscriptionChain? {
        let traditionalChinese = Locale.Language(identifier: interfaceLanguage).maximalIdentifier.hasPrefix("zh-Hant")
        func localProvider() -> (any StreamingTranscriptionProvider)? {
            guard let model = settings.effectiveCaptionModel else { return nil }
            return catalog.localStreamingTranscription(model: model, alongsideBreeze: false)
        }
        if settings.captionService == .local {
            return localProvider().map { StreamingTranscriptionChain([.init(.local, $0)]) }
        }
        func cloudProvider(_ service: ModelService) -> (any StreamingTranscriptionProvider)? {
            guard let credential = service.credential, let key = try? nonEmpty(credential) else { return nil }
            if service == .elevenLabs { return catalog.streamingTranscription(apiKey: key, model: settings.speechModelID(for: service, live: true)) }
            guard let endpoint = service.cloudEndpoint(settings, speechLive: true) else { return nil }
            if service == .microsoft {
                return WindowedStreamingTranscription(AzureCaptionClips(endpoint: endpoint, key: key), settledOnly: true)
            }
            return CloudRealtime(endpoint: endpoint, key: key)
        }
        if settings.captionService.mode == .cloud {
            guard let service = settings.captionService.connection else { return nil }
            return cloudProvider(service).map { StreamingTranscriptionChain([.init(.cloud, $0)]) }
        }
        var routes: [StreamingTranscriptionChain.Route] = []
        if hostedCaptionsAllowed, let accountURL, let token = try? accountToken(for: accountURL) {
            routes.append(.init(.mm2t, catalog.hostedCaptions(url: Self.hostedURL(accountURL, job: "sessions"),
                authorization: authorization(token), traditionalChinese: traditionalChinese, meeting: hostedMeeting)))
        }
        if let local = localProvider() { routes.append(.init(.local, local)) }
        if hostedCaptionsAllowed {
            if settings.transcriptionService == .server, let url = settings.selfHostedURL,
               case .success(let token) = Result(catching: { try nonEmpty(.selfHostedToken) }) {
                routes.append(.init(.selfHosted, catalog.selfHostedStreamingTranscription(url: url, token: token)))
            } else {
                let providers = CaptionService.allCases.compactMap(\.connection)
                let preferred = settings.transcriptionService.connection
                let candidates = providers.contains(preferred) ? [preferred] + providers.filter { $0 != preferred } : providers
                if let cloud = candidates.lazy.compactMap({ cloudProvider($0) }).first { routes.append(.init(.cloud, cloud)) }
            }
        }
        return routes.isEmpty ? nil : StreamingTranscriptionChain(routes)
    }

    /// Text-only tasks need the selected LLM, independently of recording and speaker setup.
    public func buildLLM(_ settings: AppSettings, accountURL: URL? = nil) throws -> LLMBuild {
        guard includesSummaries else { return .needsSetup([]) }
        let llm: (any LLMProvider)?
        switch settings.summaryService {
        case .claudeCLI, .codexCLI, .antigravityCLI:
            llm = settings.summaryService.connection.cli.flatMap { $0.executable == nil ? nil : CLILanguageModel($0) }
        case .openAI, .claude, .grok, .deepSeek, .qwen:
            let service = settings.summaryService.connection
            guard let endpoint = service.cloudEndpoint(settings), let credential = service.credential,
                  let key = try nonEmpty(credential) else { return .needsSetup([.summaryServiceNotConfigured(settings.summaryService)]) }
            llm = endpoint.llm(key)
        case .gemini:
            llm = try nonEmpty(.geminiAPIKey).map { catalog.llm(apiKey: $0, model: settings.summaryModelID(for: .gemini)) }
        case .openAICompatible:
            let model = settings.openAIModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = settings.openAIBaseURL, !model.isEmpty else {
                return .needsSetup([.summaryServiceNotConfigured(.openAICompatible)])
            }
            llm = catalog.openAICompatibleLLM(baseURL: url, apiKey: try nonEmpty(.openAICompatibleAPIKey), model: model)
        case .mm2t:
            if let accountURL, let token = try accountToken(for: accountURL) {
                llm = catalog.hostedLLM(url: Self.hostedURL(accountURL, job: "llm"), authorization: authorization(token))
            } else { llm = nil }
        }
        guard let llm else { return .needsSetup([.summaryServiceNotConfigured(settings.summaryService)]) }
        return .ready(llm)
    }

    func hostedChecks(_ settings: AppSettings, accountURL: URL?) -> [HostedPlanJob: KeyValidation] {
        guard let accountURL, let token = try? accountToken(for: accountURL) else { return [:] }
        var checks: [HostedPlanJob: KeyValidation] = [:]
        if settings.transcriptionService == .mm2t {
            checks[.transcription] = .hostedTranscription(url: Self.hostedURL(accountURL, job: HostedPlanJob.transcription.rawValue), token: token)
        }
        if settings.summaryService == .mm2t {
            checks[.summaries] = .hostedSummaries(url: Self.hostedURL(accountURL, job: HostedPlanJob.summaries.rawValue), token: token)
        }
        return checks
    }

    private func authorization(_ token: Secret) -> HostedAuthorization {
        account.map { HostedAuthorization(stored: token, account: $0) } ?? .fixed(token)
    }

    private func accountToken(for url: URL) throws -> Secret? {
        try nonEmpty(.collabAccount).flatMap { CollabService.storedAccessToken($0, for: url) }
    }

    private func nonEmpty(_ credential: Credential) throws -> Secret? {
        try credentials.read(credential).flatMap { $0.isEmpty ? nil : $0 }
    }
}
