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
        case .openAI: "GPT-6 Luna"
        case .claude: "Claude Haiku 5.5"
        case .deepSeek: "DeepSeek V4.1 Flash"
        case .qwen: "Qwen 3.7 Plus"
        case .gemini: "Gemini 4 Hydrogen"
        case .openAICompatible: String(localized: "OpenAI-compatible server")
        case .transcriptionServer: String(localized: "Transcription server")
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
    @State private var pendingCaptionService: CaptionService?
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
        if let pendingCaptionService, let service = pendingCaptionService.connection {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    IconButton("Back", icon: "chevron-left") { self.pendingCaptionService = nil }
                    Text(verbatim: service.title).font(Typo.heading)
                }
                ServiceEditor(app: app, service: service, onKeySaved: {
                    if configured(service) {
                        app.settings.settings.captionService = pendingCaptionService
                        self.pendingCaptionService = nil
                    }
                }).card()
            }
        } else if let editor {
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
                    if settings.captionService.mode != .cloud, let model = settings.effectiveCaptionModel {
                        OfflineModelView(model: OfflineModel(model), setup: app.setup)
                    }
                    jobRow(.transcription, title: "Post-meeting transcription", icon: "microphone", choice: transcriptionLabel)
                    if settings.transcriptionService == .cohere { OfflineModelView(model: .cohere, setup: app.setup) }
                    if settings.transcriptionService == .qwenASR { OfflineModelView(model: .qwenASR, setup: app.setup) }
                    jobRow(.summaries, title: "Summaries and assistant", icon: "file-text", choice: summaryLabel)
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

    private var transcriptionLabel: String {
        switch settings.transcriptionService {
        case .mm2t: "mm2t"
        case .local: settings.localSpeechModel?.name ?? String(localized: "Choose a model")
        case .elevenLabs, .grok, .soniox, .microsoft: settings.transcriptionService.connection.title
        case .cohere: ModelService.cohere.title
        case .qwenASR: ModelService.qwenASR.title
        case .server: settings.selfHostedURL?.host() ?? ModelService.transcriptionServer.title
        }
    }

    private var summaryLabel: String {
        switch settings.summaryService {
        case .claudeCLI, .codexCLI, .antigravityCLI: settings.summaryService.connection.title
        case .mm2t: "mm2t"
        case .gemini, .openAI, .claude, .grok, .deepSeek, .qwen: ServiceGroup.summary.title
        case .openAICompatible: settings.openAIModel.isEmpty ? ModelService.openAICompatible.title : settings.openAIModel
        }
    }

    private enum ModelChoice: Hashable {
        case group(ServiceGroup)
        case model(String)
        case local(LocalTranscriptChoice?)
        case cloud(TranscriptionService)
        case captionService(CaptionService)
        case captionModel(LocalSpeechModel?)
        case cli(ModelService)
    }

    private func jobRow(_ job: Job, title: LocalizedStringKey, icon: String, choice: String) -> some View {
        HStack(spacing: 10) {
            tile(icon)
            Text(title).font(Typo.bodyStrong)
            Spacer(minLength: 8)
            Dropdown(label: title, options: modelOptions(job),
                     selection: Binding(get: { currentChoice(job) }, set: { select($0, for: job) }),
                     placeholder: choice, onOpen: {
                         if job == .summaries { await fetchModels() }
                     })
        }
        .frame(height: 44)
    }

    private func modelOptions(_ job: Job) -> [DropdownOption<ModelChoice>] {
        if job == .captions {
            let local = app.setup.captionModelChoices.enumerated().map { index, model in
                DropdownOption(id: ModelChoice.captionModel(model), title: model.name,
                               trailing: LocalTranscriptChoice.speech(model).availability(in: app),
                               sectionHeading: index == 0 ? String(localized: "Local") : nil)
            }
            let providers = CaptionService.allCases.compactMap { source in
                source.connection.map { (source, $0) }
            }
            let cloud = providers.enumerated().map { index, provider in
                DropdownOption(id: ModelChoice.captionService(provider.0), title: provider.1.title,
                               sectionHeading: index == 0 ? String(localized: "Cloud") : nil)
            }
            return [.init(id: .captionService(.automatic), title: String(localized: "Automatic"))] + local + cloud
        }
        if job == .transcription {
            let local = LocalTranscriptChoice.choices(app.setup).enumerated().map { index, choice in
                DropdownOption(id: ModelChoice.local(choice), title: choice.title, trailing: choice.availability(in: app),
                               sectionHeading: index == 0 ? String(localized: "Local") : nil)
            }
            let plan = DropdownOption(id: ModelChoice.group(.plan), title: ServiceGroup.plan.title,
                                      sectionHeading: String(localized: "Cloud"))
            let cloud = TranscriptionService.cloudProviders.map {
                DropdownOption(id: ModelChoice.cloud($0), title: $0.connection.title)
            }
            return local + [plan] + cloud + [.init(id: .group(.transcriptionServer), title: ServiceGroup.transcriptionServer.title)]
        }
        var options = [ServiceGroup.plan, .summary].map { DropdownOption(id: ModelChoice.group($0), title: $0.title) }
        options += SummaryService.cloudProviders.map(\.connection).filter { $0.cli != nil }
            .map { .init(id: .cli($0), title: $0.title) }
        let choices = openAIChoices
        if let unavailable = choices.unavailable {
            options.append(.init(id: .model(unavailable), title: String(localized: "\(unavailable) · Unavailable"), enabled: false))
        }
        options += choices.selectable.map { .init(id: .model($0), title: $0) }
        if listingFailed || choices.selectable.isEmpty {
            options.append(.init(id: .group(.llmServer), title: ServiceGroup.llmServer.title))
        }
        return options
    }

    private func currentChoice(_ job: Job) -> ModelChoice {
        if job == .captions {
            return settings.captionService == .local ? .captionModel(settings.effectiveCaptionModel) : .captionService(settings.captionService)
        }
        if job == .transcription {
            switch settings.transcriptionService {
            case .mm2t: return .group(.plan)
            case .local, .qwenASR, .cohere: return .local(LocalTranscriptChoice.current(settings))
            case .server: return .group(.transcriptionServer)
            default: return .cloud(settings.transcriptionService)
            }
        }
        switch settings.summaryService {
        case .mm2t: return .group(.plan)
        case .claudeCLI, .codexCLI, .antigravityCLI: return .cli(settings.summaryService.connection)
        case .openAICompatible: return settings.openAIModel.isEmpty ? .group(.llmServer) : .model(settings.openAIModel)
        default: return .group(.summary)
        }
    }

    private func select(_ choice: ModelChoice, for job: Job) {
        switch choice {
        case .captionModel(let model):
            guard let model else { return }
            app.settings.settings.captionService = .local
            app.setup.selectSpeechModel(model, for: \.localCaptionModel)
        case .captionService(let source):
            if let service = source.connection, !configured(service) {
                pendingCaptionService = source
            } else {
                app.settings.settings.captionService = source
            }
        case .cli(let provider):
            selectedProvider = provider
            editor = .summary
        case .local(let choice): choice?.select(in: app)
        case .cloud(let source):
            if configured(source.connection) {
                app.settings.settings.transcriptionService = source
            } else {
                selectedProvider = source.connection
                editor = .transcription
            }
        case .model(let model):
            var updated = settings
            updated.openAIModel = model
            updated.summaryService = .openAICompatible
            app.settings.settings = updated
        case .group(.plan) where configured(.mm2t):
            if job == .transcription { app.settings.settings.transcriptionService = .mm2t }
            else { app.settings.settings.summaryService = .mm2t }
        case .group(.transcriptionServer) where configured(.transcriptionServer):
            app.settings.settings.transcriptionService = .server
        case .group(let group): openEditor(group)
        }
    }

    private var openAIChoices: OpenAIModelChoices {
        let knownModels = listingFailed ? nil : cachedModels
        return OpenAIModelChoices(serverModels: knownModels,
            savedModel: listingFailed || knownModels != nil ? settings.openAIModel : "")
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
