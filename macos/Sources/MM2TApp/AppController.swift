import AppKit
import Foundation
import MM2TCore
import MM2TDiarization
import MM2TLocal
import MM2TProviders
import MM2TSystem
import MM2TWidgetData
import Observation
import OSLog

/// Where the app keeps its data. `MM2TDataRoot` in UserDefaults (or `-MM2TDataRoot <path>` on the
/// command line) moves everything, for development against a scratch library.
public struct AppPaths: Sendable {
    public let root: URL
    public var meetings: URL { root.appending(path: "Meetings") }
    public var recordings: URL { root.appending(path: "Recordings") }
    public var voiceprints: URL { root.appending(path: "voiceprints.json") }
    public var searchIndex: URL { root.appending(path: "search.sqlite") }
    public var assistantConversations: URL { root.appending(path: "Assistant/Conversations") }
    public var assistantPreferences: URL { root.appending(path: "Assistant/preferences.json") }
    /// Same place as `DiarizationModels.applicationSupport` for the default root.
    public var models: URL { root.appending(path: "Models") }

    public init(root: URL) { self.root = root }

    public static func standard(defaults: UserDefaults = .standard) -> AppPaths {
        if let override = defaults.string(forKey: "MM2TDataRoot"), !override.isEmpty {
            return AppPaths(root: URL(filePath: override))
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AppPaths(root: support.appending(path: "mm2t"))
    }
}

/// The composition root: owns the stores, the queue and the controllers, and wires the system
/// signal monitor into capture. The app target only adds views and windows.
@MainActor @Observable
public final class AppController {
    public let paths: AppPaths
    public let settings: SettingsStore
    public let library: MeetingLibrary
    public let searchIndex: MeetingIndex
    private let searchSync: SearchIndexSync
    public let voiceprints: VoiceprintStore
    public let queue: ProcessingQueue
    public let capture: CaptureController
    public let setup: SetupModel
    public let folders: MeetingFolders
    let cloudSync: CloudSync?
    public var cloudSyncRevision: Int { cloudSync?.revision ?? 0 }
    public var canMakeCloudFolder: Bool { cloudSync?.canEnable == true }
    public func canDeleteCloudContent(in id: UUID?) -> Bool {
        guard let folder = folders.folders.first(where: { $0.id == id && $0.cloud }) else { return true }
        return cloudSync?.canWriteDeletes(for: folder) == true
    }

    public func syncMeeting(_ id: MeetingID, in destination: UUID?, newFolderName: String) -> UUID? {
        cloudSync?.fileMeeting(id, in: destination, newFolderName: newFolderName)
    }

    public func setCloudFolder(_ id: UUID, enabled: Bool) {
        if enabled { _ = cloudSync?.enableFolder(id) }
        else if canDeleteCloudContent(in: id) { folders.setCloud(false, for: id, owner: nil) }
    }
    public let meetings: MeetingListModel
    public let people: VoiceprintsModel
    public let dashboard: DashboardModel
    public let mbotPlanner: MbotPlanner
    public let todoStatus: TodoStatus
    public let assistantConversations: AssistantConversations
    public let assistantPreferences: AssistantPreferences
    public let reminders: RemindersSync
    public let enrollment: VoiceEnrollmentModel
    /// First-run setup's screens; reopened at its first incomplete screen each time the window opens.
    public let onboarding: OnboardingFlow
    /// Nil when this copy cannot share data with the desktop widget (an ad-hoc build has no team).
    public let widget: WidgetPublisher?

    /// The app is not usable until setup is finished and the user's voice is enrolled.
    public var needsOnboarding: Bool { !settings.settings.hasCompletedOnboarding || !enrollment.hasVoice }
    /// Whether the main window shows setup instead of the app: while setup is unfinished, or after
    /// the user opened it again. Until the voiceprints are read, a finished setup counts as still
    /// finished, so a launch never shows setup for a moment before the app.
    public var showsSetup: Bool {
        onboarding.isOpenedAgain || !settings.settings.hasCompletedOnboarding
            || (enrollment.hasCheckedVoice && !enrollment.hasVoice)
    }
    /// Recordings repaired at launch (or left unprocessed by a quit), offered for processing.
    public private(set) var recovered: [MeetingID] = []
    /// Set while an update to the voiceprint model fetches it and rebuilds stored voices.
    public private(set) var voiceprintUpdate: VoiceprintUpdate?
    public private(set) var recoveryFailures: [URL: String] = [:]

