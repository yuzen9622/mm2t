import MM2TApp
import MM2TCore
import SwiftUI

struct VoiceprintsView: View {
    let model: VoiceprintsModel
    @Binding var editing: PersonRow?
    @State private var deleting: PersonRow?

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader {}
            if let message = model.errorMessage { Text(verbatim: message).foregroundStyle(Palette.danger) }
            if model.rows.isEmpty {
                EmptyState(icon: "users", title: "Name the speakers in a meeting and mm2t starts recognizing their voices.")
            } else {
                FadingScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(model.rows) { person in
                            PersonCard(id: person.id, name: person.name, count: person.voiceprintCount,
                                       channels: person.channels, portraitID: person.portraitID, selectPortrait: { portrait in
                                Task { await model.setPortrait(portrait, for: person.id) }
                            }, edit: { editing = person }, delete: { deleting = person })
                            .transition(.asymmetric(insertion: .offset(y: 10).combined(with: .opacity), removal: .opacity))
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                    .motion(Motion.page, value: model.rows.map(\.id))
                }
            }
        }
        .task { await model.reload() }
        .confirmationDialog("Delete this person?", isPresented: .init(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { person in
            Button("Delete \(person.name) and Their Voiceprints", role: .destructive) { Task { await model.delete(person.id) } }
        } message: { _ in
            Text("Their voiceprints are removed from this Mac. Past meetings show the speaker's letter again.")
        }
    }
}

struct PersonCard: View {
    let id: PersonID
    let name: String
    let count: Int
    let channels: Set<VoiceChannel>
    let portraitID: String?
    let selectPortrait: (String?) -> Void
    @State private var choosingPortrait = false
    let edit: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button { choosingPortrait = true } label: {
                Avatar(name: name, size: 48, appearance: .init(person: id, portraitID: portraitID))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Choose Avatar"))
            .accessibilityValue(Text(verbatim: name))
            .help("Choose Avatar")
            .popover(isPresented: $choosingPortrait) {
                SpeakerPortraitPicker(selected: portraitID) { choice in
                    choosingPortrait = false
                    selectPortrait(choice)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(Typo.bodyStrong).fixedSize(horizontal: false, vertical: true)
                VoiceprintSummary(count: count, channels: channels)
            }
            Spacer(minLength: 0)
                .overlay {
                    GeometryReader { geometry in
                        if geometry.size.width >= 160 {
                            PersonWatermark(id: id)
                        }
                    }
                    .frame(height: 140)
                }
            PillButton("Edit", icon: "pencil", action: edit)
            IconButton("Delete…", icon: "trash", action: delete)
        }
        .card()
        .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
    }
}

struct PersonEditor: View {
    let person: PersonRow
    let model: VoiceprintsModel
    let dismiss: () -> Void
    @State private var name: String
    @State private var portrait: String?
    @State private var saving = false
    @State private var saveError: String?

    init(person: PersonRow, model: VoiceprintsModel, dismiss: @escaping () -> Void) {
        self.person = person
        self.model = model
        self.dismiss = dismiss
        _name = State(initialValue: person.name)
        _portrait = State(initialValue: person.portraitID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Person").font(Typo.title)
            SpeakerPortraitPicker(selected: portrait) { portrait = $0 }
                .frame(maxWidth: .infinity)
            VoiceprintSummary(count: person.voiceprintCount, channels: person.channels)
            VStack(alignment: .leading, spacing: 6) {
                Text("Name").font(Typo.captionStrong)
                FieldBox { TextField("Name", text: $name) }
            }
            if let saveError { Text(verbatim: saveError).font(Typo.caption).foregroundStyle(Palette.danger) }
            HStack {
                Spacer()
                PillButton("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                PillButton("Confirm", kind: .primary, action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .disabled(saving)
        .padding(24)
        .frame(width: 400)
        .background { PersonWatermark(id: person.id) }
        .background(Palette.card)
        .clipShape(RoundedRectangle(cornerRadius: Radius.dialog, style: .continuous))
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            do {
                try await model.editProfile(person.id, name: name, portraitID: portrait)
                dismiss()
            } catch {
                saveError = error.localizedDescription
                saving = false
            }
        }
    }
}

/// How many vectors a person has and where they were heard. A voice known only from the room
/// scores low on a call until it is named there once, so that gap is spelled out.
struct VoiceprintSummary: View {
    let count: Int
    let channels: Set<VoiceChannel>

    var body: some View {
        if count == 0 {
            Text("No voiceprint yet").font(Typo.caption).foregroundStyle(Palette.muted)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("^[\(count) voiceprint](inflect: true)").font(Typo.caption).foregroundStyle(Palette.secondary)
                    if channels.contains(.room) { ChannelTag(title: "In the room") }
                    if channels.contains(.call) { ChannelTag(title: "On calls") }
                }
            }
        }
    }
}

private struct ChannelTag: View {
    let title: LocalizedStringKey

    var body: some View {
        Text(title)
            .font(Typo.captionStrong)
            .foregroundStyle(Palette.orange)
            .padding(.horizontal, 7)
            .frame(height: 18)
            .background(Palette.orangeSoft, in: Capsule())
    }
}
