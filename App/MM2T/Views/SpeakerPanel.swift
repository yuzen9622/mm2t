import MM2TApp
import MM2TCore
import SwiftUI

struct SpeakerReviewPending: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// Rename, accept a suggestion, merge (stories 37-43). Disabled while the pipeline owns the meeting.
struct SpeakerPanel: View {
    let model: MeetingDetailModel
    let separateAgain: () -> Void
    @State private var renaming: SpeakerRow?
    @State private var showsBackground = false
    @State private var deletingBackground: RemoteSpeaker?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if model.meeting?.hasOnlySharedAudio == true {
                Label("Only screen share audio was detected. There are no speakers to edit.", systemImage: "rectangle.on.rectangle")
                    .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.speakers) { speaker in
                SpeakerRowView(speaker: speaker, appearance: model.appearance(for: speaker.id), others: model.speakers.filter { $0.id != speaker.id && !$0.isMe },
                               canClaim: model.canClaimAsMe(speaker.id),
                               rename: { renaming = speaker },
                               claim: { Task { await model.claimAsMe(speaker.id) } },
                               learn: { Task { await model.learnVoice(of: speaker.id) } },
                               forget: { Task { await model.forgetVoice(of: speaker.id) } },
                               merge: { other in Task { await model.merge(speaker.id, into: other) } },
                               accept: { Task { await model.acceptSuggestion(for: speaker.id) } },
                               delete: { Task { await model.delete(speaker.id) } })
            }
            .preference(key: SpeakerReviewPending.self, value: model.speakers.contains { $0.suggestion != nil })
            if let background = model.meeting?.backgroundSpeakers, !background.isEmpty {
                Button { showsBackground.toggle() } label: {
                    HStack(spacing: 6) {
                        Icon("chevron-down", size: 12)
                            .rotationEffect(.degrees(showsBackground ? 0 : -90))
                            .motion(Motion.touch, value: showsBackground)
                        Text("\(background.count) Background Voices to Review").font(Typo.caption)
                    }
                    .foregroundStyle(Palette.secondary)
                    .frame(height: 24)
                }
                .buttonStyle(.plain)
                if showsBackground {
                    ForEach(background) { speaker in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                if let line = model.meeting?.backgroundUtterances.first(where: { $0.speaker == speaker.id }) {
                                    Text(verbatim: "\(speaker.label) · \(MeetingPresentation.timestamp(line.range.start))").font(Typo.caption)
                                    Text(verbatim: line.text).font(Typo.body).lineLimit(2)
                                } else {
                                    Text(speaker.label).font(Typo.body)
                                }
                            }
                            Spacer()
                            if model.playback != nil, let start = model.meeting?.backgroundPlaybackStart(for: speaker.id) {
                                PillButton("Play", kind: .ghost) { model.play(at: start) }
                            }
                            PillButton("Restore", kind: .ghost) {
                                Task { await model.restoreBackground(speaker.id) }
                            }
                            IconButton("Delete…", icon: "trash") { deletingBackground = speaker }
                        }
                        .frame(minHeight: 28)
                    }
                }
            }
            if model.canReseparate && model.separationFailure == nil {
                PillButton("Separate Again…", kind: .ghost, action: separateAgain)
            }
            if model.isProcessing {
                Text("Speakers can be edited when processing finishes.").font(Typo.caption).foregroundStyle(Palette.secondary)
                    .padding(.top, 6)
            }
        }
        .card()
        .disabled(!model.canEditSpeakers)
        .opacity(model.canEditSpeakers ? 1 : 0.6)
        .motion(Motion.reveal, value: model.speakers.map(\.displayName))
        .confirmationDialog("Delete \(deletingBackground?.label ?? "")?", isPresented: Binding(
            get: { deletingBackground != nil }, set: { if !$0 { deletingBackground = nil } }
        ), titleVisibility: .visible, presenting: deletingBackground) { speaker in
            Button("Delete", role: .destructive) { Task { await model.delete(speaker.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Their lines will be removed from the transcript. The generated views will need regenerating.")
        }
        .sheet(item: $renaming) { speaker in
            RenameSheet(speaker: speaker, people: model.people) { target, learn in
                Task { await model.rename(speaker.id, to: target, learn: learn) }
            }
        }
    }
}

struct SpeakerRowView: View {
    let speaker: SpeakerRow
    let appearance: SpeakerAppearance
    let others: [SpeakerRow]
    var canClaim = false
    let rename: () -> Void
    var claim: () -> Void = {}
    var learn: () -> Void = {}
    var forget: () -> Void = {}
    let merge: (SpeakerID) -> Void
    let accept: () -> Void
    let delete: () -> Void
    @State private var confirmDelete = false
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                Avatar(name: speaker.displayName, appearance: appearance)
                Text(speaker.displayName).font(Typo.bodyStrong).lineLimit(1)
                Spacer(minLength: 4)
                if !speaker.isMe { menu }
            }
            if let suggestion = speaker.suggestion {
                Button(action: accept) {
                    HStack(spacing: 5) {
                        Text(verbatim: "\(suggestion.name)？").font(Typo.captionStrong)
                        Icon("check", size: 12)
                    }
                    .foregroundStyle(Palette.orange)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(Palette.orangeSoft, in: Capsule())
                }
                .buttonStyle(Pressable())
                .help(reason(suggestion))
                .padding(.leading, 35)
                .transition(.scale(scale: 0.9, anchor: .leading).combined(with: .opacity))
            }
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
        .confirmationDialog("Delete \(speaker.displayName)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: delete)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Their lines will be removed from the transcript. The generated views will need regenerating.")
        }
    }

    private var menu: some View {
        Menu {
            Button("Rename…", action: rename)
            if canClaim {
                Button("This Is Me", action: claim)
            }
            if speaker.canLearnVoice {
                Button("Update \(speaker.displayName)'s Voiceprint", action: learn)
            }
            if speaker.canForgetVoice {
                Button("Remove This Meeting from \(speaker.displayName)'s Voiceprint", action: forget)
            }
            Menu("Merge Into") {
                ForEach(others) { other in Button(other.displayName) { merge(other.id) } }
            }
            Divider()
            Button("Delete Speaker…", role: .destructive) { confirmDelete = true }
        } label: {
            Icon("dots", size: 16).foregroundStyle(Palette.secondary).frame(width: 26, height: 26).contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .opacity(hovering ? 1 : 0)
    }

    private func reason(_ suggestion: SpeakerRow.Suggestion) -> String {
        switch suggestion {
        case .voiceprint(_, let similarity):
            String(localized: "Voice similarity \(similarity, format: .percent.precision(.fractionLength(0)))")
        case .inferred(_, let reason):
            reason
        }
    }
}

