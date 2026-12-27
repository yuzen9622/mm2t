import CoreAudio
import Foundation
import MM2TCore
import os

public enum SystemAudioCapture: Sendable, Equatable {
    /// No process tap; the remote track is written as silence.
    case off
    /// All system output, excluding the recorder and audio relays.
    case allOutput
    /// A detected meeting app, including the whole browser for a web call.
    case app(String)
    /// Follow apps holding the microphone, except for bundle IDs silenced in detection rules.
    case automatic(ignoring: Set<String>)

    public var appBundleID: String? {
        if case .app(let id) = self { return id }
        return nil
    }
}

public struct RecorderConfiguration: Sendable {
    public var systemAudio: SystemAudioCapture
    /// A fresh directory for this session; `mic.wav`, `remote.wav` and `session.json` go here.
    public var directory: URL
    public var title: String
    public var platform: MeetingPlatform?
    /// Both tracks are written at this rate, mono 16-bit.
    public var sampleRate: Int
    /// false leaves the mic track silent (same length) and skips the microphone permission; for
    /// remote-only recording and the probe's tap self-test.
    public var captureMicrophone: Bool

    public init(systemAudio: SystemAudioCapture, directory: URL, title: String,
                platform: MeetingPlatform? = nil, sampleRate: Int = 16_000, captureMicrophone: Bool = true) {
        self.systemAudio = systemAudio
        self.directory = directory
        self.title = title
        self.platform = platform
        self.sampleRate = sampleRate
        self.captureMicrophone = captureMicrophone
    }
}

public enum RecorderError: Error, Equatable, Sendable {
    /// The UI should explain and link to `SettingsPane.microphone`.
    case microphoneAccessDenied
    /// Run onboarding (`Permissions.requestMicrophone()`) before recording.
    case microphoneAccessNotDetermined
    case noInputDevice
    /// Creating the process tap failed.
    case systemAudioCaptureUnavailable(CoreAudioError)
    case microphoneCaptureFailed(CoreAudioError)
    case directoryNotEmpty(URL)
    case fileSystem(String)
    case alreadyStopped

    public var settingsPane: SettingsPane? {
        switch self {
        case .microphoneAccessDenied, .microphoneAccessNotDetermined: .microphone
        case .systemAudioCaptureUnavailable: .systemAudio
        default: nil
        }
    }
}

public enum RecorderEvent: Sendable, Equatable {
    /// About 20 times a second.
    case levels(TrackLevels)
    /// The remote track has been exact digital silence for several seconds while the target app is
    /// outputting audio. That is how a missing system-audio-capture permission shows up, because a
    /// denied tap delivers zeros instead of failing. Sent once per silent stretch.
    case remoteSilentWhileTargetPlaying
    case microphoneSwitched(deviceName: String)
    /// A capture stalled (sleep, device removed) and was rebuilt; the gap is silence in the file.
    case captureRestarted(Track, reason: String)
    case audioDropped(Track, frames: Int)
    /// Flushing to disk failed (disk full, volume removed); capture continues and retries each second.
    case writeFailed(String)
    case targetProcessesChanged(count: Int)
    case systemAudioLocked(bundleIDs: [String])
}

