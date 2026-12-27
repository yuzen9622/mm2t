import AppKit
import Foundation
import MM2TCore
import MM2TLocal
import MM2TProviders
import MM2TSystem
import Observation

public enum ModelService: String, CaseIterable, Identifiable, Sendable {
    case mm2t, elevenLabs, gemini, grok, soniox, microsoft, openAI, claude, deepSeek, qwen, openAICompatible, transcriptionServer, local, qwenASR, cohere, claudeCLI, codexCLI, antigravityCLI

    public var cli: AssistantCLI? { AssistantCLI(rawValue: rawValue) }

    public var credential: Credential? {
        switch self {
        case .grok: .grokAPIKey
        case .soniox: .sonioxAPIKey
        case .microsoft: .microsoftAPIKey
        case .openAI: .openAIAPIKey
        case .claude: .claudeAPIKey
        case .deepSeek: .deepSeekAPIKey
        case .qwen: .qwenAPIKey
        case .elevenLabs: .elevenLabsAPIKey
        case .gemini: .geminiAPIKey
        case .openAICompatible: .openAICompatibleAPIKey
        case .transcriptionServer: .selfHostedToken
        case .mm2t, .local, .qwenASR, .cohere, .claudeCLI, .codexCLI, .antigravityCLI: nil
        }
    }

    public var id: Self { self }
}

public struct OpenAIModelChoices {
    public let selectable: [String]
    public let unavailable: String?

    public init(serverModels: [String]?, savedModel: String) {
        let saved = savedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let serverModels {
            selectable = serverModels
            unavailable = !saved.isEmpty && !serverModels.contains(saved) ? saved : nil
        } else {
            selectable = saved.isEmpty ? [] : [saved]
            unavailable = nil
        }
    }
}

extension TranscriptionService {
    public var connection: ModelService {
        switch self {
        case .mm2t: .mm2t
        case .grok: .grok
        case .soniox: .soniox
        case .microsoft: .microsoft
        case .elevenLabs: .elevenLabs
        case .local: .local
        case .cohere: .cohere
        case .qwenASR: .qwenASR
        case .server: .transcriptionServer
        }
    }
}

extension SummaryService {
    public var connection: ModelService {
        switch self {
        case .mm2t: .mm2t
        case .openAI: .openAI
        case .claude: .claude
        case .grok: .grok
        case .deepSeek: .deepSeek
        case .qwen: .qwen
        case .claudeCLI: .claudeCLI
        case .codexCLI: .codexCLI
        case .antigravityCLI: .antigravityCLI
        case .gemini: .gemini
        case .openAICompatible: .openAICompatible
        }
    }
}

public enum KeyState: Equatable, Sendable {
    case empty
    case saved
    case validating
    case checked(KeyCheck)
    /// The self-hosted token and the OpenAI-compatible key are checked against their server, so its URL must be set first.
    case needsServerURL
    case storageFailed(String)
}

/// One API key or token field: saves to the Keychain, never to UserDefaults, and validates on request.
@MainActor @Observable
public final class CredentialField: Identifiable {
    public let credential: Credential
    public var text = ""
    public private(set) var state: KeyState = .empty
    public private(set) var hasSavedValue = false
    public nonisolated var id: Credential { credential }

    @ObservationIgnored private var checkedSecret: Secret?
    @ObservationIgnored private let store: any CredentialStoring
    @ObservationIgnored private let validator: any KeyValidating
    @ObservationIgnored private let selfHostedURL: @MainActor () -> URL?
    @ObservationIgnored private let openAIEndpoint: @MainActor () -> (baseURL: URL, model: String)?

    @ObservationIgnored private let cloudSettings: @MainActor () -> AppSettings

    public init(credential: Credential, store: any CredentialStoring, validator: any KeyValidating,
                cloudSettings: @escaping @MainActor () -> AppSettings = { AppSettings() },
                selfHostedURL: @escaping @MainActor () -> URL?,
                openAIEndpoint: @escaping @MainActor () -> (baseURL: URL, model: String)? = { nil }) {
        self.cloudSettings = cloudSettings
        self.credential = credential
        self.store = store
        self.validator = validator
        self.selfHostedURL = selfHostedURL
        self.openAIEndpoint = openAIEndpoint
        load()
    }

