import Foundation
import MM2TApp
import MM2TProviders

/// Reuse the signed executable as a stdio client for the stateless JSON MCP
/// endpoint. Enter before SwiftUI initializes, so no library or recorder opens.
@main
enum MM2TEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "mm2t-mcp" else { MainApp.main(); return }
        guard (3...4).contains(args.count), let id = UUID(uuidString: args[2]) else { exit(2) }
        let fixture = args.count == 4 ? URL(filePath: args[3]) : nil
        guard let bridge = try? MCPBridge.load(id: id, fixture: fixture) else { exit(1) }
        DispatchQueue.global().async {
            bridge.serve()
            exit(0)
        }
        dispatchMain()
    }
}

struct MCPBridge: Codable, Sendable {
    let endpoint: URL
    let token: String

    private static func credentials(_ id: UUID) -> KeychainCredentialStore {
        let service = (Bundle.main.bundleIdentifier ?? "dev.mm2t.app") + ".mcp." + id.uuidString
        return KeychainCredentialStore(service: service)
    }

    /// Test profiles explicitly disable Keychain access. Only a marked debug
    /// fixture can provide a private file, and only for its own loopback API.
    private static func file(_ id: UUID, _ fixture: URL) throws -> URL {
        #if DEBUG
        let marker = fixture.appending(component: "assistant-fixture.txt")
        if try String(contentsOf: marker, encoding: .utf8) == "synthetic-assistant-fixture-v1" {
            return fixture.appending(component: ".mcp-" + id.uuidString)
        }
        #endif
        throw CocoaError(.fileReadNoPermission)
    }

    func save(id: UUID, fixture: URL?) throws {
        let data = try JSONEncoder().encode(self)
        if let fixture {
            guard ["localhost", "127.0.0.1"].contains(endpoint.host) else { throw URLError(.badURL) }
            let url = try Self.file(id, fixture)
            let fd = open(url.path, O_CREAT | O_WRONLY | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: data)
            try file.close()
        } else {
            try Self.credentials(id).save(Secret(data.base64EncodedString()), for: .selfHostedToken)
        }
    }

    static func load(id: UUID, fixture: URL?) throws -> Self {
        let data: Data
        if let fixture {
            data = try Data(contentsOf: file(id, fixture))
        } else {
            guard let secret = try credentials(id).read(.selfHostedToken), let raw = Data(base64Encoded: secret.revealed)
            else { throw CocoaError(.fileReadNoPermission) }
            data = raw
        }
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.endpoint.scheme == "https" || (value.endpoint.scheme == "http" && ["localhost", "127.0.0.1"].contains(value.endpoint.host)),
              value.endpoint.user == nil, value.endpoint.password == nil, value.endpoint.lastPathComponent == "mcp",
              !value.token.isEmpty else { throw URLError(.badURL) }
        return value
    }

    static func remove(id: UUID, fixture: URL?) {
        if let fixture {
            if let url = try? file(id, fixture) { try? FileManager.default.removeItem(at: url) }
        } else { try? credentials(id).delete(.selfHostedToken) }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func serveLine(_ line: String, session: URLSession) {
        let data = Data(line.utf8)
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              message["jsonrpc"] as? String == "2.0", message["method"] is String else { return }
        var request = URLRequest(url: endpoint, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = data
        let done = DispatchSemaphore(value: 0)
        let expectsReply = message["id"] != nil
        let failure = try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": message["id"] ?? NSNull(),
            "error": ["code": -32000, "message": "mm2t unavailable. Check your connection and MCP authorization."]
        ] as [String: Any])
        session.dataTask(with: request) { data, response, _ in
            defer { done.signal() }
            guard expectsReply else { return }
            var reply = failure
            if let data, let http = response as? HTTPURLResponse, http.statusCode == 200,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["jsonrpc"] as? String == "2.0", object["id"] != nil {
                reply = try? JSONSerialization.data(withJSONObject: object)
            }
            if let reply { FileHandle.standardOutput.write(reply + Data([10])) }
        }.resume()
        done.wait()
    }

    func serve() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        while let line = readLine() { autoreleasepool { serveLine(line, session: session) } }
    }
}