    @ObservationIgnored let pipelineSetup: PipelineSetup
    @ObservationIgnored private let migrateVoiceprints: @Sendable (_ progress: @escaping @Sendable (Int, Int) async -> Void) async -> Void
    private nonisolated static let logger = Logger(subsystem: "dev.mm2t.app", category: "Voiceprints")
    private nonisolated static let captionLogger = Logger(subsystem: "dev.mm2t.app", category: "Captions")
    @ObservationIgnored private var monitor: SystemSignalMonitor?
    @ObservationIgnored private var watchMeetings = false
    @ObservationIgnored private var registerHotkeys = true
    @ObservationIgnored private var hotkey: GlobalHotkeyMonitor?
    @ObservationIgnored private var voiceHotkey: GlobalHotkeyMonitor?
    @ObservationIgnored private let recordingTitle: String
    /// Runs agents' commands for this Mac while an account is signed in.
    @ObservationIgnored private let relayDefaults: UserDefaults
    public let mbotIdentities = MbotIdentities()
    @ObservationIgnored private var mbotRelay: MbotRelay?
    /// Set while the shortcut field in Settings is listening, so pressing the current shortcut
    /// there to replace it does not also start or stop a recording.
    public var suspendsRecordShortcut: Bool {
        get { hotkey?.isSuspended ?? false }
        set {
            hotkey?.isSuspended = newValue
            voiceHotkey?.isSuspended = newValue
        }
    }

    public let collabAccount: CollabAccount?

    public func askLiveAssistant() {
        guard capture.state.isCapturing else { return }
        let chat = capture.liveAssistant
        if chat.shared { chat.send() }
        else {
            chat.askPrivately { [pipelineSetup, settings, url = collabAccount?.configuration.apiURL] in
                try pipelineSetup.buildLLM(settings.settings, accountURL: url)
            }
        }
    }

    /// A private assistant for a meeting Mbot is in, answering from what Mbot heard and read there.
    public func makeMbotAssistant(context: @escaping () -> String) -> LiveAssistant {
        let chat = LiveAssistant()
        chat.context = context
        return chat
    }

    public func askMbotAssistant(_ chat: LiveAssistant, attendanceID: String, model: MbotAttendances) {
        let settings = settings.settings
        let build = { [pipelineSetup, url = collabAccount?.configuration.apiURL] in
            try pipelineSetup.buildLLM(settings, accountURL: url)
        }
        guard let account = collabAccount, MbotAttendances.workspaceQuestion(chat.draft) else {
            chat.askPrivately(build: build)
            return
        }
        chat.askPrivately(operation: { [weak chat] id, question in
            try await model.operate(attendanceID, requestID: id, question: question,
                                    useAppModel: settings.summaryService != .mm2t, build: build,
                                    progress: { chat?.agentStep = $0 }) { room, component in
                guard let url = await model.workspaceURL(attendanceID, account: account,
                    target: (room, component, id)), !Task.isCancelled else { return false }
                return NSWorkspace.shared.open(url)
            }
        }, build: build)
    }

    public func makeAssistant() -> AssistantModel {
        AssistantModel(engine: AssistantEngine(library: library, index: searchIndex, voiceprints: voiceprints, folders: folders,
                                               todos: { [todoStatus] in await todoStatus.snapshot }),
                       conversations: assistantConversations, preferences: assistantPreferences,
                       build: { [pipelineSetup, settings, url = collabAccount?.configuration.apiURL] in
                           try pipelineSetup.buildLLM(settings.settings, accountURL: url)
                       })
    }