    public func load() {
        do {
            let secret = try store.read(credential)
            text = secret?.revealed ?? ""
            hasSavedValue = !text.isEmpty
            if let checkedSecret, checkedSecret == secret { return }
            checkedSecret = nil
            state = hasSavedValue ? .saved : .empty
        } catch {
            state = .storageFailed(String(describing: error))
        }
    }

    var isConfigured: Bool {
        guard hasSavedValue else { return false }
        switch state {
        case .checked(.rejected), .validating: return false
        default: return true
        }
    }

    public func savedSecret() throws -> Secret? { try store.read(credential) }

    /// Saving an empty field deletes the stored key.
    public func save() {
        do {
            try store.save(Secret(text), for: credential)
            checkedSecret = nil
            text = Secret(text).revealed
            hasSavedValue = !text.isEmpty
            state = hasSavedValue ? .saved : .empty
        } catch {
            state = .storageFailed(String(describing: error))
        }
    }

    public func validate() async {
        let secret = Secret(text)
        guard !secret.isEmpty else { save(); return }
        let request: KeyValidation
        switch credential {
        case .grokAPIKey, .sonioxAPIKey, .microsoftAPIKey, .openAIAPIKey, .claudeAPIKey, .deepSeekAPIKey, .qwenAPIKey:
            guard let service = ModelService.allCases.first(where: { $0.credential == credential }),
                  let endpoint = service.cloudEndpoint(cloudSettings()) else {
                state = .needsServerURL
                return
            }
            request = .cloud(endpoint, secret)
        case .elevenLabsAPIKey: request = .elevenLabs(secret, model: cloudSettings().speechModelID(for: .elevenLabs, live: false))
        case .geminiAPIKey: request = .gemini(secret, model: cloudSettings().summaryModelID(for: .gemini))
        case .selfHostedToken:
            guard let url = selfHostedURL() else {
                save()
                if state == .saved { state = .needsServerURL }
                return
            }
            request = .selfHosted(url: url, token: secret)
        case .openAICompatibleAPIKey:
            guard let endpoint = openAIEndpoint() else {
                save()
                if state == .saved { state = .needsServerURL }
                return
            }
            request = .openAICompatible(baseURL: endpoint.baseURL, apiKey: secret, model: endpoint.model)
        case .googleCalendarRefreshToken, .microsoftCalendarRefreshToken, .collabAccount:
            save()
            return  // Written by account sign-in, never typed into a key field.
        }
        checkedSecret = secret
        state = .validating
        let result = await validator.validate(request)
        guard checkedSecret == secret else { return }
        guard Secret(text) == secret else {
            checkedSecret = nil
            state = hasSavedValue ? .saved : .empty
            return
        }
        if case .rejected = result {
            state = .checked(result)
            return
        }
        save()
        guard state == .saved else { return }
        checkedSecret = secret
        state = .checked(result)
    }
}

private final class TransferMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0

    func add(_ count: Int64) { lock.withLock { bytes += count } }

    func takeBytes() -> Int64 {
        lock.withLock {
            defer { bytes = 0 }
            return bytes
        }
    }
}

@MainActor
private final class DownloadSample {
    var rate: Double = 0
    var fraction: Double = 0
    var active = true
}

@MainActor
private func trackDownload(_ installer: any ModelInstalling, update: @escaping @MainActor (ModelDownloadState) -> Void) async throws {
    let meter = TransferMeter()
    let sample = DownloadSample()
    let sampling = Task {
        var previous = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(1))
            guard sample.active else { return }
            let now = ProcessInfo.processInfo.systemUptime
            sample.rate = Double(meter.takeBytes()) / (now - previous)
            previous = now
            update(.downloading(sample.fraction, bytesPerSecond: sample.rate))
        }
    }
    defer { sample.active = false; sampling.cancel() }
    try await installer.download(received: meter.add) { value in
        Task { @MainActor in
            guard sample.active else { return }
            sample.fraction = value
            update(.downloading(value, bytesPerSecond: sample.rate))
        }
    }
}

