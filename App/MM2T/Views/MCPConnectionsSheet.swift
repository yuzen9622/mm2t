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
            PillButton("MCP Connections", icon: "plug-connected") { connections = app.makeMCPConnections() }
        }
        .sheet(isPresented: Binding(get: { mbot != nil }, set: { if !$0 { mbot = nil } })) {
            if let mbot { MbotSheet(app: app, model: mbot) { self.mbot = nil } }
        }
        .onChange(of: app.collabAccount?.user?.id) { mbot = nil }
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
    @State private var allowed: Set<Permission> = [.dispatch]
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

    @State private var client = MCPClient.codex
    @State private var page = Page.connect
    @State private var working = false
    @State private var setup: MCPSetup?
    @State private var installed = false
    @State private var setupFailed = false
    @State private var pasted = false
    @State private var manual = false
    @State private var highlighted: MCPClient?

    private enum Page { case connect, permissions, manage }
    private var fixture: URL? {
        #if DEBUG
        AssistantScenarioRunner.fixtureRoot
        #else
        nil
        #endif
    }
    private var direct: Bool { client.executable != nil && (fixture == nil || client == .codex) }
    private var scopeChanged: Bool { allowed != [.dispatch] || access != .own }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                if page != .connect && model.token == nil {
                    PillButton("Back", icon: "chevron-left") { page = .connect }
                }
                Text(page == .permissions ? "Permissions" : page == .manage ? "Manage access" : "MCP Connections")
                    .font(Typo.title)
                Spacer()
                if working || model.busy { ProgressView().controlSize(.small) }
                if page == .connect && !model.grants.isEmpty && model.token == nil && setup == nil {
                    PillButton("Manage access") { page = .manage }
                }
            }
            if manual && model.token != nil {
                Text(verbatim: model.endpoint.absoluteString).textSelection(.enabled).font(Typo.caption)
                Text("Use this server URL and the bearer token in your MCP client. You can only copy the token here. Never paste it into a chat.")
                    .fixedSize(horizontal: false, vertical: true)
                PillButton(copied ? "Copied" : "Copy token", icon: "copy", kind: .primary) { copyToken() }
            } else if let setup {
                HStack(spacing: 12) {
                    Icon(installed ? "circle-check" : "copy", size: 22).foregroundStyle(Palette.success)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: client.rawValue).font(Typo.bodyStrong)
                        Text(installed ? "Setup saved. Open a new conversation to use mm2t." : "Paste the prompt into your agent on this Mac. It does not include a token.")
                            .font(Typo.body).fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card))
                if !installed {
                    PillButton(pasted ? "Copied" : "Copy setup prompt", icon: "copy") { copyPrompt(setup) }
                }
            } else {
                switch page {
                case .connect: connect
                case .permissions:
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            form
                            Divider()
                            DisclosureGroup("Manual setup") {
                                VStack(alignment: .leading, spacing: 10) {
                                    FieldBox { TextField("Client name, e.g. Codex", text: $name) }
                                    PillButton("Create token") {
                                        manual = true
                                        Task { await model.create(name: name, permissions: allowed, folderIds: access.ids) }
                                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf16.count > 80 || model.failed)
                                }.padding(.top, 8)
                            }
                        }.padding(.trailing, 8)
                    }.frame(height: 326)
                case .manage: grants
                }
            }
            if model.failed {
                HStack {
                    Text("Could not update connections. Refresh before trying again.").foregroundStyle(Palette.danger)
                    PillButton("Refresh") { Task { await model.refresh() } }
                }
            } else if setupFailed {
                Text("Couldn’t configure this client. Check its installation or copy the setup prompt.")
                    .foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
                Spacer()
                if page == .connect && model.token == nil && setup == nil {
                    if direct {
                        PillButton("Copy setup prompt", icon: "copy") { start(copy: true) }
                    }
                    PillButton(direct ? "Connect assistant" : "Copy setup prompt", icon: direct ? "plug-connected" : "copy", kind: .primary) {
                        start(copy: !direct)
                    }
                } else if page == .permissions && model.token == nil {
                    PillButton("Done", kind: .primary) { page = .connect }
                }
            }
        }
        .foregroundStyle(Palette.text).font(Typo.body).padding(22).frame(width: 512).background(Palette.window)
        .disabled(model.busy || working).interactiveDismissDisabled(model.busy || working)
        .motion(Motion.select, value: client)
        .task { await model.refresh() }
        .onDisappear { model.forgetToken() }
        .alert("Revoke this connection?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { grant in
            Button("Revoke", role: .destructive) {
                Task {
                    await model.revoke(grant.id)
                    if !model.failed {
                        MCPBridge.remove(id: grant.id, fixture: fixture)
                        if model.grants.isEmpty { page = .connect }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { grant in Text(verbatim: grant.name) }
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose your assistant").font(Typo.bodyStrong)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(MCPClient.allCases, id: \.self) { item in
                    let selected = client == item
                    Button {
                        client = item
                        setupFailed = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(item.brand).resizable().interpolation(.high).scaledToFit().frame(width: 24, height: 24)
                                .accessibilityHidden(true)
                            Text(verbatim: item.rawValue).font(Typo.captionStrong).lineLimit(1).minimumScaleFactor(0.86)
                            Spacer(minLength: 0)
                            if selected { Icon("check", size: 14).foregroundStyle(Palette.orange) }
                        }
                        .padding(.horizontal, 10).frame(height: 54)
                        .background(selected ? Palette.orangeSoft : highlighted == item ? Palette.selected : Palette.card,
                                    in: RoundedRectangle(cornerRadius: Radius.control))
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .buttonStyle(Pressable())
                    .onHover { highlighted = $0 ? item : nil }
                }
            }
            .motion(Motion.touch, value: highlighted)
            if client.viaHermes {
                Text("Connect through Hermes. Choose this model in Hermes.").font(Typo.caption).foregroundStyle(Palette.secondary)
            } else if !direct {
                Text("Use the setup prompt in an agent that supports local MCP servers.").font(Typo.caption).foregroundStyle(Palette.secondary)
            }
            HStack(alignment: .center, spacing: 10) {
                Icon("shield-check", size: 18).foregroundStyle(Palette.secondary)
                Text(verbatim: scopeChanged ? selectionSummary : String(localized: "Connecting or copying grants Mbot dispatch, capture controls and tasks. Only meetings this assistant joins are shared."))
                    .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                PillButton("Permissions") { page = .permissions }
            }
        }
    }

    private var selectionSummary: String {
        let scope: String = switch access {
        case .own: String(localized: "Only meetings this client sends Mbot to")
        case .all: String(localized: "All meetings")
        case .folder(let id): folders.first(where: { $0.id == id })?.name ?? id.uuidString
        }
        return ([scope] + Permission.allCases.filter { allowed.contains($0) }.map(label)).joined(separator: " · ")
    }

    private var grants: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(model.grants) { grant in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: grant.name).font(Typo.bodyStrong)
                            Text(verbatim: details(grant)).font(Typo.caption).foregroundStyle(Palette.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        PillButton("Revoke", kind: .danger) { pending = grant }
                    }
                    Divider()
                }
            }.padding(.trailing, 6)
        }.frame(height: 218)
    }

    private func start(copy: Bool) {
        guard !working, let executable = Bundle.main.executableURL else { return }
        working = true
        manual = false
        setupFailed = false
        Task {
            defer { working = false }
            await model.refresh()
            guard !model.failed else { return }
            let existing = model.reusableID(client: client, permissions: allowed, folderIds: access.ids) { id in
                (try? MCPBridge.load(id: id, fixture: fixture))?.endpoint == model.endpoint
            }
            if existing == nil {
                await model.create(name: client.rawValue, permissions: allowed, folderIds: access.ids)
            }
            guard let id = existing ?? model.issuedID else { return }
            defer { model.forgetToken() }
            let server = MCPSetup(executable: executable, id: id, fixture: fixture)
            do {
                if existing == nil {
                    guard let token = model.token else { return }
                    try MCPBridge(endpoint: model.endpoint, token: token).save(id: id, fixture: fixture)
                }
                if copy { copyPrompt(server) }
                else { installed = await server.install(client, fixture: fixture) }
                guard copy ? pasted : installed else { throw CancellationError() }
                setup = server
            } catch {
                if existing == nil {
                    MCPBridge.remove(id: id, fixture: fixture)
                    await model.revoke(id)
                }
                setupFailed = true
            }
        }
    }

    private func copyPrompt(_ setup: MCPSetup) {
        let board = NSPasteboard.general
        board.clearContents()
        pasted = board.setString(setup.prompt, forType: .string)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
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

private extension MCPClient {
    var brand: String {
        switch self {
        case .codex: "ModelCodex"
        case .claude: "ModelClaude"
        case .hermes: "ModelHermes"
        case .agy: "ModelAntigravity"
        case .grok: "ModelGrok"
        case .deepSeek: "ModelDeepseek"
        }
    }
}
