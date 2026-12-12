import MM2TApp
import MM2TProviders
import MM2TSystem
import SwiftUI

/// First-run setup (stories 12, 13, 56-58), also opened whenever a meeting waits on setup: five
/// screens, one thing each. Order, gating and re-entry live in `OnboardingFlow`.
struct OnboardingView: View {
    let app: AppController
    @Environment(\.accessibilityReduceMotion) private var reduce
    /// False until the flow has reopened at its first incomplete screen, so opening never travels.
    @State private var ready = false
    /// The screen being left. It stays drawn, as the same view, while it fades out and the next arrives.
    @State private var outgoing: Outgoing?

    private struct Outgoing: Equatable {
        let step: OnboardingStep
        let forward: Bool
        var gone = false
    }

    var body: some View {
        let flow = app.onboarding
        VStack(spacing: 0) {
            StepIndicator(current: flow.step)
                .padding(.top, 28)
                .padding(.bottom, 36)
            ZStack(alignment: .top) {
                if ready {
                    ForEach(pages, id: \.self) { step in
                        let leaving = outgoing?.step == step ? outgoing : nil
                        StepPage(app: app, step: step, forward: leaving?.forward ?? flow.forward)
                            .opacity(leaving?.gone == true ? 0 : 1)
                            .offset(x: reduce || leaving?.gone != true ? 0 : leaving?.forward == true ? -16 : 16)
                            .allowsHitTesting(leaving == nil)
                            .accessibilityHidden(leaving != nil)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // The glow runs to the bottom edge; the buttons sit above it.
            footer(flow)
                .frame(maxWidth: .infinity)
                .zIndex(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(Palette.text)
        .font(Typo.body)
        .modifier(OnboardingGlow())
        .dropdownLayer()
        .onAppear { app.setup.refresh() }
        // The last screen's fields write settings; what is still missing follows them.
        .onChange(of: app.settings.settings) { app.setup.recheck() }
        .task {
            await app.enrollment.refresh()
            flow.reopen()
            ready = true
            if flow.step >= .models { startDownloads() }
        }
    }

    /// The screen on its way out, if any, under the current one.
    private var pages: [OnboardingStep] {
        let current = app.onboarding.step
        guard let leaving = outgoing?.step, leaving != current else { return [current] }
        return [leaving, current]
    }

    // MARK: Footer

    private func footer(_ flow: OnboardingFlow) -> some View {
        let primaryKind: PillButton.Kind = flow.step == .voice && !flow.canContinue ? .ghost : .primary
        return VStack(spacing: 6) {
            HStack(spacing: 10) {
                PillButton("Previous Step", icon: "chevron-left", minWidth: 112) { travel(flow.back) }
                    .disabled(!flow.canGoBack)
                    .groundedOverGlow()
                Group {
                    switch flow.primary {
                    case .continue: PillButton("Continue", kind: primaryKind, minWidth: 112, action: primary)
                    case .start: PillButton("Start Using mm2t", kind: primaryKind, minWidth: 112, action: primary)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!flow.canContinue)
                .groundedOverGlow()
                .motion(Motion.touch, value: flow.canContinue)
                .motion(Motion.touch, value: primaryKind == .primary)
            }
            .motion(Motion.select, value: flow.canGoBack)
            .motion(Motion.select, value: flow.primary)
            Group {
                switch flow.note {
                case .needsMicrophone:
                    Text("Allow microphone access to continue.")
                case .finishingDownloads(let fraction):
                    HStack {
                        Text("Finishing model downloads… \(Int(fraction * 100))%").monospacedDigit()
                        DownloadRateLabel(rate: flow.downloadRate)
                    }
                case .downloadFailed:
                    Text("A model couldn't download. Go back to retry it.")
                case .modelsNotDownloaded:
                    Text("Starting model downloads…")
                case .issue(let issue):
                    Text(Copy.issue(issue))
                case .needsVoice, nil:
                    EmptyView()
                }
            }
            .font(Typo.caption)
            .foregroundStyle(Palette.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .textOverGlow()
            .transition(.opacity)
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
        .fixedSize(horizontal: false, vertical: true)
        .motion(Motion.reveal, value: flow.note == nil)
    }

    private func primary() {
        let flow = app.onboarding
        guard flow.canContinue else { return }
        switch flow.primary {
        case .continue: travel { flow.advance() }
        case .start: finish()
        }
    }

    /// The main window then grows from setup into the app.
    private func finish() {
        app.completeOnboarding()
        Task { await app.queue.retryAfterSetup() }
    }

    // MARK: Travel

    /// Moves the flow and sends the screen it left out: first marked as leaving at full opacity in
    /// the same update the new screen arrives in, then faded and moved in the next one.
    private func travel(_ move: () -> Void) {
        let flow = app.onboarding
        let old = flow.step
        move()
        guard flow.step != old else { return }
        let leaving = Outgoing(step: old, forward: flow.forward)
        outgoing = leaving
        DispatchQueue.main.async {
            guard outgoing == leaving else { return }
            withAnimation(.easeOut(duration: reduce ? 0.12 : 0.14)) {
                outgoing?.gone = true
            } completion: {
                if outgoing?.step == old { outgoing = nil }
            }
        }
        if flow.step >= .models { startDownloads() }
    }

    /// Runs past this view: the downloads carry on while the user moves through the other screens.
    private func startDownloads() {
        let flow = app.onboarding
        Task { await flow.startDownloads() }
    }
}

// MARK: Step indicator

/// Five marks, top centre. The current one is an orange capsule that travels between marks.
private struct StepIndicator: View {
    let current: OnboardingStep
    @Namespace private var space
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingStep.allCases, id: \.self) { step in
                Capsule()
                    .fill(step < current ? Palette.orange.opacity(0.45) : Palette.muted.opacity(0.5))
                    .frame(width: step == current ? 18 : 6, height: 6)
                    .matchedGeometryEffect(id: step, in: space, isSource: true)
            }
        }
        .overlay {
            Capsule()
                .fill(Palette.orange)
                .matchedGeometryEffect(id: current, in: space, isSource: false)
        }
        // Under Reduce Motion the capsule jumps.
        .animation(reduce ? nil : Motion.select, value: current)
        .accessibilityElement()
        .accessibilityLabel("Setup progress")
        .accessibilityValue(Text("Step \(current.rawValue + 1) of \(OnboardingStep.allCases.count)"))
    }
}

// MARK: Arrival

/// Whether a screen's parts have arrived, and from which side they come.
struct Arrival: Equatable {
    var shown: Bool
    var forward: Bool
}

private struct ArrivalKey: EnvironmentKey {
    static let defaultValue = Arrival(shown: true, forward: true)
}

extension EnvironmentValues {
    var arrival: Arrival {
        get { self[ArrivalKey.self] }
        set { self[ArrivalKey.self] = newValue }
    }
}

/// One part of a screen arriving: from 24 pt toward the side of travel, at opacity 0, 40 ms after
/// the part before it. Reduce Motion makes it a plain fade, all parts together.
private struct Arrives: ViewModifier {
    let order: Int
    @Environment(\.arrival) private var arrival
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        content
            .opacity(arrival.shown ? 1 : 0)
            .offset(x: arrival.shown || reduce ? 0 : arrival.forward ? 24 : -24)
            .animation(reduce ? .easeOut(duration: 0.12) : Motion.page.delay(min(Double(order) * 0.04, 0.24)),
                       value: arrival.shown)
    }
}

extension View {
    /// `order` 0 is the title, 1 the sub, then each row.
    fileprivate func arrives(_ order: Int) -> some View { modifier(Arrives(order: order)) }

    /// An opaque plate under a footer button, so the glow never shows through its translucent or
    /// dimmed fill.
    fileprivate func groundedOverGlow() -> some View {
        background(Palette.window, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }

    /// Small text that sits on the glow itself, outside any card: on a plate, so no dot crosses it.
    fileprivate func textOverGlow() -> some View {
        padding(.horizontal, 8).padding(.vertical, 2).groundedOverGlow()
    }

    /// A row of a setup screen: a card-toned rounded rectangle, no border.
    fileprivate func setupRow() -> some View {
        padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }
}

// MARK: Screens

/// One screen: title, sub and rows, which arrive staggered when it first appears.
private struct StepPage: View {
    let app: AppController
    let step: OnboardingStep
    /// The direction of travel this screen arrived with.
    let forward: Bool
    @State private var shown = false

    /// Room for a row's 24 pt travel without the scroll view clipping it.
    private static let travel: CGFloat = 24

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch step {
                case .usage: Text("How do you want to use mm2t?")
                case .permissions: Text("Allow recording")
                case .models: Text("Download the models this Mac needs")
                case .voice: Text("Record your voice")
                case .services: Text("Connect your services")
                }
            }
            .font(Typo.title)
            .lineLimit(1)
            .arrives(0)
            .frame(width: 440)

            if step == .models || step == .voice {
                Group {
                    switch step {
                    case .models: Text("About \(Self.megabytes(app.onboarding.modelBytes)) MB in total.")
                    default: Text("Read this aloud at your normal speaking voice.")
                    }
                }
                .font(Typo.body)
                .foregroundStyle(Palette.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .textOverGlow()
                .padding(.top, 6)
                .arrives(1)
                .frame(width: 440)
            }

            FadingScrollView() {
                VStack(alignment: .leading, spacing: 8) { rows }
                    .frame(width: 440)
                    .padding(.horizontal, Self.travel)
                    .padding(.bottom, 4)
            }
            .padding(.top, 24)
        }
        .multilineTextAlignment(.center)
        .frame(width: 440 + 2 * Self.travel)
        .environment(\.arrival, Arrival(shown: shown, forward: forward))
        .onAppear { shown = true }
    }

    @ViewBuilder private var rows: some View {
        Group {
            switch step {
            case .usage: UsageRows(flow: app.onboarding)
            case .permissions: PermissionRows(setup: app.setup, asSetupRows: true)
            case .models:
                if app.settings.settings.liveCaptions {
                    VStack(alignment: .leading, spacing: 10) {
                        SpeechModelPicker(app: app)
                    }
                    .setupRow()
                }
                TranslationEnableRow(app: app).setupRow()
                CaptionTranslationRow(app: app).setupRow()
                ModelRows(app: app)
            case .voice: VoiceEnrollmentView(model: app.enrollment, models: app.setup.models)
            case .services: ServiceRows(app: app)
            }
        }
        .multilineTextAlignment(.leading)
    }

    /// Decimal megabytes, as Finder counts them.
    static func megabytes(_ bytes: Int64) -> Int {
        Int((Double(bytes) / 1_000_000).rounded())
    }
}

// MARK: 1. Usage

private struct UsageRows: View {
    let flow: OnboardingFlow

    var body: some View {
        ChoiceRow(choice: .plan, icon: "cloud", title: "Use an mm2t plan", detail: "Free, 250 minutes a month", flow: flow)
            .arrives(2)
        ChoiceRow(choice: .ownKeys, icon: "key", title: "Use your own services",
                  detail: "Your API keys or models on this Mac", flow: flow)
            .arrives(3)
        ChoiceRow(choice: .ownServer, icon: "server", title: "Use your own servers",
                  detail: "Your transcription server and an OpenAI-compatible model", flow: flow)
            .arrives(4)
    }
}

private struct ChoiceRow: View {
    let choice: OnboardingChoice
    let icon: String
    private var selected: Bool { flow.choice == choice }
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    let flow: OnboardingFlow
    @State private var hovering = false

    var body: some View {
        Button { flow.select(choice) } label: {
            HStack(spacing: 12) {
                Icon(icon, size: 20).foregroundStyle(selected ? Palette.orange : Palette.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Typo.bodyStrong).lineLimit(1)
                    Text(detail).font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                Icon("check", size: 16)
                    .foregroundStyle(Palette.orange)
                    .opacity(selected ? 1 : 0)
            }
            .setupRow()
            .background {
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .fill(hovering ? Palette.hover : .clear)
            }
            .overlay {
                // The selection ring: a state of this control, drawn inside its shape.
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .strokeBorder(Palette.orange, lineWidth: selected ? 1.5 : 0)
                    .opacity(selected ? 1 : 0)
            }
            .contentShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        }
        .buttonStyle(Pressable())
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
        .motion(Motion.touch, value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: 3. Models

private struct ModelRows: View {
    let app: AppController

    var body: some View {
        let setup = app.setup
        ModelRow(name: "Speakers and voiceprints",
                 state: setup.models, failure: nil) {
            Task { await setup.downloadModels() }
        }
        .arrives(2)
        if let model = app.onboarding.localTranscriptionModel {
            ModelRow(name: "Post-meeting transcription", state: setup.offlineModels[model] ?? .notDownloaded, failure: nil,
                     detail: LocalTranscriptChoice.current(app.settings.settings).map { Text(verbatim: $0.title) }) {
                Task { await setup.downloadOfflineModel(model) }
            }
            .arrives(3)
        }
    }
}

/// A model's name and download: a progress line and a percentage that becomes a check.
private struct ModelRow: View {
    let name: LocalizedStringKey
    let state: ModelDownloadState
    /// What a failure says; nil shows the download's own error.
    let failure: LocalizedStringKey?
    /// A second caption line: size, or why this Mac is not suited.
    var detail: Text?
    /// Whether the row starts its own download; otherwise it starts on its own and shows 0%.
    var offersDownload = false
    /// Starts the download, and again after a failure.
    let retry: () -> Void
    /// Turns the source that needs this model off, while the model is not on disk.
    var turnOff: (() -> Void)?

    private var failed: String? {
        if case .failed(let reason) = state { reason } else { nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(Typo.bodyStrong).lineLimit(1)
                    if let detail {
                        detail.font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                trailing
            }
            ProgressLine(fraction: OnboardingFlow.fraction(state), animation: .linear(duration: 0.2))
            if let failed {
                Group {
                    if let failure { Text(failure) } else { Text(verbatim: failed) }
                }
                .font(Typo.caption)
                .foregroundStyle(Palette.danger)
                .lineLimit(3)
                .transition(.opacity)
            }
        }
        .setupRow()
        .motion(Motion.reveal, value: state == .downloaded)
        .motion(Motion.reveal, value: failed)
    }

    @ViewBuilder private var trailing: some View {
        switch state {
        case .downloaded:
            Icon("circle-check", size: 18).foregroundStyle(Palette.success)
                .transition(.scale.combined(with: .opacity))
                .accessibilityElement()
                .accessibilityLabel("Downloaded")
        case .failed:
            HStack(spacing: 12) {
                turnOffButton
                PillButton("Retry", icon: "refresh", action: retry)
            }
            .transition(.opacity)
        case .notDownloaded where offersDownload:
            HStack(spacing: 12) {
                turnOffButton
                PillButton("Download", icon: "download", action: retry)
            }
            .transition(.opacity)
        case .downloading, .notDownloaded:
            if case .downloading(_, let rate) = state { DownloadRateLabel(rate: rate) }
            Text(OnboardingFlow.fraction(state), format: .percent.precision(.fractionLength(0)))
                .font(Typo.caption)
                .foregroundStyle(Palette.secondary)
                .monospacedDigit()
                .transition(.opacity)
        }
    }

    /// Quieter than the pill beside it: plain secondary text.
    @ViewBuilder private var turnOffButton: some View {
        if let turnOff {
            Button(action: turnOff) {
                Text("Turn Off").font(Typo.captionStrong).foregroundStyle(Palette.secondary)
                    .frame(height: 30).contentShape(Rectangle())
            }
            .buttonStyle(Pressable())
            .focusEffectDisabled()
        }
    }
}

// MARK: 4. Voice

/// The passage the user reads once so mm2t knows their voice, and how the reading went.
struct VoiceEnrollmentView: View {
    let model: VoiceEnrollmentModel
    /// The speaker model turns the reading into a voiceprint, so it has to be on disk first.
    let models: ModelDownloadState

    static let passage = String(localized: "Today I am setting up my meeting notes. Whenever we meet in the same room, this is how the app will know which voice is mine.")

    var body: some View {
        Text(verbatim: Self.passage)
            .font(Typo.heading)
            .lineSpacing(5)
            .fixedSize(horizontal: false, vertical: true)
            .setupRow()
            .arrives(2)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                switch model.state {
                case .recording:
                    PillButton("Done Reading", icon: "player-stop", kind: .primary) {
                        Task { await model.finish(passage: Self.passage, name: Copy.presentationLabels.me) }
                    }
                    Spacer(minLength: 0)
                    MiniMeter(level: model.level, color: Palette.orange, restColor: Palette.muted,
                              shape: MiniMeter.wideShape, barWidth: 5, spacing: 4, height: 28)
                    Spacer(minLength: 0)
                case .checking:
                    Text("Checking…").foregroundStyle(Palette.secondary)
                case .enrolled:
                    Icon("circle-check", size: 18).foregroundStyle(Palette.success)
                    Text("mm2t knows your voice").lineLimit(1)
                    Spacer()
                    PillButton("Read Again", icon: "refresh") {
                        model.retry()
                        Task { await model.start() }
                    }
                case .idle, .rejected:
                    // The step's main act, so it stays the orange one; the footer waits in grey.
                    PillButton("Start Reading", icon: "microphone", kind: .primary) {
                        model.retry()
                        Task { await model.start() }
                    }
                    .disabled(models != .downloaded)
                    switch models {
                    case .downloaded:
                        EmptyView()
                    case .downloading(let fraction, let rate):
                        DownloadRateLabel(rate: rate)
                        Text("Waiting for the speaker model… \(Int(fraction * 100))%")
                            .font(Typo.caption).foregroundStyle(Palette.secondary).monospacedDigit().lineLimit(1)
                    case .notDownloaded, .failed:
                        Text("Download the speaker separation model first.")
                            .font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(2)
                    }
                }
            }
            .frame(minHeight: 30)
            if case .rejected(let problem) = model.state {
                HStack(spacing: 8) {
                    Icon("alert-triangle", size: 15).foregroundStyle(Palette.orange)
                    Text(Copy.enrollment(problem)).fixedSize(horizontal: false, vertical: true)
                }
                .transition(.opacity)
            }
        }
        .setupRow()
        .motion(Motion.reveal, value: model.state)
        .arrives(3)
    }
}

// MARK: 5. Services

private struct ServiceRows: View {
    let app: AppController

    var body: some View {
        @Bindable var flow = app.onboarding
        if flow.choosingOwnKeys {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Post-meeting transcription").font(Typo.bodyStrong)
                    Spacer()
                    Dropdown(label: "Post-meeting transcription", options: transcriptionOptions,
                             selection: Binding(get: { transcriptionChoice }, set: { $0.map(select) }),
                             placeholder: String(localized: "Choose a model"))
                }
                if flow.ownTranscription == .cohere, app.setup.offlineModels[.cohere] != .downloaded {
                    ModelRow(name: "Post-meeting transcription", state: app.setup.offlineModels[.cohere] ?? .notDownloaded, failure: nil, detail: Text(verbatim: LocalTranscriptChoice.cohere.availability(in: app)), offersDownload: true) {
                        app.setup.selectCohere()
                    }
                }
                HStack {
                    Text("Summaries and assistant").font(Typo.bodyStrong)
                    Spacer()
                    Dropdown(label: "Summaries and assistant", options: SummaryService.cloudProviders.map {
                        DropdownOption(id: $0, title: $0.connection.title)
                    }, selection: $flow.ownSummary)
                }
            }
            .setupRow()
            .arrives(2)
        }
        // A local model needs no key; its download shows on the models screen.
        let services = flow.services.filter { $0 != .local && $0 != .qwenASR && $0 != .cohere }
        ForEach(Array(services.enumerated()), id: \.element) { index, service in
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: service.title).font(Typo.bodyStrong)
                ServiceEditor(app: app, service: service)
            }
            .setupRow()
            .arrives(3 + index)
        }
    }

