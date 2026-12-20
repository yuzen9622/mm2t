import MM2TApp
import MM2TCore
import MM2TSystem
import Sparkle
import SwiftUI

struct MenuBarLabel: View {
    let app: AppController?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: badge.image)
            .accessibilityLabel(Text(verbatim: "mm2t"))
            .accessibilityValue(badge.description)
            .onAppear { WindowOpener.register(openWindow) }
    }

    private var badge: MenuBadge {
        switch app?.capture.state {
        case .recording, .endingSoon: .recording
        case .paused: .paused
        case .prompting: .prompt
        default: app?.queue.activeJob == nil ? .idle : .processing
        }
    }
}

/// MenuBarExtra uses a single image for its status item, including any badge.
private enum MenuBadge {
    case idle, recording, paused, prompt, processing

    var description: LocalizedStringKey {
        switch self {
        case .idle: "Ready"
        case .recording: "Recording in progress"
        case .paused: "Paused"
        case .prompt: "Record"
        case .processing: "Processing…"
        }
    }

    @MainActor var image: NSImage {
        let mark = NSImage(named: "SidebarBrandIcon")
        let size = NSSize(width: self == .idle ? 16 : 23, height: 18)
        let image = NSImage(size: size, flipped: false) { bounds in
            // The sidebar artwork has a padded 1024 × 1024 canvas. Fit the ink to 16 pt.
            let scale = 16.0 / 620
            let frame = NSRect(x: -203 * scale, y: 1 - 192 * scale, width: 1024 * scale, height: 1024 * scale)
            NSGraphicsContext.current?.imageInterpolation = .high
            mark?.draw(in: frame)
            NSColor.labelColor.setFill()
            bounds.fill(using: .sourceIn)
            switch self {
            case .idle: break
            case .recording:
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: 17, y: 11, width: 6, height: 6)).fill()
            case .paused:
                NSColor.systemOrange.setFill()
                for x in [17, 21] {
                    NSBezierPath(roundedRect: NSRect(x: x, y: 10, width: 2, height: 7), xRadius: 1, yRadius: 1).fill()
                }
            case .prompt:
                NSRect(x: 19, y: 12, width: 2, height: 6).fill()
                NSRect(x: 19, y: 9, width: 2, height: 2).fill()
            case .processing:
                for y in [3, 8, 13] {
                    NSBezierPath(ovalIn: NSRect(x: 18, y: y, width: 3, height: 3)).fill()
                }
            }
            return true
        }
        image.isTemplate = self != .recording && self != .paused
        return image
    }
}

/// What a recording's meters read, so the menu can be drawn without a running recorder.
struct MeterReading: Equatable {
    var me: Double
    var remote: Double
    var elapsed: TimeInterval
    var highlights: Int
    var remoteSilent: Bool

    @MainActor init(_ meters: RecordingMeters) {
        self.init(me: Double(meters.me.meter()), remote: Double(meters.remote.meter()), elapsed: meters.elapsed,
                  highlights: meters.highlightCount, remoteSilent: meters.remoteSilentWhilePlaying)
    }

    init(me: Double, remote: Double, elapsed: TimeInterval, highlights: Int, remoteSilent: Bool) {
        self.me = me
        self.remote = remote
        self.elapsed = elapsed
        self.highlights = highlights
        self.remoteSilent = remoteSilent
    }
}

/// The menu bar window: what mm2t is doing now and the one thing to do about it, then what is
/// coming up and what was recorded last. Drawn in the app's own cards and buttons.
struct MenuBarContent: View {
    let app: AppController
    @Environment(\.dismiss) private var dismiss

