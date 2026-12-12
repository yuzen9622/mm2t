import MM2TApp
import MM2TCore
import SwiftUI

struct LiveBubbleList: View {
    let bubbles: [LiveTranscript.Bubble]
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var displayed: [LiveTranscript.Bubble]?
    @State private var moving = false

    var body: some View {
        let rows = displayed ?? bubbles
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                let above = index > 0 && row.sameSpeaker(as: rows[index - 1])
                let below = index + 1 < rows.count && row.sameSpeaker(as: rows[index + 1])
                LiveBubble(speaker: row.speaker, speakerNumber: row.speakerNumber, appearance: row.appearance, text: row.text,
                           translation: row.translation, width: width, joinsAbove: above, joinsBelow: below)
                    .padding(.top, index == 0 ? 0 : (above ? 2 : 14))
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: rows.count)
        .onChange(of: bubbles, initial: true) { old, new in
            guard !moving else { return }
            if !reduceMotion, let flight = LiveTranscript.attributionTransition(from: old, to: new) {
                displayed = flight
                moving = true
            } else {
                displayed = new
            }
        }
        .task(id: moving && !reduceMotion) {
            guard moving else { return }
            if !reduceMotion {
                do { try await Task.sleep(for: .seconds(0.42)) } catch { return }
            }
            moving = false
        }
        .onChange(of: moving) { _, active in
            if !active { displayed = bubbles }
        }
    }
}

struct LiveBubble: View {
    let speaker: LiveTranscriptLine.Speaker?
    let speakerNumber: Int?
    var appearance: SpeakerAppearance? = nil
    let text: String
    let translation: String?
    let width: CGFloat
    let joinsAbove: Bool
    let joinsBelow: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mine: Bool { speaker == .me }
    private var name: String {
        switch speaker {
        case .me: String(localized: "Me")
        case .person(let name): name
        case .unnamed: String(localized: "Speaker") + (speakerNumber.map { " \($0)" } ?? "")
        case nil: String(localized: "Recognizing…")
        }
    }

    private var badge: some View {
        let fallback: String
        switch speaker {
        case .me: fallback = SpeakerID.me.rawValue
        case .unnamed(let key): fallback = key
        default: fallback = name
        }
        return Avatar(name: name, size: 28, appearance: appearance ?? .init(key: fallback)).accessibilityHidden(true)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if !mine {
                if joinsAbove {
                    Color.clear.frame(width: 28, height: 0)
                } else if speaker != nil {
                    badge
                } else {
                    Image(systemName: "waveform").font(.system(size: 17, weight: .light))
                        .foregroundStyle(Palette.secondary).frame(width: 28, height: 28)
                        .background(Palette.tonal, in: Circle()).accessibilityHidden(true)
                        .modifier(RecognitionPulse(active: !reduceMotion))
                }
            }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                if !joinsAbove {
                    Text(verbatim: name).font(Typo.captionStrong).foregroundStyle(Palette.secondary)
                        .modifier(RecognitionPulse(active: speaker == nil && !reduceMotion))
                        .id(name)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: text).italic(speaker == nil)
                        .foregroundStyle(speaker == nil ? Palette.secondary : Palette.text)
                        .contentTransition(.identity)
                    if let translation {
                        Text(verbatim: translation).foregroundStyle(Palette.secondary)
                            .padding(.top, 8)
                            .overlay(alignment: .topLeading) { Rectangle().fill(Palette.selected).frame(height: 1) }
                    }
                }
                .font(Typo.body).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 13).padding(.vertical, 10)
                .background(mine ? Palette.field : Palette.card, in: UnevenRoundedRectangle(
                    topLeadingRadius: !mine && joinsAbove ? 4 : 18,
                    bottomLeadingRadius: !mine && joinsBelow ? 4 : 18,
                    bottomTrailingRadius: mine && joinsBelow ? 4 : 18,
                    topTrailingRadius: mine && joinsAbove ? 4 : 18
                ))
                .textSelection(.enabled)
            }
            .frame(maxWidth: min(740, width * 0.76), alignment: mine ? .trailing : .leading)
            if mine {
                if joinsAbove { Color.clear.frame(width: 28, height: 0) } else { badge }
            }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .animation(reduceMotion ? nil : .smooth(duration: 0.42), value: mine)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [name, text, translation].compactMap { $0 }.joined(separator: "\n")))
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
    @State private var follow = AssistantFollowScroll()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("AI Assistant", systemImage: "sparkles").font(Typo.captionStrong)
                .foregroundStyle(Palette.secondary).accessibilityAddTraits(.isHeader)
            if chat.shared {
                Text("Everyone in the room can see this conversation.")
                    .font(Typo.caption).foregroundStyle(Palette.secondary)
            }
            FadingScrollView(ground: Palette.window) {
                VStack(alignment: .leading, spacing: 14) {
                    if chat.turns.isEmpty {
                        Text("Ask about a decision, a task, or what you missed.")
                            .font(Typo.body).foregroundStyle(Palette.secondary)
                    }
                    ForEach(chat.turns) { turn in
                        VStack(alignment: .leading, spacing: 8) {
                            if !turn.author.isEmpty {
                                Text(verbatim: turn.author).font(Typo.captionStrong).foregroundStyle(Palette.secondary)
                            }
                            Text(verbatim: turn.question).font(Typo.bodyStrong)
                                .padding(10).background(Palette.tonal, in: RoundedRectangle(cornerRadius: Radius.card))
                            if let answer = turn.answer {
                                Text(verbatim: answer).font(Typo.body).lineSpacing(3)
                            } else if turn.failed {
                                Text("Couldn’t answer this question.").foregroundStyle(Palette.secondary)
                            } else {
                                HStack { ProgressView().controlSize(.small); Text("Waiting for an answer…") }
                                    .font(Typo.caption).foregroundStyle(Palette.secondary)
                            }
                        }.textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(FollowScrollObserver(follow: $follow))
            }
            Group {
                if chat.offline { Text("Couldn’t sync with the room. Reconnecting…") }
                else if !chat.ready { Text("Connecting…") }
                else if chat.sendFailed { Text("Couldn’t send. Try again shortly.") }
                else if chat.needsModel { Text("Set up a summary model to use the assistant.") }
                else if let error = chat.providerError { Text(verbatim: error.description) }
                else if chat.draft.utf16.count > 2000 { Text("Shorten your question to 2,000 characters.") }
            }
            .font(Typo.caption).foregroundStyle(Palette.secondary)
            HStack(alignment: .bottom, spacing: 4) {
                TextField("Ask about this meeting", text: $chat.draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...5).padding(.vertical, 7)
                    .disabled(chat.sending).onSubmit(submit)
                IconButton("Send", icon: "arrow-up", action: submit).disabled(!chat.canSend)
            }
            .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
            .background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card))
        }
        .padding(.top, 6)
    }

    private func submit() {
        guard chat.canSend else { return }
        follow.sent()
        ask()
    }
}

struct LiveRecordingBar: View {
    @State private var cursor: CGPoint?
    let capture: CaptureController

    private var paused: Bool { if case .paused = capture.state { true } else { false } }

    var body: some View {
        HStack(spacing: 10) {
            switch capture.state {
            case .starting: Text("Starting…")
            case .stopping: Text("Saving…")
            default:
                Circle().fill(paused ? Palette.secondary : Palette.danger).frame(width: 7, height: 7)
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
        .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 5)
        .background {
            ZStack {
                Palette.card
                RecordingGlow(capture: capture, cursor: cursor)
            }
            .clipShape(Capsule())
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): cursor = point
            case .ended: cursor = nil
            }
        }
    }
}
