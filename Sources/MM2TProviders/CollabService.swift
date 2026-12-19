import Foundation
import MM2TCore
import OSLog

public enum CollabError: Error, Equatable, Sendable {
    case notSignedIn
    case quotaExceeded(used: Int, limit: Int)
    case planRequired
    case roomEnded
    case unreachable
    case server(status: Int)
    case invalidBatch
    case credentialCleanup
    case pendingEndPersistence
}

public enum CollabLoginProvider: String, Sendable { case google, apple }

public struct CollabUser: Codable, Equatable, Sendable {
    public let id: String
    public let email: String
    public let name: String
    public var avatarUrl: String? = nil
}

public struct CollabProfile: Decodable, Sendable {
    public struct Quota: Decodable, Sendable {
        public let used: Int
        public let limit: Int
        public let period: String
    }
    public let user: CollabUser
    public let quota: Quota
    public let plan: CollabPlan?

    private enum CodingKeys: String, CodingKey { case user, quota, plan }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        user = try values.decode(CollabUser.self, forKey: .user)
        quota = try values.decode(Quota.self, forKey: .quota)
        plan = try? values.decodeIfPresent(CollabPlan.self, forKey: .plan)
    }
}

public struct CollabPlan: Decodable, Sendable, Equatable {
    public struct ScheduledChange: Decodable, Sendable, Equatable {
        public let plan: String
        public let at: Date

        private enum CodingKeys: String, CodingKey { case plan, at }

        public init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            plan = try values.decode(String.self, forKey: .plan)
            at = try CollabPlan.date(values.decode(String.self, forKey: .at))
        }
    }

    public struct StoredMeetings: Decodable, Sendable, Equatable {
        public let limit: Int?
        public let used: Int?
    }

    public let storedMeetings: StoredMeetings?
    public let name: String
    public let status: String
    public let periodEnd: Date
    public let minutesLimit: Int
    public let usedSeconds: Int
    public let asksLimit: Int?
    public let asksUsed: Int
    public let scheduledChange: ScheduledChange?

    private enum CodingKeys: String, CodingKey { case name, status, period, minutes, ai, scheduledChange, storedMeetings }
    private struct Period: Decodable { let end: String }
    private struct Minutes: Decodable { let limit: Int; let usedSeconds: Int }
    private struct AI: Decodable { let asksLimit: Int?; let asksUsed: Int }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        status = try values.decode(String.self, forKey: .status)
        periodEnd = try Self.date(values.decode(Period.self, forKey: .period).end)
        let minutes = try values.decode(Minutes.self, forKey: .minutes)
        minutesLimit = minutes.limit
        usedSeconds = minutes.usedSeconds
        let ai = try values.decode(AI.self, forKey: .ai)
        asksLimit = ai.asksLimit
        asksUsed = ai.asksUsed
        scheduledChange = try values.decodeIfPresent(ScheduledChange.self, forKey: .scheduledChange)
        storedMeetings = try values.decodeIfPresent(StoredMeetings.self, forKey: .storedMeetings)
    }

    private static func date(_ value: String) throws -> Date {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) { return date }
        return try Date.ISO8601FormatStyle().parse(value)
    }
}

public struct CollabRoom: Decodable, Equatable, Sendable {
    public let roomId: String
    public let shareUrl: URL
    public let hostUrl: URL
}

public struct CollabRoomComponents: Decodable, Sendable {
    public enum Status: String, Decodable, Sendable { case live, ended }
    public let status: Status
    public let components: [CollabComponent]
    package let version: String?
}

public struct CollabOpBatch: Encodable, Equatable, Sendable {
    static let byteLimit = 262_144
    public let batchId: UUID
    public let ops: [CollabOp]
    package struct Agent: Encodable, Equatable, Sendable {
        let version: String
        let comment: String?
    }
    package private(set) var agent: Agent?

    package init(_ ops: [CollabOp], batchId: UUID, version: String, comment: String?) {
        self.init(ops, batchId: batchId)
        agent = Agent(version: version, comment: comment)
    }

    public init(_ ops: [CollabOp], batchId: UUID = UUID()) {
        self.batchId = batchId
        self.ops = ops
    }
}

public struct CollabOpsResult: Decodable, Sendable {
    public let applied: Int
    public let duplicate: Bool
}

