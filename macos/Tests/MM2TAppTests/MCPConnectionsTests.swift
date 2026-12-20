import Foundation
@testable import MM2TApp
import MM2TProviders
import SQLite3
import Testing

@MainActor @Suite struct MCPConnectionsTests {
    private actor Backend: MbotHTTP {
        let id = UUID()
        var sent: [String] = []
        var body: Data?
        var fail = false
        var creations = 0
        func failRequests() { fail = true }

        func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
            sent.append(method + " " + path.joined(separator: "/"))
            #expect(owner == "owner")
            if fail { return (Data(), 403) }
            switch method {
            case "POST":
                creations += 1
                let id = creations == 1 ? self.id : UUID()
                self.body = body
                return (Data(#"{"id":"\#(id)","token":"test-value"}"#.utf8), 201)
            case "DELETE":
                return (Data(), 204)
            default:
                return (Data(#"{"tokens":[{"id":"\#(id)","name":"Codex","scopes":["meetings:read"],"folder_ids":[]}]}"#.utf8), 200)
            }
        }
    }

    private let url = URL(string: "https://example.invalid")!

    @Test func createsOnlyTheChosenScopesAndForgetsTheSecretOnRevoke() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        #expect(model.endpoint.absoluteString == "https://example.invalid/mcp")
        await model.create(name: "  ", permissions: [], folderIds: nil)
        await model.create(name: "  Codex ", permissions: [.dispatch], folderIds: [])
        await model.create(name: "duplicate", permissions: [.record], folderIds: nil)
        let data = try #require(await api.body)
        let submitted = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(submitted["name"] as? String == "Codex")
        #expect(submitted["folderIds"] as? [String] == [])
        #expect(submitted["scopes"] as? [String] == ["meetings:read", "mbot:dispatch"])
        #expect(model.token == "test-value")
        let id = try #require(model.grants.first?.id)
        await model.revoke(id)
        #expect(model.grants.isEmpty && model.token == nil)
        #expect(await api.sent == ["POST agent-tokens", "DELETE agent-tokens/" + id.uuidString.lowercased()])
    }

    @Test func listsOnlyMetadataAndKeepsTheGrantIfRevocationFails() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        await model.refresh()
        let grant = try #require(model.grants.first)
        #expect(grant.folderIds == [] && model.token == nil)
        await api.failRequests()
        await model.revoke(grant.id)
        #expect(model.failed && model.grants.count == 1 && !model.busy)
    }

    @Test func onlyReusesLocalGrantsWithIdenticalPermissionsAndAccount() async {
        let api = Backend()
        final class Account { var owner: String? = "owner" }
        let account = Account()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { account.owner })
        let a = UUID(), b = UUID()
        await model.create(name: "Codex", permissions: [.dispatch], folderIds: [a, b])
        model.forgetToken()
        let id = api.id
        #expect(model.reusableID(client: .codex, permissions: [.dispatch], folderIds: [b, a]) { $0 == id } == id)
        #expect(model.reusableID(client: .codex, permissions: [.dispatch], folderIds: [a, b]) { _ in false } == nil)
        #expect(model.reusableID(client: .claude, permissions: [.dispatch], folderIds: [a, b]) { _ in true } == nil)
        #expect(model.reusableID(client: .codex, permissions: [], folderIds: [a, b]) { _ in true } == nil)
        #expect(model.reusableID(client: .codex, permissions: [.dispatch], folderIds: nil) { _ in true } == nil)
        await model.refresh()
        #expect(model.reusableID(client: .codex, permissions: [], folderIds: nil) { _ in true } == nil)
        #expect(model.reusableID(client: .codex, permissions: [], folderIds: []) { _ in true } == id)
        account.owner = "other"
        #expect(model.reusableID(client: .codex, permissions: [], folderIds: []) { _ in true } == nil)
    }

