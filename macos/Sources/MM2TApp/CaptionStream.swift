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
    private var sender: UUID?
    private var closingTimeout: Task<Void, Never>?
    private struct Reservation {
        let connection: Int
        let chunk: CaptionAudioChunk
        var clock: CaptionTimeline
        var events: [StreamingTranscriptEvent] = []
        var evidence = false
    }
    private var inFlight: Reservation?
    private var clock = CaptionTimeline()
    private var receivedFrames = 0
    private(set) var coverage = CaptionCoverage()
    private var sourceEnd = 0
    private var lastChunk: CaptionAudioChunk?
    private var accepting = true
    private var stoppedAt: Int?
    private var isLocalSession = false
    private let closeGrace: Duration
    private var sentAudio = false
    private var flushPending = false
    private var sessionNumber = 0
    private var waitingForClose = false
    private var pending = CaptionQueue()
    var queuedFrames: Int { pending.count }
    var bufferedResponses: Int { inFlight?.events.count ?? 0 }
    var submittedFrames: Int { clock.wireEnd }

    public init(provider: any StreamingTranscriptionProvider, languageCode: String?, hints: [String],
                captions: LiveCaptions, retainHostedLease: @escaping @MainActor @Sendable () -> Bool = { false },
                closeGrace: Duration = .seconds(5),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.closeGrace = closeGrace
        self.provider = provider
        self.languageCode = languageCode
        self.hints = hints
        self.captions = captions
        self.now = now
        self.sleep = sleep
        self.retainHostedLease = retainHostedLease
    }

    /// Starts reading `audio` (mono samples at `sampleRate`) and opens the first session.
    public func start(audio: AsyncStream<CaptionAudioChunk>, sampleRate: Int, expectedStart: Int = 0) async {
        guard accepting, !isStopped, audioTask == nil else { return }
        guard sampleRate > 0, expectedStart >= 0 else { return }
        self.sampleRate = sampleRate
        sourceEnd = expectedStart
        await captions.set(.connecting)
        guard accepting, !isStopped else { return }
        audioTask = Task { [weak self] in
            for await chunk in audio {
                await self?.enqueue(chunk)
            }
        }
        connect()
    }

    /// The recording paused: the session closes, since every second streamed is billed.
    public func pause(snapshot: CaptionSourceSnapshot? = nil) async {
        guard !isStopped, !isPaused else { return }
        isPaused = true
        reconcile(snapshot)
        let old = disconnectSession()
        if let old { Task { await old.close() } }
        guard !isStopped, isPaused else { return }
        await captions.settlePartial()
    }

    public func resume() async {
        guard accepting, !isStopped, isPaused, stoppedAt == nil else { return }
        isPaused = false
        failures = 0
        await captions.set(.connecting)
        guard accepting, !isStopped, !isPaused else { return }
        connect()
    }

    /// Freeze delivery before the recording moves. The provider lease is released after save.
    func freeze() {
        accepting = false
        runTask?.cancel()
    }

    private func reconcile(_ snapshot: CaptionSourceSnapshot?) {
        guard let snapshot, stoppedAt == nil else { return }
        coverage.source = snapshot
        coverage.missing.formUnion(snapshot.dropped)
        if snapshot.end > sourceEnd {
            coverage.missing.insert(integersIn: sourceEnd..<snapshot.end)
            sourceEnd = snapshot.end
        }
    }

    public func stop(retainingLeaseFor savedMeeting: MeetingID? = nil, snapshot: CaptionSourceSnapshot? = nil) async {
        guard !isStopped else { return }
        isStopped = true
        reconcile(snapshot)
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
        sender = nil
        closingTimeout?.cancel()
        if let inFlight { coverage.uncertain.insert(integersIn: inFlight.chunk.range) }
        inFlight = nil
        flushPending = false
        trimBuffer(seconds: 0)
        defer { connection = nil }
        return connection
    }

    private func isCurrent(_ run: Int) -> Bool {
        run == generation && accepting && !isPaused && !isStopped && !Task.isCancelled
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
                    recordingOffsetMs: Int(exactly: (Double(pending.first ?? sourceEnd) * 1000 / Double(sampleRate)).rounded(.down)))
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
                    trimBuffer(seconds: 0)
                }
                clock = CaptionTimeline(legacyOffset: receivedFrames - pending.count)
                isLocalSession = isLocal
                sessionNumber += 1
                waitingForClose = false
                connection = session
                flushPending = pending.count > 0
                if flushPending { Task { await self.drain(run) } }
                await captions.set(.live)
                let timer = await captions.timer
                timer?.log("caption_session_opened")
                var firstEvent = true
                for try await event in session.events {
                    guard isCurrent(run) else { return }
                    failures = 0
                    if firstEvent { firstEvent = false; timer?.log("caption_first_event") }
                    await receive(event, number: sessionNumber, run: run)
                }
                plannedHandoff = rotating && opened.duration(to: now()) >= .seconds(30)
                Self.logger.info("event=captions_session_closed")
            } catch StreamingTranscriptionAvailability.ineligible {
                guard isCurrent(run) else { return }
                runTask = nil
                trimBuffer(seconds: 0)
                stoppedAt = sourceEnd
                await captions.set(.off)
                return
            } catch TranscriptionError.failed(let reason) {
                guard isCurrent(run) else { return }
                Self.logger.error("event=captions_unavailable")
                stoppedAt = sourceEnd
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
            if let lost, !(lost is any RotatingCaptionSession) { trimBuffer(seconds: 0) }
            if let inFlight, inFlight.connection == sessionNumber, let owner = sender {
                closingTimeout?.cancel()
                closingTimeout = Task { [weak self, closeGrace] in
                    do { try await Task.sleep(for: closeGrace) } catch { return }
                    await self?.expire(owner: owner, run: run)
                }
            }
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

    /// Never hold up consumption of the recorder's bounded stream on a socket send.
    private func enqueue(_ chunk: CaptionAudioChunk) {
        accept(chunk)
        if sender == nil, connection != nil, !waitingForClose {
            let run = generation
            Task { await self.drain(run) }
        }
    }

    func feed(_ chunk: CaptionAudioChunk) async {
        accept(chunk)
        await drain(generation)
    }

    private func accept(_ input: CaptionAudioChunk) {
        guard accepting, runTask != nil, !isPaused, !isStopped, !input.samples.isEmpty else { return }
        var chunk = input
        if chunk.start < sourceEnd {
            let overlap = min(sourceEnd - chunk.start, chunk.samples.count)
            guard let lastChunk, lastChunk.range.contains(chunk.start), lastChunk.range.upperBound == sourceEnd,
                  lastChunk.samples.dropFirst(chunk.start - lastChunk.start).prefix(overlap).elementsEqual(chunk.samples.prefix(overlap))
            else {
                coverage.conflicting.insert(integersIn: chunk.range)
                return
            }
            guard overlap < chunk.samples.count else { return }
            chunk = CaptionAudioChunk(start: sourceEnd, samples: Array(chunk.samples.dropFirst(overlap)), unavailable: chunk.unavailable)
        }
        if chunk.start > sourceEnd { coverage.missing.insert(integersIn: sourceEnd..<chunk.start) }
        sourceEnd = chunk.range.upperBound
        coverage.unavailable.formUnion(chunk.unavailable)
        lastChunk = chunk
        receivedFrames += chunk.samples.count
        pending.append(chunk)
        trimBuffer(seconds: sessionNumber == 0 ? 60 : 15)
    }

    private func trimBuffer(seconds: Int = 15) {
        pending.trim(to: seconds * sampleRate, missing: &coverage.missing)
    }

    private func receive(_ event: StreamingTranscriptEvent, number: Int, run: Int) async {
        guard isCurrent(run), number == sessionNumber else { return }
        if let reservation = inFlight, reservation.connection == number {
            var depends = false
            if case .timed(let final, let partial) = event {
                depends = (final + partial).contains {
                    guard let end = CaptionTimeline.frame($0.range.end, rate: sampleRate) else { return false }
                    return end > clock.wireEnd && end <= clock.wireEnd + reservation.chunk.samples.count
                }
            }
            if depends || !reservation.events.isEmpty {
                inFlight?.evidence = true
                if reservation.events.count >= 32 {
                    let first = inFlight!.events.removeFirst()
                    inFlight?.events.append(event)
                    await captions.unconfirmed(first)
                } else {
                    inFlight?.events.append(event)
                }
                return
            }
        }
        await deliver(event, using: clock, number: number)
    }

    private func deliver(_ event: StreamingTranscriptEvent, using map: CaptionTimeline, number: Int) async {
        guard case .timed(let final, let partial) = event else {
            if number == sessionNumber {
                // A Soniox packet with no word timestamps is not a receipt-timed local transcript.
                await captions.receive(event, requiresWordClock: connection is any RotatingCaptionSession)
            }
            return
        }
        let rate = sampleRate, unavailable = coverage.unavailable
        func aligned(_ spans: [CaptionSpan]) -> [CaptionSpan] {
            spans.map { word in
                if let mapped = map.map(word, rate: rate, unavailable: unavailable) { return mapped }
                var text = word
                text.eligibleForVoiceMatch = false
                text.speaker = nil
                text.sourceRanges = []
                return text
            }
        }
        let finals = aligned(final)
        for (word, alignedWord) in zip(final, finals) where !alignedWord.sourceRanges.isEmpty {
            guard let wire = CaptionTimeline.frame(word.range.start, rate: rate),
                  let original = map.position(wire) else { continue }
            coverage.comparedFinalWords += 1
            if original - wire != map.legacyOffset { coverage.shiftedFinalWords += 1 }
        }
        let mapped = StreamingTranscriptEvent.timed(final: finals, partial: aligned(partial))
        await captions.receive(mapped, session: number, historical: number != sessionNumber)
    }

    private func expire(owner: UUID, run: Int) async {
        guard sender == owner, isCurrent(run), let held = inFlight else { return }
        coverage.uncertain.insert(integersIn: held.chunk.range)
        inFlight = nil
        sender = nil
        for event in held.events where isCurrent(run) { await captions.unconfirmed(event) }
        await drain(run)
    }

    /// A sender owns the head across a rotation. Only an explicit refusal permits replay.
    private func drain(_ run: Int) async {
        guard isCurrent(run), sender == nil else { return }
        let owner = UUID()
        sender = owner
        defer { if sender == owner { sender = nil } }
        let minimum = max(1, sampleRate / 10), maximum = max(1, sampleRate / 4)
        while isCurrent(run), sender == owner, !waitingForClose, let session = connection, pending.count > 0,
              flushPending || pending.hasBreak || pending.count >= minimum {
            let number = sessionNumber
            let chunk = pending.take(maximum)
            if pending.count == 0 { flushPending = false }
            inFlight = Reservation(connection: number, chunk: chunk, clock: clock)
            if !sentAudio {
                sentAudio = true
                await captions.timer?.log("caption_first_audio_sent")
                guard isCurrent(run), sender == owner else { return }
            }
            var failure: (any Error)?
            do { try await session.send(chunk.samples) } catch { failure = error }
            guard isCurrent(run), sender == owner, var held = inFlight else { return }
            closingTimeout?.cancel()
            inFlight = nil
            if failure == nil {
                held.clock.append(start: chunk.start, count: chunk.samples.count)
                if number == sessionNumber { clock = held.clock }
                coverage.submitted.insert(integersIn: chunk.range)
                for event in held.events where isCurrent(run) {
                    await deliver(event, using: held.clock, number: number)
                }
                continue
            }
            let refused = failure is CaptionSessionClosing
            if refused && !held.evidence {
                if number != sessionNumber, let connection, !(connection is any RotatingCaptionSession), !isLocalSession {
                    coverage.missing.insert(integersIn: chunk.range)
                } else {
                    pending.restore(chunk)
                    trimBuffer()
                    flushPending = true
                }
            } else {
                coverage.uncertain.insert(integersIn: chunk.range)
                for event in held.events where isCurrent(run) { await captions.unconfirmed(event) }
            }
            guard isCurrent(run), sender == owner else { return }
            if number == sessionNumber, connection != nil {
                waitingForClose = true
                if !refused && !(session is any RotatingCaptionSession) { trimBuffer(seconds: 0) }
            }
            if !refused { Task { await session.close() } }
        }
    }
}
