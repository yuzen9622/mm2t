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
        var previews: [Track: Diarization] = [:]
        for (track, url) in tracks {
            try Task.checkCancellation()
            previews[track] = try await session.captionPreview(track: track, audio: url, through: end)
        }
        let result: [CaptionVoice]
        if turns.isEmpty {
            var voices: [CaptionVoice] = []
            for (track, heard) in previews {
                voices += await pipeline.captionVoices(in: heard, track: track)
            }
            result = voices.sorted { $0.range.end < $1.range.end }
        } else {
            result = try await timedVoices(turns, mic: mic, remote: remote, mode: mode, pipeline: pipeline,
                                           available: end, previews: previews)
        }
        captionFrames = end
        return result
    }

    private struct ShortSample {
        let source: String
        let track: Track
        let range: TimeRange
        let vector: Embedding?
    }
    // Only a direct enrollment match can anchor a later turn of the same
    // acoustic cluster. A session match cannot train another match.
    private var userAnchors: [String: Embedding] = [:]
    private var shortSamples: [Int: ShortSample] = [:]
    private var turnOwners: [Int: CaptionVoice] = [:]
    private var turnEmbedders: [Track: any SpeakerEmbedder] = [:]
    private var singleTrack: Track?
    private var settledTurns: [CaptionVoice] = []

    // The provider locates the words. Only the acoustic session owns speaker IDs.
    // A brief miss stays pending and is revisited as the cluster accumulates speech.
    private func timedVoices(_ turns: [LiveCaptions.Turn], mic: URL, remote: URL, mode: RecordingMode,
                             pipeline: MeetingProcessingPipeline, available: Int,
                             previews: [Track: Diarization]) async throws -> [CaptionVoice] {
        let active = Set(turns.map(\.id))
        turnOwners = turnOwners.filter { active.contains($0.key) }
        shortSamples = shortSamples.filter { active.contains($0.key) }
        var evidence: [Track: CaptionClusters] = [:]
        for (track, heard) in previews {
            evidence[track] = CaptionClusters(heard, voices: await pipeline.captionVoices(in: heard, track: track))
        }
        let people = await pipeline.voiceprints.allPersons()
        let user = people.first { $0.isUser == true }
        let enrollment = user.map {
            CaptionEnrollment(user: $0, others: people.filter { $0.isUser != true }.flatMap(\.embeddings),
                              thresholds: pipeline.thresholds)
        }
        var samples: [Int: CaptionEnrollment.Sample] = [:]
        var anonymous: [Int: CaptionVoice] = [:]
        var unclaimed: [Int: Embedding] = [:]
        let seconds = Double(available) / 16_000
        for turn in turns {
            try Task.checkCancellation()
            if let cached = turnOwners[turn.id],
               cached.sourceKey != turn.source || cached.range.overlap(with: turn.range) <= 0 {
                turnOwners[turn.id] = nil
            }
            if let owner = turnOwners[turn.id] {
                if owner.speaker == .me, let sample = shortSamples[turn.id], let vector = sample.vector,
                   sample.track == .me, evidence[.me]?.isClean(sample.range) == true {
                    samples[turn.id] = enrollment?.sample(vector, range: sample.range, cluster: nil)
                }
            } else {
                let recorded = Double(available) / 16_000 - turn.range.start
                let duration = min(turn.range.duration, recorded)
                guard turn.range.start >= 0, duration > 0,
                      duration >= 2 || (turn.settled && duration >= turn.range.duration - 0.05) else { continue }
                // Recheck the complete short phrase, including the fraction after two seconds.
                let length = turn.settled || duration < 3 ? min(duration, 5) : duration >= 5 ? 5.0 : 3.0
                let range = TimeRange(start: turn.range.start, end: turn.range.start + length)
                let track: Track
                switch mode {
                case .inPerson: track = .me
                case .systemOnly: track = .remote
                case .online:
                    let frames = Int(range.start * 16_000)..<Int(range.end * 16_000)
                    track = try QuietCut.isSilent(WAVFormat.read(remote, frames: frames).samples) ? .me : .remote
                }
                guard let history = evidence[track] else { continue }
                let cluster = history.dominant(in: turn.range)
                let clean = history.isClean(range)
                // A local speaker change inside a caption is not necessarily overlap.
                // Preserve its short-window evidence, but never pick an arbitrary cluster.
                let audible = history.hasSpeech(in: range)
                let labeled = turn.source.hasPrefix("stream-") && turn.settled && duration >= 1
                guard cluster != nil || (track == .me && clean && (audible || labeled)) else { continue }
                let window = track == .me && user != nil ? history.sampleRange(range, available: seconds) : range
                let sample = try await shortSample(for: turn, range: window, track: track,
                                                   audio: track == .me ? mic : remote, pipeline: pipeline)
                if clean, track == .me, let vector = sample.vector {
                    if audible {
                        samples[turn.id] = enrollment?.sample(vector, range: window, cluster: cluster?.voice.sourceKey)
                    }
                    if labeled, enrollment?.excludesEnrollment(vector) == true {
                        unclaimed[turn.id] = vector
                    }
                }
                guard let cluster, let identity = await resolve(sample, cluster: cluster, pipeline: pipeline,
                    user: track == .me ? user : nil, clean: clean) else { continue }
                let voice = CaptionVoice(range: turn.range, speaker: identity.speaker,
                                         appearance: identity.appearance, sourceKey: turn.source, captionID: turn.id)
                if case .unnamed = identity.speaker, samples[turn.id] != nil {
                    anonymous[turn.id] = voice
                } else {
                    turnOwners[turn.id] = voice
                    if identity.speaker != .me { samples[turn.id] = nil }
                }
            }
        }
        if let enrollment {
            for turn in turns where turnOwners[turn.id] == nil {
                guard let sample = samples[turn.id] else { continue }
                if enrollment.corroborated(sample, among: samples) {
                    turnOwners[turn.id] = CaptionVoice(range: turn.range, speaker: .me, appearance: .init(enrollment.user),
                                                      sourceKey: turn.source, captionID: turn.id)
                } else if seconds - turn.range.end >= 5 {
                    turnOwners[turn.id] = anonymous[turn.id]
                }
            }
        }
        if unclaimed.count >= 2, let history = evidence[.me] {
            recoverQuietTurns(turns, candidates: unclaimed, history: history)
        }
        let result = turns.compactMap { turn -> CaptionVoice? in
            guard let owner = turnOwners[turn.id] else { return nil }
            return CaptionVoice(range: turn.range, speaker: owner.speaker, appearance: owner.appearance,
                                sourceKey: turn.source, captionID: turn.id)
        }
        if mode != .online {
            singleTrack = mode == .inPerson ? .me : .remote
            settledTurns = turns.compactMap { turn in
                guard turn.settled, let owner = turnOwners[turn.id], shortSamples[turn.id]?.vector != nil else { return nil }
                return CaptionVoice(range: turn.range, speaker: owner.speaker, appearance: owner.appearance)
            }
        }
        return result
    }

    // If local VAD missed a quiet response, require both a recurring provider
    // label and independent acoustic contrast with the other voices in between.
    // Only an existing, unambiguous local cluster can supply an anonymous ID.
    private func recoverQuietTurns(_ turns: [LiveCaptions.Turn], candidates: [Int: Embedding], history: CaptionClusters) {
        var last: [String: Int] = [:]
        for (index, turn) in turns.enumerated() where turn.settled {
            defer { last[turn.source] = index }
            guard let earlier = last[turn.source], index > earlier + 1,
                  let current = candidates[turn.id], turnOwners[turn.id] == nil else { continue }
            let prior = turns[earlier]
            guard let first = candidates[prior.id], turnOwners[prior.id] == nil,
                  turn.range.end - prior.range.start <= 8 else { continue }
            let pair = [prior, turn]
            let matches = pair.compactMap { history.dominant(in: $0.range) }
            guard matches.count == 1, let cluster = matches.first,
                  cluster.voice.speaker == nil || cluster.voice.speaker == .unnamed(cluster.voice.sourceKey),
                  pair.contains(where: { !history.hasSpeech(in: $0.range) }) else { continue }
            let contrast = turns[(earlier + 1)..<index]
            let similarity = first.cosineSimilarity(to: current)
            guard similarity > 0, contrast.allSatisfy({ other in
                guard other.settled, other.range.start >= prior.range.end, other.range.end <= turn.range.start,
                      let sample = shortSamples[other.id], sample.track == .me, let vector = sample.vector,
                      history.isClean(sample.range) else { return false }
                return similarity > max(first.cosineSimilarity(to: vector), current.cosineSimilarity(to: vector))
            }) else { continue }
            let key = cluster.voice.sourceKey
            for phrase in pair {
                turnOwners[phrase.id] = CaptionVoice(range: phrase.range, speaker: .unnamed(key), appearance: .init(key: key),
                                                     sourceKey: phrase.source, captionID: phrase.id)
            }
        }
    }

    private func shortSample(for turn: LiveCaptions.Turn, range: TimeRange, track: Track, audio: URL,
                             pipeline: MeetingProcessingPipeline) async throws -> ShortSample {
        if let sample = shortSamples[turn.id], sample.source == turn.source,
           sample.track == track, sample.range == range { return sample }
        if turnEmbedders[track] == nil {
            turnEmbedders[track] = (pipeline.embedder as? any RecordingVoiceprintFactory)?.makeRecordingEmbedder()
        }
        let id = ClusterID(turn.source)
        let vectors = try await turnEmbedders[track]?.voiceprints(track: audio,
            segments: [.init(cluster: id, range: range)], includingBrief: true)
        let vector = vectors?.brief[id]?.first ?? vectors?.kept[id]?.first
        let sample = ShortSample(source: turn.source, track: track, range: range, vector: vector)
        shortSamples[turn.id] = sample
        return sample
    }

    private func resolve(_ sample: ShortSample, cluster: CaptionClusters.Match,
                         pipeline: MeetingProcessingPipeline, user: Person?, clean: Bool) async -> CaptionVoice? {
        let short = sample.vector.map { [$0] } ?? []
        let score = user == nil ? nil : await pipeline.voiceprints.similarityToUser(short)
        let direct = (score ?? -.infinity) >= pipeline.thresholds.user
        let long = cluster.voice
        let known = await pipeline.voiceprints.match(short, thresholds: pipeline.thresholds)
        if case .autoName(let id, _) = known,
           let person = await pipeline.voiceprints.person(id) {
            guard !direct, long.speaker != .me else { return nil }
            if case .person = long.speaker, long.appearance.key != id.description { return nil }
            return CaptionVoice(range: sample.range, speaker: .person(person.name), appearance: .init(person))
        }
        if direct, let user, let vector = sample.vector {
            if case .person = long.speaker { return nil }
            if clean { userAnchors[long.sourceKey] = vector }
            return CaptionVoice(range: sample.range, speaker: .me, appearance: .init(user))
        }
        if long.speaker == .me {
            // A very different voice can be an interjection in an otherwise stable cluster.
            if let score, score < pipeline.thresholds.suggest { return nil }
            return long
        }
        if case .person = long.speaker { return long }
        if let user, let vector = sample.vector, let score, score >= pipeline.thresholds.suggest,
           case .none = known, let anchor = userAnchors[long.sourceKey],
           anchor.cosineSimilarity(to: vector) >= pipeline.thresholds.user {
            return CaptionVoice(range: sample.range, speaker: .me, appearance: .init(user))
        }
        guard case .unnamed = long.speaker, cluster.speech + 1.0 / 16_000 >= SpeakerGate.minForegroundSpeech else { return nil }
        if let user {
            // A weak first phrase is not evidence of a new person. Allow additional
            // clean speech before publishing a competing anonymous identity.
            guard let aggregate = cluster.vector else { return nil }
            let plausible = user.embeddings.contains { $0.cosineSimilarity(to: aggregate) >= pipeline.thresholds.suggest }
            if (plausible || (score ?? 0) >= pipeline.thresholds.suggest) && cluster.speech < 5 { return nil }
        }
        return long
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
