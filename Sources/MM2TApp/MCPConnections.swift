import Foundation
import Observation

/// The signed-in owner manages authorizations. Only the create response contains a bearer token.
@MainActor @Observable public final class MCPConnections {
    public enum Permission: String, CaseIterable, Sendable {
        case dispatch = "mbot:dispatch", speak = "mbot:speak", edit = "meetings:write"
        case record = "mac:record", rooms = "rooms:write", calendarRead = "calendar:read", calendarWrite = "calendar:write"
    }

    public struct Grant: Decodable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let scopes: [String]
        public let folderIds: [UUID]?
        public var fullAccess: Bool {
            folderIds == nil && Set(scopes).isSuperset(of: Permission.allCases.map(\.rawValue) + ["meetings:read"])
        }
        enum CodingKeys: String, CodingKey { case id, name, scopes, folderIds = "folder_ids" }
    }

    private struct Page: Decodable { let tokens: [Grant] }
    private struct Created: Decodable { let id: UUID; let token: String }
    private struct Request: Encodable { let name: String; let scopes: [String]; let folderIds: [UUID]? }
    private let http: any MbotHTTP
    private let user: String
    private let owner: () -> String?
    public let endpoint: URL
    public private(set) var grants: [Grant] = []
    public private(set) var busy = false
    public private(set) var failed = false
    private var issued: Created?
    public var token: String? { owner() == user ? issued?.token : nil }
    public var issuedID: UUID? { owner() == user ? issued?.id : nil }

    package init(http: any MbotHTTP, apiURL: URL, user: String, owner: @escaping () -> String?) {
        self.http = http
        endpoint = apiURL.appending(component: "mcp")
        self.user = user
        self.owner = owner
    }

    /// A repeated setup may reuse only the same account, client, scope and local credential.
    public func reusableID(client: MCPClient, permissions: Set<Permission>, folderIds: [UUID]?,
                           isLocal: (UUID) -> Bool) -> UUID? {
        guard owner() == user, !busy, !failed else { return nil }
        let scopes = Set(permissions.map(\.rawValue)).union(["meetings:read"])
        return grants.first { grant in
            grant.name == client.rawValue && Set(grant.scopes) == scopes &&
                grant.folderIds.map(Set.init) == folderIds.map(Set.init) && isLocal(grant.id)
        }?.id
    }

    private func prepare(_ client: MCPClient, isLocal: (UUID) -> Bool, save: (UUID, String) throws -> Void,
                         created: inout [UUID]) async throws -> UUID {
        try Task.checkCancellation()
        let permissions = Set(Permission.allCases)
        if let id = reusableID(client: client, permissions: permissions, folderIds: nil, isLocal: isLocal) {
            return id
        }
        await create(name: client.rawValue, permissions: permissions, folderIds: nil)
        defer { forgetToken() }
        guard let id = issuedID, let token else { throw URLError(.badServerResponse) }
        created.append(id)
        try save(id, token)
        return id
    }

    private func rollback(_ created: [UUID], remove: (UUID) -> Void) async {
        // Leaving the page cancels setup. Cleanup still needs a live HTTP task.
        for id in created {
            remove(id)
            await Task { await self.revoke(id) }.value
        }
    }

    /// Each CLI writes its own configuration. Keep successful installs on a partial failure.
    public func connect(_ installations: [MCPClient.Installation], executable: URL, fixture: URL?,
                        isLocal: (UUID) -> Bool, save: (UUID, String) throws -> Void,
                        remove: (UUID) -> Void) async -> Set<MCPClient> {
        guard !installations.isEmpty, !busy, issued == nil, owner() == user else { return [] }
        await refresh()
        guard !failed, !busy else { return [] }
        var installed = Set<MCPClient>()
        for installation in installations {
            guard !Task.isCancelled, owner() == user, !failed else { break }
            var created = [UUID]()
            do {
                let id = try await prepare(installation.id, isLocal: isLocal, save: save, created: &created)
                try Task.checkCancellation()
                let setup = MCPSetup(executable: executable, id: id, fixture: fixture)
                guard await setup.install(installation, fixture: fixture) else { throw CocoaError(.fileWriteUnknown) }
                installed.insert(installation.id)
            } catch {
                await rollback(created, remove: remove)
            }
        }
        return installed
    }

    /// One clipboard write for the whole selection. Existing grants survive a failed batch.
    public func copyCommands(for clients: Set<MCPClient>, executable: URL, fixture: URL?,
                             isLocal: (UUID) -> Bool, save: (UUID, String) throws -> Void,
                             remove: (UUID) -> Void, copy: (String) -> Bool) async -> Bool {
        guard !clients.isEmpty, !busy, issued == nil, owner() == user else { return false }
        await refresh()
        guard !failed, !busy, owner() == user else { return false }
        var created = [UUID]()
        var lines = [String]()
        do {
            for client in MCPClient.allCases where clients.contains(client) {
                let id = try await prepare(client, isLocal: isLocal, save: save, created: &created)
                let server = MCPSetup(executable: executable, id: id, fixture: fixture)
                guard let line = client.manualSetup(server, fixture: fixture) else { throw CocoaError(.fileWriteInvalidFileName) }
                lines.append(line)
            }
            try Task.checkCancellation()
            guard owner() == user, copy(lines.joined(separator: "\n")) else { throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            await rollback(created, remove: remove)
            return false
        }
    }

    public func forgetToken() { issued = nil }

    private func request(_ method: String, id: UUID? = nil, body: Data? = nil, status: Int) async throws -> Data {
        guard owner() == user else { throw CancellationError() }
        let path = ["agent-tokens"] + (id.map { [$0.uuidString.lowercased()] } ?? [])
        let (data, code) = try await http.mbotRequest(method, path: path, query: [], body: body, owner: user)
        guard owner() == user, code == status else { throw URLError(.badServerResponse) }
        return data
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        failed = false
        defer { busy = false }
        do { try await operation() } catch { failed = true }
        if owner() != user { grants = []; forgetToken() }
    }

    public func refresh() async {
        await perform {
            let data = try await request("GET", status: 200)
            grants = try JSONDecoder().decode(Page.self, from: data).tokens
            if let issued, !grants.contains(where: { $0.id == issued.id }) { forgetToken() }
        }
    }

    public func create(name: String, permissions: Set<Permission>, folderIds: [UUID]?) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf16.count <= 80, issued == nil else { return }
        await perform {
            let scopes = ["meetings:read"] + permissions.map(\.rawValue).sorted()
            let body = try JSONEncoder().encode(Request(name: name, scopes: scopes, folderIds: folderIds))
            let data = try await request("POST", body: body, status: 201)
            let created = try JSONDecoder().decode(Created.self, from: data)
            guard !created.token.isEmpty else { throw URLError(.cannotParseResponse) }
            grants.insert(Grant(id: created.id, name: name, scopes: scopes, folderIds: folderIds), at: 0)
            issued = created
        }
    }

    public func revoke(_ id: UUID) async {
        await perform {
            _ = try await request("DELETE", id: id, status: 204)
            grants.removeAll { $0.id == id }
            if issued?.id == id { forgetToken() }
        }
    }
}

extension AppController {
    public func makeMCPConnections() -> MCPConnections? {
        guard let account = collabAccount, let user = account.user else { return nil }
        return MCPConnections(http: account.service, apiURL: account.configuration.apiURL, user: user.id,
                              owner: { account.user?.id })
    }
}
