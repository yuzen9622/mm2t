import Foundation
import MM2TLocal
import MM2TCore
import MM2TProviders
import MM2TSystem
import OSLog

/// Transcribes a recording while it is still being made, half a minute at a time, so that when the
/// meeting ends only its last stretch is left to send. Speech recognition is the one step whose wait
/// grows with the meeting's length; this takes it out of the wait after the meeting.
///
/// Pieces are transcribed without speaker labels, which a service numbers per file and so cannot be
/// joined across pieces; the on-device model separates the speakers afterwards. A failed piece is
/// retried at the end without discarding earlier pieces; a second failure falls back to the whole file.
public actor LiveTranscriber {
    private static let logger = Logger(subsystem: "dev.mm2t.app", category: "Transcription")
    /// Length of a piece. Shorter means less left at the end and more requests.
    public static let pieceSeconds: TimeInterval = 30
    /// How far back from a piece's end to look for a quiet place to cut.
    static let searchSeconds: TimeInterval = 10

    /// Hosted recording stops at the first local preference. A local-first recording transcribes
    /// pieces with its on-device recognizer alone; a lower-priority service is left to the
    /// whole-file fallback.
    static func recordingChain(_ chain: TranscriptionChain) -> TranscriptionChain? {
        if let first = chain.routes.first, first.source == .local {
            let supportsPieces = first.provider is any TrackTranscriber || first.provider is NemotronTranscription || first.provider is ParakeetTranscription
            return supportsPieces ? TranscriptionChain([first]) : nil
        }
        let hosted = Array(chain.routes.prefix { $0.source != .local })
        return hosted.isEmpty ? nil : TranscriptionChain(hosted)
    }

    private let hostedMeeting: String?
    private let recordingID = UUID().uuidString
    private var mic: URL
    private var remote: URL
    private let chain: TranscriptionChain
    private let hints: [String]
    private let pieceSeconds: TimeInterval
    private let scratch: URL
    private let keepsPlayback: Bool
    private var playbackWriter: WAVWriter?
    private var playbackFailed = false
    private var nextPreviewReport = Date.distantPast
    private let now: @Sendable () -> Date
    public let processing: LiveRecordingProcessor?
    private let configurationIsCurrent: @MainActor @Sendable () -> Bool
    private var invalidated = false

    private var microphonePreview: (@Sendable ([TimedWord]) async -> Void)?

    /// In an online meeting, display recognized microphone speech while its speaker snapshot is pending.
    func showMicrophonePreview(_ sink: @escaping @Sendable ([TimedWord]) async -> Void) {
        microphonePreview = sink
    }

    private var showsSpeakers = false
    private var nextBoundaryCheck = 0
    private var checkedPause: (start: Int, stop: Int, rate: Int)?
    private var trackContext: [Track: String] = [:]
    private var audioContext: [Track: [Int16]] = [:]
    private var cut = 0
    private var words: [Track: [TimedWord]] = [.me: [], .remote: []]
    private var sources: [Track: TranscriptionSource] = [:]
    private var echo: EchoProfile?
    private let cleaner = RouteAwareEchoCleaner()
    // STT can fail after AEC3 processed the pair. Retry the PCM, not the adaptive filter.
    private struct PreparedPiece {
        let range: Range<Int>
        let mic: EchoCanceller.Result
        let remote: [Int16]
        let rawMicIsSilent: Bool
    }
    private var prepared: PreparedPiece?
    private var savedRecording = false
    private var lastError: (any Error)?
    private var failed = false
    private var consecutiveFailures = 0
    private var retryAfter: Date?
    private var isFinishing = false
    private var working: Task<Void, Never>?

    /// `mic` and `remote` are the files the recorder is writing. `scratch` holds each piece while it uploads.
    public init(mic: URL, remote: URL, chain: TranscriptionChain, hints: [String], scratch: URL,
                hostedMeeting: String? = nil, pieceSeconds: TimeInterval = LiveTranscriber.pieceSeconds, now: @escaping @Sendable () -> Date = Date.init,
                processing: LiveRecordingProcessor? = nil, keepsPlayback: Bool = false,
                configurationIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) {
        self.hostedMeeting = hostedMeeting
        self.mic = mic
        self.remote = remote
        self.chain = chain
        self.hints = hints
        self.scratch = scratch
        self.pieceSeconds = hostedMeeting == nil ? pieceSeconds : Double(HostedTranscription.recordingPieceSeconds)
        self.now = now
        self.processing = processing
        self.keepsPlayback = keepsPlayback
        self.configurationIsCurrent = configurationIsCurrent
    }

    /// Whether the live transcript can attribute speakers: needs the streaming speaker model and the processing pipeline.
    public var canShowTranscript: Bool { processing?.canShowTranscript == true }

    /// Receives the transcript so far, with speakers, after each piece. Display only.
    public func showTranscript(_ sink: @escaping LiveRecordingProcessor.TranscriptSink) async {
        await showTranscript { lines, _ in await sink(lines) }
    }

    func showTranscript(_ sink: @escaping LiveRecordingProcessor.CoveredTranscriptSink) async {
        showsSpeakers = canShowTranscript
        await processing?.setTranscriptSink(sink)
    }

    func captionVoices(mode: RecordingMode, turns: [LiveCaptions.Turn]) async -> [CaptionVoice]? {
        guard showsSpeakers, !isFinishing, !invalidated, await configurationIsCurrent() else { return nil }
        let started = ContinuousClock.now
        do {
            guard let voices = try await processing?.captionVoices(mic: mic, remote: remote, mode: mode, turns: turns) else { return nil }
            let assigned = voices.count { $0.speaker != nil }
            let report = now() >= nextPreviewReport
            if report { nextPreviewReport = now().addingTimeInterval(30) }
            Self.logger.log(level: report ? .default : .info, "event=caption_voices elapsed_seconds=\(Self.seconds(since: started), privacy: .public) turns=\(voices.count, privacy: .public) assigned=\(assigned, privacy: .public) completed_audio_seconds=\(self.transcribedSeconds, privacy: .public)")
            return voices
        } catch {
            guard !Task.isCancelled else { return nil }
            let failure = error as NSError
            Self.logger.error("event=caption_voices_failed elapsed_seconds=\(Self.seconds(since: started), privacy: .public) domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public)")
            return nil
        }
    }

    /// Seconds of the recording transcribed so far.
    public private(set) var transcribedSeconds: TimeInterval = 0

    /// Transcribes every whole piece the recording has grown past. Call it now and then while recording;
    /// a call made while an earlier one is still working waits for it rather than starting a second.
    var pollingInterval: Duration { chain.routes.first?.source == .local ? .milliseconds(200) : .seconds(2) }

    public func advance() async {
        guard await isConfigurationCurrent(), !isFinishing else { return }
        if let working { await working.value; return }
        if let retryAfter, now() < retryAfter { return }
        failed = false
        let task = Task { await self.transcribePieces(final: false) }
        working = task
        await task.value
        working = nil
    }

    /// The recorder can move immediately. A local PCM decoder already owns both inputs.
    public func prepareForMove() async {
        isFinishing = true
        let ownsPCM = prepared != nil && chain.routes.count == 1 && chain.routes[0].source == .local
            && chain.routes[0].provider is any TrackTranscriber
        if !ownsPCM { working?.cancel() }
        await processing?.stopCheckpoints()
    }

    /// Transcribes what is left once the recorder has closed the files, which by then have moved to
    /// `mic` and `remote` in the library. nil when a piece still fails or no word was heard.
    public func finish(mic: URL, remote: URL) async -> Transcription? {
        let started = ContinuousClock.now
        await prepareForMove()
        let active = working
        await withTaskCancellationHandler {
            await active?.value
        } onCancel: { active?.cancel() }
        defer {
            try? playbackWriter?.close()
            playbackWriter = nil
            try? FileManager.default.removeItem(at: scratch)
        }
        guard !Task.isCancelled else { await processing?.discard(); return nil }
        self.mic = mic
        self.remote = remote
        guard await isConfigurationCurrent() else {
            return nil
        }
        // A temporary network failure leaves `cut` at the last fully successful pair of tracks.
        // Retry that piece rather than sending the whole meeting again.
        failed = false
        await transcribePieces(final: true)
        if let hostedMeeting, let hosted = chain.routes.first?.provider as? HostedTranscription {
            await hosted.releaseRecording(hostedMeeting)
        }
        guard !Task.isCancelled, await isConfigurationCurrent() else { await processing?.discard(); return nil }
        await processing?.finish()
        guard await isConfigurationCurrent() else { return nil }
        // Nothing heard at all is more likely this class judging quiet speech silent than a meeting
        // without a word, so that case is left to the whole-file transcription too.
        guard !failed, let transcript = currentTranscription,
              savedRecording || !(transcript.me.words.isEmpty && transcript.remote.words.isEmpty) else {
            Self.logger.notice("event=live_finish result=whole_file_fallback elapsed_seconds=\(Self.seconds(since: started), privacy: .public) completed_audio_seconds=\(self.transcribedSeconds, privacy: .public)")
            return nil
        }
        if !playbackFailed, let writer = playbackWriter {
            if (try? writer.close()) != nil {
                PlaybackMic.keep(writer.url, beside: mic)
            }
            playbackWriter = nil
        }
        Self.logger.info("event=live_finish result=reused elapsed_seconds=\(Self.seconds(since: started), privacy: .public) completed_audio_seconds=\(self.transcribedSeconds, privacy: .public)")
        if let hostedMeeting { await chain.finishSession(meeting: hostedMeeting) }
        return transcript
    }

    func recognizeSavedRecording() async throws -> Transcription? {
        savedRecording = true
        let result = await finish(mic: mic, remote: remote)
        try Task.checkCancellation()
        if let lastError { throw lastError }
        return result
    }

    func discard() async {
        working?.cancel()
        await prepareForMove()
        await working?.value
        await processing?.discard()
        if let hostedMeeting { await chain.finishSession(meeting: hostedMeeting) }
        try? playbackWriter?.close()
        try? FileManager.default.removeItem(at: scratch)
    }

    public func isConfigurationCurrent() async -> Bool {
        let current = await configurationIsCurrent()
        if !invalidated, current { return true }
        if !invalidated, let hostedMeeting { await chain.finishSession(meeting: hostedMeeting) }
        invalidated = true
        await processing?.discard()
        return false
    }

    public func progress() async -> LiveProcessingProgress {
        if let processing { return await processing.progress(transcribedSeconds: transcribedSeconds) }
        return LiveProcessingProgress(transcribedSeconds: transcribedSeconds, diarizedSeconds: 0,
            checkpointSeconds: 0, checkpointBusy: false, recordingProcessingEnabled: false)
    }

    private var currentTranscription: Transcription? {
        guard let fallback = chain.routes.first?.source else { return nil }
        // Checkpoints use the same gate on the available prefix, without deleting buffered words.
        // A later piece can extend a run; only finish decides from the complete recording.
        let micWords = words[.me]!
        let keptMicWords = echo?.droppingEcho(from: micWords) ?? micWords
        return Transcription(
            me: TrackTranscript(source: sources[.me] ?? fallback, content: .unlabeled(keptMicWords)),
            remote: TrackTranscript(source: sources[.remote] ?? fallback, content: .unlabeled(words[.remote]!)))
    }

    private func transcribePieces(final: Bool) async {
        while !Task.isCancelled, !failed, final || !isFinishing {
            guard await isConfigurationCurrent() else { failed = true; return }
            guard final || !isFinishing else { return }
            do {
                let micFrames = try WAVFormat.frameCount(mic), remoteFrames = try WAVFormat.frameCount(remote)
                // Preserve remote-only speech after the mic ends via the whole-file path.
                if final && !savedRecording && remoteFrames > micFrames { failed = true; return }
                let available = final ? max(micFrames, remoteFrames) : min(micFrames, remoteFrames)
                let rate = try WAVFormat.read(mic, frames: 0..<1).sampleRate
                guard rate == (try WAVFormat.read(remote, frames: 0..<1)).sampleRate else { failed = true; return }
                let piece = max(1, Int(pieceSeconds * Double(rate)))
                let search = min(piece / 2, Int(Self.searchSeconds * Double(rate)))
                var end = available
                if let prepared {
                    guard prepared.range.lowerBound == cut, prepared.range.upperBound <= available else {
                        failed = true
                        return
                    }
                    end = prepared.range.upperBound
                } else if pieceSeconds == Self.pieceSeconds {
                    let whisper = rate == 16_000 ? chain.routes.first?.provider as? WhisperCpp : nil
                    guard let boundary = try await speechBoundary(whisper, available: available, remoteFrames: remoteFrames,
                                                                  rate: rate, final: final) else { return }
                    end = boundary
                } else if !final || available - cut > piece {
                    guard available - cut >= piece else { return }
                    // End the piece where both tracks are quietest, so no word is cut in half.
                    let from = cut + piece - search
                    let tail = try WAVFormat.read(mic, frames: from..<cut + piece).samples
                    let render = try Self.render(remote, range: from..<cut + piece, available: remoteFrames)
                    end = from + QuietCut.index(mic: tail, remote: render, window: rate * 3 / 10)
                    // Keep profile frames on one global timeline. Otherwise each piece's
                    // partial 50 ms tail adds another frame and accumulated echo stats drift.
                    let grid = max(1, Int(EchoCanceller.profileFrame * Double(rate)))
                    end = max((cut / grid + 1) * grid, ((end + grid / 2) / grid) * grid)
                    guard end <= available else { return }
                }
                guard end > cut else { return }
                let range = cut..<end
                let started = ContinuousClock.now
                let pieceAudio = try preparePiece(range, rate: rate, remoteFrames: remoteFrames)
                let prepareSeconds = Self.seconds(since: started)
                let finishingAudio = final && end == available
                async let recognition = transcribePair(range, rate: rate, piece: pieceAudio)
                if finishingAudio {
                    await appendForSeparation(pieceAudio, rate: rate)
                    await processing?.finish()
                }
                let result = try await recognition
                let recognitionSeconds = Self.seconds(since: started) - prepareSeconds
                guard await isConfigurationCurrent() else { failed = true; return }
                guard !Task.isCancelled else { return }
                if !finishingAudio {
                    // A stop may cancel this loop and move the source WAVs during the append.
                    await Task { await appendForSeparation(pieceAudio, rate: rate) }.value
                }
                let separationSeconds = Self.seconds(since: started) - prepareSeconds - recognitionSeconds
                commit(pieceAudio, result: result, rate: rate)
                if !final, !isFinishing, let microphonePreview, !result.0.words.isEmpty {
                    let micWords = echo?.droppingEcho(from: result.0.words) ?? result.0.words
                    if !micWords.isEmpty { await microphonePreview(micWords) }
                }
                consecutiveFailures = 0
                retryAfter = nil
                Self.logger.info("event=live_piece elapsed_seconds=\(Self.seconds(since: started), privacy: .public) audio_seconds=\(Double(range.count) / Double(rate), privacy: .public) prepare_seconds=\(prepareSeconds, privacy: .public) recognition_seconds=\(recognitionSeconds, privacy: .public) separation_seconds=\(separationSeconds, privacy: .public) final=\(final, privacy: .public)")
                if let processing, !final, await isConfigurationCurrent(), !isFinishing, let transcript = currentTranscription,
                   let manifest = try? RecordingManifest.read(from: mic.deletingLastPathComponent()) {
                    await processing.updateTranscript(transcript, manifest: manifest)
                    await processing.checkpoint(transcript, manifest: manifest)
                }
                if final, end == available { return }
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                lastError = error
                consecutiveFailures += 1
                let delay = min(120.0, 30.0 * pow(2, Double(min(consecutiveFailures - 1, 2))))
                retryAfter = now().addingTimeInterval(delay)
                let failure = error as NSError
                Self.logger.notice("event=live_piece_failed domain=\(failure.domain, privacy: .public) code=\(failure.code, privacy: .public) retry_after_seconds=\(delay, privacy: .public) completed_audio_seconds=\(self.transcribedSeconds, privacy: .public)")
            }
        }
    }

    private func appendForSeparation(_ piece: PreparedPiece, rate: Int) async {
        await processing?.append(cleaned: piece.mic, remote: piece.remote, rate: rate, range: piece.range)
    }

    private func commit(_ piece: PreparedPiece, result: (Piece, Piece), rate: Int) {
        for (track, heard) in [(Track.me, result.0), (.remote, result.1)] {
            trackContext[track] = heard.context
            if usesAudioContext {
                let samples = track == .me ? piece.mic.samples : piece.remote
                audioContext[track] = heard.words.isEmpty ? [] : Array(samples.suffix(2 * rate))
            }
            words[track]! += heard.words
            if let source = heard.source { sources[track] = source }
        }
        if let profile = result.0.echo {
            let base = echo ?? EchoProfile(frameDuration: profile.frameDuration, before: [], after: [])
            echo = base.appending(profile, at: Double(piece.range.lowerBound) / Double(rate))
        }
        appendPlayback(piece.mic.samples, rate: rate)
        cut = piece.range.upperBound
        prepared = nil
        transcribedSeconds = Double(cut) / Double(rate)
    }

    private func appendPlayback(_ samples: [Int16], rate: Int) {
        guard keepsPlayback, !playbackFailed else { return }
        do {
            if playbackWriter == nil {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                playbackWriter = try WAVWriter(url: scratch.appending(path: "playback-mic.wav"), sampleRate: rate)
            }
            playbackWriter?.appendPCM(samples)
            try playbackWriter?.flush()
        } catch {
            playbackFailed = true
            Self.logger.notice("event=live_playback_mic_write_failed")
        }
    }

    private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    private struct Piece {
        var words: [TimedWord] = []
        var source: TranscriptionSource?
        var echo: EchoProfile?
        var context: String?
    }

    /// Give Breeze a complete phrase when possible. A pause must be shared by both tracks.
    /// In a noisy room use Silero to distinguish background noise from continuing speech.
    private func speechBoundary(_ whisper: WhisperCpp?, available: Int, remoteFrames: Int, rate: Int, final: Bool) async throws -> Int? {
        // Keep the hosted service's piece contract and the longer context for saved files.
        let previews = !final && !savedRecording && hostedMeeting == nil && showsSpeakers
        let micPreview = !final && microphonePreview != nil && chain.routes.first?.source == .local
        let start = cut + (micPreview ? 4 : previews ? 8 : 30) * rate
        let limit = cut + (micPreview || previews ? 12 : 40) * rate
        let stop = min(available, limit)
        if let previous = checkedPause, final || previous.start != start || previous.rate != rate || stop < previous.stop {
            checkedPause = nil
        }
        guard stop >= start + rate / 2 else { return final ? available : nil }
        guard final || stop >= nextBoundaryCheck else { return nil }
        let grid = max(1, rate / 20)
        // Live WAVs grow by appending. At the limit the fallback needs the entire interval.
        var from = start
        if stop < limit, let previous = checkedPause {
            from += QuietCut.resumeOffset(checkedSamples: previous.stop - start, rate: rate)
        }
        checkedPause = nil
        let range = from..<stop
        var mine = try WAVFormat.read(mic, frames: range).samples
        var theirs = try Self.render(remote, range: range, available: remoteFrames)
        let complete = mine.count == range.count && theirs.count == range.count
        mine += repeatElement(0, count: range.count - mine.count)
        theirs += repeatElement(0, count: mine.count - theirs.count)
        if let pause = QuietCut.firstPause(mic: mine, remote: theirs, rate: rate) { return from + pause }
        if stop < limit {
            if complete && !final { checkedPause = (start, stop, rate) }
            nextBoundaryCheck = min(limit, stop + rate / 2)
            return final ? available : nil
        }
        if let whisper, whisper.usesSpeechBoundaries {
            // Only this fallback needs a second of preceding speech to initialize the VAD.
            let lead = start - rate
            var micLead = try WAVFormat.read(mic, frames: lead..<start).samples
            micLead += repeatElement(0, count: start - lead - micLead.count)
            var remoteLead = try Self.render(remote, range: lead..<start, available: remoteFrames)
            remoteLead += repeatElement(0, count: micLead.count - remoteLead.count)
            if let pause = try await whisper.pause(mic: micLead + mine, remote: remoteLead + theirs, earliest: rate) {
                return min(limit, lead + (pause + grid / 2) / grid * grid)
            }
        } else if let pause = QuietCut.pauseAboveNoiseFloor(mic: mine, remote: theirs, rate: rate) {
            return start + pause
        }
        // Continuous speech: prefer the lowest-energy 300 ms in the last second.
        let quiet = QuietCut.index(mic: Array(mine.suffix(rate)), remote: Array(theirs.suffix(rate)), window: rate * 3 / 10)
        return limit - rate + (quiet + grid / 2) / grid * grid
    }

    private static func render(_ url: URL, range: Range<Int>, available: Int) throws -> [Int16] {
        guard range.lowerBound < available else { return [] }
        return try WAVFormat.read(url, frames: range.lowerBound..<min(range.upperBound, available)).samples
    }

    private var usesAudioContext: Bool {
        chain.routes.first?.provider is NemotronTranscription || chain.routes.first?.provider is ParakeetTranscription
    }

    private func transcribePair(_ range: Range<Int>, rate: Int, piece: PreparedPiece) async throws -> (Piece, Piece) {
        let cleaned = piece.mic, theirs = piece.remote
        let profile = cleaned.echo
        guard chain.routes.count == 1, chain.routes[0].source == .local,
              let breeze = chain.routes[0].provider as? any TrackTranscriber else {
            var channels = (mic: cleaned.samples, remote: theirs)
            if let hostedMeeting, let hosted = chain.routes.first?.provider as? HostedTranscription,
               !QuietCut.isSilent(theirs), !piece.rawMicIsSilent,
               try await hosted.suppressesTrackBleed(for: hostedMeeting) {
                channels = TrackBleed.suppress(mic: channels.mic, remote: channels.remote, rate: rate)
            }
            let (micPCM, remotePCM) = channels
            async let micWords = piece.rawMicIsSilent
                ? Piece(echo: profile) : transcribe(.me, samples: micPCM, range, rate, echo: profile)
            async let remoteWords = QuietCut.isSilent(remotePCM)
                ? Piece() : transcribe(.remote, samples: remotePCM, range, rate)
            return try await (micWords, remoteWords)
        }
        let channels = [cleaned.samples, theirs]
        let active = channels.indices.filter { !QuietCut.isSilent(channels[$0]) }
        let pcm = active.map { channel in
            LocalTranscription.resampled(channels[channel].map { Float($0) / 32768 }, from: rate, to: 16_000)
        }
        let offset = Double(range.lowerBound) / Double(rate)
        var pieces = [Piece(echo: profile), Piece()]
        let results: [[TimedWord]]
        if let whisper = breeze as? WhisperCpp {
            var heard: [[TimedWord]] = []
            for (channel, samples) in zip(active, pcm) {
                let track: Track = channel == 0 ? .me : .remote
                var prompt = hints
                if let previous = trackContext[track], !previous.isEmpty {
                    prompt.append(previous)
                }
                // Feed the decoder its own text, including original spaces at segment boundaries.
                let result = try await whisper.recordingTrack(samples, hints: prompt)
                heard.append(result.words)
                pieces[channel].context = result.context
            }
            results = heard
        } else {
            results = try await breeze.transcribeTracks(pcm, hints: hints)
        }
        for (channel, words) in zip(active, results) {
            pieces[channel].words = words.map {
                TimedWord(text: $0.text, range: TimeRange(start: $0.range.start + offset, end: $0.range.end + offset))
            }
            pieces[channel].source = .local
        }
        return (pieces[0], pieces[1])
    }

    private func preparePiece(_ range: Range<Int>, rate: Int, remoteFrames: Int) throws -> PreparedPiece {
        if let prepared { return prepared }
        let piece = try readPiece(range, rate: rate, remoteFrames: remoteFrames)
        prepared = piece
        return piece
    }

    private func readPiece(_ range: Range<Int>, rate: Int, remoteFrames: Int) throws -> PreparedPiece {
        var mine = try WAVFormat.read(mic, frames: range).samples
        mine += repeatElement(0, count: range.count - mine.count)
        let theirs = try Self.render(remote, range: range, available: remoteFrames)
        let changes = try OutputRouteChanges.read(beside: mic)
        let cleaned = cleaner.clean(mic: mine, remote: theirs, start: range.lowerBound, rate: rate, changes: changes)
        return PreparedPiece(range: range, mic: cleaned, remote: theirs, rawMicIsSilent: QuietCut.isSilent(mine))
    }

    private func transcribe(_ track: Track, samples: [Int16], _ range: Range<Int>, _ rate: Int,
                                        echo: EchoProfile? = nil) async throws -> Piece {
        let prefix = audioContext[track] ?? []
        let lead = Double(prefix.count) / Double(rate)
        let audio = WAVAudio(sampleRate: rate, samples: prefix + samples)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appending(path: "\(track.rawValue)-\(range.lowerBound).wav")
        try WAVFormat.write(audio, to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let context = TranscriptionContext(meeting: hostedMeeting ?? recordingID, track: track,
                                           recordingOffset: range.lowerBound / rate, previousText: trackContext[track])
        let transcript = try await TranscriptionContext.$current.withValue(context) {
            try await chain.transcribe(audio: file, hints: hints, labelSpeakers: false)
        }
        let offset = Double(range.lowerBound) / Double(rate)
        let words = transcript.words.filter { lead == 0 || ($0.range.start + $0.range.end) / 2 >= lead }.map {
            TimedWord(text: $0.text, range: TimeRange(start: max(0, $0.range.start - lead) + offset, end: max(0, $0.range.end - lead) + offset))
        }
        Self.logger.info("event=live_track track=\(track.rawValue, privacy: .public) source=\(transcript.source.rawValue, privacy: .public) start_seconds=\(offset, privacy: .public) audio_seconds=\(Double(range.count) / Double(rate), privacy: .public) words=\(words.count, privacy: .public)")
        return Piece(words: words, source: transcript.source, echo: echo,
                     context: words.isEmpty || usesAudioContext ? nil : String(Alignment.joined(words).suffix(1024)))
    }
}
