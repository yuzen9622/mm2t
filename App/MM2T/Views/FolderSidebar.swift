import MM2TApp
import MM2TCore
import SwiftUI

struct FolderSidebarRow: View {
    let name: String
    let icon: String
    var expanded: Bool?
    var selected = false
    var accepting = false
    var received = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let expanded {
                    Icon("chevron-right", size: 10)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .transaction { if reduce { $0.animation = nil } }
                        .foregroundStyle(Palette.secondary)
                }
                Icon(received ? "check" : icon, size: expanded == nil ? 13 : 16)
                    .foregroundStyle(accepting || received || selected ? Palette.orange : Palette.secondary)
                    .scaleEffect(accepting && !reduce ? 1.12 : 1)
                Text(verbatim: name).lineLimit(1).truncationMode(.tail)
                    .font(expanded == nil ? Typo.caption : selected ? Typo.bodyStrong : Typo.body)
                    .foregroundStyle(selected || accepting ? Palette.text : Palette.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).frame(height: expanded == nil ? 29 : 34)
            .background(accepting || received ? Palette.orangeSoft : selected ? Palette.selected : hovering ? Palette.hover : .clear,
                        in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay { RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Palette.orange.opacity(accepting ? 0.75 : 0), lineWidth: 1.5) }
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable()).onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering).motion(Motion.touch, value: accepting)
        .motion(Motion.select, value: selected).motion(Motion.reveal, value: received)
        .accessibilityLabel(Text(verbatim: name)).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct FolderNameDialog: View {
    let folder: MeetingFolders.Folder?
    let validate: (String) -> Bool
    let save: (String) -> Void
    let dismiss: () -> Void
    @State private var name: String

    init(folder: MeetingFolders.Folder? = nil, validate: @escaping (String) -> Bool = { _ in true }, save: @escaping (String) -> Void, dismiss: @escaping () -> Void) {
        self.folder = folder
        self.validate = validate
        self.save = save
        self.dismiss = dismiss
        _name = State(initialValue: folder?.name ?? "")
    }
    @FocusState private var focused: Bool
    private var cleaned: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(folder == nil ? LocalizedStringKey("New Folder") : "Edit Folder").font(Typo.title)
            FieldBox { TextField("Folder name", text: $name).focused($focused).onSubmit(submit) }
            HStack(spacing: 8) {
                Spacer()
                PillButton("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                PillButton(folder == nil ? "Create" : "Save", kind: .primary, action: submit).keyboardShortcut(.defaultAction).disabled(cleaned.isEmpty || !validate(cleaned))
            }
        }
        .padding(22).frame(width: 340)
        .background(Palette.window)
        .onAppear { focused = true }
    }
    private func submit() { if !cleaned.isEmpty && validate(cleaned) { save(cleaned) } }
}

struct MeetingRowCommand: Identifiable {
    enum Action { case sync, stop, rename, share, delete }
    let row: MeetingRow
    let action: Action
    var id: MeetingID { row.id }
}

struct MeetingCommandSheet: View {
    let app: AppController
    let command: MeetingRowCommand
    let completed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var destination: UUID?
    @State private var shareText: String?
    @State private var error: String?
    @State private var working = false

    init(app: AppController, command: MeetingRowCommand, completed: @escaping () -> Void) {
        self.app = app
        self.command = command
        self.completed = completed
        _title = State(initialValue: command.row.title)
        _destination = State(initialValue: app.folders.folders.first { $0.cloud && app.canDeleteCloudContent(in: $0.id) }?.id)
    }

