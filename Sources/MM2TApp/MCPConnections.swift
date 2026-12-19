import Foundation
import Observation

/// The signed-in owner manages authorizations. Only the create response contains a bearer token.
@MainActor @Observable public final class MCPConnections {
    public enum Permission: String, CaseIterable, Sendable {
        case continuous = "mbot:continuous", privateRequests = "mbot:private"
        public static let standard: Set<Permission> = Set(allCases).subtracting([.continuous, .privateRequests])
        case dispatch = "mbot:dispatch", speak = "mbot:speak", edit = "meetings:write"
        case record = "mac:record", rooms = "rooms:write", calendarRead = "calendar:read", calendarWrite = "calendar:write"
    }

    public enum RecordingTarget: String, Decodable, Sendable {
        case thisMac = "this_mac", otherMac = "other_mac", needsSetup = "needs_setup"
    }

    public struct Grant: Decodable, Identifiable, Sendable {
        public let id: UUID
        public let name: String
        public let scopes: [String]
        public let folderIds: [UUID]?
        public var recordingTarget: RecordingTarget?
        var createdAt: String? = nil
        var lastUsedAt: String? = nil
        public var created: Date? { createdAt.flatMap(Self.date) }
        public var lastUsed: Date? { lastUsedAt.flatMap(Self.date) }
        private static func date(_ text: String) -> Date? {
            let format = ISO8601DateFormatter()
            format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = format.date(from: text) { return date }
            format.formatOptions = [.withInternetDateTime]
            return format.date(from: text)
        }
        public var fullAccess: Bool {
            folderIds == nil && Set(scopes).isSuperset(of: Permission.standard.map(\.rawValue) + ["meetings:read"])
        }
        enum CodingKeys: String, CodingKey {
            case id, name, scopes, folderIds = "folder_ids", recordingTarget = "recording_target", createdAt = "created_at", lastUsedAt = "last_used_at"
        }
    }

    private struct Page: Decodable { let tokens: [Grant] }
    private struct Created: Decodable { let id: UUID; let token: String }
    private struct Request: Encodable { let name: String; let scopes: [String]; let folderIds: [UUID]? }
    private let http: any MbotHTTP
    private let user: String
    private let owner: () -> String?
    public let endpoint: URL
    public var folderID: UUID?
    public var selectedFolderIDs: [UUID]? { recordingOnly ? nil : folderID.map { [$0] } }
    public var recordingOnly = false
    public var readOnly = false
    public var allowContinuous = false
    public var allowPrivateRequests = false
    public var selectedPermissions: Set<Permission> {
        if recordingOnly { return [.record] }
        if readOnly { return [] }
        if folderID != nil { return [.edit] }
        var allowed = Permission.standard
        if allowContinuous { allowed.insert(.continuous) }
        if allowPrivateRequests { allowed.insert(.privateRequests) }
        return allowed
    }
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

    private func grantedScopes(_ permissions: Set<Permission>) -> [String] {
        let base = permissions == [.record] ? [] : ["meetings:read"]
        return base + permissions.map(\.rawValue).sorted()
    }

    /// A repeated setup may reuse only the same account, client, scope and local credential.
    public func reusableID(client: MCPClient, permissions: Set<Permission>, folderIds: [UUID]?,
                           isLocal: (UUID) -> Bool) -> UUID? {
        guard owner() == user, !busy, !failed else { return nil }
        let scopes = Set(grantedScopes(permissions))
        return grants.first { grant in
            grant.name == client.rawValue && Set(grant.scopes) == scopes &&
                grant.folderIds.map(Set.init) == folderIds.map(Set.init) &&
                (!permissions.contains(.record) || grant.recordingTarget == .thisMac) && isLocal(grant.id)
        }?.id
    }

    private func prepare(_ client: MCPClient, isLocal: (UUID) -> Bool, save: (UUID, String) throws -> Void,
                         created: inout [UUID]) async throws -> UUID {
        try Task.checkCancellation()
        let permissions = selectedPermissions
        if let id = reusableID(client: client, permissions: permissions, folderIds: selectedFolderIDs, isLocal: isLocal) {
            return id
        }
        await create(name: client.rawValue, permissions: permissions, folderIds: selectedFolderIDs)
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

    private func request(_ method: String, id: UUID? = nil, action: String? = nil, body: Data? = nil, status: Int) async throws -> Data {
        guard owner() == user else { throw CancellationError() }
        let path = ["agent-tokens"] + [id?.uuidString.lowercased(), action].compactMap { $0 }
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
            let scopes = grantedScopes(permissions)
            let body = try JSONEncoder().encode(Request(name: name, scopes: scopes, folderIds: folderIds))
            let data = try await request("POST", body: body, status: 201)
            let created = try JSONDecoder().decode(Created.self, from: data)
            guard !created.token.isEmpty else { throw URLError(.cannotParseResponse) }
            grants.insert(Grant(id: created.id, name: name, scopes: scopes, folderIds: folderIds,
                                recordingTarget: permissions.contains(.record) ? .thisMac : nil), at: 0)
            issued = created
        }
    }

    public func assignRecordingToThisMac(_ id: UUID) async {
        guard grants.contains(where: { $0.id == id && $0.recordingTarget == .needsSetup &&
            $0.scopes.contains(Permission.record.rawValue) }) else { return }
        await perform {
            _ = try await request("POST", id: id, action: "recording-mac", body: Data("{}".utf8), status: 204)
            let data = try await request("GET", status: 200)
            grants = try JSONDecoder().decode(Page.self, from: data).tokens
            guard grants.contains(where: { $0.id == id && $0.recordingTarget == .thisMac }) else {
                throw URLError(.badServerResponse)
            }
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