    /// The same choices as the settings page: models on this Mac, then cloud providers.
    private enum TranscriptionChoice: Hashable {
        case local(LocalTranscriptChoice)
        case cloud(TranscriptionService)
    }

    private var transcriptionOptions: [DropdownOption<TranscriptionChoice?>] {
        let local = LocalTranscriptChoice.choices(app.setup).enumerated().map { index, choice in
            DropdownOption(id: Optional(TranscriptionChoice.local(choice)), title: choice.title,
                           trailing: choice.availability(in: app),
                           sectionHeading: index == 0 ? String(localized: "Local") : nil)
        }
        let cloud = TranscriptionService.cloudProviders.enumerated().map { index, service in
            DropdownOption(id: Optional(TranscriptionChoice.cloud(service)), title: service.connection.title,
                           sectionHeading: index == 0 ? String(localized: "Cloud") : nil)
        }
        return local + cloud
    }

    private var transcriptionChoice: TranscriptionChoice? {
        switch app.onboarding.ownTranscription {
        case .local: LocalTranscriptChoice.current(app.settings.settings).map { .local($0) }
        case .cohere: .local(.cohere)
        case .qwenASR: .local(.qwen)
        case let service: .cloud(service)
        }
    }

    private func select(_ choice: TranscriptionChoice) {
        switch choice {
        case .local(let model):
            model.select(in: app)
            app.onboarding.ownTranscription = app.settings.settings.transcriptionService
        case .cloud(let service):
            app.onboarding.ownTranscription = service
        }
    }
}