/// Records the microphone and one app's audio into two time-aligned WAV tracks.
///
/// Audio flows IO thread -> `CaptureRing` -> this actor, which every 50 ms drains both rings
/// through the shared `RecordingTimeline`, writes, and publishes levels.
public actor AudioRecorder {
    public nonisolated let events: AsyncStream<RecorderEvent>
    public nonisolated let configuration: RecorderConfiguration
    private let continuation: AsyncStream<RecorderEvent>.Continuation

    private var timeline: RecordingTimeline
    private var manifest: RecordingManifest
    private let mic: TrackPipeline
    private let remote: TrackPipeline
    private var micIO: DeviceIO?
    private var micListeners: [PropertyListener] = []
    private var locked: Set<String> = []
    private var tap: ProcessTap?
    private var tapIO: DeviceIO?
    private var systemListeners: [PropertyListener] = []
    private let listenerQueue = DispatchQueue(label: "mm2t.recorder.listeners")
    private var drainTask: Task<Void, Never>?
    // Core Audio delivers callbacks in order on listenerQueue. Keep them there until the
    // recorder drains them, including callbacks already queued when stop() is called.
    private let pendingOutputs = OSAllocatedUnfairLock(initialState: [(Double, AudioObjectID?)]())
    private var outputDevice: AudioObjectID?
    private var outputChanges: [TimeInterval] = []
    private var outputChangesDirty = false
    private var lastFlush = 0.0
    private var micStartedAt = 0.0
    private var tapStartedAt = 0.0
    private var remoteSilentSince: Double?
    private var reportedSilence = false
    private var mixesCaptionTracks: Bool { configuration.captureMicrophone && configuration.systemAudio != .off }
    private var captionPipeline: TrackPipeline { configuration.systemAudio == .off ? mic : remote }

    private var captionSource = CaptionSourceSnapshot()
    public var captionSnapshot: CaptionSourceSnapshot { captionSource }

    private var liveAudio: (continuation: AsyncStream<CaptionAudioChunk>.Continuation, id: UUID)?

    static let stallTimeout = 2.0
    static let silenceTimeout = 6.0
    /// Audio younger than this may still be in flight from the IO thread, so gap padding stops short of it.
    static let captureLatencyMargin = 0.5

    /// Starts both captures. Throws `RecorderError` with a settings pane for permission problems.
    public static func start(_ configuration: RecorderConfiguration) async throws -> AudioRecorder {
        if configuration.captureMicrophone {
            switch Permissions.microphone {
            case .denied: throw RecorderError.microphoneAccessDenied
            case .notDetermined: throw RecorderError.microphoneAccessNotDetermined
            case .granted, .unknown: break
            }
        }
        let recorder = try AudioRecorder(configuration)
        do {
            try await recorder.begin()
        } catch {
            try? FileManager.default.removeItem(at: configuration.directory)
            throw error
        }
        return recorder
    }

    private init(_ configuration: RecorderConfiguration) throws {
        self.configuration = configuration
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        let files = FileManager.default
        let directory = configuration.directory
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            guard try files.contentsOfDirectory(atPath: directory.path).isEmpty else {
                throw RecorderError.directoryNotEmpty(directory)
            }
            manifest = RecordingManifest(title: configuration.title, startedAt: Date(),
                                         platform: configuration.platform, targetBundleID: configuration.systemAudio.appBundleID)
            try manifest.write(to: directory)
            mic = try TrackPipeline(track: .me, url: directory.appending(path: RecordingManifest.micFile), sampleRate: configuration.sampleRate)
            remote = try TrackPipeline(track: .remote, url: directory.appending(path: RecordingManifest.remoteFile), sampleRate: configuration.sampleRate)
        } catch let error as RecorderError {
            throw error
        } catch {
            throw RecorderError.fileSystem(error.localizedDescription)
        }
        timeline = RecordingTimeline(startedAt: HostTime.now)
    }

    private func begin() throws {
        do {
            if configuration.systemAudio != .off { try startTap() }
        } catch let error as CoreAudioError {
            throw RecorderError.systemAudioCaptureUnavailable(error)
        }
        do {
            if configuration.captureMicrophone { try startMicrophone() }
        } catch let error as CoreAudioError {
            stopCaptures()
            throw RecorderError.microphoneCaptureFailed(error)
        } catch {
            stopCaptures()
            throw error
        }
        let queue = listenerQueue
        do {
            if configuration.captureMicrophone {
                systemListeners.append(try PropertyListener(systemObject, kAudioHardwarePropertyDefaultInputDevice, queue: queue) { [weak self] in
                    Task { await self?.restartMicrophone(reason: "default input changed") }
                })
            }
            if configuration.captureMicrophone && configuration.systemAudio != .off {
                outputDevice = try? AudioDevices.defaultOutput()
                systemListeners.append(try PropertyListener(systemObject, kAudioHardwarePropertyDefaultOutputDevice, queue: queue) { [pendingOutputs] in
                    let time = HostTime.now
                    let device = try? AudioDevices.defaultOutput()
                    pendingOutputs.withLock { $0.append((time, device)) }
                })
            }
            if configuration.systemAudio != .off {
                systemListeners.append(try PropertyListener(systemObject, kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in
                    Task { await self?.refreshTapProcesses() }
                })
            }
        } catch {
            stopCaptures()
            throw error
        }
        timeline = RecordingTimeline(startedAt: HostTime.now)
        lastFlush = HostTime.now
        drainTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func flushOutputChanges() throws {
        let pending = pendingOutputs.withLock { events in
            let pending = events
            events.removeAll(keepingCapacity: true)
            return pending
        }
        for (time, device) in pending where device != outputDevice {
            outputDevice = device
            let position = timeline.elapsed(at: time)
            if position != outputChanges.last {
                outputChanges.append(position)
                outputChangesDirty = true
            }
        }
        guard outputChangesDirty else { return }
        try OutputRouteChanges.write(outputChanges, beside: configuration.directory.appending(path: RecordingManifest.micFile))
        outputChangesDirty = false
    }

    public var state: RecordingTimeline.State { timeline.state }

    /// Mono audio from the caption track. A new listener replaces the previous one.
    public func audioStream() -> AsyncStream<CaptionAudioChunk> {
        liveAudio?.continuation.finish()
        let (stream, continuation) = AsyncStream.makeStream(of: CaptionAudioChunk.self, bufferingPolicy: .bufferingNewest(100))
        guard timeline.state != .stopped else {
            continuation.finish()
            return stream
        }
        captionSource = CaptionSourceSnapshot(end: captionPipeline.writer.framesAppended)
        captionPipeline.setTapping(true, reportPadding: configuration.captureMicrophone || configuration.systemAudio != .off)
        if mixesCaptionTracks { mic.setTapping(true) }
        let id = UUID()
        liveAudio = (continuation, id)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.endAudioStream(id) }
        }
        return stream
    }

    private func endAudioStream(_ id: UUID) {
        guard liveAudio?.id == id else { return }
        liveAudio = nil
        captionPipeline.setTapping(false)
        if mixesCaptionTracks { mic.setTapping(false) }
    }

    private func publishLiveAudio() {
        guard let liveAudio else { return }
        guard let chunk = CaptionAudio.take(from: captionPipeline, mixing: mixesCaptionTracks ? mic : nil) else { return }
        if configuration.captureMicrophone { captionSource.microphonePadding = mic.capturePadding }
        if configuration.systemAudio != .off { captionSource.systemPadding = remote.capturePadding }
        captionSource.publish(chunk, to: liveAudio.continuation)
    }

    /// Recorded seconds so far, paused time excluded; what the capsule's clock shows.
    public var elapsed: TimeInterval { timeline.elapsed(at: HostTime.now) }

    public func pause() {
        timeline.pause(at: HostTime.now)
    }

    public func resume() {
        timeline.resume(at: HostTime.now)
    }

    /// Marks the current recording time and persists it immediately.
    @discardableResult
    public func markHighlight() throws -> Highlight {
        guard timeline.state != .stopped else { throw RecorderError.alreadyStopped }
        let time = timeline.elapsed(at: HostTime.now)
        manifest.highlights.append(time)
        try writeManifest()
        return Highlight(time: time)
    }

    /// Stops capture, finishes both files to the same length and returns what `MeetingLibrary.create` takes.
    public func stop() throws -> Recording {
        guard timeline.state != .stopped else { throw RecorderError.alreadyStopped }
        let now = HostTime.now
        stopCaptures()
        listenerQueue.sync {}
        timeline.stop(at: now)
        drainTask?.cancel()
        drainTask = nil
        mic.drain(timeline)
        remote.drain(timeline)
        publishLiveAudio()
        let duration = timeline.elapsed(at: now)
        // Alignment tolerates small callback jitter, so a track may already reach past the clock.
        let fileDuration = max(duration, Double(max(mic.writer.framesAppended, remote.writer.framesAppended)) / Double(configuration.sampleRate))
        do {
            try flushOutputChanges()
            try mic.finish(duration: fileDuration)
            try remote.finish(duration: fileDuration)
        } catch {
            throw RecorderError.fileSystem(error.localizedDescription)
        }
        manifest.duration = duration
        liveAudio?.continuation.finish()
        liveAudio = nil
        try writeManifest()
        continuation.finish()
        return manifest.recording(in: configuration.directory, duration: duration)
    }

    // MARK: Draining

    private func tick() {
        guard timeline.state != .stopped else { return }
        let now = HostTime.now
        do { try flushOutputChanges() } catch { continuation.yield(.writeFailed(error.localizedDescription)) }
        mic.drain(timeline)
        remote.drain(timeline)
        for pipeline in [mic, remote] {
            let dropped = pipeline.ring.takeDroppedFrames()
            if dropped > 0 { continuation.yield(.audioDropped(pipeline.track, frames: dropped)) }
        }
        let remoteLevel = remote.takeLevel()
        continuation.yield(.levels(TrackLevels(me: mic.takeLevel(), remote: remoteLevel)))
        if now - lastFlush >= 1 {
            lastFlush = now
            if case .automatic = configuration.systemAudio { refreshTapProcesses() }
            let settled = timeline.elapsed(at: now) - Self.captureLatencyMargin
            mic.padSilence(upTo: settled)
            remote.padSilence(upTo: settled)
            do {
                try mic.writer.flush()
                try remote.writer.flush()
            } catch {
                continuation.yield(.writeFailed(error.localizedDescription))
            }
        }
        if configuration.systemAudio == .off {
            remote.padSilence(upTo: Double(mic.writer.framesAppended) / Double(configuration.sampleRate))
        }
        publishLiveAudio()
        watchForStalls(now: now)
        watchForSilence(remoteLevel, now: now)
    }

    private func watchForStalls(now: Double) {
        guard timeline.state == .recording else { return }
        if configuration.captureMicrophone, isStalled(mic.ring, since: micStartedAt, now: now) {
            restartMicrophone(reason: "no microphone audio for \(Self.stallTimeout) s")
        }
        if configuration.systemAudio != .off, isStalled(remote.ring, since: tapStartedAt, now: now) {
            restartTap(reason: "no tap audio for \(Self.stallTimeout) s")
        }
    }

    /// Measured from the later of the last IO callback and the last (re)start, so a failing
    /// restart is retried every `stallTimeout` rather than on every tick.
    private func isStalled(_ ring: CaptureRing, since started: Double, now: Double) -> Bool {
        let last = ring.lastHostTime
        return now - max(started, last == 0 ? 0 : HostTime.seconds(last)) > Self.stallTimeout
    }

    private func watchForSilence(_ level: AudioLevel, now: Double) {
        // Recording the whole Mac, silence only means nothing is playing; some app always holds an
        // output stream open, so "the target is playing" proves nothing there.
        guard configuration.systemAudio.appBundleID != nil || !locked.isEmpty else { return }
        guard level.peak == 0 else {
            remoteSilentSince = nil
            reportedSilence = false
            return
        }
        let since = remoteSilentSince ?? now
        remoteSilentSince = since
        guard !reportedSilence, now - since > Self.silenceTimeout else { return }
        let playing = (try? AudioProcesses.list())?
            .contains { $0.isRunningOutput && isTapped($0.ownerBundleID) } ?? false
        if playing {
            reportedSilence = true
            continuation.yield(.remoteSilentWhileTargetPlaying)
        } else {
            remoteSilentSince = now
        }
    }

    // MARK: Captures

    private func startTap() throws {
        let tap = try ProcessTap(scope: tapScope())
        let io = try DeviceIO(device: tap.aggregateID, ring: remote.ring)
        try io.start()
        self.tap = tap
        tapIO = io
        tapStartedAt = HostTime.now
    }

    private func restartTap(reason: String) {
        guard timeline.state != .stopped else { return }
        stopTap()
        tapStartedAt = HostTime.now
        do {
            try startTap()
            continuation.yield(.captureRestarted(.remote, reason: reason))
        } catch {
            continuation.yield(.captureRestarted(.remote, reason: "\(reason); rebuild failed: \(error)"))
        }
    }

    private func tapScope() throws -> TapScope {
        switch configuration.systemAudio {
        case .off:
            return .only([])
        case .allOutput:
            return TapScope.recording(targetBundleID: nil, ownBundleID: Bundle.main.bundleIdentifier,
                                      processes: try AudioProcesses.list())
        case .app(let id):
            return TapScope.recording(targetBundleID: id, ownBundleID: Bundle.main.bundleIdentifier,
                                      processes: try AudioProcesses.list())
        case .automatic(let ignoring):
            let result = TapScope.automatic(ownBundleID: Bundle.main.bundleIdentifier, ignoring: ignoring,
                                            locked: locked, processes: try AudioProcesses.list())
            let firstLock = locked.isEmpty && !result.locked.isEmpty
            locked = result.locked
            if firstLock {
                let bundleIDs = locked.sorted()
                manifest.targetBundleID = bundleIDs.first
                do { try writeManifest() } catch { continuation.yield(.writeFailed(error.localizedDescription)) }
                continuation.yield(.systemAudioLocked(bundleIDs: bundleIDs))
            }
            return result.scope
        }
    }

    private func isTapped(_ owner: String?) -> Bool {
        guard let owner else { return false }
        return owner == configuration.systemAudio.appBundleID || locked.contains(owner)
    }

    private func stopTap() {
        tapIO?.stop()
        tapIO = nil
        tap?.destroy()
        tap = nil
    }

    private func refreshTapProcesses() {
        guard let tap, timeline.state != .stopped,
              let scope = try? tapScope(), scope != tap.scope else { return }
        do {
            try tap.setScope(scope)
            continuation.yield(.targetProcessesChanged(count: scope.processes.count))
        } catch {
            continuation.yield(.captureRestarted(.remote, reason: "tap update failed: \(error)"))
        }
    }

    private func startMicrophone() throws {
        let device = try AudioDevices.defaultInput()
        let io = try DeviceIO(device: device, ring: mic.ring)
        try io.start()
        micIO = io
        micStartedAt = HostTime.now
        micListeners = [
            try PropertyListener(device, kAudioDevicePropertyNominalSampleRate, queue: listenerQueue) { [weak self] in
                Task { await self?.restartMicrophone(reason: "sample rate changed") }
            },
        ]
    }

    private func restartMicrophone(reason: String) {
        guard configuration.captureMicrophone, timeline.state != .stopped else { return }
        micListeners.forEach { $0.remove() }
        micIO?.stop()
        micIO = nil
        micStartedAt = HostTime.now
        do {
            try startMicrophone()
            continuation.yield(.microphoneSwitched(deviceName: AudioDevices.name(micIO!.device)))
        } catch {
            continuation.yield(.captureRestarted(.me, reason: "\(reason); restart failed: \(error)"))
        }
    }

    private func stopCaptures() {
        systemListeners.forEach { $0.remove() }
        micListeners.forEach { $0.remove() }
        micIO?.stop()
        micIO = nil
        stopTap()
    }

    private func writeManifest() throws {
        do {
            try manifest.write(to: configuration.directory)
        } catch {
            throw RecorderError.fileSystem(error.localizedDescription)
        }
    }
}

