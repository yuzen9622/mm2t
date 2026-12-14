import AppKit
import MM2TApp
import UniformTypeIdentifiers
import SwiftUI

/// Sends the user's Mbot into a Google Meet or Teams meeting and shows each Mbot's state.
struct MbotSheet: View {
    let app: AppController
    let model: MbotAttendances
    let dismiss: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var url = ""
    @State private var instructions = ""
    @State private var afterMeeting = ""
    @State private var scheduled = false
    @State private var joinAt = Date().addingTimeInterval(900)
    @State private var options = false
    @State private var calendars = false
    @State private var consent = false
    @State private var history = false
    @State private var extensionHelp = false
    @State private var extensionFailed = false
    @State private var now = Date()

    private var planner: MbotPlanner { app.mbotPlanner }
    private var cleaned: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var live: [MbotAttendances.Attendance] { model.items.filter(\.live) }
    private var choices: [MbotPlanner.Meeting] {
        var choices = planner.meetings.filter { ($0.end ?? .distantFuture) > now }
        if let browser = planner.browser, !choices.contains(where: { $0.key == browser.key && ($0.start ?? now) <= now }) {
            choices.insert(browser, at: 0)
        }
        return choices.filter { meeting in
            !live.contains { URL(string: $0.meetingUrl).flatMap(MbotPlanner.key) == meeting.key }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Send Mbot to a Meeting").font(Typo.title)
                Spacer()
                if planner.loading || model.busy { ProgressView().controlSize(.small) }
                if !app.dashboard.calendarSources.isEmpty {
                    PillButton("Calendars", icon: "calendar-event") { calendars.toggle() }
                        .popover(isPresented: $calendars, arrowEdge: .bottom) {
                            CalendarSourceList(model: app.dashboard).frame(width: 326).padding(16)
                        }
                }
            }
            Text("Mbot records audio, captions and chat. Ask everyone before adding it.")
                .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !live.isEmpty { records(live) }
                    if planner.failed {
                        Text("Some calendars couldn’t be refreshed.").foregroundStyle(Palette.danger)
                    }
                    if !choices.isEmpty {
                        let current = choices.filter { ($0.start ?? now) <= now }
                        let upcoming = choices.filter { ($0.start ?? now) > now }
                        if !current.isEmpty { group("In progress", current) }
                        if !upcoming.isEmpty { group("Next 7 days", upcoming) }
                    } else if !planner.loading && live.isEmpty {
                        HStack(spacing: 12) {
                            Icon("calendar-event", size: 20).foregroundStyle(Palette.orange)
                            VStack(alignment: .leading, spacing: 4) {
                                if planner.connected.isEmpty && !app.dashboard.calendarSources.isEmpty {
                                    Text("Find meetings on your calendar").font(Typo.bodyStrong)
                                    Text("Connect a calendar to see Google Meet and Teams calls here.").font(Typo.caption)
                                        .foregroundStyle(Palette.secondary)
                                } else {
                                    Text("No upcoming Meet or Teams calls").font(Typo.bodyStrong)
                                }
                            }
                            Spacer()
                            if planner.connected.isEmpty && !app.dashboard.calendarSources.isEmpty {
                                PillButton("Connect") { calendars = true }
                            }
                        }.padding(14).background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.card))
                    }
                    HStack {
                        FieldBox { TextField("Paste a Meet or Teams link", text: $url) }
                        PillButton(scheduled ? "Schedule" : "Add Mbot", kind: .primary, action: send)
                            .disabled(cleaned.isEmpty || model.busy || (scheduled && joinAt <= now))
                    }
                    DisclosureGroup("Instructions and timing", isExpanded: $options) {
                        VStack(alignment: .leading, spacing: 10) {
                            FieldBox { TextField("In-meeting instructions (public, optional)", text: $instructions) }
                            FieldBox { TextField("After the meeting (optional)", text: $afterMeeting) }
                            HStack {
                                Toggle("Schedule", isOn: $scheduled)
                                if scheduled {
                                    DatePicker("Join at", selection: $joinAt, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                                        .labelsHidden()
                                }
                            }
                        }.padding(.top, 8)
                    }
                    Button("Add a shortcut to Google Meet") { extensionHelp.toggle() }
                        .buttonStyle(.link).font(Typo.caption)
                        .popover(isPresented: $extensionHelp) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Add the Mbot").font(Typo.bodyStrong)
                                Text("In Chrome, open chrome://extensions, turn on Developer mode and choose Load unpacked. Select the folder shown in Finder, then reload Meet.").fixedSize(horizontal: false, vertical: true)
                                PillButton("Show extension folder", icon: "external-link") { revealExtension() }
                                if extensionFailed { Text("Could not prepare the extension.").foregroundStyle(Palette.danger) }
                            }.font(Typo.body).padding(16).frame(width: 336)
                        }
                    if model.items.contains(where: { !$0.live }) {
                        DisclosureGroup("Past meetings", isExpanded: $history) {
                            if history { records(model.items.filter { !$0.live }).padding(.top, 8) }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 4).padding(.vertical, 2)
            }.frame(height: choices.isEmpty && live.isEmpty && !options && !history ? 208 : 302)
            if let error = model.error ?? planner.automaticError {
                Text(verbatim: error).font(Typo.caption).foregroundStyle(Palette.danger)
            }
            Divider()
            HStack {
                if !app.dashboard.calendarSources.isEmpty || planner.autoJoin {
                    Toggle("Auto-join calendar meetings", isOn: Binding(get: { planner.autoJoin }, set: { enabled in
                        if enabled { consent = true } else { planner.setAutoJoin(false) }
                    })).toggleStyle(.switch).controlSize(.small)
                        .disabled(planner.connected.isEmpty && !planner.autoJoin)
                }
                Spacer()
                PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
            }
        }
        .font(Typo.body).padding(22).frame(width: 516).background(Palette.window)
        .alert("Allow Mbot to join automatically?", isPresented: $consent) {
            Button("Allow auto-join") { planner.setAutoJoin(true) }
            Button("Keep manual", role: .cancel) { planner.setAutoJoin(false) }
        } message: {
            Text("While mm2t is running, Mbot will join future Meet and Teams calls you host or accept on connected calendars. It records audio, captions and chat. Get everyone’s consent first. Turn this off here at any time.")
        }
        .task {
            await app.dashboard.reloadCalendar()
            while !Task.isCancelled {
                await planner.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onChange(of: planner.connected, initial: true) {
            if !planner.connected.isEmpty && !planner.hasChosen && !calendars { consent = true }
        }
        .onChange(of: calendars) {
            if !calendars && !planner.connected.isEmpty && !planner.hasChosen { consent = true }
        }
        .onChange(of: app.dashboard.calendarSources) { Task { await planner.refresh() } }
        .task {
            while !Task.isCancelled {
                now = Date()
                await model.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func group(_ title: LocalizedStringKey, _ meetings: [MbotPlanner.Meeting]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Typo.captionStrong).foregroundStyle(Palette.secondary)
            ForEach(meetings) { meeting in
                let next = (meeting.start ?? now) > now
                HStack(spacing: 12) {
                    Icon("video", size: 18).foregroundStyle(next ? Palette.secondary : Palette.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: meeting.title.isEmpty ? meeting.platform : meeting.title)
                            .font(Typo.bodyStrong).lineLimit(1)
                        if let date = meeting.start {
                            Text(verbatim: meeting.platform + " · " + date.formatted(date: .abbreviated, time: .shortened))
                                .font(Typo.caption).foregroundStyle(Palette.secondary)
                        } else {
                            Text(verbatim: meeting.url.lastPathComponent).font(Typo.caption).foregroundStyle(Palette.secondary)
                        }
                    }
                    Spacer()
                    PillButton(next ? "Schedule" : "Add Mbot", kind: next ? .ghost : .primary) {
                        guard (meeting.end ?? .distantFuture) > Date() else { return }
                        Task {
                            if await model.dispatch(url: meeting.url.absoluteString, instructions: instructions, afterMeeting: afterMeeting,
                                                    joinAt: meeting.start.flatMap { $0 > Date() ? $0 : nil }) {
                                instructions = ""
                                afterMeeting = ""
                            }
                        }
                    }.disabled(model.busy)
                }.padding(12).background(Palette.card, in: RoundedRectangle(cornerRadius: Radius.control))
            }
        }
    }

    private func records(_ items: [MbotAttendances.Attendance]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { item in
                row(item)
                if item.status == "in_call" || item.status == "left" {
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
                Divider()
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

    private func send() {
        guard !cleaned.isEmpty, !model.busy, !scheduled || joinAt > Date() else { return }
        Task {
            if await model.dispatch(url: cleaned, instructions: instructions, afterMeeting: afterMeeting, joinAt: scheduled ? joinAt : nil) {
                url = ""
                instructions = ""
                afterMeeting = ""
                scheduled = false
                joinAt = Date().addingTimeInterval(900)
            }
        }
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
            case "meet_blocked_guest": String(localized: "Google Meet turned the guest away")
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
            Text("Add Mbot to Google Meet?").font(Typo.title)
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