struct PermissionRows: View {
    let setup: SetupModel
    var asSetupRows = false

    var body: some View {
        let request: PillButton.Kind = asSetupRows ? .ghost : .primary
        Group {
        PermissionRow(title: "Microphone",
                      state: setup.microphone, pane: .microphone, requestKind: request) {
            Task { await setup.requestMicrophone() }
        }
        .asSetupRow(2, asSetupRows)
        PermissionRow(title: "System audio recording",
                      state: setup.systemAudio, pane: .systemAudio, requestKind: request, request: nil)
        .asSetupRow(3, asSetupRows)
        PermissionRow(title: "Accessibility",
                      state: setup.accessibility, pane: .accessibility, requestKind: request) {
            setup.requestAccessibility()
        }
        .asSetupRow(4, asSetupRows)
        if setup.accessibility == .denied {
            // macOS ties the switch to the build that was added. A build signed differently shows
            // the old switch as on while the running app is still refused.
            Text("Already switched on? The switch may belong to an older build of mm2t. Select mm2t in the list, remove it with the − button, then add it again.")
                .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                .asSetupCaption(5, asSetupRows)
        }
        ForEach(Array(setup.automation.keys.sorted().enumerated()), id: \.element) { index, browser in
            PermissionRow(title: "Automation: \(browser)",
                          state: setup.automation[browser] ?? .unknown, pane: .automation, requestKind: request) {
                Task { await setup.requestAutomation(of: browser) }
            }
            .asSetupRow(6 + index, asSetupRows)
        }
        if setup.automation.isEmpty {
            Text("Open your browser to grant it.")
                .font(Typo.caption).foregroundStyle(Palette.secondary)
                .asSetupCaption(6, asSetupRows)
        }
        }
        .task {
            while !Task.isCancelled {
                setup.refreshPermissions()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

extension View {
    @ViewBuilder fileprivate func asSetupRow(_ order: Int, _ on: Bool) -> some View {
        if on { setupRow().arrives(order) } else { self }
    }

    @ViewBuilder fileprivate func asSetupCaption(_ order: Int, _ on: Bool) -> some View {
        if on { textOverGlow().padding(.horizontal, 6).arrives(order) } else { self }
    }
}

struct PermissionRow: View {
    let title: LocalizedStringKey
    let state: PermissionState
    let pane: SettingsPane
    var requestKind = PillButton.Kind.primary
    let request: (() -> Void)?

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(Typo.bodyStrong)
            Spacer(minLength: 8)
            if state == .granted {
                Icon("circle-check", size: 18).foregroundStyle(Palette.success)
                    .transition(.scale.combined(with: .opacity))
            } else if state == .notDetermined, let request {
                PillButton("Allow…", kind: requestKind, action: request)
            } else if state == .notDetermined {
                // macOS asks for this one itself, the first time it is used.
                Text(Copy.permissionState(state)).font(Typo.caption).foregroundStyle(Palette.secondary)
            } else {
                PillButton("Open System Settings") { SetupModel.openSettings(pane) }
            }
        }
        .motion(Motion.reveal, value: state)
    }
}
