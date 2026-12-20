import MM2TApp
import MM2TCore
import SwiftUI
import UniformTypeIdentifiers

enum SidebarItem: Hashable, CaseIterable {
    case home
    case people
    case vocabulary
    case meetings
    case integrations
    case settings

    var icon: String {
        switch self {
        case .home: "home"
        case .meetings: "messages"
        case .people: "users"
        case .vocabulary: "book-2"
        case .integrations: "plug-connected"
        case .settings: "settings"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .home: "Home"
        case .meetings: "Unfiled"
        case .people: "People"
        case .vocabulary: "Vocabulary"
        case .integrations: "Mbot & MCP Connections"
        case .settings: "Settings"
        }
    }

    /// The places the sidebar lists; settings opens as a dialog from the sidebar's foot instead.
    static let destinations: [SidebarItem] = [.home, .people, .vocabulary]
}

/// Where the main window should go next, asked for from outside it, such as the menu bar.
@MainActor @Observable
final class MainNavigation {
    struct Request: Equatable {
        let section: SidebarItem
        var meeting: MeetingID?
        var utterance: UtteranceID?
        var playbackOffset: TimeInterval?
        var openTranscript = false
        var settingsSection: SettingsSection = .general
    }

    static let shared = MainNavigation()
    var request: Request?
    var mbotLink: URL?

    func inviteMbot(_ url: URL, capture: CaptureController) {
        capture.dismiss()
        mbotLink = url
        WindowOpener.open(WindowID.main)
    }

    /// Settings open as a dialog over the main window, on this section.
    var settingsOpen = false
    var searchOpen = false
    var assistantQuestion: String?
    var settingsSection = SettingsSection.general
    /// The live page covers the window's content while a recording runs; closing it returns to
    /// the page underneath.
    var liveOpen = false
    /// The meeting Mbot is in, shown live like a recording; nil shows the page underneath.
    var mbotLive: String? = {
        #if DEBUG
        UserDefaults.standard.string(forKey: "MM2TOpenMbotLive")
        #else
        nil
        #endif
    }()
    /// The sidebar is hidden and the content takes the whole window. Kept across launches.
    var sidebarCollapsed = UserDefaults.standard.bool(forKey: "MainSidebarCollapsed") {
        didSet { UserDefaults.standard.set(sidebarCollapsed, forKey: "MainSidebarCollapsed") }
    }

    /// Opens the main window on `section`, or on one meeting. `.settings` opens the settings dialog.
    func open(_ section: SidebarItem, meeting: MeetingID? = nil, utterance: UtteranceID? = nil,
              playbackOffset: TimeInterval? = nil, openTranscript: Bool = false, settingsSection: SettingsSection = .general) {
        request = Request(section: section, meeting: meeting, utterance: utterance, playbackOffset: playbackOffset, openTranscript: openTranscript, settingsSection: settingsSection)
        WindowOpener.open(WindowID.main)
    }

    var translationSetupRequest: MeetingID?

    func openTranslationSettings(for meeting: MeetingID) {
        translationSetupRequest = meeting
        open(.settings)
    }

    private(set) var collaborationRequest = 0

    func openCollaboration() {
        searchOpen = false
        settingsOpen = false
        collaborationRequest += 1
        openLive()
    }

    /// Opens the main window on the recording in progress.
    func openLive() {
        liveOpen = true
        WindowOpener.open(WindowID.main)
    }

    /// Asked for from anywhere: the main window shows setup again. `MainWindow` takes the request.
    var setupRequested = false

    func openSetup() {
        setupRequested = true
        WindowOpener.open(WindowID.main)
    }
}

/// The main window's content sits in one centered column that grows with the window up to a
/// reading width, instead of running edge to edge.
enum ContentColumn {
    static let share: CGFloat = 0.6
    /// The narrowest the column gets while there is room: what the window's minimum size leaves.
    static let minimum: CGFloat = 620
    static let maximum: CGFloat = 920

    static func width(window: CGFloat, available: CGFloat) -> CGFloat {
        min(available, max(minimum, min(maximum, window * share)))
    }
}

struct MainWindow: View {
    let app: AppController
    @State private var invitation: URL?
    @State private var awaitingSpeaker = false
    @State private var liveSidebarCollapsed = true
    @State private var choosingRecording = false
    @State private var importingRecording = false
    @State private var importError: String?
    @State private var foldersExpanded = true
    @State private var filingDrag = FilingDragState()
    @State private var addingFolder = false
    @State private var stoppingCloudFolder: MeetingFolders.Folder?
    @State private var rowCommand: MeetingRowCommand?
    @State private var editingFolder: MeetingFolders.Folder?
    @State private var expandedFolderIDs: Set<UUID?> = []
    @State private var assistant: AssistantModel
    @State private var section = SidebarItem.home
    @State private var meeting: MeetingID?
    @State private var utterance: UtteranceID?
    @State private var playbackOffset: TimeInterval?
    @State private var openTranscript = false
    @State private var todoKey: String?
    @State private var destinationID = UUID()
    @State private var personEditor: PersonRow?
    @State private var vocabularyEditor: VocabularyView.Editor?
    /// Whether the last section change went up the sidebar, so the title rolls the way the selection moved.
    @State private var movedUp = false
    @Namespace private var sidebarSpace
    @Environment(\.accessibilityReduceMotion) private var reduce
    /// Setup or the app, or the window on its way from one to the other.
    @State private var stage: WindowStage
    /// During a change of stage, whether the arriving side has started to show.
    @State private var arriving = false

    static let sidebarWidth: CGFloat = 264
    /// Where the traffic lights sit under the unified toolbar: their row's vertical center, and the
    /// first x clear of the zoom button.
    static let trafficLightsMidY: CGFloat = 26
    static let trafficLightsEnd: CGFloat = 84
    /// With the sidebar hidden, the expand and record buttons follow the traffic lights; page
    /// headers start clear of them.
    static let collapsedChromeEnd: CGFloat = trafficLightsEnd + 32 + 4 + 32 + 12
    static let setupSize = CGSize(width: 600, height: 580)
    static let appMinimum = CGSize(width: 820, height: 540)

