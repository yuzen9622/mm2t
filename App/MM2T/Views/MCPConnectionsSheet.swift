import AppKit
import MM2TApp
import SwiftUI

/// Available as soon as the account is connected, even before local recording setup.
struct MbotSetupActions: View {
    let app: AppController
    @State private var mbot: MbotAttendances?
    @State private var connections: MCPConnections?

    var body: some View {
        HStack {
            PillButton("Send Mbot to a Meeting", icon: "video") { mbot = app.makeMbotAttendances() }
            PillButton("MCP Connections", icon: "key") { connections = app.makeMCPConnections() }
        }
        .sheet(isPresented: Binding(get: { mbot != nil }, set: { if !$0 { mbot = nil } })) {
            if let mbot { MbotSheet(model: mbot) { self.mbot = nil } }
        }
        .mcpSheet($connections, app: app)
    }
}

extension View {
    func mcpSheet(_ model: Binding<MCPConnections?>, app: AppController) -> some View {
        sheet(isPresented: Binding(get: { model.wrappedValue != nil }, set: { if !$0 { model.wrappedValue = nil } })) {
            if let connections = model.wrappedValue {
                MCPConnectionsSheet(model: connections, folders: app.folders.folders) { model.wrappedValue = nil }
            }
        }
        .onChange(of: app.collabAccount?.user?.id) { model.wrappedValue = nil }
    }
}

private struct MCPConnectionsSheet: View {
    typealias Permission = MCPConnections.Permission
    let model: MCPConnections
    let folders: [MeetingFolders.Folder]
    let dismiss: () -> Void
    @State private var name = ""
    @State private var allowed = Set<Permission>()
    @State private var access = Access.own
    @State private var pending: MCPConnections.Grant?
    @State private var copied = false

    private enum Access: Hashable {
        case own, all, folder(UUID)
        var ids: [UUID]? {
            switch self {
            case .own: []
            case .all: nil
            case .folder(let id): [id]
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("MCP Connections").font(Typo.title)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
            }
            Text(verbatim: model.endpoint.absoluteString).textSelection(.enabled)
                .font(.system(.callout, design: .monospaced)).foregroundStyle(Palette.secondary)
            if model.token != nil {
                Text("Use this server URL and the bearer token in your MCP client. You can only copy the token here. Never paste it into a chat.")
                    .fixedSize(horizontal: false, vertical: true)
                PillButton(copied ? "Copied" : "Copy token", icon: "copy", kind: .primary) { copyToken() }
            } else {
                form
                if !model.grants.isEmpty {
                    Divider()
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(model.grants) { grant in
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: grant.name).font(Typo.bodyStrong)
                                        Text(verbatim: details(grant)).font(Typo.caption).foregroundStyle(Palette.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer()
                                    PillButton("Revoke", kind: .danger) { pending = grant }
                                }
                            }
                        }
                    }.frame(maxHeight: 112)
                }
            }
            if model.failed {
                HStack {
                    Text("Could not update connections. Refresh before trying again.").foregroundStyle(Palette.danger)
                    PillButton("Refresh") { Task { await model.refresh() } }
                }
            }
            HStack {
                Spacer()
                PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
                if model.token == nil {
                    PillButton("Create token", kind: .primary) {
                        Task { await model.create(name: name, permissions: allowed, folderIds: access.ids) }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf16.count > 80 || model.failed)
                }
            }
        }
        .font(Typo.body).padding(22).frame(width: 496).background(Palette.window)
        .disabled(model.busy).interactiveDismissDisabled(model.busy)
        .task { await model.refresh() }
        .onDisappear { model.forgetToken() }
        .alert("Revoke this connection?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { grant in
            Button("Revoke", role: .destructive) { Task { await model.revoke(grant.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { grant in Text(verbatim: grant.name) }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            FieldBox { TextField("Client name, e.g. Codex", text: $name) }
            Picker("Meeting access", selection: $access) {
                Text("Only meetings this client sends Mbot to").tag(Access.own)
                ForEach(folders) { folder in Text(verbatim: folder.name).tag(Access.folder(folder.id)) }
                Text("All meetings").tag(Access.all)
            }
            Text("The client can read meeting content in this selection and may send it to its model. Grant only what it needs.")
                .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(Permission.allCases, id: \.self) { permission in
                Toggle(isOn: Binding(get: { allowed.contains(permission) }, set: { enabled in
                    if enabled { allowed.insert(permission) } else { allowed.remove(permission) }
                    if !allowed.contains(.dispatch) { allowed.remove(.speak) }
                })) { Text(verbatim: label(permission)) }
                .disabled(permission == .speak && !allowed.contains(.dispatch))
            }
            if allowed.contains(.record) && allowed.contains(.edit) && access == .all {
                Text("This combination also allows importing audio into mm2t.").font(Typo.caption)
            }
        }
    }

    private func label(_ permission: Permission) -> String {
        switch permission {
        case .dispatch: String(localized: "Send Mbot, control capture and manage tasks")
        case .speak: String(localized: "Post publicly in meeting chat")
        case .edit: String(localized: "Edit transcripts, tasks, vocabulary and speaker profiles")
        case .record: String(localized: "Start and stop recording on this Mac")
        case .rooms: String(localized: "Create and edit shared rooms")
        case .calendarRead: String(localized: "Read calendar events")
        case .calendarWrite: String(localized: "Create and reschedule calendar events")
        }
    }

    private func details(_ grant: MCPConnections.Grant) -> String {
        let scope = grant.folderIds.map { ids in
            ids.isEmpty ? String(localized: "Only meetings this client sends Mbot to") :
                ids.map { id in folders.first { $0.id == id }?.name ?? id.uuidString }.joined(separator: ", ")
        } ?? String(localized: "All meetings")
        return ([scope] + grant.scopes.filter { $0 != "meetings:read" }.map {
            Permission(rawValue: $0).map(label) ?? $0
        }).joined(separator: " · ")
    }

    private func copyToken() {
        guard let token = model.token else { return }
        let board = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(token, forType: .string)
        item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
        board.clearContents()
        guard board.writeObjects([item]) else { return }
        copied = true
        let change = board.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            if NSPasteboard.general.changeCount == change { NSPasteboard.general.clearContents() }
            copied = false
        }
    }
}
