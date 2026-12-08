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
    /// Recording seconds up to the end of the last line shown; captions after it are still provisional.
    /// Not how far the audio is settled: words before that may be in no line yet.
    public private(set) var shownUntil: TimeInterval = 0
    @ObservationIgnored private var numbers: [String: Int] = [:]
    /// Wall-clock of the recording's start and its pauses, to place recording seconds on the
    /// same clock as caption segments. A pause with no end is still going on.
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var pauses: [(start: Date, end: Date?)] = []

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

    func markUnavailable(_ reason: Reason) {
        guard status != .off else { return }
        status = .unavailable(reason)
    }

    func publish(_ lines: [LiveTranscriptLine]) {
        guard status == .listening else { return }
        // Numbers are handed out in order of first appearance in the text, not in snapshot order.
        for line in lines { if case .unnamed(let key) = line.speaker { _ = number(of: key) } }
        self.lines = lines
        shownUntil = max(shownUntil, lines.map(\.end).max() ?? 0)
    }

    func clear() {
        status = .off
        lines = []
        numbers = [:]
        shownUntil = 0
        startedAt = nil
        pauses = []
    }
}