    init(app: AppController) {
        self.app = app
        _assistant = State(initialValue: app.makeAssistant())
        _stage = State(initialValue: app.showsSetup ? .setup : .app)
    }

    var body: some View {
        let navigation = MainNavigation.shared
        ZStack {
            // While the frame changes, the ground shows alone: nothing of the app is drawn squashed.
            Palette.window
            if stage == .setup || (stage == .toSetup && arriving) {
                OnboardingView(app: app)
                    .transition(arrival)
            }
            if stage == .app || (stage == .toApp && arriving) {
                appContent
                    .task(id: app.queue.revision) { await app.meetings.reload() }
                    // Laid out at the app's size even while the window is still smaller, and clipped.
                    .frame(minWidth: Self.appMinimum.width, minHeight: Self.appMinimum.height)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                    .clipped()
                    .transition(arrival)
            }
        }
        .onChange(of: navigation.mbotLink, initial: true) {
            if let link = navigation.mbotLink {
                invitation = link
                navigation.mbotLink = nil
            }
        }
        .sheet(isPresented: Binding(get: { invitation != nil }, set: { if !$0 { invitation = nil } })) {
            if let invitation {
                MbotInvitation(app: app, link: invitation) { self.invitation = nil }.id(invitation)
            }
        }
        .modifier(AvatarCropLayer())
        .environment(app.collabAccount)
        .foregroundStyle(Palette.text)
        .font(Typo.body)
        .background(WindowChrome(close: windowClosed, shouldClose: shouldClose, layout: stage.layout, settled: settled))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            assistant.close()
        }
        // The window takes its limits from these: the setup width while setup shows, the app's
        // minimum after, and loose while the frame animates between them. Setup's height is only a
        // minimum: the window adds the title bar's inset to it, and a capped height would leave
        // that inset empty under the footer.
        .frame(minWidth: stage == .app ? Self.appMinimum.width : Self.setupSize.width,
               maxWidth: stage == .setup ? Self.setupSize.width : .infinity,
               minHeight: stage == .app ? Self.appMinimum.height : Self.setupSize.height,
               maxHeight: .infinity)
        .overlay { TextSizeIndicator().allowsHitTesting(false) }
        .overlay(alignment: .top) {
            if stage == .app { UpdateToast().padding(.top, 54) }
        }
        // The compact size includes the title bar. Apply its limits inside the full-window area.
        .ignoresSafeArea()
        .task(id: app.captionModelToPrepare, priority: .utility) { await app.prepareCaptionModel() }
        .onChange(of: app.showsSetup) { _, setup in travel(toSetup: setup) }
        .onChange(of: navigation.setupRequested, initial: true) {
            guard navigation.setupRequested else { return }
            navigation.setupRequested = false
            navigation.searchOpen = false
            navigation.settingsOpen = false
            app.openSetup()
        }
        .onAppear {
            app.meetings.meLabel = Copy.presentationLabels.me
            app.dashboard.meLabel = Copy.presentationLabels.me
        }
        .onChange(of: MainNavigation.shared.assistantQuestion, initial: true) {
            guard let question = MainNavigation.shared.assistantQuestion else { return }
            MainNavigation.shared.assistantQuestion = nil
            assistant.handoff(question)
            show(.meetings)
        }
        .onChange(of: app.capture.state) { _, state in
            if case .failed = state { navigation.liveOpen = false }
        }
        .onChange(of: app.capture.lastSavedMeeting) { _, id in
            if navigation.liveOpen, let id { show(.meetings, meeting: id) }
        }
        .onChange(of: MainNavigation.shared.request, initial: true) { _, request in
            guard let request else { return }
            show(request.section, meeting: request.meeting, utterance: request.utterance, playbackOffset: request.playbackOffset, openTranscript: request.openTranscript, settingsSection: request.settingsSection)
            MainNavigation.shared.request = nil
        }
    }

    /// The side arriving rises 6 pt as it fades in; the side leaving only fades. Reduce Motion: fades.
    private var arrival: AnyTransition {
        .asymmetric(insertion: reduce ? .opacity : .opacity.combined(with: .offset(y: 6)), removal: .opacity)
    }

    /// Setup fades out (0.15 s) as the frame starts to change; the other side fades in over the
    /// last 0.25 s of the frame's 0.45 s. Reduce Motion: the frame jumps and the two cross-fade.
    private func travel(toSetup: Bool) {
        let target: WindowStage = toSetup ? .toSetup : .toApp
        guard stage != (toSetup ? .setup : .app), stage != target else { return }
        arriving = false
        withAnimation(.easeOut(duration: 0.15)) { stage = target }
        let delay = reduce ? 0 : Motion.windowDuration - 0.25
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard stage == target else { return }
            withAnimation(.easeOut(duration: 0.25)) { arriving = true }
        }
    }

    /// The frame reached `layout`; the window takes that side's limits from here.
    private func settled(_ layout: WindowLayout) {
        switch (stage, layout) {
        case (.toApp, .app): stage = .app
        case (.toSetup, .compact): stage = .setup
        default: break
        }
    }

    private func windowClosed() {
        assistant.close()
    }

    /// The close button (and ⌘W) on setup opened again from the finished app leaves setup instead,
    /// growing back into the app; anywhere else it closes the window. Ignored while the frame moves.
    private func shouldClose() -> Bool {
        switch stage {
        case .toApp, .toSetup: return false
        case .setup where app.canCloseSetup:
            app.closeSetup()
            return false
        case .setup, .app: return true
        }
    }

    @ViewBuilder private var appContent: some View {
        let navigation = MainNavigation.shared
        let collapsed = showsLive ? liveSidebarCollapsed : navigation.sidebarCollapsed
        Group {
            HStack(spacing: 0) {
                if !collapsed {
                    sidebar.transition(.move(edge: .leading))
                }
                GeometryReader { proxy in
                    // A meeting's transcript and its side panels use the whole width.
                    let column = meeting == nil
                        ? ContentColumn.width(window: proxy.size.width + (collapsed ? 0 : Self.sidebarWidth), available: proxy.size.width)
                        : proxy.size.width
                    let columnStart = (proxy.size.width - column) / 2
                    let inset = collapsed ? max(0, Self.collapsedChromeEnd - columnStart - 24) : 0
                    Group {
                        if showsLive {
                            LivePage(app: app, collapse: { navigation.liveOpen = false })
                                .environment(\.headerLeadingInset, collapsed ? Self.trafficLightsEnd + 32 + 12 - 24 : 0)
                                .entrance(from: .bottom, distance: 12)
                        } else if let attendance = navigation.mbotLive {
                            MbotLivePage(app: app, attendanceId: attendance, collapse: { navigation.mbotLive = nil })
                                .id(attendance)
                                .environment(\.headerLeadingInset, collapsed ? Self.trafficLightsEnd + 32 + 12 - 24 : 0)
                                .entrance(from: .bottom, distance: 12)
                        } else {
                            content
                                .frame(width: column)
                                .frame(maxHeight: .infinity)
                                .overlay(alignment: .topLeading) { title(inset: inset) }
                                .environment(\.headerLeadingInset, inset)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .motion(Motion.page, value: showsLive)
                    .motion(Motion.page, value: navigation.mbotLive)
                }
                .background(alignment: .top) { WindowTitleBar().frame(height: 52) }
                .background(Palette.window)
                .clipped()
            }
            .motion(Motion.page, value: collapsed)
            .overlay(alignment: .topLeading) {
                if collapsed {
                    HStack(spacing: 4) {
                        IconButton("Show Sidebar", icon: "layout-sidebar-left-expand") { setSidebarCollapsed(false) }
                        if !showsLive {
                            CompactRecordButton(capture: app.capture, mbot: mbotRecording, mode: app.settings.settings.recordingMode,
                                                action: recordOrOpenLive)
                                .transition(.opacity)
                        }
                    }
                    .padding(.leading, Self.trafficLightsEnd)
                    .padding(.top, Self.trafficLightsMidY - 16)
                }
            }
            .coordinateSpace(name: "meeting-filing")
            .onPreferenceChange(FilingBounds.self) { filingDrag.bounds = $0 }
            .overlay(alignment: .topLeading) {
                if let item = filingDrag.item {
                    HStack(spacing: 6) { Icon("file-text", size: 14).foregroundStyle(Palette.orange); Text(verbatim: item.title).lineLimit(1).font(Typo.captionStrong) }
                        .padding(.horizontal, 10).frame(height: 28).background(Palette.panel, in: Capsule()).shadow(color: Palette.shadow, radius: 6, y: 2)
                        .fixedSize().offset(x: filingDrag.location.x + 8, y: filingDrag.location.y + 8).allowsHitTesting(false)
                }
            }
            .environment(filingDrag)
            .dropdownLayer()
            .tipLayer()
            .disabled(vocabularyEditor != nil || personEditor != nil)
            .accessibilityHidden(vocabularyEditor != nil || personEditor != nil)
            .overlay { vocabularyDialog }
            .overlay {
                if let person = personEditor {
                    ZStack {
                        Palette.backdrop.ignoresSafeArea().onTapGesture { }
                        PersonEditor(person: person, model: app.people) { personEditor = nil }
                            .id(person.id)
                            .shadow(color: Palette.shadow, radius: 24, y: 8)
                    }
                }
            }
            .sheet(item: $rowCommand) { command in
                MeetingCommandSheet(app: app, command: command) {
                    rowCommand = nil
                    if command.action == .sync || command.action == .stop {
                        let destination = app.folders.folder(of: command.row.id)
                        expandedFolderIDs.insert(destination)
                        if meeting == command.row.id { app.folders.selected = destination }
                    }
                    if meeting == command.row.id {
                        if command.action == .delete { show(.meetings) }
                        else if command.action == .rename { destinationID = UUID() }
                    }
                }
            }
            .sheet(isPresented: $addingFolder) {
                FolderNameDialog(save: { name in
                    if let id = app.folders.create(name) { selectFolder(id); addingFolder = false }
                }, dismiss: { addingFolder = false })
            }
            .sheet(item: $editingFolder) { folder in
                FolderNameDialog(folder: folder, validate: { app.folders.canRename(folder.id, to: $0) }, save: { name in
                    if app.folders.rename(folder.id, to: name) { editingFolder = nil }
                }, dismiss: { editingFolder = nil })
            }
            .confirmationDialog("Stop cloud sync?", isPresented: .init(
                get: { stoppingCloudFolder != nil }, set: { if !$0 { stoppingCloudFolder = nil } }),
                presenting: stoppingCloudFolder) { folder in
                Button("Stop Sync", role: .destructive) { app.setCloudFolder(folder.id, enabled: false) }
                    .disabled(!app.canDeleteCloudContent(in: folder.id))
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The cloud copies will be deleted. Meetings on this Mac and your other devices stay.")
            }
            .overlay { settings(isOpen: navigation.settingsOpen) }
        }
        .fileImporter(isPresented: $choosingRecording, allowedContentTypes: [.audio]) { result in
            Task {
                do {
                    let url = try result.get()
                    importingRecording = true
                    defer { importingRecording = false }
                    let id = try await app.importRecording(url)
                    show(.meetings, meeting: id)
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
                    return
                } catch {
                    importError = error.localizedDescription
                }
            }
        }
        .alert("Couldn’t import recording", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK") { importError = nil }
        } message: { Text(verbatim: importError ?? "") }
        .disabled(navigation.searchOpen)
        .accessibilityHidden(navigation.searchOpen)
        .modifier(MbotJoinWatcher(app: app))
        .overlay {
            SearchPaletteOverlay(app: app, isOpen: navigation.searchOpen) {
                navigation.searchOpen = false
            }
        }
    }

    private func setSidebarCollapsed(_ collapsed: Bool) {
        if showsLive { liveSidebarCollapsed = collapsed }
        else { MainNavigation.shared.sidebarCollapsed = collapsed }
    }

    private var mbotRecording: MbotAttendances.Attendance? {
        guard app.capture.state.target == nil else { return nil }
        return app.mbotPlanner.inCall(preferred: MainNavigation.shared.mbotLive)
    }

    private func recordOrOpenLive() {
        if app.capture.state.isCapturing {
            MainNavigation.shared.liveOpen = true
        } else if let mbotRecording {
            MainNavigation.shared.liveOpen = false
            MainNavigation.shared.mbotLive = mbotRecording.id
        } else if app.capture.state == .idle {
            MainNavigation.shared.liveOpen = true
            Task { await app.capture.startNow(title: String(localized: "Recording")) }
        }
    }

    private var showsLive: Bool {
        guard MainNavigation.shared.liveOpen else { return false }
        switch app.capture.state {
        case .starting, .recording, .paused, .endingSoon, .stopping: return true
        default: return false
        }
    }

    /// A flat column at the window's edge, set apart from the content by tone alone.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image("SidebarBrandIcon")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 30, height: 30)
                Image("SidebarWordmark")
                    .resizable()
                    .scaledToFit()
                    .frame(height: 16)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "mm2t"))
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .trailing) {
                IconButton("Hide Sidebar", icon: "layout-sidebar-left-collapse") { setSidebarCollapsed(true) }
            }
            .padding(.bottom, 18)

            RecordButton(capture: app.capture, mbot: mbotRecording, mode: Binding(
                get: { app.settings.settings.recordingMode },
                set: { app.settings.settings.recordingMode = $0 }), importing: importingRecording, upload: { choosingRecording = true }, action: recordOrOpenLive)
                .padding(.bottom, 18)

            VStack(alignment: .leading, spacing: 3) {
                ForEach(SidebarItem.destinations, id: \.self) { item in
                    SidebarRow(item: item, isSelected: section == item, space: sidebarSpace) { show(item) }
                }
            }
            // One highlight that travels to the selected row. Drawing it per row made the old one
            // fade out while the new one faded in, which read as a shadow passing rather than a move.
            .background {
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(section == .meetings ? .clear : Palette.selected)
                    .matchedGeometryEffect(id: section, in: sidebarSpace, isSource: false)
            }
            .motion(Motion.select, value: section)

            folderSection
            Spacer(minLength: 12)
            if let update = app.voiceprintUpdate {
                VoiceprintUpdateStatus(update: update, model: app.setup.models)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
            let updates = Updates.shared
            if updates.version != nil {
                Button { updates.performAction() } label: {
                    SidebarFooterLabel {
                        Icon("refresh", size: 18).foregroundStyle(Palette.secondary)
                    } content: {
                        Text(updates.title).lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
                .buttonStyle(Pressable())
                .disabled(updates.readyToInstall && !updates.canRestart)
            }
            Button { show(.integrations) } label: {
                SidebarFooterLabel(isSelected: section == .integrations) {
                    MbotAvatar(status: MbotStatus(app: app, assistant: assistant, awaitingSpeaker: awaitingSpeaker), size: 26)
                        .accessibilityHidden(true)
                } content: {
                    Text(SidebarItem.integrations.title).lineLimit(1).minimumScaleFactor(0.75)
                }
                .matchedGeometryEffect(id: SidebarItem.integrations, in: sidebarSpace, isSource: true)
            }
            .buttonStyle(Pressable())
            .accessibilityAddTraits(section == .integrations ? .isSelected : [])
            AccountMenuButton(app: app)
        }
        .padding(.horizontal, 20)
        .padding(.top, 48)
        .padding(.bottom, 20)
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(alignment: .top) { WindowTitleBar().frame(height: 48) }
        .background(Palette.sidebar)
    }

    /// Settings float over the window on a dimmed backdrop, inside the window rather than in a sheet
    /// of their own, so a click on the backdrop closes them and a language change redraws them.
    private func settings(isOpen: Bool) -> some View {
        GeometryReader { proxy in
            ZStack {
                if isOpen {
                    Color.black.opacity(0.28)
                        .contentShape(Rectangle())
                        .onTapGesture { MainNavigation.shared.settingsOpen = false }
                        .transition(.opacity)
                    SettingsDialog(app: app)
                        .frame(width: min(780, proxy.size.width - 48), height: min(580, proxy.size.height - 48))
                        .clipShape(RoundedRectangle(cornerRadius: Radius.dialog, style: .continuous))
                        .shadow(color: Palette.shadow, radius: 24, y: 8)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Lists open from settings rows are drawn here, outside the dialog's clip and scroll view.
        .dropdownLayer()
        .motion(Motion.reveal, value: isOpen)
        .onChange(of: isOpen) { if !isOpen { DropdownState.shared.open = nil } }
    }

    private var vocabularyDialog: some View {
        ZStack {
            if let editor = vocabularyEditor {
                Color.black.opacity(0.28)
                    .contentShape(Rectangle())
                    .onTapGesture { vocabularyEditor = nil }
                    .transition(.opacity)
                VocabularyEditor(store: app.settings, term: editor.term) { vocabularyEditor = nil }
                    .background(Palette.window)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.dialog, style: .continuous))
                    .shadow(color: Palette.shadow, radius: 24, y: 8)
                    .padding(24)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .motion(Motion.reveal, value: vocabularyEditor != nil)
    }

    private func selectFolder(_ id: UUID?, expand: Bool = true) {
        if expand { foldersExpanded = true; expandedFolderIDs.insert(id) }
        DropdownState.shared.open = nil
        assistant.isActive = false
        app.folders.selected = id
        show(.meetings)
    }

    private var folderSection: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Button { foldersExpanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Icon("chevron-right", size: 11).rotationEffect(.degrees(foldersExpanded ? 90 : 0))
                        Text("My Folders").font(Typo.captionStrong)
                    }.foregroundStyle(Palette.secondary).padding(.horizontal, 8).frame(height: 32).contentShape(Rectangle())
                }.buttonStyle(Pressable())
                Spacer()
                IconButton("New Folder", icon: "plus") { addingFolder = true }
            }
            if foldersExpanded {
                GeometryReader { viewport in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            folderBranch(nil)
                            ForEach(app.folders.folders) { folder in folderBranch(folder) }
                        }
                    }
                    .transformPreference(FilingBounds.self) { bounds in
                        let visible = viewport.frame(in: .named("meeting-filing"))
                        bounds = bounds.mapValues { $0.intersection(visible) }
                    }
                }.entrance(from: .top, distance: 6)
            }
            if let message = app.folders.errorMessage {
                Text(verbatim: message).font(Typo.caption).foregroundStyle(Palette.danger)
            }
        }.padding(.top, 12)
        .motion(Motion.reveal, value: foldersExpanded)
        .motion(Motion.reveal, value: expandedFolderIDs)
    }

    @ViewBuilder private func folderBranch(_ folder: MeetingFolders.Folder?) -> some View {
        let id = folder?.id
        let expanded = expandedFolderIDs.contains(id)
        let selected = section == .meetings && app.folders.selected == id
        let target = FilingTarget.folder(id)
        VStack(alignment: .leading, spacing: 2) {
            FolderSidebarRow(name: folder?.name ?? String(localized: "Unfiled"), icon: folder?.cloud == true ? "cloud" : "folder", expanded: expanded,
                selected: selected, accepting: filingDrag.hovered == target, received: filingDrag.received == target) {
                    if expanded && selected && meeting == nil { expandedFolderIDs.remove(id) }
                    else { expandedFolderIDs.insert(id) }
                    selectFolder(id, expand: false)
                }
                .rowMenu(folder.map(folderActions) ?? [])
            if expanded {
                VStack(spacing: 1) {
                    ForEach(app.meetings.rows.filter { app.folders.folder(of: $0.id) == id }) { row in
                        FolderSidebarRow(name: row.title, icon: "file-text", selected: meeting == row.id) {
                            app.folders.selected = id; show(.meetings, meeting: row.id)
                        }
                        .simultaneousGesture(filingDrag.gesture(for: row, folders: app.folders))
                        .rowMenu(meetingActions(row))
                    }
                }.padding(.leading, 20).entrance(from: .top, distance: 5)
            }
        }
        .background(expanded && filingDrag.hovered == target ? Palette.orangeSoft : .clear,
                    in: RoundedRectangle(cornerRadius: Radius.control))
        .filingTarget(target)
    }

    private func folderActions(_ folder: MeetingFolders.Folder) -> [RowMenuAction] {
        let writable = app.canDeleteCloudContent(in: folder.id)
        var actions = [RowMenuAction(title: String(localized: "Edit Folder"), icon: "pencil") { editingFolder = folder }]
        if folder.cloud {
            actions.append(.init(title: String(localized: "Stop Cloud Sync"), icon: "cloud", enabled: writable) { stoppingCloudFolder = folder })
        } else {
            actions.append(.init(title: String(localized: "Make Cloud Folder"), icon: "cloud", enabled: app.canMakeCloudFolder) {
                app.setCloudFolder(folder.id, enabled: true)
            })
        }
        actions.append(.init(title: String(localized: "Delete Folder"), icon: "trash", enabled: writable) {
            guard app.canDeleteCloudContent(in: folder.id) else { return }
            expandedFolderIDs.remove(folder.id)
            app.folders.delete(folder.id)
        })
        return actions
    }

    private func meetingActions(_ row: MeetingRow) -> [RowMenuAction] {
        let folder = app.folders.folder(of: row.id)
        let cloud = app.folders.folders.contains { $0.id == folder && $0.cloud }
        let writable = app.canDeleteCloudContent(in: folder)
        let idle = !app.queue.isBusy(row.id)
        func action(_ kind: MeetingRowCommand.Action, _ title: String, _ icon: String, _ enabled: Bool) -> RowMenuAction {
            RowMenuAction(title: title, icon: icon, enabled: enabled) { rowCommand = MeetingRowCommand(row: row, action: kind) }
        }
        return [
            cloud ? action(.stop, String(localized: "Stop Cloud Sync"), "cloud", writable)
                  : action(.sync, String(localized: "Cloud Sync"), "cloud", row.status == .completed && app.canMakeCloudFolder),
            action(.rename, String(localized: "Rename Meeting"), "pencil", idle),
            action(.share, String(localized: "Share Record"), "upload", row.status == .completed),
            action(.delete, String(localized: "Delete Record"), "trash", idle && writable)
        ]
    }

    private func show(_ item: SidebarItem, meeting: MeetingID? = nil, utterance: UtteranceID? = nil, todoKey: String? = nil,
                      playbackOffset: TimeInterval? = nil, openTranscript: Bool = false, settingsSection: SettingsSection = .general) {
        if item == .settings {
            MainNavigation.shared.settingsSection = settingsSection
            MainNavigation.shared.settingsOpen = true
            return
        }
        MainNavigation.shared.liveOpen = false
        MainNavigation.shared.mbotLive = nil
        if meeting != nil {
            MainNavigation.shared.settingsOpen = false
            vocabularyEditor = nil
            personEditor = nil
        }
        let order = SidebarItem.allCases
        movedUp = order.firstIndex(of: item)! < order.firstIndex(of: section)!
        awaitingSpeaker = false
        section = item
        self.meeting = meeting
        self.utterance = utterance
        self.playbackOffset = playbackOffset
        self.openTranscript = openTranscript
        self.todoKey = todoKey
        destinationID = UUID()
    }

    /// The section's name stays in place and its characters roll to the next name, the way a
    /// changing number does; only the panel under it fades. A meeting's own header replaces it.
    @ViewBuilder private func title(inset: CGFloat) -> some View {
        if section == .meetings && meeting == nil {
            Dropdown<UUID?>(label: "Folders", options: [DropdownOption(id: nil, title: String(localized: "Unfiled"))] + app.folders.folders.map { DropdownOption(id: $0.id, title: $0.name) }, selection: Binding(get: { app.folders.selected }, set: { selectFolder($0) }))
                .padding(.leading, 24 + inset).frame(height: 60)
        } else { sectionTitle(inset: inset) }
    }

    private func sectionTitle(inset: CGFloat) -> some View {
        Text(section.title)
            .font(Typo.title)
            .lineLimit(1)
            .contentTransition(.numericText(countsDown: movedUp))
            .motion(Motion.page, value: section)
            .opacity(meeting == nil ? 1 : 0)
            .motion(Motion.page, value: meeting)
            .padding(.leading, inset)
            .padding(.horizontal, 24)
            .frame(height: 60)
            .allowsHitTesting(false)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var content: some View {
        ZStack {
            switch section {
            case .integrations:
                MbotConnectionsPage(app: app, assistant: assistant)
                    .id(app.collabAccount?.user?.id)
                    .transition(.opacity)
            case .home, .settings:
                HomeView(app: app, open: { show(.meetings, meeting: $0, todoKey: $1) }).transition(.opacity)
            case .meetings:
                if let meeting {
                    MeetingDetailView(app: app, id: meeting, utterance: utterance, todoKey: todoKey, playbackOffset: playbackOffset, openTranscript: openTranscript, back: { awaitingSpeaker = false; self.meeting = nil })
                        .onPreferenceChange(SpeakerReviewPending.self) { awaitingSpeaker = $0 }
                        .id(destinationID)
                        .entrance(from: .trailing, distance: 28)
                } else {
                    MeetingListView(app: app, assistant: assistant, actions: meetingActions, open: { show(.meetings, meeting: $0) })
                        .transition(.opacity)
                }
            case .people:
                VoiceprintsView(model: app.people, editing: $personEditor).transition(.opacity)
            case .vocabulary:
                VocabularyView(store: app.settings, editor: $vocabularyEditor).transition(.opacity)
            }
        }
        .motion(Motion.page, value: section)
        .motion(Motion.page, value: meeting)
    }
}

