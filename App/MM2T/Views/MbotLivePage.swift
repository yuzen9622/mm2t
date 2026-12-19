import AppKit
import MM2TApp
import MM2TCore
import SwiftUI

/// What Mbot has heard and read in one meeting, kept up to date while it is there.
@MainActor @Observable
final class MbotLiveFeed {
    let attendanceId: String
    private(set) var entries: [MbotAttendances.Entry] = []
    private(set) var loaded = false
    private var cursor = 0

    init(attendanceId: String) { self.attendanceId = attendanceId }

    /// Reads the new lines; false when the server could not be reached.
    @discardableResult
    func update(from model: MbotAttendances) async -> Bool {
        while true {
            guard let page = await model.entries(for: attendanceId, after: cursor) else { return false }
            loaded = true
            guard let last = page.last, last.seq > cursor else { return true }
            entries += page.filter { $0.seq > cursor && ["chat", "caption", "reply"].contains($0.kind) }
            cursor = last.seq
            if page.count < 1000 { return true }
        }
    }

    /// The meeting as plain lines, for the assistant to read.
    var transcript: String {
        entries.map { "\($0.sourceName): \($0.text)" }.joined(separator: "\n")
    }

    var started: Date? { entries.first?.date }

    /// What was said aloud, for the conversation column.
    var captions: [MbotAttendances.Entry] { entries.filter { $0.kind == "caption" } }

    private(set) var calls: [MbotAttendances.Interaction] = []

    func updateCalls(from model: MbotAttendances) async {
        if let record = await model.interactions(for: attendanceId) { calls = record.interactions }
    }

    /// The meeting's chat for the assistant thread: each typed line with the reply Mbot gave it, calls
    /// made aloud with theirs, and anything else Mbot posted on its own.
    func chatTurns(bot: String?) -> [LiveAssistant.MeetingTurn] {
        let bySource = Dictionary(calls.compactMap { call in call.sourceSeq.map { ($0, call) } }, uniquingKeysWith: { first, _ in first })
        let answered = Set(calls.compactMap { $0.reply?.text })
        var turns: [LiveAssistant.MeetingTurn] = []
        for entry in entries {
            let at = entry.date ?? .distantPast
            switch entry.kind {
            case "chat":
                turns.append(.init(key: "e\(entry.seq)", author: entry.sender, text: entry.text,
                                   reply: bySource[entry.seq]?.reply?.text, at: at))
            case "reply" where !answered.contains(entry.text):
                turns.append(.init(key: "e\(entry.seq)", author: bot ?? entry.sender, text: entry.text, reply: nil, at: at))
            default: break
            }
        }
        let chatSeqs = Set(entries.filter { $0.kind == "chat" }.map(\.seq))
        for call in calls where !(call.sourceSeq.map(chatSeqs.contains) ?? false) && call.source != "chat" {
            turns.append(.init(key: "i\(call.seq)", author: call.asker, text: call.question, reply: call.reply?.text,
                               at: call.date ?? .distantPast))
        }
        return turns
    }
}

/// A meeting Mbot is in, shown the way a recording is: the conversation as it happens, a private
/// assistant beside it, and pause or leave at the bottom.
struct MbotLivePage: View {
    let app: AppController
    let attendanceId: String
    let collapse: () -> Void
    @State private var model: MbotAttendances?
    @State private var feed: MbotLiveFeed
    @State private var chat: LiveAssistant?
    @State private var follow = AssistantFollowScroll()
    @State private var showsAssistant = false
    @State private var showsRecord = false
    @State private var approvals: [MbotAttendances.Approval] = []
    @Environment(\.headerLeadingInset) private var headerLeadingInset

    init(app: AppController, attendanceId: String, collapse: @escaping () -> Void) {
        self.app = app
        self.attendanceId = attendanceId
        self.collapse = collapse
        _feed = State(initialValue: MbotLiveFeed(attendanceId: attendanceId))
    }

