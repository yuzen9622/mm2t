import CERes2Net
import FluidAudio
import Foundation
import MM2TCore

/// CPU voiceprints averaged over each speaker's clean, single-speaker speech.
public actor VoiceprintEmbedder: RecordingVoiceprintFactory {
    public static let dimensions = 192
    public static let modelIdentifier = "3dspeaker-eres2netv2-zh-cn-16k-common-eda0bf86"
    public nonisolated var dimensions: Int { Self.dimensions }
    public nonisolated var modelID: String? { Self.modelIdentifier }

    public static let defaultMinimumSpeech: TimeInterval = 8

    public let models: DiarizationModels
    public let minimumSpeech: TimeInterval
    private var loaded: CPUExtractor?

    public init(models: DiarizationModels, minimumSpeech: TimeInterval = VoiceprintEmbedder.defaultMinimumSpeech) {
        self.models = models
        self.minimumSpeech = minimumSpeech
    }

    public nonisolated func makeRecordingEmbedder() -> any SpeakerEmbedder {
        RecordingMicEmbedder(model: self)
    }

    /// One isolated, mono 16 kHz participant sample. Keep live audio in memory.
    package func participantVoice(_ samples: [Float]) async throws -> [Embedding] {
        let cluster = ClusterID("participant")
        let segment = Diarization.Segment(cluster: cluster, range: .init(start: 0, end: Double(samples.count) / 16000))
        let result = try await incrementalVoiceprints(audio: ArrayAudioSampleSource(samples: samples), segments: [segment],
                                                      includingBrief: false, cache: VoiceprintCache())
        return result.kept[cluster] ?? []
    }

    public func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
        try await voiceprints(track: track, segments: segments, includingBrief: false).kept
    }

    /// `kept` and `brief` for every cluster of `segments` on a recorded track.
    public func voiceprints(track: URL, segments: [Diarization.Segment], includingBrief: Bool) async throws
        -> (kept: [ClusterID: [Embedding]], brief: [ClusterID: [Embedding]]) {
        let audio = try TrackAudio(converting: track)
        defer { audio.remove() }
        return try await voiceprints(audio: audio, segments: segments, includingBrief: includingBrief)
    }

    /// Shortest piece a brief vector is built from. Nemotron cuts a turn at every pause, so
    /// conversation is mostly 1-2 s turns: a user who never spoke 2 s at a stretch left no vector
    /// at all, and shorter pieces of the user's own voice scored too low to tell them apart.
    public static let briefMinimumPiece: TimeInterval = 1

    /// `kept` are the voiceprints; `brief` are the vectors of speakers with at least one clean piece
    /// but under `minimumSpeech` of 2-8 s pieces, too unsteady to store or to name anyone by. Brief
    /// vectors also take pieces from `briefMinimumPiece`, enough to tell the user apart.
    func voiceprints(audio: TrackAudio, segments: [Diarization.Segment], includingBrief: Bool) async throws
        -> (kept: [ClusterID: [Embedding]], brief: [ClusterID: [Embedding]]) {
        let result = try await incrementalVoiceprints(audio: audio, segments: segments,
                                                     includingBrief: includingBrief, cache: VoiceprintCache())
        return (result.kept, result.brief)
    }

    func incrementalVoiceprints(audio: any AudioSampleSource, segments: [Diarization.Segment],
                                includingBrief: Bool = true, cache: VoiceprintCache) async throws
        -> (kept: [ClusterID: [Embedding]], brief: [ClusterID: [Embedding]], cache: VoiceprintCache) {
        let plan = VoiceprintPlan(segments: segments, duration: Double(audio.sampleCount) / 16_000,
                                  minimumSpeech: minimumSpeech, includingBrief: includingBrief)
        var cache = cache
        cache.retain(plan)
        let missing = cache.missing(in: plan)
        if !missing.isEmpty {
            let extractor = try loadedModel()
            for (index, piece) in missing.enumerated() {
                try Task.checkCancellation()
                let count = piece.endSample - piece.startSample
                var samples = [Float](repeating: 0, count: count)
                try samples.withUnsafeMutableBufferPointer {
                    try audio.copySamples(into: $0.baseAddress!, offset: piece.startSample, count: count)
                }
                cache.insert(try extractor.embed(samples), for: piece)
                if index % 32 == 31 { await Task.yield() }
            }
        }
        let result = cache.voiceprints(for: plan)
        return (result.kept, result.brief, cache)
    }

    private func loadedModel() throws -> CPUExtractor {
        if let loaded { return loaded }
        let model = try CPUExtractor(model: models.voiceprintModel())
        loaded = model
        return model
    }
}

/// Both URLs supplied over this instance's lifetime refer to the same append-only recorder
/// track. Each snapshot re-plans its spans so a revised turn cannot use a stale centroid.
private actor RecordingMicEmbedder: SpeakerEmbedder {
    nonisolated var dimensions: Int { model.dimensions }
    nonisolated var modelID: String? { model.modelID }
    let model: VoiceprintEmbedder
    private var cache = VoiceprintCache()

    init(model: VoiceprintEmbedder) { self.model = model }

    func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
        try await voiceprints(track: track, segments: segments, includingBrief: false).kept
    }

    func voiceprints(track: URL, segments: [Diarization.Segment], includingBrief: Bool) async throws
        -> (kept: [ClusterID: [Embedding]], brief: [ClusterID: [Embedding]]) {
        let source = try SpanAudioSource(url: track)
        let result = try await model.incrementalVoiceprints(audio: source, segments: segments,
                                                           includingBrief: includingBrief, cache: cache)
        cache = result.cache
        return (result.kept, result.brief)
    }
}

/// Owned and used exclusively by VoiceprintEmbedder.
private final class CPUExtractor {
    private let handle: OpaquePointer
    private enum Failure: Error { case load, inference }

    init(model: URL) throws {
        guard let handle = mm2t_speaker_create(model.path) else { throw Failure.load }
        self.handle = handle
    }

    deinit { mm2t_speaker_destroy(handle) }

    func embed(_ samples: [Float]) throws -> [Float] {
        var output = [Float](repeating: 0, count: VoiceprintEmbedder.dimensions)
        guard mm2t_speaker_embed(handle, samples, Int32(samples.count), &output) != 0,
              output.allSatisfy(\.isFinite), output.contains(where: { $0 != 0 }) else { throw Failure.inference }
        return output
    }
}
