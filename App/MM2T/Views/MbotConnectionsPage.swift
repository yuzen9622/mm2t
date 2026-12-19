import AppKit
import MM2TApp
import SwiftUI

struct MbotConnectionsPage: View {
    let app: AppController
    let assistant: AssistantModel
    @State private var connections: MCPConnections?
    @State private var attendances: MbotAttendances?
    @State private var pointer: CGPoint?

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader { EmptyView() }.background(Palette.window).zIndex(1)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        GeometryReader { proxy in
                                let frame = proxy.frame(in: .named("mbot-page"))
                                let target = pointer.map { CGPoint(x: $0.x - frame.midX, y: $0.y - frame.midY) }
                                InteractiveMbot(status: MbotStatus(app: app, assistant: assistant, attendances: attendances),
                                                size: 246, gaze: target)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }.frame(height: 212)
                        if let connections, let attendances {
                            MbotAccountGate(model: attendances, dashboard: app.dashboard) { accounts in
                                MbotMeetingsSection(app: app, model: attendances, accounts: accounts)
                            }
                            .padding(.bottom, 10)
                            MCPIntegrations(model: connections, folders: app.folders.folders).id("mcp")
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

/// Both the main page and a direct invitation return here after browser authorization.
struct MbotAccountGate<Content: View>: View {
    let model: MbotAttendances
    var dashboard: DashboardModel?
    var provider: String?
    @ViewBuilder let content: (MbotAttendances.MeetingAccounts) -> Content
    @State private var refresh = 0

    var body: some View {
        VStack(spacing: 10) {
            if let accounts = model.meetingAccounts {
                if provider.map({ accounts.linked.contains($0) }) ?? !accounts.linked.isEmpty {
                    content(accounts)
                } else {
                    let available = accounts.providers.filter { provider == nil || $0 == provider }
                    if available.contains("google") || available.contains("teams") {
                        if provider == nil { Text(verbatim: "Mbot").font(Typo.heading) }
                        Text("Connect the account you use for meetings so Mbot can recognize you.")
                            .font(Typo.body).foregroundStyle(Palette.secondary).multilineTextAlignment(.center)
                        MeetingAccountButtons(model: model, providers: available, dashboard: dashboard)
                        if let error = model.error { Text(verbatim: error).foregroundStyle(Palette.danger) }
                    } else {
                        Text("Meeting account connections are unavailable.").foregroundStyle(Palette.secondary)
                        PillButton("Refresh") { refresh += 1 }
                    }
                }
            } else if model.accountsFailed {
                Text("Couldn’t load meeting accounts.").foregroundStyle(Palette.danger)
                PillButton("Refresh") { refresh += 1 }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: dashboard?.calendarSources.first { $0.kind == .google }?.meetingAccountID) {
            Task { await model.meetAccounts() }
        }
        .task(id: refresh) {
            await model.meetAccounts()
            if model.meetingAccounts?.linked.isEmpty == true { await dashboard?.reloadCalendar() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !model.busy { refresh += 1 }
        }
    }
}

struct MeetingAccountButtons: View {
    let model: MbotAttendances
    let providers: [String]
    var dashboard: DashboardModel?
    @State private var failed = false

    private func connect(_ provider: String) {
        failed = false
        Task {
            guard let url = await model.connectMeet(provider), NSWorkspace.shared.open(url) else {
                failed = true
                return
            }
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            if providers.contains("google") {
                if let dashboard, let google = dashboard.calendarSources.first(where: { $0.kind == .google }), dashboard.canLinkGoogleMeet {
                    PillButton("Connect Google Calendar and Meet", icon: "brand-google", kind: .primary) {
                        Task { await dashboard.connect(.google) }
                    }.disabled(google.connection == .connecting)
                    if let problem = google.problem {
                        Text(verbatim: Copy.calendarProblem(problem, .google)).foregroundStyle(Palette.danger)
                    }
                } else {
                    PillButton("Connect Google Meet", icon: "brand-google", kind: .primary) { connect("google") }
                }
            }
            if providers.contains("teams") {
                PillButton("Connect Microsoft Teams", kind: providers.contains("google") ? .ghost : .primary) { connect("teams") }
            }
            if failed && model.error == nil {
                Text("Couldn’t open the sign-in page.").foregroundStyle(Palette.danger)
            }
        }.disabled(model.busy)
    }
}

/// Combined Google grants already have one row in CalendarSourceList.
/// Keep separately granted meeting connections manageable without duplicating it.
struct MbotConnectionList: View {
    let dashboard: DashboardModel
    let model: MbotAttendances
    let accounts: MbotAttendances.MeetingAccounts
    @State private var removing: MbotAttendances.MeetAccount?

    var body: some View {
        let google = dashboard.calendarSources.first { $0.kind == .google }
        let standalone = accounts.accounts.filter { $0.id != google?.meetingAccountID }
        VStack(alignment: .leading, spacing: 14) {
            CalendarSourceList(model: dashboard)
            if !standalone.isEmpty {
                Divider()
                ForEach(standalone) { account in
                    HStack(spacing: 10) {
                        Icon("video", size: 16).foregroundStyle(Palette.orange)
                            .frame(width: 32, height: 32).background(Palette.orangeSoft, in: Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: account.provider == "google" ? "Google Meet" : "Microsoft Teams").font(Typo.bodyStrong)
                            if accounts.accounts.filter({ $0.provider == account.provider }).count > 1 {
                                Text(verbatim: account.email).font(Typo.caption).foregroundStyle(Palette.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer()
                        PillButton("Disconnect") { removing = account }
                    }
                }
            }
            let remaining = accounts.providers.filter {
                !accounts.linked.contains($0) && ($0 != "google" || !dashboard.canLinkGoogleMeet)
            }
            if !remaining.isEmpty { MeetingAccountButtons(model: model, providers: remaining) }
        }
        .alert("Disconnect this meeting account?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { account in
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) { Task { await model.disconnectMeet(account.id) } }
        } message: { account in Text(verbatim: account.email) }
    }
}

private struct MCPIntegrations: View {
    let model: MCPConnections
    let folders: [MeetingFolders.Folder]
    @State private var detail: MCPClient?
    @State private var lastCommand: String?
    @State private var installations: [MCPClient.Installation] = []
    @State private var scanning = true
    @State private var scans = 0
    @State private var working = false
    @State private var setupFailed = false
    @State private var copied: CopyTarget?
    @State private var showingAccess = false
    @State private var operation: Task<Void, Never>?
    @State private var highlighted: MCPClient?
    @State private var setupTab = SetupTab.prompt
    @State private var revoking: MCPConnections.Grant?
    /// Grants whose credential this Mac holds: only these can be checked, and revoked as unused, here.
    @State private var local: Set<UUID> = []
    @State private var checks: [UUID: MCPSetup.Check] = [:]
    @State private var checking: Set<UUID> = []
    /// Issued for a copied command or prompt the user may not have pasted yet: never revoked as unused.
    @MainActor private static var handedOut = Set<UUID>()

    private var fixture: URL? {
        #if DEBUG
        AssistantScenarioRunner.fixtureRoot
        #else
        nil
        #endif
    }

    private var busy: Bool { working || model.busy || scanning || !checking.isEmpty }
    private func installation(_ client: MCPClient) -> MCPClient.Installation? {
        installations.first { $0.id == client }
    }

    /// Grants keep the entry's stable name; the page shows what is installed.
    private func title(_ client: MCPClient) -> String {
        installation(client)?.title ?? client.rawValue
    }

    private func name(_ grant: MCPConnections.Grant) -> String {
        MCPClient(rawValue: grant.name).map(title) ?? grant.name
    }

    private func grants(for client: MCPClient) -> [MCPConnections.Grant] {
        model.grants.filter { $0.name == client.rawValue }
    }

    /// This Mac's connection to the assistant: a grant held here that the assistant still names.
    private func primaryGrant(_ client: MCPClient) -> MCPConnections.Grant? {
        let mine = grants(for: client).filter { local.contains($0.id) && checks[$0.id] != .notConfigured }
        return mine.first { checks[$0.id]?.tools != nil } ?? mine.first { checking.contains($0.id) } ?? mine.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            directory
            if model.failed || setupFailed {
                HStack {
                    Text("Could not update connections. Refresh before trying again.").foregroundStyle(Palette.danger)
                    PillButton("Refresh") { setupFailed = false; scanning = true }.disabled(busy)
                }
            }
        }
        .sheet(isPresented: Binding(get: { detail != nil }, set: { if !$0 { close() } })) {
            if let detail { clientSheet(detail) }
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
            let fixture = self.fixture
            let endpoint = model.endpoint
            local = Set(model.grants.filter { (try? MCPBridge.load(id: $0.id, fixture: fixture))?.endpoint == endpoint }.map(\.id))
            for grant in model.grants where local.contains(grant.id) {
                guard !Task.isCancelled else { return }
                guard let client = MCPClient(rawValue: grant.name), installation(client) != nil else { continue }
                // Without an entry to read, this Mac's own setup for the assistant is the connection.
                if client.verifiesEntry { await verify(client, id: grant.id) } else { checks[grant.id] = .available([]) }
            }
            guard !Task.isCancelled else { return }
            await claimRecording()
            await revokeUnused()
        }
        .onDisappear { operation?.cancel() }
    }

    /// Recording control runs on one Mac. A working connection held here that names no Mac
    /// records here: its credential and its assistant are both on this Mac.
    private func claimRecording() async {
        for grant in model.grants where local.contains(grant.id) && grant.recordingTarget == .needsSetup && isVerified(grant) {
            guard !Task.isCancelled, !working else { return }
            await model.assignRecordingToThisMac(grant.id)
        }
    }

    /// An authorization exists only while its assistant uses it: a grant this Mac holds whose
    /// assistant no longer names it is revoked. Grants of other devices, failed checks and a command
    /// handed out but not yet pasted are left alone.
    private func revokeUnused() async {
        let fixture = self.fixture
        let unused = model.grants.filter { grant in
            guard local.contains(grant.id), checks[grant.id] == .notConfigured, !Self.handedOut.contains(grant.id),
                  let client = MCPClient(rawValue: grant.name) else { return false }
            return MCPSetup.isUnused(grant.id, by: client, fixture: fixture)
        }
        for grant in unused {
            guard !Task.isCancelled, !working else { return }
            await model.revoke(grant.id)
            guard !model.failed else { return }
            MCPBridge.remove(id: grant.id, fixture: fixture)
            forget(grant.id)
        }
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
        Text("Full access allows reading and editing meetings, rooms and calendars, controlling recording, sending Mbot and posting in meeting chat.")
            .font(Typo.body).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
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
            // The hover highlight sits inside the card with room around it, never edge to edge.
            .padding(.horizontal, 10).padding(.vertical, 7).frame(minHeight: 52)
            .background(highlighted == client ? Palette.hover : Color.clear,
                        in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .padding(.horizontal, 6).padding(.vertical, 4)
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

    private func close() {
        reset()
        detail = nil
    }

    /// A connected assistant shows what it may do and how to disconnect; otherwise the setup steps.
    private func clientSheet(_ client: MCPClient) -> some View {
        let grant = primaryGrant(client)
        let state = link(client)
        let linked = grant.flatMap { checks[$0.id] }.map { $0 != .notConfigured } ?? false
        return VStack(alignment: .leading, spacing: 0) {
            sheetHeader(client)
            if linked, let grant {
                connectedBody(client, grant: grant, state: state)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        step(1, Text("Choose what \(title(client)) can do")) { permissions() }
                        step(2, Text("Add mm2t to \(title(client))")) { addition(client, state: state) }
                        step(3, Text("Check that it works"), detail: hint(client)) { verification(client, state: state, grant: grant) }
                    }
                    .padding(.horizontal, 24).padding(.top, 4).padding(.bottom, 24)
                }
            }
        }
        .frame(width: 500, height: 640)
        .background(Palette.window)
        .background(OutsideClick(action: close))
        .motion(Motion.reveal, value: linked)
        .confirmationDialog(Text("Disconnect \(revoking.map(name) ?? "")?"),
                            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            presenting: revoking) { grant in
            Button("Disconnect", role: .destructive) { revoke(grant.id) }
        }
        .onChange(of: state) { old, new in
            if old == .connected || new == .connected { reloadCommand(client) }
        }
        .onChange(of: model.selectedPermissions) { reloadCommand(client) }
        // Opening the sheet only reads what the page already detected; checking again is the user's call.
        .task(id: client) { reloadCommand(client) }
        // A pasted prompt or command connects outside mm2t: watch for the entry while the sheet waits.
        .task(id: state == .none ? client.rawValue : nil) {
            guard state == .none, client.verifiesEntry, let executable = Bundle.main.executableURL else { return }
            for _ in 0..<100 {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard !busy, let id = localID(client) else { continue }
                if await MCPSetup(executable: executable, id: id, fixture: fixture).check(client: client, fixture: fixture) != .notConfigured {
                    await verify(client, id: id)
                    return
                }
            }
        }
    }

    private func sheetHeader(_ client: MCPClient) -> some View {
        HStack(alignment: .top, spacing: 14) {
            logo(client, size: 30).frame(width: 52, height: 52)
                .background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.tonal, lineWidth: 1))
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title(client)).font(Typo.title)
                if let url = URL(string: client.website), let host = url.host {
                    Link(destination: url) { Text(verbatim: host.replacingOccurrences(of: "www.", with: "")) }
                        .buttonStyle(.plain).font(Typo.caption).foregroundStyle(Palette.secondary)
                }
            }
            Spacer(minLength: 8)
            IconButton("Close", icon: "x", tint: Palette.secondary) { close() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 20)
    }

    private func connectedBody(_ client: MCPClient, grant: MCPConnections.Grant, state: MCPLink) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                lastUse(client, grant: grant, state: state)
                Divider().frame(height: 36).padding(.horizontal, 16)
                stat(Text("Connected"), grant.created.map { Text($0, format: .dateTime.month().day()) } ?? Text(verbatim: "—"))
                Divider().frame(height: 36).padding(.horizontal, 16)
                stat(Text("Via"), Text("Local MCP"))
            }
            Text("Can access").font(Typo.caption).foregroundStyle(Palette.secondary).padding(.top, 22).padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Ability.allCases.filter { $0.isGranted(by: Set(grant.scopes)) }, id: \.self) { ability in
                        Divider()
                        accessRow(ability == .record && grant.recordingTarget != .thisMac ? Text("Control recording") : ability.title)
                    }
                    ForEach(folders.filter { grant.folderIds?.contains($0.id) == true }) { folder in
                        Divider()
                        accessRow(Text(verbatim: folder.name), icon: "folder")
                    }
                }
            }
            Spacer(minLength: 12)
            Button { revoking = grant } label: {
                Text("Disconnect").font(Typo.bodyStrong).foregroundStyle(Palette.danger)
                    .frame(maxWidth: .infinity).frame(height: 38)
                    .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.tonal, lineWidth: 1.5))
                    .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            }
            .buttonStyle(Pressable()).disabled(busy)
            Text("\(title(client)) loses access to mm2t immediately.")
                .font(Typo.caption).foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity).padding(.top, 10)
        }
        .padding(.horizontal, 24).padding(.bottom, 22)
    }

    /// When the assistant last called a tool. A failed connection says so here, with the one way to check again.
    private func lastUse(_ client: MCPClient, grant: MCPConnections.Grant, state: MCPLink) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Last used").font(Typo.caption).foregroundStyle(Palette.secondary)
            HStack(spacing: 6) {
                switch state {
                case .connecting:
                    ProgressView().controlSize(.mini)
                    Text("Checking connection…").foregroundStyle(Palette.secondary)
                case .failed:
                    headline(client, state: state, grant: grant).foregroundStyle(Palette.danger)
                    Button { Task { await verify(client, id: grant.id) } } label: {
                        Icon("refresh", size: 13).foregroundStyle(Palette.secondary).frame(width: 20, height: 20).contentShape(Circle())
                    }
                    .buttonStyle(Pressable()).disabled(busy)
                    .help(Text("Check again")).accessibilityLabel(Text("Check again"))
                default:
                    if let used = grant.lastUsed { Text(used, format: .relative(presentation: .named)) } else { Text("Not used yet") }
                }
            }
            .font(Typo.bodyStrong).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stat(_ label: Text, _ value: Text) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            label.font(Typo.caption).foregroundStyle(Palette.secondary)
            value.font(Typo.bodyStrong)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func accessRow(_ label: Text, icon: String = "check") -> some View {
        HStack(spacing: 10) {
            Icon(icon, size: 14)
            label.font(Typo.body)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 40)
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

    private func step<Content: View>(_ number: Int, _ heading: Text, detail: Text? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(verbatim: "\(number)").font(Typo.captionStrong).monospacedDigit()
                .frame(width: 26, height: 26).background(Palette.tonal, in: Circle())
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    heading.font(Typo.heading)
                    if let detail {
                        detail.font(Typo.body).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(minHeight: 26)
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Step 1, access

    private var accessLevel: AccessLevel {
        model.recordingOnly ? .recording : model.readOnly ? .readOnly : .full
    }

    /// The access a new connection asks for.
    @ViewBuilder private func permissions() -> some View {
        Segmented(options: AccessLevel.allCases, selection: Binding(get: { accessLevel }, set: { level in
            model.recordingOnly = level == .recording
            model.readOnly = level == .readOnly
        }), title: \.title).fixedSize().disabled(busy)
        if accessLevel == .full && model.folderID == nil {
            Toggle("Allow this agent to receive private Mbot requests and meeting context", isOn: Binding(get: { model.allowPrivateRequests }, set: { model.allowPrivateRequests = $0 })).disabled(busy)
            Toggle("Continuous reading", isOn: Binding(get: { model.allowContinuous }, set: { model.allowContinuous = $0 })).disabled(busy)
        }
        let permissions = model.selectedPermissions
        chips((permissions == [.record] ? [] : ["meetings:read"]) + permissions.map(\.rawValue), folderIds: nil, recordsHere: true)
    }

    /// What the assistant may do, one chip per ability.
    private func chips(_ scopes: [String], folderIds: [UUID]?, recordsHere: Bool) -> some View {
        let granted = Set(scopes)
        return FlowLayout(spacing: 6) {
            ForEach(Ability.allCases.filter { $0.isGranted(by: granted) }, id: \.self) { ability in
                chip(ability == .record && !recordsHere ? Text("Control recording") : ability.title)
            }
            ForEach(folders.filter { folderIds?.contains($0.id) == true }) { folder in
                chip(Text(verbatim: folder.name), icon: "folder")
            }
        }
        .motion(Motion.reveal, value: scopes)
    }

    private func chip(_ label: Text, icon: String = "check", on: Bool = true) -> some View {
        HStack(spacing: 5) {
            Icon(icon, size: 13)
            label.font(Typo.caption)
        }
        .foregroundStyle(on ? Palette.text : Palette.secondary)
        .padding(.horizontal, 10).frame(height: 28)
        .background(on ? Palette.tonal : .clear, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
        .overlay {
            if !on {
                RoundedRectangle(cornerRadius: Radius.row, style: .continuous).strokeBorder(Palette.tonal, lineWidth: 1.5)
            }
        }
    }

    // MARK: Step 2, setup

    @ViewBuilder private func addition(_ client: MCPClient, state: MCPLink) -> some View {
        if installation(client)?.kind == .cli {
            Segmented(options: SetupTab.allCases, selection: $setupTab, title: \.title).fixedSize()
            switch setupTab {
            case .prompt:
                Text("Paste this into \(title(client)).").font(Typo.body).foregroundStyle(Palette.secondary)
                codeBox(lastCommand.map { prompt(client, command: $0) } ?? prompt(client, command: nil), target: .prompt) {
                    configure(client, direct: false, as: .prompt)
                }
            case .manual:
                Text("Run this in Terminal.").font(Typo.body).foregroundStyle(Palette.secondary)
                codeBox(lastCommand, target: .command) { configure(client, direct: false, as: .command) }
                if state != .connected {
                    PillButton("Run for me", icon: "player-play") { configure(client, direct: true) }.disabled(working)
                }
            }
        } else {
            if client.isManual {
                Text("In Gemini, open Connectors → Custom → Local MCP. Name it mm2t, paste the command, turn on Allow full file access and click Continue.")
                    .font(Typo.body).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if state != .connected { addButton(client, state: state) }
            if state != .connected {
                Text(client.configFile == nil ? "Or copy the command" : "Or copy the configuration")
                    .font(Typo.body).foregroundStyle(Palette.secondary).padding(.top, 4)
            }
            codeBox(lastCommand, target: .command) { configure(client, direct: false, as: .command) }
        }
    }

    private func addButton(_ client: MCPClient, state: MCPLink) -> some View {
        Button { configure(client, direct: true) } label: {
            HStack(spacing: 8) {
                if working { ProgressView().controlSize(.mini).tint(.white) } else { logo(client, size: 18) }
                Text("Add to \(title(client))").font(Typo.captionStrong(size: 13))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 36)
            .background(Palette.orange, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .buttonStyle(Pressable())
        .disabled(working)
    }

    /// A copyable block. Without text the copy creates it: the grant is issued only when needed.
    private func codeBox(_ text: String?, target: CopyTarget, copy: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if let text {
                    Text(verbatim: text).font(.system(size: Typo.adjusted(12), design: .monospaced)).textSelection(.enabled)
                } else {
                    Text("Copy to create the command for this Mac.").font(Typo.caption).foregroundStyle(Palette.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            let done = copied == target
            Button(action: copy) {
                Icon(done ? "check" : "copy", size: 15)
                    .foregroundStyle(done ? Palette.success : Palette.text)
                    .frame(width: 30, height: 30)
                    .background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            }
            .buttonStyle(Pressable()).disabled(busy)
            .help(done ? Text("Copied") : Text("Copy"))
            .accessibilityLabel(done ? Text("Copied") : Text("Copy"))
        }
        .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 10)
        .background(Palette.tonal, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }

    private func prompt(_ client: MCPClient, command: String?) -> String {
        let lead = String(localized: "Add the mm2t MCP server to \(title(client)): run the command below, then check that mm2t is listed in /mcp.")
        return command.map { lead + "\n\n" + $0 } ?? lead
    }

    // MARK: Step 3, check

    private func hint(_ client: MCPClient) -> Text {
        switch client {
        case .codex: Text("Start a new Codex CLI session and enter /mcp. Look for mm2t.")
        case .claude: Text("Open Claude Code and check mm2t in /mcp.")
        case .gemini: Text("Start a new Gemini CLI session and enter /mcp. Look for mm2t.")
        case .geminiApp: Text("Use mm2t in a Gemini task (⌘.). Chat mode has no MCP tools.")
        default:
            installation(client)?.kind == .app
                ? Text("Quit and reopen \(title(client)). mm2t appears in its MCP servers.")
                : Text("Restart the assistant and check its MCP tools for mm2t.")
        }
    }

    @ViewBuilder private func verification(_ client: MCPClient, state: MCPLink, grant: MCPConnections.Grant?) -> some View {
        let request = String(localized: "Find the decisions from my last meeting.")
        codeBox(request, target: .request) { copy(request, as: .request) }
        statusLine(client, state: state, grant: grant)
    }

    private func statusLine(_ client: MCPClient, state: MCPLink, grant: MCPConnections.Grant?) -> some View {
        HStack(spacing: 10) {
            switch state {
            case .connecting:
                ProgressView().controlSize(.mini)
                Text(working ? "Connecting…" : "Checking connection…")
            case .connected:
                Circle().fill(Palette.success).frame(width: 8, height: 8)
                let count = grant.flatMap { checks[$0.id]?.tools?.count } ?? 0
                if count > 0 { Text("Connected · \(count) tools") } else { Text("Connected") }
            case .failed:
                Circle().fill(Palette.danger).frame(width: 8, height: 8)
                headline(client, state: state, grant: grant).foregroundStyle(Palette.danger)
                Spacer(minLength: 8)
                if let grant {
                    PillButton("Check again", icon: "refresh") { Task { await verify(client, id: grant.id) } }.disabled(busy)
                }
            case .none:
                Circle().fill(Palette.muted).frame(width: 8, height: 8)
                Text("Waiting for \(title(client)) to connect")
            }
            Spacer(minLength: 0)
        }
        .font(Typo.body).foregroundStyle(Palette.secondary)
        .padding(.horizontal, 14).frame(minHeight: 44)
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.tonal, lineWidth: 1.5))
        .motion(Motion.reveal, value: state)
    }

    private func localID(_ client: MCPClient) -> UUID? {
        model.reusableID(client: client, permissions: model.selectedPermissions, folderIds: model.selectedFolderIDs) { id in
            (try? MCPBridge.load(id: id, fixture: fixture))?.endpoint == model.endpoint
        }
    }

    private func loadCommand(_ client: MCPClient, id: UUID) {
        guard let executable = Bundle.main.executableURL else { return }
        lastCommand = client.manualSetup(MCPSetup(executable: executable, id: id, fixture: fixture), fixture: fixture)
    }

    /// The command shown is the connection's own once connected, else the one for the chosen access.
    private func reloadCommand(_ client: MCPClient) {
        lastCommand = nil
        let connected = link(client) == .connected ? primaryGrant(client)?.id : nil
        if let id = connected ?? localID(client) { loadCommand(client, id: id) }
    }

    private func verify(_ client: MCPClient, id: UUID) async {
        guard let executable = Bundle.main.executableURL,
              (try? MCPBridge.load(id: id, fixture: fixture))?.endpoint == model.endpoint else {
            checks[id] = .notConfigured
            return
        }
        local.insert(id)
        checking.insert(id)
        defer { checking.remove(id) }
        let setup = MCPSetup(executable: executable, id: id, fixture: fixture)
        let result = await setup.check(client: client, fixture: fixture)
        guard !Task.isCancelled, model.grants.contains(where: { $0.id == id }) else { return }
        checks[id] = result
    }

    private func reset() {
        operation?.cancel()
        copied = nil
        setupFailed = false
        lastCommand = nil
        revoking = nil
    }

    private func forget(_ id: UUID) {
        checks.removeValue(forKey: id)
        local.remove(id)
        Self.handedOut.remove(id)
    }

    private func revoke(_ id: UUID) {
        Task {
            await model.revoke(id)
            if !model.failed {
                MCPBridge.remove(id: id, fixture: fixture)
                forget(id)
                copied = nil
                lastCommand = nil
            }
        }
    }

    private func copy(_ text: String, as target: CopyTarget) {
        let board = NSPasteboard.general
        board.clearContents()
        guard board.setString(text, forType: .string) else { return }
        copied = target
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copied == target { copied = nil }
        }
    }

    private func configure(_ client: MCPClient, direct: Bool, as target: CopyTarget = .command) {
        guard !busy, let executable = Bundle.main.executableURL else { return }
        operation?.cancel()
        working = true
        copied = nil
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
            /// Copies the command, or the prompt that carries it, and keeps the issued grant.
            @MainActor func handOut() async -> Bool {
                let ok = await model.copyCommands(for: [client], executable: executable, fixture: fixture,
                                                  isLocal: local, save: save, remove: remove) { text in
                    let board = NSPasteboard.general
                    board.clearContents()
                    guard board.setString(target == .prompt ? prompt(client, command: text) : text, forType: .string) else { return false }
                    lastCommand = text
                    return true
                }
                if ok, let id = localID(client) {
                    Self.handedOut.insert(id)
                    self.local.insert(id)
                }
                copied = ok ? target : nil
                setupFailed = !ok
                return ok
            }
            if direct, client.isManual {
                // Gemini takes servers only through its own form: copy the command, open the app,
                // then watch its list until the entry appears.
                let ok = await handOut()
                if ok, let app = installation(client)?.app { NSWorkspace.shared.open(app) }
                working = false
                guard ok, let id = localID(client) else { return }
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
                    self.local.insert(id)
                    loadCommand(client, id: id)
                    await verify(client, id: id)
                } else { setupFailed = true }
            } else {
                _ = await handOut()
            }
            working = false
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = nil
        }
    }
}

private enum CopyTarget { case command, prompt, request }

private enum SetupTab: CaseIterable {
    case prompt, manual
    var title: String {
        switch self {
        case .prompt: String(localized: "Prompt")
        case .manual: String(localized: "Manual")
        }
    }
}

private enum AccessLevel: CaseIterable {
    case full, readOnly, recording
    var title: String {
        switch self {
        case .full: String(localized: "Full access")
        case .readOnly: String(localized: "Read only")
        case .recording: String(localized: "Recording only")
        }
    }
}

/// The abilities a grant's scopes give, in the order the chips show them.
private enum Ability: CaseIterable {
    case read, edit, record, dispatch, speak, rooms, calendar, continuous, privateRequests

    func isGranted(by scopes: Set<String>) -> Bool {
        switch self {
        case .read: scopes.contains("meetings:read")
        case .edit: scopes.contains("meetings:write")
        case .record: scopes.contains("mac:record")
        case .dispatch: scopes.contains("mbot:dispatch")
        case .speak: scopes.contains("mbot:speak")
        case .rooms: scopes.contains("rooms:write")
        case .calendar: scopes.contains("calendar:read") || scopes.contains("calendar:write")
        case .privateRequests: scopes.contains("mbot:private")
        case .continuous: scopes.contains("mbot:continuous")
        }
    }

    var title: Text {
        switch self {
        case .read: Text("Read meetings")
        case .edit: Text("Edit meetings")
        case .record: Text("Record on this Mac")
        case .dispatch: Text("Send Mbot to meetings")
        case .speak: Text("Speak in meeting chat")
        case .rooms: Text("Edit rooms")
        case .calendar: Text("Calendar")
        case .privateRequests: Text("Mbot private requests")
        case .continuous: Text("Continuous reading")
        }
    }
}

private extension MCPClient {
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

/// Closes a sheet when its parent window is clicked, as a popover would: a sheet alone ignores those clicks.
private struct OutsideClick: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.action = action }
    static func dismantleNSView(_ view: Probe, coordinator: ()) { view.stop() }

    final class Probe: NSView {
        var action: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let sheet = window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self, weak sheet] event in
                guard let sheet, let parent = sheet.sheetParent, event.window === parent else { return event }
                self?.action()
                return nil
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
