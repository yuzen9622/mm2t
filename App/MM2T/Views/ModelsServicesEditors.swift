import MM2TLocal
import MM2TApp
import MM2TProviders
import SwiftUI

struct ProviderPicker: View {
    let providers: [ModelService]
    @Binding var selection: ModelService?

    var body: some View {
        HStack {
            Text("Provider")
            Spacer()
            Dropdown(label: "Provider", options: providers.map {
                DropdownOption(id: Optional($0), title: $0.title, leadingImage: $0.providerIcon)
            }, selection: $selection, placeholder: String(localized: "Choose a provider"))
        }
    }
}

struct ServiceEditor: View {
    let app: AppController
    let service: ModelService
    var onKeySaved: () -> Void = {}
    var onModelsChanged: (URL, [String]?) -> Void = { _, _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch service {
            case .claudeCLI, .codexCLI, .antigravityCLI:
                if let cli = service.cli { CLILoginRow(cli: cli, setup: app.setup, onReady: onKeySaved) }
            case .local, .qwenASR, .cohere:
                LocalTranscriptionPicker(app: app)
            case .mm2t:
                if let account = app.collabAccount {
                    CollabAccountSettings(account: account, people: app.people, showsPlan: true)
                    if account.user != nil { MbotSetupActions(app: app) }
                }
                else { Text("mm2t plan sign-in is unavailable.").foregroundStyle(Palette.danger) }
            case .elevenLabs, .gemini, .grok, .soniox, .microsoft, .openAI, .claude, .deepSeek, .qwen:
                if service == .microsoft {
                    FieldBox { TextField("Azure Speech resource name", text: Bindable(app.settings).settings.azureSpeechResource) }
                } else if service == .qwen && app.settings.settings.qwenWorkspaceHost.isEmpty {
                    Text("Use a Model Studio API key from the Singapore region.").font(Typo.caption)
                }
                if let credential = service.credential {
                    ServiceKeyEditor(field: app.setup.field(credential), setup: app.setup, onSaved: onKeySaved).id(credential)
                }
            case .openAICompatible, .transcriptionServer:
                ServiceServerEditor(app: app, service: service, onModelsChanged: onModelsChanged)
            }
        }
    }
}

enum LocalTranscriptChoice: Hashable {
    case speech(LocalSpeechModel)
    case qwen, cohere

    static func current(_ settings: AppSettings) -> Self? {
        if settings.transcriptionService == .cohere { return .cohere }
        return settings.transcriptionService == .qwenASR ? .qwen : settings.localSpeechModel.map(Self.speech)
    }

    @MainActor static func choices(_ setup: SetupModel) -> [Self] {
        (setup.offlineModels[.cohere] != nil ? [Self.cohere] : []) + setup.speechModelChoices.map(Self.speech) + [.qwen]
    }

    var title: String {
        switch self {
        case .speech(let model): model.name
        case .cohere: ModelService.cohere.title
        case .qwen: ModelService.qwenASR.title
        }
    }

    var offlineModel: OfflineModel {
        switch self {
        case .speech(let model): OfflineModel(model)
        case .cohere: .cohere
        case .qwen: .qwenASR
        }
    }

    @MainActor func availability(in app: AppController) -> String {
        if app.setup.offlineModels[offlineModel] == .downloaded { return String(localized: "Downloaded") }
        return ByteCountFormatter.string(fromByteCount: app.setup.offlineModelBytes(offlineModel), countStyle: .file)
    }

    @MainActor func select(in app: AppController) {
        switch self {
        case .speech(let model):
            app.setup.selectSpeechModel(model, for: \.localSpeechModel)
        case .cohere: app.setup.selectCohere()
        case .qwen:
            app.setup.selectQwenASR()
        }
    }
}

private struct LocalTranscriptionPicker: View {
    let app: AppController

