import Foundation
import MM2TProviders

public enum MCPClient: String, CaseIterable, Sendable {
    case codex = "Codex"
    case claude = "Claude Code"
    case hermes = "Hermes"
    case agy = "Antigravity"
    case grok = "Grok"
    case deepSeek = "DeepSeek"

    public var viaHermes: Bool { self == .grok || self == .deepSeek }

    public var executable: URL? {
        switch self {
        case .codex: return AssistantCLI.codexCLI.executable
        case .claude: return AssistantCLI.claudeCLI.executable
        case .agy: return AssistantCLI.antigravityCLI.executable
        case .hermes, .grok, .deepSeek:
            let home = FileManager.default.homeDirectoryForCurrentUser
            return [home.appending(path: ".local/bin/hermes"), home.appending(path: ".hermes/hermes-agent/venv/bin/hermes"),
                    URL(filePath: "/opt/homebrew/bin/hermes"), URL(filePath: "/usr/local/bin/hermes")]
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
    }

    public func arguments(_ server: MCPSetup) -> [String] {
        let command = [server.command] + server.args
        switch self {
        case .codex: return ["mcp", "add", server.name, "--"] + command
        case .claude: return ["mcp", "add", "--scope", "user", "--transport", "stdio", server.name, "--"] + command
        case .agy: return ["mcp", "add", server.name, "--"] + command
        case .hermes, .grok, .deepSeek:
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

    public func install(_ client: MCPClient, fixture: URL? = nil) async -> Bool {
        guard let executable = client.executable else { return false }
        let args = client.arguments(self)
        let hermes = client == .hermes || client.viaHermes
        return await Task.detached {
            let process = Process()
            process.executableURL = executable
            process.arguments = args
            let input = Pipe()
            let output = Pipe()
            process.standardOutput = hermes ? output.fileHandleForWriting : FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.standardInput = hermes ? input.fileHandleForReading : FileHandle.nullDevice
            var env = ProcessInfo.processInfo.environment
            if let fixture {
                // The isolated build never registers with an everyday client profile.
                guard client == .codex else { return false }
                let directory = fixture.appending(path: "codex")
                do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
                catch { return false }
                env = ["PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": fixture.path,
                       "CODEX_HOME": directory.path, "LANG": "en_US.UTF-8"]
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
                    guard process.terminationStatus == 0 else { return false }
                    return await saved.value
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if process.isRunning { process.terminate() }
            return false
        }.value
    }
}