    private var state: CaptureState { app.capture.state }
    private var needsOnboarding: Bool { app.needsOnboarding }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            CaptureCard(state: state, needsOnboarding: needsOnboarding, capture: app.capture, planner: app.mbotPlanner)
            if let job = app.queue.activeJob {
                ProcessingRow(title: title(job.id), detail: Copy.job(job.state)) { app.queue.cancel(job.id) }
                    .transition(.opacity)
            }
            if !app.recovered.isEmpty {
                RecoveredNotice(count: app.recovered.count) { go(.meetings) }
            }
            VStack(alignment: .leading, spacing: 0) {
                NextUp(model: app.dashboard)
                RecentMeetings(rows: recent, showAll: { go(.meetings) }) { go(.meetings, meeting: $0) }
            }
            footer
        }
        .padding(.horizontal, 15)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .frame(width: 332, alignment: .leading)
        .background(Palette.window)
        .foregroundStyle(Palette.text)
        .font(Typo.body)
        .tipLayer()
        .motion(Motion.reveal, value: app.queue.activeJob?.id)
        .task { await app.dashboard.reloadCalendar() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image("SidebarWordmark")
                .resizable().scaledToFit().frame(width: 70)
                .accessibilityLabel(Text(verbatim: "mm2t"))
            Spacer(minLength: 4)
            switch state {
            case .recording, .endingSoon:
                Circle().fill(Palette.danger).frame(width: 7, height: 7)
            case .paused:
                Icon("player-pause-filled", size: 13).foregroundStyle(Palette.orange)
            default: EmptyView()
            }
            Text(status).font(Typo.captionStrong)
                .foregroundStyle(state.isCapturing ? Palette.text : Palette.secondary)
                .lineLimit(1).contentTransition(.opacity)
        }
        .frame(minHeight: 24)
        .motion(Motion.reveal, value: status)
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Divider()
            HStack(spacing: 6) {
                MenuAction("Settings", icon: "settings") { go(.settings) }
                UpdatesButton()
                Spacer(minLength: 0)
                IconButton("Quit mm2t", icon: "power", tint: Palette.secondary) { NSApp.terminate(nil) }
            }
        }
    }

    private var status: String {
        switch state {
        case .idle:
            if app.queue.activeJob != nil { return String(localized: "Processing…") }
            return needsOnboarding ? String(localized: "Setup isn't finished") : String(localized: "Ready")
        case .prompting(let meeting): return String(localized: "\(app.capture.displayName(of: meeting)) detected")
        case .recording: return String(localized: "Recording in progress")
        case .paused: return String(localized: "Paused")
        case .endingSoon: return String(localized: "Meeting ended")
        case .failed: return String(localized: "Couldn't record")
        case .awaitingMicrophone, .starting, .stopping: return Copy.capture(state)
        }
    }

    private var recent: [MeetingRow] {
        Array(app.meetings.rows.sorted { $0.startedAt > $1.startedAt }.prefix(3))
    }

    private func title(_ id: MeetingID) -> String {
        app.meetings.rows.first { $0.id == id }?.title ?? ""
    }

    private func go(_ section: SidebarItem, meeting: MeetingID? = nil) {
        MainNavigation.shared.open(section, meeting: meeting)
        dismiss()
    }
}