public enum ModelDownloadState: Equatable, Sendable {
    case notDownloaded
    case downloading(Double, bytesPerSecond: Double = 0)
    case downloaded
    case failed(String)
}

/// The permissions and model the recorder and pipeline need (stories 12, 13).
public enum PermissionKind: String, CaseIterable, Sendable {
    case microphone
    case systemAudio
    case accessibility
    case automation

    public var pane: SettingsPane {
        switch self {
        case .microphone: .microphone
        case .systemAudio: .systemAudio
        case .accessibility: .accessibility
        case .automation: .automation
        }
    }
}

/// Onboarding and settings share this: permission states, the speaker-model download and key entry.
@MainActor @Observable
public final class SetupModel {
    public private(set) var microphone: PermissionState = .unknown
    public private(set) var systemAudio: PermissionState = .unknown
    public private(set) var accessibility: PermissionState = .unknown
    /// Automation per running browser; macOS can only answer for a running app.
    public private(set) var automation: [String: PermissionState] = [:]
    public private(set) var models: ModelDownloadState = .notDownloaded
    public private(set) var offlineModels: [OfflineModel: ModelDownloadState] = [:]
    /// The live caption translation models the chosen target language needs.
    public private(set) var translationModels: ModelDownloadState = .notDownloaded
    public let suitability: OfflineSuitability
    public private(set) var issues: [SetupIssue] = []
    public let fields: [CredentialField]
    /// What the speaker model and the translation models each download from nothing.
    public var speakerModelBytes: Int64 { installer.downloadBytes }
    public var translationModelBytes: Int64 { selectedInstaller?.downloadBytes ?? 0 }
    /// The language captions are translated into; nil when translation is off and needs no models.
    public var translationTarget: CaptionTarget? {
        !settings.settings.translationEnabled || settings.settings.captionEngine == .apple ? nil : settings.settings.captionTranslation.target
    }

    private var selectedInstaller: (any ModelInstalling)? {
        installerTarget(for: settings.settings.captionEngine).flatMap { translationInstaller(settings.settings.captionEngine, $0) }
    }

    private func installerTarget(for engine: CaptionEngine) -> CaptionTarget? {
        switch engine {
        case .apple: nil
        case .hyMT2: .english // One shared model, even when translated captions are off.
        case .firefox: settings.settings.captionTranslation.target.flatMap { CaptionTarget.all.contains($0) ? $0 : nil }
        }
    }

    public func missingTranslationBytes(for engine: CaptionEngine) -> Int64? {
        guard let target = installerTarget(for: engine), let installer = translationInstaller(engine, target),
              !installer.isDownloaded else { return nil }
        return installer.downloadBytes
    }

    private struct DownloadKey: Hashable {
        let engine: CaptionEngine
        // Transcript downloads can be a subset of a live target’s models.
        let target: CaptionTarget?
        var sources: Set<CaptionLanguage>? = nil
    }
    private var downloadKey: DownloadKey? {
        guard settings.settings.translationEnabled else { return nil }
        return installerTarget(for: settings.settings.captionEngine).map { DownloadKey(engine: settings.settings.captionEngine,
                                           target: settings.settings.captionEngine == .hyMT2 ? nil : $0) }
    }
    @ObservationIgnored private var downloadTasks: [DownloadKey: Task<Void, Never>] = [:]
    private var downloadStates: [DownloadKey: ModelDownloadState] = [:]
    @ObservationIgnored private var lastDownload: Task<Void, Never>?
    public func offlineModelBytes(_ model: OfflineModel) -> Int64 { offlineInstallers[model]?.downloadBytes ?? 0 }

