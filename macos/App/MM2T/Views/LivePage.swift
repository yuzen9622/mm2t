import MM2TCore
import MM2TApp
import SwiftUI

/// The recording in progress inside the main window: its clock and controls, and the live
/// transcript with speakers, which follows the newest lines. Collapsing returns to the page underneath; the
/// recording goes on in the capsule.
struct LivePage: View {
    let app: AppController
    let collapse: () -> Void
    @State private var selected = Tab.shared
    private enum Tab: CaseIterable { case shared, transcript }
    @State private var follow = AssistantFollowScroll()
    @State private var showsAssistant = false

    @Environment(\.headerLeadingInset) private var headerLeadingInset

    private var capture: CaptureController { app.capture }
    private var transcript: LiveTranscript { app.capture.transcript }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .background(WindowTitleBar())
            if capture.meters.writeFailed || capture.meters.lowStorage {
                Banner(icon: "alert-triangle", tone: .danger) {
                    if capture.meters.writeFailed {
                        Text("Couldn’t write recording data. Check disk space now. Some audio may be missing.")
                    } else {
                        Text("Low disk space. Free up space now to keep recording and transcribing.")
                    }
                }
                .padding(.horizontal, 16)
            }
            if let collaboration = capture.collaboration, let room = collaboration.room {
                Segmented(options: Tab.allCases, selection: $selected) { tab in
                    switch tab {
                    case .transcript: String(localized: "Live transcript")
                    case .shared: String(localized: "Shared")
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 10)
                if selected == .shared {
                    HStack {
                        Toggle("Auto-update from captions", isOn: Binding(
                            get: { collaboration.automaticUpdates }, set: { collaboration.automaticUpdates = $0 }))
                            .toggleStyle(.switch).controlSize(.small)
                        if collaboration.hostBrowserFailed { Text("Couldn’t open the host page.") }
                        Spacer()
                        PillButton("Open in Browser as Host", icon: "external-link") {
                            Task { await collaboration.openHostBrowser { NSWorkspace.shared.open($0) } }
                        }
                        .disabled(collaboration.openingHostBrowser)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
                    CollabHostView(page: .shared, url: room.hostUrl).id(room.roomId)
                    controls
                } else {
                    transcriptBody
                }
            } else {
                transcriptBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.window)
        .onChange(of: MainNavigation.shared.collaborationRequest) { selected = .shared }
    }

    private var captions: LiveCaptions { capture.captions }

    private var transcriptBody: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 660
            HStack(spacing: 16) {
                VStack(spacing: 0) {
                    if compact {
                        HStack {
                            Spacer()
                            PillButton("AI Assistant", icon: "messages") { showsAssistant = true }
                                .popover(isPresented: $showsAssistant) { assistant.padding(.bottom, 8).frame(width: 356, height: 470).padding(12) }
                        }
                        .padding(.horizontal, 16)
                    }
                    conversation
                    controls
                }
                if !compact {
                    assistant
                        .frame(width: min(460, max(288, geometry.size.width * 0.38)))
                        .padding(.trailing, 16)
                }
            }
            .padding(.bottom, compact ? 10 : 20)
        }
        .task(id: TranslationRequest(lines: linesToTranslate, revision: captions.translationRevision, target: captions.translationTarget)) {
            if captions.translationTarget != nil { await captions.translateLines(linesToTranslate) }
        }
    }

    private var remoteCaptions: Bool {
        guard let target = capture.state.target else { return false }
        return target.mode == .systemOnly
    }
    private var linesToTranslate: [LiveTranscriptLine] {
        guard captions.translationTarget != nil else { return [] }
        let pending = transcript.pendingCaptions(from: captions).filter {
            $0.translation == nil && !captions.awaitingTranslation.contains($0.id)
        }
        return transcript.conversationLines + pending.map(\.line)
    }

    private struct TranslationRequest: Equatable {
        let lines: [LiveTranscriptLine], revision: UUID, target: CaptionTarget?
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(verbatim: capture.state.target?.name ?? String(localized: "Recording"))
                .font(Typo.body).foregroundStyle(Palette.secondary).lineLimit(1)
            Icon("chevron-right", size: 12).foregroundStyle(Palette.muted)
            Text("Live").font(Typo.bodyStrong)
            Spacer(minLength: 4)
            if let meeting = captions.translationSession {
                HStack(spacing: 5) {
                    Toggle("Live translation", isOn: Binding(
                        get: { captions.translationTarget != nil || captions.preparingTranslation },
                        set: { _ in Task { if await app.toggleLiveTranslation() { MainNavigation.shared.openTranslationSettings(for: meeting) } } }
                    ))
                    .toggleStyle(.switch).controlSize(.small).fixedSize()
                    .accessibilityLabel("Live translation")
                    Dropdown<CaptionLanguage?>(label: "Source language", options: [
                        DropdownOption(id: nil, title: String(localized: "Automatic")),
                        DropdownOption(id: CaptionLanguage.traditionalChinese, title: CaptionTarget.traditionalChinese.name),
                        DropdownOption(id: CaptionLanguage.english, title: CaptionTarget.english.name)
                    ], selection: Binding(get: { captions.sourceOverride }, set: { source in
                        Task { await app.setLiveTranslationSource(source, for: meeting) }
                    }))
                    Image(systemName: "arrow.right").foregroundStyle(Palette.secondary).accessibilityHidden(true)
                    CaptionTranslationRow(app: app, setupMeeting: meeting, inlineTarget: true)
                }
                .font(Typo.caption)
                .disabled(!capture.state.isCapturing)
            }
            IconButton("Collapse to Capsule", icon: "arrows-diagonal-minimize-2", action: collapse)
        }
        .padding(.horizontal, 16)
        .padding(.leading, headerLeadingInset + 8)
        .frame(height: 60)
        .zIndex(1)
    }

    @ViewBuilder private var conversation: some View {
        switch transcript.status {
        case .off:
            Spacer()
        case .unavailable(let reason) where transcript.conversationLines.isEmpty && (!captions.isActive || captions.segments.isEmpty && captions.partial.isEmpty):
            VStack(spacing: 8) {
                Icon("messages", size: 28)
                switch reason {
                case .transcription: Text("Live transcript isn’t available with the current transcription service.")
                case .speakers: Text("Live transcript needs the speaker separation model.")
                }
            }
            .font(Typo.body).foregroundStyle(Palette.secondary).padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .listening, .unavailable:
            GeometryReader { geometry in
                let recognizing = !remoteCaptions && transcript.status == .listening
                let bubbles = transcript.displayBubbles(from: captions, recognizing: recognizing)
                if bubbles.isEmpty {
                    VStack(spacing: 10) {
                        Icon("messages", size: 28)
                        if case .unavailable(let reason) = captions.status {
                            Text(verbatim: reason)
                        } else {
                            Text("Listening…")
                        }
                    }
                    .font(Typo.body)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
                    .foregroundStyle(Palette.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    FadingScrollView(ground: Palette.window) {
                        LiveBubbleList(bubbles: bubbles, width: geometry.size.width,
                                       transcript: transcript, people: app.people.rows)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .frame(minHeight: geometry.size.height, alignment: .topLeading)
                        .background(FollowScrollObserver(follow: $follow))
                    }
                    .task { await app.people.reload() }
                    .overlay(alignment: .bottom) {
                        if !follow.follows {
                            PillButton("Jump to Live", icon: "chevron-right") { follow.sent() }
                                .padding(.bottom, 8)
                        }
                    }
                }
            }
        }
    }

    private var assistant: some View {
        LiveAssistantPanel(chat: capture.liveAssistant, ask: app.askLiveAssistant)
            .id(ObjectIdentifier(capture.liveAssistant))
    }

    private var controls: some View {
        LiveRecordingBar(capture: capture)
            .padding(.horizontal, 16).padding(.top, 10)
    }
}