    private var attendance: MbotAttendances.Attendance? { model?.items.first { $0.id == attendanceId } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .background(WindowTitleBar())
            GeometryReader { geometry in
                let compact = geometry.size.width < 660
                HStack(spacing: 16) {
                    VStack(spacing: 0) {
                        if compact, chat != nil {
                            HStack {
                                Spacer()
                                PillButton("AI Assistant", icon: "messages") { showsAssistant = true }
                                    .popover(isPresented: $showsAssistant) { assistant.padding(.bottom, 8).frame(width: 356, height: 470).padding(12) }
                            }
                            .padding(.horizontal, 16)
                        }
                        conversation
                        if let model, let attendance, attendance.live {
                            if let error = app.mbotPlanner.leaveErrors[attendanceId] ?? model.error {
                                Text(verbatim: error).font(Typo.caption).foregroundStyle(Palette.danger)
                            }
                            if let approval = approvals.first {
                                approvalView(approval, model: model)
                            }
                            MbotLiveBar(app: app, model: model, attendance: attendance, started: feed.started) {
                                Task {
                                    if await app.mbotPlanner.leave(attendanceId), MainNavigation.shared.mbotLive == attendanceId { collapse() }
                                }
                            }
                            .padding(.horizontal, 16).padding(.top, 10)
                        }
                    }
                    if !compact, chat != nil {
                        assistant
                            .frame(width: min(460, max(288, geometry.size.width * 0.38)))
                            .padding(.trailing, 16)
                    }
                }
                .padding(.bottom, compact ? 10 : 20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.window)
        .task {
            guard let model = app.makeMbotAttendances() else { return }
            self.model = model
            chat = app.makeMbotAssistant { [feed] in feed.transcript }
            for await _ in model.changes() {
                await model.refresh()
                if let attendance = model.items.first(where: { $0.id == attendanceId }), attendance.status != "scheduled" {
                    if attendance.status == "left", MainNavigation.shared.mbotLive == attendanceId {
                        collapse()
                        return
                    }
                    approvals = attendance.status == "in_call" ? await model.approvals(attendanceId) : []
                    await feed.update(from: model)
                    await feed.updateCalls(from: model)
                    chat?.showMeeting(feed.chatTurns(bot: attendance.botName))
                    if !attendance.live { return }
                }
            }
        }
    }

    private func approvalView(_ item: MbotAttendances.Approval, model: MbotAttendances) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Allow this meeting request once?").font(Typo.bodyStrong)
            Text("The speaker’s account is unknown. The response will appear in the meeting chat.")
                .font(Typo.caption).foregroundStyle(Palette.secondary)
            ScrollView {
                Text(verbatim: item.sender + " — " + item.question)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 76)
            HStack {
                Spacer()
                Button("Decline") { decide(item, model: model, allow: false) }
                Button("Allow once") { decide(item, model: model, allow: true) }
                    .buttonStyle(.borderedProminent)
            }.disabled(model.busy)
        }
        .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 16)
        .task(id: item.id) {
            let delay = max(0, item.expiration?.timeIntervalSinceNow ?? 0)
            try? await Task.sleep(for: .seconds(delay))
            if !Task.isCancelled { approvals.removeAll { $0.id == item.id } }
        }
    }

    private func decide(_ item: MbotAttendances.Approval, model: MbotAttendances, allow: Bool) {
        Task {
            if await model.decide(item, attendance: attendanceId, allow: allow) {
                approvals.removeAll { $0.id == item.id }
            } else {
                approvals = await model.approvals(attendanceId)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(verbatim: attendance.map { MbotMeetingsSection.title($0) } ?? "Mbot")
                .font(Typo.body).foregroundStyle(Palette.secondary).lineLimit(1)
            Icon("chevron-right", size: 12).foregroundStyle(Palette.muted)
            Text("Live").font(Typo.bodyStrong)
            Spacer(minLength: 4)
            if let model, let attendance {
                if attendance.live {
                    Dropdown(label: "Who answers", options: MbotResponder.allCases.map { DropdownOption(id: $0, title: $0.title) },
                             selection: Binding(get: { MbotResponder(rawValue: attendance.responder ?? "") ?? .agentThenMm2t },
                                                set: { option in Task { await model.setResponder(attendanceId, option.rawValue) } }))
                        .font(Typo.caption).fixedSize()
                }
                if let account = app.collabAccount, attendance.status == "in_call" || attendance.roomUrl != nil {
                    IconButton("Open Room", icon: "external-link") {
                        Task {
                            if let url = await model.workspaceURL(attendanceId, account: account) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    .disabled(model.busy)
                }
                IconButton("Interaction record", icon: "checklist") { showsRecord.toggle() }
                    .popover(isPresented: $showsRecord, arrowEdge: .bottom) {
                        ScrollView {
                            MbotInteractions(model: model, attendance: attendance, startsExpanded: true).padding(16)
                        }
                        .frame(width: 420, height: 460)
                    }
            }
            IconButton("Collapse", icon: "arrows-diagonal-minimize-2", action: collapse)
        }
        .padding(.horizontal, 16)
        .padding(.leading, headerLeadingInset + 8)
        .frame(height: 60)
        .zIndex(1)
    }

    @ViewBuilder private var conversation: some View {
        GeometryReader { geometry in
            if feed.captions.isEmpty {
                VStack(spacing: 10) {
                    Icon("messages", size: 28)
                    Text(waitingText)
                }
                .font(Typo.body)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .foregroundStyle(Palette.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FadingScrollView(ground: Palette.window) {
                    MbotBubbleList(entries: feed.captions, meeting: attendanceId, identities: app.mbotIdentities, width: geometry.size.width)
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .frame(minHeight: geometry.size.height, alignment: .topLeading)
                        .background(FollowScrollObserver(follow: $follow))
                }
                .overlay(alignment: .bottom) {
                    if !follow.follows {
                        PillButton("Jump to Live", icon: "chevron-right") { follow.sent() }
                            .padding(.bottom, 8)
                    }
                }
            }
        }
    }

    private var waitingText: LocalizedStringKey {
        switch attendance?.status {
        case "scheduled": "Scheduled"
        case "joining", nil: "Joining…"
        case "waiting_admission": "Waiting to be admitted"
        case "in_call": "Listening…"
        default: "No chat or captions yet."
        }
    }

    @ViewBuilder private var assistant: some View {
        if let chat, let model {
            VStack(spacing: 6) {
                LiveAssistantPanel(chat: chat, ask: { app.askMbotAssistant(chat, attendanceID: attendanceId, model: model) })
                if chat.isRunning, let step = chat.agentStep {
                    Text(step).font(.caption).foregroundStyle(.secondary)
                }
                if model.reopenBoardAttendance == attendanceId && !chat.isRunning {
                    Button("Reopen whiteboard") {
                        let saved = chat.draft
                        chat.draft = "開啟白板"
                        app.askMbotAssistant(chat, attendanceID: attendanceId, model: model)
                        chat.draft = saved
                    }
                }
            }
        }
    }
}

/// What was said aloud, as conversation bubbles, one speaker's lines joined. The
/// account owner's own lines sit on the right, as in a recording.
private struct MbotBubbleList: View {
    let entries: [MbotAttendances.Entry]
    let meeting: String
    let identities: MbotIdentities
    let width: CGFloat

    var body: some View {
        let photos = MbotAttendances.Entry.portraits(in: entries)
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                let profile = entry.isSharedAudio ? nil : identities.profile(meeting: meeting, speaker: entry.speakerId)
                let name = profile?.name ?? entry.sourceName
                let photo = entry.avatar ?? entry.speakerId.flatMap { photos[$0] }
                let above = index > 0 && entries[index - 1].groupingKey == entry.groupingKey
                let below = index + 1 < entries.count && entries[index + 1].groupingKey == entry.groupingKey
                // Keep the same LiveBubble alive so its mine animation sees the change.
                let mine = !entry.isSharedAudio && (entry.isOwner == true || profile?.appearance.isUser == true)
                LiveBubble(speaker: mine ? .me : .person(name), unidentified: false, speakerNumber: nil,
                           photo: entry.isSharedAudio || profile != nil ? nil : photo, sharedAudio: entry.isSharedAudio,
                           appearance: profile?.appearance, text: entry.displayText, translation: nil,
                           width: width, joinsAbove: above, joinsBelow: below)
                    .padding(.top, index == 0 ? 0 : (above ? 2 : 14))
            }
        }
    }
}

/// The bottom bar of an Mbot meeting, matching a recording's: how long Mbot has been there, pause and leave.
private struct MbotLiveBar: View {
    let app: AppController
    let model: MbotAttendances
    let attendance: MbotAttendances.Attendance
    let started: Date?
    let leave: () -> Void

    private var paused: Bool { attendance.capture == "paused" }
    private var inCall: Bool { attendance.status == "in_call" }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        HStack(spacing: 10) {
            MbotAvatar(status: MbotStatus(capture: app.capture), size: 28)
                .accessibilityLabel(paused ? "Paused" : "Recording")
            if let started, inCall {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(Duration.seconds(max(0, context.date.timeIntervalSince(started))), format: .time(pattern: .minuteSecond))
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 12)
            if attendance.reason == "announcement_pending" {
                Text("Chat notice failed · Not recording")
                PillButton("I notified everyone about recording and transcription") {
                    Task { await model.confirmNotice(attendance.attendanceId) }
                }
            }
            if app.mbotPlanner.leaving.contains(attendance.id) {
                ProgressView().controlSize(.small)
                Text("Leaving…")
            } else {
                if inCall {
                    PillButton(paused ? "Resume" : "Pause", icon: paused ? "player-play" : "player-pause") {
                        Task { await model.setCapture(attendance.attendanceId, paused: !paused) }
                    }.disabled(model.busy)
                }
                IconButton("Leave", icon: "logout", tint: Palette.danger, action: leave)
            }
        }
        .font(Typo.captionStrong).foregroundStyle(Palette.text)
        .padding(.leading, 14).padding(.trailing, 6)
        .frame(minHeight: 50)
        .modifier(PlaybackGlass(shape: shape))
    }
}

/// Opens an Mbot meeting's live page the moment Mbot is let in, from anywhere in the window.
struct MbotJoinWatcher: ViewModifier {
    let app: AppController

    func body(content: Content) -> some View {
        content.onChange(of: app.mbotPlanner.attending) { previous, current in
            let navigation = MainNavigation.shared
            guard let current else { navigation.mbotLive = nil; return }
            guard let previous else { return }
            let existing = Set(previous.filter { $0.status == "in_call" }.map(\.id))
            if let selected = navigation.mbotLive, previous.contains(where: { $0.id == selected }),
               !current.contains(where: { $0.id == selected }) {
                navigation.mbotLive = nil
            }
            if let entered = current.first(where: { $0.status == "in_call" && !existing.contains($0.id) && !app.mbotPlanner.leaving.contains($0.id) }) {
                navigation.mbotLive = entered.id
            }
        }
    }
}