/// Keep the update, integrations and account actions on the same icon and text columns.
struct SidebarFooterLabel<Leading: View, Content: View>: View {
    var isSelected = false
    @ViewBuilder let leading: Leading
    @ViewBuilder let content: Content
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            leading.frame(width: 28)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(Typo.bodyStrong)
        .foregroundStyle(Palette.text)
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(hovering && enabled && !isSelected ? Palette.hover : .clear,
                    in: RoundedRectangle(cornerRadius: Radius.control))
        .opacity(enabled ? 1 : 0.4)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
    }
}

struct SidebarRow: View {
    let item: SidebarItem
    let isSelected: Bool
    let space: Namespace.ID
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Icon(item.icon, size: 16)
                    .foregroundStyle(isSelected ? Palette.orange : Palette.secondary)
                Text(item.title)
                    .font(isSelected ? Typo.bodyStrong : Typo.body)
                    .foregroundStyle(isSelected ? Palette.text : Palette.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background {
                if hovering, !isSelected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Palette.hover)
                }
            }
            .matchedGeometryEffect(id: item, in: space, isSource: true)
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
        .onHover { hovering = $0 }
        .motion(Motion.touch, value: hovering)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// What the main window shows: setup in a compact window, or the app, or the frame on its way
/// from one to the other.
enum WindowStage: Equatable {
    case setup
    case toApp
    case app
    case toSetup