/// The menu's main card, following the capture state.
private struct CaptureCard: View {
    let state: CaptureState
    let needsOnboarding: Bool
    let capture: CaptureController
    let planner: MbotPlanner

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch state {
            case .idle:
                if needsOnboarding {
                    WideButton("Continue Setup", icon: "settings") { MainNavigation.shared.openSetup() }
                } else {
                    WideButton("Start Recording", icon: "microphone") {
                        Task { await capture.startNow(title: String(localized: "Recording")) }
                    }
                }
            case .prompting(let meeting):
                HStack(spacing: 8) {
                    Icon("video", size: 18).foregroundStyle(Palette.orange)
                    Text(Copy.detectedCall(meeting, name: capture.displayName(of: meeting))).font(Typo.heading)
                }
                if meeting.client == .browser {
                    Text("The whole browser is recorded. Don't play other audio in it during the meeting.")
                        .font(Typo.caption).foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    WideButton("Record", icon: "microphone") { Task { await capture.startPrompted() } }
                    if let link = planner.promptLink(for: meeting) {
                        PillButton("Add Mbot") { MainNavigation.shared.inviteMbot(link, capture: capture) }
                    }
                    PillButton("Cancel") { capture.dismiss() }
                }
                if meeting.isUnlisted {
                    HStack(spacing: 8) {
                        PillButton("Always ask") { capture.alwaysPrompt() }
                        PillButton("Never ask") { capture.neverAsk() }
                    }
                }
            case .recording(let target): recording(target, paused: false)
            case .paused(let target): recording(target, paused: true)
            case .endingSoon(_, let deadline):
                HStack {
                    MenuCountdown(deadline: deadline)
                    RecordingMbot(capture: capture, size: 24)
                }
                HStack(spacing: 8) {
                    WideButton("Keep Recording", icon: "player-play-filled") { Task { await capture.keepRecording() } }
                    PillButton("Stop Now", icon: "player-stop") { Task { await capture.stop() } }
                }
            case .failed(let failure):
                HStack(alignment: .top, spacing: 8) {
                    Icon("alert-triangle", size: 16).foregroundStyle(Palette.danger)
                    Text(Copy.failure(failure)).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    if let pane = failure.settingsPane {
                        PillButton("Open System Settings", icon: "external-link", kind: .primary) { SetupModel.openSettings(pane) }
                    }
                    PillButton("OK") { capture.acknowledgeFailure() }
                }
            case .awaitingMicrophone, .starting, .stopping:
                HStack(spacing: 8) {
                    Spinner()
                    Text(Copy.capture(state)).foregroundStyle(Palette.secondary)
                }
            }
        }
        .motion(Motion.reveal, value: kind)
    }

    @ViewBuilder private func recording(_ target: RecordingTarget, paused: Bool) -> some View {
        let meters = MeterReading(capture.meters)
        HStack(spacing: 6) {
            Text(Duration.seconds(meters.elapsed), format: .time(pattern: .minuteSecond))
                .font(.system(size: Typo.adjusted(30), weight: .semibold, design: .rounded))
                .monospacedDigit().fixedSize()
            Spacer(minLength: 0)
            RecordingMbot(capture: capture, size: 24)
            Text(verbatim: target.name).font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(1)
        }
        HStack(spacing: 0) {
            TrackMeter(title: "Me", level: paused ? nil : meters.me)
            Divider().frame(height: 15)
            TrackMeter(title: "Others", level: paused ? nil : meters.remote)
        }
        if meters.remoteSilent, !paused {
            Button { SetupModel.openSettings(.systemAudio) } label: {
                HStack(spacing: 6) {
                    Icon("volume-off", size: 14)
                    Text("Not hearing the other side").font(Typo.captionStrong)
                }
                .foregroundStyle(Palette.orange)
            }
            .buttonStyle(Pressable())
        }
        HStack(spacing: 7) {
            MenuAction(paused ? "Resume" : "Pause", icon: paused ? "player-play-filled" : "player-pause-filled", kind: .control) {
                Task { if paused { await capture.resume() } else { await capture.pause() } }
            }
            .layoutPriority(1)
            MenuAction("Highlight", icon: meters.highlights > 0 ? "star-filled" : "star", kind: .control, count: meters.highlights) {
                Task { await capture.markHighlight() }
            }
            Spacer(minLength: 0)
            MenuAction("Finish", icon: "check", kind: .primary) { Task { await capture.stop() } }
                .layoutPriority(1)
        }
    }

    private var kind: String {
        switch state {
        case .idle: "idle"
        case .prompting: "prompt"
        case .recording, .paused: "recording"
        case .endingSoon: "ending"
        case .failed: "failed"
        case .awaitingMicrophone, .starting, .stopping: "working"
        }
    }
}

/// A full-width orange button for the card's one main action.
private struct WideButton: View {
    let title: LocalizedStringKey
    let icon: String
    let action: () -> Void
    @State private var hovering = false

