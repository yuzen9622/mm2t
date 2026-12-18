import CryptoKit
import Foundation
import MM2TCore
import Observation

/// A URL is a candidate, never permission to record. Only confirmed calendar events
/// can trigger a background dispatch. Browser and extension suggestions are manual.
@MainActor @Observable public final class MbotPlanner {
    public struct Meeting: Identifiable, Equatable, Sendable {
        public let title: String
        public let url: URL
        public let start: Date?
        public let end: Date?
        public let key: String
        let confirmed: Bool
        fileprivate var seriesKey: String?
        fileprivate var occurrenceKey: String?
        public var canChooseSeries: Bool { seriesKey != nil }
        public var id: String { key + ":" + String(Int(start?.timeIntervalSince1970 ?? 0)) }
        public var platform: String { key.hasPrefix("meet:") ? "Google Meet" : "Microsoft Teams" }
        public func requestID() -> String {
            "calendar-" + MbotPlanner.digest(occurrenceKey ?? id)
        }
    }

    public static func key(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return nil }
        let parts = url.path.split(separator: "/")
        if host == "meet.google.com", parts.count == 1, let code = parts.first,
           code.wholeMatch(of: /[a-z]{3}-[a-z]{4}-[a-z]{3}/) != nil { return "meet:" + code }
        guard ["teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"].contains(host) else { return nil }
        if parts.count >= 3, parts[0] == "l", parts[1] == "meetup-join",
           let thread = parts[2].removingPercentEncoding, !thread.contains("/") { return "teams:" + thread }
        if parts.count >= 2, parts[0] == "meet", parts[1].wholeMatch(of: /[0-9]+/) != nil { return "teams:" + parts[1] }
        return nil
    }

    public static func meetLink(_ link: URL) -> URL? {
        guard link.scheme == "mm2t", link.host == "mbot", link.user == nil, link.password == nil,
              link.port == nil, link.query == nil, link.fragment == nil,
              link.path.wholeMatch(of: /\/meet\/[a-z]{3}-[a-z]{4}-[a-z]{3}/) != nil else { return nil }
        return URL(string: "https://meet.google.com/" + link.lastPathComponent)
    }

    public private(set) var meetings: [Meeting] = []
    public private(set) var connected = Set<CalendarSourceKind>()
    public private(set) var loading = false
    public private(set) var failed = false
    public private(set) var autoJoin = false
    private var seriesGrants: [String: Date] = [:]
    public var hasSelectedSeries: Bool { !seriesGrants.isEmpty }
    public private(set) var hasChosen = false
    public private(set) var browser: Meeting?
    public private(set) var automaticError: String?
    /// A foreground meeting link can be seen before the browser starts using audio.
    /// Show it for manual use only. Never use it to start capture or automatic dispatch.
    public private(set) var openTab: Meeting?
    private var openTabAt: Date?
    private var browserID: String?
    @ObservationIgnored private var microphoneBrowsers = Set<String>()
    private var generation = 0
    private var ownerID: String?
    private let sources: [any CalendarSource]
    private let defaults: UserDefaults
    private let owner: () -> String?
    private let now: () -> Date
    private let makeModel: () -> MbotAttendances?
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(sources: [any CalendarSource], defaults: UserDefaults, owner: @escaping () -> String?,
         now: @escaping () -> Date, makeModel: @escaping () -> MbotAttendances?) {
        self.sources = sources
        self.defaults = defaults
        self.owner = owner
        self.now = now
        self.makeModel = makeModel
    }

    // The account owns this stream even when the main window or live page is closed.
    public private(set) var attending: [MbotAttendances.Attendance]?
    public private(set) var leaving = Set<String>()
    public private(set) var leaveErrors: [String: String] = [:]
    @ObservationIgnored private var attendanceWatch: Task<Void, Never>?
    @ObservationIgnored private var ownerCalls: [String: String] = [:]

    public func inCall(preferred: String?) -> MbotAttendances.Attendance? {
        let calls = attending?.filter { $0.status == "in_call" } ?? []
        return calls.first { $0.id == preferred } ?? calls.first { $0.capture == "recording" } ?? calls.first
    }

    private func watchAttendances() {
        attendanceWatch?.cancel()
        attending = nil
        ownerCalls = [:]
        leaving = []
        leaveErrors = [:]
        guard let user = ownerID, let model = makeModel() else { return }
        attendanceWatch = Task { [weak self] in
            for await _ in model.changes() {
                var delay = 1
                var snapshot: [MbotAttendances.Attendance]?
                while !Task.isCancelled, self?.owner() == user {
                    snapshot = await model.attendanceSnapshot()
                    if snapshot != nil { break }
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 30)
                }
                guard let items = snapshot, let self, !Task.isCancelled,
                      self.ownerID == user, self.owner() == user else { return }
                let active = items.filter { $0.live && $0.status != "scheduled" }
                let ids = Set(active.map(\.id))
                self.ownerCalls = self.ownerCalls.filter { ids.contains($0.key) }
                self.leaving.formIntersection(ids)
                self.leaveErrors = self.leaveErrors.filter { ids.contains($0.key) }
                if self.attending != active { self.attending = active }
                self.matchOwnerCall()
            }
        }
    }

    private var browserAttendances: [MbotAttendances.Attendance] {
        guard let browser, ownerID == owner() else { return [] }
        return attending?.filter { URL(string: $0.meetingUrl).flatMap(Self.key) == browser.key } ?? []
    }

    private func matchOwnerCall() {
        guard let browserID else { return }
        for item in browserAttendances { ownerCalls[item.id] = browserID }
    }

    /// A successful POST can precede the terminal status. Don't hold the page open
    /// for a second list fetch or for the unrelated follow-up tasks request.
    @discardableResult
    public func leave(_ id: String, automatic: Bool = false) async -> Bool {
        guard let user = ownerID, owner() == user, let model = makeModel(),
              leaving.insert(id).inserted else { return false }
        leaveErrors[id] = nil
        for attempt in 0..<(automatic ? 3 : 1) {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(attempt))
                guard !Task.isCancelled, user == ownerID, user == owner(), leaving.contains(id) else { return false }
            }
            let result = await model.requestLeave(id)
            guard user == ownerID, user == owner() else { return false }
            if let result {
                if !result.live {
                    leaving.remove(id)
                    attending?.removeAll { $0.id == id }
                }
                return true
            }
        }
        leaving.remove(id)
        leaveErrors[id] = model.error
        return false
    }

    public func observe(_ signals: SystemSignals) {
        guard ownerID != nil, ownerID == owner() else {
            browser = nil
            openTab = nil
            browserID = nil
            return
        }
        microphoneBrowsers = signals.micBundleIDs.intersection(MeetingDetector.browsers)
        // SignalAssembler has already allowed for device switches. Changing tabs,
        // losing focus or seeing somebody else's Mbot never ends a call.
        for (id, bundle) in ownerCalls where !microphoneBrowsers.contains(bundle) {
            ownerCalls[id] = nil
            Task { [weak self, ownerID] in
                guard let self, self.ownerID == ownerID, self.attending?.contains(where: { $0.id == id }) == true else { return }
                await self.leave(id, automatic: true)
            }
        }
        if let browserID, !signals.micBundleIDs.contains(browserID) {
            browser = nil
            self.browserID = nil
        }
        if let openTabAt, now().timeIntervalSince(openTabAt) > 60 { openTab = nil }
        guard let bundle = signals.frontmostBundleID, MeetingDetector.browsers.contains(bundle) else { return }
        updateTab(signals.browserURL, in: bundle)
    }

    /// On opening the page, recover an already-open call even if the browser hasn't
    /// been frontmost since launch. Only inspect one authorized browser's active tab.
    public func checkOpenCall(in authorized: [String], activeTab: (String) -> URL?) {
        guard ownerID != nil, ownerID == owner(), browser == nil else { return }
        let browsers = Set(authorized).intersection(MeetingDetector.browsers)
        let usingMic = browsers.intersection(microphoneBrowsers)
        let candidates = usingMic.isEmpty ? browsers : usingMic
        guard candidates.count == 1, let bundle = candidates.first else { return }
        updateTab(activeTab(bundle), in: bundle)
    }

    private func updateTab(_ url: URL?, in bundle: String) {
        guard let url, let key = Self.key(url) else {
            openTab = nil
            return
        }
        // Never forward account selectors or unrelated query parameters from a Meet tab.
        let link = key.hasPrefix("meet:") ? URL(string: "https://meet.google.com/" + url.lastPathComponent) ?? url : url
        let meeting = Meeting(title: "", url: link, start: nil, end: nil, key: key, confirmed: false)
        if microphoneBrowsers.contains(bundle) {
            browserID = bundle
            if browser != meeting { browser = meeting }
            matchOwnerCall()
            openTab = nil
        } else {
            if openTab != meeting { openTab = meeting }
            openTabAt = now()
        }
    }

    /// The system owns the single recording prompt. Offer Mbot only for that same browser and platform.
    public func promptLink(for detected: DetectedMeeting) -> URL? {
        guard detected.client == .browser, detected.bundleID == browserID, let browser,
              detected.platform == (browser.key.hasPrefix("meet:") ? .googleMeet : .teams) else { return nil }
        return browser.url
    }

    func isAttending(_ detected: DetectedMeeting) -> Bool {
        promptLink(for: detected) != nil && browserAttendances.contains { $0.status == "in_call" }
    }

    public func choices(at date: Date, excluding active: Set<String>) -> [Meeting] {
        var result = meetings.filter { ($0.end ?? .distantFuture) > date && !active.contains($0.key) }
        guard let candidate = browser ?? openTab, !active.contains(candidate.key) else { return result }
        // An active call takes priority even when the calendar has many overlapping events.
        if let index = result.firstIndex(where: { $0.key == candidate.key && ($0.start ?? date) <= date }) {
            let match = result.remove(at: index)
            result.insert(match, at: 0)
        } else {
            result.insert(candidate, at: 0)
        }
        return result
    }

    private func preference(_ user: String) -> String { "mbot.autoJoin.v1." + user }

    private nonisolated static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func joinsSeries(_ meeting: Meeting) -> Bool {
        meeting.seriesKey.flatMap { seriesGrants[$0] } != nil
    }

    public func setSeriesAutoJoin(_ enabled: Bool, for meeting: Meeting) {
        guard let user = ownerID, user == owner(), !autoJoin, let key = meeting.seriesKey,
              meetings.contains(where: { $0.id == meeting.id && $0.seriesKey == key }) else { return }
        if enabled { seriesGrants[key] = now() }
        else { seriesGrants.removeValue(forKey: key) }
        saveSeries(user)
    }

    public func stopSelectedSeries() {
        guard let user = ownerID, user == owner() else { return }
        seriesGrants.removeAll()
        saveSeries(user)
    }

    private func saveSeries(_ user: String) {
        defaults.set(seriesGrants, forKey: preference(user) + ".series")
        defaults.set(true, forKey: preference(user) + ".chosen")
        hasChosen = true
        generation += 1
        loading = false
        automaticError = nil
        startLoop()
    }

    func accountChanged() {
        if let ownerID, ownerID == owner() { return }
        generation += 1
        loop?.cancel()
        ownerID = owner()
        meetings = []
        microphoneBrowsers = []
        browser = nil
        browserID = nil
        openTab = nil
        openTabAt = nil
        watchAttendances()
        connected = []
        failed = false
        automaticError = nil
        loading = false
        autoJoin = ownerID.map { defaults.object(forKey: preference($0)) != nil } ?? false
        seriesGrants = ownerID.flatMap { defaults.dictionary(forKey: preference($0) + ".series") as? [String: Date] } ?? [:]
        hasChosen = ownerID.map { defaults.bool(forKey: preference($0) + ".chosen") } ?? false
        startLoop()
    }

    public func setAutoJoin(_ enabled: Bool) {
        guard let user = ownerID, user == owner(), !enabled || !connected.isEmpty else { return }
        generation += 1
        loading = false
        autoJoin = enabled
        hasChosen = true
        defaults.set(true, forKey: preference(user) + ".chosen")
        automaticError = nil
        if enabled {
            seriesGrants.removeAll()
            defaults.removeObject(forKey: preference(user) + ".series")
            defaults.set(connected.map(\.rawValue), forKey: preference(user))
            defaults.set(now(), forKey: preference(user) + ".since")
        } else {
            defaults.removeObject(forKey: preference(user))
            defaults.removeObject(forKey: preference(user) + ".since")
        }
        startLoop()
    }

    private func startLoop() {
        loop?.cancel()
        guard autoJoin || hasSelectedSeries else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.refresh()
                try? await Task.sleep(for: .seconds(45))
            }
        }
    }

    public func refresh() async {
        guard !loading, let user = ownerID, user == owner() else { return }
        loading = true
        let revision = generation
        defer { if generation == revision { loading = false } }
        let date = now()
        let until = date.addingTimeInterval(7 * 86400)
        var result: [Meeting] = []
        var available = Set<CalendarSourceKind>()
        var problem = false
        let permitted = defaults.stringArray(forKey: preference(user)) ?? []
        for source in sources where await source.status() == .connected {
            guard revision == generation, !Task.isCancelled, user == owner() else { return }
            available.insert(source.kind)
            do {
                let events = try await source.events(from: date, to: until)
                guard await source.status() == .connected else { available.remove(source.kind); continue }
                for event in events where !event.isAllDay && event.start < until && event.end > date && event.start < event.end {
                    guard let url = event.link, let key = Self.key(url) else { continue }
                    let series = event.seriesID.flatMap { id in
                        event.accepted && !id.isEmpty ? Self.digest(source.kind.rawValue + ":" + id) : nil
                    }
                    let grant = series.flatMap { seriesGrants[$0] }
                    // Keep one occurrence identity even after a move or a replacement Meet URL.
                    let original = event.originalStart.map { String(Int($0.timeIntervalSince1970)) } ?? event.id
                    let meeting = Meeting(title: event.title, url: url, start: event.start, end: event.end, key: key,
                                          confirmed: event.accepted && (permitted.contains(source.kind.rawValue) || grant != nil),
                                          seriesKey: series, occurrenceKey: series.map { $0 + ":" + original })
                    if let index = result.firstIndex(where: { $0.id == meeting.id }) {
                        if meeting.confirmed || (!result[index].confirmed && meeting.canChooseSeries) { result[index] = meeting }
                    } else { result.append(meeting) }
                }
            } catch { problem = true }
        }
        guard revision == generation, !Task.isCancelled, user == owner() else { return }
        meetings = result.sorted { ($0.start ?? date, $0.title) < ($1.start ?? date, $1.title) }
        connected = available
        failed = problem
        let globalSince = autoJoin ? defaults.object(forKey: preference(user) + ".since") as? Date : nil
        for meeting in meetings where meeting.confirmed {
            guard revision == generation, user == owner(), !Task.isCancelled else { return }
            guard let since = globalSince ?? meeting.seriesKey.flatMap({ seriesGrants[$0] }),
                  let start = meeting.start, let end = meeting.end, start >= since, start <= now(), end > now(),
                  now().timeIntervalSince(start) < 300 else { continue }
            let key = preference(user) + ".handled"
            var handled = defaults.stringArray(forKey: key) ?? []
            let request = meeting.requestID()
            guard !handled.contains(request), let model = makeModel() else { continue }
            await model.refresh()
            guard revision == generation, user == owner(), !Task.isCancelled, end > now(),
                  now().timeIntervalSince(start) < 300 else { return }
            guard model.error == nil else { automaticError = model.error; continue }
            let exists = model.items.contains { item in
                guard let link = URL(string: item.meetingUrl), Self.key(link) == meeting.key else { return false }
                return item.live || item.scheduledDate.map { $0 >= start.addingTimeInterval(-300) && $0 < end } == true
            }
            if !exists {
                let sent = await model.dispatch(url: meeting.url.absoluteString, instructions: "", requestID: request)
                if generation == revision { automaticError = model.error }
                guard sent else { continue }
            }
            // A rejection or explicit leave is final, even on the next poll or launch.
            handled.append(request)
            defaults.set(Array(handled.suffix(256)), forKey: key)
        }
    }
}