struct RenameSheet: View {
    let speaker: SpeakerRow
    let people: [Person]
    let commit: (SpeakerEditing.Target, _ learn: Bool) -> Void
    @State private var name = ""
    @State private var learn = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename \(speaker.displayName)").font(Typo.heading)
            HStack(spacing: 8) {
                FieldBox { TextField("Name", text: $name).onSubmit(save) }
                PillButton("Save", kind: .primary, action: save)
                    .disabled(trimmed.isEmpty)
            }
            if !people.isEmpty {
                FadingScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(people) { person in
                            PersonPick(name: person.name, appearance: SpeakerAppearance(person)) {
                                commit(.existing(person.id), learn)
                                dismiss()
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Update voiceprint with this voice", isOn: $learn).toggleStyle(SwitchStyle())
                    .disabled(!speaker.hasVoice)
                if !speaker.hasVoice {
                    Text("This meeting has too little clear speech from them to update a voiceprint.")
                        .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                PillButton("Cancel") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 340)
        .background(Palette.window)
        .foregroundStyle(Palette.text)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    private func save() {
        guard !trimmed.isEmpty else { return }
        commit(.newPerson(name: trimmed), learn)
        dismiss()
    }
}

struct PersonPick: View {
    let name: String
    var appearance: SpeakerAppearance?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Avatar(name: name, appearance: appearance)
                Text(name)
                Spacer()
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .background(hovering ? Palette.hover : .clear, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
    }
}
