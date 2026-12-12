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
        Self.logger.notice("event=recording_preparation_failed phase=audio reason=\(String(describing: type(of: error)), privacy: .public)")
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
                guard !Task.isCancelled, !isFinishing,
                      let settled = try? await session.snapshot(tracks: audioURLs, final: false) else { continue }
                snapshot = settled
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
            finalSnapshot = try await session.snapshot(tracks: audioURLs, final: true)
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