    public init(
        paths: AppPaths,
        defaults: UserDefaults,
        credentials: any CredentialStoring,
        catalog: any ProviderCatalog,
        recorder: any Recorder,
        permissions: any PermissionsProviding,
        installer: any ModelInstalling,
        offlineInstallers: [OfflineModel: any ModelInstalling],
        translationInstaller: @escaping @MainActor (CaptionEngine, CaptionTarget) -> (any ModelInstalling)?,
        machine: MachineProfile = .current,
        validator: (any KeyValidating)? = nil,
        calendars: [any CalendarSource] = [],
        reminders: any ReminderStore = SystemReminders(),
        voiceRecorder: any VoiceSampleRecording = MicrophoneSampleRecorder(),
        runningBrowsers: @escaping @MainActor () -> [String] = { [] },
        widgetFile: URL? = nil,
        now: @escaping () -> Date = Date.init,
        endCountdown: Duration = CaptureController.endCountdown,
        recordingTitle: String = "Recording", collabConfiguration: CollabConfiguration? = nil,
        includesSummaries: Bool = true, collabSession: URLSession = .shared
    ) throws {
        let folders = try MeetingFolders(file: paths.root.appending(path: "folders.json"))
        self.folders = folders
        self.paths = paths
        assistantConversations = AssistantConversations(directory: paths.assistantConversations)
        assistantPreferences = AssistantPreferences(file: paths.assistantPreferences)
        self.recordingTitle = recordingTitle
        relayDefaults = defaults
        let settings = SettingsStore(defaults: defaults, machine: machine, installedBreeze: offlineInstallers[.transcription]?.isDownloaded)
        let library = MeetingLibrary(root: paths.meetings)
        let voiceprints = try VoiceprintStore(fileURL: paths.voiceprints)
        let account = collabConfiguration.map {
            CollabAccount(configuration: $0, credentials: credentials,
                          pendingEndsFile: paths.root.appending(path: "collaboration-pending-ends.json"), session: collabSession)
        }
        collabAccount = account
        let calendars = calendars.map { source -> any CalendarSource in
            guard let account, source.kind == .google, source is OnlineCalendar else { return source }
            return LinkedGoogleCalendar(local: source, http: account.service, owner: { [weak account] in account?.user?.id })
        }
        mbotPlanner = MbotPlanner(sources: calendars, defaults: defaults, owner: { account?.user?.id }, now: now) {
            guard let account else { return nil }
            return MbotAttendances(http: account.service, owner: { account.user?.id }, selection: { settings.settings.mbotSpeech(plan: account.plan?.name) })
        }
        let accountURL = collabConfiguration?.apiURL
        let pipelineSetup = PipelineSetup(library: library, voiceprints: voiceprints, credentials: credentials, catalog: catalog,
                                          account: account?.service, includesSummaries: includesSummaries)
        migrateVoiceprints = { progress in
            guard let models = catalog.localSpeakerModels() else { return }
            let migration = VoiceprintMigration(library: library, voiceprints: voiceprints, embedder: models.embedder)
            guard (try? await migration.isNeeded()) == true else { return }
            let started = Date()
            do {
                let outcome = try await migration.run(progress: progress)
                let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
                Self.logger.notice("event=voiceprint_migration meetings=\(outcome.meetings) unreadable=\(outcome.unreadable) dropped=\(outcome.dropped) userCalls=\(outcome.userCalls) seconds=\(seconds, privacy: .public)")
            } catch {
                Self.logger.error("event=voiceprint_migration_failed error=\(String(describing: error), privacy: .public)")
            }
        }
        let queue = ProcessingQueue(
            makePipeline: {
                // On Free, long uploads can collapse separate sentences onto one timestamp.
                let seconds = account?.plan?.name == "free" ? HostedTranscription.recordingPieceSeconds : HostedTranscription.offlinePieceSeconds
                return try pipelineSetup.build(settings.settings, accountURL: accountURL, hostedPieceSeconds: seconds)
            },
            makeSpeakerPipeline: { pipelineSetup.speakerSeparationPipeline() },
            makeLLM: { try pipelineSetup.buildLLM(settings.settings, accountURL: accountURL) })
        if let account {
            queue.mbotSpeakers = { [weak account] id in
                guard let account, let owner = account.user else { throw CollabError.notSignedIn }
                return (try await account.mbotSpeakerTurns(id.description.lowercased(), owner: owner.id), owner.name)
            }
        }
        queue.onCompleted = { meeting in
            guard folders.claimRecording(meeting.id), !folders.folders.isEmpty, folders.revision(of: meeting.id) == nil else { return }
            Task {
                guard case .ready(let provider) = try? pipelineSetup.buildLLM(settings.settings, accountURL: accountURL) else { return }
                _ = try? await FolderOrganizer.run(folders, library: library, provider: provider, question: "", scope: [meeting.id], mode: .automatic)
            }
        }
        self.settings = settings
        self.library = library
        let searchIndex = MeetingIndex(fileURL: paths.searchIndex)
        self.searchIndex = searchIndex
        searchSync = SearchIndexSync(library: library, index: searchIndex, voiceprints: voiceprints)
        self.voiceprints = voiceprints
        self.pipelineSetup = pipelineSetup
        self.queue = queue
        capture = CaptureController(
            recorder: recorder, permissions: permissions, library: library, recordingsDirectory: paths.recordings,
            now: now, endCountdown: endCountdown,
            rules: { settings.settings.detectionRules },
            recordingMode: { settings.settings.recordingMode },
            saveRules: { settings.settings.detectionRules = $0 },
            makeLive: { directory in
                let current = settings.settings
                let scratch = paths.recordings.appending(path: "live-\(UUID().uuidString)")
                let mic = directory.appending(path: RecordingManifest.micFile)
                let remote = directory.appending(path: RecordingManifest.remoteFile)
                let pipeline: MeetingProcessingPipeline?
                if case .ready(let configured)? = try? pipelineSetup.build(current, accountURL: accountURL) {
                    if let gemini = configured.llm as? GeminiLLM {
                        pipeline = configured.withLLM(gemini.forRecording())
                    } else if current.summaryService != .mm2t, let compatible = configured.llm as? OpenAICompatibleLLM {
                        pipeline = configured.withLLM(compatible.forRecording())
                    } else { pipeline = configured }
                } else { pipeline = nil }
                let transcription: TranscriptionChain
                if let pipeline {
                    transcription = pipeline.transcription
                } else {
                    guard let route = try? pipelineSetup.transcriptionRoute(current, accountURL: accountURL) else { return nil }
                    transcription = TranscriptionChain([route])
                }
                guard let chain = LiveTranscriber.recordingChain(transcription) else { return nil }
                let transcriptionCredential = current.transcriptionService.connection.credential
                let summaryCredential = current.summaryService.connection.credential
                let credentialKinds = [transcriptionCredential, pipeline == nil ? nil : summaryCredential].compactMap { $0 }
                guard let initialCredentials = try? credentialKinds.map({ try credentials.read($0) }) else { return nil }
                let accountID = account?.user?.id
                let configurationIsCurrent: @MainActor @Sendable () -> Bool = {
                    (current.transcriptionService != .mm2t || account?.user?.id == accountID) &&
                        settings.settings.forProcessing == current.forProcessing &&
                        (try? credentialKinds.map { try credentials.read($0) }) == initialCredentials
                }
                let processing: LiveRecordingProcessor?
                // A missing summary provider must not prevent matching a previously labelled voice.
                let speakerPipeline: MeetingProcessingPipeline?
                if let pipeline { speakerPipeline = pipeline }
                else if case .ready(let speakers) = pipelineSetup.speakerSeparationPipeline() { speakerPipeline = speakers }
                else { speakerPipeline = nil }
                if let factory = speakerPipeline?.diarizer as? any StreamingDiarizerFactory,
                   let session = try? await factory.makeStreamingSession() {
                    processing = LiveRecordingProcessor(pipeline: speakerPipeline, session: session,
                        scratch: scratch.appending(path: "speakers"), checkpointsEnabled: pipeline != nil && current.summaryService != .mm2t, originalMic: mic,
                        configurationIsCurrent: configurationIsCurrent)
                } else { processing = nil }
                let hints = await chain.recognitionHints(voiceprints: voiceprints, vocabulary: current.vocabulary)
                guard configurationIsCurrent(), !Task.isCancelled else { await processing?.discard(); return nil }
                return LiveTranscriber(
                    mic: mic, remote: remote,
                    chain: chain, hints: hints,
                    scratch: scratch, hostedMeeting: current.transcriptionService == .mm2t ? directory.lastPathComponent : nil,
                    processing: processing, keepsPlayback: true, configurationIsCurrent: configurationIsCurrent)
            },
            makeCollaboration: { title in
                account.map { CollabSession(account: $0, title: title, now: now, llmSnapshot: {
                    let snapshot = settings.settings
                    return (snapshot.summaryService == .mm2t ? .hosted : .own,
                            { try pipelineSetup.buildLLM(snapshot, accountURL: accountURL) })
                }) }
            },
            makeCaptions: { captions, meeting in
                let current = settings.settings
                // The meeting page can translate settled turns even with streaming captions off.
                captions.translationSession = meeting
                await captions.configureTranslation(settings: current, catalog: catalog)
                guard !Task.isCancelled, current.liveCaptions, let provider = pipelineSetup.buildCaptions(
                    current, accountURL: accountURL,
                    hostedCaptionsAllowed: account?.plan?.name != "free",
                    hostedMeeting: current.transcriptionService == .mm2t ? meeting.description : nil
                ) else { return nil }
                captions.timer?.log("caption_provider_built")
                captions.timer?.log("caption_translation_configured")
                return CaptionStream(
                    provider: provider,
                    languageCode: nil,
                    hints: current.vocabulary, captions: captions,
                    retainHostedLease: { settings.settings.transcriptionService == .mm2t })
            },
            enqueueRecording: { id, live in
                folders.recorded(id)
                guard let live else { return queue.enqueue(.process, on: id) }
                let prepared = live.processing
                return queue.enqueue(.process, on: id, using: prepared?.checkpointPipeline, finalize: {
                    // Once capture releases its audio activity, finalizing the recording is still user-initiated work.
                    let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                                        reason: "Finalize the recorded meeting")
                    defer { ProcessInfo.processInfo.endActivity(activity) }
                    guard let meeting = try? await library.meeting(id),
                          let transcription = await live.finish(mic: library.audioURL(meeting, track: .me),
                                                                remote: library.audioURL(meeting, track: .remote)),
                          !Task.isCancelled else { return }
                    if (try? await prepared?.attach(transcription, to: id)) != true {
                        _ = try? await library.attach(transcription, to: id)
                    }
                }, whileValid: { await live.isConfigurationCurrent() })
            })
        capture.suppressPrompt = mbotPlanner.isAttending
        setup = SetupModel(
            permissions: permissions, installer: installer, offlineInstallers: offlineInstallers,
            translationInstaller: translationInstaller,
            suitability: OfflineSuitability(machine), credentials: credentials,
            validator: validator ?? LiveKeyValidator(account: account?.service),
            settings: settings, runningBrowsers: runningBrowsers,
            hostedChecks: { pipelineSetup.hostedChecks(settings.settings, accountURL: accountURL) },
            checkSetup: {
                switch (try? pipelineSetup.build(settings.settings, accountURL: accountURL)) {
                case .needsSetup(let issues): issues
                case .ready, nil: []
                }
            })
        meetings = MeetingListModel(library: library, voiceprints: voiceprints, queue: queue)
        people = VoiceprintsModel(store: voiceprints)
        let todoStatus = TodoStatus(file: paths.root.appending(path: "todos.json"))
        self.todoStatus = todoStatus
        self.reminders = RemindersSync(store: reminders, status: todoStatus, file: paths.root.appending(path: "reminders.json"))
        dashboard = DashboardModel(
            library: library, voiceprints: voiceprints, settings: settings, calendars: calendars,
            todosFile: paths.root.appending(path: "todos.json"), status: todoStatus, now: now)
        if let widgetFile {
            widget = WidgetPublisher(file: widgetFile, dashboard: dashboard, capture: capture, now: now)
        } else {
            widget = nil
        }
        enrollment = VoiceEnrollmentModel(
            voiceprints: voiceprints, recorder: voiceRecorder, permissions: permissions,
            scratch: paths.recordings.appending(path: "enrollment.wav"),
            transcribe: { audio in
                guard case .ready(let pipeline)? = try? pipelineSetup.build(settings.settings, accountURL: accountURL),
                      let heard = try? await pipeline.transcription.transcribe(audio: audio, hints: [], labelSpeakers: false) else { return nil }
                return heard.words.map(\.text).joined()
            },
            embed: { audio, duration in
                guard let models = catalog.localSpeakerModels() else { return nil }
                let voice = ClusterID("user")
                let segment = Diarization.Segment(cluster: voice, range: TimeRange(start: 0, end: duration))
                return try await models.embedder.embeddings(track: audio, segments: [segment])[voice] ?? []
            })
        let meetings = self.meetings
        let sync: CloudSync?
        do {
            sync = try account.map { account in
                try CloudSync(http: account.service, file: paths.root.appending(path: "cloud-sync.json"),
                              library: library, folders: folders, todos: todoStatus, access: { [weak account] in
                    guard let account, !account.signingOut, let user = account.user else { return nil }
                    return .init(owner: user.id, limit: account.plan?.storedMeetings?.limit ?? 0)
                }, names: { await voiceprints.names() }, me: { meetings.meLabel }, busy: { queue.isBusy($0) },
                   failed: { if case .failed = queue.jobs[$0] { true } else { false } },
                   remove: { try await meetings.removeCloudMeeting($0, replacing: $1) }, refresh: { await meetings.reload() })
            }
        } catch {
            sync = nil
            folders.errorMessage = CloudSync.Notice.network.message
        }
        cloudSync = sync
        people.onChanged = { [weak sync] in
            sync?.trigger()
            Task { await meetings.reload() }
        }
        account?.onSyncAccessChanged = { [weak sync] in sync?.accountChanged() }
        queue.onJobFinished = { [weak account, weak sync] in
            sync?.trigger()
            if let account { Task { await account.refreshProfile(afterJob: true) } }
        }
        onboarding = OnboardingFlow(setup: setup, settings: settings, enrollment: enrollment, account: account)
        account?.onUserChanged = { [weak account, weak capture, weak queue, weak setup, weak dashboard] in
            dashboard?.calendarOwnerChanged()
            setup?.recheck()
            capture?.collaboration?.accountChanged()
            if account?.user != nil {
                Task { await queue?.resumeDeferredAI() }
            }
        }
        setup.onSpeakerModelsInstalled = { [weak self] in await self?.rebuildVoiceprints() }
        account?.beforeSignOut = { [weak capture] in await capture?.signOutOfCollaboration() }
    }

