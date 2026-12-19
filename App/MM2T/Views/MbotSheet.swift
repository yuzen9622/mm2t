import AppKit
import MM2TApp
import MM2TSystem
import UniformTypeIdentifiers
import SwiftUI

/// Sends the user's Mbot into a Google Meet or Teams meeting and shows each Mbot's state.
struct MbotMeetingsSection: View {
    let app: AppController
    let model: MbotAttendances
    let accounts: MbotAttendances.MeetingAccounts
    @State private var calendars = false
    @State private var consent = false
    @State private var selectedSeries: MbotPlanner.Meeting?
    @State private var recentlyEnded: MbotAttendances.Attendance?
    @State private var detectionSettings = false
    @State private var expanded = false
    @State private var showingDetails = false
    @State private var extensionHelp = false
    @State private var extensionFailed = false
    @State private var now = Date()

    private var planner: MbotPlanner { app.mbotPlanner }
    private var live: [MbotAttendances.Attendance] { model.items.filter(\.live) }
    private var choices: [MbotPlanner.Meeting] {
        planner.choices(at: now, excluding: Set(live.compactMap { URL(string: $0.meetingUrl).flatMap(MbotPlanner.key) }))
            .filter { accounts.linked.contains($0.key.hasPrefix("meet:") ? "google" : "teams") }
    }

    private var availableBrowsers: [String] {
        return app.setup.automation.filter { $0.value == .granted }.keys.sorted()
    }

    private var missingBrowsers: [String] {
        app.setup.automation.filter { $0.value == .notDetermined || $0.value == .denied }.keys.sorted()
    }

