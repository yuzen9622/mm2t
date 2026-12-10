import Foundation
import MM2TCore
import Observation

/// What the live page shows of the recording in progress: who said what so far. Display only: none
/// of it is saved, and the transcript of record still comes from the recording after the meeting.
/// Lines arrive as each ~30 s piece is transcribed and its speakers are settled, so they trail the
/// meeting by about half a minute, and a later snapshot may change who a line is attributed to.
@MainActor @Observable
public final class LiveTranscript {
    public enum Status: Equatable, Sendable {
        case off
        /// Running; nothing has been published yet.
        case listening
        case unavailable(Reason)
    }

    public enum Reason: Equatable, Sendable {
        /// No transcription route can transcribe pieces during a recording.
        case transcription
        /// No speaker model or processing pipeline to tell speakers apart.
        case speakers
    }

    public private(set) var status: Status = .off
    public private(set) var lines: [LiveTranscriptLine] = []
    private var microphonePhrases: [[TimedWord]] = []
    private var attributedThrough: TimeInterval = 0
    public var conversationLines: [LiveTranscriptLine] {
        lines + microphonePhrases.compactMap { words in
            guard let first = words.first, let last = words.last else { return nil }
            return LiveTranscriptLine(start: first.range.start, end: last.range.end, speaker: .me, text: Alignment.joined(words))
        }
    }

    func appendMicrophone(_ words: [TimedWord]) {
        guard status != .off else { return }
        let pending = words.filter { $0.range.end > attributedThrough }
        if !pending.isEmpty { microphonePhrases.append(pending) }
    }

    /// Recording seconds up to the end of the last line shown; captions after it are still provisional.
    /// Not how far the audio is settled: words before that may be in no line yet.
    public private(set) var shownUntil: TimeInterval = 0
    @ObservationIgnored private var numbers: [String: Int] = [:]
    private var captionsAreRemote = false
    @ObservationIgnored private var matchedCaptionCache: (lastID: Int?, prefixes: [Int: Int])?
    /// Wall-clock of the recording's start and its pauses, to place recording seconds on the
    /// same clock as caption segments. A pause with no end is still going on.
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var pauses: [(start: Date, end: Date?)] = []

    public let guidance = LiveGuidance()

    public init() {}

    /// "Speaker n" for a voice nobody matched. Numbers follow first appearance and never change
    /// for the rest of the recording, even if a later snapshot reorders its own labels.
    public func number(of key: String) -> Int {
        if let number = numbers[key] { return number }
        let number = numbers.count + 1
        numbers[key] = number
        return number
    }

    func begin(at date: Date = Date()) {
        clear()
        startedAt = date
        status = .listening
    }

    func pause(at date: Date = Date()) {
        guard startedAt != nil, pauses.last?.end != nil || pauses.isEmpty else { return }
        pauses.append((date, nil))
    }

    func resume(at date: Date = Date()) {
        guard let last = pauses.last, last.end == nil else { return }
        pauses[pauses.count - 1].end = date
    }

    /// The wall-clock instant at which `seconds` of recording audio had been captured. Paused
    /// stretches are not recorded, so they are skipped; inside a pause it stays at the pause's start.
    func wallClock(ofRecordingSecond seconds: TimeInterval) -> Date? {
        guard let startedAt else { return nil }
        var cursor = startedAt
        var remaining = seconds
        for pause in pauses {
            let active = pause.start.timeIntervalSince(cursor)
            if remaining <= active { break }
            remaining -= active
            guard let end = pause.end else { return pause.start }
            cursor = end
        }
        return cursor.addingTimeInterval(remaining)
    }

    /// Characters kept before the cut so the seam repeats a few words rather than losing any.
    static let seamOverlap = 4

    /// The caption text heard after the last settled line: shown until the formal lines catch up.
    /// Long segments and the partial are cut inside by time, using how their text grew.
    func provisional(segments: [LiveCaptions.Segment], partial: String, partialMarks: [LiveCaptions.Mark] = []) -> String {
        guard status == .listening, let boundary = wallClock(ofRecordingSecond: shownUntil) else { return "" }
        var parts = segments.compactMap { Self.tail(of: $0.text, marks: $0.marks, started: $0.started, ended: $0.ended, after: boundary) }
        if !partial.isEmpty {
            // A partial has no end yet: it is still being heard.
            if let part = Self.tail(of: partial, marks: partialMarks, started: partialMarks.first?.time, ended: .distantFuture, after: boundary) {
                parts.append(part)
            }
        }
        return parts.reduce(into: "") { text, part in
            if let last = text.last, let first = part.first, last.isASCII, first.isASCII { text += " " }
            text += part
        }
    }

    /// The part of `text` heard after `boundary`, or nil when all of it was settled before.
    private static func tail(of text: String, marks: [LiveCaptions.Mark], started: Date?, ended: Date, after boundary: Date) -> String? {
        guard ended > boundary else { return nil }
        if let started, started >= boundary { return text }
        // The last mark at or before the boundary says how much text existed by then.
        guard let covered = marks.last(where: { $0.time <= boundary })?.count else { return text }
        let cut = min(max(covered - seamOverlap, 0), text.count)
        return cut == 0 ? text : String(text.dropFirst(cut))
    }

    public func provisional(from captions: LiveCaptions) -> String {
        provisional(segments: captions.segments, partial: captions.partial, partialMarks: captions.partialMarks)
    }

    public struct PendingCaption: Identifiable {
        public let id: Int
        public let line: LiveTranscriptLine
        public let translation: String?
    }