    @Test func simplifiedSetupOpensAllToolsWithoutChangingAnExistingLimitedConnection() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        model.allowPrivateRequests = true
        model.allowContinuous = true
        var saved: [UUID] = []
        let success = await model.copyCommands(for: [.codex], executable: url, fixture: nil, isLocal: { _ in true },
                                               save: { id, _ in saved.append(id) }, remove: { _ in }, copy: { _ in true })
        #expect(success && saved == [api.id] && model.issuedID == nil)
        let data = try #require(await api.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["folderIds"] == nil || body["folderIds"] is NSNull)
        let scopes = try #require(body["scopes"] as? [String])
        #expect(Set(scopes) == ["meetings:read", "meetings:write", "mbot:dispatch", "mbot:speak",
                                "mac:record", "rooms:write", "calendar:read", "calendar:write",
                                "mbot:private", "mbot:continuous"])
        #expect(model.grants.map(\.fullAccess) == [true, false])
        #expect(await api.sent == ["GET agent-tokens", "POST agent-tokens"])
    }

    @Test func previousStandardGrantIsNotReusedForFullAccess() async throws {
        let model = MCPConnections(http: Backend(), apiURL: url, user: "owner", owner: { "owner" })
        await model.create(name: MCPClient.codex.rawValue,
                           permissions: [.dispatch, .speak, .edit, .record, .rooms, .calendarRead, .calendarWrite],
                           folderIds: nil)
        model.forgetToken()
        let grant = try #require(model.grants.first)
        #expect(!grant.fullAccess)
        #expect(model.selectedPermissions == MCPConnections.Permission.standard)
        model.allowPrivateRequests = true
        model.allowContinuous = true
        #expect(model.reusableID(client: .codex, permissions: model.selectedPermissions, folderIds: nil) { _ in true } == nil)
    }

    @Test func switchingAccessLevelsLimitsTheSubmittedScopes() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        let folder = UUID()
        model.allowPrivateRequests = true
        model.allowContinuous = true
        for (readOnly, recordingOnly, selection, expected): (Bool, Bool, UUID?, [String]) in [
            (true, false, nil, ["meetings:read"]), (false, true, nil, ["mac:record"]),
            (false, true, folder, ["mac:record"]), (true, false, folder, ["meetings:read"]),
            (false, false, folder, ["meetings:read", "meetings:write"])
        ] {
            model.readOnly = readOnly
            model.recordingOnly = recordingOnly
            model.folderID = selection
            let copied = await model.copyCommands(for: [.codex], executable: url, fixture: nil, isLocal: { _ in false },
                                                  save: { _, _ in }, remove: { _ in }, copy: { _ in true })
            #expect(copied)
            let data = try #require(await api.body)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["scopes"] as? [String] == expected)
            let folders = recordingOnly ? nil : selection.map { [$0.uuidString] }
            #expect(body["folderIds"] as? [String] == folders)
        }
        model.folderID = nil
        #expect(model.selectedPermissions == Set(MCPConnections.Permission.allCases))
    }

    @Test func oneClipboardWriteWithIndependentGrantsAndNoSecrets() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        var saved = [UUID]()
        var copied = [String]()
        func run(_ clients: Set<MCPClient>) async -> Bool {
            await model.copyCommands(for: clients, executable: URL(filePath: "/Test App/mm2t"), fixture: nil,
                                     isLocal: { _ in false }, save: { id, _ in saved.append(id) },
                                     remove: { _ in Issue.record("unexpected cleanup") },
                                     copy: { copied.append($0); return true })
        }
        #expect(await run([]) == false)
        #expect(await api.sent.isEmpty)
        #expect(await run([.grok, .claude, .codex]))
        #expect(copied.count == 1 && Set(saved).count == 3)
        let lines = try #require(copied.first).split(separator: "\n")
        #expect(lines[0].hasPrefix("env -u CODEX_HOME codex mcp add "))
        #expect(lines.dropFirst().map { $0.split(separator: " ")[0] } == ["claude", "grok"])
        for (line, id) in zip(lines, saved) {
            #expect(line.contains(id.uuidString.lowercased()) && !line.contains("test-value"))
        }
        #expect(model.token == nil)
    }

    @Test func directConnectKeepsSuccessfulClientsWhenAnotherCLIFails() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        let fixture = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let clients: [MCPClient.Installation] = [.init(id: .codex, executable: URL(filePath: "/usr/bin/true")),
                                                 .init(id: .grok, executable: URL(filePath: "/usr/bin/false")),
                                                 .init(id: .claude, executable: URL(filePath: "/usr/bin/true"))]
        var saved = [UUID]()
        var removed = [UUID]()
        let connected = await model.connect(clients, executable: url, fixture: fixture, isLocal: { _ in false },
                                            save: { id, _ in saved.append(id) }, remove: { removed.append($0) })
        #expect(connected == [.codex, .claude])
        try #require(saved.count == 3)
        #expect(removed == [saved[1]])
        #expect(await api.sent.filter { $0.hasPrefix("DELETE ") }.count == 1)
        #expect(model.token == nil)
    }

    @Test func failedCopyRevokesOnlyTheNewBatch() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        var saved = [UUID]()
        var removed = [UUID]()
        let success = await model.copyCommands(for: [.codex, .claude], executable: url, fixture: nil,
                                               isLocal: { _ in false }, save: { id, _ in saved.append(id) },
                                               remove: { removed.append($0) }, copy: { _ in false })
        #expect(!success && saved.count == 2 && saved == removed && model.token == nil)
        #expect(await api.sent.filter { $0.hasPrefix("DELETE ") }.count == 2)
    }

    @Test func discoverySkipsMissingAndBrokenLaunchersAndKeepsTheWorkingHermesPath() async throws {
        let file = FileManager.default
        let dir = file.temporaryDirectory.appending(component: UUID().uuidString)
        try file.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? file.removeItem(at: dir) }
        let valid = dir.appending(component: "MCP test")
        try Data("#!/bin/sh\n[ \"$*\" = 'mcp add --help' ]\n".utf8).write(to: valid)
        try file.setAttributes([.posixPermissions: 0o700], ofItemAtPath: valid.path)
        let broken = URL(filePath: "/usr/bin/false")
        let result = await MCPClient.discover { client in
            switch client {
            case .codex: [valid]
            case .claude: [dir.appending(component: "missing")]
            case .hermes: [broken, valid]
            case .grok: [broken]
            default: []
            }
        }
        #expect(result.map(\.id) == [.codex, .hermes])
        #expect(result.last?.executable == valid)
        #expect(await MCPClient.discover { _ in [] }.isEmpty)
    }

    @Test func everyDiscoveredClientCanInstallInItsOwnTestProfile() async throws {
        let file = FileManager.default
        let root = file.temporaryDirectory.appending(component: UUID().uuidString)
        try file.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? file.removeItem(at: root) }
        let cli = root.appending(component: "assistant")
        let script = """
        #!/bin/sh
        [ "$*" = 'mcp add --help' ] && exit 0
        [ "$1 $2" = 'mcp add' ] || exit 1
        [ "$HOME/.." -ef . ] || exit 1
        case "${HOME##*/}" in
          codex) [ "$CODEX_HOME" = "$HOME" ] || exit 1 ;;
          claude) [ "$CLAUDE_CONFIG_DIR" = "$HOME" ] || exit 1 ;;
          hermes) [ "$HERMES_HOME" = "$HOME" ] || exit 1
            read answer || exit 1
            echo "Saved '$3' to config, all tools enabled" ;;
          gemini|grok|qwen) ;;
          *) exit 1 ;;
        esac
        echo "$*" > "$HOME/installed"
        """
        try Data(script.utf8).write(to: cli)
        try file.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let clients = await MCPClient.discover { _ in [cli] }
        #expect(clients.map(\.id) == MCPClient.allCases.filter(\.usesCLI))
        let setup = MCPSetup(executable: URL(filePath: "/Test App/mm2t"), id: UUID(), fixture: root)
        for client in clients {
            let line = try #require(client.id.shellCommand(setup, fixture: root))
            #expect(line.hasPrefix("env ") && line.contains("HOME=" + root.path))
            #expect(await setup.install(client, fixture: root))
            let path = try #require(try client.id.isolatedEnvironment(in: root)["HOME"])
            let installed = try String(contentsOfFile: path + "/installed", encoding: .utf8)
            #expect(installed == client.id.arguments(setup).joined(separator: " ") + "\n")
        }
    }

    @Test func claudeRetriesRequireTheSameBridgeAndGrant() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        let env = try MCPClient.claude.isolatedEnvironment(in: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "claude/.claude.json")
        let setup = MCPSetup(executable: URL(filePath: "/Test App/mm2t"), id: UUID(), fixture: root)
        let cli = MCPClient.Installation(id: .claude, executable: URL(filePath: "/usr/bin/false"))
        #expect(!setup.matchesClaudeEntry(in: env))
        for args in [setup.args, ["mm2t-mcp", UUID().uuidString]] {
            let entry: [String: Any] = ["type": "stdio", "command": setup.command, "args": args]
            try JSONSerialization.data(withJSONObject: ["mcpServers": [setup.name: entry]]).write(to: url)
            let installed = await setup.install(cli, fixture: root)
            #expect(installed == (args == setup.args))
        }
    }

    /// Every assistant lists one "mm2t". Reconnecting replaces an older grant's bridge and
    /// the per-grant name earlier builds used, but never a server the user named mm2t.
    @Test(.enabled(if: AssistantCLI.claudeCLI.executable != nil))
    func claudeKeepsOneMm2tEntryAcrossGrants() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let env = try MCPClient.claude.isolatedEnvironment(in: root)
        let cli = MCPClient.Installation(id: .claude, executable: try #require(AssistantCLI.claudeCLI.executable))
        let app = URL(filePath: "/Applications/mm2t.app/Contents/MacOS/mm2t")
        let config = root.appending(path: "claude/.claude.json")
        func servers() throws -> [String: [String: Any]] {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any]
            return object?["mcpServers"] as? [String: [String: Any]] ?? [:]
        }
        let first = MCPSetup(executable: app, id: UUID(), fixture: root)
        let second = MCPSetup(executable: app, id: UUID(), fixture: root)
        #expect(await first.install(cli, fixture: root))
        let legacy: [String: Any] = ["type": "stdio", "command": app.path, "args": second.args]
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any] ?? [:]
        object["mcpServers"] = try servers().merging([second.legacyName: legacy]) { $1 }
        try JSONSerialization.data(withJSONObject: object).write(to: config)

        #expect(second.replacesClaudeEntry(in: env))
        #expect(await second.install(cli, fixture: root))
        #expect(try servers().keys.sorted() == ["mm2t"])
        #expect(second.matchesClaudeEntry(in: env))

        let own: [String: Any] = ["type": "stdio", "command": "/usr/local/bin/my-mm2t", "args": []]
        object = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any] ?? [:]
        object["mcpServers"] = ["mm2t": own]
        try JSONSerialization.data(withJSONObject: object).write(to: config)
        #expect(!first.replacesClaudeEntry(in: env))
        #expect(!(await first.install(cli, fixture: root)))
        #expect(try servers()["mm2t"]?["command"] as? String == "/usr/local/bin/my-mm2t")
    }

    @Test func switchingAccountsHidesTheTokenAndPreventsFurtherRequests() async throws {
        let api = Backend()
        final class Account { var owner: String? = "owner" }
        let account = Account()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { account.owner })
        await model.create(name: "Codex", permissions: [], folderIds: nil)
        #expect(model.token != nil)
        account.owner = "other"
        #expect(model.token == nil)
        await model.refresh()
        #expect(model.grants.isEmpty)
        #expect(await api.sent == ["POST agent-tokens"])
    }
}