    @ObservationIgnored private let permissions: any PermissionsProviding
    @ObservationIgnored private let installer: any ModelInstalling
    @ObservationIgnored private let offlineInstallers: [OfflineModel: any ModelInstalling]
    @ObservationIgnored private let translationInstaller: @MainActor (CaptionEngine, CaptionTarget) -> (any ModelInstalling)?
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let runningBrowsers: @MainActor () -> [String]
    @ObservationIgnored private let validator: any KeyValidating
    @ObservationIgnored private let hostedChecks: @MainActor () -> [HostedPlanJob: KeyValidation]
    @ObservationIgnored private var hostedRequests: [HostedPlanJob: KeyValidation] = [:]
    @ObservationIgnored private var hostedTask: Task<Void, Never>?
    private var hostedIssues: [SetupIssue] = []
    @ObservationIgnored private let checkSetup: @MainActor () -> [SetupIssue]

    public init(
        permissions: any PermissionsProviding,
        installer: any ModelInstalling,
        offlineInstallers: [OfflineModel: any ModelInstalling],
        translationInstaller: @escaping @MainActor (CaptionEngine, CaptionTarget) -> (any ModelInstalling)?,
        suitability: OfflineSuitability,
        credentials: any CredentialStoring,
        validator: any KeyValidating,
        settings: SettingsStore,
        runningBrowsers: @escaping @MainActor () -> [String],
        hostedChecks: @escaping @MainActor () -> [HostedPlanJob: KeyValidation] = { [:] },
        checkSetup: @escaping @MainActor () -> [SetupIssue]
    ) {
        self.settings = settings
        self.permissions = permissions
        self.installer = installer
        let supportedSpeech = LocalSpeechModel.allCases.filter { $0.isSupported(on: settings.machine) }
        let availableModels = Set(supportedSpeech.map(OfflineModel.init)).union(settings.machine.supportsCohere ? [.qwenASR, .cohere] : [.qwenASR])
        self.offlineInstallers = offlineInstallers.filter { availableModels.contains($0.key) }
        self.translationInstaller = translationInstaller
        self.suitability = suitability
        self.runningBrowsers = runningBrowsers
        self.validator = validator
        self.hostedChecks = hostedChecks
        self.checkSetup = checkSetup
        fields = ModelService.allCases.compactMap(\.credential).map {
            CredentialField(credential: $0, store: credentials, validator: validator,
                            cloudSettings: { settings.settings }, selfHostedURL: { settings.settings.selfHostedURL },
                            openAIEndpoint: {
                                settings.settings.openAIBaseURL.map { ($0, settings.settings.openAIModel) }
                            })
        }
        refresh()
    }

    public func field(_ credential: Credential) -> CredentialField {
        fields.first { $0.credential == credential }!
    }

    /// Re-reads every state without prompting; call when the app becomes active again, since
    /// the user grants permissions in System Settings.
    public func refresh() {
        refreshPermissions()
        if case .downloading = models {} else { models = installer.isDownloaded ? .downloaded : .notDownloaded }
        for (model, installer) in offlineInstallers {
            if case .downloading = offlineModels[model] { continue }
            if installer.isDownloaded {
                offlineModels[model] = .downloaded
            } else if case .failed = offlineModels[model] {
                continue
            } else {
                offlineModels[model] = .notDownloaded
            }
        }
        refreshTranslation()
        recheck()
    }

    /// Cheap enough to poll while a permissions list is on screen: the user flips these switches in
    /// System Settings, and macOS sends no notification when they do.
    public func refreshPermissions() {
        let browsers = Dictionary(uniqueKeysWithValues: runningBrowsers().map { ($0, permissions.automation(of: $0)) })
        if microphone != permissions.microphone { microphone = permissions.microphone }
        if systemAudio != permissions.systemAudio { systemAudio = permissions.systemAudio }
        if accessibility != permissions.accessibility { accessibility = permissions.accessibility }
        if automation != browsers { automation = browsers }
    }

    public func requestMicrophone() async {
        _ = await permissions.requestMicrophone()
        refresh()
    }

    public func requestAccessibility() {
        permissions.requestAccessibility()
        refresh()
    }

    public func requestAutomation(of bundleID: String) async {
        automation[bundleID] = await permissions.requestAutomation(of: bundleID)
    }

    var onSpeakerModelsInstalled: (@MainActor () async -> Void)?