    /// `signedInPage` is what the browser shows when a calendar sign-in hands back to the app;
    /// `calendars` replaces the live calendar sources (the snapshot hook passes sample ones);
    /// `recordingTitle` names a recording the global shortcut starts with no meeting to name it.
    public static func live(
        defaults: UserDefaults = .standard, credentials: any CredentialStoring = KeychainCredentialStore(),
        signedInPage: String = "mm2t", calendars: [any CalendarSource]? = nil, recordingTitle: String = "Recording",
        recorder: any Recorder = LiveRecorder(), permissions: any PermissionsProviding = LivePermissions(),
        shareWidget: Bool = true, machine: MachineProfile = .current, includesSummaries: Bool = true
    ) throws -> AppController {
        let paths = AppPaths.standard(defaults: defaults)
        let openBrowser: @Sendable (URL) async -> Void = { url in await MainActor.run { _ = NSWorkspace.shared.open(url) } }
        let info = { (key: String) in OAuthClientID.resolve(Bundle.main.object(forInfoDictionaryKey: key)) }
        let models = DiarizationModels(directory: paths.models)
        let transcription = LocalTranscriptionModel.breezeGGML(in: paths.models)
        let translation = TranslationModels.mozilla(in: paths.models)
        return try AppController(
            paths: paths, defaults: defaults, credentials: credentials,
            catalog: LiveProviderCatalog(models: models, transcriptionModel: transcription,
                                         translationModels: translation, machine: machine),
            recorder: recorder, permissions: permissions,
            installer: models, offlineInstallers: [.cohere: CohereFiles(in: paths.models), .qwenASR: QwenASRFiles(in: paths.models), .whisperCPU: LocalSpeechModel.whisperCPU.snapshot(in: paths.models), .transcription: transcription.snapshot,
                .parakeet: LocalSpeechModel.parakeet.snapshot(in: paths.models), .nemotron: LocalSpeechModel.nemotron.snapshot(in: paths.models)],
            translationInstaller: { engine, target in
                switch engine {
                case .firefox: translation.for(target)
                case .hyMT2: HyTranslationModels(in: paths.models)
                case .apple: nil // System-owned; prepared with the system consent sheet.
                }
            },
            machine: machine,
            calendars: calendars ?? [
                SystemCalendar(defaults: defaults),
                OnlineCalendar.google(clientID: info("MM2TGoogleClientID"), credentials: credentials),
                OnlineCalendar.microsoft(clientID: info("MM2TMicrosoftClientID"), credentials: credentials,
                                         signedInPage: signedInPage, openBrowser: openBrowser),
            ],
            runningBrowsers: {
                let running = Set(RunningApps.recordable().map(\.bundleID))
                return BrowserScripting.scriptableBrowsers.filter(running.contains).sorted()
            },
            widgetFile: shareWidget ? WidgetLink.snapshotFile() : nil,
            recordingTitle: recordingTitle, collabConfiguration: CollabConfiguration.live(), includesSummaries: includesSummaries)
    }