    @ViewBuilder private var detection: some View {
        if !missingBrowsers.isEmpty && planner.browser == nil && planner.openTab == nil {
            PillButton("Detect meetings", icon: "video") { detectionSettings.toggle() }
                .popover(isPresented: $detectionSettings) {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Allow mm2t to read the active tab so it can find Meet and Teams calls.")
                            .font(Typo.body).fixedSize(horizontal: false, vertical: true)
                        ForEach(missingBrowsers, id: \.self) { id in
                            let browser = SystemSignalReader.appName(bundleID: id) ?? id
                            PermissionRow(title: "\(browser)", state: app.setup.automation[id] ?? .unknown,
                                          pane: .automation, requestKind: .primary) {
                                Task { await app.setup.requestAutomation(of: id) }
                            }
                        }
                    }.padding(16).frame(width: 316)
                }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(verbatim: "Mbot").font(Typo.heading)
                IconButton("Recording notice", icon: "info-circle", tint: Palette.secondary) { showingDetails.toggle() }
                    .popover(isPresented: $showingDetails) {
                        Text("Mbot records audio, captions and chat. Ask everyone before adding it.")
                            .font(Typo.body).fixedSize(horizontal: false, vertical: true).padding(16).frame(width: 290)
                    }
                Spacer(minLength: 0)
                if planner.loading || model.busy { ProgressView().controlSize(.small) }
                detection
                MeetAccounts(model: model, accounts: accounts)
                if accounts.linked.contains("google") {
                    PillButton("Meet shortcut", icon: "external-link") { extensionHelp.toggle() }
                        .popover(isPresented: $extensionHelp) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Add the Mbot").font(Typo.bodyStrong)
                                Text("In Chrome, open chrome://extensions, turn on Developer mode and choose Load unpacked. Select the folder shown in Finder, then reload Meet.").fixedSize(horizontal: false, vertical: true)
                                PillButton("Show extension folder", icon: "external-link") { revealExtension() }
                                if extensionFailed { Text("Could not prepare the extension.").foregroundStyle(Palette.danger) }
                            }.font(Typo.body).padding(16).frame(width: 336)
                        }
                }
                if !app.dashboard.calendarSources.isEmpty {
                    PillButton("Calendars", icon: "calendar-event") { calendars.toggle() }
                        .popover(isPresented: $calendars, arrowEdge: .bottom) {
                            CalendarSourceList(model: app.dashboard).frame(width: 326).padding(16)
                        }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                if !app.dashboard.calendarSources.isEmpty || planner.autoJoin {
                    Toggle("Auto-join calendar meetings", isOn: Binding(get: { planner.autoJoin }, set: { enabled in
                        if !enabled { planner.setAutoJoin(false) }
                        else if planner.connected.isEmpty { calendars = true }
                        else { consent = true }
                    })).toggleStyle(SwitchStyle())
                }
                if planner.hasSelectedSeries {
                    Button("Stop auto-joining all selected series") { planner.stopSelectedSeries() }
                        .buttonStyle(.link).font(Typo.caption)
                }
                if !live.isEmpty { records(live) }
                if planner.failed {
                    Text("Some calendars couldn’t be refreshed.").foregroundStyle(Palette.danger)
                }
                let meetings = choices
                if !meetings.isEmpty {
                    group(expanded ? meetings : Array(meetings.prefix(2)))
                    if meetings.count > 2 {
                        Button(expanded ? "Show fewer meetings" : "Show all meetings") { expanded.toggle() }
                            .buttonStyle(.link).font(Typo.caption)
                    }
                } else if !planner.loading && live.isEmpty {
                    Text("Switch to your Meet or Teams tab to show it here.")
                        .font(Typo.caption).foregroundStyle(Palette.secondary)
                }
                if let item = recentlyEnded {
                    HStack {
                        row(item)
                        IconButton("Close", icon: "x") { recentlyEnded = nil }
                    }
                }
            }.card()
            if let error = model.error ?? planner.automaticError {
                Text(verbatim: error).font(Typo.caption).foregroundStyle(Palette.danger)
            }
        }
        .font(Typo.body)
        .alert("Auto-join this series?", isPresented: Binding(
            get: { selectedSeries != nil }, set: { if !$0 { selectedSeries = nil } }
        ), presenting: selectedSeries) { meeting in
            Button("Allow auto-join") { planner.setSeriesAutoJoin(true, for: meeting) }
            Button("Keep manual", role: .cancel) {}
        } message: { meeting in
            Text(verbatim: meeting.title.isEmpty ? meeting.platform : meeting.title)
                + Text(verbatim: "\n")
                + Text("While mm2t is running, Mbot will join future meetings in this series that you host or accept. It records audio, captions and chat. Get everyone’s consent first.")
        }
        .alert("Allow Mbot to join automatically?", isPresented: $consent) {
            Button("Allow auto-join") { planner.setAutoJoin(true) }
            Button("Keep manual", role: .cancel) { planner.setAutoJoin(false) }
        } message: {
            Text("While mm2t is running, Mbot will join future Meet and Teams calls you host or accept on connected calendars. It records audio, captions and chat. Get everyone’s consent first. Turn this off here at any time.")
        }
        .onChange(of: model.items) { previous, current in
            // Surface an outcome for a just-finished request, never the account's history.
            let active = Set(previous.filter(\.live).map(\.id))
            if let ended = current.first(where: { active.contains($0.id) && ["failed", "rejected", "left"].contains($0.status) }) {
                recentlyEnded = ended
            } else if let ended = recentlyEnded {
                recentlyEnded = current.contains(where: { $0.live && $0.meetingUrl == ended.meetingUrl })
                    ? nil : current.first(where: { $0.id == ended.id })
            }
        }
        .task(id: availableBrowsers) { app.checkOpenMbotCall(in: availableBrowsers) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            app.checkOpenMbotCall(in: availableBrowsers)
        }
        .task {
            await app.dashboard.reloadCalendar()
            while !Task.isCancelled {
                await planner.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onChange(of: app.dashboard.calendarSources) { Task { await planner.refresh() } }
        .task {
            for await _ in model.changes() {
                app.setup.refreshPermissions()
                now = Date()
                await model.refresh()
            }
        }
    }

    private func group(_ meetings: [MbotPlanner.Meeting]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(meetings) { meeting in
                let next = (meeting.start ?? now) > now
                HStack(spacing: 12) {
                    Icon("video", size: 18).foregroundStyle(next ? Palette.secondary : Palette.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: meeting.title.isEmpty ? meeting.platform : meeting.title)
                            .font(Typo.bodyStrong).lineLimit(1)
                        if meeting.start == nil {
                            HStack(spacing: 5) {
                                Text(planner.browser?.key == meeting.key ? "In progress" : "Open in browser")
                                    .foregroundStyle(Palette.orange)
                                Text(verbatim: meeting.url.lastPathComponent).foregroundStyle(Palette.secondary).lineLimit(1)
                            }.font(Typo.caption)
                        } else if !next {
                            Text("In progress").font(Typo.caption).foregroundStyle(Palette.orange)
                        } else if let date = meeting.start {
                            Text(verbatim: meeting.platform + " · " + date.formatted(date: .abbreviated, time: .shortened))
                                .font(Typo.caption).foregroundStyle(Palette.secondary)
                        }
                        if meeting.canChooseSeries && !planner.autoJoin {
                            if planner.joinsSeries(meeting) {
                                Button("Stop auto-joining this series") {
                                    planner.setSeriesAutoJoin(false, for: meeting)
                                }.buttonStyle(.link).font(Typo.caption)
                            } else {
                                Button("Auto-join this series") { selectedSeries = meeting }
                                    .buttonStyle(.link).font(Typo.caption)
                            }
                        }
                    }
                    Spacer()
                    PillButton(next ? "Schedule" : "Add Mbot", kind: next ? .ghost : .primary) {
                        guard (meeting.end ?? .distantFuture) > Date() else { return }
                        Task {
                            _ = await model.dispatch(url: meeting.url.absoluteString, instructions: "",
                                                     joinAt: meeting.start.flatMap { $0 > Date() ? $0 : nil })
                        }
                    }.disabled(model.busy)
                        .help("Mbot records audio, captions and chat. Ask everyone before adding it.")
                }
            }
        }
    }

    private func records(_ items: [MbotAttendances.Attendance]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { item in
                row(item)
                ForEach(model.followUps.filter { $0.attendanceId == item.id }) { task in
                    DisclosureGroup {
                        if task.result != nil, item.executor == "mm2t" {
                            Text("Based on chat and platform captions. Check the recording if the spoken language was misidentified.")
                                .foregroundStyle(Palette.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text(Self.resultText(task.result ?? task.instructions))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        Text(verbatim: Self.taskStatus(task) + " · " + task.instructions).lineLimit(1)
                    }.font(Typo.caption)
                }
            }
        }
    }

    private func row(_ item: MbotAttendances.Attendance) -> some View {
        HStack(spacing: 10) {
            Button { if item.status != "scheduled" { MainNavigation.shared.mbotLive = item.id } } label: {
                HStack(spacing: 12) {
                    Icon("video", size: 18).foregroundStyle(item.status == "in_call" ? Palette.orange : Palette.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: Self.title(item)).font(Typo.bodyStrong).lineLimit(1).truncationMode(.middle)
                        if item.status == "in_call" {
                            if item.capture == "paused" { Text("Paused").font(Typo.caption).foregroundStyle(Palette.secondary) }
                        } else if item.status == "scheduled", let date = item.scheduledDate {
                            Text(date.formatted(date: .abbreviated, time: .shortened)).font(Typo.caption).foregroundStyle(Palette.secondary)
                        } else {
                            Text(verbatim: Self.status(item)).font(Typo.caption)
                                .foregroundStyle(["failed", "rejected"].contains(item.status) || item.recordingStatus == "retry"
                                                 ? Palette.danger : Palette.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(item.status == "scheduled")
            if item.reason == "announcement_pending" {
                PillButton("I notified everyone about recording and transcription") {
                    Task { await model.confirmNotice(item.attendanceId) }
                }
            }
            if item.status == "in_call", !planner.leaving.contains(item.id) {
                PillButton(item.capture == "paused" ? "Resume" : "Pause") {
                    Task { await model.setCapture(item.attendanceId, paused: item.capture != "paused") }
                }
            }
            if item.status == "left", item.recordingStatus != "unavailable" {
                if item.recordingStatus != "processing", item.recordingStatus != "completed" {
                    PillButton(item.postMode == "mm2t" ? "Transcribe with mm2t" : "Transcribe on this Mac") {
                        Task { await model.transcribe(item, in: app) }
                    }.disabled(model.busy)
                }
                PillButton("Save audio") {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [UTType(filenameExtension: "webm") ?? UTType(importedAs: "org.webmproject.webm")]
                    panel.nameFieldStringValue = "Mbot-" + String(item.id.prefix(8)) + ".webm"
                    WindowSharing.exclude(panel)
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    Task { await model.saveAudio(item.id, to: url) }
                }.disabled(model.busy)
            }
            if let error = planner.leaveErrors[item.id] {
                Text(verbatim: error).font(Typo.caption).foregroundStyle(Palette.danger)
            }
            if item.status == "scheduled" {
                PillButton("Cancel") { Task { await model.leave(item.id) } }
            } else if planner.leaving.contains(item.id) {
                Text("Leaving…").font(Typo.caption)
            } else if item.live {
                PillButton("Leave") { Task { await planner.leave(item.id) } }
            }
        }
    }

    /// "Google Meet · abc-defg-hij": the platform and the meeting's own code.
    static func title(_ item: MbotAttendances.Attendance) -> String {
        let code = URL(string: item.meetingUrl).map(\.lastPathComponent).flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
        return [platform(item.platform), code].compactMap { $0 }.joined(separator: " · ")
    }

    private func revealExtension() {
        let directory = app.paths.root.appending(path: "mm2t for Google Meet", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in ["manifest.json", "add-mbot.js"] {
                guard let source = Bundle.main.url(forResource: file, withExtension: nil) else { throw CocoaError(.fileNoSuchFile) }
                try Data(contentsOf: source).write(to: directory.appending(component: file), options: .atomic)
            }
            NSWorkspace.shared.activateFileViewerSelecting([directory])
            extensionFailed = false
        } catch { extensionFailed = true }
    }

    private static func resultText(_ source: String) -> AttributedString {
        var text = (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(source)
        text.link = nil
        return text
    }

    private static func taskStatus(_ task: MbotAttendances.FollowUp) -> String {
        switch task.status {
        case "done": String(localized: "Follow-up ready")
        case "cancelled": String(localized: "Cancelled")
        case "failed": String(localized: "Follow-up failed")
        case "waiting": String(localized: "Waiting for meeting to end")
        default: String(localized: "Preparing follow-up")
        }
    }

    private static func platform(_ value: String) -> String {
        switch value {
        case "meet": "Google Meet"
        case "zoom": "Zoom"
        default: "Microsoft Teams"
        }
    }

    private static func status(_ item: MbotAttendances.Attendance) -> String {
        switch item.status {
        case "left":
            switch item.recordingStatus {
            case "queued": String(localized: "Left · Waiting for a Mac to import the recording")
            case "processing": String(localized: "Left · Processing recording…")
            case "retry": String(localized: "Recording import failed. mm2t will retry.")
            case "completed": String(localized: "Left · Recording transcribed")
            case "unavailable": String(localized: "No recording is available for this meeting.")
            default: String(localized: "Left")
            }
        case "scheduled": String(localized: "Scheduled")
        case "joining": String(localized: "Joining")
        case "waiting_admission": item.reason == "announcement_pending" ? String(localized: "Chat notice failed · Not recording") : String(localized: "Waiting to be admitted")
        case "in_call": item.capture == "paused" ? String(localized: "In the meeting · Capture paused") : String(localized: "In the meeting · Capturing")
        case "rejected": String(localized: "Not admitted")
        case "cancelled": String(localized: "Cancelled")
        case "failed":
            switch item.reason {
            case "meeting_account_required": item.platform == "teams" ? String(localized: "Connect Microsoft Teams first.") : String(localized: "Connect Google Meet first.")
            case "provider_not_configured": String(localized: "Meeting account connections are unavailable.")
            case "meet_account_required": String(localized: "Sign in to Google Meet with the Mbot account.")
            case "meet_account_mismatch": String(localized: "Meet is signed in to a different Google account.")
            case "meet_account_unverified": String(localized: "Could not verify the Mbot account on Meet.")
            case "meet_blocked_guest", "meet_join_denied": String(localized: "Google Meet declined the join request.")
            case "zoom_blocked_guest", "zoom_authorization_required": String(localized: "Zoom requires authorization for Mbot to join.")
            case "teams_meeting_not_found": String(localized: "Teams couldn’t find the meeting. Check the original invitation link.")
            case "admission_timeout": String(localized: "Admission timed out")
            case "announcement_failed": String(localized: "Could not announce recording. Mbot left.")
            default: String(localized: "Couldn't join")
            }
        default: String(localized: "Left")
        }
    }
}

enum MbotResponder: String, CaseIterable {
    case agentThenMm2t = "agent_then_mm2t"
    case agentOnly = "agent_only"
    case mm2tOnly = "mm2t_only"

    var title: String {
        switch self {
        case .agentThenMm2t: String(localized: "Agent first, then mm2t")
        case .agentOnly: String(localized: "Agents only")
        case .mm2tOnly: String(localized: "mm2t only")
        }
    }
}

/// Every call to the Mbot as part of the meeting record: who asked, who answered and each step they took.
struct MbotInteractions: View {
    let model: MbotAttendances
    var attendance: MbotAttendances.Attendance?
    var meetingID: String?
    @State private var responder = ""
    @State private var tool = ""
    @State private var fallback = false
    @State private var expanded = false
    @State private var record: MbotAttendances.InteractionRecord?
    @State private var failed = false
    @State private var retry = 0

    init(model: MbotAttendances, attendance: MbotAttendances.Attendance? = nil,
         meetingID: String? = nil, startsExpanded: Bool = false) {
        self.model = model
        self.attendance = attendance
        self.meetingID = meetingID
        _expanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        DisclosureGroup("Interaction record", isExpanded: $expanded) {
            LazyVStack(alignment: .leading, spacing: 10) {
                if failed {
                    PillButton("Refresh") { retry += 1 }
                } else if let record {
                    if record.interactions.isEmpty && record.tasks.isEmpty && record.other.isEmpty {
                        Text("Nobody has called the Mbot yet.").foregroundStyle(Palette.secondary)
                    }
                    filters(record)
                    ForEach(record.interactions.filter(matches)) { interaction in card(interaction) }
                    if !fallback && responder.isEmpty {
                        ForEach(record.tasks.filter { $0.steps.contains(where: includes) }) { task in
                            DisclosureGroup("Follow-up work") { steps(task.steps) }
                        }
                        if record.other.contains(where: includes) {
                            DisclosureGroup("Other agent activity") { steps(record.other, privateActivity: true) }
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Typo.caption)
        .task(id: expanded ? retry : -1) {
            guard expanded, !Task.isCancelled else { return }
            failed = false
            if let meetingID {
                var next = await model.recordingInteractions(for: meetingID)
                guard !Task.isCancelled else { return }
                if next == nil { next = await model.interactions(for: meetingID) }
                guard !Task.isCancelled else { return }
                record = next
                failed = next == nil
                return
            }
            guard let attendance else { return }
            for await _ in model.changes() {
                let next = await model.interactions(for: attendance.id)
                guard !Task.isCancelled else { return }
                guard let next else { failed = true; return }
                record = next
                guard model.items.first(where: { $0.id == attendance.id })?.live == true else { return }
            }
        }
    }

    private func matches(_ interaction: MbotAttendances.Interaction) -> Bool {
        (!fallback || interaction.responder?.fallback == true)
            && (responder.isEmpty || responder == interaction.responder?.name)
            && (tool.isEmpty || interaction.steps.contains(where: includes))
    }

    private func includes(_ step: MbotAttendances.Step) -> Bool { tool.isEmpty || step.tool == tool }

    @ViewBuilder private func filters(_ record: MbotAttendances.InteractionRecord) -> some View {
        let names = Set(record.interactions.compactMap { $0.responder?.name }).sorted()
        let steps = record.other + record.interactions.flatMap(\.steps) + record.tasks.flatMap(\.steps)
        let tools = Set(steps.map(\.tool)).sorted()
        if !tools.isEmpty || !names.isEmpty {
            HStack {
                if !names.isEmpty {
                    Picker("All responders", selection: $responder) {
                        Text("All responders").tag("")
                        ForEach(names, id: \.self) { Text(verbatim: $0).tag($0) }
                    }.labelsHidden()
                }
                Picker("All tools", selection: $tool) {
                    Text("All tools").tag("")
                    ForEach(tools, id: \.self) { Text(verbatim: $0).tag($0) }
                }.labelsHidden()
                if !names.isEmpty { Toggle("Fallback only", isOn: $fallback).toggleStyle(.checkbox) }
            }
        }
    }

    private func card(_ interaction: MbotAttendances.Interaction) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: interaction.question).textSelection(.enabled)
                steps(interaction.steps)
                if let reply = interaction.reply {
                    Text(verbatim: reply.text).textSelection(.enabled)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Palette.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
                let timings = [interaction.claimMs.map { String(localized: "Claimed after \(Self.seconds($0))") },
                               interaction.replyMs.map { String(localized: "Replied after \(Self.seconds($0))") }].compactMap { $0 }
                if !timings.isEmpty {
                    Text(verbatim: timings.joined(separator: " · ")).foregroundStyle(Palette.secondary)
                }
            }
            .padding(.top, 4)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if let date = interaction.date {
                        Text(date.formatted(date: .omitted, time: .shortened)).foregroundStyle(Palette.secondary)
                    }
                    Text(verbatim: interaction.asker).font(Typo.bodyStrong)
                    Text(verbatim: interaction.question).lineLimit(1)
                }
                Text(verbatim: Self.answerer(interaction)).foregroundStyle(Palette.secondary).lineLimit(1)
            }
        }
    }

    private func steps(_ steps: [MbotAttendances.Step], privateActivity: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(steps.filter(includes)) { step in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let date = step.date {
                        Text(date.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(Palette.secondary)
                    }
                    if privateActivity && ["transcript_read", "decisions_list", "room_read"].contains(step.tool) {
                        Text("Private read").foregroundStyle(Palette.secondary)
                    }
                    Text(verbatim: step.summary).textSelection(.enabled)
                    if let link = step.link { Link("Open result", destination: link) }
                    if let duration = step.durationMs { Text(verbatim: Self.seconds(duration)).foregroundStyle(Palette.secondary) }
                    Text(verbatim: step.by ?? "").foregroundStyle(Palette.secondary)
                    if step.outcome == "error" {
                        Text(verbatim: step.error ?? "error").foregroundStyle(.red)
                    } else if step.outcome == "replayed" {
                        Text("Resent; earlier result kept").foregroundStyle(Palette.secondary)
                    }
                }
            }
        }
    }

    private static func seconds(_ ms: Double) -> String {
        Duration.milliseconds(Int64(ms)).formatted(.units(allowed: [.minutes, .seconds], width: .narrow))
    }

    private static func answerer(_ interaction: MbotAttendances.Interaction) -> String {
        guard let responder = interaction.responder else { return String(localized: "Answered before the record began") }
        switch responder.kind {
        case "agent": return responder.name ?? String(localized: "Agent")
        case "none": return String(localized: "No answer · fixed reply posted")
        case "pending": return String(localized: "Waiting for an answer")
        default:
            guard responder.fallback else { return "mm2t" }
            let reason = switch responder.reason {
            case "no_agent_online": String(localized: "no agent was listening")
            case "claim_timeout": String(localized: "no agent claimed it within 15 s")
            case "lease_expired": String(localized: "the agent's claim expired")
            case "released": String(localized: "the agent handed it back")
            case "claim_limit": String(localized: "the agent reached the 10-minute limit")
            default: String(localized: "the agent did not answer")
            }
            return String(localized: "mm2t stepped in: \(reason)")
        }
    }
}

/// Links can come from any website. Keep the actual dispatch behind a local confirmation.
struct MbotInvitation: View {
    let app: AppController
    let link: URL
    let dismiss: () -> Void
    @State private var model: MbotAttendances?
    @State private var sent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(link.host == "meet.google.com" ? "Add Mbot to Google Meet?" : "Add Mbot to Microsoft Teams?").font(Typo.title)
            Text(verbatim: link.absoluteString).textSelection(.enabled)
            if let user = app.collabAccount?.user {
                Text(verbatim: user.email).font(Typo.caption).foregroundStyle(Palette.secondary)
                if sent {
                    Text("Invitation sent. Check Mbot for admission status.").foregroundStyle(Palette.success)
                } else {
                    Text("Mbot records audio, captions and chat. Ask everyone before adding it.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else { Text("Sign in to send your Mbot.") }
            if let model, !sent, app.collabAccount?.user != nil {
                MbotAccountGate(model: model, provider: MbotAttendances.MeetingAccounts.provider(for: link)) { _ in
                    if let error = model.error { Text(verbatim: error).foregroundStyle(Palette.danger) }
                    PillButton("Add Mbot", kind: .primary) {
                        Task { sent = await model.dispatch(url: link.absoluteString, instructions: "") }
                    }
                }.disabled(model.busy)
            }
            PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity).disabled(model?.busy == true)
        }
        .task(id: app.collabAccount?.user?.id) { model = app.makeMbotAttendances() }
        .onChange(of: app.collabAccount?.user?.id) { previous, _ in if previous != nil { dismiss() } }
        .interactiveDismissDisabled(model?.busy == true)
        .font(Typo.body).padding(22).frame(width: 410).background(Palette.window)
    }
}
