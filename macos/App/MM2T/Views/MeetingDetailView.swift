import AppKit
import MM2TApp
import MM2TCore
import MM2TLocal
import SwiftUI

struct MeetingDetailView: View {
    let app: AppController
    let back: () -> Void
    let todoKey: String?
    let utterance: UtteranceID?
    let playbackOffset: TimeInterval?
    @State private var showInteractions = false
    @State private var openedAtUtterance = false
    @State private var model: MeetingDetailModel
    @State private var confirmReseparate = false
    @State private var showSpeakers = true
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var showsTranslation = true
    @State private var translationSheet = false
    @State private var waitingForTranslationSettings = false
    @State private var copied = false
    @State private var playhead = Playhead()
    @State private var confirmRegenerate = false

    init(app: AppController, id: MeetingID, utterance: UtteranceID? = nil, todoKey: String? = nil, playbackOffset: TimeInterval? = nil, openTranscript: Bool = false, back: @escaping () -> Void) {
        self.app = app
        self.utterance = utterance
        self.playbackOffset = playbackOffset
        self.todoKey = todoKey
        self.back = back
        let detail = app.detail(id, labels: Copy.presentationLabels, playback: TwoTrackPlayer())
        if openTranscript { detail.selectedView = .raw }
        _showSpeakers = State(initialValue: !openTranscript)
        _model = State(initialValue: detail)
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            ScreenHeader(title: Text(verbatim: model.meeting?.metadata.title ?? ""), back: back) {
                if model.canOpenRoom {
                    PillButton("Open Room", icon: "external-link") {
                        Task { await model.openRoom { NSWorkspace.shared.open($0) } }
                    }
                    .disabled(model.openingRoom)
                }
                IconButton("Rename…", icon: "pencil") {
                    newTitle = model.meeting?.metadata.title ?? ""
                    renaming = true
                }
                .disabled(!model.canEditSpeakers)
                IconButton("Regenerate Views…", icon: "refresh") { confirmRegenerate = true }
                    .disabled(!model.canEditSpeakers)
                IconButton(copied ? "Copied" : "Copy", icon: copied ? "check" : "copy", isOn: copied, action: copy)
                if model.selectedView == .cleaned, let done = model.translationProgress {
                    ProgressView(value: Double(done), total: Double(model.translationTotal)).frame(width: 64)
                    Text(verbatim: "\(done)/\(model.translationTotal)").font(Typo.caption).monospacedDigit()
                } else if model.selectedView == .cleaned {
                    if model.meeting?.currentTranslation != nil {
                        IconButton(showsTranslation ? "Show original" : "Show translation", icon: "language", isOn: showsTranslation) {
                            showsTranslation.toggle()
                        }
                        .contextMenu {
                            Button("Replace translation") { translationSheet = true }.disabled(!model.canEditSpeakers)
                        }
                    } else {
                        IconButton("Translate transcript", icon: "language") { translationSheet = true }
                            .disabled(!model.canEditSpeakers || model.presentation?.cleaned?.isEmpty != false)
                    }
                }
                if app.collabAccount?.user != nil {
                    PillButton("Interaction record") { showInteractions.toggle() }
                }
                ExportMenu(model: model)
                IconButton("Speakers", icon: "users", isOn: showSpeakers) { showSpeakers.toggle() }
            }
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    banners
                    Segmented(options: TranscriptView.allCases, selection: $model.selectedView) { Copy.view(for: $0) }
                    if let presentation = model.presentation {
                        if let kind = model.selectedView.document {
                            MeetingDocumentPage(kind: kind, model: model, presentation: presentation, todoKey: todoKey)
                                .id(kind)
                        } else {
                            TranscriptContent(model: model, presentation: presentation, playhead: playhead, showsTranslation: showsTranslation)
                                .overlay(alignment: .bottom) {
                                    if let playback = model.playback {
                                        TransportBar(playhead: playhead, status: playback.status, toggle: {
                                            playback.isPlaying ? playback.pause() : playback.play(from: playback.currentTime)
                                            sample()
                                        }, seek: { time in
                                            playback.seek(to: time)
                                            sample()
                                        })
                                        .frame(maxWidth: 560)
                                        .padding(.bottom, 16)
                                    }
                                }
                        }
                    } else {
                        Spacer()
                    }
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if showSpeakers {
                    ScrollView {
                        SpeakerPanel(model: model, separateAgain: { confirmReseparate = true })
                    }
                    .frame(width: 248)
                    .padding(.trailing, 24)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .motion(Motion.page, value: showSpeakers)
            .onGeometryChange(for: Bool.self) { $0.size.width < 700 } action: { narrow in
                if narrow { showSpeakers = false }
            }
            .sheet(isPresented: $showInteractions) {
                if let reader = app.makeMbotAttendances() {
                    VStack(alignment: .trailing) {
                        ScrollView {
                            MbotInteractions(model: reader, meetingID: model.id.description.lowercased(), startsExpanded: true)
                        }
                        Button("Done") { showInteractions = false }.keyboardShortcut(.cancelAction)
                    }
                    .padding(20).frame(width: 660, height: 510)
                }
            }
        }
        .overlay(alignment: .bottom) {
            EditNotices(notices: model.notices) { notice in Task { await model.undo(notice) } }
                .onHover { model.holdNotices($0) }
                .padding(.bottom, model.selectedView.document == nil && model.playback != nil ? 84 : 24)
        }
        .task(id: [app.queue.revision, app.cloudSyncRevision]) {
            if !openedAtUtterance, todoKey != nil { model.selectedView = .summary }
            await model.load(at: openedAtUtterance ? nil : utterance)
            if !Task.isCancelled, !openedAtUtterance {
                if let playbackOffset { model.play(at: playbackOffset) }
                openedAtUtterance = true
            }
            sample()
        }
        .task(id: model.meeting?.metadata.title) {
            guard let meeting = model.meeting,
                  app.meetings.rows.first(where: { $0.id == meeting.id })?.title != meeting.metadata.title else { return }
            await app.meetings.reload()
        }
        // Samples the playhead while audio plays; AVAudioPlayer has no time callback of its own.
        // Twenty times a second keeps the character being spoken brightening smoothly.
        .task(id: model.playback?.isPlaying ?? false) {
            while !Task.isCancelled {
                sample()
                guard playhead.isPlaying else { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        .onChange(of: model.selectedView) { _, view in
            if view.document != nil { model.playback?.pause() }
        }
        .onChange(of: model.playback?.duration) { sample() }
        .onChange(of: model.playback?.status) { sample() }
        .disabled(translationSheet)
        .accessibilityHidden(translationSheet)
        .overlay {
            if translationSheet {
                ZStack {
                    Color.black.opacity(0.28).onTapGesture { translationSheet = false }
                    TranscriptTranslationSheet(app: app, texts: model.presentation?.cleaned?.map(\.text) ?? [],
                                               replacing: model.meeting?.translation != nil, cancel: { translationSheet = false }, openSettings: {
                        translationSheet = false
                        waitingForTranslationSettings = true
                        MainNavigation.shared.settingsSection = .general
                        MainNavigation.shared.settingsOpen = true
                    }) { target, engine, source in
                        translationSheet = false
                        Task {
                            await model.translate(target: target, engine: engine, sourceLanguage: source, catalog: app.translationCatalog)
                            if model.translationError == nil { showsTranslation = true }
                        }
                    }
                }
                .dropdownLayer()
            }
        }
        .onChange(of: MainNavigation.shared.settingsOpen) { _, open in
            guard !open, waitingForTranslationSettings else { return }
            waitingForTranslationSettings = false
            translationSheet = app.settings.settings.translationEnabled
        }
        .alert("Couldn't translate transcript", isPresented: .init(get: { model.translationError != nil }, set: { if !$0 { model.translationError = nil } })) {
            Button("OK") { model.translationError = nil }
        } message: { Text(model.translationError ?? "") }
        .onDisappear { model.playback?.pause() }
        .alert("Couldn't change speakers", isPresented: .init(get: { model.errorMessage != nil }, set: { if !$0 { model.dismissError() } })) {
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Name", text: $newTitle)
            Button("Save") { Task { await model.rename(to: newTitle) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Regenerate the cleaned transcript, summary and notes?", isPresented: $confirmRegenerate) {
            Button("Regenerate") { Task { await model.regenerate() } }
                .disabled(!model.canRegenerate)
        } message: {
            Text("Regenerating replaces your edits to the cleaned transcript, summary, and by-person notes.")
        }
        .confirmationDialog("Separate speakers again?", isPresented: $confirmReseparate) {
            Button("Separate Again", role: .destructive) { Task { await model.reseparate() } }
        } message: {
            if model.reseparationDiscardsEdits {
                Text("Names you assigned and speakers you merged in this meeting will be discarded. The generated views will need regenerating.")
            } else {
                Text("The generated views will need regenerating.")
            }
        }
    }

    private func sample() {
        guard let playback = model.playback else { return }
        // AVAudioPlayer stops at the end without saying so.
        if playback.isPlaying, playback.duration > 0, playback.currentTime >= playback.duration - 0.05 {
            playback.pause()
        }
        playhead.sample(time: playback.currentTime, duration: playback.duration, isPlaying: playback.isPlaying)
    }

    /// Puts the view on screen on the clipboard as plain text.
    private func copy() {
        let document = model.selectedView.document != nil
        guard let exported = model.export(model.selectedView, as: document ? .markdown : .plainText) else { return }
        let text = document ? MeetingMarkdown.attributed(exported).string : exported
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            copied = false
        }
    }

    @ViewBuilder private func failureDescription(_ step: ProcessingStep?, reason rawReason: String) -> some View {
        let reason = Copy.processingReason(rawReason)
        if model.meeting?.outputs.summary != nil || model.meeting?.summaryMarkdown != nil {
            Text("The saved summary is available. Processing did not finish: \(reason)")
        } else if let step, step < .inferNames || app.settings.settings.summaryService != .mm2t {
            Text("\(Copy.step(step)) failed: \(reason)")
        } else {
            Text("Processing failed: \(reason)")
        }
    }

    @ViewBuilder private var banners: some View {
        if model.canOpenRoom, model.openRoomFailed {
            Banner(icon: "alert-triangle", tone: .danger) { Text("Couldn’t open the host page.") }
        }
        if let job = model.job, job != .completed {
            Banner(icon: "refresh", tone: .info) {
                if case .failed(let step, let reason) = job {
                    failureDescription(step, reason: reason)
                } else {
                    Text(Copy.job(job))
                }
                Spacer()
                if case .failed = job, model.canProcess {
                    PillButton("Retry") { Task { await model.retry() } }
                } else if job.isActive {
                    PillButton("Cancel") { model.cancelProcessing() }
                } else if case .needsSetup = job {
                    PillButton("Open Setup") { MainNavigation.shared.openSetup() }
                }
            }
        } else if case .failed(let step, let reason) = model.meeting?.status {
            Banner(icon: "alert-triangle", tone: .danger) {
                failureDescription(step, reason: reason)
                Spacer()
                if model.canProcess { PillButton("Retry") { Task { await model.retry() } } }
            }
        } else if case .pending = model.meeting?.status {
            Banner(icon: "refresh", tone: .info) {
                Text("This meeting has not been processed.")
                Spacer()
                if model.canProcess { PillButton("Process") { Task { await model.retry() } } }
            }
        }
        if model.isStale {
            Banner(icon: "refresh", tone: .info) {
                Text("Speakers changed since the generated views were written.")
                Spacer()
                PillButton("Regenerate") { confirmRegenerate = true }
                    .disabled(!model.canRegenerate)
            }
        }
        if let failure = model.separationFailure {
            Banner(icon: "user-question", tone: .danger) {
                Text("Speaker separation failed: \(failure)")
                Spacer()
                if model.hasAudio {
                    PillButton("Separate Again…") { confirmReseparate = true }.disabled(!model.canReseparate)
                }
            }
        }
    }
}

/// Brief confirmations that a correction reached the rest of the meeting or the vocabulary.
private struct EditNotices: View {
    let notices: [EditNotice]
    let undo: (EditNotice) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach(notices) { notice in
                let terms = notice.terms.joined(separator: String(localized: ", "))
                HStack(spacing: 8) {
                    Icon(notice.kind == .synced ? "circle-check" : "book-2", size: 16)
                        .foregroundStyle(notice.kind == .synced ? Palette.success : Palette.orange)
                    Text(notice.kind == .synced ? "“\(terms)” updated everywhere" : "“\(terms)” added to vocabulary")
                        .font(Typo.bodyStrong)
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    Button("Undo") { undo(notice) }
                        .buttonStyle(.plain)
                        .font(Typo.bodyStrong)
                        .foregroundStyle(Palette.orange)
                        .padding(.leading, 4)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Palette.panel, in: Capsule())
                .shadow(color: Palette.shadow, radius: 14, y: 4)
                .entrance(from: .bottom, distance: 10)
            }
        }
        .motion(Motion.reveal, value: notices)
    }
}

/// A one-line notice above the content with the action that resolves it.
struct Banner<Content: View>: View {
    enum Tone { case info, danger }

    let icon: String
    let tone: Tone
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 10) {
            Icon(icon, size: 16).foregroundStyle(tone == .danger ? Palette.danger : Palette.orange)
            content
        }
        .font(Typo.body)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(tone == .danger ? Palette.danger.opacity(0.10) : Palette.orangeSoft,
                    in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .entrance(from: .top, distance: 8)
    }
}

private struct TranscriptTranslationSheet: View {
    let app: AppController
    let texts: [String]
    let replacing: Bool
    let cancel: () -> Void
    let openSettings: () -> Void
    let start: (CaptionTarget, CaptionEngine, CaptionLanguage?) -> Void
    @State private var source: CaptionLanguage?
    @State private var targets: [CaptionTarget] = []
    @State private var target: CaptionTarget?