    var layout: WindowLayout {
        switch self {
        case .setup, .toSetup: .compact
        case .app, .toApp: .app
        }
    }
}

/// The main window's frame: compact and centred for setup, or the app's own frame.
enum WindowLayout: Equatable {
    case compact
    case app
}

/// Only the empty part of a header receives these clicks. Controls above it keep their own actions.
struct WindowTitleBar: NSViewRepresentable {
    func makeNSView(context: Context) -> DragArea { DragArea() }
    func updateNSView(_ view: DragArea, context: Context) {}

    final class DragArea: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            if event.clickCount == 2 {
                window.performZoom(nil)
            } else {
                window.performDrag(with: event)
            }
        }
    }
}

/// Lets the content run under the title bar so the sidebar reaches the top, makes the empty
/// background drag the window, and sizes the window for setup or the app.
struct WindowChrome: NSViewRepresentable {
    let close: () -> Void
    /// Asked before the window closes; false keeps it open.
    let shouldClose: () -> Bool
    let layout: WindowLayout
    /// Called once the frame has reached a new layout.
    let settled: (WindowLayout) -> Void

    func makeNSView(context: Context) -> WindowHost {
        let view = WindowHost()
        view.close = close
        view.shouldClose = shouldClose
        view.settled = settled
        view.animates = !context.environment.accessibilityReduceMotion
        view.request(layout)
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = true
            // An empty unified toolbar makes AppKit set the traffic lights lower and further in, so
            // they sit inside the floating sidebar instead of on its edge, and keeps them there on resize.
            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "main")
                toolbar.showsBaselineSeparator = false
                window.toolbar = toolbar
            }
            window.toolbarStyle = .unified
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = NSColor(Palette.window)
        }
        return view
    }

    func updateNSView(_ view: WindowHost, context: Context) {
        view.close = close
        view.shouldClose = shouldClose
        view.settled = settled
        view.animates = !context.environment.accessibilityReduceMotion
        view.request(layout)
    }

    final class WindowHost: NSView {
        var close: () -> Void = {}
        var shouldClose: () -> Bool = { true }
        var settled: (WindowLayout) -> Void = { _ in }
        var animates = true
        private var wanted = WindowLayout.app
        private var applied: WindowLayout?
        private var resizing = false

        /// The app's frame is kept here, never through AppKit's frame autosave, so the compact
        /// setup frame can never be saved as the app's.
        private static let frameKey = "MainWindowFrame"

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            WindowOpener.mainWindow = window
            window.setFrameAutosaveName("")
            interceptClose(window)
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(windowClosed), name: NSWindow.willCloseNotification, object: window)
            center.addObserver(self, selector: #selector(frameChanged), name: NSWindow.didEndLiveResizeNotification, object: window)
            center.addObserver(self, selector: #selector(frameChanged), name: NSWindow.didMoveNotification, object: window)
            // Before the window first shows: a launch into setup opens compact, with no app-sized frame first.
            applied = nil
            apply()
        }

        @objc private func windowClosed() {
            saveAppFrame()
            close()
        }

        @objc private func frameChanged() { saveAppFrame() }

        func request(_ layout: WindowLayout) {
            wanted = layout
            if let window { interceptClose(window) }
            apply()
        }

        private var interceptor: CloseInterceptor?

        /// Puts `CloseInterceptor` in front of the window's delegate, which SwiftUI owns, once,
        /// and again should SwiftUI replace its delegate.
        private func interceptClose(_ window: NSWindow) {
            guard !(window.delegate is CloseInterceptor) else { return }
            let interceptor = CloseInterceptor(original: window.delegate) { [weak self] in self?.shouldClose() ?? true }
            self.interceptor = interceptor
            window.delegate = interceptor
        }

        private func apply() {
            guard let window, applied != wanted else { return }
            saveAppFrame()
            let first = applied == nil
            applied = wanted
            let layout = wanted
            switch layout {
            case .compact:
                move(window, to: compactFrame(window), animated: !first)
            case .app:
                if first {
                    // A window opened on the app keeps the frame it was given, or the one saved.
                    if let saved = savedAppFrame() { window.setFrame(saved, display: true) }
                    saveAppFrame()
                    DispatchQueue.main.async { self.settled(layout) }
                } else {
                    move(window, to: savedAppFrame() ?? defaultAppFrame(window), animated: true)
                }
            }
        }

        private func move(_ window: NSWindow, to frame: NSRect, animated: Bool) {
            let layout = wanted
            guard animated, animates else {
                window.setFrame(frame, display: true)
                DispatchQueue.main.async { self.settled(layout) }
                return
            }
            resizing = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Motion.windowDuration
                context.timingFunction = Motion.windowCurve
                context.allowsImplicitAnimation = true
                window.animator().setFrame(frame, display: true)
            } completionHandler: {
                MainActor.assumeIsolated {
                    self.resizing = false
                    self.settled(layout)
                }
            }
        }

        private func saveAppFrame() {
            guard let window, applied == .app, !resizing, window.isVisible, !window.styleMask.contains(.fullScreen) else { return }
            UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: Self.frameKey)
        }

        /// The saved frame, if it still lands on a screen and fits the app.
        private func savedAppFrame() -> NSRect? {
            guard let text = UserDefaults.standard.string(forKey: Self.frameKey) else { return nil }
            let frame = NSRectFromString(text)
            guard frame.width >= MainWindow.appMinimum.width, frame.height >= MainWindow.appMinimum.height,
                  NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) else { return nil }
            return frame
        }

        private func compactFrame(_ window: NSWindow) -> NSRect {
            centred(window, size: MainWindow.setupSize)
        }

        private func defaultAppFrame(_ window: NSWindow) -> NSRect {
            centred(window, size: CGSize(width: 980, height: 680))
        }

        /// A frame of `size`, centred on the window's screen. The content runs under the hidden
        /// title bar, so the frame and the content are the same size.
        private func centred(_ window: NSWindow, size: CGSize) -> NSRect {
            let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            return NSRect(x: (screen.midX - size.width / 2).rounded(), y: (screen.midY - size.height / 2).rounded(),
                          width: size.width, height: size.height)
        }
    }
}

