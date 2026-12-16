import AppKit
import MM2TApp
import SwiftUI

struct MbotConnectionsPage: View {
    let app: AppController
    let assistant: AssistantModel
    @State private var connections: MCPConnections?
    @State private var attendances: MbotAttendances?
    @State private var pointer: CGPoint?
    @State private var detail: MCPClient?

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader { EmptyView() }.background(Palette.window).zIndex(1)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if detail == nil {
                            GeometryReader { proxy in
                                let frame = proxy.frame(in: .named("mbot-page"))
                                let target = pointer.map { CGPoint(x: $0.x - frame.midX, y: $0.y - frame.midY) }
                                InteractiveMbot(status: MbotStatus(app: app, assistant: assistant, attendances: attendances),
                                                size: 246, gaze: target)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }.frame(height: 212)
                        }
                        if let connections, let attendances {
                            if detail == nil { MbotMeetingsSection(app: app, model: attendances) }
                            MCPIntegrations(model: connections, bot: MbotStatus(capture: app.capture), detail: $detail) {
                                scroll.scrollTo("mcp", anchor: .bottom)
                            }.id("mcp")
                        } else if let account = app.collabAccount, account.user == nil {
                            VStack(spacing: 14) {
                                Text("Sign in to connect assistants and send Mbot to meetings.").foregroundStyle(Palette.secondary)
                                AccountSignInButtons(account: account)
                                AccountErrorLine(account: account)
                            }.frame(maxWidth: .infinity)
                        } else if app.collabAccount == nil {
                            Text("mm2t plan sign-in is unavailable.").foregroundStyle(Palette.danger)
                        }
                    }
                    .frame(maxWidth: 660).padding(.horizontal, 24).padding(.bottom, 36)
                    .frame(maxWidth: .infinity)
                }
                .onChange(of: detail) { scroll.scrollTo("mcp", anchor: detail == nil ? .bottom : .top) }
            }
            .clipped()
        }
        .coordinateSpace(name: "mbot-page")
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let point): pointer = point
            case .ended: pointer = nil
            }
        }
        .task {
            connections = app.makeMCPConnections()
            attendances = app.makeMbotAttendances()
        }
    }
}

private struct MCPIntegrations: View {
    let model: MCPConnections
    let bot: MbotStatus
    @Binding var detail: MCPClient?
    let revealConnections: () -> Void
    @State private var lastCommand: String?
    @State private var installations: [MCPClient.Installation] = []
    @State private var scanning = true
    @State private var scans = 0
    @State private var pending: UUID?
    @State private var managing = false
    @State private var working = false
    @State private var setupFailed = false
    @State private var copied = false
    @State private var showingAccess = false
    @State private var operation: Task<Void, Never>?
    @State private var highlighted: MCPClient?
    /// nil until the user opens or closes manual setup: open only while there is no working connection.
    @State private var setupChoice: Bool?
    @State private var checks: [UUID: MCPSetup.Check] = [:]
    @State private var checking: Set<UUID> = []
    @State private var cue: MbotReaction?
    /// The check run on opening a page; it celebrates only a connection not yet celebrated.
    @State private var automatic: UUID?
    @MainActor private static var celebrated = Set<UUID>()

    private var fixture: URL? {
        #if DEBUG
        AssistantScenarioRunner.fixtureRoot
        #else
        nil
        #endif
    }

    private var busy: Bool { working || model.busy || scanning || !checking.isEmpty }
    private var visibleGrants: [MCPConnections.Grant] {
        guard let detail else { return model.grants }
        return grants(for: detail)
    }

    private func installation(_ client: MCPClient) -> MCPClient.Installation? {
        installations.first { $0.id == client }
    }

    /// Grants keep the entry's stable name; the page shows what is installed.
    private func title(_ client: MCPClient) -> String {
        installation(client)?.title ?? client.rawValue
    }

    private func grants(for client: MCPClient) -> [MCPConnections.Grant] {
        model.grants.filter { $0.name == client.rawValue }
    }

