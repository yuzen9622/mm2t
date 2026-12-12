import MM2TLocal
import MM2TApp
import MM2TProviders
import SwiftUI

extension ModelService {
    var title: String {
        switch self {
        case .claudeCLI: AssistantCLI.claudeCLI.title
        case .codexCLI: AssistantCLI.codexCLI.title
        case .antigravityCLI: AssistantCLI.antigravityCLI.title
        case .local: String(localized: "Local")
        case .cohere: "Cohere Transcribe 2 2B Q8"
        case .qwenASR: "Qwen3-ASR 1.7B Q8"
        case .mm2t: String(localized: "mm2t plan")
        case .elevenLabs: "ElevenLabs"
        case .grok: "Grok"
        case .soniox: "Soniox"
        case .microsoft: "Microsoft Azure Speech"
        case .openAI: "OpenAI"
        case .claude: "Anthropic"
        case .deepSeek: "DeepSeek"
        case .qwen: "Alibaba Cloud"
        case .gemini: "Google"
        case .openAICompatible: String(localized: "OpenAI-compatible server")
        case .transcriptionServer: String(localized: "Transcription server")
        }
    }

    fileprivate var providerName: String {
        switch self {
        case .grok: "xAI"
        case .microsoft: "Microsoft"
        default: title
        }
    }

    var providerIcon: DropdownIcon {
        switch self {
        case .gemini: .asset("ProviderGoogle")
        case .claude: .asset("ProviderAnthropic")
        case .qwen: .asset("ProviderAlibabaCloud")
        default: modelIcon
        }
    }

    fileprivate var modelIcon: DropdownIcon {
        switch self {
        case .mm2t: .asset("SidebarBrandIcon")
        case .elevenLabs: .asset("ModelElevenlabs")
        case .microsoft: .asset("ModelMicrosoft")
        case .soniox: .asset("ModelSoniox")
        case .grok: .asset("ModelGrok")
        case .openAI: .asset("ModelOpenai")
        case .gemini: .asset("ModelGemini")
        case .claude, .claudeCLI: .asset("ModelClaude")
        case .deepSeek: .asset("ModelDeepseek")
        case .qwen, .qwenASR: .asset("ModelQwen")
        case .cohere: .asset("ModelCohere")
        case .codexCLI: .asset("ModelCodex")
        case .antigravityCLI: .asset("ModelAntigravity")
        case .openAICompatible, .transcriptionServer: .tabler("server")
        case .local: .tabler("cpu")
        }
    }

    var setupIcon: String? {
        cli == nil ? nil : "plug-connected"
    }

    var setupAction: LocalizedStringKey {
        switch self {
        case .claudeCLI, .codexCLI, .antigravityCLI: "Test connection"
        case .local: "Choose a model"
        case .qwenASR, .cohere: "Download"
        case .mm2t: "Sign in"
        case .elevenLabs, .gemini, .grok, .soniox, .microsoft, .openAI, .claude, .deepSeek, .qwen: "Add key"
        case .openAICompatible, .transcriptionServer: "Set up"
        }
    }
}

extension LocalTranscriptChoice {
    var modelIcon: DropdownIcon {
        switch self {
        case .speech(.parakeet), .speech(.nemotron): .asset("ModelNvidia")
        case .speech(.breeze): .asset("ModelMediatek")
        case .speech(.whisperCPU): ModelService.openAI.modelIcon
        case .cohere: ModelService.cohere.modelIcon
        case .qwen: ModelService.qwenASR.modelIcon
        }
    }
}

private enum ServiceGroup: CaseIterable, Identifiable {
    case plan, transcription, summary, llmServer, transcriptionServer
    var id: Self { self }

    var title: String {
        switch self {
        case .plan: String(localized: "My plan")
        case .transcription: String(localized: "Transcription")
        case .summary: String(localized: "Summary")
        case .llmServer: String(localized: "OpenAI LLM server")
        case .transcriptionServer: String(localized: "Transcription server")
        }
    }

    var icon: String {
        switch self {
        case .plan: "cloud"
        case .transcription: "microphone"
        case .summary: "file-text"
        case .llmServer, .transcriptionServer: "server"
        }
    }

    var fixedService: ModelService? {
        switch self {
        case .plan: .mm2t
        case .llmServer: .openAICompatible
        case .transcriptionServer: .transcriptionServer
        case .transcription, .summary: nil
        }
    }
}

