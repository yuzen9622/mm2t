import Foundation
import MM2TCore
import MM2TSystem
import OSLog

public struct LiveProcessingProgress: Sendable {
    public let transcribedSeconds: TimeInterval
    public let diarizedSeconds: TimeInterval
    public let checkpointSeconds: TimeInterval
    public let checkpointBusy: Bool
    public let recordingProcessingEnabled: Bool
    /// Closed audio examined by the successful checkpoint, including confirmed silence.
    /// `checkpointSeconds` separately reports the last utterance actually sent to the LLM.
    public let checkpointAudioSeconds: TimeInterval

    public init(transcribedSeconds: TimeInterval, diarizedSeconds: TimeInterval, checkpointSeconds: TimeInterval,
                checkpointBusy: Bool, recordingProcessingEnabled: Bool, checkpointAudioSeconds: TimeInterval = 0) {
        self.transcribedSeconds = transcribedSeconds
        self.diarizedSeconds = diarizedSeconds
        self.checkpointSeconds = checkpointSeconds
        self.checkpointBusy = checkpointBusy
        self.recordingProcessingEnabled = recordingProcessingEnabled
        self.checkpointAudioSeconds = checkpointAudioSeconds
    }
}

/// One recording owns its model state, audio span cache and speculative LLM requests.
/// Failed speculation cannot mark a meeting complete: the ordinary pipeline remains the fallback.
public actor LiveRecordingProcessor {
    private static let logger = Logger(subsystem: "dev.mm2t.app", category: "Processing")
    public let pipeline: MeetingProcessingPipeline?
    nonisolated var checkpointPipeline: MeetingProcessingPipeline? { checkpointsEnabled ? pipeline : nil }
    private let checkpointsEnabled: Bool
    private let originalMic: URL?
    private let recordingMicEmbedder: (any SpeakerEmbedder)?
    private let session: any StreamingDiarizationSession
    private let scratch: URL
    private let configurationIsCurrent: @MainActor @Sendable () -> Bool
    private var writers: [Track: WAVWriter] = [:]
    private var frames = 0
    private var echo: EchoProfile?
    private var micEnergy = SpeechEnergy.Builder()
    private var failed = false
    private var isFinishing = false
    private var warmTask: Task<Void, Never>?
    private var warmFrames = 0
    private var checkpointsStopped = false
    private var finalSnapshot: StreamingDiarizationSnapshot?
    private var checkpointTask: Task<Void, Never>?
    private struct CheckpointRequest: Sendable {
        let transcription: Transcription
        let manifest: RecordingManifest
        let seconds: TimeInterval
    }
    private var checkpointInProgress = false
    private var pendingCheckpoint: CheckpointRequest?
    private var lastSuccessfulInputSeconds: TimeInterval = 0
    private var checkpointSeconds: TimeInterval = 0
    private var checkpointAudioSeconds: TimeInterval = 0
    private var diarizedSeconds: TimeInterval = 0
    public typealias TranscriptSink = @Sendable ([LiveTranscriptLine]) async -> Void
    typealias CoveredTranscriptSink = @Sendable ([LiveTranscriptLine], TimeInterval) async -> Void
    private var transcriptSink: CoveredTranscriptSink?
    private var transcriptTask: Task<Void, Never>?
    private var pendingTranscript: CheckpointRequest?

    public init(pipeline: MeetingProcessingPipeline?, session: any StreamingDiarizationSession, scratch: URL,
                checkpointsEnabled: Bool = true, originalMic: URL? = nil,
                configurationIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) {
        self.pipeline = pipeline
        self.checkpointsEnabled = checkpointsEnabled
        self.originalMic = originalMic
        self.recordingMicEmbedder = originalMic == nil ? nil : (pipeline?.embedder as? any RecordingVoiceprintFactory)?.makeRecordingEmbedder()
        self.session = session
        self.scratch = scratch
        self.configurationIsCurrent = configurationIsCurrent
    }

    /// Appends contiguous audio once, using the same cleaned microphone samples as speech recognition.
    public func append(mic: URL, remote: URL, range: Range<Int>, cleaned: EchoCanceller.Result? = nil) async {
        guard !failed, !isFinishing else { return }
        do {
            let mine = try WAVFormat.read(mic, frames: range)
            let theirs = try WAVFormat.read(remote, frames: range)
            guard mine.sampleRate == 16_000, theirs.sampleRate == 16_000,
                  mine.samples.count == range.count
            else { throw LiveProcessingError.unsupportedAudio }
            let cleaned = cleaned ?? EchoCanceller.clean(mic: mine.samples, remote: theirs.samples, sampleRate: mine.sampleRate)
            let profile = cleaned?.echo ?? EchoCanceller.unchangedProfile(mic: mine.samples, sampleRate: mine.sampleRate)
            try await appendPCM(mic: cleaned?.samples ?? mine.samples, remote: theirs.samples, profile: profile, range: range)
        } catch {
            audioFailed(error)
        }
    }

    func append(cleaned: EchoCanceller.Result, remote: [Int16], rate: Int, range: Range<Int>) async {
        guard !failed, !isFinishing else { return }
        do {
            guard rate == 16_000, cleaned.samples.count == range.count, remote.count <= range.count else {
                throw LiveProcessingError.unsupportedAudio
            }
            try await appendPCM(mic: cleaned.samples, remote: remote, profile: cleaned.echo, range: range)
        } catch {
            audioFailed(error)
        }
    }

    private func audioFailed(_ error: Error) {
        failed = true
        Self.logger.notice("event=recording_preparation_failed phase=audio domain=\((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public)")
    }

    private func appendPCM(mic samples: [Int16], remote: [Int16], profile: EchoProfile, range: Range<Int>) async throws {
        guard range.lowerBound == frames else { throw LiveProcessingError.noncontiguousAudio }
        let base = echo ?? EchoProfile(frameDuration: profile.frameDuration, before: [], after: [])
        echo = base.appending(profile, at: Double(frames) / 16_000)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let render = remote.count == range.count ? remote : remote + Array(repeating: 0, count: range.count - remote.count)
        for (track, pcm) in [(Track.me, samples), (.remote, render)] {
            let writer: WAVWriter
            if let existing = writers[track] { writer = existing }
            else {
                writer = try WAVWriter(url: audioURL(track), sampleRate: 16_000)
                writers[track] = writer
            }
            let samples = pcm.map { Float($0) / 32_768 }
            writer.appendPCM(pcm)
            try writer.flush()
            if track == .me { micEnergy.append(samples) }
            try await session.append(samples: samples, track: track)
        }
        frames = range.upperBound
        // A summary checkpoint already snapshots both tracks. Hosted summaries need only the speaker cache.
        if !checkpointsEnabled, !checkpointsStopped, warmTask == nil, frames - warmFrames >= 30 * 16_000 {
            warmFrames = frames
            warmTask = Task {
                defer { warmTask = nil }
                do {
                    let snapshot = try await session.snapshot(tracks: audioURLs, final: false)
                    try await warmMic(snapshot)
                } catch {
                    Self.logger.debug("event=voiceprint_warm_failed")
                }
            }
        }
        let processed = await session.processedSeconds()
        if let mic = processed[.me], let remote = processed[.remote] {
            diarizedSeconds = max(diarizedSeconds, min(mic, remote))
        }
    }

    private func warmMic(_ snapshot: StreamingDiarizationSnapshot) async throws {
        guard !checkpointsStopped, let originalMic, let recordingMicEmbedder,
              let mic = snapshot.diarizations[.me] else { return }
        try await pipeline?.warmMicVoiceprints(mic, energy: micEnergy.energy, audio: originalMic, using: recordingMicEmbedder)
    }

    /// Whether speakers can be attributed while recording: the same pipeline that attaches them afterwards.
    nonisolated var canShowTranscript: Bool { pipeline != nil }

    private var captionFrames = 0

    /// Read each recorder flush independently of the ASR queue. Never feed raw
    /// audio to the cleaned stream or advance its checkpoint watermarks.
    func captionVoices(mic: URL, remote: URL, mode: RecordingMode, turns: [LiveCaptions.Turn] = []) async throws -> [CaptionVoice]? {
        // Batch preparation can lose its scratch files while the original recordings
        // remain readable. Caption previews use independent audio and model state.
        guard let session = session as? any CaptionDiarizationSession, let pipeline,
              !isFinishing, !checkpointsStopped else { return nil }
        let tracks: [(Track, URL)]
        switch mode {
        case .inPerson: tracks = [(.me, mic)]
        case .systemOnly: tracks = [(.remote, remote)]
        case .online: tracks = [(.me, mic), (.remote, remote)]
        }
        guard let end = try tracks.map({ try WAVFormat.frameCount($0.1) }).min(),
              end - captionFrames >= 8_000 else { return nil }
        if !turns.isEmpty {
            let result = try await timedVoices(turns, mic: mic, remote: remote, mode: mode, pipeline: pipeline, available: end)
            captionFrames = end
            return result
        }
        var voices: [CaptionVoice] = []
        for (track, url) in tracks {
            try Task.checkCancellation()
            let heard = try await session.captionPreview(track: track, audio: url, through: end)
            voices += await pipeline.captionVoices(in: heard, track: track)
        }
        captionFrames = end
        return voices.sorted { $0.range.end < $1.range.end }
    }

    private struct VoiceSample {
        let source: String
        let vector: Embedding
        let owner: CaptionVoice
    }
    private var samples: [VoiceSample] = []
    private var turnOwners: [Int: CaptionVoice] = [:]
    // A short negative match is provisional. Revisit the same microphone
    // turn as more speech arrives, never a different track or a named voice.
    private var recheckAt: [Int: Double] = [:]
    private var turnEmbedders: [Track: any SpeakerEmbedder] = [:]
    private var singleTrack: Track?
    private var settledTurns: [CaptionVoice] = []

    // Cloud labels can combine distinct voices. Compare a short, fixed audio
    // span per turn, independent of when the provider finalizes the text.
    private func timedVoices(_ turns: [LiveCaptions.Turn], mic: URL, remote: URL, mode: RecordingMode,
                             pipeline: MeetingProcessingPipeline, available: Int) async throws -> [CaptionVoice] {
        let oldest = turns.first?.id ?? 0
        turnOwners = turnOwners.filter { $0.key >= oldest }
        recheckAt = recheckAt.filter { $0.key >= oldest }
        var result: [CaptionVoice] = []
        for turn in turns {
            try Task.checkCancellation()
            if let cached = turnOwners[turn.id],
               cached.sourceKey != turn.source || cached.range.overlap(with: turn.range) <= 0 {
                turnOwners[turn.id] = nil
                recheckAt[turn.id] = nil
            }
            let target = recheckAt[turn.id] ?? 2
            let start = turn.range.start
            let recorded = Double(available) / 16_000 - start
            let duration = turn.range.duration
            // Bound the wait even when a provider stalls on its last partial.
            // Rechecks only examine speech covered by the current turn.
            let bounded = turn.settled || turn.id != turns.last?.id
            let length = min(target, recorded, bounded || target > 2 ? duration : target)
            let ready = length >= target || (bounded && length >= duration - 0.05) ||
                (target == 3 && recorded >= 3.5)
            if (turnOwners[turn.id] == nil || recheckAt[turn.id] != nil) && ready && length > 0 {
                let end = start + length
                let range = TimeRange(start: start, end: end)
                let track: Track
                switch mode {
                case _ where target > 2: track = .me
                case .inPerson: track = .me
                case .systemOnly: track = .remote
                case .online:
                    let frames = Int(start * 16_000)..<Int(end * 16_000)
                    track = try QuietCut.isSilent(WAVFormat.read(remote, frames: frames).samples) ? .me : .remote
                }
                let cluster = ClusterID(turn.source)
                let audio = track == .me ? mic : remote
                // Each embedding cache belongs to one append-only recording track.
                if turnEmbedders[track] == nil {
                    turnEmbedders[track] = (pipeline.embedder as? any RecordingVoiceprintFactory)?.makeRecordingEmbedder()
                }
                let vectors = try await turnEmbedders[track]?.voiceprints(track: audio, segments: [.init(cluster: cluster, range: range)], includingBrief: true)
                let vector = vectors?.brief[cluster]?.first ?? vectors?.kept[cluster]?.first
                let score = track == .me ? await pipeline.voiceprints.similarityToUser(vector.map { [$0] } ?? []) : nil
                let direct = (score ?? -.infinity) >= pipeline.thresholds.user
                // Only a direct enrollment match can seed this recording. A
                // session match cannot teach the next turn or change the store.
                let reference: CaptionVoice?
                if !direct, let vector, let score, score >= pipeline.thresholds.suggest,
                   let nearest = samples.max(by: { $0.vector.cosineSimilarity(to: vector) < $1.vector.cosineSimilarity(to: vector) }),
                   nearest.owner.speaker == .me, nearest.vector.cosineSimilarity(to: vector) >= pipeline.thresholds.user,
                   case .none = await pipeline.voiceprints.match([vector], thresholds: pipeline.thresholds) {
                    reference = nearest.owner
                } else {
                    reference = nil
                }
                let matched = direct || reference != nil
                let retry = score != nil && !matched && target < 5 && (!bounded || duration > length + 0.05)
                recheckAt[turn.id] = retry ? (target == 2 ? 3 : 5) : nil
                // Wait for another second only on a plausible self match.
                // A negative retry never replaces an existing speaker.
                if retry && target == 2 && (score ?? 0) >= pipeline.thresholds.suggest { continue }
                if matched || turnOwners[turn.id] == nil {
                    let owner: CaptionVoice
                    if let reference {
                        owner = reference
                    } else {
                        owner = await identify(turn, vector: vector, pipeline: pipeline, matchedUser: direct)
                    }
                    if matched, let old = turnOwners[turn.id] {
                        samples.removeAll { $0.owner.range == old.range && $0.owner.appearance == old.appearance && old.range.start == start }
                    }
                    turnOwners[turn.id] = CaptionVoice(range: turn.range, speaker: owner.speaker,
                                                      appearance: owner.appearance, sourceKey: turn.source)
                    if case .me = owner.speaker { recheckAt[turn.id] = nil }
                    if case .person = owner.speaker { recheckAt[turn.id] = nil }
                }
            }
            if let owner = turnOwners[turn.id] {
                result.append(CaptionVoice(range: turn.range, speaker: owner.speaker, appearance: owner.appearance,
                                           sourceKey: turn.source))
            }
        }
        if mode != .online {
            singleTrack = mode == .inPerson ? .me : .remote
            settledTurns = turns.compactMap { turn in
                guard turn.settled, let owner = turnOwners[turn.id],
                      samples.contains(where: { $0.owner.appearance == owner.appearance }) else { return nil }
                return CaptionVoice(range: turn.range, speaker: owner.speaker, appearance: owner.appearance)
            }
        }
        return result
    }

    private func identify(_ turn: LiveCaptions.Turn, vector: Embedding?,
                          pipeline: MeetingProcessingPipeline, matchedUser: Bool) async -> CaptionVoice {
        if let vector, matchedUser {
            let portrait = await pipeline.voiceprints.user().map { SpeakerAppearance(person: $0.id, portraitID: $0.portraitID) }
            let owner = CaptionVoice(range: turn.range, speaker: .me, appearance: portrait ?? .init(key: "me"))
            if !samples.contains(where: { $0.owner.speaker == .me && $0.source == turn.source }) {
                samples.append(.init(source: turn.source, vector: vector, owner: owner))
            }
            return owner
        }
        if let vector {
            if case .autoName(let id, _) = await pipeline.voiceprints.match([vector], thresholds: pipeline.thresholds),
               let person = await pipeline.voiceprints.person(id) {
                let owner = CaptionVoice(range: turn.range, speaker: .person(person.name),
                                         appearance: .init(person: id, portraitID: person.portraitID))
                if !samples.contains(where: { $0.owner.appearance == owner.appearance && $0.source == turn.source }) {
                    samples.append(.init(source: turn.source, vector: vector, owner: owner))
                }
                return owner
            }
            let closest = samples.map { ($0, $0.vector.cosineSimilarity(to: vector)) }.max { $0.1 < $1.1 }
            if let (sample, score) = closest, score >= pipeline.thresholds.autoName,
               sample.owner.speaker != .me { return sample.owner }
        } else {
            // A provider label can represent several different people. Never
            // carry a name across a short reply if that label was ambiguous.
            let candidates = samples.filter { $0.source == turn.source }
            if let previous = candidates.last, candidates.allSatisfy({ $0.owner.appearance == previous.owner.appearance }),
               previous.owner.speaker != .me {
                return previous.owner
            }
        }
        let key = samples.contains(where: { $0.source == turn.source }) ? "\(turn.source)-\(turn.id)" : turn.source
        let owner = CaptionVoice(range: turn.range, speaker: .unnamed(key), appearance: .init(key: key))
        if let vector { samples.append(.init(source: turn.source, vector: vector, owner: owner)) }
        return owner
    }

    func setTranscriptSink(_ sink: CoveredTranscriptSink?) { transcriptSink = sink }

    /// Hands the newest words and the speakers settled so far to the sink without delaying the next piece.
    /// Only the latest request is kept; a failure leaves the lines already shown.
    func updateTranscript(_ transcription: Transcription, manifest: RecordingManifest) {
        guard transcriptSink != nil, pipeline != nil, !failed, !isFinishing else { return }
        pendingTranscript = CheckpointRequest(transcription: transcription, manifest: manifest, seconds: Double(frames) / 16_000)
        guard transcriptTask == nil else { return }
        transcriptTask = Task { await self.publishTranscripts() }
    }

    private func publishTranscripts() async {
        defer { transcriptTask = nil }
        while let request = pendingTranscript, let pipeline, let sink = transcriptSink, !failed, !isFinishing, !Task.isCancelled {
            pendingTranscript = nil
            let snapshot: StreamingDiarizationSnapshot
            do {
                snapshot = try await session.preview(tracks: audioURLs)
            } catch {
                guard !Task.isCancelled, !isFinishing else { return }
                Self.logger.notice("event=speaker_preview_failed domain=\((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public)")
                do {
                    snapshot = try await session.snapshot(tracks: audioURLs, final: false)
                } catch {
                    Self.logger.error("event=speaker_snapshot_failed domain=\((error as NSError).domain, privacy: .public) code=\((error as NSError).code, privacy: .public)")
                    continue
                }
            }
            guard !isFinishing, !failed else { return }
            let covered = min(snapshot.processedSeconds[.me] ?? 0, snapshot.processedSeconds[.remote] ?? 0, request.seconds)
            guard covered > 0 else { continue }
            let manifest = request.manifest
            let metadata = MeetingMetadata(title: manifest.title, startedAt: manifest.startedAt, duration: covered,
                                           platform: manifest.platform,
                                           timeZoneIdentifier: manifest.timeZoneIdentifier ?? TimeZone.current.identifier)
            let prefix = Transcription(me: request.transcription.me.before(covered), remote: request.transcription.remote.before(covered))
            let lines = await pipeline.liveTranscript(transcription: prefix, diarizations: snapshot.diarizations, echo: echo,
                                                      metadata: metadata, audioURLs: audioURLs, micEnergy: micEnergy.energy)
            guard !isFinishing, !failed, !Task.isCancelled else { return }
            await sink(lines, covered)
        }
    }

    public func checkpoint(_ transcription: Transcription, manifest: RecordingManifest) async {
        let seconds = Double(frames) / 16_000
        guard checkpointsEnabled, pipeline != nil, !failed, !isFinishing, !checkpointsStopped, seconds - lastSuccessfulInputSeconds >= 30 else { return }
        // A slow LLM must not lose the newest prefix when recording pauses or no further
        // piece arrives. Retain one latest request, rather than a queue of obsolete drafts.
        pendingCheckpoint = CheckpointRequest(transcription: transcription, manifest: manifest, seconds: seconds)
        guard !checkpointInProgress else { return }
        checkpointInProgress = true
        await startNextCheckpoint()
    }

    private func startNextCheckpoint() async {
        guard let pipeline, !failed, !isFinishing, !checkpointsStopped, let request = pendingCheckpoint else {
            pendingCheckpoint = nil
            checkpointInProgress = false
            return
        }
        pendingCheckpoint = nil
        guard request.seconds - lastSuccessfulInputSeconds >= 30 else {
            checkpointInProgress = false
            return
        }
        do {
            let snapshot = try await session.snapshot(tracks: audioURLs, final: false)
            guard await canCheckpoint() else { checkpointInProgress = false; return }
            try? await warmMic(snapshot)
            guard await canCheckpoint() else { checkpointInProgress = false; return }
            let processed = min(snapshot.processedSeconds[.me] ?? 0, snapshot.processedSeconds[.remote] ?? 0)
            diarizedSeconds = max(diarizedSeconds, processed)
            // Appends may arrive during snapshot creation; the request contains words only
            // through its captured input watermark, even if model state is further ahead.
            let covered = min(processed, request.seconds)
            guard covered > 0 else { await startNextCheckpoint(); return }
            // Avoid lending the LLM words whose speaker frames have not arrived yet.
            let prefix = Transcription(me: request.transcription.me.before(covered), remote: request.transcription.remote.before(covered))
            let manifest = request.manifest
            let metadata = MeetingMetadata(title: manifest.title, startedAt: manifest.startedAt,
                                           duration: covered, platform: manifest.platform,
                                           timeZoneIdentifier: manifest.timeZoneIdentifier ?? TimeZone.current.identifier)
            let draft = await pipeline.recordingDraft(transcription: prefix, diarizations: snapshot.diarizations,
                echo: echo, metadata: metadata, highlights: manifest.highlights.map(Highlight.init(time:)), audioURLs: audioURLs, micEnergy: micEnergy.energy)
            guard await canCheckpoint() else { checkpointInProgress = false; return }
            let preparedThrough = draft.utterances.map(\.range.end).max() ?? 0
            checkpointTask = Task {
                guard await self.canCheckpoint() else {
                    self.checkpointTask = nil
                    self.checkpointInProgress = false
                    return
                }
                let succeeded: Bool
                if draft.utterances.isEmpty { succeeded = true }
                else { succeeded = await pipeline.precomputeRecording(draft) }
                await self.completedCheckpoint(preparedThrough, audioSeconds: draft.metadata.duration,
                                               inputSeconds: request.seconds, succeeded: succeeded)
            }
        } catch {
            // The next checkpoint retries; finalization can still use the streaming model state.
            Self.logger.notice("event=recording_preparation_failed phase=checkpoint")
            await startNextCheckpoint()
        }
    }

    private func completedCheckpoint(_ seconds: TimeInterval, audioSeconds: TimeInterval,
                                     inputSeconds: TimeInterval, succeeded: Bool) async {
        if succeeded, !failed {
            checkpointSeconds = seconds
            checkpointAudioSeconds = audioSeconds
            lastSuccessfulInputSeconds = inputSeconds
        }
        checkpointTask = nil
        Self.logger.info("event=recording_checkpoint audio_seconds=\(seconds, privacy: .public) succeeded=\(succeeded, privacy: .public)")
        await startNextCheckpoint()
    }

    // Only reconcile an unambiguous single-track recording. Keep the offline
    // boundaries, and recompute its voiceprints on the original clean spans.
    static func refinedSegments(_ heard: Diarization, evidence: [CaptionVoice]) -> [Diarization.Segment]? {
        guard heard.overlaps.isEmpty, !heard.segments.isEmpty, !evidence.isEmpty else { return nil }
        let original = Set(heard.segments.map(\.cluster))
        let keys = Set(evidence.map(\.appearance.key))
        guard keys.count > original.count, keys.count <= 8 else { return nil }
        var result: [Diarization.Segment] = []
        var durations: [ClusterID: Double] = [:]
        var cursor = 0
        for segment in heard.segments {
            while cursor < evidence.count && evidence[cursor].range.end <= segment.range.start { cursor += 1 }
            guard cursor < evidence.count else { return nil }
            let turn = evidence[cursor]
            guard turn.range.overlap(with: segment.range) >= segment.range.duration * 0.6,
                  cursor + 1 == evidence.count || evidence[cursor + 1].range.start >= segment.range.end else { return nil }
            let cluster = ClusterID(turn.appearance.key)
            durations[cluster, default: 0] += segment.range.duration
            result.append(.init(cluster: cluster, range: segment.range))
        }
        guard durations.count == keys.count, durations.values.allSatisfy({ $0 >= SpeakerGate.minForegroundSpeech }) else { return nil }
        return result
    }

    private func reconcile(_ snapshot: StreamingDiarizationSnapshot) async -> StreamingDiarizationSnapshot {
        guard let track = singleTrack, let heard = snapshot.diarizations[track], let turnEmbedder = turnEmbedders[track],
              let segments = Self.refinedSegments(heard, evidence: settledTurns),
              let vectors = try? await turnEmbedder.voiceprints(track: audioURL(track), segments: segments, includingBrief: true)
        else { return snapshot }
        var revised = snapshot.diarizations
        revised[track] = Diarization(segments: segments, overlaps: [], embeddings: vectors.kept, briefEmbeddings: vectors.brief)
        return StreamingDiarizationSnapshot(diarizations: revised, processedSeconds: snapshot.processedSeconds)
    }

    public func finish() async {
        guard !isFinishing else { return }
        isFinishing = true
        pendingCheckpoint = nil
        pendingTranscript = nil
        await transcriptTask?.value
        await warmTask?.value
        defer { closeAudio() }
        guard !failed else { return }
        do {
            let snapshot = try await session.snapshot(tracks: audioURLs, final: true)
            finalSnapshot = await reconcile(snapshot)
            Self.logger.info("event=live_diarization_complete")
            diarizedSeconds = min(finalSnapshot?.processedSeconds[.me] ?? 0, finalSnapshot?.processedSeconds[.remote] ?? 0)
        } catch {
            failed = true
            Self.logger.notice("event=recording_preparation_failed phase=finish")
        }
    }

    /// Stop starting speculative work as soon as recording stops. The active LLM request can
    /// still warm the cache, and append remains available for the final transcription pieces.
    public func stopCheckpoints() {
        checkpointsStopped = true
        pendingCheckpoint = nil
    }

    private func canCheckpoint() async -> Bool {
        guard !isFinishing, !checkpointsStopped else { return false }
        let current = await configurationIsCurrent()
        guard current, !failed else { await discard(); return false }
        return !isFinishing && !checkpointsStopped
    }

    public func discard() async {
        failed = true
        isFinishing = true
        pendingCheckpoint = nil
        pendingTranscript = nil
        transcriptTask?.cancel()
        await transcriptTask?.value
        warmTask?.cancel()
        await warmTask?.value
        checkpointTask?.cancel()
        checkpointTask = nil
        closeAudio()
    }

    private func closeAudio() {
        for writer in writers.values { try? writer.close() }
        writers = [:]
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Returns false when the ordinary full-audio separation must run instead.
    public func attach(_ transcription: Transcription, to id: MeetingID) async throws -> Bool {
        guard let pipeline, !failed, let finalSnapshot else { return false }
        try await pipeline.attachRecording(transcription, diarizations: finalSnapshot.diarizations, echo: echo, to: id, micEnergy: micEnergy.energy, recordingMicEmbedder: recordingMicEmbedder)
        return true
    }

    public func progress(transcribedSeconds: TimeInterval) -> LiveProcessingProgress {
        LiveProcessingProgress(transcribedSeconds: transcribedSeconds, diarizedSeconds: diarizedSeconds,
            checkpointSeconds: checkpointSeconds, checkpointBusy: checkpointInProgress,
            recordingProcessingEnabled: !failed, checkpointAudioSeconds: checkpointAudioSeconds)
    }

    private var audioURLs: [Track: URL] { [.me: audioURL(.me), .remote: audioURL(.remote)] }
    private func audioURL(_ track: Track) -> URL { scratch.appending(path: "\(track.rawValue).wav") }
    private enum LiveProcessingError: Error { case noncontiguousAudio, unsupportedAudio }
}

private extension TrackTranscript {
    func before(_ time: TimeInterval) -> TrackTranscript {
        // Live STT is unlabeled; the final pipeline retains the complete, untrimmed transcript.
        TrackTranscript(source: source, content: .unlabeled(words.filter { $0.range.end <= time }))
    }
}