/// Answers `windowShouldClose` first and hands every other delegate message to the delegate it
/// replaced (SwiftUI's), untouched: `responds(to:)` and `forwardingTarget(for:)` pass them on.
final class CloseInterceptor: NSObject, NSWindowDelegate {
    /// Held strongly: the window only holds its delegate weakly.
    private let original: (any NSWindowDelegate)?
    private let allow: () -> Bool

    init(original: (any NSWindowDelegate)?, allow: @escaping () -> Bool) {
        self.original = original
        self.allow = allow
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard allow() else { return false }
        return original?.windowShouldClose?(sender) ?? true
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        let options = original?.window?(window, willUseFullScreenPresentationOptions: proposedOptions) ?? proposedOptions
        // The empty toolbar positions the traffic lights in windowed mode. In full screen
        // it would cover our edge-to-edge header unless it retracts with the menu bar.
        return options.union(.autoHideToolbar)
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }
}

/// The row at the top of every screen: its name on the left, its controls on the right. A section's
/// screen passes no title, because `MainWindow` draws the section's name in that spot.
struct ScreenHeader<Trailing: View>: View {
    var title: Text?
    var back: (() -> Void)?
    @ViewBuilder let trailing: Trailing
    @Environment(\.headerLeadingInset) private var leadingInset