    var body: some View {
        let selected = LocalTranscriptChoice.current(app.settings.settings)
        HStack {
            Text("Transcription model")
            Spacer()
            Dropdown(label: "Transcription model", options: LocalTranscriptChoice.choices(app.setup).map {
                DropdownOption(id: Optional($0), title: $0.title, trailing: $0.availability(in: app), leadingImage: $0.modelIcon)
            }, selection: Binding(get: { selected }, set: { $0?.select(in: app) }),
            placeholder: String(localized: "Choose a model"))
        }
        if let selected {
            OfflineModelView(model: selected.offlineModel, setup: app.setup)
        }
    }
}

private struct ServiceKeyEditor: View {
    let field: CredentialField
    let setup: SetupModel
    let onSaved: () -> Void
    @State private var text = ""
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                FieldBox { SecureField("API key", text: $text).onSubmit { if canSave { save() } } }
                PillButton("Save", kind: .primary, action: save).disabled(!canSave)
                if field.hasSavedValue {
                    PillButton("Remove", kind: .danger) {
                        text = ""
                        field.text = ""
                        field.save()
                        setup.recheck()
                    }
                    .disabled(saving)
                }
            }
            if !Copy.keyState(field.state).isEmpty {
                Text(verbatim: Copy.keyState(field.state)).font(Typo.caption).foregroundStyle(Palette.secondary)
            }
        }
        .onAppear { field.load(); text = field.text }
    }

    private var canSave: Bool { !saving && !Secret(text).isEmpty }

    private func save() {
        saving = true
        field.text = text
        Task {
            await field.validate()
            setup.recheck()
            switch field.state {
            case .checked(.valid), .checked(.inconclusive): onSaved()
            default: break
            }
            saving = false
        }
    }
}

private struct ServiceServerEditor: View {
    let app: AppController
    let service: ModelService
    let onModelsChanged: (URL, [String]?) -> Void
    @State private var connection = ServerConnectionDraft(kind: .transcription)
    @State private var model = ""
    @State private var listed: [String]?
    @State private var testing = false
    @State private var status: String?
    @State private var error: String?

    private var isLLM: Bool { service == .openAICompatible }
    private var field: CredentialField { app.setup.field(isLLM ? .openAICompatibleAPIKey : .selfHostedToken) }
    private var savedURL: URL? { isLLM ? app.settings.settings.openAIBaseURL : app.settings.settings.selfHostedURL }
    private var endpoint: URL? { connection.endpoint }
    private var savedModel: String { app.settings.settings.openAIModel }
    private var hasChanges: Bool {
        endpoint != savedURL || Secret(connection.key).revealed != field.text || (isLLM && model != savedModel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            FieldBox { TextField("Server URL", text: $connection.address) }
            FieldBox { SecureField(isLLM ? "API key (optional)" : "Token (optional)", text: $connection.key) }
            if isLLM {
                HStack {
                    FieldBox { TextField("Model name", text: $model) }
                    if let listed, !listed.isEmpty {
                        Dropdown(label: "Available models", options: listed.map { DropdownOption(id: $0, title: $0) },
                                 selection: $model, placeholder: String(localized: "Available models"))
                        .fixedSize()
                    }
                }
            }
            HStack(spacing: 8) {
                PillButton("Save", kind: .primary, action: save).disabled(testing || endpoint == nil || !hasChanges)
                PillButton("Test connection", icon: "plug-connected") { test() }.disabled(testing || endpoint == nil)
                if savedURL != nil || field.hasSavedValue {
                    PillButton("Remove", kind: .danger, action: remove).disabled(testing)
                }
            }
            if testing { ProgressView().controlSize(.small) }
            if !connection.address.isEmpty, endpoint == nil {
                Text("Enter a full http:// or https:// address.").font(Typo.caption).foregroundStyle(Palette.danger)
            } else if let error {
                Text(verbatim: error).font(Typo.caption).foregroundStyle(Palette.danger)
            } else if let status {
                Text(verbatim: status).font(Typo.caption).foregroundStyle(Palette.success)
            }
        }
        .onAppear {
            field.load()
            connection = ServerConnectionDraft(kind: isLLM ? .summaries : .transcription, savedURL: savedURL, savedKey: field.text)
            model = isLLM ? savedModel : ""
        }
        .onChange(of: connection.address) { resetTest() }
        .onChange(of: connection.key) { resetTest() }
    }