    /// The on-device caption model to keep loaded, so captions start with the recording instead of after a model load.
    public var captionModelToPrepare: LocalSpeechModel? {
        let selected = settings.settings
        guard selected.liveCaptions, selected.captionService.mode != .cloud, let model = selected.effectiveCaptionModel,
              setup.offlineModels[OfflineModel(model)] == .downloaded else { return nil }
        return model
    }

    public func prepareCaptionModel() async {
        guard let model = captionModelToPrepare else { return }
        let start = ContinuousClock.now
        Self.captionLogger.notice("event=caption_model_prepare_started model=\(String(describing: model), privacy: .public)")
        try? await pipelineSetup.catalog.localStreamingTranscription(model: model, alongsideBreeze: false)?.prepare()
        let elapsed = start.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        Self.captionLogger.notice("event=caption_model_prepare_finished model=\(String(describing: model), privacy: .public) elapsed_seconds=\(seconds, privacy: .public)")
    }

    /// Imports recordings a crash left behind, then starts watching for meetings.
    public func launch(watchMeetings: Bool = true, registerHotkeys: Bool = true) async {
        if settings.settings.liveCaptions, settings.settings.hasCompletedOnboarding,
           let diarizer = pipelineSetup.catalog.localSpeakerModels()?.diarizer as? NemotronDiarizer {
            Task(priority: .utility) { await diarizer.prepareStreaming() }
        }
        await cloudSync?.start()
        collabAccount?.observeSignIn()
        if let account = collabAccount, mbotRelay == nil {
            let relay = makeMbotRelay(account: account, title: recordingTitle, store: relayDefaults)
            mbotRelay = relay
            let previous = account.onUserChanged
            account.onUserChanged = { [weak mbotPlanner] in
                previous?()
                relay.accountChanged()
                mbotPlanner?.accountChanged()
            }
            mbotPlanner.accountChanged()
            relay.accountChanged()
        }
        Task(priority: .utility) {
            await prepareCaptionModel()
        }
        // Indexing reads every meeting; the rest of launch does not wait for it.
        Task { [searchSync] in await searchSync.start() }
        let scanner = RecordingRecoveryScanner(recordingsDirectory: paths.recordings, library: library)
        let outcome = await scanner.recoverAll()
        recoveryFailures = outcome.failures
        let unprocessed = await scanner.unprocessedMeetings()
        recovered = outcome.recovered + unprocessed.filter { !outcome.recovered.contains($0) }
        await meetings.reload()
        await enrollment.refresh()
        // Launch first; existing installations fetch the new model and rebuild in the background.
        Task {
            if setup.needsCompletingModels {
                voiceprintUpdate = .fetchingModel
                await setup.completeModelsAfterUpdate()
                if voiceprintUpdate == .fetchingModel { voiceprintUpdate = nil }
            } else {
                await rebuildVoiceprints()
            }
        }
        reminders.start()
        widget?.start()
        self.registerHotkeys = registerHotkeys
        self.watchMeetings = watchMeetings
        startMonitorIfReady()
    }

