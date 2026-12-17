import Foundation
import MM2TCore

/// One snapshot of one track. The short sample and the cumulative voiceprint
/// must refer to the same stretch of speech, even across caption reconnects.
struct CaptionClusters {
    struct Match {
        let voice: CaptionVoice
        let speech: TimeInterval
        let vector: Embedding?
    }

    private let segments: [Diarization.Segment]
    private let overlaps: [TimeRange]
    private var clusters: [ClusterID: Match] = [:]

    init(_ heard: Diarization, voices: [CaptionVoice]) {
        segments = heard.segments
        overlaps = heard.overlaps
        var speech: [ClusterID: TimeInterval] = [:]
        for segment in segments {
            let shared = heard.overlaps.reduce(0.0) { $0 + $1.overlap(with: segment.range) }
            speech[segment.cluster, default: 0] += max(0, segment.range.duration - shared)
        }
        for (segment, voice) in zip(segments, voices) where clusters[segment.cluster] == nil {
            let id = segment.cluster
            clusters[id] = Match(voice: voice, speech: speech[id, default: 0],
                                 vector: heard.embeddings[id]?.first ?? heard.briefEmbeddings[id]?.first)
        }
    }

    func isClean(_ range: TimeRange) -> Bool {
        !overlaps.contains { $0.overlap(with: range) > 0 }
    }

    func dominant(in range: TimeRange) -> Match? {
        var votes: [ClusterID: TimeInterval] = [:]
        for segment in segments {
            let overlap = segment.range.overlap(with: range)
            if overlap > 0 { votes[segment.cluster, default: 0] += overlap }
        }
        guard let best = votes.max(by: { $0.value < $1.value }),
              best.value >= min(0.5, range.duration * 0.6),
              best.value >= votes.values.reduce(0, +) * 0.7 else { return nil }
        return clusters[best.key]
    }
}
