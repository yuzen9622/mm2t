import Foundation
@testable import MM2TApp
import Testing

@MainActor @Suite struct MCPConnectionsTests {
    private actor Backend: MbotHTTP {
        let id = UUID()
        var sent: [String] = []
        var body: Data?
        var fail = false
        func failRequests() { fail = true }

        func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
            sent.append(method + " " + path.joined(separator: "/"))
            #expect(owner == "owner")
            if fail { return (Data(), 403) }
            switch method {
            case "POST":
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
        let id = await model.prepareConnection(for: .codex) { _ in true }
        #expect(id == model.issuedID && id != nil)
        let data = try #require(await api.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["folderIds"] == nil || body["folderIds"] is NSNull)
        let scopes = try #require(body["scopes"] as? [String])
        #expect(Set(scopes) == ["meetings:read", "meetings:write", "mbot:dispatch", "mbot:speak",
                                "mac:record", "rooms:write", "calendar:read", "calendar:write"])
        #expect(model.grants.map(\.fullAccess) == [true, false])
        #expect(await api.sent == ["GET agent-tokens", "POST agent-tokens"])
    }

    @Test func promptIsAvailableWithoutAnInstalledClient() async throws {
        let api = Backend()
        let model = MCPConnections(http: api, apiURL: url, user: "owner", owner: { "owner" })
        let id = await model.prepareConnection(for: nil) { _ in false }
        #expect(id != nil && model.grants.first?.name == "MCP")
        #expect(model.grants.first?.fullAccess == true)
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
            case .agy: [broken]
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
          agy) ;;
          *) exit 1 ;;
        esac
        echo "$*" > "$HOME/installed"
        """
        try Data(script.utf8).write(to: cli)
        try file.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let clients = await MCPClient.discover { _ in [cli] }
        #expect(clients.map(\.id) == MCPClient.allCases)
        let setup = MCPSetup(executable: URL(filePath: "/Test App/mm2t"), id: UUID(), fixture: root)
        for client in clients {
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
