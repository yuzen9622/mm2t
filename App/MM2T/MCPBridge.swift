import Foundation
import MM2TApp
import MM2TProviders

/// Reuse the signed executable as a stdio client for the stateless JSON MCP
/// endpoint. Enter before SwiftUI initializes, so no library or recorder opens.
@main
enum MM2TEntry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "mm2t-mcp" else {
            if #available(macOS 15, *), BackgroundSession.isTransition {
                BackgroundSession.prepare()
                TransitionApp.main()
            } else {
                MainApp.main()
            }
            return
        }
        guard (3...4).contains(args.count), let id = UUID(uuidString: args[2]) else { exit(2) }
        let fixture = args.count == 4 ? URL(filePath: args[3]) : nil
        // A removed grant still answers, so the assistant can say what to do instead of "failed to start".
        let bridge = try? MCPBridge.load(id: id, fixture: fixture)
        DispatchQueue.global().async {
            MCPBridge.serve(bridge)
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

    private static let output = NSLock()

    private static func write(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        output.lock()
        defer { output.unlock() }
        FileHandle.standardOutput.write(data + Data([10]))
    }

    private static func failure(_ id: Any, _ message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": message]]
    }

    private var server: String {
        endpoint.host.map { host in endpoint.port.map { "\(host):\($0)" } ?? host } ?? endpoint.absoluteString
    }

    private func explain(_ response: URLResponse?, _ error: Error?) -> String {
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 {
                return "mm2t no longer accepts this connection. Reconnect it in mm2t → Mbot → MCP."
            }
            if http.statusCode == 200 { return "mm2t at \(server) sent an unexpected reply. Update mm2t and try again." }
            return "mm2t at \(server) answered HTTP \(http.statusCode). Try again later."
        }
        if (error as? URLError)?.code == .timedOut { return "mm2t at \(server) did not answer in time. Try again." }
        return "Cannot reach mm2t at \(server). Check the network or that the mm2t server is running."
    }

    /// Requests run concurrently, so a long events_read poll never holds up other tools.
    private func forward(_ data: Data, id: Any?, session: URLSession, done: @escaping @Sendable () -> Void) {
        var request = URLRequest(url: endpoint, timeoutInterval: 90)
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = data
        nonisolated(unsafe) let id = id
        session.dataTask(with: request) { data, response, error in
            defer { done() }
            guard let id else { return }
            if let data, (response as? HTTPURLResponse)?.statusCode == 200,
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               object["jsonrpc"] as? String == "2.0", object["id"] != nil {
                Self.write(object)
            } else {
                Self.write(Self.failure(id, explain(response, error)))
            }
        }.resume()
    }

    static func serve(_ bridge: Self?) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 8
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        let pending = DispatchGroup()
        while let line = readLine() {
            autoreleasepool {
                let data = Data(line.utf8)
                guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      message["jsonrpc"] as? String == "2.0", message["method"] is String else { return }
                let id = message["id"].flatMap { $0 is NSNull ? nil : $0 }
                guard let bridge else {
                    if let id { write(failure(id, "This mm2t connection was removed on this Mac. Reconnect it in mm2t → Mbot → MCP.")) }
                    return
                }
                pending.enter()
                bridge.forward(data, id: id, session: session) { pending.leave() }
            }
        }
        pending.wait()
        session.finishTasksAndInvalidate()
    }
}