    private var id: MeetingID { command.row.id }
    private var folder: UUID? { app.folders.folder(of: id) }
    private var cloud: Bool { app.folders.folders.contains { $0.id == folder && $0.cloud } }
    private var heading: LocalizedStringKey {
        switch command.action {
        case .sync: "Sync to Cloud"
        case .stop: "Stop Cloud Sync"
        case .rename: "Rename Meeting"
        case .share: "Share Meeting"
        case .delete: "Delete this meeting?"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(heading).font(Typo.title)
            if command.action == .rename {
                FieldBox { TextField("Rename Meeting", text: $title).onSubmit { if canSubmit { submit() } } }
            } else {
                Text(verbatim: command.row.title).font(Typo.bodyStrong).lineLimit(2)
            }
            switch command.action {
            case .sync:
                Text("Move only this meeting into a cloud folder.")
                let options = app.folders.folders.filter { $0.cloud && app.canDeleteCloudContent(in: $0.id) }
                    .map { DropdownOption(id: Optional($0.id), title: $0.name) }
                Dropdown(label: "Cloud Folder", options: options + [DropdownOption(id: nil, title: String(localized: "New Cloud Folder"))], selection: $destination)
            case .stop:
                Text("Remove the cloud copy and move this meeting to Unfiled on this Mac.")
            case .delete:
                if cloud { Text("This meeting will be deleted from all your devices and the cloud.") }
                else { Text("Both audio tracks and every generated view are removed from this Mac.") }
            case .share:
                if let shareText {
                    ScrollView { Text(verbatim: shareText).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                        .frame(maxHeight: 180)
                } else if error == nil { ProgressView().controlSize(.small) }
            case .rename: EmptyView()
            }
            if let error { Text(verbatim: error).foregroundStyle(Palette.danger) }
            HStack {
                Spacer()
                PillButton("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if command.action == .share {
                    if let shareText { ShareLink(item: shareText, subject: Text(verbatim: command.row.title)) }
                } else {
                    PillButton(submitLabel, kind: command.action == .delete || command.action == .stop ? .danger : .primary, action: submit)
                        .keyboardShortcut(.defaultAction).disabled(!canSubmit)
                }
            }
        }
        .font(Typo.body).padding(22).frame(width: 380).background(Palette.window)
        .dropdownLayer()
        .task {
            guard command.action == .share else { return }
            let detail = app.detail(id, labels: Copy.presentationLabels, playback: nil)
            await detail.load()
            guard let meeting = detail.meeting else { error = detail.errorMessage; return }
            let view: TranscriptView = meeting.summaryMarkdown != nil || meeting.outputs.summary != nil ? .summary : .raw
            shareText = detail.export(view, as: .markdown)
        }
    }

    private var submitLabel: LocalizedStringKey {
        switch command.action {
        case .rename: "Save"
        case .sync: "Sync to Cloud"
        case .stop: "Stop Sync"
        case .delete: "Delete Recording and Transcript"
        case .share: "Share Meeting"
        }
    }

    private var canSubmit: Bool {
        guard !working else { return false }
        switch command.action {
        case .rename: return !app.queue.isBusy(id) && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .sync: return !cloud && app.canMakeCloudFolder
        case .stop: return cloud && app.canDeleteCloudContent(in: folder)
        case .delete: return !app.queue.isBusy(id) && app.canDeleteCloudContent(in: folder)
        case .share: return false
        }
    }

    private func submit() {
        guard canSubmit else { return }
        working = true
        Task { @MainActor in
            defer { working = false }
            switch command.action {
            case .rename:
                do { try await TranscriptEditing(library: app.library).rename(id, to: title) }
                catch { self.error = error.localizedDescription; return }
                await app.meetings.reload()
            case .sync:
                guard app.syncMeeting(id, in: destination, newFolderName: String(localized: "Cloud Meetings")) != nil else {
                    error = app.folders.errorMessage ?? String(localized: "Couldn’t move the meeting.")
                    return
                }
            case .stop:
                guard app.folders.move([id: nil], origin: .manual) else {
                    error = app.folders.errorMessage ?? String(localized: "Couldn’t move the meeting.")
                    return
                }
            case .delete:
                guard await app.meetings.delete(id) else {
                    error = app.meetings.errorMessage ?? String(localized: "Couldn’t delete the meeting.")
                    return
                }
            case .share: return
            }
            completed()
        }
    }
}
