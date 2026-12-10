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
    @State private var showsGuidance = false
    @State private var retry = 0

    @Environment(\.headerLeadingInset) private var headerLeadingInset

    private var capture: CaptureController { app.capture }
    private var transcript: LiveTranscript { app.capture.transcript }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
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
                            PillButton("Meeting guidance", icon: "messages") { showsGuidance = true }
                                .popover(isPresented: $showsGuidance) { guidance.frame(width: 300, height: 360).padding(12) }
                        }
                        .padding(.horizontal, 16)
                    }
                    conversation
                    controls
                }
                if !compact {
                    guidance
                        .frame(width: min(320, geometry.size.width * 0.31))
                        .padding(.trailing, 16)
                        .padding(.bottom, 12)
                }
            }
        }
        .task(id: GuidanceRequest(lines: guidanceLines, retry: retry)) {
            await app.updateLiveGuidance(for: guidanceLines)
        }
        .task(id: TranslationRequest(lines: linesToTranslate, revision: captions.translationRevision, target: captions.translationTarget)) {
            if captions.translationTarget != nil { await captions.translateLines(linesToTranslate) }
        }
    }

    // For a call the caption stream is the remote track. In a room it may also contain
    // my voice, so only the speaker-attributed turns are eligible for guidance.
    private var remoteCaptions: Bool {
        guard let target = capture.state.target else { return false }
        return target.mode != .inPerson
    }
    private var guidanceLines: [LiveTranscriptLine] {
        let pending = remoteCaptions ? transcript.pendingCaptions(from: captions).suffix(12).map(\.line) : []
        return Array((transcript.lines.suffix(12) + pending).suffix(12))
    }

    private var linesToTranslate: [LiveTranscriptLine] {
        guard captions.translationTarget != nil else { return [] }
        let pending = transcript.pendingCaptions(from: captions).filter {
            $0.translation == nil && !captions.awaitingTranslation.contains($0.id)
        }
        return transcript.conversationLines + pending.map(\.line)
    }

    private struct GuidanceRequest: Equatable { let lines: [LiveTranscriptLine], retry: Int }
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
                    Dropdown(label: "Source language", options: [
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
                let lines = transcript.conversationLines
                let pending = transcript.pendingCaptions(from: captions)
                let tail = transcript.pendingPartial(from: captions)
                if lines.isEmpty && pending.isEmpty && tail.isEmpty {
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
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                                LiveBubble(speaker: line.speaker, appearance: line.appearance, text: line.text,
                                           translation: captions.lineTranslations[line.text], width: geometry.size.width)
                            }
                            ForEach(pending) { caption in
                                LiveBubble(speaker: remoteCaptions || transcript.status != .listening ? caption.line.speaker : nil,
                                           appearance: caption.line.appearance, text: caption.line.text,
                                           translation: caption.translation ?? captions.lineTranslations[caption.line.text], width: geometry.size.width)
                            }
                            if !tail.isEmpty {
                                LiveBubble(speaker: nil, text: tail, translation: tail == captions.partial ? captions.partialTranslation : nil, width: geometry.size.width)
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .frame(minHeight: geometry.size.height, alignment: .bottom)
                        .background(FollowScrollObserver(follow: $follow))
                    }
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

    private var guidance: some View {
        LiveGuidancePanel(guidance: transcript.guidance, available: transcript.status == .listening || (remoteCaptions && captions.isActive),
                          retry: { transcript.guidance.allowRetry(); retry += 1 })
    }

    private var controls: some View {
        LiveRecordingBar(capture: capture)
            .padding(.horizontal, 16).padding(.vertical, 10)
    }
}
