import Foundation
import MM2TCore
import Testing
@testable import MM2TApp

@MainActor @Suite struct MbotPlannerTests {
    private actor Backend: MbotHTTP {
        let admission: Gate<Void>?
        init(admission: Gate<Void>? = nil) { self.admission = admission }
        var requests: [Data] = []
        var linked: [String]? = ["google", "teams"]
        func setLinked(_ providers: [String]?) { linked = providers }
        var leaves: [String] = []
        var failLeave = false
        func rejectLeave(_ reject: Bool) { failLeave = reject }
        var status: String?
        func set(_ status: String) { self.status = status }
        func mbotRequest(_ method: String, path: [String], query: [URLQueryItem], body: Data?, owner: String) async throws -> (Data, Int) {
            await admission?.wait()
            if method == "DELETE", path.count == 3, path.prefix(2) == ["mbot", "accounts"] {
                linked?.removeAll { $0 == path[2] }
                return (Data(#"{"ok":true}"#.utf8), 200)
            }
            if path == ["mbot", "accounts"] {
                guard let linked else { return (Data(), 503) }
                let accounts = linked.map { ["id": $0, "provider": $0, "email": "test@example.org"] }
                return (try JSONSerialization.data(withJSONObject: ["accounts": accounts, "providers": ["google", "teams"]]), 200)
            }
            let state = status == "multiple" ? "in_call" : status ?? "scheduled"
            let item = #"{"attendanceId":"test","platform":"meet","meetingUrl":"https://meet.google.com/abc-defg-hij","botName":"Mbot","status":"\#(state)","capture":"recording","joinAt":"2026-12-14T02:00:00.000Z"}"#
            if path.last == "leave" {
                leaves.append(owner + ":" + path[2])
                if failLeave { throw URLError(.notConnectedToInternet) }
            }
            if method == "POST", let body { requests.append(body); return (Data(item.utf8), 201) }
            if path.last == "tasks" { return (Data(#"{"tasks":[]}"#.utf8), 200) }
            if status == "multiple" {
                let paused = item.replacingOccurrences(of: "recording", with: "paused")
                let other = item.replacingOccurrences(of: "test", with: "other").replacingOccurrences(of: "abc-defg-hij", with: "xyz-abcd-uvw")
                return (Data(#"{"attendances":[\#(paused),\#(other)]}"#.utf8), 200)
            }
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

    private func run(_ events: [CalendarEvent], initialStatus: String? = nil, admission: Gate<Void>? = nil,
                     test: (MbotPlanner, Backend, Box<Date>, FakeCalendar, Box<String?>) async throws -> Void) async rethrows {
        let id = "MbotPlannerTests." + UUID().uuidString
        let store = UserDefaults(suiteName: id)!
        let backend = Backend(admission: admission)
        if let initialStatus { await backend.set(initialStatus) }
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

    @Test func admittedMbotSuppressesTheSameBrowserPrompt() async throws {
        try await run([], initialStatus: "in_call") { planner, api, _, _, _ in
            let world = try World()
            world.capture.suppressPrompt = planner.isAttending
            let chrome = "com.google.Chrome"
            let call = SystemSignals(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: URL(string: meet + "?authuser=1"))
            try #require(await eventually { planner.inCall(preferred: nil) != nil })
            for _ in 0..<3 {
                planner.observe(call)
                await world.capture.handle(call)
                #expect(world.capture.state == .idle)
            }
            let other = SystemSignals(micBundleIDs: [chrome], frontmostBundleID: chrome,
                                      browserURL: URL(string: "https://meet.google.com/qwe-asdf-zxc"))
            planner.observe(other)
            await world.capture.handle(other)
            #expect(world.capture.state == .prompting(.init(platform: .googleMeet, client: .browser, bundleID: chrome)))
            #expect(world.recorder.sessions.get.isEmpty)
            #expect(await api.requests.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func lateAdmissionClosesOnlyThePromptAndPreservesLocalRecording(recordLocally: Bool) async throws {
        let admission = Gate<Void>()
        try await run([], initialStatus: "multiple", admission: admission) { planner, api, _, _, _ in
            let world = try World()
            world.capture.suppressPrompt = planner.isAttending
            let chrome = "com.google.Chrome"
            let call = SystemSignals(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: URL(string: meet))
            planner.observe(call)
            await world.capture.handle(call)
            let detected = DetectedMeeting(platform: .googleMeet, client: .browser, bundleID: chrome)
            #expect(world.capture.state == .prompting(detected))
            #expect(planner.promptLink(for: detected)?.absoluteString == meet)
            if recordLocally { await world.capture.startPrompted() }
            let background = SystemSignals(micBundleIDs: [chrome], frontmostBundleID: "dev.mm2t.app")
            planner.observe(background)
            await admission.open(())
            try #require(await eventually { planner.inCall(preferred: "test")?.capture == "paused" })
            await world.capture.handle(background)
            if recordLocally {
                #expect(world.capture.state.isCapturing)
                await world.capture.stop()
            } else {
                #expect(world.capture.state == .idle)
                #expect(world.recorder.sessions.get.isEmpty)
            }
            #expect(await api.requests.isEmpty)
        }
    }

    @Test func ownerLeavingMatchedCallStopsOnlyTheirAttendanceAfterBackgrounding() async throws {
        try await run([], initialStatus: "multiple") { planner, api, _, _, _ in
            let chrome = "com.google.Chrome"
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: URL(string: meet + "?authuser=1")))
            #expect(await eventually { planner.inCall(preferred: nil)?.id == "other" })
            #expect(planner.inCall(preferred: "test")?.capture == "paused")
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: "dev.mm2t.app"))
            #expect(await api.requests.isEmpty)
            planner.observe(.init(micBundleIDs: []))
            planner.observe(.init(micBundleIDs: []))
            for _ in 0..<50 {
                if await !api.requests.isEmpty { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await api.leaves == ["first:test"])
            #expect(planner.leaving == ["test"])
            #expect(await !planner.leave("test"))
            #expect(await api.leaves.count == 1)
        }
    }

    @Test(arguments: ["scheduled", "waiting_admission", "joining", "left"])
    func onlyAdmittedCallsReplaceTheRecordButton(_ status: String) async {
        await run([], initialStatus: status) { planner, _, _, _, _ in
            #expect(await eventually { planner.attending != nil })
            #expect(planner.inCall(preferred: "test") == nil)
            let chrome = "com.google.Chrome"
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: URL(string: meet)))
            #expect(!planner.isAttending(.init(platform: .googleMeet, client: .browser, bundleID: chrome)))
        }
    }

    @Test func unrelatedBrowserReleaseAndChangingOwnerNeverHangUpTheOriginalCall() async {
        await run([], initialStatus: "in_call") { planner, api, _, _, user in
            #expect(await eventually { planner.attending?.count == 1 })
            let chrome = "com.google.Chrome"
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: URL(string: "https://meet.google.com/xyz-abcd-uvw")))
            planner.observe(.init(micBundleIDs: []))
            await Task.yield()
            #expect(planner.leaving.isEmpty)
            planner.observe(.init(micBundleIDs: [chrome], frontmostBundleID: chrome, browserURL: URL(string: meet)))
            user.set(nil)
            planner.accountChanged()
            planner.observe(.init(micBundleIDs: []))
            await Task.yield()
            #expect(planner.inCall(preferred: nil) == nil)
            #expect(await api.leaves.isEmpty)
        }
    }

    @Test func rejectedLeaveCanBeRetriedAndAcceptanceDoesNotWaitForTerminalStatus() async {
        await run([], initialStatus: "in_call") { planner, api, _, _, _ in
            #expect(await eventually { planner.attending?.count == 1 })
            await api.rejectLeave(true)
            #expect(await !planner.leave("test"))
            #expect(planner.leaving.isEmpty && planner.leaveErrors["test"] != nil)
            await api.rejectLeave(false)
            #expect(await planner.leave("test"))
            #expect(planner.leaving == ["test"] && planner.leaveErrors.isEmpty)
            #expect(await api.leaves == ["first:test", "first:test"])
        }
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

    @Test func signingOutRemovesOnlyTheSelectedMeetingAccountAndRefreshesTheMenu() async {
        let api = Backend()
        let model = MbotAttendances(http: api, owner: { "first" })
        await model.meetAccounts()
        #expect(model.meetingAccounts?.linked == ["google", "teams"])
        await model.disconnectMeet("teams")
        #expect(model.meetingAccounts?.linked == ["google"])
        await model.disconnectMeet("google")
        #expect(model.meetingAccounts?.linked.isEmpty == true)
        #expect(model.meetingAccounts?.providers == ["google", "teams"])
        #expect(await !model.dispatch(url: meet, instructions: ""))
        #expect(await api.requests.isEmpty)
    }

    @Test func dispatchRequiresTheMatchingAccountEvenAfterDisconnect() async {
        let api = Backend()
        let model = MbotAttendances(http: api, owner: { "first" })
        await api.setLinked(["teams"])
        #expect(await !model.dispatch(url: meet, instructions: ""))
        #expect(await model.dispatch(url: "https://teams.live.com/meet/123", instructions: ""))
        await api.setLinked(["google"])
        #expect(await model.dispatch(url: meet, instructions: ""))
        await api.setLinked([])
        #expect(await !model.dispatch(url: meet, instructions: "", joinAt: start))
        await api.setLinked(nil)
        #expect(await !model.dispatch(url: meet, instructions: ""))
        #expect(await api.requests.count == 2)
    }

    @Test func automaticJoinWaitsForTheMatchingAccount() async {
        await run([event(meet)]) { planner, api, date, _, _ in
            await api.setLinked(["teams"])
            planner.setAutoJoin(true)
            date.set(start)
            await planner.refresh()
            #expect(await eventually { !planner.loading })
            #expect(await api.requests.isEmpty)
            await api.setLinked(["google"])
            await planner.refresh()
            #expect(await api.requests.count == 1)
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
        for client in MCPClient.allCases where client.usesCLI {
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

    @Test func clientSetupDoesNotRequireBearerInArguments() {
        let id = UUID()
        let server = MCPSetup(executable: URL(filePath: "/Test App/mm2t"), id: id)
        for client in MCPClient.allCases where client.usesCLI {
            let args = client.arguments(server)
            #expect(args.contains("/Test App/mm2t") && args.suffix(2) == server.args[...])
            #expect(args.prefix(2) == ["mcp", "add"])
        }
    }
}
