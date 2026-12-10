import MM2TApp
import MM2TCore
import SwiftUI

struct LiveBubble: View {
    let speaker: LiveTranscriptLine.Speaker?
    var appearance: SpeakerAppearance? = nil
    let text: String
    let translation: String?
    let width: CGFloat

    private var mine: Bool { speaker == .me }
    private var name: String {
        switch speaker {
        case .me: String(localized: "Me")
        case .person(let name): name
        case .unnamed: String(localized: "Speaker")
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
                if speaker != nil {
                    badge
                } else {
                    Image(systemName: "waveform").font(.system(size: 17, weight: .light))
                        .foregroundStyle(Palette.secondary).frame(width: 28, height: 28)
                        .background(Palette.tonal, in: Circle()).accessibilityHidden(true)
                }
            }
            VStack(alignment: mine ? .trailing : .leading, spacing: 4) {
                Text(verbatim: name).font(Typo.captionStrong).foregroundStyle(Palette.secondary)
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: text).italic(speaker == nil)
                        .foregroundStyle(speaker == nil ? Palette.secondary : Palette.text)
                    if let translation {
                        Text(verbatim: translation).foregroundStyle(Palette.secondary)
                            .padding(.top, 8)
                            .overlay(alignment: .topLeading) { Rectangle().fill(Palette.selected).frame(height: 1) }
                    }
                }
                .font(Typo.body).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 13).padding(.vertical, 10)
                .background(mine ? Palette.field : Palette.card, in: RoundedRectangle(cornerRadius: 13))
                .textSelection(.enabled)
            }
            .frame(maxWidth: min(740, width * 0.76), alignment: mine ? .trailing : .leading)
            if mine { badge }
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [name, text, translation].compactMap { $0 }.joined(separator: "\n")))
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
                RecordingGlow(capture: capture)
            }
            .clipShape(Capsule())
        }
    }
}
