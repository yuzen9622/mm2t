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

    // Captions can include long leading silence or cut off a short syllable.
    // Center a one-second probe on the actual speech, bounded by neighboring turns.
    func sampleRange(_ range: TimeRange, available: TimeInterval) -> TimeRange {
        guard range.duration >= 0.5, range.duration < 3, isClean(range) else { return range }
        let parts = segments.filter { $0.range.overlap(with: range) > 0 }
        guard let first = parts.first, let last = parts.last else { return range }
        let start = max(first.range.start, range.start - 0.25)
        let end = min(last.range.end, range.end + 0.25)
        guard end > start else { return range }
        // When the diarizer missed part of a word, keep the caption's audio too.
        var lower = start
        var upper = end
        if end - start < 1 {
            lower = min(start, range.start)
            upper = max(end, range.end)
            if range.duration < 1 {
                upper = max(upper, lower + 1.04)
            } else if end - start >= 0.75 {
                lower = max(0, start - (1.04 - (end - start)) / 2)
                upper = lower + 1.04
            }
        }
        upper = min(available, upper)
        for segment in segments {
            if segment.range.end <= start { lower = max(lower, segment.range.end) }
            if segment.range.start >= end { upper = min(upper, segment.range.start) }
        }
        let result = TimeRange(start: lower, end: upper)
        return isClean(result) ? result : range
    }

    func hasSpeech(in range: TimeRange) -> Bool {
        segments.contains { $0.range.overlap(with: range) >= min(0.2, range.duration * 0.6) }
    }

    func dominant(in range: TimeRange) -> Match? {
        var votes: [ClusterID: TimeInterval] = [:]
        for segment in segments {
            let overlap = segment.range.overlap(with: range)
            if overlap > 0 { votes[segment.cluster, default: 0] += overlap }
        }
        // Each endpoint is rounded independently on the 10 ms speaker grid.
        let tolerance = votes.count == 1 ? min(0.02, range.duration * 0.1) : 0
        guard let best = votes.max(by: { $0.value < $1.value }),
              best.value + tolerance >= min(0.5, range.duration * 0.6),
              best.value >= votes.values.reduce(0, +) * 0.7 else { return nil }
        return clusters[best.key]
    }
}

/// Transient microphone evidence only. A decision is never itself an input to another match.
struct CaptionEnrollment {
    struct Sample {
        let range: TimeRange
        let cluster: String?
        let vector: Embedding
        let scores: [Double]
    }

    let user: Person
    let others: [Embedding]
    let thresholds: MatchThresholds

    func excludesEnrollment(_ vector: Embedding) -> Bool {
        user.embeddings.allSatisfy { $0.cosineSimilarity(to: vector) < thresholds.suggest } &&
            others.allSatisfy { $0.cosineSimilarity(to: vector) < thresholds.autoName }
    }

    func sample(_ vector: Embedding, range: TimeRange, cluster: String?) -> Sample? {
        let scores = user.embeddings.map { $0.cosineSimilarity(to: vector) }
        guard let best = scores.max(), best >= thresholds.suggest else { return nil }
        let other = others.map { $0.cosineSimilarity(to: vector) }.max() ?? 0
        guard best > other else { return nil }
        return Sample(range: range, cluster: cluster, vector: vector, scores: scores.map { $0 >= thresholds.suggest && $0 > other ? $0 : 0 })
    }

    // Require agreement with a single enrollment on distinct, nonoverlapping
    // samples. Local clusters can change at a pause, even within the same sentence.
    func corroborated(_ target: Sample, among samples: [Int: Sample]) -> Bool {
        // Bound the history and keep the order deterministic even for tied distances.
        let neighbors = samples.values.filter {
            $0.range != target.range && abs($0.range.start - target.range.start) <= 20
        }.sorted {
            (abs($0.range.start - target.range.start), $0.range.start) <
                (abs($1.range.start - target.range.start), $1.range.start)
        }
        var group = [target]
        var squaredNorm = 1.0
        var scores = target.scores
        for other in neighbors.prefix(8) {
            guard group.allSatisfy({ $0.range.overlap(with: other.range) == 0 }) else { continue }
            let similarity = target.vector.cosineSimilarity(to: other.vector)
            if target.range.duration < 2, other.range.duration < 2 {
                guard let key = target.cluster, key == other.cluster else { continue }
            } else if similarity < thresholds.suggest { continue }
            guard scores.indices.contains(where: { scores[$0] > 0 && other.scores[$0] > 0 }) else { continue }
            // Squared length of the sum of unit vectors, including all cross terms.
            squaredNorm += 1 + 2 * group.reduce(0.0) { $0 + $1.vector.cosineSimilarity(to: other.vector) }
            guard squaredNorm > 0 else { return false }
            group.append(other)
            for index in scores.indices {
                if scores[index] == 0 || other.scores[index] == 0 { scores[index] = 0; continue }
                scores[index] += other.scores[index]
                if scores[index] / sqrt(squaredNorm) >= thresholds.user { return true }
            }
        }
        return false
    }
}