    public func downloadModels() async {
        if case .downloading = models { return }
        models = .downloading(0)
        do {
            try await trackDownload(installer) { self.models = $0 }
            models = .downloaded
            await onSpeakerModelsInstalled?()
        } catch {
            models = .failed(String(describing: error))
        }
        updateIssues()
    }

    /// After an update that changed a speaker model, fetches it when the rest was already set up,
    /// so speaker separation keeps working without a trip to setup.
    public var needsCompletingModels: Bool { installer.needsCompleting }

    public func completeModelsAfterUpdate() async {
        if installer.needsCompleting { await downloadModels() }
    }

    public func fit(for model: OfflineModel) -> OfflineFit {
        switch model {
        case .whisperCPU, .qwenASR, .cohere: .suited
        default: suitability.transcription
        }
    }

    public var speechModelChoices: [LocalSpeechModel] {
        let machine = settings.machine
        let showsCPU = !machine.isAppleSilicon || machine.isTranslated
            || settings.settings.localSpeechModel == .whisperCPU || settings.settings.localCaptionModel == .whisperCPU
        return LocalSpeechModel.allCases.filter {
            $0.isSupported(on: machine) && ($0 != .whisperCPU || showsCPU)
        }
    }

    public var captionModelChoices: [LocalSpeechModel] { speechModelChoices.filter { !$0.isBreeze } }

    /// Each use keeps its selection; both selectors share the same installer.
    @discardableResult
    public func selectSpeechModel(_ choice: LocalSpeechModel, for field: WritableKeyPath<AppSettings, LocalSpeechModel?>) -> Task<Void, Never> {
        guard choice.isSupported(on: settings.machine), field != \.localCaptionModel || !choice.isBreeze else { return Task {} }
        settings.chooseSpeechModel(choice, for: field)
        recheck()
        return Task { await downloadOfflineModel(OfflineModel(choice)) }
    }

    @discardableResult
    public func selectCohere() -> Task<Void, Never> {
        guard settings.machine.supportsCohere else { return Task {} }
        settings.settings.transcriptionService = .cohere
        recheck()
        return Task { await downloadOfflineModel(.cohere) }
    }

    @discardableResult
    public func selectQwenASR() -> Task<Void, Never> {
        settings.settings.transcriptionService = .qwenASR
        recheck()
        return Task { await downloadOfflineModel(.qwenASR) }
    }

    /// Same as `downloadModels`, for one offline model; safe to call again after a failure, which resumes.
    public func downloadOfflineModel(_ model: OfflineModel) async {
        if case .downloading = offlineModels[model] { return }
        guard let installer = offlineInstallers[model] else { return }
        if installer.isDownloaded {
            offlineModels[model] = .downloaded
            return
        }
        offlineModels[model] = .downloading(0)
        do {
            try await trackDownload(installer) { self.offlineModels[model] = $0 }
            offlineModels[model] = .downloaded
        } catch {
            offlineModels[model] = .failed(String(describing: error))
        }
        updateIssues()
    }

    public func refreshTranslation() {
        guard let key = downloadKey, let installer = selectedInstaller else {
            translationModels = .notDownloaded
            return
        }
        translationModels = installer.isDownloaded ? .downloaded : downloadStates[key] ?? .notDownloaded
    }

    /// A caption-bar setup can prepare a language without enabling translation globally.
    public func translationModelState(engine: CaptionEngine, target: CaptionTarget) -> ModelDownloadState {
        guard let installer = translationInstaller(engine, target) else { return .notDownloaded }
        let key = DownloadKey(engine: engine, target: engine == .hyMT2 ? nil : target)
        return installer.isDownloaded ? .downloaded : downloadStates[key] ?? .notDownloaded
    }

    public func downloadTranslationModels() async {
        guard let key = downloadKey, let installer = selectedInstaller else { return }
        await download(key, installer: installer)
    }

    public func prepareTranscriptModel(engine: CaptionEngine, target: CaptionTarget, sources: Set<CaptionLanguage>? = nil) async -> Bool {
        guard settings.settings.translationEnabled else { return false }
        return await prepareCaptionModel(engine: engine, target: target, sources: sources)
    }

