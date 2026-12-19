import Foundation
import MM2TCore
import MM2TProviders
import OSLog

/// Timing diagnostics for the start of a recording's captions, measured from the moment it asked for them.
struct CaptionTimer: Sendable {
    private static let logger = Logger(subsystem: "dev.mm2t.app", category: "Captions")
    private let start = ContinuousClock.now

    func log(_ event: String) {
        let elapsed = start.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        Self.logger.notice("event=\(event, privacy: .public) elapsed_seconds=\(seconds, privacy: .public)")
    }
}

/// Streams the recording's selected caption track to a streaming speech service and hands what comes back to
/// `LiveCaptions`. Runs beside the recording and never touches it: a failure here only changes the
/// caption status.
public actor CaptionStream {
    private static let logger = Logger(subsystem: "dev.mm2t.app", category: "Captions")
    /// Waits before each reconnect in a row; the last repeats.
    static let backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10)]
    /// Audio leaves in chunks of 100 to 250 ms.
    static let minimumChunk: TimeInterval = 0.1
    static let maximumChunk: TimeInterval = 0.25

    private let provider: any StreamingTranscriptionProvider
    private let languageCode: String?
    private let hints: [String]
    private let captions: LiveCaptions
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private let retainHostedLease: @MainActor @Sendable () -> Bool

    private var sampleRate = 16_000
    private var audioTask: Task<Void, Never>?
    private var runTask: Task<Void, Never>?
    private var connection: (any StreamingTranscriptionSession)?
    /// Bumped by every pause, resume and stop, so a session opened for an earlier one is closed unused.
    private var generation = 0
    private var isPaused = false
    private var isStopped = false
    private var failures = 0
    private var sending = false
    private var sentAudio = false
    private var flushPending = false
    private var sessionNumber = 0
    private var waitingForClose = false
    private var pending: ArraySlice<Float> = []
    private var receivedFrames = 0

    public init(provider: any StreamingTranscriptionProvider, languageCode: String?, hints: [String],
                captions: LiveCaptions, retainHostedLease: @escaping @MainActor @Sendable () -> Bool = { false },
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.provider = provider
        self.languageCode = languageCode
        self.hints = hints
        self.captions = captions
        self.now = now
        self.sleep = sleep
        self.retainHostedLease = retainHostedLease
    }

    /// Starts reading `audio` (mono samples at `sampleRate`) and opens the first session.
    public func start(audio: AsyncStream<[Float]>, sampleRate: Int) async {
        guard !isStopped, audioTask == nil else { return }
        self.sampleRate = sampleRate
        await captions.set(.connecting)
        guard !isStopped else { return }
        audioTask = Task { [weak self] in
            for await samples in audio {
                await self?.feed(samples)
            }
        }
        connect()
    }

    /// The recording paused: the session closes, since every second streamed is billed.
    public func pause() async {
        guard !isStopped, !isPaused else { return }
        isPaused = true
        await disconnect()
        guard !isStopped else { return }
        await captions.settlePartial()
    }

    public func resume() async {
        guard !isStopped, isPaused else { return }
        isPaused = false
        failures = 0
        await captions.set(.connecting)
        guard !isStopped else { return }
        connect()
    }

    /// The recording stopped: the session closes and every caption is cleared.
    public func stop(retainingLeaseFor savedMeeting: MeetingID? = nil) async {
        guard !isStopped else { return }
        isStopped = true
        audioTask?.cancel()
        audioTask = nil
        let open = disconnectSession()
        await captions.clear()
        let meeting = await retainHostedLease() ? savedMeeting : nil
        if let open { Task { await open.discard() } }
        await provider.stop(retainingLeaseFor: meeting)
    }

    // MARK: Session

    private func connect() {
        generation += 1
        let current = generation
        runTask?.cancel()
        runTask = Task { [weak self] in await self?.run(current) }
    }

    private func disconnect() async {
        await disconnectSession()?.close()
    }

    private func disconnectSession() -> (any StreamingTranscriptionSession)? {
        generation += 1
        runTask?.cancel()
        runTask = nil
        sending = false
        flushPending = false
        pending = []
        defer { connection = nil }
        return connection
    }

    private func isCurrent(_ run: Int) -> Bool {
        run == generation && !isPaused && !isStopped && !Task.isCancelled
    }

    /// Opens sessions until one fails for a reason a new session cannot fix, or the run is superseded.
    private func run(_ run: Int) async {
        while isCurrent(run) {
            if failures > 0 {
                do { try await sleep(Self.backoff[min(failures, Self.backoff.count) - 1]) } catch { return }
                guard isCurrent(run) else { return }
            }
            var plannedHandoff = false
            do {
                let previous = await captions.segments.last?.text
                let request = StreamingTranscriptionRequest(
                    languageCode: languageCode, hints: hints, sampleRate: sampleRate, previousText: previous,
                    recordingOffsetMs: (receivedFrames - pending.count) * 1000 / sampleRate)
                let session: any StreamingTranscriptionSession
                let isLocal: Bool
                if let chain = provider as? StreamingTranscriptionChain {
                    let opened = try await chain.openWithSource(request)
                    session = opened.session
                    isLocal = opened.source == .local
                    await captions.timer?.log("caption_source_\(opened.source.rawValue)")
                } else {
                    session = try await provider.open(request)
                    isLocal = false
                }
                guard isCurrent(run) else {
                    if isStopped { await session.discard() } else { await session.close() }
                    return
                }
                let opened = now()
                let rotating = session is any RotatingCaptionSession
                if rotating {
                    trimBuffer(seconds: 15)
                } else if !isLocal {
                    pending = []
                }
                let offset = Double(receivedFrames - pending.count) / Double(sampleRate)
                sessionNumber += 1
                waitingForClose = false
                connection = session
                flushPending = !pending.isEmpty
                if flushPending { Task { await self.drain(run) } }
                await captions.set(.live)
                let timer = await captions.timer
                timer?.log("caption_session_opened")
                var firstEvent = true
                for try await event in session.events {
                    guard isCurrent(run) else { return }
                    failures = 0
                    if firstEvent { firstEvent = false; timer?.log("caption_first_event") }
                    await captions.receive(event, offset: offset, session: sessionNumber)
                }
                plannedHandoff = rotating && opened.duration(to: now()) >= .seconds(30)
                Self.logger.info("event=captions_session_closed")
            } catch StreamingTranscriptionAvailability.ineligible {
                guard isCurrent(run) else { return }
                runTask = nil
                pending = []
                await captions.set(.off)
                return
            } catch TranscriptionError.failed(let reason) {
                guard isCurrent(run) else { return }
                Self.logger.error("event=captions_unavailable")
                await disconnect()
                guard !isStopped else { return }
                await captions.set(.unavailable(reason))
                return
            } catch {
                guard isCurrent(run) else { return }
                Self.logger.info("event=captions_session_failed")
            }
            guard isCurrent(run) else { return }
            let lost = connection
            connection = nil
            if let lost, !(lost is any RotatingCaptionSession) { pending = [] }
            trimBuffer()
            await lost?.close()
            guard isCurrent(run) else { return }
            if plannedHandoff {
                failures = 0
                continue
            }
            failures += 1
            await captions.set(.reconnecting)
        }
    }

    // MARK: Audio

    func feed(_ samples: [Float]) async {
        guard runTask != nil, !isPaused, !isStopped else { return }
        receivedFrames += samples.count
        pending += samples
        guard connection != nil, !waitingForClose else {
            // Core ML can take longer than a socket rotation to cold-load. At 16 kHz
            // one minute of mono Float samples occupies about 3.8 MB.
            trimBuffer(seconds: sessionNumber == 0 ? 60 : 15)
            return
        }
        await drain(generation)
    }

    private func trimBuffer(seconds: Int = 15) {
        let excess = pending.count - seconds * sampleRate
        if excess > 0 { pending.removeFirst(excess) }
    }

    /// Only one sender owns the FIFO across actor suspensions, including during a session change.
    private func drain(_ run: Int) async {
        guard isCurrent(run), !sending else { return }
        sending = true
        defer { if generation == run { sending = false } }
        let minimum = max(1, Int(Double(sampleRate) * Self.minimumChunk))
        let maximum = max(1, Int(Double(sampleRate) * Self.maximumChunk))
        while isCurrent(run), !waitingForClose, let session = connection, !pending.isEmpty,
              flushPending || pending.count >= minimum {
            let number = sessionNumber
            let chunk = Array(pending.prefix(maximum))
            pending.removeFirst(chunk.count)
            if pending.isEmpty { flushPending = false }
            do {
                if !sentAudio { sentAudio = true; await captions.timer?.log("caption_first_audio_sent") }
                try await session.send(chunk)
            } catch is CaptionSessionClosing {
                guard isCurrent(run), runTask != nil else { return }
                // The old socket can still be waiting for its final tokens after it stops accepting audio.
                if number == sessionNumber {
                    waitingForClose = true
                } else if let connection, !(connection is any RotatingCaptionSession) {
                    continue
                }
                pending.insert(contentsOf: chunk, at: pending.startIndex)
                trimBuffer()
                flushPending = true
            } catch {
                guard isCurrent(run) else { return }
                if number == sessionNumber, connection != nil {
                    waitingForClose = true
                    if !(session is any RotatingCaptionSession) { pending = [] }
                }
                await session.close()
            }
        }
    }
}