@Suite struct MCPCheckTests {
    @Test func requiresBothTheHandshakeAndTheActualMeetingTool() {
        let hello = #"{"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"mm2t"}}}"#
        let list = #"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"meetings_search"},{"name":"meeting_status"}]}}"#
        let failure = #"{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"unavailable"}}"#
        func inspect(_ a: String, _ b: String) -> MCPSetup.Check {
            MCPSetup.checkReplies(Data((a + "\n" + b + "\n").utf8))
        }
        #expect(inspect(hello, list) == .available(["meetings_search", "meeting_status"]))
        #expect(inspect(list, hello) == .available(["meetings_search", "meeting_status"]))
        #expect(inspect(hello, failure) == .unavailable)
        #expect(inspect(hello, "") == .unavailable)
        #expect(inspect(hello, list.replacingOccurrences(of: "meetings_search", with: "unknown")) == .unavailable)
        #expect(inspect(hello.replacingOccurrences(of: "mm2t", with: "another"), list) == .unavailable)
        #expect(inspect(hello, list.replacingOccurrences(of: "2,", with: "1,")) == .unavailable)
    }

    @Test func anAuthorizationAloneDoesNotEstablishAClaudeConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = MCPSetup(executable: URL(filePath: "/usr/bin/true"), id: UUID(), fixture: root)
        #expect(await setup.check(client: .claude, fixture: root) == .notConfigured)
        #expect(await setup.check(client: .codex, fixture: root) == .notConfigured)
    }

    @Test func codexChecksTheProfileAndTheRegisteredBridge() throws {
        let setup = MCPSetup(executable: URL(filePath: "/Test App/mm2t"), id: UUID())
        #expect(try MCPSetup.environment(for: .codex, fixture: nil)["CODEX_HOME"] == nil)
        func entry(path: String, args: [String], enabled: Bool = true) throws -> MCPSetup.CodexEntry? {
            let data = try JSONSerialization.data(withJSONObject: [
                "name": setup.name, "enabled": enabled, "enabled_tools": ["meetings_search", "recording_start"],
                "disabled_tools": ["recording_start"], "transport": ["type": "stdio", "command": path, "args": args]
            ])
            return setup.codexEntry(data)
        }
        let saved = try #require(try entry(path: setup.command, args: setup.args))
        #expect(saved.permits("meetings_search"))
        #expect(!saved.permits("transcript_read") && !saved.permits("recording_start"))
        #expect(try entry(path: setup.command, args: setup.args, enabled: false)?.enabled == false)
        #expect(try entry(path: "/different", args: setup.args) == nil)
        #expect(try entry(path: setup.command, args: ["mm2t-mcp", "another"]) == nil)
    }

    @Test func claudeDesktopAndClaudeCodeAreSeparateRegistrations() throws {
        let file = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let setup = MCPSetup(executable: URL(filePath: "/Test App/mm2t"), id: UUID())
        let entry: [String: Any] = ["command": setup.command, "args": setup.args]
        try JSONSerialization.data(withJSONObject: ["mcpServers": [setup.name: entry]]).write(to: file)
        #expect(setup.matchesClaudeFile(file, desktop: true))
        #expect(!setup.matchesClaudeFile(file, desktop: false))
        #expect(!MCPSetup(executable: URL(filePath: "/old"), id: UUID()).matchesClaudeFile(file, desktop: true))
    }
}

