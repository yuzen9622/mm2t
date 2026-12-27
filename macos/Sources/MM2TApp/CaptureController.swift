import Foundation
import MM2TCore
import MM2TSystem
import Observation
import OSLog

/// The app whose audio becomes the remote track.
public struct RecordingTarget: Hashable, Sendable {
    /// nil leaves app selection automatic for online recordings.
    public let bundleID: String?
    public let name: String
    public let platform: MeetingPlatform?
    public let mode: RecordingMode
    /// Browsers are captured as a whole process, so other tabs' sound is recorded too (story 11).
    public var isBrowser: Bool { bundleID.map(MeetingDetector.browsers.contains) ?? false }

    public init(bundleID: String?, name: String, platform: MeetingPlatform?, mode: RecordingMode = .online) {
        self.bundleID = bundleID
        self.name = name
        self.platform = platform
        self.mode = mode
    }
}

extension MeetingPlatform {
    /// Product names, the same in every language; also the default meeting title.
    public var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .teams: "Microsoft Teams"
        case .webex: "Webex"
        case .googleMeet: "Google Meet"
        }
    }
}

public enum RecordingStorage {
    // Two 16 kHz mono tracks need about 64 KB/s, before playback and ASR scratch files.
    static let minimumBytes: Int64 = 64 << 20
    static let warningBytes: Int64 = 2 << 30

