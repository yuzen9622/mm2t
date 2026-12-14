import Foundation
import MM2TProviders

public enum MCPClient: String, CaseIterable, Sendable {
    case codex = "Codex"
    case claude = "Claude Code"
    case hermes = "Hermes"
    case agy = "Antigravity"

    private var candidates: [URL] {
        switch self {
        case .codex: return [AssistantCLI.codexCLI.executable].compactMap { $0 }
        case .claude: return [AssistantCLI.claudeCLI.executable].compactMap { $0 }
        case .agy: return [AssistantCLI.antigravityCLI.executable].compactMap { $0 }
        case .hermes:
            let home = FileManager.default.homeDirectoryForCurrentUser
            let paths = AssistantCLI.searchPath.split(separator: ":").filter { $0.hasPrefix("/") }
                .map { URL(filePath: String($0)).appending(component: "hermes") }
            return [home.appending(path: ".hermes/hermes-agent/venv/bin/hermes")] + paths
        }
    }

    public struct Installation: Identifiable, Sendable {
        public let id: MCPClient
        let executable: URL
    }

    public static func installed() async -> [Installation] {
        await discover { $0.candidates }
    }

    static func discover(candidates: @escaping @Sendable (Self) -> [URL]) async -> [Installation] {
        await withTaskGroup(of: Installation?.self) { group in
            for client in allCases {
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
        case .hermes: "hermes"
        case .agy: "agy"
        }
    }

    /// Mirror direct installation, keeping the grant secret in the signed Mac app.
    /// Quote each word independently for the user's interactive zsh or bash.
    public func shellCommand(_ server: MCPSetup) -> String? {
        let words = [executableName] + arguments(server)
        guard !words.contains(where: { $0.rangeOfCharacter(from: .newlines) != nil }) else { return nil }
        return words.map { word in
            if !word.isEmpty && word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_./".contains($0)) }) {
                return word
            }
            return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    /// Redirect every supported CLI to a separate profile in the test fixture.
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
        case .agy: break // Antigravity keeps its MCP config under $HOME/.gemini.
        }
        return env
    }

    public func arguments(_ server: MCPSetup) -> [String] {
        let command = [server.command] + server.args
        switch self {
        case .codex: return ["mcp", "add", server.name, "--"] + command
        case .claude: return ["mcp", "add", "--transport", "stdio", "--scope", "user", server.name, "--"] + command
        case .agy: return ["mcp", "add", server.name, "--"] + command
        case .hermes:
            return ["mcp", "add", server.name, "--command", server.command, "--args"] + server.args
        }
    }
}

/// A non-secret stdio configuration. The endpoint and bearer stay together in
/// the Mac's credential store. No URL supplied by a client can redirect them.
public struct MCPSetup: Sendable, Encodable {
    public let command: String
    public let args: [String]
    public let name: String

    public init(executable: URL, id: UUID, fixture: URL? = nil) {
        command = executable.path
        name = "mm2t-" + id.uuidString.lowercased().prefix(8)
        args = ["mm2t-mcp", id.uuidString.lowercased()] + (fixture.map { [$0.path] } ?? [])
    }

    public var prompt: String {
        let configuration = (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        return String(localized: "Add this local stdio MCP server on this Mac. Keep other connections unchanged. Verify with meeting_status only. Do not join a meeting, record or ask for a token.") + "\n" + configuration
    }

    // Claude rejects duplicate names. A retry is safe only when the user entry
    // already points at this exact bridge, grant and (if applicable) fixture.
    func matchesClaudeEntry(in environment: [String: String]) -> Bool {
        struct Config: Decodable {
            struct Entry: Decodable {
                let type: String?
                let command: String?
                let args: [String]?
            }
            let mcpServers: [String: Entry]
        }
        let home = environment["CLAUDE_CONFIG_DIR"] ?? environment["HOME"] ?? NSHomeDirectory()
        let url = URL(filePath: home).appending(component: ".claude.json")
        guard let data = try? Data(contentsOf: url),
              let entry = try? JSONDecoder().decode(Config.self, from: data).mcpServers[name] else { return false }
        return entry.type == "stdio" && entry.command == command && entry.args == args
    }

    public func install(_ installation: MCPClient.Installation, fixture: URL? = nil) async -> Bool {
        let client = installation.id
        let args = client.arguments(self)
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
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = AssistantCLI.searchPath
            if let fixture {
                do { env = try client.isolatedEnvironment(in: fixture) }
                catch { return false }
                process.currentDirectoryURL = fixture
            } else {
                process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            }
            process.environment = env
            if hermes {
                try? input.fileHandleForWriting.write(contentsOf: Data([10]))
                try? input.fileHandleForWriting.close()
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
            for _ in 0..<300 {
                if !process.isRunning {
                    guard process.terminationStatus == 0 else {
                        return client == .claude && matchesClaudeEntry(in: env)
                    }
                    return await saved.value
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning { process.terminate() }
            return false
        }.value
    }
}