    /// Finished captions not yet covered by speaker attribution, including caption-only sessions.
    public func pendingCaptions(from captions: LiveCaptions) -> [PendingCaption] {
        guard let startedAt, let boundary = wallClock(ofRecordingSecond: shownUntil) else { return [] }
        if captionsAreRemote, matchedCaptionCache == nil || matchedCaptionCache?.lastID != captions.segments.last?.id {
            matchedCaptionCache = (captions.segments.last?.id, matchedPrefixes(of: captions.segments, in: lines))
        }
        let confirmedCaptionPrefixes = matchedCaptionCache?.prefixes ?? [:]
        return captions.segments.compactMap { segment in
            guard let tail = Self.tail(of: segment.text, marks: segment.marks, started: segment.started,
                                       ended: segment.ended, after: boundary) else { return nil }
            let remaining = segment.text.count - (confirmedCaptionPrefixes[segment.id] ?? 0)
            let text = String(tail.suffix(min(tail.count, remaining))).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let start = recordingSecond(at: max(boundary, segment.started), since: startedAt)
            let end = recordingSecond(at: segment.ended, since: startedAt)
            let line = LiveTranscriptLine(start: start, end: end, speaker: .unnamed("caption"), text: text)
            return PendingCaption(id: segment.id, line: line,
                                  translation: text == segment.text ? captions.shownTranslation(of: segment) : nil)
        }
    }

    private func recordingSecond(at date: Date, since start: Date) -> TimeInterval {
        let paused = pauses.reduce(0.0) { sum, pause in
            sum + max(0, min(date, pause.end ?? date).timeIntervalSince(pause.start))
        }
        return max(0, date.timeIntervalSince(start) - paused)
    }

    public func pendingPartial(from captions: LiveCaptions) -> String {
        guard !captions.partial.isEmpty, let boundary = wallClock(ofRecordingSecond: shownUntil) else { return "" }
        return Self.tail(of: captions.partial, marks: captions.partialMarks, started: captions.partialMarks.first?.time,
                         ended: .distantFuture, after: boundary) ?? ""
    }

    func markUnavailable(_ reason: Reason) {
        guard status != .off else { return }
        status = .unavailable(reason)
    }

    func publish(_ lines: [LiveTranscriptLine], covered: TimeInterval = 0, captionsAreRemote: Bool = false) {
        guard status == .listening else { return }
        // Numbers are handed out in order of first appearance in the text, not in snapshot order.
        for line in lines { if case .unnamed(let key) = line.speaker { _ = number(of: key) } }
        self.lines = lines
        attributedThrough = max(attributedThrough, covered)
        microphonePhrases = microphonePhrases.map { $0.filter { $0.range.end > attributedThrough } }.filter { !$0.isEmpty }
        shownUntil = max(shownUntil, lines.map(\.end).max() ?? 0)
        self.captionsAreRemote = captionsAreRemote
        matchedCaptionCache = nil
    }

    /// Windowed ASR can deliver an entire sentence after its audio has already been attributed.
    /// Consume exact matches in speech order so a second, repeated sentence keeps its own bubble.
    private func matchedPrefixes(of segments: [LiveCaptions.Segment], in lines: [LiveTranscriptLine]) -> [Int: Int] {
        guard !segments.isEmpty, let oldest = segments.first, let startedAt else { return [:] }
        let earliest = recordingSecond(at: oldest.started, since: startedAt) - LiveTranscriber.pieceSeconds
        let remote = lines.filter { $0.speaker != .me && $0.end >= earliest }
        var index = remote.startIndex
        var offset = 0
        var result: [Int: Int] = [:]
        for segment in segments {
            let start = recordingSecond(at: segment.started, since: startedAt)
            let end = recordingSecond(at: segment.ended, since: startedAt)
            // Short acknowledgements do not contain enough text to disambiguate delayed captions.
            guard segment.text.count >= 12 else { continue }
            let anchor = String(segment.text.prefix(12))
            for candidate in index..<remote.endIndex {
                let line = remote[candidate]
                guard line.start <= end else { break }
                let text = line.text.dropFirst(candidate == index ? offset : 0)
                guard let match = text.range(of: anchor) else { continue }
                let continues = candidate == index && offset > 0 &&
                    text[..<match.lowerBound].allSatisfy(\.isWhitespace)
                guard continues || line.end >= start - LiveTranscriber.pieceSeconds else { continue }
                var remainder = segment.text[...]
                var cursor = candidate
                var suffix = text[match.lowerBound...]
                while true {
                    let common = zip(suffix, remainder).prefix(while: { $0 == $1 }).count
                    remainder = remainder.dropFirst(common)
                    index = cursor
                    offset = remote[cursor].text.distance(from: remote[cursor].text.startIndex, to: suffix.startIndex) + common
                    guard common == suffix.count, !remainder.isEmpty, cursor + 1 < remote.count,
                          remote[cursor + 1].start <= end else { break }
                    let next = remote[cursor + 1].text[...]
                    let words = remainder.drop(while: \.isWhitespace)
                    guard !words.isEmpty, next.first == words.first else { break }
                    remainder = words
                    cursor += 1
                    suffix = next
                }
                result[segment.id] = segment.text.count - remainder.count
                break
            }
        }
        return result
    }

    func clear() {
        guidance.reset()
        status = .off
        lines = []
        microphonePhrases = []
        attributedThrough = 0
        numbers = [:]
        shownUntil = 0
        captionsAreRemote = false
        matchedCaptionCache = nil
        startedAt = nil
        pauses = []
    }
}
