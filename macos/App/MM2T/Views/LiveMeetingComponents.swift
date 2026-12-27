import MM2TApp
import MM2TCore
import SwiftUI

struct LiveBubbleList: View {
    let bubbles: [LiveTranscript.Bubble]
    let width: CGFloat
    let transcript: LiveTranscript
    let people: [PersonRow]
    @State private var now = Date.now

    var body: some View {
        let rows = bubbles
        let speakers = transcript.numberedSpeakers
        let deadline = rows.compactMap { $0.speaker == nil ? $0.recognitionDeadline : nil }.filter { $0 > now }.min()
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                let above = index > 0 && row.sameSpeaker(as: rows[index - 1]) && row.isUnidentified(at: now) == rows[index - 1].isUnidentified(at: now)
                let below = index + 1 < rows.count && row.sameSpeaker(as: rows[index + 1]) && row.isUnidentified(at: now) == rows[index + 1].isUnidentified(at: now)
                let options = LiveSpeakerOptions(transcript: transcript, row: row, speakers: speakers, people: people)
                LiveBubble(speaker: row.speaker, unidentified: row.isUnidentified(at: now), speakerNumber: row.speakerNumber, appearance: row.appearance, text: row.text,
                           translation: row.translation, width: width, joinsAbove: above, joinsBelow: below, options: options)
                    .contextMenu { options }
                    .padding(.top, index == 0 ? 0 : (above ? 2 : 14))
            }
        }
        .task(id: deadline) {
            guard let deadline else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            now = .now
        }
    }
}

struct LiveSpeakerOptions: View {
    let transcript: LiveTranscript
    let row: LiveTranscript.Bubble
    let speakers: [LiveTranscript.SpeakerChoice]
    let people: [PersonRow]

    var body: some View {
        Text("This live bubble only").foregroundStyle(.secondary)
        Button("Me") {
            transcript.setSpeaker(people.first(where: { $0.appearance.isUser }).map(LiveTranscript.SpeakerChoice.person) ?? .me, for: row)
        }
        ForEach(speakers, id: \.number) { choice in
            if let number = choice.number {
                Button(String(localized: "Speaker") + " " + String(number)) { transcript.setSpeaker(choice, for: row) }
            }
        }
        Button("New Speaker") { transcript.setSpeaker(transcript.newSpeaker(), for: row) }
        if people.contains(where: { !$0.appearance.isUser }) {
            Divider()
            ForEach(people.filter { !$0.appearance.isUser }) { person in
                Button(person.name) { transcript.setSpeaker(.person(person), for: row) }
            }
        }
        Divider()
        Button("Restore Automatic Speaker") { transcript.setSpeaker(nil, for: row) }
            .disabled(!row.manuallyAssigned)
    }
}

struct LiveBubble: View {
    let speaker: LiveTranscriptLine.Speaker?
    let unidentified: Bool
    let speakerNumber: Int?
    var photo: Data? = nil
    var sharedAudio = false
    var appearance: SpeakerAppearance? = nil
    let text: String
    let translation: String?
    let width: CGFloat
    let joinsAbove: Bool
    let joinsBelow: Bool
    var options: LiveSpeakerOptions? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mine: Bool { speaker == .me }
    private var recognizing: Bool { speaker == nil && !unidentified }
    private var name: String {
        switch speaker {
        case .me: String(localized: "Me")
        case .person(let name): name
        case .unnamed: String(localized: "Speaker") + (speakerNumber.map { " \($0)" } ?? "")
        case nil: String(localized: "Speaker")
        }
    }

    private var badge: some View {
        let fallback: SpeakerAppearance
        switch speaker {
        case .me: fallback = .me
        case .unnamed(let key): fallback = .init(key: key)
        default: fallback = .init(key: name)
        }
        return Avatar(name: name, size: 28, appearance: appearance ?? fallback).accessibilityHidden(true)
    }

