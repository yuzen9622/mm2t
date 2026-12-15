import AppKit
import MM2TApp
import MM2TSystem
import UniformTypeIdentifiers
import SwiftUI

/// Sends the user's Mbot into a Google Meet or Teams meeting and shows each Mbot's state.
struct MbotMeetingsSection: View {
    let app: AppController
    let model: MbotAttendances
    @Environment(\.openURL) private var openURL
    @State private var calendars = false
    @State private var consent = false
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
                PillButton("Meet shortcut", icon: "external-link") { extensionHelp.toggle() }
                    .popover(isPresented: $extensionHelp) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Add the Mbot").font(Typo.bodyStrong)
                            Text("In Chrome, open chrome://extensions, turn on Developer mode and choose Load unpacked. Select the folder shown in Finder, then reload Meet.").fixedSize(horizontal: false, vertical: true)
                            PillButton("Show extension folder", icon: "external-link") { revealExtension() }
                            if extensionFailed { Text("Could not prepare the extension.").foregroundStyle(Palette.danger) }
                        }.font(Typo.body).padding(16).frame(width: 336)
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
            } else if let ended = recentlyEnded, current.contains(where: { $0.live && $0.meetingUrl == ended.meetingUrl }) {
                recentlyEnded = nil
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
            while !Task.isCancelled {
                app.setup.refreshPermissions()
                now = Date()
                await model.refresh()
                try? await Task.sleep(for: .seconds(4))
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
                if item.status == "in_call" {
                    MbotHistory(model: model, attendance: item)
                }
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
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(Self.platform(item.platform)) · \(Self.status(item))").font(Typo.bodyStrong)
                if item.status == "scheduled", let date = item.scheduledDate {
                    Text(date.formatted(date: .abbreviated, time: .shortened)).font(Typo.caption)
                }
                Text(verbatim: String(item.meetingUrl.prefix { $0 != "?" && $0 != "#" })).font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let room = item.roomUrl.flatMap(URL.init(string:)) {
                PillButton("Room") { openURL(room) }
            }
            if item.status == "in_call" {
                PillButton(item.capture == "paused" ? "Resume" : "Pause") {
                    Task { await model.setCapture(item.attendanceId, paused: item.capture != "paused") }
                }
            }
            if item.status == "left" {
                PillButton("Save audio") {
                    let panel = NSSavePanel()
                    panel.allowedContentTypes = [UTType(filenameExtension: "webm") ?? UTType(importedAs: "org.webmproject.webm")]
                    panel.nameFieldStringValue = "Mbot-" + String(item.id.prefix(8)) + ".webm"
                    WindowSharing.exclude(panel)
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    Task { await model.saveAudio(item.id, to: url) }
                }.disabled(model.busy)
            }
            if item.live {
                PillButton(item.status == "scheduled" ? "Cancel" : "Leave") { Task { await model.leave(item.attendanceId) } }
            }
        }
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
        case "scheduled": String(localized: "Scheduled")
        case "joining": String(localized: "Joining")
        case "waiting_admission": String(localized: "Waiting to be admitted")
        case "in_call": item.capture == "paused" ? String(localized: "In the meeting · Capture paused") : String(localized: "In the meeting · Capturing")
        case "rejected": String(localized: "Not admitted")
        case "cancelled": String(localized: "Cancelled")
        case "failed":
            switch item.reason {
            case "meet_account_required": String(localized: "Sign in to Google Meet with the Mbot account.")
            case "meet_account_mismatch": String(localized: "Meet is signed in to a different Google account.")
            case "meet_account_unverified": String(localized: "Could not verify the Mbot account on Meet.")
            case "meet_blocked_guest", "meet_join_denied": String(localized: "Google Meet declined the join request.")
            case "zoom_blocked_guest", "zoom_authorization_required": String(localized: "Zoom requires authorization for Mbot to join.")
            case "admission_timeout": String(localized: "Admission timed out")
            case "announcement_failed": String(localized: "Could not announce recording. Mbot left.")
            default: String(localized: "Couldn't join")
            }
        default: String(localized: "Left")
        }
    }
}

private struct MbotHistory: View {
    let model: MbotAttendances
    let attendance: MbotAttendances.Attendance
    @State private var expanded = false
    @State private var entries: [MbotAttendances.Entry] = []
    @State private var cursor = 0
    @State private var loaded = false
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        DisclosureGroup("Chat and captions", isExpanded: $expanded) {
            LazyVStack(alignment: .leading, spacing: 8) {
                if failed {
                    PillButton("Refresh") { retry += 1 }
                } else if !loaded {
                    ProgressView().controlSize(.small)
                } else if entries.isEmpty {
                    Text("No chat or captions yet.").foregroundStyle(Palette.secondary)
                }
                ForEach(entries) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: entry.sender).font(Typo.bodyStrong)
                            if entry.kind == "caption" {
                                Text("Platform captions").foregroundStyle(Palette.secondary)
                            }
                            if let date = entry.date {
                                Text(date.formatted(date: .omitted, time: .standard)).foregroundStyle(Palette.secondary)
                            }
                        }
                        Text(verbatim: entry.text).textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Typo.caption)
        .task(id: expanded ? retry : -1) {
            guard expanded else { return }
            failed = false
            while !Task.isCancelled {
                let next = await model.entries(for: attendance.id, after: cursor)
                guard !Task.isCancelled else { return }
                guard let page = next else { failed = true; return }
                loaded = true
                if let last = page.last, last.seq > cursor {
                    entries += page.filter { $0.seq > cursor && ["chat", "caption", "reply"].contains($0.kind) }
                    cursor = last.seq
                    if page.count == 1000 { continue }
                }
                guard model.items.first(where: { $0.id == attendance.id })?.live == true else { return }
                try? await Task.sleep(for: .seconds(4))
            }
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
            if let error = model?.error { Text(verbatim: error).foregroundStyle(Palette.danger) }
            HStack {
                Spacer()
                PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
                if app.collabAccount?.user != nil && !sent {
                    PillButton("Add Mbot", kind: .primary) {
                        guard let request = app.makeMbotAttendances() else { return }
                        model = request
                        Task { sent = await request.dispatch(url: link.absoluteString, instructions: "") }
                    }
                }
            }.disabled(model?.busy == true)
        }
        .onChange(of: app.collabAccount?.user?.id) { previous, _ in if previous != nil { dismiss() } }
        .interactiveDismissDisabled(model?.busy == true)
        .font(Typo.body).padding(22).frame(width: 410).background(Palette.window)
    }
}