/// Desktop assistants without an `mcp add` command: mm2t edits their JSON itself.
@Suite struct MCPConfigFileTests {
    private let app = URL(filePath: "/Applications/mm2t.app/Contents/MacOS/mm2t")
    private let fileClients = MCPClient.allCases.filter { $0.configFile != nil }

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func config(_ client: MCPClient, _ root: URL) throws -> URL {
        let home = try #require(MCPSetup.home(for: client, fixture: root))
        return home.appending(path: try #require(client.configFile).path)
    }

    private func read(_ url: URL) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func write(_ object: [String: Any], to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    @Test func writesEachAppsOwnFormatAndKeepsEverythingElse() async throws {
        #expect(Set(fileClients) == [.claudeDesktop, .agy, .cursor, .vscode, .windsurf, .kiro, .opencode, .lmstudio])
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        for client in fileClients {
            let file = try #require(client.configFile)
            let url = try config(client, root)
            let other: [String: Any] = ["command": "/usr/local/bin/pencil", "args": ["--stdio"]]
            try write(["theme": "dark", file.key: ["pencil": other]], to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let setup = MCPSetup(executable: app, id: UUID(), fixture: root)
            #expect(await setup.check(client: client, fixture: root) == .notConfigured)

            #expect(await setup.install(MCPClient.Installation(id: client, executable: URL(filePath: "/Applications/X.app")), fixture: root))
            let saved = try read(url)
            let servers = try #require(saved[file.key] as? [String: Any])
            #expect(saved["theme"] as? String == "dark")
            #expect((servers["pencil"] as? [String: Any])?["command"] as? String == "/usr/local/bin/pencil")
            let entry = try #require(servers["mm2t"] as? [String: Any])
            switch file.format {
            case .mcpServers:
                #expect(entry["command"] as? String == app.path && entry["args"] as? [String] == setup.args)
            case .vscode:
                #expect(entry["type"] as? String == "stdio" && entry["command"] as? String == app.path)
            case .opencode:
                #expect(entry["type"] as? String == "local" && entry["enabled"] as? Bool == true)
                #expect(entry["command"] as? [String] == [app.path] + setup.args)
            }
            #expect(setup.matchesConfig(file, home: try #require(MCPSetup.home(for: client, fixture: root))))
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)

            let manual = try #require(client.manualSetup(setup, fixture: root))
            let pasted = try #require(try JSONSerialization.jsonObject(with: Data(manual.utf8)) as? [String: Any])
            #expect(NSDictionary(dictionary: pasted).isEqual(to: [file.key: ["mm2t": entry]]))
            #expect(client.shellCommand(setup, fixture: root) == nil)
        }
    }

    @Test func createsAMissingFileAndReplacesOnlyItsOwnBridges() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try config(.cursor, root)
        let first = MCPSetup(executable: app, id: UUID(), fixture: root)
        let install = MCPClient.Installation(id: .cursor, executable: URL(filePath: "/Applications/Cursor.app"))
        #expect(await first.install(install, fixture: root))

        let second = MCPSetup(executable: app, id: UUID(), fixture: root)
        var servers = try #require(try read(url)["mcpServers"] as? [String: Any])
        servers[second.legacyName] = ["command": app.path, "args": second.args]
        servers["mm2t-notmine"] = ["command": "/usr/bin/true", "args": ["mm2t-mcp"]]
        try write(["mcpServers": servers], to: url)
        #expect(await second.install(install, fixture: root))
        let after = try #require(try read(url)["mcpServers"] as? [String: Any])
        #expect(Set(after.keys) == ["mm2t", "mm2t-notmine"])
        #expect((after["mm2t"] as? [String: Any])?["args"] as? [String] == second.args)

        // A bridge the user turned off in opencode is still mm2t's own: it is reported as
        // not connected and reconnecting turns it back on.
        let opencode = try config(.opencode, root)
        let off: [String: Any] = ["type": "local", "command": [app.path] + second.args, "enabled": false]
        try write(["mcp": ["mm2t": off]], to: opencode)
        let home = try #require(MCPSetup.home(for: .opencode, fixture: root))
        #expect(!second.matchesConfig(try #require(MCPClient.opencode.configFile), home: home))
        #expect(await second.install(MCPClient.Installation(id: .opencode, executable: URL(filePath: "/usr/local/bin/opencode")), fixture: root))
        #expect(second.matchesConfig(try #require(MCPClient.opencode.configFile), home: home))
    }

    @Test func neverRewritesCommentedFilesOrAServerTheUserNamedMm2t() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = MCPSetup(executable: app, id: UUID(), fixture: root)
        let url = try config(.vscode, root)
        let commented = Data("{\n  // my servers\n  \"servers\": {}\n}\n".utf8)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try commented.write(to: url)
        #expect(!(await setup.install(MCPClient.Installation(id: .vscode, executable: URL(filePath: "/Applications/Code.app")), fixture: root)))
        #expect(try Data(contentsOf: url) == commented)

        let own = try config(.claudeDesktop, root)
        try write(["mcpServers": ["mm2t": ["command": "/usr/local/bin/my-mm2t", "args": []]]], to: own)
        let before = try Data(contentsOf: own)
        #expect(!(await setup.install(MCPClient.Installation(id: .claudeDesktop, executable: URL(filePath: "/Applications/Claude.app")), fixture: root)))
        #expect(try Data(contentsOf: own) == before)

        // Gemini CLI would overwrite the name itself, so mm2t checks its settings first.
        let gemini = try #require(MCPSetup.home(for: .gemini, fixture: root)).appending(path: ".gemini/settings.json")
        try write(["mcpServers": ["mm2t": ["command": "/usr/local/bin/my-mm2t"]]], to: gemini)
        #expect(!(await setup.install(MCPClient.Installation(id: .gemini, executable: URL(filePath: "/usr/bin/true")), fixture: root)))
    }
}