    var body: some View {
        TranscriptBubble(mine: mine, width: width, joinsAbove: joinsAbove, joinsBelow: joinsBelow) {
            if sharedAudio {
                Image(systemName: "rectangle.on.rectangle").foregroundStyle(Palette.secondary)
                    .frame(width: 28, height: 28).accessibilityHidden(true)
            } else if let photo, photo.count <= 12000, let image = NSImage(data: photo) {
                Image(nsImage: image).resizable().scaledToFill().frame(width: 28, height: 28)
                    .clipShape(Circle()).accessibilityHidden(true)
            } else if speaker != nil {
                badge
            } else {
                Image(systemName: "waveform").font(.system(size: 17, weight: .light))
                    .foregroundStyle(Palette.secondary).frame(width: 28, height: 28)
                    .background(Palette.tonal, in: Circle()).accessibilityHidden(true)
                    .modifier(RecognitionPulse(active: recognizing && !reduceMotion))
            }
        } header: {
            if let options {
                Menu {
                    options
                } label: {
                    HStack(spacing: 4) {
                        Text(verbatim: name)
                        Image(systemName: options.row.manuallyAssigned ? "pencil" : "chevron.down")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .frame(minHeight: 20).contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .fixedSize()
                .help("Change speaker for this live bubble")
            } else {
                Text(verbatim: name)
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: text).italic(recognizing)
                    .foregroundStyle(recognizing ? Palette.secondary : Palette.text)
                    .contentTransition(.identity)
                if let translation {
                    Text(verbatim: translation).foregroundStyle(Palette.secondary)
                        .padding(.top, 8)
                        .overlay(alignment: .topLeading) { Rectangle().fill(Palette.selected).frame(height: 1) }
                }
            }
            .textSelection(.enabled)
        } controls: {
            EmptyView()
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: mine)
        .accessibilityElement(children: options == nil ? .ignore : .contain)
        .accessibilityLabel(Text(verbatim: options == nil
            ? [name, text, translation].compactMap { $0 }.joined(separator: "\n") : name))
    }
}

struct TranscriptBubble<Badge: View, Header: View, Content: View, Controls: View>: View {
    let mine: Bool
    let width: CGFloat
    let joinsAbove: Bool
    let joinsBelow: Bool
    var fill: Color? = nil
    @ViewBuilder let badge: Badge
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content
    @ViewBuilder let controls: Controls

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if !mine { avatar }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                if !joinsAbove {
                    header.font(Typo.captionStrong).foregroundStyle(Palette.secondary)
                }
                HStack(spacing: 8) {
                    if mine { controls }
                    content
                        .font(Typo.body).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 13).padding(.vertical, 10)
                        .background(fill ?? (mine ? Palette.field : Palette.card), in: UnevenRoundedRectangle(
                            topLeadingRadius: !mine && joinsAbove ? 4 : 18,
                            bottomLeadingRadius: !mine && joinsBelow ? 4 : 18,
                            bottomTrailingRadius: mine && joinsBelow ? 4 : 18,
                            topTrailingRadius: mine && joinsAbove ? 4 : 18
                        ))
                    if !mine { controls }
                }
                .frame(maxWidth: min(740, width * 0.76), alignment: mine ? .trailing : .leading)
            }
            if mine { avatar }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    @ViewBuilder private var avatar: some View {
        if joinsAbove { Color.clear.frame(width: 28, height: 0) } else { badge }
    }
}

private struct RecognitionPulse: ViewModifier {
    let active: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if active {
            content.phaseAnimator([false, true]) { view, dimmed in
                view.opacity(dimmed ? 0.58 : 1)
            } animation: { _ in .easeInOut(duration: 0.95) }
        } else {
            content
        }
    }
}