struct ModelsServicesPage: View {
    let app: AppController
    @State private var editor: ServiceGroup?
    @State private var selectedProvider: ModelService?
    @State private var modelCache: ModelList?
    @State private var listingFailed = false

    private enum Job: Hashable { case captions, transcription, summaries }
    private struct ModelList {
        let endpoint: URL
        let models: [String]
    }

    private var settings: AppSettings { app.settings.settings }
    private var cachedModels: [String]? {
        guard let modelCache, modelCache.endpoint == settings.openAIBaseURL else { return nil }
        return modelCache.models
    }

    var body: some View {
        if let editor {
            detail(editor)
        } else {
            overview
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 24) {
            if !app.setup.issues.isEmpty {
                Panel(title: "Still needed") {
                    ForEach(app.setup.issues, id: \.self) { issue in
                        HStack(spacing: 8) {
                            Icon("alert-triangle", size: 15).foregroundStyle(Palette.orange)
                            Text(verbatim: Copy.issue(issue))
                            Spacer(minLength: 4)
                            if let service = issue.service {
                                PillButton(service.setupAction, icon: service.setupIcon) {
                                    if service == .cohere { app.setup.selectCohere(); return }
                                    if service == .qwenASR { app.setup.selectQwenASR(); return }
                                    let group: ServiceGroup = switch issue {
                                    case .summaryServiceNotConfigured: .summary
                                    default: .transcription
                                    }
                                    openEditor(ServiceGroup.allCases.first { $0.fixedService == service } ?? group)
                                }
                            } else {
                                PillButton("Download") { Task { await app.setup.downloadModels() } }
                                    .disabled(app.setup.models == .downloaded || {
                                        if case .downloading = app.setup.models { return true }
                                        return false
                                    }())
                            }
                        }
                    }
                }
            }
            Panel(title: "Models") {
                VStack(spacing: 0) {
                    jobRow(.captions, title: "Live transcription", icon: "microphone", choice: settings.captionService == .cloud ? String(localized: "Choose a provider") : String(localized: "Choose a model"))
                    if let service = settings.captionService.connection, !configured(service) {
                        ServiceEditor(app: app, service: service).id(service)
                    }
                    if settings.captionService.mode != .cloud, let model = settings.effectiveCaptionModel {
                        OfflineModelView(model: OfflineModel(model), setup: app.setup)
                    }
                    jobRow(.transcription, title: "Post-meeting transcription", icon: "microphone", choice: String(localized: "Choose a model"))
                    if settings.transcriptionService == .cohere { OfflineModelView(model: .cohere, setup: app.setup) }
                    if settings.transcriptionService == .qwenASR { OfflineModelView(model: .qwenASR, setup: app.setup) }
                    jobRow(.summaries, title: "Summaries and assistant", icon: "file-text", choice: settings.openAIModel)
                }
            }
            Panel(title: "Services") {
                VStack(spacing: 0) {
                    ForEach(ServiceGroup.allCases) { service in serviceRow(service) }
                }
            }
        }
    }

