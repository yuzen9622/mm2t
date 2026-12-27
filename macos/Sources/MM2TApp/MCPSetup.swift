import AppKit
import Foundation
import MM2TProviders
import SQLite3

public enum MCPClient: String, CaseIterable, Sendable {
    case codex = "Codex"
    case claude = "Claude Code"
    case claudeDesktop = "Claude Desktop"
    /// The Gemini app keeps its own list, added by hand under Connectors → Custom.
    case geminiApp = "Gemini"
    case gemini = "Gemini CLI"
    /// Antigravity's app and CLI share one MCP file.
    case agy = "Antigravity"
    case grok = "Grok"
    case qwen = "Qwen Code"
    case hermes = "Hermes"
    case cursor = "Cursor"
    case vscode = "VS Code"
    case windsurf = "Windsurf"
    case kiro = "Kiro"
    case opencode = "opencode"
    case lmstudio = "LM Studio"

    /// A JSON file mm2t edits itself, for assistants without an `mcp add` command.
    public struct ConfigFile: Sendable, Equatable {
        public enum Format: Sendable { case mcpServers, vscode, opencode }
        /// Relative to the home directory.
        public let path: String
        public let format: Format

        var key: String {
            switch format {
            case .mcpServers: "mcpServers"
            case .vscode: "servers"
            case .opencode: "mcp"
            }
        }
    }

    public var configFile: ConfigFile? {
        switch self {
        case .claudeDesktop: ConfigFile(path: "Library/Application Support/Claude/claude_desktop_config.json", format: .mcpServers)
        case .agy: ConfigFile(path: ".gemini/config/mcp_config.json", format: .mcpServers)
        case .lmstudio: ConfigFile(path: ".lmstudio/mcp.json", format: .mcpServers)
        case .cursor: ConfigFile(path: ".cursor/mcp.json", format: .mcpServers)
        case .vscode: ConfigFile(path: "Library/Application Support/Code/User/mcp.json", format: .vscode)
        case .windsurf: ConfigFile(path: ".codeium/windsurf/mcp_config.json", format: .mcpServers)
        case .kiro: ConfigFile(path: ".kiro/settings/mcp.json", format: .mcpServers)
        case .opencode: ConfigFile(path: ".config/opencode/opencode.json", format: .opencode)
        case .codex, .claude, .geminiApp, .gemini, .grok, .qwen, .hermes: nil
        }
    }

    /// The file a CLI's `mcp add` writes, read to confirm the entry before contacting the bridge.
    var cliConfigFile: ConfigFile? {
        switch self {
        case .gemini: ConfigFile(path: ".gemini/settings.json", format: .mcpServers)
        case .qwen: ConfigFile(path: ".qwen/settings.json", format: .mcpServers)
        default: nil
        }
    }

    public var usesCLI: Bool { configFile == nil && !isManual }
    /// No file or command mm2t may change: the user pastes the command into the app itself.
    public var isManual: Bool { self == .geminiApp }

    /// Whether a connection check can confirm this assistant's own entry, not only the bridge.
    public var verifiesEntry: Bool { [.codex, .claude, .geminiApp, .gemini, .qwen].contains(self) || configFile != nil }

    /// Desktop apps that read the same configuration as this entry.
    /// ChatGPT's desktop app is Codex's own (com.openai.codex) and shares ~/.codex.
    private var bundleIDs: [String] {
        switch self {
        case .codex: ["com.openai.codex"]
        case .claudeDesktop: ["com.anthropic.claudefordesktop"]
        case .geminiApp: ["com.google.GeminiMacOS"]
        case .agy: ["com.google.antigravity"]
        case .cursor: ["com.todesktop.230313mzl4w4u92"]
        case .vscode: ["com.microsoft.VSCode"]
        case .windsurf: ["com.exafunction.windsurf"]
        case .kiro: ["dev.kiro.desktop"]
        case .lmstudio: ["ai.elementlabs.lmstudio"]
        case .claude, .gemini, .grok, .qwen, .hermes, .opencode: []
        }
    }

    /// The CLI's own name, shown beside any app that shares its configuration.
    var cliName: String {
        switch self {
        case .codex: "Codex CLI"
        case .claude: "Claude Code"
        case .gemini: "Gemini CLI"
        case .agy: "Antigravity CLI"
        case .grok: "Grok Build"
        case .cursor: "Cursor CLI"
        case .kiro: "Kiro CLI"
        default: rawValue
        }
    }