/// Apps and CLIs that read one configuration are one entry with one grant.
@Suite struct MCPSharedConfigurationTests {
    private let chatGPT = MCPClient.Surface(name: "ChatGPT", kind: .app, url: URL(filePath: "/Applications/ChatGPT.app"))
    private let codexCLI = MCPClient.Surface(name: "Codex CLI", kind: .cli, url: URL(filePath: "/usr/local/bin/codex"))

    @Test func anAppSharingACLIsConfigurationIsListedAsTheAppWithTheCLIBesideIt() {
        let both = MCPClient.Installation(id: .codex, executable: codexCLI.url, surfaces: [chatGPT, codexCLI])
        #expect(both.kind == .app && both.title == "ChatGPT" && both.companions == ["Codex CLI"])
        let cli = MCPClient.Installation(id: .codex, executable: codexCLI.url, surfaces: [codexCLI])
        #expect(cli.kind == .cli && cli.title == "Codex CLI" && cli.companions.isEmpty && cli.app == nil)
        let google = MCPClient.Installation(id: .agy, executable: URL(filePath: "/Applications/Antigravity.app"), surfaces: [
            .init(name: "Antigravity", kind: .app, url: URL(filePath: "/Applications/Antigravity.app")),
            .init(name: "Antigravity IDE", kind: .app, url: URL(filePath: "/Applications/Antigravity IDE.app")),
            .init(name: "Antigravity CLI", kind: .cli, url: URL(filePath: "/usr/local/bin/agy"))])
        #expect(google.title == "Antigravity / Antigravity IDE" && google.companions == ["Antigravity CLI"])
    }