    @discardableResult
    func prepareCaptionModel(engine: CaptionEngine, target: CaptionTarget, sources: Set<CaptionLanguage>? = nil) async -> Bool {
        if engine == .apple { return true } // Language packs are prepared by the system translation session.
        guard let installer = translationInstaller(engine, target) else { return false }
        if engine == .firefox, let sources, let models = installer as? TranslationModels {
            let needed = models.for(target, sources: sources)
            await download(DownloadKey(engine: engine, target: target, sources: sources), installer: needed)
            return needed.isDownloaded
        }
        await download(DownloadKey(engine: engine, target: engine == .hyMT2 ? nil : target), installer: installer)
        return installer.isDownloaded
    }

    private func download(_ key: DownloadKey, installer: any ModelInstalling) async {
        if let existing = downloadTasks[key] { await existing.value; return }
        guard !installer.isDownloaded else { refreshTranslation(); return }
        let predecessor = lastDownload
        downloadStates[key] = .downloading(0)
        refreshTranslation()
        let task = Task { @MainActor in
            // Firefox targets can share files, so avoid two writers to a partial download.
            await predecessor?.value
            do {
                if !installer.isDownloaded {
                    try await trackDownload(installer) { state in
                        self.downloadStates[key] = state
                        if self.downloadKey == key { self.translationModels = state }
                    }
                }
                downloadStates[key] = nil
            } catch {
                downloadStates[key] = .failed(String(describing: error))
            }
            downloadTasks[key] = nil
            if downloadTasks.isEmpty { lastDownload = nil }
            refreshTranslation()
        }
        downloadTasks[key] = task
        lastDownload = task
        await task.value
    }

    private var cliStatus: [AssistantCLI: AssistantCLI.Status] = [:]

    public func updateLogin(_ cli: AssistantCLI, status: AssistantCLI.Status) {
        cliStatus[cli] = status
    }

    public func isConfigured(_ service: ModelService, signedIn: Bool) -> Bool {
        switch service {
        case .local: settings.settings.localSpeechModel.map { offlineModels[OfflineModel($0)] == .downloaded } == true
        case .cohere: offlineModels[.cohere] == .downloaded
        case .qwenASR: offlineModels[.qwenASR] == .downloaded
        case .claudeCLI, .codexCLI, .antigravityCLI: service.cli.map { cliStatus[$0] == .signedIn } == true
        case .mm2t: signedIn
        case .elevenLabs: field(.elevenLabsAPIKey).isConfigured
        case .grok, .soniox, .microsoft, .openAI, .claude, .deepSeek, .qwen:
            service.cloudEndpoint(settings.settings) != nil && service.credential.map { field($0).isConfigured } == true
        case .gemini: field(.geminiAPIKey).isConfigured
        case .openAICompatible: settings.settings.openAIBaseURL != nil
        case .transcriptionServer: settings.settings.selfHostedURL != nil
        }
    }

    /// Re-checks what processing still needs after the user changed keys or settings.
    public func recheck() {
        let requests = hostedChecks()
        if requests != hostedRequests {
            hostedTask?.cancel()
            hostedTask = nil
            hostedRequests = requests
            hostedIssues = []
        }
        updateIssues()
        guard !requests.isEmpty, hostedTask == nil else { return }
        hostedTask = Task { [weak self, validator] in
            var results: [SetupIssue] = []
            for job in HostedPlanJob.allCases {
                guard let request = requests[job] else { continue }
                let result = await validator.validate(request)
                guard !Task.isCancelled else { return }
                switch result {
                case .valid: break
                case .rejected(let message), .inconclusive(let message): results.append(.hostedPlanCheck(job, message))
                }
            }
            self?.hostedTask = nil
            self?.hostedIssues = results
            self?.updateIssues()
        }
    }

    func waitForHostedChecks() async { await hostedTask?.value }

    private func updateIssues() { issues = checkSetup() + hostedIssues }

    public static func openSettings(_ pane: SettingsPane) {
        NSWorkspace.shared.open(pane.url)
    }
}