public actor CollabService {
    public enum RoomAISource: String, Sendable { case own, hosted }

    private static let logger = Logger(subsystem: "dev.mm2t.app", category: "Collaboration")
    private struct Tokens: Codable, Equatable, Sendable {
        let accessToken: String
        let refreshToken: String
    }

    private struct StoredLogin: Codable {
        let apiURL: URL
        let tokens: Tokens
        let user: CollabUser?
    }

    private nonisolated static func storedLogin(_ secret: Secret, for url: URL) -> StoredLogin? {
        guard let stored = try? JSONDecoder().decode(StoredLogin.self, from: Data(secret.revealed.utf8)),
              stored.apiURL == url else { return nil }
        return stored
    }

    package nonisolated static func storedAccessToken(_ secret: Secret, for url: URL) -> Secret? {
        guard let stored = storedLogin(secret, for: url) else { return nil }
        let token = Secret(stored.tokens.accessToken)
        return token.isEmpty ? nil : token
    }

    private struct Login: Decodable, Sendable {
        let accessToken: String
        let refreshToken: String
        var user: CollabUser
        var tokens: Tokens { Tokens(accessToken: accessToken, refreshToken: refreshToken) }
    }

    private struct Logout: Decodable { let ok: Bool }
    private struct End: Decodable { let status: CollabRoomComponents.Status }

    private struct Failure: Decodable {
        let error: String
        let used: Int?
        let limit: Int?
    }

    private struct Request: Sendable {
        let path: [String]
        let method: String
        let body: Data?
        let query: [URLQueryItem]
        let contentType: String
        let gzip: Bool
        let rawStatus: Bool

        init(_ path: String...) { self.init(path: path, method: "GET", body: nil) }
        init(post path: [String]) { self.init(path: path, method: "POST", body: nil) }
        init(post path: [String], body: some Encodable) throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            self.init(path: path, method: "POST", body: try encoder.encode(body))
        }
        init(path: [String], method: String, body: Data?, query: [URLQueryItem] = [],
             gzip: Bool = false, rawStatus: Bool = false, contentType: String = "application/json") {
            self.path = path
            self.method = method
            self.body = body
            self.query = query
            self.contentType = contentType
            self.gzip = gzip
            self.rawStatus = rawStatus
        }
    }

    private let baseURL: URL
    private let session: URLSession
    private let load: @Sendable () throws -> Secret?
    private let save: @Sendable (Secret) throws -> Void
    private var didLoad = false
    private var tokens: Tokens?
    package private(set) var signedInUser: CollabUser?
    private var generation = 0
    private var avatarRevision = 0
    private var refreshing: Task<Tokens, any Error>?
    private var observers: [UUID: AsyncStream<Bool>.Continuation] = [:]

    public init(baseURL: URL, session: URLSession = .shared,
                load: @escaping @Sendable () throws -> Secret?, save: @escaping @Sendable (Secret) throws -> Void) {
        self.baseURL = baseURL
        self.session = session
        self.load = load
        self.save = save
    }

    public nonisolated func authStartURL(_ provider: CollabLoginProvider, codeChallenge: String) -> URL {
        url(["auth", provider.rawValue, "start"]).appending(queryItems: [
            .init(name: "redirect", value: "mm2t://auth"),
            .init(name: "code_challenge", value: codeChallenge),
            .init(name: "code_challenge_method", value: "S256"),
        ])
    }

    public var isAuthenticated: Bool { (try? currentTokens()) != nil }

    public func signInChanges() -> AsyncStream<Bool> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .unbounded)
        observers[id] = continuation
        continuation.yield((try? currentTokens()) != nil)
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream
    }

    private func removeObserver(_ id: UUID) { observers[id] = nil }

    public func exchange(code: String, codeVerifier: String) async throws -> CollabUser {
        let version = generation
        let request = try Request(post: ["auth", "exchange"], body: ["code": code, "codeVerifier": codeVerifier])
        let login = try await decode(Login.self, from: request)
        try Task.checkCancellation()
        guard version == generation else { throw CollabError.notSignedIn }
        try store(login)
        generation += 1
        refreshing?.cancel()
        refreshing = nil
        return login.user
    }

    public func refresh() async throws {
        _ = try await renew(after: currentTokens(), generation: generation)
    }

    /// The access token for hosted-plan requests, renewed first when it expires within a minute.
    public func accessToken(now: Date = Date()) async throws -> Secret {
        let current = try currentTokens()
        guard let expiry = Self.expiry(of: current.accessToken), expiry.timeIntervalSince(now) < 60 else {
            return Secret(current.accessToken)
        }
        return Secret(try await renew(after: current, generation: generation).accessToken)
    }

    /// A replacement for a token the server rejected; a token already replaced is not renewed twice.
    public func renewAccessToken(after rejected: Secret) async throws -> Secret {
        let current = try currentTokens()
        guard current.accessToken == rejected.revealed else { return Secret(current.accessToken) }
        return Secret(try await renew(after: current, generation: generation).accessToken)
    }

    /// The JWT `exp` claim, read without verifying: only the server decides validity.
    nonisolated static func expiry(of token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        struct Claims: Decodable { let exp: Double }
        guard let data = Data(base64Encoded: payload), let claims = try? JSONDecoder().decode(Claims.self, from: data) else { return nil }
        return Date(timeIntervalSince1970: claims.exp)
    }

    public func logout() async throws {
        let version = generation
        if let refreshing { _ = try await refreshing.value }
        guard version == generation else { throw CollabError.notSignedIn }
        let current = try currentTokens()
        let cleanup = Result { try invalidate() }
        let request = try Request(post: ["auth", "logout"], body: ["refreshToken": current.refreshToken])
        do {
            let response = try await send(request)
            guard try parse(Logout.self, from: response).ok else { throw CollabError.server(status: response.1) }
        } catch {
            try cleanup.get()
            throw error
        }
        try cleanup.get()
    }

    public func me() async throws -> CollabProfile {
        let version = generation
        let revision = avatarRevision
        let profile = try parse(CollabProfile.self, from: await authorized(Request("me")))
        guard version == generation else { throw CollabError.notSignedIn }
        guard revision == avatarRevision else { throw CancellationError() }
        signedInUser = profile.user
        return profile
    }

    /// Passing nil removes the upload and restores the provider's current photo.
    package func updateAvatar(jpeg: Data?, owner: String) async throws -> CollabUser {
        struct Response: Decodable { let user: CollabUser }
        let version = generation
        let request = Request(path: ["me", "avatar"], method: "PUT",
                              body: jpeg ?? Data(#"{"source":"account"}"#.utf8),
                              contentType: jpeg == nil ? "application/json" : "image/jpeg")
        let response = try parse(Response.self, from: await authorized(request, owner: owner))
        guard version == generation, signedInUser?.id == owner, response.user.id == owner else {
            throw CollabError.notSignedIn
        }
        avatarRevision += 1
        signedInUser = response.user
        return response.user
    }

    public func billingHandoff() async throws -> URL {
        struct Handoff: Decodable { let url: URL }
        let version = generation
        let handoff = try parse(Handoff.self, from: await authorized(Request(post: ["billing", "handoff"])))
        guard version == generation else { throw CollabError.notSignedIn }
        return handoff.url
    }

    public func createRoom(title: String, owner: String, aiSource: RoomAISource) async throws -> CollabRoom {
        let request = try Request(post: ["rooms"], body: ["title": title, "aiSource": aiSource.rawValue])
        return try parse(CollabRoom.self, from: await authorized(request, owner: owner))
    }

    package func hostCode(for id: String, owner: String) async throws -> String {
        struct HostCode: Decodable { let code: String }
        let request = Request(post: ["rooms", id, "host-code"])
        let result = try parse(HostCode.self, from: await authorized(request, owner: owner))
        guard !result.code.isEmpty else { throw CollabError.server(status: 200) }
        return result.code
    }

    public func endRoom(_ id: String, owner: String) async throws {
        let response = try await authorized(Request(post: ["rooms", id, "end"]), owner: owner)
        guard try parse(End.self, from: response).status == .ended else { throw CollabError.server(status: response.1) }
    }

    public func components(in id: String, owner: String) async throws -> CollabRoomComponents {
        try parse(CollabRoomComponents.self, from: await authorized(Request("rooms", id, "components"), owner: owner),
                  decoder: CollabComponent.snapshotDecoder())
    }

    @discardableResult
    public func sendOps(_ batch: CollabOpBatch, to id: String, owner: String) async throws -> CollabOpsResult {
        let request = try Request(post: ["rooms", id, "ops"], body: batch)
        guard batch.ops.count <= 200, (request.body?.count ?? 0) <= CollabOpBatch.byteLimit else { throw CollabError.invalidBatch }
        return try parse(CollabOpsResult.self, from: await authorized(request, owner: owner))
    }

    private func currentTokens() throws -> Tokens {
        if !didLoad {
            if let secret = try load() {
                if let stored = Self.storedLogin(secret, for: baseURL) {
                    tokens = stored.tokens
                    signedInUser = stored.user
                }
            }
            didLoad = true
        }
        guard let tokens else { throw CollabError.notSignedIn }
        return tokens
    }

    private func store(_ login: Login) throws {
        let stored = StoredLogin(apiURL: baseURL, tokens: login.tokens, user: login.user)
        try save(Secret(String(decoding: JSONEncoder().encode(stored), as: UTF8.self)))
        tokens = login.tokens
        signedInUser = login.user
        didLoad = true
        for observer in observers.values { observer.yield(true) }
    }

    private func invalidate() throws {
        generation += 1
        refreshing?.cancel()
        refreshing = nil
        tokens = nil
        signedInUser = nil
        didLoad = true
        for observer in observers.values { observer.yield(false) }
        do { try save(Secret("")) }
        catch {
            Self.logger.error("Could not delete collaboration credentials: \(String(describing: error), privacy: .private)")
            throw CollabError.credentialCleanup
        }
    }

    private func renew(after previous: Tokens, generation version: Int) async throws -> Tokens {
        guard version == generation else { throw CollabError.notSignedIn }
        let current = try currentTokens()
        if current != previous { return current }
        if let refreshing { return try await refreshing.value }
        let task = Task {
            defer { if version == generation { refreshing = nil } }
            do {
                let request = try Request(post: ["auth", "refresh"], body: ["refreshToken": current.refreshToken])
                let revision = avatarRevision
                var login = try await decode(Login.self, from: request)
                guard version == generation, signedInUser == nil || signedInUser?.id == login.user.id else {
                    throw CollabError.notSignedIn
                }
                // Older refresh responses omit the photo. Only a full profile can confirm removal.
                if revision != avatarRevision || login.user.avatarUrl == nil { login.user.avatarUrl = signedInUser?.avatarUrl }
                try store(login)
                return login.tokens
            } catch CollabError.notSignedIn {
                if version == generation { try invalidate() }
                throw CollabError.notSignedIn
            }
        }
        refreshing = task
        return try await task.value
    }

    package func syncRequest(_ method: String, path: [String], query: [URLQueryItem],
                             body: Data?, gzip: Bool, owner: String) async throws -> (Data, Int) {
        try await authorized(Request(path: ["sync"] + path, method: method, body: body,
                                     query: query, gzip: gzip, rawStatus: true), owner: owner)
    }

    /// Mbot and Mac-command endpoints: any status comes back to the caller, like sync.
    package func downloadMbotRecording(_ id: String, owner: String, to destination: URL) async throws {
        let token = try await accessToken()
        guard signedInUser?.id == owner else { throw CollabError.notSignedIn }
        var request = URLRequest(url: url(["mbot", "attendances", id, "recording"]), timeoutInterval: 600)
        request.setValue("Bearer " + token.revealed, forHTTPHeaderField: "Authorization")
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        guard signedInUser?.id == owner else { throw CollabError.notSignedIn }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.mimeType == "audio/wav" else {
            throw URLError(.badServerResponse)
        }
        try FileManager.default.moveItem(at: file, to: destination)
    }

    package func mbotSocket(owner: String, channel: String = "stream", voices: Bool = false) async throws -> URLSessionWebSocketTask {
        let token = try await accessToken()
        guard owner == signedInUser?.id else { throw CollabError.notSignedIn }
        var parts = URLComponents(url: url(["mbot", channel]), resolvingAgainstBaseURL: true)
        parts?.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        if voices { parts?.queryItems = [URLQueryItem(name: "voices", value: "1")] }
        guard let endpoint = parts?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: endpoint)
        request.setValue("Bearer " + token.revealed, forHTTPHeaderField: "Authorization")
        return session.webSocketTask(with: request)
    }

    package func mbotRequest(_ method: String, path: [String], query: [URLQueryItem],
                             body: Data?, owner: String) async throws -> (Data, Int) {
        try await authorized(Request(path: path, method: method, body: body,
                                     query: query, gzip: false, rawStatus: true), owner: owner)
    }

    private func authorized(_ request: Request, owner: String? = nil) async throws -> (Data, Int) {
        let original = try currentTokens()
        if let owner, owner != signedInUser?.id { throw CollabError.notSignedIn }
        let version = generation
        do { return try await send(request, bearer: original.accessToken) }
        catch CollabError.notSignedIn {
            try Task.checkCancellation()
            let replacement = try await renew(after: original, generation: version)
            try Task.checkCancellation()
            guard version == generation else { throw CollabError.notSignedIn }
            do { return try await send(request, bearer: replacement.accessToken) }
            catch CollabError.notSignedIn {
                if version == generation, tokens == replacement { try invalidate() }
                throw CollabError.notSignedIn
            }
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from request: Request) async throws -> T {
        try parse(type, from: await send(request))
    }

    private func parse<T: Decodable>(_ type: T.Type, from response: (Data, Int), decoder: JSONDecoder = JSONDecoder()) throws -> T {
        do { return try decoder.decode(type, from: response.0) }
        catch { throw CollabError.server(status: response.1) }
    }

    private nonisolated func url(_ path: [String]) -> URL {
        path.reduce(baseURL.appending(component: "v1")) { $0.appending(component: $1) }
    }

    private func send(_ request: Request, bearer: String? = nil) async throws -> (Data, Int) {
        try Task.checkCancellation()
        let endpoint = url(request.path)
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        if !request.query.isEmpty { components?.queryItems = request.query }
        guard let address = components?.url else { throw CollabError.unreachable }
        var call = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        call.httpMethod = request.method
        call.httpBody = request.body
        call.setValue("application/json", forHTTPHeaderField: "Accept")
        if request.body != nil { call.setValue(request.contentType, forHTTPHeaderField: "Content-Type") }
        if request.gzip { call.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }
        if let bearer { call.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let result: (Data, URLResponse)
        do { result = try await session.data(for: call) }
        catch {
            try Task.checkCancellation()
            throw CollabError.unreachable
        }
        guard let response = result.1 as? HTTPURLResponse else { throw CollabError.unreachable }
        let status = response.statusCode
        guard !(200..<300).contains(status) else { return (result.0, status) }
        if status == 401 { throw CollabError.notSignedIn }
        if request.rawStatus { return (result.0, status) }
        let failure = try? JSONDecoder().decode(Failure.self, from: result.0)
        if status == 403, failure?.error == "plan_required" { throw CollabError.planRequired }
        if status == 429, failure?.error == "quota_exceeded", let used = failure?.used, let limit = failure?.limit {
            throw CollabError.quotaExceeded(used: used, limit: limit)
        }
        if status == 409, failure?.error == "room_ended" { throw CollabError.roomEnded }
        throw CollabError.server(status: status)
    }
}

package struct RoomTurn: Codable, Sendable, Identifiable, Equatable {
    package let id: UUID
    package let author: String
    package let question: String
    package var answer: String?
    package var failed: Bool
    package var stopped: Bool?
    package var host: Bool?
    package var thoughtSeconds: Int?
    package var readTranscript: Bool?

    package init(id: UUID = UUID(), author: String, question: String, answer: String? = nil, failed: Bool = false) {
        self.id = id
        self.author = author
        self.question = question
        self.answer = answer
        self.failed = failed
    }
}

package struct RoomChatSnapshot: Decodable, Sendable {
    package let revision: Int
    package let turns: [RoomTurn]?
}

extension CollabService {
    package func syncChat(in room: String, owner: String, revision: Int, wait: Bool) async throws -> RoomChatSnapshot {
        struct Sync: Encodable { let action = "sync"; let revision: Int; let wait: Bool }
        let request = try Request(post: ["rooms", room, "assistant"], body: Sync(revision: revision, wait: wait))
        return try parse(RoomChatSnapshot.self, from: await authorized(request, owner: owner))
    }

    package func ask(in room: String, owner: String, id: UUID, question: String) async throws {
        let request = try Request(post: ["rooms", room, "assistant", "ask"],
                                  body: ["action": "ask", "id": id.uuidString.lowercased(), "question": question])
        _ = try parse(RoomChatSnapshot.self, from: await authorized(request, owner: owner))
    }

    package func activity(in room: String, owner: String, stage: String) async throws {
        let request = try Request(post: ["rooms", room, "assistant"], body: ["action": "activity", "stage": stage])
        _ = try parse(RoomChatSnapshot.self, from: await authorized(request, owner: owner))
    }

    package func preview(in room: String, owner: String, id: UUID, text: String) async throws {
        let body = ["action": "preview", "id": id.uuidString.lowercased(), "text": text]
        let request = try Request(post: ["rooms", room, "assistant"], body: body)
        _ = try parse(RoomChatSnapshot.self, from: await authorized(request, owner: owner))
    }

    package func reply(in room: String, owner: String, turn: RoomTurn) async throws {
        var body: [String: CollabJSON] = [
            "action": .string(turn.stopped == true ? "stop" : "answer"),
            "id": .string(turn.id.uuidString.lowercased()),
            "answer": turn.answer.map(CollabJSON.string) ?? .null
        ]
        if let seconds = turn.thoughtSeconds { body["thoughtSeconds"] = .number(Double(seconds)) }
        if let read = turn.readTranscript { body["readTranscript"] = .bool(read) }
        let request = try Request(post: ["rooms", room, "assistant"], body: body)
        _ = try parse(RoomChatSnapshot.self, from: await authorized(request, owner: owner))
    }
}