    private func primaryGrant(_ client: MCPClient) -> MCPConnections.Grant? {
        let matches = grants(for: client)
        return matches.first { checking.contains($0.id) || checks[$0.id] != nil }
            ?? matches.first(where: \.fullAccess) ?? matches.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let detail { clientPage(detail) } else { directory }
            if model.failed || setupFailed {
                HStack {
                    Text("Could not update connections. Refresh before trying again.").foregroundStyle(Palette.danger)
                    PillButton("Refresh") { setupFailed = false; scanning = true }.disabled(busy)
                }
            }
            if !visibleGrants.isEmpty { management }
            if let detail {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 22) { metadata(detail); Spacer(minLength: 0) }
                    VStack(alignment: .leading, spacing: 12) { metadata(detail) }
                }
                .padding(.horizontal, 4).padding(.top, 4)
            }
        }
        .task(id: scanning) {
            guard scanning else { return }
            async let found = MCPClient.installed()
            await model.refresh()
            installations = await found
            checks.removeAll()
            scanning = false
            scans += 1
        }
        // Detect each assistant's connection instead of asking the user to test it. A task of its
        // own: changing `scanning` cancels the one above.
        .task(id: scans) {
            for item in installations {
                guard !Task.isCancelled else { return }
                guard let id = localID(item.id) else { continue }
                // Without an entry to read, this Mac's own setup for the assistant is the connection.
                if item.id.verifiesEntry { await verify(item.id, id: id) } else { checks[id] = .available([]) }
            }
            guard !Task.isCancelled else { return }
            await revokeUnused()
        }
        .onDisappear { operation?.cancel() }
    }

    /// One grant per connection: a full-access grant this Mac holds whose assistant has no entry
    /// for it is revoked. Grants of other Macs, limited grants, failed checks and any grant still
    /// named in the assistant's own file are left alone.
    private func revokeUnused() async {
        let fixture = self.fixture
        let unused = model.grants.filter { grant in
            guard grant.fullAccess, checks[grant.id] == .notConfigured, let client = MCPClient(rawValue: grant.name),
                  (try? MCPBridge.load(id: grant.id, fixture: fixture))?.endpoint == model.endpoint else { return false }
            return MCPSetup.isUnused(grant.id, by: client, fixture: fixture)
        }
        for grant in unused {
            guard !Task.isCancelled, !working else { return }
            await model.revoke(grant.id)
            guard !model.failed else { return }
            MCPBridge.remove(id: grant.id, fixture: fixture)
            checks.removeValue(forKey: grant.id)
            Self.celebrated.remove(grant.id)
        }
    }

    private var management: some View {
        VStack(spacing: 0) {
            Button {
                pending = nil
                managing.toggle()
            } label: {
                HStack(spacing: 8) {
                    Icon("plug-connected", size: 16).foregroundStyle(Palette.secondary)
                    Text("Manage connections").font(Typo.bodyStrong)
                    Spacer()
                    Text(verbatim: "\(visibleGrants.count)").font(Typo.caption).foregroundStyle(Palette.secondary)
                    Icon("chevron-down", size: 15).rotationEffect(.degrees(managing ? 180 : 0))
                }
                .padding(.horizontal, 14).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(Pressable())
            .accessibilityValue(managing ? Text("Expanded") : Text("Collapsed"))
            if managing {
                ForEach(visibleGrants) { grant in
                    Divider().padding(.horizontal, 14)
                    grantRow(grant)
                }
            }
        }
        .background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card))
        .motion(Motion.touch, value: managing)
        .onChange(of: managing) { if managing { revealConnections() } }
    }

    private func grantRow(_ grant: MCPConnections.Grant) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: MCPClient(rawValue: grant.name).map(title) ?? grant.name)
                        .font(Typo.bodyStrong)

                }
                if !grant.fullAccess { Text("Limited access").font(Typo.caption).foregroundStyle(Palette.secondary) }
                status(grant)
            }
            Spacer(minLength: 0)
            if pending == grant.id {
                PillButton("Cancel") { pending = nil }
                PillButton("Confirm", kind: .danger) { revoke(grant.id) }
            } else {
                PillButton("Revoke", kind: .danger) { pending = grant.id }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .disabled(busy)
    }

    private func isVerified(_ grant: MCPConnections.Grant) -> Bool {
        checks[grant.id]?.tools != nil
    }

    @ViewBuilder private func status(_ grant: MCPConnections.Grant?) -> some View {
        Group {
            if let grant, checking.contains(grant.id) {
                ProgressView().controlSize(.mini)
            } else {
                switch grant.flatMap({ checks[$0.id] }) {
                case .available:
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(Palette.success)
                case .disabled:
                    Text("Disabled in Codex").foregroundStyle(Palette.danger)
                case .unavailable:
                    Text("Connection failed").foregroundStyle(Palette.danger)
                case .notConfigured, nil:
                    Text("Not connected")
                }
            }
        }.font(Typo.caption).foregroundStyle(Palette.secondary)
    }

    @ViewBuilder private var directory: some View {
        HStack(spacing: 6) {
            Text(verbatim: "MCP").font(Typo.heading)
            IconButton("Assistant access", icon: "info-circle", tint: Palette.secondary) { showingAccess.toggle() }
                .popover(isPresented: $showingAccess) { access.padding(16).frame(width: 310) }
            Spacer(minLength: 0)
            if busy { ProgressView().controlSize(.small) }
        }
        if scanning {
            Text("Finding assistants on this Mac…").foregroundStyle(Palette.secondary).frame(height: 50)
        } else if installations.isEmpty {
            HStack {
                Text("No compatible assistants found on this Mac.").foregroundStyle(Palette.secondary)
                Spacer()
                PillButton("Refresh") { scanning = true }
            }
        } else {
            section(Text("Applications"), installations.filter { $0.kind == .app })
            section(Text(verbatim: "CLI"), installations.filter { $0.kind == .cli })
        }
    }

    @ViewBuilder private func section(_ heading: Text, _ items: [MCPClient.Installation]) -> some View {
        if !items.isEmpty {
            heading.font(Typo.bodyStrong).foregroundStyle(Palette.secondary).padding(.horizontal, 4).padding(.top, 4)
            VStack(spacing: 0) {
                ForEach(items) { item in
                    if item.id != items.first?.id { Divider().padding(.leading, 56).padding(.trailing, 16) }
                    option(item)
                }
            }
            .background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card))
            .clipShape(RoundedRectangle(cornerRadius: Radius.card))
        }
    }

    private var access: some View {
        Text("Each assistant can read and edit all meetings, rooms and calendars, control recording, send Mbot and post in meeting chat.")
            .font(Typo.body).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func connectButton(_ client: MCPClient) -> some View {
        PillButton("Connect assistant", icon: "plug-connected", kind: .primary) {
            configure(client, direct: true)
        }.disabled(busy)
    }

    /// An app entry shows the installed app's own icon; a CLI shows mm2t's brand mark when it has one.
    @ViewBuilder private func logo(_ client: MCPClient, size: CGFloat) -> some View {
        let app = installation(client)?.app
        Group {
            if let app, installation(client)?.kind == .app {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().interpolation(.high).scaledToFit()
            } else if let brand = client.brand {
                Image(brand).resizable().interpolation(.high).scaledToFit()
            } else if let app {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "terminal").resizable().scaledToFit().padding(size * 0.15).foregroundStyle(Palette.secondary)
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }

    private func option(_ item: MCPClient.Installation) -> some View {
        let client = item.id
        let subtitle = ([client.publisher] + item.companions).joined(separator: " · ")
        return Button {
            reset()
            detail = client
        } label: {
            HStack(spacing: 12) {
                logo(client, size: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.title).font(Typo.bodyStrong)
                    Text(verbatim: subtitle).font(Typo.caption).foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 0)
                status(primaryGrant(client))
                Icon("chevron-right", size: 15).foregroundStyle(Palette.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 60)
            .background(highlighted == client ? Palette.hover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(SegmentPress()).disabled(working)
        .onHover { highlighted = $0 ? client : nil }
        .motion(Motion.touch, value: highlighted)
    }

    private func link(_ client: MCPClient) -> MCPLink {
        let grant = primaryGrant(client)
        if working || grant.map({ checking.contains($0.id) }) == true { return .connecting }
        if let grant, isVerified(grant) { return .connected }
        if setupFailed { return .failed }
        switch grant.flatMap({ checks[$0.id] }) {
        case .unavailable, .disabled: return .failed
        default: return .none
        }
    }

    private func clientPage(_ client: MCPClient) -> some View {
        let grant = primaryGrant(client)
        let state = link(client)
        let verified = state == .connected
        let showsSetup = setupChoice ?? (state == .none || state == .failed)
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 6) {
                IconButton("Back", icon: "chevron-left") {
                    reset()
                    detail = nil
                }.keyboardShortcut(.cancelAction).disabled(working)
                Text(verbatim: "MCP").font(Typo.heading).foregroundStyle(Palette.secondary)
                Spacer(minLength: 0)
            }
            VStack(spacing: 18) {
                HStack(spacing: 0) {
                    logo(client, size: 40).frame(width: 68, height: 68)
                        .background(Palette.tonal, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                    MCPLinkLine(state: state).frame(maxWidth: 150).padding(.horizontal, 6)
                    InteractiveMbot(status: bot, size: 92, base: base(state), cue: cue).frame(width: 68, height: 68)
                }
                VStack(spacing: 5) {
                    Text(verbatim: title(client)).font(Typo.title)
                    headline(client, state: state, grant: grant)
                        .font(Typo.body).foregroundStyle(state == .failed ? Palette.danger : Palette.secondary)
                        .contentTransition(.opacity)
                }
                .motion(Motion.reveal, value: state)
                if state == .none || state == .failed || working { connectButton(client) }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 26).card()
            MCPTerminal(client: client, title: title(client), endpoint: model.endpoint, server: grant.map { _ in "mm2t" },
                        check: grant.flatMap { checks[$0.id] }, testing: grant.map { checking.contains($0.id) } == true)
            VStack(alignment: .leading, spacing: 14) {
                instructions(client, configured: verified)
                Divider()
                Button { setupChoice = !showsSetup } label: {
                    HStack {
                        Text("Manual setup").font(Typo.bodyStrong)
                        Spacer()
                        Icon("chevron-down", size: 15).rotationEffect(.degrees(showsSetup ? 180 : 0))
                    }.frame(minHeight: 32).contentShape(Rectangle())
                }
                .buttonStyle(Pressable())
                .accessibilityValue(showsSetup ? Text("Expanded") : Text("Collapsed"))
                if showsSetup { commandBox(client).entrance(from: .top, distance: 6) }
            }
            .motion(Motion.reveal, value: showsSetup)
            .card()
        }
        .onChange(of: state) { old, new in
            guard new == .connected, old == .connecting, let id = primaryGrant(client)?.id else { return }
            defer { automatic = nil }
            if automatic == id, Self.celebrated.contains(id) { return }
            Self.celebrated.insert(id)
            cue = MbotReaction(state: .done, happy: true, id: (cue?.id ?? 0) + 1)
        }
        .task(id: client) {
            guard let id = localID(client) else { return }
            loadCommand(client, id: id)
            if client.verifiesEntry {
                automatic = id
                await verify(client, id: id)
            }
        }
    }

    /// Mbot mirrors the connection: busy while it is made, lit when it works, an alarm when it fails.
    private func base(_ state: MCPLink) -> MbotReaction {
        switch state {
        case .none: MbotReaction(state: .waiting)
        case .connecting: MbotReaction(state: .working)
        case .connected: MbotReaction(state: .idle)
        case .failed: MbotReaction(state: .blocked)
        }
    }

    @ViewBuilder private func headline(_ client: MCPClient, state: MCPLink, grant: MCPConnections.Grant?) -> some View {
        switch state {
        case .connecting: Text(working ? "Connecting…" : "Checking connection…")
        case .connected:
            let count = grant.flatMap { checks[$0.id]?.tools?.count } ?? 0
            if count > 0 { Text("Connected · \(count) tools") } else { Text("Connected") }
        case .failed:
            if case .disabled = grant.flatMap({ checks[$0.id] }) { Text("Disabled in Codex") } else { Text("Connection failed") }
        case .none: Text("Not connected")
        }
    }

    private func instructions(_ client: MCPClient, configured: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(configured ? "Where to find the tools" : "Connection steps").font(Typo.bodyStrong)
            if !configured {
                if client.isManual {
                    step(1, "Click Connect to copy the command and open Gemini.")
                } else if client.usesCLI { step(1, "Click Connect or run the command below in Terminal.") }
                else { step(1, "Click Connect, or add the configuration below to the config file shown above.") }
            }
            let next = configured ? 1 : 2
            switch client {
            case .codex:
                step(next, "Start a new Codex CLI session and enter /mcp. Look for mm2t.")
                step(next + 1, "In the Codex app, open Settings → MCP servers. Profiles using a custom CODEX_HOME have separate settings.")
            case .claude:
                step(next, "Open Claude Code and check mm2t in /mcp.")
            case .gemini:
                step(next, "Start a new Gemini CLI session and enter /mcp. Look for mm2t.")
            case .geminiApp where !configured:
                step(next, "In Gemini, open Connectors → Custom → Local MCP. Name it mm2t, paste the command, turn on Allow full file access and click Continue.")
            case .geminiApp:
                step(next, "Use mm2t in a Gemini task (⌘.). Chat mode has no MCP tools.")
            default:
                if installation(client)?.kind == .app {
                    step(next, "Quit and reopen \(title(client)). mm2t appears in its MCP servers.")
                } else {
                    step(next, "Restart the assistant and check its MCP tools for mm2t.")
                }
            }
            if client == .hermes {
                Text("Choose Grok or DeepSeek in Hermes.").font(Typo.caption).foregroundStyle(Palette.secondary)
            }
            if configured {
                Text("Ask the assistant to find a decision from your last meeting.")
                    .font(Typo.body).foregroundStyle(Palette.secondary)
            }
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "\(number).").monospacedDigit()
            Text(text).fixedSize(horizontal: false, vertical: true)
        }.font(Typo.body).foregroundStyle(Palette.secondary)
    }

    @ViewBuilder private func metadata(_ client: MCPClient) -> some View {
        publisher(client)
        links(client)
    }

    private func publisher(_ client: MCPClient) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Developer").foregroundStyle(Palette.secondary)
            Label(client.publisher, systemImage: "building.2")
        }.font(Typo.caption).fixedSize()
    }

    @ViewBuilder private func links(_ client: MCPClient) -> some View {
        resource("Website", icon: "globe", address: client.website)
        resource("Documentation", icon: "book", address: client.docs)
    }

    @ViewBuilder private func resource(_ title: LocalizedStringKey, icon: String, address: String) -> some View {
        if let url = URL(string: address), let host = url.host {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).foregroundStyle(Palette.secondary)
                Link(destination: url) { Label(host, systemImage: icon) }.buttonStyle(.plain).help(address)
            }.font(Typo.caption).fixedSize()
        }
    }

    private func commandBox(_ client: MCPClient) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .bottom, spacing: 6) {
                if let lastCommand {
                    Text(verbatim: lastCommand).font(.system(size: Typo.adjusted(12), design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(client.configFile == nil ? "Copy to generate the command for this Mac." : "Copy to generate the configuration for this Mac.")
                        .foregroundStyle(Palette.secondary)
                        .font(Typo.caption).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                IconButton(copied ? "Copied" : client.configFile == nil ? "Copy command" : "Copy configuration", icon: copied ? "check" : "copy",
                           tint: copied ? Palette.success : Palette.secondary) {
                    configure(client, direct: false)
                }.disabled(busy)
            }
            .padding(10).frame(minHeight: 64)
            .background(Palette.window, in: RoundedRectangle(cornerRadius: Radius.row))
            .overlay(RoundedRectangle(cornerRadius: Radius.row).stroke(Palette.secondary.opacity(0.36)))
        }
    }

    private func localID(_ client: MCPClient) -> UUID? {
        model.reusableID(client: client, permissions: Set(MCPConnections.Permission.allCases), folderIds: nil) { id in
            (try? MCPBridge.load(id: id, fixture: fixture))?.endpoint == model.endpoint
        }
    }

    private func loadCommand(_ client: MCPClient, id: UUID) {
        guard let executable = Bundle.main.executableURL else { return }
        lastCommand = client.manualSetup(MCPSetup(executable: executable, id: id, fixture: fixture), fixture: fixture)
    }

    private func verify(_ client: MCPClient, id: UUID) async {
        guard let executable = Bundle.main.executableURL,
              (try? MCPBridge.load(id: id, fixture: fixture))?.endpoint == model.endpoint else {
            checks[id] = .notConfigured
            return
        }
        checking.insert(id)
        defer { checking.remove(id) }
        let setup = MCPSetup(executable: executable, id: id, fixture: fixture)
        let result = await setup.check(client: client, fixture: fixture)
        guard !Task.isCancelled, model.grants.contains(where: { $0.id == id }) else { return }
        checks[id] = result
    }

    private func reset() {
        operation?.cancel()
        copied = false
        setupFailed = false
        lastCommand = nil
        setupChoice = nil
        pending = nil
        managing = false
    }

    private func revoke(_ id: UUID) {
        Task {
            await model.revoke(id)
            if !model.failed {
                MCPBridge.remove(id: id, fixture: fixture)
                pending = nil
                copied = false
                checks.removeValue(forKey: id)
                Self.celebrated.remove(id)
                lastCommand = nil
                if visibleGrants.isEmpty { managing = false }
            }
        }
    }

    private func configure(_ client: MCPClient, direct: Bool) {
        guard !busy, let executable = Bundle.main.executableURL else { return }
        operation?.cancel()
        working = true
        copied = false
        setupFailed = false
        operation = Task {
            let endpoint = model.endpoint
            let fixture = self.fixture
            func local(_ id: UUID) -> Bool {
                (try? MCPBridge.load(id: id, fixture: fixture))?.endpoint == endpoint
            }
            func save(_ id: UUID, _ token: String) throws {
                try MCPBridge(endpoint: endpoint, token: token).save(id: id, fixture: fixture)
            }
            func remove(_ id: UUID) { MCPBridge.remove(id: id, fixture: fixture) }
            if direct, client.isManual {
                // Gemini takes servers only through its own form: copy the command, open the app,
                // then watch its list until the entry appears.
                copied = await model.copyCommands(for: [client], executable: executable, fixture: fixture,
                                                  isLocal: local, save: save, remove: remove) { text in
                    let board = NSPasteboard.general
                    board.clearContents()
                    guard board.setString(text, forType: .string) else { return false }
                    lastCommand = text
                    return true
                }
                setupFailed = !copied
                if copied, let app = installation(client)?.app { NSWorkspace.shared.open(app) }
                working = false
                guard copied, let id = localID(client) else { return }
                for _ in 0..<120 where !Task.isCancelled {
                    if await MCPSetup(executable: executable, id: id, fixture: fixture).check(client: client, fixture: fixture) != .notConfigured {
                        await verify(client, id: id)
                        return
                    }
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
                return
            } else if direct {
                let targets = installations.filter { $0.id == client }
                let installed = await model.connect(targets, executable: executable, fixture: fixture,
                                                    isLocal: local, save: save, remove: remove)
                if installed.contains(client), let id = localID(client), !Task.isCancelled {
                    loadCommand(client, id: id)
                    await verify(client, id: id)
                } else { setupFailed = true }
            } else {
                copied = await model.copyCommands(for: [client], executable: executable, fixture: fixture,
                                                  isLocal: local, save: save, remove: remove) { text in
                    let board = NSPasteboard.general
                    board.clearContents()
                    guard board.setString(text, forType: .string) else { return false }
                    if detail != nil { lastCommand = text }
                    return true
                }
                setupFailed = !copied
            }
            working = false
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }
}

private struct MCPTerminal: View {
    let client: MCPClient
    let title: String
    let endpoint: URL
    let server: String?
    let check: MCPSetup.Check?
    let testing: Bool
    @State private var expanded = false

    private let mint = Color(hex: 0x8CDEBB)
    private let muted = Color(hex: 0xB7B8C0)
    private let peach = Color(hex: 0xFFB58B)
    private var tools: [String] { check?.tools ?? [] }
    private var route: String {
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(endpoint.host?.lowercased() ?? "")
        let destination = local ? String(localized: "Local service on this Mac") : String(localized: "Remote service")
        return title + " → mm2t → " + destination
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ForEach([0xFF625A, 0xFFBF45, 0x35C95A] as [UInt32], id: \.self) { color in
                    Circle().fill(Color(hex: color)).frame(width: 10, height: 10)
                }.accessibilityHidden(true)
                Spacer()
                Text(verbatim: "stdio").foregroundStyle(muted)
            }
            .overlay {
                Label(title, systemImage: "terminal")
                    .font(.system(size: Typo.adjusted(12), weight: .medium))
            }
            .padding(.horizontal, 16).frame(height: 38)
            .background(.white.opacity(0.065))
            Divider().overlay(.white.opacity(0.09))
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Text(verbatim: "❯").bold().foregroundStyle(peach)
                    Text(verbatim: client.inspectionCommand(server))
                        .fontWeight(.semibold).textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 7) {
                    line("Connection path", route)
                    line("Server", server ?? "mm2t")
                    line("Endpoint", endpoint.absoluteString)
                    if let path = client.profilePath { line("Config", path) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Divider().overlay(.white.opacity(0.13))
                if testing {
                    Label("Testing connection…", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(muted)
                } else if !tools.isEmpty {
                    Button { expanded.toggle() } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(mint)
                            Text(verbatim: "tools/list").foregroundStyle(mint)
                            Text("\(tools.count) tools").foregroundStyle(mint)
                            Spacer(minLength: 4)
                            Text(expanded ? "Show less" : "Show all").foregroundStyle(.white)
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        }.frame(minHeight: 26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(Array(tools.prefix(expanded ? tools.count : 3).enumerated()), id: \.offset) { index, tool in
                            HStack(spacing: 10) {
                                Text(verbatim: String(format: "%02d", index + 1)).foregroundStyle(muted)
                                Text(verbatim: tool).textSelection(.enabled)
                            }
                        }
                    }.padding(.leading, 2)
                } else {
                    Group {
                        switch check {
                        case .unavailable: Text("No response from mm2t. Check the endpoint and try again.")
                        case .disabled: Text("Enable this MCP server and its tools in Codex.")
                        case .notConfigured: Text("The assistant has no matching entry for this Mac.")
                        default: Text("Connect to see which tools mm2t returns.")
                        }
                    }.foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
        }
        .font(.system(size: Typo.adjusted(12), design: .monospaced))
        .foregroundStyle(Color(hex: 0xF2F1EF))
        .background(Color(hex: 0x18191D))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.16)))
        .shadow(color: .black.opacity(0.27), radius: 12, y: 7)
        .padding(22)
        .background(LinearGradient(colors: [Color(hex: 0xF3B899), Color(hex: 0xDD8460), Color(hex: 0x9F482F)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .onChange(of: server) { expanded = false }
    }

    private func line(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(muted).frame(width: Typo.adjusted(12) * 5.5, alignment: .leading)
            Text(verbatim: value).foregroundStyle(Color(hex: 0xF2D5BA)).textSelection(.enabled)
        }
    }
}

private extension MCPClient {
    var profilePath: String? {
        switch self {
        case .codex: return "~/.codex/config.toml"
        case .claude:
            if let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] {
                return URL(filePath: root).appending(component: ".claude.json").path
            }
            return "~/.claude.json"
        case .gemini: return "~/.gemini/settings.json"
        case .qwen: return "~/.qwen/settings.json"
        case .grok: return "~/.grok/config.toml"
        case .hermes, .geminiApp: return nil
        default: return configFile.map { "~/" + $0.path }
        }
    }

    func inspectionCommand(_ server: String?) -> String {
        if let file = configFile { return "cat " + (profilePath ?? file.path).replacingOccurrences(of: " ", with: "\\ ") }
        if self == .geminiApp { return "open -b com.google.GeminiMacOS" }
        switch self {
        case .codex: return "env -u CODEX_HOME codex mcp " + (server.map { "get " + $0 } ?? "list")
        case .claude: return "claude mcp " + (server.map { "get " + $0 } ?? "list")
        case .gemini: return "gemini mcp list"
        case .qwen: return "qwen mcp list"
        case .grok: return "grok mcp list"
        default: return "hermes mcp list"
        }
    }

    var publisher: String {
        switch self {
        case .codex: "OpenAI"
        case .claude, .claudeDesktop: "Anthropic"
        case .gemini, .geminiApp, .agy: "Google"
        case .grok: "xAI"
        case .qwen: "Alibaba"
        case .lmstudio: "Element Labs"
        case .hermes: "Nous Research"
        case .cursor: "Anysphere"
        case .vscode: "Microsoft"
        case .windsurf: "Windsurf"
        case .kiro: "Amazon Web Services"
        case .opencode: "SST"
        }
    }

    var website: String {
        switch self {
        case .codex: "https://openai.com/codex/"
        case .claude: "https://claude.com/product/claude-code"
        case .claudeDesktop: "https://claude.ai/download"
        case .gemini: "https://github.com/google-gemini/gemini-cli"
        case .agy: "https://antigravity.google/"
        case .geminiApp: "https://gemini.google.com/"
        case .grok: "https://x.ai/"
        case .qwen: "https://github.com/QwenLM/qwen-code"
        case .lmstudio: "https://lmstudio.ai/"
        case .hermes: "https://hermes-agent.nousresearch.com/"
        case .cursor: "https://cursor.com/"
        case .vscode: "https://code.visualstudio.com/"
        case .windsurf: "https://windsurf.com/"
        case .kiro: "https://kiro.dev/"
        case .opencode: "https://opencode.ai/"
        }
    }

    var docs: String {
        switch self {
        case .codex: "https://developers.openai.com/codex/mcp/"
        case .claude: "https://code.claude.com/docs/en/mcp"
        case .claudeDesktop: "https://modelcontextprotocol.io/docs/develop/connect-local-servers"
        case .gemini: "https://github.com/google-gemini/gemini-cli/blob/main/docs/tools/mcp-server.md"
        case .agy: "https://antigravity.google/docs/mcp/"
        case .geminiApp: "https://support.google.com/gemini/"
        case .grok: "https://docs.grok.com/build/features/mcp-servers"
        case .qwen: "https://github.com/QwenLM/qwen-code"
        case .lmstudio: "https://lmstudio.ai/docs/app/mcp"
        case .hermes: "https://hermes-agent.nousresearch.com/docs/user-guide/features/mcp"
        case .cursor: "https://cursor.com/docs/context/mcp"
        case .vscode: "https://code.visualstudio.com/docs/copilot/customization/mcp-servers"
        case .windsurf: "https://docs.windsurf.com/windsurf/cascade/mcp"
        case .kiro: "https://kiro.dev/docs/mcp/"
        case .opencode: "https://opencode.ai/docs/mcp-servers/"
        }
    }

    /// nil uses the installed app's own icon.
    var brand: String? {
        switch self {
        case .codex: "ModelCodex"
        case .claude, .claudeDesktop: "ModelClaude"
        case .gemini, .geminiApp: "ModelGemini"
        case .hermes: "ModelHermes"
        case .agy: "ModelAntigravity"
        case .grok: "ModelGrok"
        case .qwen: "ModelQwen"
        case .cursor, .vscode, .windsurf, .kiro, .opencode, .lmstudio: nil
        }
    }
}

