import FluidAudio
import Foundation
import MM2TCore

actor NemotronStreamingSession: CaptionDiarizationSession {
    private final class TrackState {
        let model: Nemotron3Diarizer
        var probabilities: [Float] = []
        var frames = 0
        var samples = 0
        var cache = VoiceprintCache()

        init(models: Nemotron3Models) {
            model = Nemotron3Diarizer(config: .offline, models: models)
        }

        func collect(_ chunks: [Nemotron3ChunkResult]) {
            for chunk in chunks {
                probabilities.append(contentsOf: chunk.probabilities)
                frames += chunk.frameCount
            }
        }

        // The offline stream waits for 30.4 s. For display, run a padded step on just the
        // new audio, carrying speaker history across steps. Leave fractional 80 ms encoder
        // frames for the next call so time never drifts over a long meeting.
        func advancePreview(audio: SpanAudioSource, through end: Int) throws {
            let config = model.config
            let stride = config.subsamplingFactor * 160
            while end - samples >= stride {
                try Task.checkCancellation()
                let count = min(config.chunkLen, (end - samples) / stride) * stride
                var pcm = [Float](repeating: 0, count: count)
                try audio.copySamples(into: &pcm, offset: samples, count: count)
                let length = count / 160
                let features = AudioMelSpectrogram().computeFlatTransposed(audio: pcm, paddingMode: .center,
                                                                           expectedFrameCount: length)
                var loader = Nemotron3FeatureLoader(config: config, featSeq: features.mel, featLength: length,
                                                    featSeqLength: length)
                guard let chunk = loader.next() else { return }
                let result = try model.step(chunkFeatures: chunk.features, chunkMelLength: length,
                                            leftOffsetMel: 0, rightOffsetMel: 0)
                collect([result])
                samples += count
            }
        }

        var turns: [Diarization.Segment] {
            Nemotron3Diarizer.segments(probabilities: probabilities, frameCount: frames,
                                       numSpeakers: model.config.numSpeakers).map {
                Diarization.Segment(cluster: ClusterID("S\($0.speakerIndex + 1)"),
                                    range: TimeRange(start: Double($0.startSeconds), end: Double($0.endSeconds)))
            }
        }

        var processedSeconds: TimeInterval { min(Double(frames) * 0.01, Double(samples) / 16_000) }
    }

    private let states: [Track: TrackState]
    private let models: Nemotron3Models
    private var captions: [Track: TrackState] = [:]
    private let previews: [Track: TrackState]
    private let embedder: VoiceprintEmbedder
    private var finished = false
    private var failure: (any Error)?
    private var snapshotBusy = false
    private var snapshotWaiters: [CheckedContinuation<Void, Never>] = []

    init(models: sending Nemotron3Models, embedder: VoiceprintEmbedder) {
        self.models = models
        states = Dictionary(uniqueKeysWithValues: Track.allCases.map { ($0, TrackState(models: models)) })
        previews = Dictionary(uniqueKeysWithValues: Track.allCases.map { ($0, TrackState(models: models)) })
        self.embedder = embedder
    }

    func captionPreview(track: Track, audio url: URL, through samples: Int) async throws -> Diarization {
        guard !finished else { throw StreamingDiarizationError.finished }
        let audio = try SpanAudioSource(url: url)
        guard audio.sampleCount >= samples else { throw StreamingDiarizationError.incompleteAudio(track) }
        let state = captions[track, default: TrackState(models: models)]
        captions[track] = state
        // Match the recorder's one-second flush boundaries even after a cold
        // model load. Feeding a backlog as one padded chunk changes the voice
        // history for the entire meeting. advancePreview retains sub-frame tails.
        let rate = 16_000
        let nextSecond = (state.samples + rate - 1) / rate + 1
        for end in stride(from: nextSecond * rate, to: samples, by: rate) {
            try state.advancePreview(audio: audio, through: end)
        }
        try state.advancePreview(audio: audio, through: samples)
        let turns = state.turns
        let result = try await embedder.incrementalVoiceprints(audio: audio, segments: turns, cache: state.cache)
        state.cache = result.cache
        return Diarization(segments: turns, overlaps: SpeakerTurns.overlaps(turns),
                           embeddings: result.kept, briefEmbeddings: result.brief)
    }

    func append(samples: [Float], track: Track) throws {
        if let failure { throw failure }
        guard !finished else { throw StreamingDiarizationError.finished }
        guard !samples.isEmpty, let state = states[track] else { return }
        try Task.checkCancellation()
        do {
            state.model.appendAudio(samples)
            state.samples += samples.count
            state.collect(try state.model.processBufferedAudio())
        } catch {
            failure = error
            throw error
        }
    }

    func processedSeconds() -> [Track: TimeInterval] {
        states.mapValues { settledSeconds($0) }
    }

    private func settledSeconds(_ state: TrackState) -> TimeInterval {
        // A short turn can cross the 0.2 s minimum on the next append, then bridge a
        // preceding 0.5 s pause. Keep that mutable boundary out of the public watermark.
        finished ? state.processedSeconds
            : max(0, state.processedSeconds - NemotronDiarizer.gapBridging - 0.2)
    }

    func snapshot(tracks: [Track: URL], final: Bool) async throws -> StreamingDiarizationSnapshot {
        try await serializedSnapshot(tracks: tracks, final: final, preview: false)
    }

    func preview(tracks: [Track: URL]) async throws -> StreamingDiarizationSnapshot {
        try await serializedSnapshot(tracks: tracks, final: false, preview: true)
    }

    private func serializedSnapshot(tracks: [Track: URL], final: Bool, preview: Bool) async throws -> StreamingDiarizationSnapshot {
        // Actor reentrancy permits new audio while embeddings run, but snapshots must retain
        // their own frame watermark and may not race to replace each other's span caches.
        if snapshotBusy {
            await withCheckedContinuation { snapshotWaiters.append($0) }
        } else {
            snapshotBusy = true
        }
        defer {
            if snapshotWaiters.isEmpty { snapshotBusy = false }
            else { snapshotWaiters.removeFirst().resume() }
        }
        try Task.checkCancellation()
        if preview && !finished {
            for track in Track.allCases {
                guard let url = tracks[track] else { throw StreamingDiarizationError.missingTrack(track) }
                let audio = try SpanAudioSource(url: url)
                let end = states[track]!.samples
                guard audio.sampleCount >= end else { throw StreamingDiarizationError.incompleteAudio(track) }
                try previews[track]!.advancePreview(audio: audio, through: end)
            }
            return try await makeSnapshot(tracks: tracks, final: false, states: previews)
        }
        return try await makeSnapshot(tracks: tracks, final: final, states: states)
    }

    private func makeSnapshot(tracks: [Track: URL], final: Bool, states: [Track: TrackState]) async throws -> StreamingDiarizationSnapshot {
        if let failure { throw failure }
        if final, !finished {
            finished = true
            do {
                for track in Track.allCases {
                    guard let state = states[track] else { continue }
                    state.collect(try state.model.finishStream())
                }
            } catch {
                failure = error
                throw error
            }
        }
        let captured = Track.allCases.map { track in
            let state = states[track]!
            return (track, state.turns, settledSeconds(state), state.cache, state.samples)
        }
        var diarizations: [Track: Diarization] = [:]
        var processed: [Track: TimeInterval] = [:]
        for (track, capturedTurns, seconds, cache, samples) in captured {
            try Task.checkCancellation()
            processed[track] = seconds
            var turns = capturedTurns
            var kept: [ClusterID: [Embedding]] = [:]
            var brief: [ClusterID: [Embedding]] = [:]
            if samples > 0 {
                guard let url = tracks[track] else { throw StreamingDiarizationError.missingTrack(track) }
                let audio = try SpanAudioSource(url: url)
                guard audio.sampleCount >= (final ? samples : Int((seconds * 16_000).rounded())) else {
                    throw StreamingDiarizationError.incompleteAudio(track)
                }
                if final, track == .remote {
                    // A whole-track gain is only knowable after capture. Warm snapshots use the live turns.
                    let gain = try RemoteDiarizationGain.measure(in: audio)
                    if gain > 1, let model = states[track]?.model {
                        turns = try NemotronDiarizer.turns(of: audio, with: model, gain: gain)
                    }
                }
                let result = try await embedder.incrementalVoiceprints(audio: audio, segments: turns, cache: cache)
                kept = result.kept
                brief = result.brief
                states[track]?.cache = result.cache
            }
            let segments = SpeakerTurns.bridgingGaps(turns, shorterThan: NemotronDiarizer.gapBridging)
            diarizations[track] = Diarization(segments: segments, overlaps: SpeakerTurns.overlaps(segments),
                                             embeddings: kept, briefEmbeddings: brief)
        }
        return StreamingDiarizationSnapshot(diarizations: diarizations, processedSeconds: processed)
    }
}
