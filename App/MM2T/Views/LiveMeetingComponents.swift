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

struct LiveGuidancePanel: View {
    let guidance: LiveGuidance
    let available: Bool
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Meeting guidance", systemImage: "text.bubble").font(Typo.captionStrong)
                .foregroundStyle(Palette.secondary).accessibilityAddTraits(.isHeader)
            FadingScrollView(ground: Palette.window) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(guidance.cards) { card in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(card.kind == .reply ? "Suggested reply" : "Follow-up question")
                                .font(Typo.captionStrong).foregroundStyle(Palette.secondary)
                                .padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Palette.tonal, in: Capsule())
                            Text(verbatim: card.title).font(Typo.bodyStrong)
                            Text(verbatim: card.suggestion).font(Typo.body).lineSpacing(3)
                            Text(verbatim: card.source.text)
                                .italic().font(Typo.caption).lineLimit(3)
                                .padding(.leading, 8)
                                .overlay(alignment: .leading) { Rectangle().fill(Palette.selected).frame(width: 2) }
                                .foregroundStyle(Palette.secondary)
                        }
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14).background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card))
                    }
                    status.font(Typo.caption).foregroundStyle(Palette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.top, 6)
    }

    @ViewBuilder private var status: some View {
        if !available {
            Text("Guidance needs a live transcript.")
        } else {
            switch guidance.status {
            case .waiting: Text("Waiting for a participant to speak…")
            case .updating: HStack { ProgressView().controlSize(.small); Text("Reading the conversation…") }
            case .ready:
                if guidance.cards.isEmpty { Text("No open questions right now.") }
            case .failed, .needsModel:
                VStack(alignment: .leading, spacing: 8) {
                    if guidance.status == .needsModel { Text("Set up a summary model to get meeting guidance.") }
                    else if let error = guidance.providerError { Text(verbatim: error.description) }
                    else { Text("Couldn’t update meeting guidance.") }
                    PillButton("Retry", action: retry)
                }
            }
        }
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
