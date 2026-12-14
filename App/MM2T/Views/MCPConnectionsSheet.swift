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
                MCPConnectionsSheet(model: connections) { model.wrappedValue = nil }
            }
        }
        .onChange(of: app.collabAccount?.user?.id) { model.wrappedValue = nil }
    }
}

private struct MCPConnectionsSheet: View {
    let model: MCPConnections
    let dismiss: () -> Void
    @State private var installations: [MCPClient.Installation] = []
    @State private var scanning = true
    @State private var client: MCPClient?
    @State private var managing = false
    @State private var pending: MCPConnections.Grant?
    @State private var working = false
    @State private var setupFailed = false
    private enum CopyKind { case prompt, command }
    @State private var copied: CopyKind?
    @State private var resetCopy: Task<Void, Never>?
    @State private var installed = [MCPClient: UUID]()
    @State private var highlighted: MCPClient?

    private var fixture: URL? {
        #if DEBUG
        AssistantScenarioRunner.fixtureRoot
        #else
        nil
        #endif
    }

    private var direct: MCPClient.Installation? {
        installations.first { $0.id == client && (fixture == nil || $0.id == .codex) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                if managing {
                    PillButton("Back", icon: "chevron-left") { managing = false }
                }
                Text(managing ? "Manage connections" : "MCP Connections").font(Typo.title)
                Spacer()
                if working || model.busy || scanning { ProgressView().controlSize(.small) }
                if !managing && !model.grants.isEmpty {
                    PillButton("Manage connections") { managing = true }
                }
            }
            if managing { grants } else { connect }
            if model.failed {
                HStack {
                    Text("Could not update connections. Refresh before trying again.").foregroundStyle(Palette.danger)
                    PillButton("Refresh") { Task { await model.refresh() } }
                }
            } else if setupFailed && !managing {
                Text("Couldn’t configure this client. Check its installation or copy the setup prompt.")
                    .foregroundStyle(Palette.danger).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
                Spacer()
                if !managing {
                    if client != nil {
                        PillButton(copied == .command ? "Copied" : "Copy command", icon: copied == .command ? "check" : "command",
                                   minWidth: 108) { start(installation: nil, copy: .command) }
                            .motion(Motion.touch, value: copied)
                            .disabled(scanning)
                    }
                    PillButton(copied == .prompt ? "Copied" : "Copy setup prompt", icon: copied == .prompt ? "check" : "copy",
                               kind: direct == nil ? .primary : .ghost, minWidth: 118) {
                        start(installation: nil)
                    }
                    .motion(Motion.touch, value: copied)
                    .disabled(scanning)
                    if let direct {
                        let saved = installed[direct.id] != nil
                        PillButton(saved ? "Connected" : "Connect assistant", icon: saved ? "check" : "plug-connected",
                                   kind: .primary, minWidth: 88) { start(installation: direct) }
                            .disabled(saved)
                    }
                }
            }
        }
        .foregroundStyle(Palette.text).font(Typo.body).padding(22).frame(width: 512).background(Palette.window)
        .disabled(model.busy || working).interactiveDismissDisabled(model.busy || working)
        .motion(Motion.select, value: client)
        .task {
            async let found = MCPClient.installed()
            await model.refresh()
            installations = await found
            client = installations.first?.id
            scanning = false
        }
        .onDisappear { resetCopy?.cancel(); model.forgetToken() }
        .alert("Revoke this connection?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { grant in
            Button("Revoke", role: .destructive) {
                Task {
                    await model.revoke(grant.id)
                    if !model.failed {
                        MCPBridge.remove(id: grant.id, fixture: fixture)
                        installed = installed.filter { $0.value != grant.id }
                        copied = nil
                        if model.grants.isEmpty { managing = false }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { grant in Text(verbatim: grant.name) }
    }

    private var connect: some View {
        VStack(alignment: .leading, spacing: 12) {
            if scanning {
                Text("Finding assistants on this Mac…").foregroundStyle(Palette.secondary).frame(height: 56)
            } else if installations.isEmpty {
                Text("Use the setup prompt in an agent that supports local MCP servers.")
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: min(3, installations.count)), spacing: 8) {
                    ForEach(installations) { item in
                        let selected = client == item.id
                        Button {
                            if !selected {
                                client = item.id
                                setupFailed = false
                                copied = nil
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(item.id.brand).resizable().interpolation(.high).scaledToFit().frame(width: 24, height: 24)
                                    .accessibilityHidden(true)
                                Text(verbatim: item.id.rawValue).font(Typo.captionStrong).lineLimit(1).minimumScaleFactor(0.86)
                                Spacer(minLength: 0)
                                if selected { Icon("check", size: 14).foregroundStyle(Palette.orange) }
                            }
                            .padding(.horizontal, 10).frame(height: 50)
                            .background(selected ? Palette.orangeSoft : highlighted == item.id ? Palette.selected : Palette.card,
                                        in: RoundedRectangle(cornerRadius: Radius.control))
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .buttonStyle(Pressable())
                        .onHover { highlighted = $0 ? item.id : nil }
                    }
                }
                .motion(Motion.touch, value: highlighted)
                if client == .hermes {
                    Text("Choose Grok or DeepSeek in Hermes.").font(Typo.caption).foregroundStyle(Palette.secondary)
                }
            }
            Text("Connecting or copying gives the assistant full access to all meetings, recording, Mbot, public chat, shared rooms and calendars.")
                .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var grants: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(model.grants) { grant in
                    HStack {
                        Text(verbatim: grant.name).font(Typo.bodyStrong)
                        Text(verbatim: String(grant.id.uuidString.prefix(8)).lowercased()).font(Typo.caption)
                            .foregroundStyle(Palette.secondary)
                        if !grant.fullAccess { Text("Limited access").font(Typo.caption).foregroundStyle(Palette.secondary) }
                        Spacer()
                        PillButton("Revoke", kind: .danger) { pending = grant }
                    }
                    Divider()
                }
            }.padding(.trailing, 6)
        }.frame(height: min(CGFloat(model.grants.count) * 56, 218))
    }

    private func start(installation: MCPClient.Installation?, copy: CopyKind = .prompt) {
        guard !working, !scanning, let executable = Bundle.main.executableURL else { return }
        working = true
        setupFailed = false
        Task {
            defer { working = false; model.forgetToken() }
            guard let id = await model.prepareConnection(for: client, isLocal: { id in
                (try? MCPBridge.load(id: id, fixture: fixture))?.endpoint == model.endpoint
            }) else { return }
            let created = model.issuedID == id
            let server = MCPSetup(executable: executable, id: id, fixture: fixture)
            do {
                if created {
                    guard let token = model.token else { return }
                    try MCPBridge(endpoint: model.endpoint, token: token).save(id: id, fixture: fixture)
                }
                if let installation {
                    guard await server.install(installation, fixture: fixture) else { throw CancellationError() }
                    installed[installation.id] = id
                } else {
                    let text: String
                    switch copy {
                    case .prompt: text = server.prompt
                    case .command:
                        guard let command = client?.shellCommand(server) else { throw CocoaError(.fileWriteInvalidFileName) }
                        text = command
                    }
                    let board = NSPasteboard.general
                    board.clearContents()
                    guard board.setString(text, forType: .string) else { throw CocoaError(.fileWriteUnknown) }
                    resetCopy?.cancel()
                    copied = copy
                    resetCopy = Task {
                        do { try await Task.sleep(for: .seconds(2)) } catch { return }
                        copied = nil
                    }
                }
            } catch {
                if created {
                    MCPBridge.remove(id: id, fixture: fixture)
                    await model.revoke(id)
                }
                setupFailed = true
            }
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
        }
    }
}
