import MM2TApp
import SwiftUI

/// Sends the user's Mbot into a Google Meet, Zoom or Teams meeting and shows each Mbot's state.
struct MbotSheet: View {
    let model: MbotAttendances
    let dismiss: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var url = ""
    @State private var instructions = ""
    @FocusState private var focused: Bool

    private var cleaned: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send Mbot to a Meeting").font(Typo.title)
            FieldBox { TextField("Meeting link", text: $url).focused($focused).onSubmit(send) }
            FieldBox { TextField("What should it do? (optional)", text: $instructions, axis: .vertical).lineLimit(1...3) }
            if let error = model.error {
                Text(verbatim: error).font(Typo.caption).foregroundStyle(Palette.danger)
            }
            HStack(spacing: 8) {
                Spacer()
                PillButton("Close", action: dismiss).keyboardShortcut(.cancelAction)
                PillButton("Send", kind: .primary, action: send).keyboardShortcut(.defaultAction)
                    .disabled(cleaned.isEmpty || model.busy)
            }
            if !model.items.isEmpty {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.items.prefix(10)) { item in row(item) }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .padding(22).frame(width: 420)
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
                Text(verbatim: item.meetingUrl).font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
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
            if item.live {
                PillButton("Leave") { Task { await model.leave(item.attendanceId) } }
            }
        }
    }

    private func send() {
        guard !cleaned.isEmpty else { return }
        Task { if await model.dispatch(url: cleaned, instructions: instructions) { url = ""; instructions = "" } }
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
        case "failed": item.reason == "meet_blocked_guest" ? String(localized: "Google Meet turned the guest away") : String(localized: "Couldn't join")
        default: String(localized: "Left")
        }
    }
}