    public static func availableBytes(at directory: URL) -> Int64? {
        let manager = FileManager.default
        var url = directory
        while !manager.fileExists(atPath: url.path), url.path != "/" {
            url.deleteLastPathComponent()
        }
        let attributes = try? manager.attributesOfFileSystem(forPath: url.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    // Saved meetings from older versions contain the entire NSError description.
    public static func isFull(_ reason: String) -> Bool {
        reason.contains(/(?:NSCocoaErrorDomain Code=640|NSPOSIXErrorDomain Code=28)\b/) ||
            reason.contains("No space left on device")
    }
}

public enum CaptureFailure: Equatable, Sendable {
    case insufficientSpace
    case microphoneDenied
    case recorder(RecorderError)
    /// The recording stopped but could not be moved into the library; its files stay in the
    /// recordings folder and are imported at the next launch.
    case saveFailed(String)

    public var settingsPane: SettingsPane? {
        switch self {
        case .microphoneDenied: .microphone
        case .recorder(let error): error.settingsPane
        case .saveFailed, .insufficientSpace: nil
        }
    }
}

/// The capture half of a session: from a detected meeting to a recording handed to processing.
/// Processing runs in `ProcessingQueue`, so a new meeting can be recorded while the last one is processed.
public enum CaptureState: Equatable, Sendable {
    case idle
    /// A meeting was detected and the prompt is showing; nothing records until the user starts.
    case prompting(DetectedMeeting)
    case awaitingMicrophone(RecordingTarget)
    case starting(RecordingTarget)
    case recording(RecordingTarget)
    case paused(RecordingTarget)
    /// The meeting ended; recording goes on until `deadline` so the user can keep it going.
    case endingSoon(RecordingTarget, deadline: Date)
    case stopping(RecordingTarget)
    case failed(CaptureFailure)

    public var target: RecordingTarget? {
        switch self {
        case .awaitingMicrophone(let t), .starting(let t), .recording(let t), .paused(let t), .endingSoon(let t, _),
             .stopping(let t): t
        case .idle, .prompting, .failed: nil
        }
    }

    public var isCapturing: Bool {
        switch self {
        case .recording, .paused, .endingSoon: true
        default: false
        }
    }
}

/// Levels and clock for the capsule, kept apart from `CaptureState` so 20 updates a second
/// redraw only the meters.
@MainActor @Observable
public final class RecordingMeters {
    public internal(set) var me = AudioLevel.silent
    public internal(set) var remote = AudioLevel.silent
    public internal(set) var elapsed: TimeInterval = 0
    public internal(set) var lowStorage = false
    public internal(set) var writeFailed = false
    public internal(set) var highlightCount = 0
    /// The remote track is digital silence while the target plays audio: system audio capture is
    /// almost certainly not granted.
    public internal(set) var remoteSilentWhilePlaying = false

    func reset() {
        me = .silent
        remote = .silent
        elapsed = 0
        lowStorage = false
        writeFailed = false
        highlightCount = 0
        remoteSilentWhilePlaying = false
    }
}

@MainActor @Observable
public final class CaptureController {
    private static let logger = Logger(subsystem: "dev.mm2t.app", category: "Processing")
    /// A call the user declined stays declined until its app has been off the mic this long, so a
    /// rejoin or device switch within one call does not prompt again; after that it is a new call.
    public static let dismissalCooldown: TimeInterval = 120
    /// How long the capsule counts down after a meeting ends before the recording stops; zero stops at once.
    public static let endCountdown = Duration.seconds(5)

    public private(set) var state: CaptureState = .idle
    public let meters = RecordingMeters()
    /// Live captions for the recording in progress; `.off` unless the user turned them on.
    public let captions = LiveCaptions()
    /// The live page's transcript of the recording in progress, with speakers.
    public let transcript = LiveTranscript()
    public private(set) var collaboration: CollabSession?

    @ObservationIgnored private let recorder: any Recorder
    @ObservationIgnored private let permissions: any PermissionsProviding
    @ObservationIgnored private let library: MeetingLibrary
    @ObservationIgnored private let recordingsDirectory: URL
    @ObservationIgnored private let availableBytes: (URL) -> Int64?
    @ObservationIgnored private var nextStorageCheck = Date.distantPast
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let enqueueRecording: @MainActor (MeetingID, LiveTranscriber?) -> Task<Void, Never>?
    @ObservationIgnored private let makeLive: @MainActor (URL) async -> LiveTranscriber?
    @ObservationIgnored private var live: LiveTranscriber?
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    @ObservationIgnored private let makeCollaboration: @MainActor (String) -> CollabSession?
    @ObservationIgnored private let makeCaptions: @MainActor (LiveCaptions, MeetingID) async -> CaptionStream?
    @ObservationIgnored private var closingCollaboration: Task<Void, Never>?
    @ObservationIgnored private var captionStream: CaptionStream?
    @ObservationIgnored private(set) var lastCaptionCoverage: CaptionCoverage?
    @ObservationIgnored private var captionTask: Task<Void, Never>?
    @ObservationIgnored var suppressPrompt: (DetectedMeeting) -> Bool = { _ in false }
    @ObservationIgnored private var detected: DetectedMeeting?
    /// Declined calls by bundle ID, kept out of detection so they neither prompt again nor hide
    /// another meeting. `releasedAt` is when the app last let go of the mic; nil while it holds it.
    @ObservationIgnored private var declined: [String: (meeting: DetectedMeeting, releasedAt: Date?)] = [:]
    @ObservationIgnored private(set) var recordingID: MeetingID?
    @ObservationIgnored private var session: (any RecordingSession)?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private let endCountdown: Duration
    @ObservationIgnored private var countdown: (task: Task<Void, Never>, resumeTo: CaptureState)?
    @ObservationIgnored private let recordingMode: @MainActor () -> RecordingMode
    @ObservationIgnored private let rules: @MainActor () -> DetectionRules
    @ObservationIgnored private let saveRules: @MainActor (DetectionRules) -> Void
    @ObservationIgnored private let appName: @MainActor (String) -> String?

    public init(
        recorder: any Recorder,
        permissions: any PermissionsProviding,
        library: MeetingLibrary,
        recordingsDirectory: URL,
        availableBytes: @escaping (URL) -> Int64? = RecordingStorage.availableBytes(at:),
        now: @escaping () -> Date = Date.init,
        endCountdown: Duration = CaptureController.endCountdown,
        rules: @escaping @MainActor () -> DetectionRules = { DetectionRules() },
        recordingMode: @escaping @MainActor () -> RecordingMode = { .online },
        saveRules: @escaping @MainActor (DetectionRules) -> Void = { _ in },
        appName: @escaping @MainActor (String) -> String? = { SystemSignalReader.appName(bundleID: $0) },
        makeLive: @escaping @MainActor (URL) async -> LiveTranscriber? = { _ in nil },
        makeCollaboration: @escaping @MainActor (String) -> CollabSession? = { _ in nil },
        makeCaptions: @escaping @MainActor (LiveCaptions, MeetingID) async -> CaptionStream? = { _, _ in nil },
        enqueueRecording: (@MainActor (MeetingID, LiveTranscriber?) -> Task<Void, Never>?)? = nil,
        onRecorded: @escaping @MainActor (MeetingID, LiveTranscriber?) async -> Void = { _, _ in }
    ) {
        self.rules = rules
        self.recordingMode = recordingMode
        self.saveRules = saveRules
        self.appName = appName
        self.makeLive = makeLive
        self.makeCaptions = makeCaptions
        self.makeCollaboration = makeCollaboration
        self.endCountdown = endCountdown
        self.recorder = recorder
        self.permissions = permissions
        self.library = library
        self.recordingsDirectory = recordingsDirectory
        self.availableBytes = availableBytes
        self.now = now
        self.enqueueRecording = enqueueRecording ?? { id, live in Task { await onRecorded(id, live) } }
    }

    // MARK: Detection

    /// Feeds one poll of system signals through `MeetingDetector`.
    public func handle(_ signals: SystemSignals) async {
        let time = now()
        for (bundleID, call) in declined {
            if let releasedAt = call.releasedAt, time.timeIntervalSince(releasedAt) >= Self.dismissalCooldown {
                declined[bundleID] = nil
            } else if signals.micBundleIDs.contains(bundleID) {
                declined[bundleID]?.releasedAt = nil
            } else if call.releasedAt == nil {
                declined[bundleID]?.releasedAt = time
            }
        }
        // Admission can arrive after the prompt, even with the browser in the background.
        // Don't decline the entire browser: another meeting may start there immediately.
        if case .prompting(let meeting) = state, suppressPrompt(meeting) {
            detected = nil
            state = .idle
        }
        let (next, events) = MeetingDetector.evaluate(signals, current: detected, declined: Set(declined.keys), rules: rules())
        detected = next
        for event in events {
            switch event {
            case .detected(let meeting): detect(meeting)
            case .ended(let meeting): await end(meeting)
            }
        }
    }

    private func detect(_ meeting: DetectedMeeting) {
        guard state == .idle else { return }
        if suppressPrompt(meeting) {
            detected = nil
            return
        }
        state = .prompting(meeting)
    }

    private func end(_ meeting: DetectedMeeting) async {
        switch state {
        case .prompting(let prompted) where prompted == meeting:
            state = .idle
        case .recording(let target), .paused(let target):
            guard target.mode == .online, target.bundleID == meeting.bundleID || target.bundleID == nil else { break }
            if endCountdown == .zero { await stop() } else { beginCountdown(target) }
        default:
            break
        }
    }

    /// Answers the prompt with "not this one". The call stops being the tracked one, so another
    /// meeting that starts while it still holds the mic is prompted.
    public func dismiss() {
        guard case .prompting(let meeting) = state else { return }
        declined[meeting.bundleID] = (meeting, nil)
        if detected?.bundleID == meeting.bundleID { detected = nil }
        state = .idle
    }

    /// Answers an unlisted app's or site's prompt with "always prompt": the rule is saved and the
    /// prompt stays up, without the learn choices, for the user to record this call or not.
    public func alwaysPrompt() {
        guard case .prompting(var meeting) = state, meeting.isUnlisted else { return }
        remember(meeting, prompts: true)
        meeting.isUnlisted = false
        if detected?.bundleID == meeting.bundleID { detected = meeting }
        state = .prompting(meeting)
    }

    /// Answers an unlisted app's or site's prompt with "never ask": the rule is saved and the prompt closes.
    public func neverAsk() {
        guard case .prompting(let meeting) = state, meeting.isUnlisted else { return }
        remember(meeting, prompts: false)
        state = .idle
    }

    private func remember(_ meeting: DetectedMeeting, prompts: Bool) {
        var rules = rules()
        if let domain = meeting.domain {
            rules.set(DetectionRule(key: domain, name: domain, prompts: prompts), in: \.sites)
        } else {
            rules.set(DetectionRule(key: meeting.bundleID, name: displayName(of: meeting), prompts: prompts), in: \.apps)
        }
        saveRules(rules)
    }

    /// What the prompt and the recording call a detected call: the platform, the site's domain or
    /// the app's own name; the bundle ID only when the app cannot be found.
    public func displayName(of meeting: DetectedMeeting) -> String {
        meeting.platform?.displayName ?? meeting.domain ?? DetectionPolicy.callApp(meeting.bundleID)?.name
            ?? appName(meeting.bundleID) ?? rules().app(meeting.bundleID)?.name ?? meeting.bundleID
    }

    /// Answers the prompt with "record".
    public func startPrompted() async {
        guard case .prompting(let meeting) = state else { return }
        await begin(RecordingTarget(bundleID: meeting.bundleID, name: displayName(of: meeting), platform: meeting.platform, mode: .online))
    }

    /// Manual recording uses the saved meeting type. `title` names a recording with no detected call.
    public func startNow(title: String) async {
        let mode = recordingMode()
        if mode != .online {
            await startManually(RecordingTarget(bundleID: nil, name: title, platform: nil, mode: mode))
            return
        }
        // A declined call still on the mic is the meeting the user changed their mind about; it is
        // tracked again so its end stops the recording.
        if detected == nil, state.target == nil,
           let call = declined.values.filter({ $0.releasedAt == nil }).map(\.meeting).min(by: { $0.bundleID < $1.bundleID }) {
            declined[call.bundleID] = nil
            detected = call
        }
        if let detected {
            await startManually(RecordingTarget(
                bundleID: detected.bundleID, name: displayName(of: detected), platform: detected.platform))
        } else {
            await startManually(RecordingTarget(bundleID: nil, name: title, platform: nil))
        }
    }

    /// The global shortcut: finishes the recording in progress, otherwise starts one exactly as the
    /// record button does. A meeting waiting at the prompt counts as accepted. While a recording is
    /// starting or stopping a press does nothing, so a double press cannot start a second one.
    public func toggle(title: String) async {
        if state.isCapturing { await stop() } else { await startNow(title: title) }
    }

    /// From the menu, when detection missed the meeting or the user wants another app.
    public func startManually(_ target: RecordingTarget) async {
        switch state {
        case .idle, .prompting, .failed: await begin(target)
        default: return
        }
    }

    // MARK: Recording

    private func begin(_ target: RecordingTarget) async {
        let captureMicrophone = target.mode != .systemOnly
        if captureMicrophone {
            switch permissions.microphone {
            case .notDetermined:
                state = .awaitingMicrophone(target)
                guard await permissions.requestMicrophone() else {
                    state = .failed(.microphoneDenied)
                    return
                }
            case .denied:
                state = .failed(.microphoneDenied)
                return
            case .granted, .unknown:
                break
            }
        }
        let free = availableBytes(recordingsDirectory)
        if let free, free < RecordingStorage.minimumBytes {
            state = .failed(.insufficientSpace)
            return
        }
        state = .starting(target)
        let systemAudio: SystemAudioCapture
        if target.mode == .inPerson { systemAudio = .off }
        else if target.mode == .systemOnly { systemAudio = .allOutput }
        else if let id = target.bundleID { systemAudio = .app(id) }
        else { systemAudio = .automatic(ignoring: Set(rules().apps.filter { !$0.prompts }.map(\.key))) }
        let recordingID = MeetingID()
        let configuration = RecorderConfiguration(
            systemAudio: systemAudio,
            directory: recordingsDirectory.appending(path: recordingID.description),
            title: target.name,
            platform: target.platform, captureMicrophone: captureMicrophone)
        do {
            let session = try await recorder.start(configuration)
            self.session = session
            self.recordingID = recordingID
            meters.reset()
            updateStorage(free)
            privateAssistant = LiveAssistant()
            privateAssistant.context = { [weak self] in
                guard let self else { return "" }
                return self.transcript.conversationBubbles(from: self.captions, recognizing: target.mode != .systemOnly)
                    .map { bubble in
                        switch bubble.speaker {
                        case .me: "Host: " + bubble.text
                        case .unnamed, .person, nil: bubble.speakerNumber.map { "Speaker \($0): " + bubble.text } ?? bubble.text
                        }
                    }.joined(separator: "\n")
            }
            collaboration = makeCollaboration(target.name)
            collaboration?.assistantContext = privateAssistant.context
            if let collaboration {
                collaboration.captionsActive = { [weak captions] in captions?.isActive == true }
                collaboration.captionsPartial = { [weak captions] in captions?.partial ?? "" }
                captions.onFinalized = { [weak collaboration] segment in collaboration?.finalized(segment) }
            }
            state = .recording(target)
            transcript.begin()
            liveTask = Task { [weak self] in
                guard let live = await self?.makeLive(configuration.directory), !Task.isCancelled else {
                    self?.transcript.markUnavailable(.transcription)
                    return
                }
                self?.live = live
                if target.mode == .online {
                    await live.showMicrophonePreview { [weak self] words in
                        await self?.previewMicrophone(words, meeting: recordingID)
                    }
                }
                if await live.canShowTranscript {
                    await live.showTranscript { [weak self] lines, covered in
                        await self?.publishTranscript(lines, covered: covered, for: target, meeting: recordingID)
                    }
                } else {
                    self?.transcript.markUnavailable(.speakers)
                }
                // A slow provider can keep advance() suspended for several seconds.
                // Keep speaker inference on the recorder's clock during that wait.
                let voices = Task { [weak self] in
                    guard await live.canShowTranscript else { return }
                    while !Task.isCancelled, self?.recordingID == recordingID {
                        if self?.captions.status == .live,
                           let turns = await live.captionVoices(mode: target.mode, turns: self?.captions.timedTurns ?? []),
                           !Task.isCancelled, self?.recordingID == recordingID {
                            self?.transcript.previewVoices(turns)
                        }
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    }
                }
                defer { voices.cancel() }
                let interval = await live.pollingInterval
                while !Task.isCancelled {
                    try? await Task.sleep(for: interval)
                    if !Task.isCancelled { await live.advance() }
                }
            }
            startCaptions(session, sampleRate: configuration.sampleRate, meeting: recordingID)
            eventTask = Task { [weak self] in
                for await event in session.events {
                    await self?.apply(event, from: session)
                }
            }
        } catch let error as RecorderError {
            state = .failed(.recorder(error))
        } catch {
            state = .failed(.recorder(.fileSystem(String(describing: error))))
        }
    }

    /// Captions run beside the recording and the batch pieces and never feed either; a caption
    /// failure only shows in `captions.status`.
    private func startCaptions(_ session: any RecordingSession, sampleRate: Int, meeting: MeetingID) {
        captions.clear()
        lastCaptionCoverage = nil
        let timer = CaptionTimer()
        captions.timer = timer
        captionTask = Task { [weak self] in
            guard let self else { return }
            timer.log("caption_make_started")
            let made = await self.makeCaptions(self.captions, meeting)
            timer.log(made == nil ? "caption_make_returned_nil" : "caption_make_returned_stream")
            guard let stream = made, !Task.isCancelled else { return }
            let audio = await session.audioStream()
            guard !Task.isCancelled, self.recordingID == meeting else {
                await stream.stop()
                return
            }
            self.captionStream = stream
            await stream.start(audio: audio, sampleRate: sampleRate)
            if case .paused = self.state { await stream.pause() }
        }
    }

    private func stopCaptions(_ session: any RecordingSession, savedMeeting: MeetingID? = nil) async {
        captionTask?.cancel()
        captionTask = nil
        let stream = captionStream
        captionStream = nil
        if let stream {
            await stream.stop(retainingLeaseFor: savedMeeting, snapshot: await session.captionSnapshot)
            lastCaptionCoverage = await stream.coverage
        }
        captions.clear()
    }

    private func updateStorage(_ free: Int64?) {
        nextStorageCheck = now().addingTimeInterval(15)
        guard let free else { return }
        let low = free < RecordingStorage.warningBytes
        if low != meters.lowStorage {
            meters.lowStorage = low
            Self.logger.notice("event=recording_storage low=\(low, privacy: .public) free_bytes=\(free, privacy: .public)")
        }
    }

    private func apply(_ event: RecorderEvent, from session: any RecordingSession) async {
        switch event {
        case .levels(let levels):
            if now() >= nextStorageCheck { updateStorage(availableBytes(recordingsDirectory)) }
            meters.me = levels.me
            meters.remote = levels.remote
            if levels.remote.peak > 0 { meters.remoteSilentWhilePlaying = false }
            meters.elapsed = await session.elapsed
        case .remoteSilentWhileTargetPlaying:
            meters.remoteSilentWhilePlaying = true
        case .writeFailed:
            if !meters.writeFailed {
                meters.writeFailed = true
                updateStorage(availableBytes(recordingsDirectory))
                Self.logger.error("event=recording_write_failed")
            }
        case .microphoneSwitched, .captureRestarted, .audioDropped, .targetProcessesChanged, .systemAudioLocked:
            break
        }
    }

    private func beginCountdown(_ target: RecordingTarget) {
        let resumeTo = state
        let seconds = Double(endCountdown.components.seconds) + Double(endCountdown.components.attoseconds) / 1e18
        state = .endingSoon(target, deadline: now().addingTimeInterval(seconds))
        let task = Task { [weak self, endCountdown] in
            try? await Task.sleep(for: endCountdown)
            guard !Task.isCancelled, let self, case .endingSoon = self.state else { return }
            await self.stop()
        }
        countdown = (task, resumeTo)
    }

    /// Answers the end-of-meeting countdown with "keep recording".
    public func keepRecording() async {
        guard case .endingSoon = state, let countdown else { return }
        countdown.task.cancel()
        self.countdown = nil
        state = countdown.resumeTo
    }

    public func pause() async {
        guard case .recording(let target) = state, let session else { return }
        await session.pause()
        state = .paused(target)
        transcript.pause()
        await captionStream?.pause(snapshot: await session.captionSnapshot)
    }

    public func resume() async {
        guard case .paused(let target) = state, let session else { return }
        await captionStream?.resume()
        guard case .paused = state, self.session === session else { return }
        await session.resume()
        meters.remoteSilentWhilePlaying = false
        state = .recording(target)
        transcript.resume()
    }

    public func markHighlight() async {
        guard state.isCapturing, let session, (try? await session.markHighlight()) != nil else { return }
        meters.highlightCount += 1
    }

    public private(set) var privateAssistant = LiveAssistant()
    public var liveAssistant: LiveAssistant { collaboration?.assistant ?? privateAssistant }

    public private(set) var lastSavedMeeting: MeetingID?

    func signOutOfCollaboration() async {
        await collaboration?.signOut()
        await closingCollaboration?.value
    }

    func endCollaboration() -> Task<Void, Never>? {
        captions.onFinalized = nil
        if let ending = collaboration?.end() {
            let previous = closingCollaboration
            closingCollaboration = Task { await previous?.value; await ending.value }
        }
        collaboration = nil
        return closingCollaboration
    }

    private func previewMicrophone(_ words: [TimedWord], meeting: MeetingID) {
        guard recordingID == meeting, state.isCapturing else { return }
        transcript.appendMicrophone(words)
    }

    private func publishTranscript(_ lines: [LiveTranscriptLine], covered: TimeInterval, for target: RecordingTarget, meeting: MeetingID) {
        guard recordingID == meeting, state.isCapturing else { return }
        transcript.publish(lines, covered: covered, captionsAreRemote: target.mode == .systemOnly)
    }

    /// Finishes both tracks, moves them into the library and hands the meeting to processing.
    public func stop() async {
        await stop(waitForProcessing: true)
    }

    /// A remote stop is acknowledged after saving and enqueueing. The relay must stay
    /// available for status requests while other recordings are still being processed.
    func stop(waitForProcessing: Bool) async {
        guard state.isCapturing, let target = state.target, let session, let recordingID else { return }
        let started = ContinuousClock.now
        countdown?.task.cancel()
        countdown = nil
        state = .stopping(target)
        let room = collaboration?.meetingRoom
        privateAssistant.stop()
        privateAssistant = LiveAssistant()
        let closingCollaboration = endCollaboration()
        eventTask?.cancel()
        eventTask = nil
        meters.lowStorage = false
        meters.writeFailed = false
        liveTask?.cancel()
        liveTask = nil
        let live = self.live
        self.live = nil
        transcript.clear()
        self.session = nil
        self.recordingID = nil
        captionTask?.cancel()
        await captionStream?.freeze()
        await live?.prepareForMove()
        let id: MeetingID
        do {
            let recording = try await session.stop()
            id = try await library.create(recording, room: room, id: recordingID).id
            try? FileManager.default.removeItem(at: recording.micTrack.deletingLastPathComponent())
        } catch {
            await stopCaptions(session)
            await live?.discard()
            state = .failed(.saveFailed(String(describing: error)))
            return
        }
        await stopCaptions(session, savedMeeting: id)
        let job = enqueueRecording(id, live)
        lastSavedMeeting = id
        state = .idle
        guard waitForProcessing else { return }
        await closingCollaboration?.value
        await job?.value
        let elapsed = started.duration(to: .now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        Self.logger.info("event=stop_to_processing_return elapsed_seconds=\(seconds, privacy: .public) live_enabled=\(live != nil, privacy: .public)")
    }

    public func liveProgress() async -> LiveProcessingProgress? {
        await live?.progress()
    }

    public func acknowledgeFailure() {
        if case .failed = state { state = .idle }
    }
}
