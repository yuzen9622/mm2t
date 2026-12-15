import Foundation
import MM2TCore
import Testing
@testable import MM2TApp

@MainActor @Suite struct MbotPlannerTests {
    private actor Backend: MbotHTTP {
        var requests: [Data] = []
        var status: String?
        func set(_ status: String) { self.status = status }
        func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
            let item = #"{"attendanceId":"test","platform":"meet","meetingUrl":"https://meet.google.com/abc-defg-hij","botName":"Mbot","status":"\#(status ?? "scheduled")","capture":"recording","joinAt":"2026-12-14T02:00:00.000Z"}"#
            if method == "POST", let body { requests.append(body); return (Data(item.utf8), 201) }
            if path.last == "tasks" { return (Data(#"{"tasks":[]}"#.utf8), 200) }
            return (Data(#"{"attendances":[\#(status == nil ? "" : item)]}"#.utf8), 200)
        }
    }

    private let meet = "https://meet.google.com/abc-defg-hij"
    private let start = ISO8601DateFormatter().date(from: "2026-12-14T02:00:00Z")!
    private func event(_ url: String, at offset: Double = 0, accepted: Bool = true) -> CalendarEvent {
        CalendarEvent(id: UUID().uuidString, title: "Review", start: start.addingTimeInterval(offset),
                      end: start.addingTimeInterval(offset + 600), isAllDay: false, calendar: "",
                      link: URL(string: url), source: .google, accepted: accepted)
    }

    private func run(_ events: [CalendarEvent], test: (MbotPlanner, Backend, Box<Date>, FakeCalendar, Box<String?>) async throws -> Void) async rethrows {
        let id = "MbotPlannerTests." + UUID().uuidString
        let store = UserDefaults(suiteName: id)!
        let backend = Backend()
        let user = Box<String?>("first")
        let date = Box(start.addingTimeInterval(-30))
        let calendar = FakeCalendar(.google, .connected, events: events)
        let planner = MbotPlanner(sources: [calendar], defaults: store, owner: { user.get }, now: { date.get }) {
            MbotAttendances(http: backend, owner: { user.get })
        }
        defer { user.set(nil); planner.accountChanged(); store.removePersistentDomain(forName: id) }
        planner.accountChanged()
        await planner.refresh()
        try await test(planner, backend, date, calendar, user)
    }

    @Test func discoversOnlyLiveAndUpcomingSupportedMeetingsWithoutDispatching() async {
        await run([event(meet), event(meet + "?authuser=2"), event(meet, at: 86400),
                   event("https://teams.cloud.microsoft/meet/123?p=abc", at: -60),
                   event(meet, at: -700), event(meet, at: 604800), event("https://zoom.us/j/123456789")]) { planner, api, _, _, _ in
            #expect(!planner.hasChosen && !planner.autoJoin)
            #expect(planner.meetings.map(\.platform) == ["Microsoft Teams", "Google Meet", "Google Meet"])
            #expect(Set(planner.meetings.map(\.id)).count == 3)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func autoJoinDispatchesAcceptedOccurrenceOnceAndRespectsOptOutAndOwner() async throws {
        try await run([event(meet), event(meet, at: 60), event("https://teams.live.com/meet/123", accepted: false),
                       event("https://teams.live.com/meet/456", at: -60)]) { planner, api, date, _, user in
            planner.setAutoJoin(true)
            date.set(start)
            await planner.refresh()
            #expect(await eventually { !planner.loading })
            await planner.refresh()
            let requests = await api.requests
            #expect(requests.count == 1)
            let request = try #require(requests.first)
            let body = try #require(JSONSerialization.jsonObject(with: request) as? [String: String])
            #expect(body["meetingUrl"] == meet)
            #expect(body["requestId"]?.hasPrefix("calendar-") == true)
            user.set("other")
            planner.accountChanged()
            #expect(!planner.autoJoin && !planner.hasChosen && planner.meetings.isEmpty)
            await planner.refresh()
            planner.setAutoJoin(false)
            date.set(start.addingTimeInterval(60))
            await planner.refresh()
            #expect(planner.hasChosen && !planner.autoJoin)
            #expect(await api.requests.count == 1)
        }
    }

    @Test(arguments: ["rejected", "cancelled", "failed", "in_call", "left"])
    func neverReentersAfterCancellationOrExistingAttendance(_ status: String) async {
        await run([event(meet)]) { planner, api, date, _, _ in
            await api.set(status)
            planner.setAutoJoin(true)
            date.set(start)
            await planner.refresh()
            #expect(await eventually { !planner.loading })
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func removedChangedAndDisconnectedCalendarDoesNotDispatchStaleMeeting() async {
        await run([event(meet)]) { planner, api, date, calendar, _ in
            calendar.stored.set([event(meet, at: 600)])
            planner.setAutoJoin(true)
            date.set(start)
            await planner.refresh()
            #expect(await eventually { !planner.loading })
            calendar.stored.set([])
            date.set(start.addingTimeInterval(600))
            await planner.refresh()
            #expect(planner.meetings.isEmpty)
            await calendar.disconnect()
            calendar.stored.set([event(meet, at: 600)])
            await planner.refresh()
            #expect(planner.meetings.isEmpty && planner.connected.isEmpty)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func onlyConfirmedInvitationsOrOrganizerEventsQualify() throws {
        let base: [String: Any] = ["id": "meeting", "start": ["dateTime": "2026-12-14T02:00:00Z"],
                                  "end": ["dateTime": "2026-12-14T03:00:00Z"]]
        func payload(_ key: String, _ cases: [[String: Any]]) throws -> Data {
            try JSONSerialization.data(withJSONObject: [key: cases.map { base.merging($0) { _, new in new } }])
        }
        let google = try GoogleCalendarAPI.page(payload("items", [
            ["organizer": ["self": true]],
            ["attendees": [["self": true, "responseStatus": "accepted"]]],
            ["attendees": [["self": false, "responseStatus": "accepted"]]],
            ["attendees": [["self": true, "responseStatus": "tentative"]]],
            [:], ["attendees": [["self": true, "responseStatus": "declined"]]],
            ["organizer": ["self": true], "status": "cancelled"]
        ]))
        #expect(google.events.map(\.accepted) == [true, true, false, false, false])
        let graph = try GraphCalendarAPI.page(payload("value", [
            ["responseStatus": ["response": "organizer"]], ["responseStatus": ["response": "accepted"]],
            ["responseStatus": ["response": "tentativelyAccepted"]], [:],
            ["responseStatus": ["response": "declined"]], ["isCancelled": true]
        ]))
        #expect(graph.events.map(\.accepted) == [true, true, false, false])
    }

    @Test func wakingAfterTheJoinWindowDoesNotSendMbot() async {
        await run([event(meet)]) { planner, api, date, _, _ in
            planner.setAutoJoin(true)
            date.set(start.addingTimeInterval(300))
            await planner.refresh()
            #expect(await eventually { !planner.loading })
            #expect(planner.meetings.count == 1)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func activeBrowserCallIsOnlySuggestedWhileTheMicrophoneIsInUse() async {
        await run([]) { planner, api, _, _, _ in
            let chrome = "com.google.Chrome"
            planner.observe(.init(micBundleIDs: [], frontmostBundleID: chrome, browserURL: URL(string: meet)))
            #expect(planner.browser == nil)
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: URL(string: meet)))
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: "dev.mm2t.app"))
            #expect(planner.browser?.url.absoluteString == meet)
            planner.observe(.init(micBundleIDs: []))
            #expect(planner.browser == nil)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func openingATabIsManualOnlyAndIsNotMistakenForAnActiveCall() async {
        await run([]) { planner, api, clock, _, user in
            let chrome = "com.google.Chrome"
            let url = URL(string: meet + "?authuser=8")!
            let open = SystemSignals(micBundleIDs: [], frontmostBundleID: chrome, browserURL: url)
            planner.observe(open)
            #expect(planner.browser == nil && planner.openTab?.url.absoluteString == meet)
            #expect(planner.choices(at: clock.get, excluding: []).count == 1)
            #expect(MeetingDetector.evaluate(open, current: nil).events.isEmpty)
            planner.observe(.init(micBundleIDs: [], frontmostBundleID: "dev.mm2t.app"))
            #expect(planner.openTab != nil)
            clock.set(clock.get.addingTimeInterval(61))
            planner.observe(.init(micBundleIDs: []))
            #expect(planner.openTab == nil)
            planner.observe(open)
            planner.observe(.init(micBundleIDs: [], frontmostBundleID: chrome, browserURL: URL(string: "https://example.com")))
            #expect(planner.openTab == nil)
            planner.observe(open)
            user.set(nil)
            planner.accountChanged()
            #expect(planner.openTab == nil && planner.browser == nil)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test(arguments: ["https://meet.google.com/abc-defg-hij", "https://teams.live.com/meet/123?p=pass"])
    func onePromptForTheMatchingCallAndNoAutomaticDispatch(_ link: String) async throws {
        try await run([event("https://meet.google.com/qwe-asdf-zxc", at: -80), event(link, at: -60)]) { planner, api, clock, _, _ in
            let chrome = "com.google.Chrome"
            let url = try #require(URL(string: link))
            let signals = SystemSignals(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: url)
            let world = try World()
            for _ in 0..<3 {
                planner.observe(signals)
                await world.capture.handle(signals)
            }
            guard case .prompting(let detected) = world.capture.state else { Issue.record("Expected one prompt"); return }
            #expect(planner.promptLink(for: detected) == url)
            #expect(planner.promptLink(for: .init(platform: detected.platform, client: .browser, bundleID: "com.apple.Safari")) == nil)
            #expect(planner.promptLink(for: .init(platform: .zoom, client: .browser, bundleID: chrome)) == nil)
            let choices = planner.choices(at: clock.get, excluding: [])
            #expect(choices.count == 2 && choices.first?.url == url && choices.first?.title == "Review")
            #expect(planner.choices(at: clock.get, excluding: [choices[0].key]).count == 1)
            world.capture.dismiss()
            await world.capture.handle(signals)
            #expect(world.capture.state == .idle && world.recorder.sessions.get.isEmpty)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func openingPageFindsAnExistingCallWithoutScanningOtherTabsOrDispatching() async {
        await run([]) { planner, api, _, _, user in
            let chrome = "com.google.Chrome"
            let browsers = [chrome, "com.apple.Safari"]
            var reads: [String] = []
            let tab: (String) -> URL? = { reads.append($0); return URL(string: self.meet + "?authuser=2") }
            planner.checkOpenCall(in: [], activeTab: tab)
            planner.checkOpenCall(in: browsers, activeTab: tab)
            #expect(reads.isEmpty)
            planner.checkOpenCall(in: [chrome], activeTab: tab)
            #expect(planner.openTab?.url.absoluteString == meet && planner.browser == nil)
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: "dev.mm2t.app"))
            planner.checkOpenCall(in: browsers, activeTab: tab)
            #expect(planner.browser?.url.absoluteString == meet && planner.openTab == nil)
            planner.checkOpenCall(in: browsers, activeTab: tab)
            user.set(nil)
            planner.accountChanged()
            planner.checkOpenCall(in: [chrome], activeTab: tab)
            #expect(reads == [chrome, chrome])
            #expect(planner.browser == nil && planner.openTab == nil)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func externalInvitationAcceptsOnlyMeetCodes() throws {
        let link = try #require(URL(string: "mm2t://mbot/meet/abc-defg-hij"))
        #expect(MbotPlanner.meetLink(link)?.absoluteString == meet)
        for bad in ["?join=1", "/more", "#path", "@host"] {
            #expect(URL(string: link.absoluteString + bad).flatMap(MbotPlanner.meetLink) == nil)
        }
        for bad in ["http://meet.google.com/abc-defg-hij", "https://meet.google.com.example.com/abc-defg-hij",
                    "https://teams.microsoft.com/", "https://meet.google.com:8443/abc-defg-hij", "https://meet.google.com/new"] {
            #expect(URL(string: bad).flatMap(MbotPlanner.key) == nil)
        }
    }

    @Test func copyableCommandUsesTheSameArgumentsAndQuotesShellMetacharacters() throws {
        let id = UUID()
        let path = "/Test App/Sam's $(echo injected); mm2t"
        let server = MCPSetup(executable: URL(filePath: path), id: id)
        for client in MCPClient.allCases {
            let command = try #require(client.shellCommand(server))
            #expect(!command.contains("mm2t_agent_") && !command.contains("Authorization"))
            #expect(command.contains("'/Test App/Sam'\\''s $(echo injected); mm2t'"))
            #expect(!command.contains("\n"))
        }
        let simple = MCPSetup(executable: URL(filePath: "/Applications/mm2t.app/Contents/MacOS/mm2t"), id: id)
        #expect(MCPClient.claude.shellCommand(simple) ==
            "claude mcp add --transport stdio --scope user \(simple.name) -- \(simple.command) mm2t-mcp \(id.uuidString.lowercased())")
        #expect(MCPClient.codex.shellCommand(MCPSetup(executable: URL(filePath: "/Mac\nApp"), id: id)) == nil)
    }

    @Test func clientSetupDoesNotRequireBearerInPromptOrArguments() {
        let id = UUID()
        let server = MCPSetup(executable: URL(filePath: "/Test App/mm2t"), id: id)
        #expect(server.prompt.contains("meeting_status") && server.prompt.contains(id.uuidString.lowercased()))
        #expect(!server.prompt.contains("mm2t_agent_") && !server.prompt.contains("Authorization"))
        for client in MCPClient.allCases {
            let args = client.arguments(server)
            #expect(args.contains("/Test App/mm2t") && args.suffix(2) == server.args[...])
            #expect(args.prefix(2) == ["mcp", "add"])
        }
    }
}