    init(_ title: LocalizedStringKey, icon: String, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Icon(icon, size: 16)
                Text(title).font(Typo.bodyStrong)
            }
            .foregroundStyle(Color.black)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 38)
            .background(Palette.orange.opacity(hovering ? 0.88 : 1), in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        }
        .buttonStyle(Pressable())
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
    }
}

/// Keep the action available as an icon when enlarged text no longer fits.
private struct MenuAction: View {
    enum Kind { case link, control, primary }
    let title: LocalizedStringKey
    let icon: String
    let kind: Kind
    let count: Int
    let action: () -> Void
    @State private var hovering = false

    init(_ title: LocalizedStringKey, icon: String, kind: Kind = .link, count: Int = 0, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.kind = kind
        self.count = count
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Icon(icon, size: 15)
                        Text(title)
                    }
                    .fixedSize()
                    Icon(icon, size: 15)
                }
                if count > 0 { Text(verbatim: "\(count)").monospacedDigit().fixedSize() }
            }
            .font(Typo.captionStrong)
            .foregroundStyle(foreground)
            .padding(.horizontal, kind == .link ? 5 : 10)
            .frame(minWidth: 32, minHeight: 32)
            .background(background, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(Text(verbatim: count > 0 ? "\(count)" : ""))
    }

    private var foreground: Color {
        switch kind {
        case .link: hovering ? Palette.text : Palette.secondary
        case .control: count > 0 ? Palette.orange : Palette.text
        case .primary: .black
        }
    }

    private var background: Color {
        switch kind {
        case .link: hovering ? Palette.hover : .clear
        case .control: hovering ? Palette.selected : Palette.tonal
        case .primary: Palette.orange.opacity(hovering ? 0.88 : 1)
        }
    }
}

private struct TrackMeter: View {
    let title: LocalizedStringKey
    let level: Double?

    var body: some View {
        HStack(spacing: 14) {
            Text(title).font(Typo.captionStrong(size: 13)).foregroundStyle(Palette.secondary)
            Waveform(level: level, tint: Palette.text)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(level.map { Text($0, format: .percent.precision(.fractionLength(0))) } ?? Text("Paused"))
    }
}

/// The end-of-meeting countdown, as in the notch island.
private struct MenuCountdown: View {
    let deadline: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { context in
            let left = max(1, Int(deadline.timeIntervalSince(context.date).rounded(.up)))
            HStack(spacing: 10) {
                Text(verbatim: "\(left)")
                    .font(.system(size: Typo.adjusted(15), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText(countsDown: true))
                    .foregroundStyle(Palette.orange)
                    .frame(width: 30, height: 30)
                    .overlay(Circle().strokeBorder(Palette.orange, lineWidth: 2))
                Text("The meeting ended. Recording stops in \(left) seconds.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .motion(Motion.select, value: left)
        }
    }
}

private struct ProcessingRow: View {
    let title: String
    let detail: String
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Spinner()
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title.isEmpty ? "–" : title).font(Typo.bodyStrong).lineLimit(1)
                Text(verbatim: detail).font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            PillButton("Cancel", action: cancel)
        }
        .card()
    }
}

private struct RecoveredNotice: View {
    let count: Int
    let show: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Icon("alert-triangle", size: 16).foregroundStyle(Palette.orange)
            Text("Recovered ^[\(count) interrupted recording](inflect: true).").font(Typo.caption).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            PillButton("Show Meetings", action: show).fixedSize()
        }
        .card()
    }
}

/// A titled list in the menu, the way the dashboard labels its cards.
private struct MenuSection<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Typo.captionStrong).foregroundStyle(Palette.secondary).padding(.leading, 8)
            content
        }
    }
}