    private static func onPath(_ name: String) -> [URL] {
        AssistantCLI.searchPath.split(separator: ":").filter { $0.hasPrefix("/") }
            .map { URL(filePath: String($0)).appending(component: name) }
    }

    private var candidates: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch self {
        case .codex:
            // The ChatGPT app ships the same Codex CLI, for Macs without a separate install.
            let bundled = bundleIDs.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
                .map { $0.appending(path: "Contents/Resources/codex-cli/bin/codex") }
            return [AssistantCLI.codexCLI.executable].compactMap { $0 } + bundled
        case .claude: return [AssistantCLI.claudeCLI.executable].compactMap { $0 }
        case .agy: return [AssistantCLI.antigravityCLI.executable].compactMap { $0 }
        case .gemini: return Self.onPath("gemini")
        case .grok: return [home.appending(path: ".grok/bin/grok")] + Self.onPath("grok")
        case .qwen: return Self.onPath("qwen")
        case .hermes: return [home.appending(path: ".hermes/hermes-agent/venv/bin/hermes")] + Self.onPath("hermes")
        case .opencode: return [home.appending(path: ".opencode/bin/opencode")] + Self.onPath("opencode")
        case .cursor: return Self.onPath("cursor-agent")
        case .kiro: return Self.onPath("kiro-cli")
        case .claudeDesktop, .geminiApp, .vscode, .windsurf, .lmstudio: return []
        }
    }

    /// An app or CLI on this Mac that reads an entry's configuration.
    public struct Surface: Sendable, Hashable {
        public enum Kind: Sendable { case app, cli }
        public let name: String
        public let kind: Kind
        public let url: URL
    }

    /// One configuration, however many apps and CLIs share it: one connection, one grant.
    public struct Installation: Identifiable, Sendable {
        public let id: MCPClient
        /// The CLI that runs `mcp add`, or for a config file the first app or CLI found.
        public let executable: URL
        public let surfaces: [Surface]

        public init(id: MCPClient, executable: URL, surfaces: [Surface] = []) {
            self.id = id
            self.executable = executable
            self.surfaces = surfaces
        }

        /// An app section entry when any app shares the configuration, a CLI otherwise.
        public var kind: Surface.Kind { surfaces.contains { $0.kind == .app } ? .app : .cli }
        public var title: String {
            let names = surfaces.filter { $0.kind == kind }.map(\.name)
            return names.isEmpty ? id.rawValue : names.joined(separator: " / ")
        }
        /// The rest of the family, such as the Codex CLI beside the ChatGPT app.
        public var companions: [String] { surfaces.filter { $0.kind != kind }.map(\.name) }
        public var app: URL? { surfaces.first { $0.kind == .app }?.url }
    }

    /// Only assistants found on this Mac: CLIs that answer `mcp add --help`, and for a config
    /// file any app Launch Services knows or CLI on disk. Apps and CLIs that share a
    /// configuration are one installation.
    public static func installed() async -> [Installation] {
        async let tools = discover { $0.candidates }
        let probed = await tools
        return allCases.compactMap { client in
            var seen = Set<URL>()
            let apps = client.bundleIDs.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
                .filter { seen.insert($0.resolvingSymlinksInPath()).inserted }
                .map { Surface(name: FileManager.default.displayName(atPath: $0.path).replacing(/\.app$/, with: ""), kind: .app, url: $0) }
            if let found = probed.first(where: { $0.id == client }) {
                let cli = found.executable.resolvingSymlinksInPath().path.contains(".app/") ? [] : [Surface(name: client.cliName, kind: .cli, url: found.executable)]
                return Installation(id: client, executable: found.executable, surfaces: apps + cli)
            }
            guard client.configFile != nil || client.isManual else { return nil }
            let cli = client.candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
                .map { Surface(name: client.cliName, kind: .cli, url: $0) }
            let surfaces = apps + (cli.map { [$0] } ?? [])
            return surfaces.first.map { Installation(id: client, executable: $0.url, surfaces: surfaces) }
        }
    }

    static func discover(candidates: @escaping @Sendable (Self) -> [URL]) async -> [Installation] {
        await withTaskGroup(of: Installation?.self) { group in
            for client in allCases where client.usesCLI {
                group.addTask {
                    var seen = Set<URL>()
                    for url in candidates(client) where seen.insert(url.resolvingSymlinksInPath()).inserted {
                        guard !Task.isCancelled else { return nil }
                        if await supportsMCP(url) { return Installation(id: client, executable: url) }
                    }
                    return nil
                }
            }
            var found: [Self: Installation] = [:]
            for await result in group {
                if let result { found[result.id] = result }
            }
            return allCases.compactMap { found[$0] }
        }
    }

    // A launcher can survive removal of its runtime. Check local CLI support
    // without a sign-in, model request or change to the agent's configuration.
    private static func supportsMCP(_ url: URL) async -> Bool {
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return false }
        let process = Process()
        process.executableURL = url
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = ProcessInfo.processInfo.environment.merging(["PATH": AssistantCLI.searchPath]) { _, path in path }
        process.arguments = ["mcp", "add", "--help"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            defer { if process.isRunning { process.terminate() } }
            let deadline = ContinuousClock.now + .seconds(5)
            while process.isRunning {
                guard ContinuousClock.now < deadline else { return false }
                try await Task.sleep(for: .milliseconds(50))
            }
            return process.terminationStatus == 0
        } catch { return false }
    }

    private var executableName: String {
        switch self {
        case .codex: "codex"
        case .claude: "claude"
        case .claudeDesktop: "claude-desktop"
        case .geminiApp: "gemini-app"
        case .gemini: "gemini"
        case .agy: "agy"
        case .grok: "grok"
        case .qwen: "qwen"
        case .hermes: "hermes"
        case .cursor: "cursor"
        case .vscode: "vscode"
        case .windsurf: "windsurf"
        case .kiro: "kiro"
        case .opencode: "opencode"
        case .lmstudio: "lmstudio"
        }
    }

    /// What the user pastes by hand: a Terminal command for a CLI, the JSON to merge for a config file.
    public func manualSetup(_ server: MCPSetup, fixture: URL? = nil) -> String? {
        if isManual { return Self.quoted([server.command] + server.args) }
        guard let file = configFile else { return shellCommand(server, fixture: fixture) }
        let document = [file.key: [server.name: server.entry(file.format)]]
        guard let data = try? JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Mirror direct installation, keeping the grant secret in the signed Mac app.
    /// Quote each word independently for the user's interactive zsh or bash.
    public func shellCommand(_ server: MCPSetup, fixture: URL? = nil) -> String? {
        guard usesCLI else { return nil }
        var words = [executableName] + arguments(server)
        if let fixture {
            // A command pasted from the preview must never modify everyday CLI profiles.
            guard let env = try? isolatedEnvironment(in: fixture) else { return nil }
            let profile = env.keys.filter { $0 != "PATH" && $0 != "LANG" }.sorted()
            words = ["env"] + profile.map { $0 + "=" + (env[$0] ?? "") } + words
        } else if self == .codex {
            words = ["env", "-u", "CODEX_HOME"] + words
        }
        return Self.quoted(words)
    }

    static func quoted(_ words: [String]) -> String? {
        guard !words.contains(where: { $0.rangeOfCharacter(from: .newlines) != nil }) else { return nil }
        return words.map { word in
            if !word.isEmpty && word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./".contains($0)) }) {
                return word
            }
            return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    /// Redirect every supported assistant to a separate profile in the test fixture.
    /// Keep the existing Codex directory so a previous test connection can be reused.
    func isolatedEnvironment(in fixture: URL) throws -> [String: String] {
        let directory = fixture.appending(component: executableName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var env = ["PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": directory.path,
                   "LANG": "en_US.UTF-8"]
        switch self {
        case .codex: env["CODEX_HOME"] = directory.path
        case .claude: env["CLAUDE_CONFIG_DIR"] = directory.path
        case .hermes: env["HERMES_HOME"] = directory.path
        default: break // The rest keep their configuration under $HOME.
        }
        return env
    }

    public func arguments(_ server: MCPSetup) -> [String] {
        let command = [server.command] + server.args
        switch self {
        case .codex: return ["mcp", "add", server.name, "--"] + command
        case .claude: return ["mcp", "add", "--transport", "stdio", "--scope", "user", server.name, "--"] + command
        case .gemini, .qwen: return ["mcp", "add", "--scope", "user", server.name] + command
        case .grok: return ["mcp", "add", server.name, "--"] + command
        case .hermes:
            return ["mcp", "add", server.name, "--command", server.command, "--args"] + server.args
        case .claudeDesktop, .geminiApp, .agy, .cursor, .vscode, .windsurf, .kiro, .opencode, .lmstudio: return []
        }
    }

    /// Removes an entry by name from the scope `arguments` writes to.
    func removal(_ name: String) -> [String] {
        switch self {
        case .claude: ["mcp", "remove", "--scope", "user", name]
        case .gemini, .qwen: ["mcp", "remove", "--scope", "user", name]
        default: ["mcp", "remove", name]
        }
    }
}

/// A non-secret stdio configuration. The endpoint and bearer stay together in
/// the Mac's credential store. No URL supplied by a client can redirect them.
public struct MCPSetup: Sendable, Encodable {
    public let command: String
    public let args: [String]
    public let name: String
    /// Builds before 1.9 named each entry after its grant; reconnecting replaces it.
    let legacyName: String

    public init(executable: URL, id: UUID, fixture: URL? = nil) {
        command = executable.path
        name = "mm2t"
        legacyName = "mm2t-" + id.uuidString.lowercased().prefix(8)
        args = ["mm2t-mcp", id.uuidString.lowercased()] + (fixture.map { [$0.path] } ?? [])
    }

    /// A host app may set CODEX_HOME to its own private account. The Codex button
    /// and the Terminal command both target the user's standard Codex profile.
    static func environment(for client: MCPClient, fixture: URL?) throws -> [String: String] {
        if let fixture { return try client.isolatedEnvironment(in: fixture) }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = AssistantCLI.searchPath
        if client == .codex { env.removeValue(forKey: "CODEX_HOME") }
        return env
    }

    // Claude rejects duplicate names. A retry is safe only when the user entry
    // already points at this exact bridge, grant and (if applicable) fixture.
    func matchesClaudeEntry(in environment: [String: String]) -> Bool {
        let home = environment["CLAUDE_CONFIG_DIR"] ?? environment["HOME"] ?? NSHomeDirectory()
        return matchesClaudeFile(URL(filePath: home).appending(component: ".claude.json"), desktop: false)
    }

    private struct ClaudeEntry: Decodable {
        let type: String?
        let command: String?
        let args: [String]?
    }

    private func claudeEntries(_ url: URL) -> [String: ClaudeEntry]? {
        struct Config: Decodable { let mcpServers: [String: ClaudeEntry] }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data).mcpServers
    }

    func matchesClaudeFile(_ url: URL, desktop: Bool) -> Bool {
        guard let entry = claudeEntries(url)?[name] else { return false }
        return (entry.type == "stdio" || (desktop && entry.type == nil)) && launches(entry.command, entry.args)
    }

    /// Claude rejects a second "mm2t". Replace it only when it is another mm2t bridge
    /// (an older grant or app location), never a server the user named mm2t themselves.
    func replacesClaudeEntry(in environment: [String: String]) -> Bool {
        let home = environment["CLAUDE_CONFIG_DIR"] ?? environment["HOME"] ?? NSHomeDirectory()
        guard let entry = claudeEntries(URL(filePath: home).appending(component: ".claude.json"))?[name] else { return false }
        return entry.args?.first == "mm2t-mcp" && entry.command?.hasSuffix("/Contents/MacOS/mm2t") == true &&
            !(entry.command == command && entry.args == args)
    }

    // MARK: Config files mm2t edits itself

    /// This bridge's entry in a config file's own shape.
    func entry(_ format: MCPClient.ConfigFile.Format) -> [String: Any] {
        switch format {
        case .mcpServers: ["command": command, "args": args]
        case .vscode: ["type": "stdio", "command": command, "args": args]
        case .opencode: ["type": "local", "command": [command] + args, "enabled": true]
        }
    }

    /// The command and arguments of an entry, when it is a local stdio server.
    static func launch(_ value: Any, _ format: MCPClient.ConfigFile.Format) -> (command: String, args: [String])? {
        guard let entry = value as? [String: Any] else { return nil }
        switch format {
        case .mcpServers, .vscode:
            if let type = entry["type"] as? String, type != "stdio" { return nil }
            guard let command = entry["command"] as? String else { return nil }
            return (command, entry["args"] as? [String] ?? [])
        case .opencode:
            guard entry["type"] as? String == "local",
                  let words = entry["command"] as? [String], let command = words.first else { return nil }
            return (command, Array(words.dropFirst()))
        }
    }

    /// True only when the assistant's own file exists and never names this grant, so revoking
    /// it cannot cut off a working connection. Unknown files count as in use.
    public static func isUnused(_ id: UUID, by client: MCPClient, fixture: URL?) -> Bool {
        if client == .geminiApp {
            guard let home = home(for: client, fixture: fixture), let rows = geminiAppServers(home: home) else { return false }
            return !rows.contains { $0.args.contains(id.uuidString.lowercased()) }
        }
        let path: String? = switch client {
        case .codex: (try? environment(for: .codex, fixture: fixture))?["CODEX_HOME"].map { $0 + "/config.toml" }
            ?? home(for: client, fixture: fixture)?.appending(path: ".codex/config.toml").path
        case .claude: (try? environment(for: .claude, fixture: fixture)).map { env in
            (env["CLAUDE_CONFIG_DIR"] ?? env["HOME"] ?? NSHomeDirectory()) + "/.claude.json" }
        case .grok: home(for: client, fixture: fixture)?.appending(path: ".grok/config.toml").path
        default: (client.configFile ?? client.cliConfigFile).flatMap { file in home(for: client, fixture: fixture)?.appending(path: file.path).path }
        }
        guard let path, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return false }
        return !text.lowercased().contains(id.uuidString.lowercased())
    }

    /// This grant's bridge, started by this or another copy of mm2t: both reach the same grant.
    func launches(_ command: String?, _ args: [String]?) -> Bool {
        guard let command, args == self.args else { return false }
        return command == self.command || Self.isBridge((command, self.args))
    }

    /// Another grant's or another app copy's bridge, which reconnecting may replace.
    static func isBridge(_ launch: (command: String, args: [String])?) -> Bool {
        guard let launch else { return false }
        return launch.args.first == "mm2t-mcp" && launch.command.hasSuffix("/Contents/MacOS/mm2t")
    }

    static func home(for client: MCPClient, fixture: URL?) -> URL? {
        guard let fixture else { return FileManager.default.homeDirectoryForCurrentUser }
        return (try? client.isolatedEnvironment(in: fixture)["HOME"]).flatMap { $0 }.map { URL(filePath: $0) }
    }

    private static func servers(_ file: MCPClient.ConfigFile, home: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: home.appending(path: file.path)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root[file.key] as? [String: Any]
    }

    func matchesConfig(_ file: MCPClient.ConfigFile, home: URL) -> Bool {
        guard let value = Self.servers(file, home: home)?[name], let launch = Self.launch(value, file.format) else { return false }
        // A turned-off entry is still mm2t's own, so it can be replaced, but it is not connected.
        if file.format == .opencode, (value as? [String: Any])?["enabled"] as? Bool == false { return false }
        if file.format == .mcpServers, (value as? [String: Any])?["disabled"] as? Bool == true { return false }
        return launches(launch.command, launch.args)
    }

    /// A config entry named mm2t that this app did not write is the user's; leave it alone.
    func blocksConfig(_ file: MCPClient.ConfigFile, home: URL) -> Bool {
        guard let value = Self.servers(file, home: home)?[name] else { return false }
        return !Self.isBridge(Self.launch(value, file.format))
    }

    /// Merge this entry into the file and keep everything else. A file that is not plain
    /// JSON (JSONC comments, say) is never rewritten; the user can paste the manual setup.
    func writeConfig(_ file: MCPClient.ConfigFile, home: URL) -> Bool {
        let manager = FileManager.default
        let url = home.appending(path: file.path).resolvingSymlinksInPath()
        var root: [String: Any] = [:]
        var permissions: Any?
        if manager.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url) else { return false }
            if data.contains(where: { !" \t\r\n".utf8.contains($0) }) {
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                root = object
            }
            permissions = try? manager.attributesOfItem(atPath: url.path)[.posixPermissions]
        }
        if root[file.key] != nil, !(root[file.key] is [String: Any]) { return false }
        var servers = root[file.key] as? [String: Any] ?? [:]
        if let current = servers[name], !Self.isBridge(Self.launch(current, file.format)) { return false }
        servers[name] = entry(file.format)
        if let legacy = servers[legacyName], Self.isBridge(Self.launch(legacy, file.format)) {
            servers.removeValue(forKey: legacyName)
        }
        root[file.key] = servers
        do {
            let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (data + Data([10])).write(to: url, options: .atomic)
            if let permissions { try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path) }
            return true
        } catch { return false }
    }

    public func install(_ installation: MCPClient.Installation, fixture: URL? = nil) async -> Bool {
        let client = installation.id
        guard !client.isManual else { return false }
        let args = client.arguments(self)
        if let file = client.configFile {
            guard let home = Self.home(for: client, fixture: fixture) else { return false }
            return await Task.detached { writeConfig(file, home: home) }.value
        }
        if let file = client.cliConfigFile, let home = Self.home(for: client, fixture: fixture), blocksConfig(file, home: home) {
            return false
        }
        let hermes = client == .hermes
        return await Task.detached {
            let process = Process()
            process.executableURL = installation.executable
            process.arguments = args
            let input = Pipe()
            let output = Pipe()
            process.standardOutput = hermes ? output.fileHandleForWriting : FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = hermes ? input.fileHandleForReading : FileHandle.nullDevice
            guard let env = try? Self.environment(for: client, fixture: fixture) else { return false }
            process.currentDirectoryURL = fixture ?? FileManager.default.homeDirectoryForCurrentUser
            process.environment = env
            if hermes {
                try? input.fileHandleForWriting.write(contentsOf: Data([10]))
                try? input.fileHandleForWriting.close()
            }
            func run(_ arguments: [String]) async -> Bool {
                let step = Process()
                step.executableURL = installation.executable
                step.arguments = arguments
                step.environment = env
                step.currentDirectoryURL = process.currentDirectoryURL
                step.standardInput = FileHandle.nullDevice
                step.standardOutput = FileHandle.nullDevice
                step.standardError = FileHandle.nullDevice
                guard (try? step.run()) != nil else { return false }
                for _ in 0..<100 where step.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
                if step.isRunning { step.terminate(); return false }
                return step.terminationStatus == 0
            }
            if client == .claude, replacesClaudeEntry(in: env) {
                guard await run(["mcp", "remove", "--scope", "user", name]) else { return false }
            }
            do { try process.run() } catch { return false }
            // Hermes prompts after discovery and also exits zero on cancellation.
            // Accept its default (all tools within the grant, no save on connection
            // failure), and require confirmation that this specific entry was saved.
            let saved = Task.detached {
                guard hermes else { return true }
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                return text.contains("Saved '" + name + "' to ") && text.contains("tools enabled")
            }
            if hermes { try? output.fileHandleForWriting.close() }
            var installed = false
            for _ in 0..<300 {
                if !process.isRunning {
                    if process.terminationStatus == 0 { installed = await saved.value }
                    else { installed = client == .claude && matchesClaudeEntry(in: env) }
                    break
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning { process.terminate() }
            // Leave one "mm2t" per assistant. Hermes's removal command is unverified, so its old entry stays.
            if installed, !hermes {
                _ = await run(client.removal(legacyName))
            }
            return installed
        }.value
    }
}

extension MCPSetup {
    public enum Check: Sendable, Equatable {
        case notConfigured, disabled, unavailable, available([String])

        public var tools: [String]? {
            if case .available(let names) = self { return names }
            return nil
        }
    }

    struct CodexEntry: Decodable {
        struct Transport: Decodable {
            let type: String
            let command: String
            let args: [String]
        }
        let name: String
        let enabled: Bool
        let transport: Transport
        let enabled_tools: [String]?
        let disabled_tools: [String]?

        func permits(_ name: String) -> Bool {
            (enabled_tools?.contains(name) ?? true) && disabled_tools?.contains(name) != true
        }
    }

    func codexEntry(_ data: Data) -> CodexEntry? {
        guard let entry = try? JSONDecoder().decode(CodexEntry.self, from: data),
              entry.name == name, entry.transport.type == "stdio",
              launches(entry.transport.command, entry.transport.args) else { return nil }
        return entry
    }

    private func codexRegistration(fixture: URL?) async throws -> CodexEntry? {
        guard let cli = AssistantCLI.codexCLI.executable else { return nil }
        let process = Process()
        process.executableURL = cli
        process.arguments = ["mcp", "get", name, "--json"]
        process.environment = try Self.environment(for: .codex, fixture: fixture)
        process.currentDirectoryURL = fixture ?? FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        guard let data = try await Self.output(process, timeout: 5) else { return nil }
        return codexEntry(data)
    }

    /// Verify the client's entry before contacting the signed bridge. Never run
    /// a command read from an external configuration file.
    public func check(client: MCPClient, fixture: URL? = nil) async -> Check {
        var codex: CodexEntry?
        if client == .codex {
            do {
                guard let entry = try await codexRegistration(fixture: fixture) else { return .notConfigured }
                guard entry.enabled else { return .disabled }
                codex = entry
            } catch { return .unavailable }
        } else if client == .claude {
            guard let env = try? Self.environment(for: client, fixture: fixture),
                  matchesClaudeEntry(in: env) else { return .notConfigured }
        } else if client == .geminiApp {
            guard let home = Self.home(for: client, fixture: fixture),
                  Self.geminiAppServers(home: home)?.contains(where: { launches($0.command, $0.args) }) == true else { return .notConfigured }
        } else if let file = client.configFile ?? client.cliConfigFile {
            guard let home = Self.home(for: client, fixture: fixture), matchesConfig(file, home: home) else { return .notConfigured }
        }
        let process = Process()
        process.executableURL = URL(filePath: command)
        process.arguments = args
        let requests = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"mm2t","version":"1"}}}
        {"jsonrpc":"2.0","method":"notifications/initialized"}
        {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}

        """
        do {
            guard let data = try await Self.output(process, input: Data(requests.utf8), timeout: 12) else { return .unavailable }
            let result = Self.checkReplies(data)
            guard let codex, let tools = result.tools else { return result }
            let permitted = tools.filter(codex.permits)
            return permitted.isEmpty ? .disabled : .available(permitted)
        } catch { return .unavailable }
    }

    private static func output(_ process: Process, input: Data? = nil, timeout: Int) async throws -> Data? {
        let stdin = Pipe(), stdout = Pipe()
        if input != nil { process.standardInput = stdin }
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let reader = Task.detached { stdout.fileHandleForReading.readDataToEndOfFile() }
        if let input {
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
        }
        let deadline = ContinuousClock.now + .seconds(timeout)
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard process.terminationStatus == 0 else { return nil }
        return await reader.value
    }

    static func checkReplies(_ data: Data) -> Check {
        struct Reply: Decodable {
            struct Result: Decodable {
                struct Named: Decodable { let name: String }
                let serverInfo: Named?
                let tools: [Named]?
            }
            let jsonrpc: String
            let id: Int
            let result: Result
        }
        let decoder = JSONDecoder()
        // The bridge answers concurrently, so replies may arrive in either order.
        let replies = data.split(separator: 10).compactMap { try? decoder.decode(Reply.self, from: $0) }
            .filter { $0.jsonrpc == "2.0" }.sorted { $0.id < $1.id }
        guard replies.count == 2, data.split(separator: 10).count == 2, let first = replies.first, let second = replies.last,
              first.id == 1, first.result.serverInfo?.name == "mm2t",
              second.id == 2, let tools = second.result.tools,
              tools.contains(where: { $0.name == "meetings_search" }) else { return .unavailable }
        return .available(tools.map(\.name))
    }
}

extension MCPSetup {
    /// The Gemini app's own list of local servers (SwiftData, read only). nil when it cannot be read.
    static func geminiAppServers(home: URL) -> [(command: String, args: [String])]? {
        let url = home.appending(path: "Library/Application Support/com.google.GeminiMacOS/Data/custom-local-mcp-servers.store")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT ZCOMMAND, ZARGUMENTS FROM ZPERSISTENTCUSTOMLOCALMCPSERVER", -1, &statement, nil) == SQLITE_OK
        else { return nil }
        var rows: [(command: String, args: [String])] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let text = sqlite3_column_text(statement, 0) else { continue }
            var args: [String] = []
            if let bytes = sqlite3_column_blob(statement, 1) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                args = (try? NSKeyedUnarchiver.unarchivedObject(ofClasses: [NSArray.self, NSString.self], from: data)) as? [String] ?? []
            }
            rows.append((String(cString: text), args))
        }
        return rows
    }
}