    @Test func antigravityAndAgyShareOneFileAndADisabledEntryIsNotConnected() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(MCPClient.agy.configFile?.path == ".gemini/config/mcp_config.json")
        #expect(!MCPClient.agy.usesCLI && MCPClient.agy.verifiesEntry)
        let setup = MCPSetup(executable: URL(filePath: "/Applications/mm2t.app/Contents/MacOS/mm2t"), id: UUID(), fixture: root)
        let home = try #require(MCPSetup.home(for: .agy, fixture: root))
        let url = home.appending(path: ".gemini/config/mcp_config.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url) // Antigravity leaves an empty file behind.
        #expect(await setup.install(MCPClient.Installation(id: .agy, executable: URL(filePath: "/Applications/Gemini.app")), fixture: root))
        let file = try #require(MCPClient.agy.configFile)
        #expect(setup.matchesConfig(file, home: home))
        var root2 = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var servers = try #require(root2["mcpServers"] as? [String: Any])
        var entry = try #require(servers["mm2t"] as? [String: Any])
        entry["disabled"] = true
        servers["mm2t"] = entry
        root2["mcpServers"] = servers
        try JSONSerialization.data(withJSONObject: root2).write(to: url)
        #expect(!setup.matchesConfig(file, home: home))
    }

    @Test func grokAndQwenUseTheirOwnAddCommands() {
        let setup = MCPSetup(executable: URL(filePath: "/A/mm2t"), id: UUID())
        #expect(MCPClient.grok.arguments(setup) == ["mcp", "add", "mm2t", "--", "/A/mm2t"] + setup.args)
        #expect(MCPClient.qwen.arguments(setup) == ["mcp", "add", "--scope", "user", "mm2t", "/A/mm2t"] + setup.args)
    }