extension CaptionSourceSnapshot {
    mutating func publish(_ chunk: CaptionAudioChunk, to sink: AsyncStream<CaptionAudioChunk>.Continuation) {
        end = chunk.range.upperBound
        if case .dropped(let old) = sink.yield(chunk) {
            dropped.insert(integersIn: old.range)
        }
    }
}

public enum CaptionAudio {
    static func take(from track: TrackPipeline, mixing mic: TrackPipeline?) -> CaptionAudioChunk? {
        guard let mic else {
            guard let chunk = track.takeWritten(), !chunk.samples.isEmpty else { return nil }
            let frames = IndexSet(integersIn: chunk.start..<(chunk.start + chunk.samples.count))
            return .init(start: chunk.start, samples: chunk.samples, unavailable: track.capturePadding.intersection(frames))
        }
        let end = min(mic.writer.framesAppended, track.writer.framesAppended)
        guard let left = mic.takeWritten(through: end), let right = track.takeWritten(through: end) else { return nil }
        let start = max(left.start, right.start)
        guard end > start else { return nil }
        let samples = mix(left.samples.suffix(end - start), right.samples.suffix(end - start))
        let frames = IndexSet(integersIn: start..<end)
        let gaps = mic.capturePadding.intersection(frames).union(track.capturePadding.intersection(frames))
        return .init(start: start, samples: samples, unavailable: gaps)
    }

    public static func mix(_ mic: ArraySlice<Float>, _ remote: ArraySlice<Float>) -> [Float] {
        zip(mic, remote).map { max(-1, min(1, $0 + $1)) }
    }
}
