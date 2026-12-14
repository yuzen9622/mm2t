import AppKit
import MM2TApp
import UniformTypeIdentifiers
import SwiftUI

/// Sends the user's Mbot into a Google Meet or Teams meeting and shows each Mbot's state.
struct MbotSheet: View {
    let model: MbotAttendances
    let dismiss: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var url = ""
    @State private var instructions = ""
    @State private var afterMeeting = ""
    @State private var scheduled = false
    @State private var joinAt = Date().addingTimeInterval(900)
    @FocusState private var focused: Bool

    private var cleaned: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send Mbot to a Meeting").font(Typo.title)
            FieldBox { TextField("Meeting link", text: $url).focused($focused).onSubmit(send) }
            FieldBox { TextField("In-meeting instructions (public, optional)", text: $instructions, axis: .vertical).lineLimit(1...3) }
            FieldBox { TextField("After the meeting (optional)", text: $afterMeeting, axis: .vertical).lineLimit(1...3) }
            HStack {
                Toggle("Schedule", isOn: $scheduled)
                if scheduled {
                    DatePicker("Join at", selection: $joinAt, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
            }
            Text("Mbot records audio, captions and chat. In-meeting instructions appear in chat. Follow-up results stay in mm2t.")
                .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = model.error {
                Text(verbatim: error).font(Typo.caption).foregroundStyle(Palette.danger)
            }
            HStack(spacing: 8) {
                Spacer()
                PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
                PillButton("Send", kind: .primary, action: send).keyboardShortcut(.defaultAction)
                    .disabled(cleaned.isEmpty || model.busy || (scheduled && joinAt <= Date()))
            }
            if !model.items.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.items) { item in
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
                .frame(maxHeight: 260)
            }
        }
        .padding(22).frame(width: 490)
        .background(Palette.window)
        .onAppear { focused = true }
        .task {
            // Follow the Mbots while the sheet is open.
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(4))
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
