import Foundation

/// Catch up once at sign-in and reconnect, then on the server's end-of-attendance signal.
/// The server owns the queue and grants one Mac a renewable lease for each recording.
@MainActor final class MbotImports {
    typealias Item = MbotAttendances.Attendance
    private let http: any MbotHTTP
    private let mac: String
    private let available: () -> String?
    private let changes: () -> AsyncStream<Void>
    private let process: (Item, String) async throws -> Void
    private var current: String?
    private var watch: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var job: Task<Void, Never>?
    private var requested = false

    init(http: any MbotHTTP, mac: String, available: @escaping () -> String?,
         changes: @escaping () -> AsyncStream<Void>, process: @escaping (Item, String) async throws -> Void) {
        self.http = http
        self.mac = mac
        self.available = available
        self.changes = changes
        self.process = process
    }

    func connect(owner: String?) {
        if current == owner { return }
        watch?.cancel()
        retry?.cancel()
        job?.cancel()
        job = nil
        current = owner
        guard let owner else { return }
        let stream = changes()
        watch = Task { [weak self] in
            for await _ in stream {
                guard !Task.isCancelled else { break }
                self?.schedule(owner)
            }
        }
    }

    private func schedule(_ owner: String) {
        guard owner == current, owner == available() else { return }
        retry?.cancel()
        requested = true
        guard job == nil else { return }
        job = Task {
            while !Task.isCancelled, requested, current == owner, available() == owner {
                requested = false
                let delay = await drain(owner)
                if let delay, !Task.isCancelled, !requested {
                    retry = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(delay))
                        if !Task.isCancelled { self?.schedule(owner) }
                    }
                }
            }
            if !Task.isCancelled { job = nil }
        }
    }

    private struct Claim: Decodable { let recording: Item?; let retryAfter: Int? }

    func drain(_ owner: String) async -> Int? {
        while !Task.isCancelled, available() == owner {
            do {
                let body = try JSONEncoder().encode(["mac": mac])
                let (data, status) = try await http.mbotRequest("POST", path: ["mbot", "recordings", "claim"],
                                                              query: [], body: body, owner: owner)
                guard status == 200 else { return 60 }
                let claim = try JSONDecoder().decode(Claim.self, from: data)
                guard let item = claim.recording else { return claim.retryAfter }
                guard !Task.isCancelled, available() == owner else { return nil }
                let renew = Task {
                    while !Task.isCancelled {
                        try await Task.sleep(for: .seconds(60))
                        try await report("renew", item, owner)
                    }
                }
                defer { renew.cancel() }
                let result: String
                do { try await process(item, owner); result = "done" }
                catch { result = "retry" }
                guard !Task.isCancelled, available() == owner else { return nil }
                try await report(result, item, owner)
            } catch { return 30 }
        }
        return nil
    }

    private func report(_ result: String, _ item: Item, _ owner: String) async throws {
        let body = try JSONEncoder().encode(["mac": mac, "result": result])
        let (_, status) = try await http.mbotRequest("POST", path: ["mbot", "recordings", item.id, "result"],
                                                    query: [], body: body, owner: owner)
        guard status == 200 else { throw URLError(.badServerResponse) }
    }
}