    private func rebuildVoiceprints() async {
        await migrateVoiceprints { done, total in
            await MainActor.run { self.voiceprintUpdate = .rebuilding(done: done, of: total) }
        }
        voiceprintUpdate = nil
        await meetings.reload()
        await enrollment.refresh()
    }

    /// Explicit changes in Settings also control this recording, including after a bar override.
    public func setTranslationEnabled(_ enabled: Bool) async {
        settings.settings.translationEnabled = enabled
        setup.refreshTranslation()
        capture.captions.translationOverride = nil
        await refreshCaptionTranslation(preparingModels: enabled)
    }

    public func setCaptionEngine(_ engine: CaptionEngine) async {
        if engine == .apple, #unavailable(macOS 26) { return }
        var current = settings.settings
        if current.captionEngine != engine { capture.captions.sourceOverride = nil }
        current.captionEngine = engine
        if let target = current.captionTranslation.target,
           (engine == .firefox && !CaptionTarget.all.contains(target)) || (engine == .hyMT2 && !CaptionTarget.hyTargets.contains(target)) {
            current.captionTranslation = .off
        }
        settings.settings = current
        setup.refreshTranslation()
        await refreshCaptionTranslation(preparingModels: true)
    }

    public func setCaptionTranslation(_ choice: CaptionTranslation, forRecording meeting: MeetingID? = nil) async {
        if let meeting {
            guard capture.captions.translationSession == meeting else { return }
            capture.captions.translationOverride = choice != .off
        }
        settings.settings.captionTranslation = choice
        setup.refreshTranslation()
        await refreshCaptionTranslation(preparingModels: choice != .off)
    }