/// Today's next one or two meetings from the connected calendars, with their Join buttons.
private struct NextUp: View {
    let model: DashboardModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let events = upcoming(context.date)
            if !events.isEmpty {
                MenuSection(title: "Next Up") {
                    ForEach(events) { event in UpcomingRow(event: event, now: context.date) }
                }
                .padding(.bottom, 12)
            }
        }
    }

    private func upcoming(_ now: Date) -> [CalendarEvent] {
        guard model.hasConnectedCalendar else { return [] }
        return Array(model.events(on: now).filter { !$0.isAllDay && $0.end > now }.prefix(2))
    }
}

private struct UpcomingRow: View {
    let event: CalendarEvent
    let now: Date

    private var isLive: Bool { event.start <= now }
    /// Starting within ten minutes counts as live for the Join button, as on the dashboard.
    private var isSoon: Bool { event.start.timeIntervalSince(now) < 600 }

    var body: some View {
        HStack(spacing: 10) {
            Capsule().fill(isLive || isSoon ? Palette.orange : Palette.orange.opacity(0.35)).frame(width: 3, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: event.title.isEmpty ? "–" : event.title).font(Typo.bodyStrong).lineLimit(1)
                HStack(spacing: 4) {
                    Text(event.start, format: .dateTime.hour().minute())
                    Text(verbatim: "–")
                    Text(event.end, format: .dateTime.hour().minute())
                    if isLive { Text("· Now").foregroundStyle(Palette.orange) }
                }
                .font(Typo.caption).foregroundStyle(Palette.secondary).monospacedDigit()
            }
            Spacer(minLength: 6)
            if let link = event.link {
                PillButton("Join", icon: "video", kind: isLive || isSoon ? .primary : .ghost) { NSWorkspace.shared.open(link) }
                    .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}

/// The last few meetings; one opens in the main window.
private struct RecentMeetings: View {
    let rows: [MeetingRow]
    let showAll: () -> Void
    let open: (MeetingID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if !rows.isEmpty {
                    Text("Recent Meetings").font(Typo.captionStrong)
                    Spacer(minLength: 4)
                }
                Button(action: showAll) {
                    HStack(spacing: 2) {
                        Text("All Meetings").font(Typo.caption)
                        Icon("chevron-right", size: 13)
                    }
                    .frame(minHeight: 28).contentShape(Rectangle())
                }
                .buttonStyle(Pressable())
            }
            .foregroundStyle(Palette.secondary)
            ForEach(rows) { row in RecentRow(row: row) { open(row.id) } }
        }
    }
}

private struct RecentRow: View {
    let row: MeetingRow
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Text(verbatim: row.title.isEmpty ? "–" : row.title).font(Typo.captionStrong(size: 13)).lineLimit(1)
                Spacer(minLength: 6)
                Text(row.startedAt, format: .relative(presentation: .named))
                    .font(Typo.caption).foregroundStyle(Palette.secondary).lineLimit(1).fixedSize()
            }
            .padding(.horizontal, 6)
            .frame(minHeight: 33)
            .background(hovering ? Palette.hover : .clear, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .contentShape(Rectangle())
            .padding(.horizontal, -6)
        }
        .buttonStyle(Pressable())
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
    }
}

/// Check for updates with the same rules as the menu command: shown only when updates
/// are configured, and dimmed while a check cannot start.
private struct UpdatesButton: View {
    @State private var canCheck = false

    var body: some View {
        if Updates.isConfigured {
            let updates = Updates.shared
            if updates.version != nil {
                PendingUpdateButton()
            } else {
                MenuAction("Check for Updates…", icon: "refresh") { updates.performAction() }
                    .disabled(!canCheck)
                    .opacity(canCheck ? 1 : 0.4)
                    .onReceive(updates.controller.updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
            }
        }
    }
}

extension Copy {
    static func capture(_ state: CaptureState) -> String {
        switch state {
        case .awaitingMicrophone: String(localized: "Waiting for microphone permission")
        case .starting: String(localized: "Starting…")
        case .stopping: String(localized: "Saving…")
        case .failed(let failure): Self.failure(failure)
        default: ""
        }
    }
}