    var body: some View {
        HStack(spacing: 10) {
            if let back {
                IconButton("Back", icon: "chevron-left", action: back)
            }
            if let title { title.font(Typo.title).lineLimit(1) }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.leading, leadingInset)
        .padding(.horizontal, 24)
        .frame(height: 60)
        .background(WindowTitleBar())
        // On macOS 26 a scroll view below stretches up under the header; drawn above it, the
        // header gets its own view and keeps its clicks.
        .zIndex(1)
    }
}

/// What a screen shows when it has nothing yet.
struct EmptyState: View {
    let icon: String
    let title: LocalizedStringKey

    var body: some View {
        VStack(spacing: 10) {
            Icon(icon, size: 30).foregroundStyle(Palette.muted)
            Text(title).foregroundStyle(Palette.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension RecordingMode {
    var icon: String {
        switch self {
        case .online: "video"
        case .inPerson: "users"
        case .systemOnly: "wave-sine"
        }
    }

    var title: String {
        switch self {
        case .online: String(localized: "Online meeting")
        case .inPerson: String(localized: "In-person meeting")
        case .systemOnly: String(localized: "System recording")
        }
    }
}

private extension MbotAttendances.Attendance {
    var recordingLabel: LocalizedStringKey { capture == "paused" ? "Paused" : "Recording in progress" }
}

/// Starts a recording or opens the current live page.
private struct RecordButton: View {
    private enum Choice: Hashable {
        case record(RecordingMode)
        case upload
    }

    let capture: CaptureController
    let mbot: MbotAttendances.Attendance?
    @Binding var mode: RecordingMode
    let importing: Bool
    let upload: () -> Void
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let idle = capture.state == .idle && mbot == nil
        HStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 8) {
                    if idle {
                        Icon(mode.icon, size: 16)
                    } else {
                        Circle().fill(.white).frame(width: 7, height: 7)
                    }
                    Text(mbot?.recordingLabel ?? (idle ? "Start Recording" : "Recording")).font(Typo.bodyStrong)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(SegmentPress(hovering: hovering && idle))
            .disabled(!idle && mbot == nil && !capture.state.isCapturing)
            .onHover { hovering = $0 }
            .motion(Motion.touch, value: hovering)

            if idle {
                Rectangle().fill(.white.opacity(0.28))
                    .frame(width: 1)
                    .padding(.vertical, 9)
                    .accessibilityHidden(true)
                Dropdown(label: "Recording options", options: [
                    DropdownOption(id: Choice.record(.online), title: RecordingMode.online.title),
                    DropdownOption(id: .record(.inPerson), title: RecordingMode.inPerson.title),
                    DropdownOption(id: .record(.systemOnly), title: RecordingMode.systemOnly.title),
                    DropdownOption(id: .upload, title: importing ? String(localized: "Importing recording…") : String(localized: "Upload recording"), enabled: !importing),
                ], selection: Binding(get: { .record(mode) }, set: { choice in
                    switch choice {
                    case .record(let next): mode = next
                    case .upload: upload()
                    }
                }), trigger: .recordingChevron)
            }
        }
        .frame(height: 38)
        .background(Palette.orange, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }
}

/// After an update to the voiceprint model: fetching it, then rebuilding voices meeting by meeting.
private struct VoiceprintUpdateStatus: View {
    let update: VoiceprintUpdate
    let model: ModelDownloadState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch update {
            case .fetchingModel:
                Text("Downloading voiceprint model").font(Typo.caption).foregroundStyle(Palette.secondary)
                if case .downloading(let fraction, let rate) = model {
                    DownloadRateLabel(rate: rate)
                    ProgressLine(fraction: fraction)
                } else { ProgressView().progressViewStyle(.linear).controlSize(.small) }
            case .rebuilding(let done, let total):
                Text("Updating voiceprints \(done)/\(total)").font(Typo.caption).foregroundStyle(Palette.secondary)
                    .monospacedDigit()
                ProgressLine(fraction: total == 0 ? 0 : Double(done) / Double(total))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension EnvironmentValues {
    /// Extra room before a page header's first item, so it clears the window controls drawn over
    /// the content while the sidebar is hidden.
    @Entry var headerLeadingInset: CGFloat = 0
}

/// The record button reduced to an icon, for the window's top row while the sidebar is hidden.
private struct CompactRecordButton: View {
    let capture: CaptureController
    let mbot: MbotAttendances.Attendance?
    let mode: RecordingMode
    let action: () -> Void

    var body: some View {
        let recording = capture.state.isCapturing || mbot != nil
        IconButton(mbot?.recordingLabel ?? (recording ? "Recording" : "Start Recording (\(mode.title))"), icon: mode.icon,
                   isOn: recording, tint: Palette.orange, action: action)
        .disabled(capture.state != .idle && !recording)
    }
}

/// Offsets are additive, so the percentage describes the standard body text.
private struct TextSizeIndicator: View {
    @Environment(\.locale) private var locale
    @State private var visible = false

    var body: some View {
        let size = Typo.bodySize
        let ratio = Double(size / Typo.defaultBodySize)
        let percentage = ratio.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        let label = String(localized: "Body Text Size", locale: locale)
        ZStack {
            if visible {
                VStack(spacing: 4) {
                    Text(verbatim: label)
                        .font(.system(size: 15, weight: .medium, design: .rounded))
                    Text(verbatim: percentage)
                        .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
                }
                .foregroundStyle(Palette.text)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .background(.thickMaterial, in: RoundedRectangle(cornerRadius: Radius.dialog))
                .shadow(color: Palette.shadow, radius: 14, y: 4)
                .accessibilityElement(children: .combine)
                .transition(.opacity)
                .task(id: size) {
                    do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                    visible = false
                }
            }
        }
        .motion(.easeOut(duration: 0.16), value: visible)
        .onChange(of: size) {
            visible = true
            AccessibilityNotification.Announcement("\(label) \(percentage)").post()
        }
    }
}