    @Test func anotherMm2tCopysBridgeForTheSameGrantIsConnectedButNotAnotherGrants() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let here = MCPSetup(executable: URL(filePath: "/Here/mm2t.app/Contents/MacOS/mm2t"), id: id, fixture: root)
        let other = MCPSetup(executable: URL(filePath: "/Worktree/mm2t.app/Contents/MacOS/mm2t"), id: id, fixture: root)
        let file = try #require(MCPClient.cursor.configFile)
        let home = try #require(MCPSetup.home(for: .cursor, fixture: root))
        #expect(await other.install(MCPClient.Installation(id: .cursor, executable: URL(filePath: "/Applications/Cursor.app")), fixture: root))
        #expect(here.matchesConfig(file, home: home))
        #expect(!here.launches("/usr/local/bin/mm2t", here.args))
        let stranger = MCPSetup(executable: URL(filePath: "/Here/mm2t.app/Contents/MacOS/mm2t"), id: UUID(), fixture: root)
        #expect(!stranger.matchesConfig(file, home: home))
        #expect(!MCPSetup.isUnused(id, by: .cursor, fixture: root))
        #expect(MCPSetup.isUnused(UUID(), by: .cursor, fixture: root))
        // Without the assistant's own file there is nothing to prove the grant unused.
        #expect(!MCPSetup.isUnused(UUID(), by: .windsurf, fixture: root))
        #expect(!MCPSetup.isUnused(UUID(), by: .hermes, fixture: root))
    }
}