    public func setLiveTranslationSource(_ source: CaptionLanguage?, for meeting: MeetingID) async {
        let captions = capture.captions
        guard captions.translationSession == meeting, captions.sourceOverride != source else { return }
        captions.sourceOverride = source
        let current = settings.settings
        await captions.configureTranslation(settings: current, catalog: pipelineSetup.catalog) {
            guard current.captionEngine == .firefox, let target = current.captionTranslation.target,
                  captions.translationOverride ?? current.translationEnabled else { return }
            await self.setup.prepareCaptionModel(engine: .firefox, target: target, sources: source.map { [$0] })
        }
    }

    public func appleCaptionModelReady(for target: CaptionTarget, meeting: MeetingID?) async {
        let captions = capture.captions
        guard settings.settings.captionEngine == .apple, settings.settings.captionTranslation.target == target,
              let active = captions.translationSession, meeting == nil || meeting == active,
              captions.translationOverride ?? settings.settings.translationEnabled else { return }
        await refreshCaptionTranslation(preparingModels: false)
    }

    private func refreshCaptionTranslation(preparingModels: Bool) async {
        let current = settings.settings
        let captions = capture.captions
        await captions.configureTranslation(settings: current, catalog: pipelineSetup.catalog) {
            guard preparingModels else { return }
            if captions.translationOverride == true, !current.translationEnabled, let target = current.captionTranslation.target {
                await self.setup.prepareCaptionModel(engine: current.captionEngine, target: target)
            } else {
                await self.setup.downloadTranslationModels()
            }
        }
    }

