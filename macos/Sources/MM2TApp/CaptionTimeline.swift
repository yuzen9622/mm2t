import Foundation
import MM2TCore

/// A single connection's clock. Only successful sends advance this clock.
struct CaptionTimeline: Sendable {
    // Diagnostic only. The previous implementation applied this offset to every word on the line.
    let legacyOffset: Int
    init(legacyOffset: Int = 0) { self.legacyOffset = legacyOffset }

    private struct Run: Sendable {
        var wire: Range<Int>
        let start: Int?
    }
    private var runs: [Run] = []
    private(set) var wireEnd = 0

    @discardableResult
    mutating func append(start: Int?, count: Int) -> Bool {
        guard count > 0, wireEnd <= Int.max - count else { return false }
        if let start, start < 0 || start > Int.max - count { return false }
        let end = wireEnd + count
        if let last = runs.last, let first = last.start, first + last.wire.count == start {
            runs[runs.count - 1].wire = last.wire.lowerBound..<end
        } else {
            runs.append(Run(wire: wireEnd..<end, start: start))
        }
        wireEnd = end
        return true
    }

    private func index(_ point: Int) -> Int {
        var lo = 0, hi = runs.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if runs[mid].wire.upperBound <= point { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    func position(_ point: Int) -> Int? {
        guard point >= 0, point < wireEnd else { return nil }
        let run = runs[index(point)]
        return run.start.map { $0 + (point - run.wire.lowerBound) }
    }

    func ranges(from: Int, to: Int) -> [Range<Int>]? {
        guard from >= 0, to > from, to <= wireEnd else { return nil }
        var result: [Range<Int>] = []
        for run in runs[index(from)...] {
            if run.wire.lowerBound >= to { break }
            guard let start = run.start else { continue }
            let base = run.wire.lowerBound
            let left = start + (max(from, base) - base)
            let right = start + (min(to, run.wire.upperBound) - base)
            result.append(left..<right)
        }
        return result
    }

    static func frame(_ time: TimeInterval, rate: Int) -> Int? {
        guard time.isFinite, time >= 0, rate > 0 else { return nil }
        return Int(exactly: (time * Double(rate)).rounded())
    }

    func map(_ input: CaptionSpan, rate: Int, unavailable: IndexSet) -> CaptionSpan? {
        guard let a = Self.frame(input.range.start, rate: rate), let b = Self.frame(input.range.end, rate: rate) else { return nil }
        var span = input
        if a == b, let point = position(a) {
            let t = Double(point) / Double(rate)
            span.range = .init(start: t, end: t)
            span.sourceRanges = [span.range]
            span.eligibleForVoiceMatch = false
            // A point inside inserted silence cannot even anchor a display-only prefix.
            if unavailable.contains(point) { span.speaker = nil }
        } else {
            guard let slices = ranges(from: a, to: b), let first = slices.first else { return nil }
            span.sourceRanges = slices.map {
                TimeRange(start: Double($0.lowerBound) / Double(rate), end: Double($0.upperBound) / Double(rate))
            }
            span.range = span.sourceRanges[0]
            span.eligibleForVoiceMatch = input.eligibleForVoiceMatch && slices.count == 1 && first.count == b - a
                && !unavailable.intersects(integersIn: first)
        }
        // A device can insert silence between two otherwise valid words in the
        // same send. Both the ASR run and the preceding padding must agree to join.
        let priorPadding = position(a).map { unavailable.count(in: 0..<$0) } ?? 0
        span.continuity = index(a) + priorPadding
        return span
    }
}

/// A FIFO of real samples with a parallel, coalesced list of their file positions.
/// One send may join contiguous chunks, but never crosses a source discontinuity.
struct CaptionQueue {
    private var samples: ArraySlice<Float> = []
    private(set) var ranges: ArraySlice<Range<Int>> = []
    var count: Int { samples.count }
    var first: Int? { ranges.first?.lowerBound }
    var hasBreak: Bool { ranges.count > 1 }

    mutating func append(_ chunk: CaptionAudioChunk) {
        guard !chunk.samples.isEmpty else { return }
        if let last = ranges.last, last.upperBound == chunk.start {
            ranges[ranges.index(before: ranges.endIndex)] = last.lowerBound..<chunk.range.upperBound
        } else { ranges.append(chunk.range) }
        samples += chunk.samples
    }

    mutating func restore(_ chunk: CaptionAudioChunk) {
        if let first = ranges.first, first.lowerBound == chunk.range.upperBound {
            ranges[ranges.startIndex] = chunk.start..<first.upperBound
        } else { ranges.insert(chunk.range, at: ranges.startIndex) }
        samples.insert(contentsOf: chunk.samples, at: samples.startIndex)
    }

    mutating func take(_ limit: Int) -> CaptionAudioChunk {
        let range = ranges.first!
        let n = min(limit, range.count)
        let chunk = CaptionAudioChunk(start: range.lowerBound, samples: Array(samples.prefix(n)))
        remove(n)
        return chunk
    }

    private mutating func remove(_ n: Int) {
        let range = ranges.first!
        if n == range.count { ranges.removeFirst() }
        else { ranges[ranges.startIndex] = (range.lowerBound + n)..<range.upperBound }
        samples.removeFirst(n)
        if samples.isEmpty { self = .init() }
    }

    mutating func trim(to limit: Int, missing: inout IndexSet) {
        while count > limit, let range = ranges.first {
            let n = min(count - limit, range.count)
            missing.insert(integersIn: range.lowerBound..<(range.lowerBound + n))
            remove(n)
        }
    }
}

struct CaptionCoverage: Sendable {
    var comparedFinalWords = 0
    var shiftedFinalWords = 0
    var missing = IndexSet()
    var uncertain = IndexSet()
    var submitted = IndexSet()
    var unavailable = IndexSet()
    var conflicting = IndexSet()
    var source = CaptionSourceSnapshot()
}