    private func resetTest() {
        status = nil
        error = nil
        listed = nil
    }

    private func save() {
        guard let endpoint else { return }
        error = nil
        let credentialChanged = Secret(connection.key) != Secret(field.text)
        field.text = connection.key
        field.save()
        if case .storageFailed = field.state {
            error = Copy.keyState(field.state)
            field.load()
            return
        }
        connection.key = field.text
        var updated = app.settings.settings
        if isLLM {
            if updated.openAIBaseURL != endpoint || listed != nil || credentialChanged {
                onModelsChanged(endpoint, listed)
            }
            updated.openAIBaseURL = endpoint
            updated.openAIModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            updated.selfHostedURL = endpoint
        }
        if updated != app.settings.settings { app.settings.settings = updated }
        else if credentialChanged { app.setup.recheck() }
    }

    private func remove() {
        let credentialChanged = field.hasSavedValue
        error = nil
        field.text = ""
        field.save()
        if case .storageFailed = field.state {
            error = Copy.keyState(field.state)
            field.load()
            return
        }
        var updated = app.settings.settings
        if isLLM {
            if let savedURL { onModelsChanged(savedURL, nil) }
            updated.openAIBaseURL = nil
            updated.openAIModel = ""
        } else {
            updated.selfHostedURL = nil
        }
        if updated != app.settings.settings { app.settings.settings = updated }
        else if credentialChanged { app.setup.recheck() }
        connection.address = ""
        connection.key = ""
        model = ""
        resetTest()
    }

    private func test() {
        guard let endpoint else { return }
        let secret = Secret(connection.key)
        testing = true
        resetTest()
        Task {
            defer { testing = false }
            do {
                if isLLM {
                    let models = try await OpenAICompatibleLLM(baseURL: endpoint, apiKey: secret, model: "").availableModels()
                    guard self.endpoint == endpoint, Secret(connection.key) == secret else { return }
                    listed = models
                    if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let first = models.first { model = first }
                    status = String(localized: "Connected · \(models.count) models")
                    if endpoint == savedURL, secret == Secret(field.text) { onModelsChanged(endpoint, models) }
                } else {
                    let check = await SelfHostedTranscription(baseURL: endpoint, token: secret).validateKey()
                    guard self.endpoint == endpoint, Secret(connection.key) == secret else { return }
                    switch check {
                    case .valid: status = String(localized: "Connected")
                    case .rejected(let reason), .inconclusive(let reason): error = reason
                    }
                }
            } catch {
                guard self.endpoint == endpoint, Secret(connection.key) == secret else { return }
                if error is OpenAICompatibleLLM.ModelListingError {
                    self.error = String(localized: "This server does not support model listing. Enter a model ID manually.")
                } else {
                    self.error = (error as? ProviderError)?.description ?? String(localized: "Couldn't reach the OpenAI-compatible server.")
                }
            }
        }
    }
}

private struct CLILoginRow: View {
    let cli: AssistantCLI
    let setup: SetupModel
    let onReady: () -> Void
    @State private var status: AssistantCLI.Status?
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                switch status {
                case nil: ProgressView().controlSize(.small)
                case .missing: Text("CLI not installed")
                case .signedIn: Text("Ready to summarize")
                case .signedOut: Text("Sign in through the CLI, then check again.")
                case .quotaExceeded: Text("CLI usage limit reached.")
                case .unavailable: Text("Could not verify CLI summary availability.")
                }
                Spacer()
                PillButton("Test connection", icon: "plug-connected") { revision += 1 }
            }
        }
        .task(id: "\(cli.rawValue)-\(revision)") {
            status = nil
            let checked = await cli.status()
            guard !Task.isCancelled else { return }
            setup.updateLogin(cli, status: checked)
            status = checked
            if checked == .signedIn { onReady() }
        }
    }
}