    /// Returns true when the bar needs to open translation settings.
    public func toggleLiveTranslation() async -> Bool {
        let captions = capture.captions
        guard let meeting = captions.translationSession else { return false }
        guard let target = settings.settings.captionTranslation.target else {
            return true
        }
        let enable = captions.translationTarget == nil && !captions.preparingTranslation
        captions.translationOverride = enable
        let engine = settings.settings.captionEngine
        await captions.configureTranslation(settings: settings.settings, catalog: pipelineSetup.catalog) {
            if enable { await self.setup.prepareCaptionModel(engine: engine, target: target) }
        }
        let needsSetup = enable && captions.translationSession == meeting && captions.translationOverride == true
            && !captions.preparingTranslation && captions.translationTarget == nil
            && settings.settings.captionEngine == engine && settings.settings.captionTranslation.target == target
        if needsSetup { captions.translationOverride = nil }
        return needsSetup
    }

    /// Marks setup finished and leaves it; from here the app watches for meetings.
    public func completeOnboarding() {
        settings.settings.hasCompletedOnboarding = true
        onboarding.close()
        startMonitorIfReady()
    }

    /// Shows setup in the main window again, at its first incomplete screen.
    public func openSetup() {
        onboarding.open()
    }

    /// Whether setup can be closed without finishing it: it was opened again after being finished,
    /// and nothing it asks for blocks the app, such as a missing voiceprint.
    public var canCloseSetup: Bool { onboarding.isOpenedAgain && !needsOnboarding }

    /// Leaves setup the user opened again without finishing it; unfinished setup stays.
    public func closeSetup() {
        onboarding.close()
    }

    var importingMbot = Set<MeetingID>()

    /// In-flight recording work must finish in the process that owns the audio files.
    public var hasActiveRecordingWork: Bool {
        capture.state.target != nil || queue.activeJob != nil || !importingMbot.isEmpty
    }

    public func importRecording(_ source: URL) async throws -> MeetingID {
        try await importRecording(source, id: MeetingID())
    }

    func importRecording(_ source: URL, id: MeetingID) async throws -> MeetingID {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let directory = paths.root.appending(path: "Imports").appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = try await Task.detached(priority: .userInitiated) {
            try RecordingImport.decode(source, in: directory)
        }.value
        do {
            _ = try await library.create(recording, id: id)
        } catch {
            // A failed create may have moved a track before writing meeting.json.
            try? FileManager.default.removeItem(at: paths.meetings.appending(path: id.description))
            throw error
        }
        _ = queue.enqueue(.process, on: id)
        await meetings.reload()
        return id
    }

    public func processRecovered(_ id: MeetingID) async {
        recovered.removeAll { $0 == id }
        await queue.run(.process, on: id)
        await meetings.reload()
    }

    public func dismissRecovered(_ id: MeetingID) {
        recovered.removeAll { $0 == id }
    }

    public var translationCatalog: any ProviderCatalog { pipelineSetup.catalog }

    public func detail(_ id: MeetingID, labels: PresentationLabels, playback: (any MeetingPlayback)?) -> MeetingDetailModel {
        MeetingDetailModel(
            id: id, library: library, voiceprints: voiceprints, queue: queue, labels: labels, playback: playback,
            todos: todoStatus, reminders: reminders, account: collabAccount,
            learn: { [settings] term in !settings.settings.addVocabulary(term, source: .learned).isEmpty },
            unlearn: { [settings] term in settings.settings.removeVocabulary(term) })
    }

    public func checkOpenMbotCall(in browsers: [String]) {
        guard monitor != nil, NSApp.isActive else { return }
        mbotPlanner.checkOpenCall(in: browsers, activeTab: SystemSignalReader.activeTabURL)
    }

    /// Meetings are not offered for recording until setup is done, and the record shortcut, like
    /// the record buttons, waits for the same.
    private func startMonitorIfReady() {
        guard watchMeetings, monitor == nil, !needsOnboarding else { return }
        let monitor = SystemSignalMonitor()
        monitor.start { [weak self] signals, _ in
            Task {
                self?.mbotPlanner.observe(signals)
                await self?.capture.handle(signals)
            }
        }
        self.monitor = monitor
        guard registerHotkeys else { return }
        let hotkey = GlobalHotkeyMonitor(hotkey: { [settings] in settings.settings.recordShortcut }) { [weak self] in
            guard let self else { return }
            Task { await self.capture.toggle(title: self.recordingTitle) }
        }
        hotkey.start()
        self.hotkey = hotkey
        let voiceHotkey = GlobalHotkeyMonitor(hotkey: { [settings] in settings.settings.voiceCommandShortcut }) { [weak self] in
            guard let self, settings.settings.voiceCommandShortcut != settings.settings.recordShortcut else { return }
            capture.collaboration?.toggleVoiceCommand()
        }
        voiceHotkey.start()
        self.voiceHotkey = voiceHotkey
    }
}

/// What the app shows while an update to the voiceprint model is applied.
public enum VoiceprintUpdate: Equatable, Sendable {
    case fetchingModel
    case rebuilding(done: Int, of: Int)
}
