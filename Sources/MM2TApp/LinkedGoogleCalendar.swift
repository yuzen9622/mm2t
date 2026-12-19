import Foundation

/// Signed-in Macs use one Google consent for Calendar and Meet. The browser
/// returns only a completion signal. Google credentials stay on the server.
@MainActor final class LinkedGoogleCalendar: CalendarSource {
    nonisolated let kind = CalendarSourceKind.google
    private let local: any CalendarSource
    private let http: any MbotHTTP
    private let owner: () -> String?
    private let authorize: (URL) async throws -> URL
    private var lastCheck: Date?
    private var checkedOwner: String?
    private var revision = 0
    private var linkedID: String?
    var meetingID: String? { checkedOwner == owner() ? linkedID : nil }
    var signedIn: Bool { owner() != nil }

    init(local: any CalendarSource, http: any MbotHTTP, owner: @escaping () -> String?,
         authorize: @escaping (URL) async throws -> URL = { try await WebAuthentication.authorize($0, callbackScheme: "mm2t") }) {
        self.local = local
        self.http = http
        self.owner = owner
        self.authorize = authorize
    }

    private struct Status: Decodable { let google: Bool; let meetingAccountId: String? }
    private struct Link: Decodable { let url: URL }

    func refreshStatus() async -> CalendarConnection {
        revision += 1
        lastCheck = nil
        return await status()
    }

    func status() async -> CalendarConnection {
        guard let user = owner() else {
            revision += 1
            checkedOwner = nil
            linkedID = nil
            lastCheck = nil
            return await local.status()
        }
        if checkedOwner != user || (lastCheck?.timeIntervalSinceNow ?? -60) < -30 {
            let check = revision
            let result = try? await http.mbotRequest("GET", path: ["calendar"], query: [], body: nil, owner: user)
            guard owner() == user, !Task.isCancelled else { return .disconnected }
            if check == revision, let (data, code) = result, code == 200, let status = try? JSONDecoder().decode(Status.self, from: data) {
                checkedOwner = user
                linkedID = status.google ? status.meetingAccountId : nil
                lastCheck = Date()
            }
        }
        if meetingID != nil { return .connected }
        // Existing on-device grants keep working until the user chooses the combined connection.
        return await local.status() == .connected ? .connected : .disconnected
    }

    func connect() async throws {
        guard let user = owner() else { return try await local.connect() }
        let (data, status) = try await http.mbotRequest("POST", path: ["calendar","google","connect"], query: [],
                                                      body: Data(#"{"client":"mac"}"#.utf8), owner: user)
        guard status == 200, user == owner(),
              let url = try? JSONDecoder().decode(Link.self, from: data).url,
              url.scheme == "https", url.host == "accounts.google.com", url.user == nil, url.password == nil,
              let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "state" })?.value,
              state.hasPrefix("mac.") else { throw CalendarError.signInFailed }
        let result = try await authorize(url)
        guard user == owner(), result.scheme == "mm2t", result.host == "calendar",
              URLComponents(url: result, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "state" })?.value == state
        else { throw CalendarError.signInFailed }
        if result.path == "/cancelled" { throw CalendarError.cancelled }
        guard result.path == "/connected" else { throw CalendarError.signInFailed }
        guard await refreshStatus() == .connected, user == owner(), meetingID != nil else { throw CalendarError.signInFailed }
    }

    func disconnect() async {
        guard let id = meetingID else { await local.disconnect(); return }
        guard let user = owner() else { return }
        let result = try? await http.mbotRequest("DELETE", path: ["mbot","accounts",id], query: [], body: nil, owner: user)
        guard owner() == user, meetingID == id, result?.1 == 200 else { return }
        revision += 1
        linkedID = nil
        lastCheck = nil
    }

    func events(from start: Date, to end: Date) async throws -> [CalendarEvent] {
        guard let user = owner(), let id = meetingID else { return try await local.events(from: start, to: end) }
        var events: [CalendarEvent] = []
        var next: String?
        for _ in 0..<5 {
            var query = [URLQueryItem(name: "from", value: start.ISO8601Format()),
                         URLQueryItem(name: "to", value: end.ISO8601Format())]
            if let next { query.append(URLQueryItem(name: "pageToken", value: next)) }
            let (data, status) = try await http.mbotRequest("GET", path: ["calendar","google","events"],
                                                          query: query, body: nil, owner: user)
            guard user == owner(), id == meetingID else { throw CalendarError.signedOut }
            if status == 409 {
                revision += 1
                linkedID = nil
                lastCheck = Date()
                throw CalendarError.signedOut
            }
            guard status == 200 else { throw CalendarError.unreachable }
            let page = try GoogleCalendarAPI.page(data)
            events += page.events
            next = page.next
            if next == nil { break }
        }
        return events
    }
}
