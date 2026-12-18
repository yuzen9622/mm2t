import AppKit
import MM2TApp
import MM2TCore
import MM2TLocal
import MM2TProviders
import MM2TSystem
import Observation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app: AppController?
    let startupError: String?
    private var floating: FloatingPanelController?
    private var captionBar: CaptionBarController?

    override init() {
        do {
            let signedIn = String(localized: "mm2t is connected. You can close this tab and go back to the app.")
            var defaults = UserDefaults.standard
            var recorder: any Recorder = LiveRecorder()
            var machine = MachineProfile.current
            var credentials: any CredentialStoring = Self.credentials
            var includesSummaries = true
            var fixture = false
            var calendars: [any CalendarSource]?
            #if DEBUG
            if let isolated = try AssistantScenarioRunner.fixtureDefaults() { defaults = isolated; fixture = true }
            if fixture {
                calendars = []
                if UserDefaults.standard.bool(forKey: "MM2TFixtureNoKeychain") { credentials = ReplayCredentials() }
                if UserDefaults.standard.bool(forKey: "MM2TFixtureCalendars") { calendars = nil }
                if UserDefaults.standard.bool(forKey: "MM2TReplayCalendar") { calendars = [ReplayCalendar()] }
            }
            if fixture && UserDefaults.standard.bool(forKey: "MM2TFixtureIntel") {
                machine = MachineProfile(isAppleSilicon: false, memoryBytes: machine.memoryBytes)
            }
            if fixture, let root = AssistantScenarioRunner.fixtureRoot, UserDefaults.standard.bool(forKey: "MM2TReplayAudio") {
                recorder = MeetingAudioReplay(root: root)
                includesSummaries = !UserDefaults.standard.bool(forKey: "MM2TReplayStopAfterDiarize")
                let login = root.appending(path: "replay-login.json")
                if let data = try? String(contentsOf: login, encoding: .utf8) {
                    credentials = ReplayCredentials(login: Secret(data))
                }
                var settings = SettingsStore(defaults: defaults).settings
                settings.localCaptionModel = UserDefaults.standard.string(forKey: "MM2TReplayCaptionModel")
                    .flatMap(LocalSpeechModel.init(rawValue:)) ?? .nemotron
                if let model = UserDefaults.standard.string(forKey: "MM2TReplayTranscriptionModel").flatMap(LocalSpeechModel.init(rawValue:)) {
                    settings.transcriptionService = .local
                    settings.localSpeechModel = model
                    settings.captionService = .local
                }
                if let service = UserDefaults.standard.string(forKey: "MM2TReplayTranscriptionModel").flatMap(TranscriptionService.init(rawValue:)),
                   service == .qwenASR || service == .cohere || service == .mm2t {
                    settings.transcriptionService = service
                    settings.captionService = .local
                }
                settings.liveCaptions = !UserDefaults.standard.bool(forKey: "MM2TReplaySkipCaptions")
                settings.captionTranslation = .off
                SettingsStore(defaults: defaults).settings = settings
            }
            #endif
            app = try AppController.live(defaults: defaults, credentials: credentials, signedInPage: signedIn,
                                         calendars: calendars, recordingTitle: String(localized: "Recording"),
                                         recorder: recorder, permissions: LivePermissions(), shareWidget: !fixture, machine: machine, includesSummaries: includesSummaries)
            #if DEBUG
            if fixture && UserDefaults.standard.bool(forKey: "MM2TFixtureNoKeychain") { app?.settings.settings.hidesFromScreenCapture = false }
            #endif
            startupError = nil
        } catch {
            app = nil
            startupError = String(describing: error)
        }
        super.init()
    }

    /// Different debug signatures use a separate service to avoid repeated login keychain prompts.
    private static var credentials: KeychainCredentialStore {
        #if DEBUG
        return KeychainCredentialStore(service: KeychainCredentialStore.defaultService + ".debug")
        #else
        return KeychainCredentialStore()
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        WindowSharing.install(settings: app?.settings)
        guard let app else { return }
        #if DEBUG
        if AssistantScenarioRunner.requested {
            Task { await AssistantScenarioRunner.run(app) }
            return
        }
        #endif
        floating = FloatingPanelController(app: app)
        captionBar = CaptionBarController(app: app)
        if app.collabAccount != nil {
            observeChanges { [weak app] in
                let collaboration = app?.capture.collaboration
                collaboration?.onRoomCreated = MainNavigation.shared.openCollaboration
                CollabHostPage.shared.prepare(for: collaboration?.room?.hostUrl, retaining: collaboration?.retainedHostURL)
            }
        }
        var fixture = false
        #if DEBUG
        fixture = AssistantScenarioRunner.fixtureRoot != nil
        #endif
        if !fixture { Updates.start() }
        app.meetings.meLabel = Copy.presentationLabels.me
        var watchMeetings = !fixture
        #if DEBUG
        if fixture { watchMeetings = UserDefaults.standard.bool(forKey: "MM2TFixtureDetectMeetings") }
        #endif
        Task { await app.launch(watchMeetings: watchMeetings, registerHotkeys: !fixture) }
        #if DEBUG
        if ReplayBenchmarkRunner.output != nil { Task { await ReplayBenchmarkRunner.run(app) } }
        // Replay meeting links in the isolated app even when Launch Services points at a release build.
        if fixture, let raw = UserDefaults.standard.string(forKey: "MM2TReplayMeetingURL"),
           let url = URL(string: raw), url.scheme == "mm2t", url.host == "meeting" || MbotPlanner.meetLink(url) != nil {
            application(NSApp, open: [url])
        }
        #endif
        // Opening the app shows its window; without this a launch leaves only the menu bar icon.
        // While setup is unfinished the window shows setup and nothing else.
        WindowOpener.open(WindowID.main)
    }

    /// Opening the app again while it runs (Finder, Dock, `open`) brings the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { WindowOpener.open(WindowID.main) }
        return true
    }

    /// A desktop widget's Join click arrives as an `mm2t:` link naming an event; the app opens that
    /// event's call. Recording is left to the usual prompt once the call is live.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let meeting = MbotPlanner.meetLink(url) {
                MainNavigation.shared.mbotLink = meeting
                WindowOpener.open(WindowID.main)
            } else if url.scheme == "mm2t", url.host == "meeting", url.pathComponents.count == 2,
               let uuid = UUID(uuidString: url.lastPathComponent), let app {
                let id = MeetingID(uuid)
                Task {
                    guard let meeting = try? await app.library.meeting(id) else { return }
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    let source = query.first { $0.name == "utterance" }?.value.flatMap { meeting.utterance(UtteranceID($0)) }
                    // Live caption IDs are replaced when the final transcript is segmented.
                    let offset = query.first { $0.name == "seconds" }?.value.flatMap(Double.init)
                    let fallback = offset.flatMap { $0.isFinite && $0 >= 0 && $0 < meeting.metadata.duration ? $0 : nil }
                    MainNavigation.shared.open(.meetings, meeting: id, utterance: source?.id,
                                               playbackOffset: source == nil ? fallback : nil, openTranscript: true)
                }
            } else {
                app?.widget?.open(url)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let app, let closing = app.collabAccount?.prepareToQuit(closing: app.capture.collaboration) else { return .terminateNow }
        Task {
            await closing.value
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        app?.setup.refresh()
    }
}

/// Calls `apply` now and again whenever an observable property it read changes.
@MainActor
func observeChanges(_ apply: @escaping @MainActor () -> Void) {
    withObservationTracking(apply) {
        Task { @MainActor in observeChanges(apply) }
    }
}


#if DEBUG
/// An isolated replay can exercise account refresh without touching the user's Keychain.
private final class ReplayCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Credential: Secret]
    init(login: Secret? = nil) { values = login.map { [.collabAccount: $0] } ?? [:] }
    func read(_ credential: Credential) throws -> Secret? { lock.withLock { values[credential] } }
    func save(_ secret: Secret, for credential: Credential) throws { lock.withLock { values[credential] = secret } }
}
#endif