    @State private var appleLanguages: [AppleCaptionLanguage] = []
    @State private var revision = 0
    @State private var preparing = false
    @State private var downloadFailed = false

    private var enabled: Bool { app.settings.settings.translationEnabled }
    private var engine: CaptionEngine { app.settings.settings.captionEngine }
    private var sources: Set<CaptionLanguage> {
        if let source { return [source] }
        return Set(texts.flatMap(TranscriptTranslation.passages).compactMap { CaptionLanguage.of($0) })
    }

    private var missingPack: AppleCaptionLanguage? {
        appleLanguages.first { engine == .apple && $0.target == target && !$0.missingSources.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(enabled ? LocalizedStringKey("Translate transcript") : "Set up translation model").font(Typo.title)
            if enabled {
                HStack {
                    Text("Source language")
                    Spacer()
                    CaptionSourcePicker(engine: engine, selection: $source)
                        .disabled(preparing)
                }
                HStack {
                    Text("Target language")
                    Spacer()
                    Dropdown(label: "Target language", options: targets.map {
                        DropdownOption(id: Optional($0), leading: $0.flag, title: $0.name)
                    }, selection: $target, placeholder: String(localized: "Checking…"))
                    .disabled(preparing)
                }
                if let missingPack, #available(macOS 26, *) {
                    AppleModelDownload(language: missingPack) { revision += 1 }.id([missingPack.identifier] + missingPack.missingSources)
                }
            }
            if downloadFailed { Text("Couldn't download the translation model.").font(Typo.caption).foregroundStyle(Palette.danger) }
            HStack(spacing: 8) {
                if preparing { ProgressView().controlSize(.small) }
                Spacer()
                PillButton("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                if enabled {
                    PillButton(replacing ? "Replace translation" : "Translate transcript", kind: .primary) { preparing = true }
                        .keyboardShortcut(.defaultAction).disabled(preparing || target == nil || missingPack != nil)
                } else {
                    PillButton("Open Settings", kind: .primary, action: openSettings).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22).frame(width: 340)
        .background(Palette.window, in: RoundedRectangle(cornerRadius: Radius.dialog, style: .continuous))
        .shadow(color: Palette.shadow, radius: 24, y: 8)
        .task(id: LanguageRequest(engine: enabled ? engine : nil, source: source, revision: revision)) { await loadTargets() }
        .onChange(of: engine) { source = nil }
        .task(id: preparing) {
            guard preparing, enabled, let target else { return }
            let chosen = engine
            let ready = await app.setup.prepareTranscriptModel(engine: chosen, target: target, sources: sources)
            guard !Task.isCancelled else { return }
            preparing = false
            downloadFailed = !ready
            if ready, enabled, engine == chosen { start(target, chosen, source) }
        }
    }

    private struct LanguageRequest: Equatable {
        let engine: CaptionEngine?
        let source: CaptionLanguage?
        let revision: Int
    }

    private func loadTargets() async {
        let preferred = target ?? app.settings.settings.captionTranslation.target ?? .english
        targets = []
        target = nil
        appleLanguages = []
        downloadFailed = false
        guard enabled else { return }
        switch engine {
        case .apple:
            let languages = await AppleCaptionTranslator.languages(sources: sources.sorted { $0.code < $1.code })
            guard !Task.isCancelled else { return }
            appleLanguages = languages
            targets = languages.map(\.target)
        case .firefox: targets = CaptionTarget.all
        case .hyMT2: targets = CaptionTarget.hyTargets
        }
        target = targets.first(where: { $0 == preferred }) ?? targets.first
    }
}
