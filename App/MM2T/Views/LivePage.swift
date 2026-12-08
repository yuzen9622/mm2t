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

    @ViewBuilder private var transcriptBody: some View {
        switch transcript.status {
        case .off:
            EmptyView()
        case .unavailable(let reason):
            Group {
                switch reason {
                case .transcription: Text("Live transcript isn’t available with the current transcription service.")
                case .speakers: Text("Live transcript needs the speaker separation model.")
                }
            }
            .foregroundStyle(Palette.secondary)
            .padding(.horizontal, 24)
        case .listening:
            if transcript.lines.isEmpty, tail.isEmpty { listeningPlaceholder } else { transcriptLines }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            switch capture.state {
            case .starting:
                Text("Starting…").font(Typo.heading)
            case .stopping:
                Text("Saving…").font(Typo.heading)
            default:
                if isPaused {
                    Icon("player-pause-filled", size: 13).foregroundStyle(Palette.orange).accessibilityLabel("Paused")
                } else {
                    RecordingDot()
                }
                Text(Duration.seconds(capture.meters.elapsed), format: .time(pattern: .minuteSecond))
                    .font(Typo.heading)
                    .monospacedDigit()
            }
            if let name = capture.state.target?.name {
                Text(verbatim: name).font(Typo.body).foregroundStyle(Palette.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            PillButton(isPaused ? "Resume" : "Pause", icon: isPaused ? "player-play" : "player-pause") {
                Task { if isPaused { await capture.resume() } else { await capture.pause() } }
            }
            .disabled(!capture.state.isCapturing)
            PillButton("Stop", icon: "player-stop") { Task { await capture.stop() } }
                .disabled(!capture.state.isCapturing)
            IconButton("Collapse to Capsule", icon: "arrows-diagonal-minimize-2", action: collapse)
        }
        .padding(.horizontal, 24)
        .padding(.leading, headerLeadingInset)
        .frame(height: 60)
        .zIndex(1)
    }

    /// Captions heard since the last settled line, until the formal lines cover them.
    private var tail: String { transcript.provisional(from: app.capture.captions) }

    private var isPaused: Bool {
        if case .paused = capture.state { true } else { false }
    }

    /// One row per utterance, the speaker above the words, scrolling with the newest line.
    private var transcriptLines: some View {
        FadingScrollView(ground: Palette.window) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(transcript.lines) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: name(of: line.speaker))
                            .font(Typo.captionStrong)
                            .foregroundStyle(line.speaker == .me ? Palette.orange : Palette.secondary)
                        Text(verbatim: line.text)
                            .foregroundStyle(Palette.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !tail.isEmpty {
                    Text(verbatim: tail)
                        .foregroundStyle(Palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(Typo.reading)
            .lineSpacing(Typo.readingLineSpacing)
            .textSelection(.enabled)
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 80)
            .frame(maxWidth: .infinity)
            .background(FollowScrollObserver(follow: $follow))
        }
        .overlay(alignment: .bottom) {
            if !follow.follows {
                // Same as the assistant: following resumes once the view is back at its end.
                PillButton("Jump to Live", icon: "chevron-right") { follow.sent() }
                    .padding(.bottom, 20)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: follow.follows)
    }

    private func name(of speaker: LiveTranscriptLine.Speaker) -> String {
        switch speaker {
        case .me: String(localized: "Me")
        case .person(let name): name
        case .unnamed(let key): String(localized: "Speaker \(transcript.number(of: key))")
        }
    }

    private var listeningPlaceholder: some View {
        VStack(spacing: 10) {
            Icon("messages", size: 30).foregroundStyle(Palette.muted)
            Text("Listening…").foregroundStyle(Palette.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