struct LiveAssistantPanel: View {
    @Bindable var chat: LiveAssistant
    let ask: () -> Void
    @State private var layout = AssistantLayoutState()
    @State private var drag = FilingDragState()
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("AI Assistant", systemImage: "sparkles").font(Typo.captionStrong)
                .foregroundStyle(Palette.secondary).accessibilityAddTraits(.isHeader)
            if chat.shared {
                Text("Everyone in the room can see this conversation.")
                    .font(Typo.caption).foregroundStyle(Palette.secondary)
                if let step = chat.agentStep {
                    Text(verbatim: step).font(Typo.caption).lineLimit(3).help(step)
                }
                Group {
                    switch chat.agentStage {
                    case "reviewing": Text("Checking transcript and workspace…")
                    case "saving": Text("Saving workspace changes…")
                    case "saved": Text("Workspace changes saved.")
                    case "failed": Text("Couldn’t confirm updates. Check the workspace.")
                    case "paused": Text("Automatic updates paused.")
                    case "unchanged": Text("Checked. No changes.")
                    default: EmptyView()
                    }
                }.font(Typo.caption).foregroundStyle(Palette.secondary)
            }
            ZStack(alignment: .topLeading) {
                if layout.active {
                    AssistantCanvas(live: chat) { chat.retryLast(ask: ask) }
                        .opacity(layout.canvasShown ? 1 : 0)
                        .offset(y: reduce || layout.canvasShown ? 0 : 16)
                        .motion(Motion.page, value: layout.canvasShown)
                } else {
                    Text("Ask about a decision, a task, or what you missed.")
                        .font(Typo.body).foregroundStyle(Palette.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .motion(Motion.page, value: layout.active)
            .opacity(layout.visible ? 1 : 0)
            .motion(.easeOut(duration: 0.12), value: layout.visible)
            .overlay(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    Group {
                        if chat.offline { Text("Couldn’t sync with the room. Reconnecting…") }
                        else if !chat.ready { Text("Connecting…") }
                        else if chat.sendFailed { Text("Couldn’t send. Try again shortly.") }
                        else if chat.draft.utf16.count > 2000 { Text("Shorten your question to 2,000 characters.") }
                    }
                    .font(Typo.caption).foregroundStyle(Palette.secondary).background(Palette.window)
                    AssistantComposerBar(draft: $chat.draft, references: .constant([]), live: true,
                        isRunning: chat.isRunning, canSubmit: chat.canSend, submit: ask,
                        stop: chat.stopAnswer, leave: {})
                        .environment(drag)
                }
            }
        }
        .padding(.top, 6)
        .task(id: chat.timeline.turns.isEmpty) {
            await layout.transition(active: !chat.timeline.turns.isEmpty, reduced: reduce)
        }
    }
}

struct LiveRecordingBar: View {
    @State private var cursor: CGPoint?
    let capture: CaptureController

    private var paused: Bool { if case .paused = capture.state { true } else { false } }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        HStack(spacing: 10) {
            switch capture.state {
            case .starting: Text("Starting…")
            case .stopping: Text("Saving…")
            default:
                RecordingMbot(capture: capture, size: 28)
                Text(Duration.seconds(capture.meters.elapsed), format: .time(pattern: .minuteSecond))
                    .monospacedDigit()
            }
            Spacer(minLength: 12)
            PillButton(paused ? "Resume" : "Pause", icon: paused ? "player-play" : "player-pause") {
                Task { if paused { await capture.resume() } else { await capture.pause() } }
            }
            IconButton("Stop", icon: "player-stop", tint: Palette.danger) { Task { await capture.stop() } }
        }
        .disabled(!capture.state.isCapturing)
        .font(Typo.captionStrong).foregroundStyle(Palette.text)
        .padding(.leading, 14).padding(.trailing, 6)
        .frame(minHeight: 50)
        .background {
            RecordingGlow(capture: capture, cursor: cursor)
                .clipShape(shape)
                .allowsHitTesting(false)
        }
        .modifier(PlaybackGlass(shape: shape))
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): cursor = point
            case .ended: cursor = nil
            }
        }
    }
}
