import Foundation
import MM2TCore

public enum AssistantCLI: String, Sendable {
    case claudeCLI, codexCLI, antigravityCLI

    public var title: String {
        switch self {
        case .claudeCLI: "Claude Code CLI"
        case .codexCLI: "Codex CLI"
        case .antigravityCLI: "Antigravity CLI"
        }
    }

    private var command: String {
        switch self {
        case .claudeCLI: "claude"
        case .codexCLI: "codex"
        case .antigravityCLI: "agy"
        }
    }

    package static var searchPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [ProcessInfo.processInfo.environment["PATH"] ?? "", home + "/.local/bin", home + "/.npm-global/bin",
                home + "/.volta/bin", home + "/Library/pnpm",
                "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].joined(separator: ":")
    }

    public var executable: URL? {
        Self.searchPath.split(separator: ":").filter { $0.hasPrefix("/") }.lazy
            .map { URL(filePath: String($0)).appending(component: command) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public enum Status { case missing, signedIn, signedOut, quotaExceeded, unavailable }

    public func status() async -> Status {
        let login = await loginStatus()
        guard login == .signedIn else { return login }
        do {
            let summary = try await CLILanguageModel(self).summarize(.availabilityCheck)
            let points = summary.decisions + summary.discussionPoints
            return points.contains { !$0.text.isEmpty && !$0.sources.isEmpty } ? .signedIn : .unavailable
        } catch CLIError.quota { return .quotaExceeded }
        catch { return .unavailable }
    }

    private func loginStatus() async -> Status {
        guard executable != nil else { return .missing }
        let arguments: [String] = switch self {
        case .claudeCLI: ["auth", "status", "--json"]
        case .codexCLI: ["login", "status"]
        case .antigravityCLI: ["models"]
        }
        do {
            let (code, stdout, stderr) = try await run(arguments, timeout: 20)
            if self == .claudeCLI, let data = stdout.data(using: .utf8),
               let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let loggedIn = result["loggedIn"] as? Bool { return loggedIn ? .signedIn : .signedOut }
            let message = (stdout + stderr).lowercased()
            if message.contains("not logged in") || message.contains("please sign in") { return .signedOut }
            guard code == 0 else { return .unavailable }
            if self == .codexCLI && message.contains("logged in") { return .signedIn }
            if self == .antigravityCLI && stdout.contains("\t") { return .signedIn }
            return .unavailable
        } catch { return .unavailable }
    }

    fileprivate func answer(_ prompt: String, schema: String? = nil) async throws -> String {
        var arguments: [String] = switch self {
        case .claudeCLI: ["-p", "--tools", "", "--strict-mcp-config", "--no-session-persistence", "--output-format", schema == nil ? "text" : "json"]
        case .codexCLI: ["exec", "--ignore-user-config", "--disable", "shell_tool", "--ephemeral", "--sandbox", "read-only", "--skip-git-repo-check", "--output-last-message", "answer.txt", "-"]
        case .antigravityCLI: ["--sandbox", "--settings", #"{"permissions":{"deny":["command(*)","read_file(*)","write_file(*)","mcp(*)","execute_url(*)"]}}"#, "--disable-slash-commands", "--print-timeout", "270s", "--input-format", "stream-json", "--output-format", "stream-json"]
        }
        if let schema {
            switch self {
            case .claudeCLI: arguments += ["--json-schema", schema]
            case .codexCLI: arguments.insert(contentsOf: ["--output-schema", "schema.json"], at: arguments.count - 1)
            case .antigravityCLI: arguments += ["--json-schema", schema]
            }
        }
        var input = prompt
        if self == .antigravityCLI {
            let message = try JSONSerialization.data(withJSONObject: ["event": "user", "message": ["content": prompt]])
            input = String(decoding: message, as: UTF8.self) + "\n"
        }
        let (code, output, errors) = try await run(arguments, input: input, schema: schema, timeout: 300)
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if self == .claudeCLI, let body = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
           body["is_error"] as? Bool == true {
            let reason = (body["result"] as? String ?? "").lowercased()
            if reason.contains("limit") || reason.contains("quota") { throw CLIError.quota(title) }
            throw CLIError.failed(title)
        }
        if code != 0, errors.contains("RESOURCE_EXHAUSTED") { throw CLIError.quota(title) }
        guard code == 0, !text.isEmpty else { throw CLIError.failed(title) }
        if self == .claudeCLI, schema != nil {
            guard let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let result = body["structured_output"], JSONSerialization.isValidJSONObject(result) else { throw CLIError.failed(title) }
            return String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
        }
        if self == .antigravityCLI {
            struct Event: Decodable {
                struct Result: Decodable { let status: String; let response: String?; let error: String? }
                let event: String
                let result: Result?
            }
            for line in output.split(separator: "\n").reversed() {
                guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.utf8)),
                      event.event == "result", let result = event.result else { continue }
                if result.error?.contains("quota") == true { throw CLIError.quota(title) }
                guard result.status == "SUCCESS" else { throw CLIError.failed(title) }
                if schema != nil,
                   let envelope = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   let payload = envelope["result"] as? [String: Any], let structured = payload["structured_output"],
                   JSONSerialization.isValidJSONObject(structured) {
                    return String(decoding: try JSONSerialization.data(withJSONObject: structured), as: UTF8.self)
                }
                guard let answer = result.response, !answer.isEmpty else { throw CLIError.failed(title) }
                return answer
            }
            throw CLIError.failed(title)
        }
        return text
    }

    // Private files avoid pipe backpressure and keep meeting text out of process arguments.
    private func run(_ arguments: [String], input: String = "", schema: String? = nil, timeout: TimeInterval) async throws -> (Int32, String, String) {
        guard let executable else { throw CLIError.failed(title) }
        let files = FileManager.default
        let directory = files.temporaryDirectory.appending(component: UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        if self == .codexCLI, let schema {
            // Codex strict structured output requires every object schema to reject extra fields.
            let strict = schema.replacingOccurrences(of: #""type":"object""#, with: #""type":"object","additionalProperties":false"#)
            try Data(strict.utf8).write(to: directory.appending(component: "schema.json"))
        }
        let handles = try ["input", "output", "error"].map { name in
            let url = directory.appending(component: name)
            try (name == "input" ? Data(input.utf8) : Data()).write(to: url)
            return try FileHandle(forUpdating: url)
        }
        defer { for handle in handles { try? handle.close() } }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = Self.searchPath
        process.environment = environment
        process.standardInput = handles[0]
        process.standardOutput = handles[1]
        process.standardError = handles[2]
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + .seconds(timeout)
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw CLIError.failed(title) }
            try await Task.sleep(for: .milliseconds(100))
        }
        func read(_ handle: FileHandle) throws -> String {
            try handle.seek(toOffset: 0)
            return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
        }
        let output: String
        if self == .codexCLI, process.terminationStatus == 0, arguments.first == "exec" {
            output = try String(contentsOf: directory.appending(component: "answer.txt"), encoding: .utf8)
        } else {
            output = try read(handles[1])
        }
        return try (process.terminationStatus, output, read(handles[2]))
    }
}

private enum CLIError: LocalizedError, CustomStringConvertible {
    case failed(String), quota(String)
    var errorDescription: String? { description }
    var description: String {
        switch self {
        case .failed(let name): String(localized: "Check the login and availability of \(name).")
        case .quota(let name): String(localized: "The \(name) account has reached its usage limit.")
        }
    }
}

public struct CLILanguageModel: LLMProvider, StructuredGenerator {
    let cli: AssistantCLI
    public init(_ cli: AssistantCLI) { self.cli = cli }
    package var service: Service { .localLLM }
    private var tasks: LLMTasks { LLMTasks(self, cleanChunkCharacters: 2000, maxInputCharacters: 40_000) }
    package func generate(system: String, input: String, schema: JSON) async throws -> String {
        try await cli.answer("\(system)\nReturn only JSON matching this schema:\n\(schema.serialized())\n\n\(input)", schema: schema.serialized())
    }
    public func generateText(system: String, input: String) async throws -> String { try await cli.answer(system + "\n\n" + input) }
    public func inferNames(_ request: NameInferenceRequest) async throws -> [NameGuess] { try await tasks.inferNames(request) }
    public func cleanTranscript(_ transcript: LLMTranscript) async throws -> CleanedTranscript { try await tasks.cleanTranscript(transcript) }
    public func digestPerPerson(_ transcript: LLMTranscript) async throws -> [PersonDigest] { try await tasks.digestPerPerson(transcript) }
    public func summarize(_ request: SummaryRequest) async throws -> Summary { try await tasks.summarize(request) }
    public func rewrite(_ text: String, instruction: String) async throws -> String { try await tasks.rewrite(text, instruction: instruction) }
    public func vocabularyCorrections(from old: String, to new: String) async throws -> [VocabularyCorrection] { try await tasks.vocabularyCorrections(from: old, to: new) }
}