private enum MCPLink: Equatable { case none, connecting, connected, failed }

/// The assistant and Mbot, joined by the connection: dotted while unknown, pulses while it is
/// being made, solid with a check once tools answer, broken when it fails.
private struct MCPLinkLine: View {
    let state: MCPLink
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduce || state != .connecting)) { clock in
            Canvas { context, size in
                let y = size.height / 2
                func segment(_ from: CGFloat, _ to: CGFloat) -> Path {
                    Path { $0.move(to: CGPoint(x: from, y: y)); $0.addLine(to: CGPoint(x: to, y: y)) }
                }
                let line = segment(2, size.width - 2)
                switch state {
                case .connected:
                    context.stroke(line, with: .color(Palette.success), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                case .failed:
                    let gap: CGFloat = 16
                    for part in [segment(2, size.width / 2 - gap), segment(size.width / 2 + gap, size.width - 2)] {
                        context.stroke(part, with: .color(Palette.danger.opacity(0.7)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                default:
                    context.stroke(line, with: .color(Palette.muted), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [0.5, 7]))
                    guard state == .connecting else { break }
                    let phase = reduce ? 0.5 : clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                    for i in 0..<3 {
                        let t = (phase + Double(i) * 0.12).truncatingRemainder(dividingBy: 1)
                        let x = 4 + (size.width - 8) * t
                        let fade = sin(t * .pi)
                        let r: CGFloat = 3.5 - CGFloat(i) * 0.6
                        context.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                                     with: .color(Palette.orange.opacity(fade)))
                    }
                }
            }
        }
        .frame(height: 28)
        .overlay {
            if state == .connected || state == .failed {
                Image(systemName: state == .connected ? "checkmark" : "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(state == .connected ? Palette.success : Palette.danger, in: Circle())
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
        }
        .motion(Motion.reveal, value: state)
        .accessibilityHidden(true)
    }
}