    private func detail(_ service: ServiceGroup) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                IconButton("Back", icon: "chevron-left") { editor = nil }
                Text(verbatim: service.title).font(Typo.heading)
            }
            VStack(alignment: .leading, spacing: 12) {
                if let fixed = service.fixedService {
                    ServiceEditor(app: app, service: fixed, onModelsChanged: { endpoint, models in
                        modelCache = models.map { ModelList(endpoint: endpoint, models: $0) }
                    })
                } else {
                    let providers = service == .transcription ? [.local] + TranscriptionService.cloudProviders.map(\.connection) : SummaryService.cloudProviders.map(\.connection)
                    ProviderPicker(providers: providers, selection: Binding(get: { selectedProvider }, set: { provider in
                        selectedProvider = provider
                        if provider == .local {
                            if settings.transcriptionService != .qwenASR && settings.transcriptionService != .cohere { app.settings.settings.transcriptionService = .local }
                        } else if let provider, provider.cli == nil, configured(provider) {
                            useProvider(provider, group: service)
                        }
                    }))
                    if let selectedProvider {
                        ServiceEditor(app: app, service: selectedProvider, onKeySaved: {
                            useProvider(selectedProvider, group: service)
                        }).id(selectedProvider)
                    }
                }
            }
            .card()
        }
    }

    private enum ModelChoice: Hashable {
        case model(String)
        case local(LocalTranscriptChoice?)
        case transcription(TranscriptionService, String = "")
        case captionService(CaptionService, String = "")
        case captionModel(LocalSpeechModel?)
        case summary(SummaryService, String = "")
    }

    private func jobRow(_ job: Job, title: LocalizedStringKey, icon: String, choice: String) -> some View {
        HStack(spacing: 10) {
            tile(icon)
            Text(title).font(Typo.bodyStrong)
            Spacer(minLength: 8)
            Dropdown(label: title, options: modelOptions(job),
                     selection: Binding(get: { currentChoice(job) }, set: { select($0) }),
                     placeholder: choice, onOpen: {
                         if job == .summaries { await fetchModels() }
                     })
        }
        .frame(height: 44)
    }

    private func cloudRows(_ models: [CloudModel], provider: ModelService,
                           choice: (String) -> ModelChoice) -> [DropdownOption<ModelChoice>] {
        models.enumerated().map { index, model in
            .init(id: choice(model.id), title: model.title, sectionHeading: index == 0 ? provider.providerName : nil,
                  leadingImage: provider.modelIcon)
        }
    }

    private func modelOptions(_ job: Job) -> [DropdownOption<ModelChoice>] {
        if job == .captions {
            let local = app.setup.captionModelChoices.enumerated().map { index, model in
                DropdownOption(id: ModelChoice.captionModel(model), title: model.name,
                               trailing: LocalTranscriptChoice.speech(model).availability(in: app),
                               sectionHeading: index == 0 ? String(localized: "Local") : nil,
                               leadingImage: LocalTranscriptChoice.speech(model).modelIcon)
            }
            let cloud = CaptionService.allCases.flatMap { source -> [DropdownOption<ModelChoice>] in
                guard let provider = source.connection else { return [] }
                return cloudRows(provider.speechModels(live: true), provider: provider) { .captionService(source, $0) }
            }
            return [.init(id: .captionService(.automatic), title: String(localized: "Automatic"), leadingImage: .tabler("sparkles"))] + local + cloud
        }
        if job == .transcription {
            let local = LocalTranscriptChoice.choices(app.setup).enumerated().map { index, choice in
                DropdownOption(id: ModelChoice.local(choice), title: choice.title, trailing: choice.availability(in: app),
                               sectionHeading: index == 0 ? String(localized: "Local") : nil,
                               leadingImage: choice.modelIcon)
            }
            let cloud = TranscriptionService.cloudProviders.flatMap { source in
                cloudRows(source.connection.speechModels(live: false), provider: source.connection) { .transcription(source, $0) }
            }
            let server = DropdownOption(id: ModelChoice.transcription(.server),
                                        title: settings.selfHostedURL?.host() ?? ServiceGroup.transcriptionServer.title,
                                        sectionHeading: String(localized: "Use your own servers"),
                                        leadingImage: ModelService.transcriptionServer.modelIcon)
            return [.init(id: .transcription(.mm2t), title: ServiceGroup.plan.title, leadingImage: ModelService.mm2t.modelIcon)] + local + cloud + [server]
        }

        var options = [DropdownOption(id: ModelChoice.summary(.mm2t), title: ServiceGroup.plan.title, leadingImage: ModelService.mm2t.modelIcon)]
        let providers = SummaryService.cloudProviders
        for source in providers where source.connection.cli == nil {
            let provider = source.connection
            options += cloudRows(provider.summaryModels, provider: provider) { .summary(source, $0) }
        }
        let choices = openAIChoices
        let serverIcon = ModelService.openAICompatible.modelIcon
        let serverStart = options.count
        if let unavailable = choices.unavailable {
            options.append(.init(id: .model(unavailable), title: String(localized: "\(unavailable) · Unavailable"), enabled: false, leadingImage: serverIcon))
        }
        options += choices.selectable.map { .init(id: .model($0), title: $0, leadingImage: serverIcon) }
        if choices.selectable.isEmpty {
            options.append(.init(id: .summary(.openAICompatible), title: ServiceGroup.llmServer.title, leadingImage: serverIcon))
        }
        options[serverStart].sectionHeading = settings.openAIBaseURL?.host() ?? ModelService.openAICompatible.title
        let cli = providers.filter { $0.connection.cli != nil }
        options += cli.enumerated().map { index, source in
            .init(id: .summary(source), title: source.connection.title, sectionHeading: index == 0 ? "CLI" : nil,
                  leadingImage: source.connection.modelIcon)
        }
        return options
    }

    private func currentChoice(_ job: Job) -> ModelChoice {
        if job == .captions {
            let source = settings.captionService
            if source == .local { return .captionModel(settings.effectiveCaptionModel) }
            return .captionService(source, source.connection.map { settings.speechModelID(for: $0, live: true) } ?? "")
        }
        if job == .transcription {
            switch settings.transcriptionService {
            case .local, .qwenASR, .cohere: return .local(LocalTranscriptChoice.current(settings))
            default:
                let source = settings.transcriptionService
                return .transcription(source, settings.speechModelID(for: source.connection, live: false))
            }
        }
        if settings.summaryService == .openAICompatible, !settings.openAIModel.isEmpty {
            return .model(settings.openAIModel)
        }
        return .summary(settings.summaryService, settings.summaryModelID(for: settings.summaryService.connection))
    }

    private func select(_ choice: ModelChoice) {
        switch choice {
        case .captionModel(let model):
            guard let model else { return }
            app.settings.settings.captionService = .local
            app.setup.selectSpeechModel(model, for: \.localCaptionModel)
        case .captionService(let source, let model):
            var updated = settings
            updated.captionService = source
            updated.cloudCaptionModel = model
            app.settings.settings = updated
        case .summary(let source, let model):
            var updated = settings
            updated.summaryService = source
            updated.cloudSummaryModel = model
            app.settings.settings = updated
        case .local(let choice): choice?.select(in: app)
        case .transcription(let source, let model):
            var updated = settings
            updated.transcriptionService = source
            updated.cloudTranscriptionModel = model
            app.settings.settings = updated
        case .model(let model):
            var updated = settings
            updated.openAIModel = model
            updated.summaryService = .openAICompatible
            app.settings.settings = updated
        }
    }

    private var openAIChoices: OpenAIModelChoices {
        OpenAIModelChoices(serverModels: listingFailed ? nil : cachedModels, savedModel: settings.openAIModel)
    }

    private func fetchModels() async {
        listingFailed = false
        guard let endpoint = settings.openAIBaseURL else { return }
        do {
            let key = try app.setup.field(.openAICompatibleAPIKey).savedSecret()
            let models = try await OpenAICompatibleLLM(baseURL: endpoint, apiKey: key, model: "").availableModels()
            guard !Task.isCancelled else { return }
            modelCache = ModelList(endpoint: endpoint, models: models)
        } catch {
            guard !Task.isCancelled else { return }
            listingFailed = true
        }
    }

    private func configured(_ service: ModelService) -> Bool {
        app.setup.isConfigured(service, signedIn: app.collabAccount?.user != nil)
    }

    private func activeProvider(_ group: ServiceGroup) -> ModelService? {
        switch group {
        case .transcription: TranscriptionService.cloudProviders.contains(settings.transcriptionService) ? settings.transcriptionService.connection : .local
        case .summary: SummaryService.cloudProviders.contains(settings.summaryService) ? settings.summaryService.connection : nil
        default: group.fixedService
        }
    }

    private func openEditor(_ group: ServiceGroup) {
        selectedProvider = activeProvider(group)
        editor = group
    }

    private func useProvider(_ provider: ModelService, group: ServiceGroup) {
        guard editor == group, selectedProvider == provider else { return }
        if group == .transcription, let source = TranscriptionService.cloudProviders.first(where: { $0.connection == provider }) {
            app.settings.settings.transcriptionService = source
        } else if group == .summary, let source = SummaryService.cloudProviders.first(where: { $0.connection == provider }) {
            app.settings.settings.summaryService = source
        }
    }

    private func serviceRow(_ group: ServiceGroup) -> some View {
        Button { openEditor(group) } label: {
            HStack(spacing: 10) {
                tile(group.icon, highlighted: group == .plan)
                Text(verbatim: group.title).font(Typo.bodyStrong)
                Spacer()
                if let service = activeProvider(group), configured(service) {
                    Circle().fill(Palette.success).frame(width: 7, height: 7).accessibilityLabel("Configured")
                }
                Icon("chevron-right", size: 14).foregroundStyle(Palette.secondary)
            }
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
    }

    private func tile(_ icon: String, highlighted: Bool = false) -> some View {
        Icon(icon, size: 15)
            .foregroundStyle(highlighted ? Palette.orange : Palette.secondary)
            .frame(width: 26, height: 26)
            .background(highlighted ? Palette.orangeSoft : Palette.tonal, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .accessibilityHidden(true)
    }
}