/// The Gemini app takes servers only through its own form; mm2t reads its list to report the connection.
@Suite struct MCPGeminiAppTests {
    private func store(_ home: URL, rows: [(String, [String])]) throws {
        let url = home.appending(path: "Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        try #require(sqlite3_exec(db, "CREATE TABLE ZPERSISTENTCUSTOMLOCALMCPSERVER (Z_PK INTEGER PRIMARY KEY, ZCOMMAND VARCHAR, ZARGUMENTS BLOB)", nil, nil, nil) == SQLITE_OK)
        for (command, args) in rows {
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO ZPERSISTENTCUSTOMLOCALMCPSERVER (ZCOMMAND, ZARGUMENTS) VALUES (?, ?)", -1, &statement, nil)
            let data = try NSKeyedArchiver.archivedData(withRootObject: args as NSArray, requiringSecureCoding: true)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, command, -1, transient)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32(data.count), transient) }
            try #require(sqlite3_step(statement) == SQLITE_DONE)
            sqlite3_finalize(statement)
        }
    }

    @Test func connectedOnlyWhenGeminiListsThisGrantsBridge() async throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let setup = MCPSetup(executable: URL(filePath: "/Applications/mm2t.app/Contents/MacOS/mm2t"), id: id, fixture: root)
        #expect(MCPClient.geminiApp.isManual && !MCPClient.geminiApp.usesCLI && MCPClient.geminiApp.configFile == nil)
        #expect(MCPClient.geminiApp.manualSetup(setup, fixture: root) == ([setup.command] + setup.args).joined(separator: " "))
        #expect(!(await setup.install(MCPClient.Installation(id: .geminiApp, executable: URL(filePath: "/Applications/Gemini.app")), fixture: root)))
        // No list yet: nothing proves the grant unused, and nothing is connected.
        #expect(await setup.check(client: .geminiApp, fixture: root) == .notConfigured)
        #expect(!MCPSetup.isUnused(id, by: .geminiApp, fixture: root))
        let home = try #require(MCPSetup.home(for: .geminiApp, fixture: root))
        try store(home, rows: [("git_mcp_server", []), (setup.command, ["mm2t-mcp", UUID().uuidString.lowercased(), root.path])])
        #expect(await setup.check(client: .geminiApp, fixture: root) == .notConfigured)
        #expect(MCPSetup.isUnused(id, by: .geminiApp, fixture: root))
        try FileManager.default.removeItem(at: home.appending(path: "Library"))
        try store(home, rows: [("/Worktree/mm2t.app/Contents/MacOS/mm2t", setup.args)])
        #expect(MCPSetup.geminiAppServers(home: home)?.first?.args == setup.args)
        #expect(!MCPSetup.isUnused(id, by: .geminiApp, fixture: root))
        #expect(await setup.check(client: .geminiApp, fixture: root) != .notConfigured)
    }
}
