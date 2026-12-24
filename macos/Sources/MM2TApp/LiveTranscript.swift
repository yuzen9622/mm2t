import Foundation
import MM2TCore
import Observation

/// What the live page shows of the recording in progress: who said what so far. Display only: none
/// of it is saved, and the transcript of record still comes from the recording after the meeting.
/// Speaker previews can change as more audio arrives.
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
            return LiveTranscriptLine(start: first.range.start, end: last.range.end, speaker: .unnamed("mic-preview"), text: Alignment.joined(words))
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
    @ObservationIgnored private var matchedCaptionCache: (lastID: Int?, prefixes: [Int: Int], consumed: Bool)?
    @ObservationIgnored private var confirmedEnding = ""
    /// Wall-clock of the recording's start and its pauses, to place recording seconds on the
    /// same clock as caption segments. A pause with no end is still going on.
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var pauses: [(start: Date, end: Date?)] = []

    public init() {}

    /// "Speaker n" for a voice nobody matched. Numbers follow first appearance and never change
    /// for the rest of the recording, even if a later snapshot reorders its own labels.
    public func number(of key: String) -> Int {
        if let number = numbers[key] { return number }
        let number = (numbers.values.max() ?? 0) + 1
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
        fileprivate let started: Date
        fileprivate let ended: Date
    }

    /// Finished captions not yet covered by speaker attribution, including caption-only sessions.
    public func pendingCaptions(from captions: LiveCaptions) -> [PendingCaption] {
        guard let startedAt, let boundary = wallClock(ofRecordingSecond: shownUntil) else { return [] }
        let confirmedCaptionPrefixes = captionMatches(captions).prefixes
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
                                  translation: text == segment.text ? captions.shownTranslation(of: segment) : nil,
                                  started: segment.started, ended: segment.ended)
        }
    }

    public struct SpeakerChoice: Equatable, Sendable {
        public let speaker: LiveTranscriptLine.Speaker
        public let appearance: SpeakerAppearance
        public let number: Int?

        public static let me = SpeakerChoice(speaker: .me, appearance: .me, number: nil)

        public static func person(_ row: PersonRow) -> Self {
            Self(speaker: row.appearance.isUser ? .me : .person(row.name), appearance: row.appearance, number: nil)
        }
    }

    // A visible paragraph can contain several independently revised caption IDs.
    // Keep overrides local to the selected pieces, never to the provider's speaker.
    fileprivate struct Piece: Equatable {
        let id: Bubble.ID
        let recording: UUID
        let source: String?
        let start: TimeInterval?
        let text: String
    }

    private struct Correction {
        let piece: Piece
        let choice: SpeakerChoice
    }

    @ObservationIgnored private var recording = UUID()
    private var corrections: [Bubble.ID: Correction] = [:]

    public var numberedSpeakers: [SpeakerChoice] {
        var byNumber: [Int: SpeakerChoice] = [:]
        for (key, number) in numbers.sorted(by: { $0.key < $1.key }) where byNumber[number] == nil {
            byNumber[number] = SpeakerChoice(speaker: .unnamed(key), appearance: .init(key: key), number: number)
        }
        return byNumber.values.sorted { ($0.number ?? 0) < ($1.number ?? 0) }
    }

    public func newSpeaker() -> SpeakerChoice {
        let key = "manual-" + UUID().uuidString
        return SpeakerChoice(speaker: .unnamed(key), appearance: .init(key: key), number: number(of: key))
    }

    public func setSpeaker(_ choice: SpeakerChoice?, for bubble: Bubble) {
        for piece in bubble.pieces where piece.recording == recording {
            corrections[piece.id] = choice.map { Correction(piece: piece, choice: $0) }
        }
    }

    public struct Bubble: Equatable, Identifiable {
        public enum ID: Hashable {
            case caption(Int)
            case recording(Int, Int)
        }
        public let id: ID
        public fileprivate(set) var speaker: LiveTranscriptLine.Speaker?
        public fileprivate(set) var appearance: SpeakerAppearance?
        fileprivate var source: String?
        public fileprivate(set) var speakerNumber: Int?
        public fileprivate(set) var text: String
        public fileprivate(set) var translation: String?

        public fileprivate(set) var recognitionDeadline: Date?
        public fileprivate(set) var manuallyAssigned = false
        fileprivate var pieces: [Piece] = []

        public func isUnidentified(at date: Date) -> Bool {
            speaker == nil && recognitionDeadline.map { date >= $0 } == true
        }

        public func sameSpeaker(as other: Bubble) -> Bool {
            guard source == other.source, speaker == other.speaker,
                  manuallyAssigned == other.manuallyAssigned else { return false }
            return speaker == .me || appearance?.key == other.appearance?.key
        }
    }

    private func editable(_ input: Bubble, start: TimeInterval? = nil) -> Bubble {
        var row = input
        let piece = Piece(id: row.id, recording: recording, source: row.source, start: start, text: row.text)
        row.pieces = [piece]
        // A partial ID can be reused by a different phrase. Allow growth only.
        if let edit = corrections[row.id], edit.piece.source == row.source, edit.piece.start == start,
           row.text.hasPrefix(edit.piece.text) {
            row.speaker = edit.choice.speaker
            row.appearance = edit.choice.appearance
            row.manuallyAssigned = true
        }
        return row
    }

    // Leave source lines intact for translation and saving.
    private func append(_ bubble: Bubble, to bubbles: inout [Bubble], start: Date, previousEnd: Date?) {
        guard let previousEnd, let last = bubbles.last, last.sameSpeaker(as: bubble),
              start.timeIntervalSince(previousEnd) < LiveCaptions.paragraphGap,
              last.text.count + bubble.text.count <= 180,
              !pauses.contains(where: { pause in pause.end.map { $0 > previousEnd && $0 <= start } ?? false })
        else {
            var row = bubble
            // Display only. A late match must still replace the placeholder.
            if row.speaker == nil { row.recognitionDeadline = start.addingTimeInterval(8) }
            bubbles.append(row)
            return
        }
        let index = bubbles.count - 1
        bubbles[index].text = Self.join(last.text, bubble.text)
        bubbles[index].pieces.append(contentsOf: bubble.pieces)
        if let translation = bubble.translation { bubbles[index].translation = Self.join(last.translation ?? "", translation) }
    }

    @ObservationIgnored private var streamIdentities: [Int: (source: String?, voice: CaptionVoice)] = [:]

    // Cloud finals may arrive several seconds after their audio. Keep one
    // display timeline for them and their partial, independent of batch ASR.
    private func timedBubbles(_ captions: LiveCaptions, forDisplay: Bool) -> [Bubble]? {
        guard status == .listening, captions.status == .live || captions.status == .reconnecting,
              captions.segments.allSatisfy({ $0.span != nil || !$0.confirmed }),
              captions.partial.isEmpty || !captions.partialSpans.isEmpty,
              let first = captions.segments.lazy.compactMap(\.span).first ?? captions.partialSpans.first else { return nil }
        var rows: [Bubble] = []
        var occurrences: [Int: Int] = [:]
        var previous: Date?
        if captions.segments.count == LiveCaptions.limit {
            for line in lines where line.end <= first.range.start {
                guard let start = wallClock(ofRecordingSecond: line.start) else { continue }
                let occurrence = occurrences[line.id, default: 0]
                occurrences[line.id] = occurrence + 1
                let row = Bubble(id: .recording(line.id, occurrence), speaker: line.speaker, appearance: line.appearance,
                                 text: line.text, translation: captions.lineTranslations[line.text])
                append(forDisplay ? editable(row) : row, to: &rows, start: start, previousEnd: previous)
                previous = wallClock(ofRecordingSecond: line.end)
            }
        }
        let turns = captions.timedTurns
        // Index once per redraw instead of scanning every turn for each word.
        var turnIndex: [Int: Int] = [:]
        turnIndex.reserveCapacity(captions.segments.count)
        for (index, turn) in turns.enumerated() {
            for member in turn.members { turnIndex[member] = index }
        }
        let visible = Set(turns.map(\.id))
        streamIdentities = streamIdentities.filter { visible.contains($0.key) }
        var previousTurn: Int?
        var prefix: CaptionSpan?
        func add(_ span: CaptionSpan, id: Int, translation: String?) {
            guard let start = wallClock(ofRecordingSecond: span.range.start) else { return }
            let turn = turnIndex[id].flatMap { turns[$0].source == span.speaker ? turns[$0] : nil }
            let turnID = turn?.id ?? id
            let interval = turn?.range ?? span.range
            // A revised partial may reuse an ID for a different speaker.
            let cached = turn == nil ? nil : streamIdentities[turnID]
            var owner = cached?.source == span.speaker && (cached?.voice.range.overlap(with: interval) ?? 0) > 0
                ? cached?.voice : nil
            var candidate: CaptionVoice?
            for voice in owner == nil && turn != nil ? voices : [] {
                guard voice.range.overlap(with: interval) > 0 else { continue }
                if let captionID = voice.captionID, captionID != turnID { continue }
                if voice.sourceKey.hasPrefix("stream-"), voice.sourceKey != span.speaker { continue }
                if let candidate, candidate.sourceKey != voice.sourceKey || candidate.speaker != voice.speaker {
                    owner = nil
                    break
                }
                candidate = voice
                owner = voice.speaker == nil ? nil : voice
            }
            streamIdentities[turnID] = owner.map { (span.speaker, $0) }
            let text = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            if let last = rows.last, last.source == span.speaker, text.allSatisfy(\.isPunctuation) {
                rows[rows.count - 1].text += text
                return
            }
            var bubble = Bubble(id: .caption(id), speaker: owner?.speaker, appearance: owner?.appearance,
                                source: span.speaker, text: text, translation: translation)
            if forDisplay { bubble = editable(bubble, start: span.range.start) }
            // Never extend the attributed interval. Only repair the displayed word,
            // not the assistant context, captions, translation or stored transcript.
            if forDisplay, let prefix, let last = rows.last, last.speaker == nil,
               last.text == prefix.text, last.translation == nil, owner != nil,
               turn?.settled == true, canJoin(prefix, to: span, at: start, previous: previous) {
                bubble.text = rows.removeLast().text + text
            }
            prefix = forDisplay && !span.eligibleForVoiceMatch && span.range.duration == 0
                && span.speaker != nil && span.sourceRanges.count == 1 && text.count == 1 ? span : nil
            append(bubble, to: &rows, start: start,
                   previousEnd: previousTurn == turnID ? previous : nil)
            previousTurn = turnID
            previous = wallClock(ofRecordingSecond: span.range.end)
        }
        for item in captions.segments {
            let translation = captions.shownTranslation(of: item) ?? captions.lineTranslations[item.text]
            if let span = item.span {
                add(span, id: item.id, translation: translation)
            } else {
                let row = Bubble(id: .caption(item.id), speaker: nil, text: item.text, translation: translation)
                rows.append(forDisplay ? editable(row) : row)
                prefix = nil
                previousTurn = nil
                previous = nil
            }
        }
        for (index, span) in captions.partialSpans.enumerated() {
            add(span, id: captions.partialID + index, translation: captions.partialSpans.count == 1 ? captions.partialTranslation : nil)
        }
        return rows
    }

    private static let conjunctions: Set<String> = [
        "然後", "然后", "所以", "因為", "因为", "但是", "如果", "而且", "不過", "不过", "雖然", "虽然", "可是",
    ]

    private func canJoin(_ prefix: CaptionSpan, to next: CaptionSpan, at start: Date, previous: Date?) -> Bool {
        guard let previous, prefix.speaker == next.speaker, prefix.continuity == next.continuity,
              next.eligibleForVoiceMatch, next.sourceRanges.count == 1,
              (0...0.20).contains(next.range.start - prefix.range.start),
              start.timeIntervalSince(previous) <= 0.20,
              Self.conjunctions.contains(prefix.text + next.text.prefix(1)),
              !pauses.contains(where: { $0.start >= previous && $0.start <= start }) else { return false }
        // A provider may reuse its speaker label for the next person.
        let gap = TimeRange(start: prefix.range.start, end: next.range.start)
        return !voices.contains { $0.range.overlap(with: gap) > 0 }
    }

    public func conversationBubbles(from captions: LiveCaptions, recognizing: Bool) -> [Bubble] {
        bubbles(from: captions, recognizing: recognizing, forDisplay: false)
    }

    public func displayBubbles(from captions: LiveCaptions, recognizing: Bool) -> [Bubble] {
        bubbles(from: captions, recognizing: recognizing, forDisplay: true)
    }

    private func bubbles(from captions: LiveCaptions, recognizing: Bool, forDisplay: Bool) -> [Bubble] {
        if let timed = timedBubbles(captions, forDisplay: forDisplay) { return numbered(timed) }
        var bubbles: [Bubble] = []
        var previousEnd: Date?
        var occurrences: [Int: Int] = [:]
        for (index, line) in conversationLines.enumerated() {
            guard let start = wallClock(ofRecordingSecond: line.start) else { continue }
            let occurrence = occurrences[line.id, default: 0]
            occurrences[line.id] = occurrence + 1
            // A microphone can pick up another person. Wait for actual attribution.
            let bubble = Bubble(id: .recording(line.id, occurrence), speaker: index < lines.count ? line.speaker : nil,
                                appearance: line.appearance, text: line.text,
                                translation: captions.lineTranslations[line.text])
            append(forDisplay ? editable(bubble) : bubble, to: &bubbles, start: start, previousEnd: previousEnd)
            previousEnd = wallClock(ofRecordingSecond: line.end)
        }
        var pending = pendingBubbles(from: captions, includePartial: recognizing, forDisplay: forDisplay)
        if !recognizing {
            for index in pending.indices where pending[index].speaker == nil { pending[index].speaker = .unnamed("caption") }
            let tail = pendingPartial(from: captions)
            if !tail.isEmpty {
                let row = Bubble(id: .caption(captions.partialID), speaker: .unnamed("caption"), text: tail,
                                 translation: tail == captions.partial ? captions.partialTranslation : nil)
                pending.append(forDisplay ? editable(row) : row)
            }
        }
        // The batch boundary alone must not split one positively identified sentence.
        if recognizing, let next = pending.first, next.speaker != nil, bubbles.last?.sameSpeaker(as: next) == true,
           case .caption(let id) = next.id,
           let start = captions.segments.first(where: { $0.id == id })?.started ?? captions.partialMarks.first?.time {
            append(next, to: &bubbles, start: start, previousEnd: previousEnd)
            pending.removeFirst()
        }
        return numbered(bubbles + pending)
    }

    private func numbered(_ bubbles: [Bubble]) -> [Bubble] {
        var rows = bubbles
        for index in rows.indices {
            if case .unnamed(let key) = rows[index].speaker, key != "caption" {
                rows[index].speakerNumber = number(of: key)
            }
        }
        return rows
    }

    private var voices: [CaptionVoice] = []
    // A partial and its final share an ID. Keep their last positive match
    // through gaps between recorder flushes, never across caption IDs.
    @ObservationIgnored private var captionOwners: [Int: CaptionVoice] = [:]

    func previewVoices(_ turns: [CaptionVoice]) {
        guard status == .listening, voices != turns else { return }
        voices = turns
    }

    // Caption marks are receipts, not word timestamps. Allow one recorder flush
    // of lag, but require actual speech and never carry a name through a pause
    // or a competing voice. The batch transcript remains authoritative.
    private func voice(id: Int, start: Date, end: Date, previousEnd: Date?) -> CaptionVoice? {
        guard let startedAt else { return nil }
        let first = recordingSecond(at: start, since: startedAt)
        let last = recordingSecond(at: end, since: startedAt)
        let boundary = previousEnd.map { recordingSecond(at: $0, since: startedAt) } ?? 0
        let earliest = max(shownUntil, boundary, first - 1.25)
        var match: CaptionVoice?
        for turn in voices.reversed() {
            if turn.range.end <= earliest { break }
            guard turn.range.start <= last else { continue }
            if let match, match.sourceKey != turn.sourceKey || match.speaker != turn.speaker {
                captionOwners[id] = nil
                return nil
            }
            if match == nil { match = turn }
        }
        if let previous = captionOwners[id], let match, previous.sourceKey != match.sourceKey {
            captionOwners[id] = nil
        }
        if let previous = captionOwners[id],
           let heard = wallClock(ofRecordingSecond: previous.range.end),
           !pauses.contains(where: { $0.start >= heard && $0.start < end }),
           match == nil || match?.sourceKey == previous.sourceKey {
            if match?.speaker == nil || (match?.range.end ?? 0) < last - 1.25 { return previous }
            if case .unnamed = match?.speaker, previous.speaker == .me { return previous }
        }
        guard let match, match.speaker != nil, match.range.end >= last - 1.25,
              let heard = wallClock(ofRecordingSecond: match.range.end),
              !pauses.contains(where: { $0.start >= heard && $0.start < start }) else { return nil }
        captionOwners[id] = match
        return match
    }

    func pendingBubbles(from captions: LiveCaptions, includePartial: Bool = true, forDisplay: Bool = false) -> [Bubble] {
        var bubbles: [Bubble] = []
        var previousEnd: Date?
        func add(_ id: Int, _ text: String, _ translation: String?, _ start: Date, _ end: Date) {
            let item = captions.segments.first { $0.id == id }
            // Never substitute the receipt clock for a stream with word timestamps.
            let blocked = item?.confirmed == false || item?.span != nil
                || (id == captions.partialID && captions.partialUsesWordClock)
            let turn = blocked ? nil : voice(id: id, start: start, end: end, previousEnd: previousEnd)
            let bubble = Bubble(id: .caption(id), speaker: turn?.speaker, appearance: turn?.appearance, text: text, translation: translation)
            append(forDisplay ? editable(bubble) : bubble, to: &bubbles, start: start, previousEnd: previousEnd)
            previousEnd = end
        }
        let items = pendingCaptions(from: captions)
        let visible = Set(items.map(\.id) + [captions.partialID])
        captionOwners = captionOwners.filter { visible.contains($0.key) }
        for item in items {
            add(item.id, item.line.text, item.translation ?? captions.lineTranslations[item.line.text], item.started, item.ended)
        }
        if includePartial, let start = captions.partialMarks.first?.time {
            let tail = pendingPartial(from: captions)
            if !tail.isEmpty {
                add(captions.partialID, tail, tail == captions.partial ? captions.partialTranslation : nil,
                    start, captions.partialMarks.last?.time ?? start)
            }
        }
        // A punctuation-only seam left by a revised caption is not a new turn.
        return bubbles.filter { !$0.text.allSatisfy { $0.isPunctuation || $0.isWhitespace } }
    }

    private static func join(_ left: String, _ right: String) -> String {
        Alignment.joined([TimedWord(left, 0, 0), TimedWord(right, 0, 0)])
    }

    private func recordingSecond(at date: Date, since start: Date) -> TimeInterval {
        let paused = pauses.reduce(0.0) { sum, pause in
            sum + max(0, min(date, pause.end ?? date).timeIntervalSince(pause.start))
        }
        return max(0, date.timeIntervalSince(start) - paused)
    }

    public func pendingPartial(from captions: LiveCaptions) -> String {
        guard !captions.partial.isEmpty, let boundary = wallClock(ofRecordingSecond: shownUntil) else { return "" }
        let tail = Self.tail(of: captions.partial, marks: captions.partialMarks, started: captions.partialMarks.first?.time,
                             ended: .distantFuture, after: boundary) ?? ""
        // The overlap is a safeguard against missing words. When the entire
        // partial predates attribution and its seam is already visible, drop it.
        if let end = captions.partialMarks.last?.time, end <= boundary,
           let line = lines.last, (!captionsAreRemote || line.speaker != .me),
           line.text.hasSuffix(tail) { return "" }
        let matches = captionMatches(captions)
        if let count = matches.prefixes[captions.partialID] {
            return String(tail.suffix(captions.partial.count - count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !matches.consumed, let start = captions.partialMarks.first?.time,
              let end = captions.partialMarks.last?.time, let line = lines.last,
              let count = confirmedPrefix(captions.partial, start: start, end: end, line: line) else { return tail }
        return String(tail.suffix(captions.partial.count - count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func markUnavailable(_ reason: Reason) {
        guard status != .off else { return }
        status = .unavailable(reason)
    }

    private func registerSpeakers(_ lines: [LiveTranscriptLine]) {
        // Preview cluster IDs and batch speaker IDs are separate namespaces.
        // Bind them only when the audio interval identifies one unambiguous voice.
        var claimed = Set(lines.compactMap { line -> Int? in
            guard case .unnamed(let key) = line.speaker else { return nil }
            return numbers[key]
        })
        for line in lines {
            guard case .unnamed(let key) = line.speaker, numbers[key] == nil else { continue }
            let range = TimeRange(start: line.start, end: line.end)
            let keys = Set(voices.compactMap { turn -> String? in
                guard turn.range.overlap(with: range) > 0, case .unnamed(let source) = turn.speaker else { return nil }
                return source
            })
            if keys.count == 1, let source = keys.first {
                if let existing = numbers[source], !claimed.contains(existing) { numbers[key] = existing }
                if numbers[source] == nil { numbers[source] = number(of: key) }
            }
            claimed.insert(number(of: key))
        }
    }

    func publish(_ lines: [LiveTranscriptLine], covered: TimeInterval = 0, captionsAreRemote: Bool = false) {
        guard status == .listening else { return }
        // Numbers are handed out in order of first appearance in the text, not in snapshot order.
        if streamIdentities.isEmpty { registerSpeakers(lines) }
        self.lines = lines
        confirmedEnding = ""
        if let last = lines.last {
            var next = last.end
            for line in lines.reversed() {
                guard line.speaker == last.speaker, next - line.end < LiveCaptions.paragraphGap,
                      let end = wallClock(ofRecordingSecond: line.end),
                      let start = wallClock(ofRecordingSecond: next),
                      !pauses.contains(where: { $0.start >= end && $0.start < start }) else { break }
                confirmedEnding = String(line.text.suffix(192)) + confirmedEnding
                if confirmedEnding.count >= 192 { break }
                next = line.start
            }
            confirmedEnding = TraditionalChinese.convert(String(confirmedEnding.suffix(192)))
                .lowercased().filter { $0.isLetter || $0.isNumber }
        }
        attributedThrough = max(attributedThrough, covered)
        microphonePhrases = microphonePhrases.map { $0.filter { $0.range.end > attributedThrough } }.filter { !$0.isEmpty }
        shownUntil = max(shownUntil, lines.map(\.end).max() ?? 0)
        self.captionsAreRemote = captionsAreRemote
        matchedCaptionCache = nil
    }

    /// Streaming captions arrive on the wall clock, often after the audio they describe.
    /// Match the last attributed turn once, including when a partial becomes a late final.
    private func captionMatches(_ captions: LiveCaptions) -> (prefixes: [Int: Int], consumed: Bool) {
        let settled = settledMatches(captions)
        guard let line = lines.last, !captionsAreRemote || line.speaker != .me,
              let boundary = wallClock(ofRecordingSecond: line.end), confirmedEnding.count >= 4 else { return settled }
        // A match already behind the boundary belongs to an earlier occurrence.
        if settled.consumed, captions.segments.contains(where: { $0.ended <= boundary && settled.prefixes[$0.id] != nil }) {
            return settled
        }

        // Compare the visible seam across provider segments, including the current
        // partial. Map each character back to its source so translations and the
        // remainder of a partially consumed caption stay attached to the right ID.
        var parts: [(id: Int, skipped: Int, text: String)] = []
        var incoming = ""
        func collect(_ id: Int, _ text: String, _ marks: [LiveCaptions.Mark], _ start: Date, _ end: Date) {
            guard let tail = Self.tail(of: text, marks: marks, started: start, ended: end, after: boundary) else { return }
            parts.append((id, text.count - tail.count, tail))
            incoming += tail.prefix(192 - incoming.count).lowercased().filter { $0.isLetter || $0.isNumber }
        }
        for segment in captions.segments where segment.ended > boundary {
            guard segment.started <= boundary.addingTimeInterval(3), incoming.count < 192,
                  !pauses.contains(where: { $0.start >= boundary && $0.start < segment.started }) else { break }
            collect(segment.id, segment.text, segment.marks, segment.started, segment.ended)
        }
        if let start = captions.partialMarks.first?.time, start <= boundary.addingTimeInterval(3), incoming.count < 192,
           !pauses.contains(where: { $0.start >= boundary && $0.start < start }) {
            collect(captions.partialID, captions.partial, captions.partialMarks, start, .distantFuture)
        }
        var remaining: Int
        if confirmedEnding.count >= 6, let match = incoming.range(of: String(confirmedEnding.suffix(6))),
           confirmedEnding.hasSuffix(incoming[..<match.upperBound]) {
            remaining = incoming.distance(from: incoming.startIndex, to: match.upperBound)
        } else if let length = shortCaptionMatch(parts.map(\.text).joined(), endingAt: line) {
            if let prior = captions.segments.last(where: { $0.ended <= boundary }),
               prior.ended >= boundary.addingTimeInterval(-2),
               shortCaptionMatch(prior.text, endingAt: line) != nil { return settled }
            remaining = length
        } else {
            return settled
        }
        // The single-segment fallback can match a later repetition. Prefer this
        // earlier complete match, preserving independent remote-track matches.
        var prefixes = captionsAreRemote ? settled.prefixes : [:]
        for part in parts {
            var count = part.skipped
            for character in part.text {
                if character.isLetter || character.isNumber {
                    if remaining == 0 { break }
                    remaining -= 1
                }
                count += 1
            }
            prefixes[part.id] = max(prefixes[part.id] ?? 0, count)
            if remaining == 0 {
                // A provider may deliver the sentence terminator with the next
                // phrase, even after a long silence. Never trim the phrase itself.
                if count == part.skipped + part.text.count {
                    let nextID = part.id + 1
                    let next = nextID == captions.partialID ? captions.partial : captions.segments.first { $0.id == nextID }?.text
                    if let first = next?.first, "。！？!?".contains(first) {
                        prefixes[nextID] = max(prefixes[nextID] ?? 0, 1)
                    }
                }
                break
            }
        }
        return (prefixes, true)
    }

    /// A short final may lag a following interjection. Require the whole
    /// phrase, allowing only a sentence-final particle to change spelling.
    private func shortCaptionMatch(_ text: String, endingAt last: LiveTranscriptLine) -> Int? {
        let stops = "。！？!?…"
        let particles = "呢餒捏內啦啊呀喔哦欸耶咧"
        let incoming = text.prefix(while: { !stops.contains($0) }).filter { $0.isLetter || $0.isNumber }
        guard (4...8).contains(incoming.count) else { return nil }
        var trailing = 0
        for line in lines.reversed() {
            guard line.speaker == last.speaker, last.end - line.end <= 2, trailing <= 2 else { break }
            let phrase = line.text.split(whereSeparator: { stops.contains($0) }).last ?? ""
            let spoken = phrase.filter { $0.isLetter || $0.isNumber }
            if spoken == incoming { return incoming.count }
            if let b = spoken.last, particles.contains(b), spoken.count >= 5 {
                let stem = spoken.dropLast()
                if stem == incoming { return incoming.count }
                if let a = incoming.last, particles.contains(a), stem == incoming.dropLast() { return incoming.count }
            }
            trailing += line.text.filter { $0.isLetter || $0.isNumber }.count
        }
        return nil
    }

    private func settledMatches(_ captions: LiveCaptions) -> (prefixes: [Int: Int], consumed: Bool) {
        let lastID = captions.segments.last?.id
        if let cache = matchedCaptionCache, cache.lastID == lastID { return (cache.prefixes, cache.consumed) }
        var prefixes = captionsAreRemote ? matchedPrefixes(of: captions.segments, in: lines) : [:]
        var consumed = false
        if let line = lines.last {
            for segment in captions.segments {
                guard let count = confirmedPrefix(segment.text, start: segment.started, end: segment.ended, line: line) else { continue }
                prefixes[segment.id] = max(prefixes[segment.id] ?? 0, count)
                consumed = true
                break
            }
        }
        matchedCaptionCache = (lastID, prefixes, consumed)
        return (prefixes, consumed)
    }

    private func confirmedPrefix(_ text: String, start: Date, end: Date, line: LiveTranscriptLine) -> Int? {
        guard !captionsAreRemote || line.speaker != .me, let boundary = wallClock(ofRecordingSecond: line.end),
              end >= boundary.addingTimeInterval(-2), start <= boundary.addingTimeInterval(3),
              !pauses.contains(where: { $0.start >= boundary && $0.start < start }) else { return nil }
        // Require a distinctive shared ending and agreement earlier in the sentence.
        // Bound the comparison because this runs on every revision of the active partial.
        let spoken = line.text.suffix(192).lowercased().filter { $0.isLetter || $0.isNumber }
        let incoming = text.prefix(192).lowercased().filter { $0.isLetter || $0.isNumber }
        // Short replies are often repeated. Only use them when the caption already
        // started during this turn, never to suppress a later acknowledgement.
        if start <= boundary, spoken.count < 6, !spoken.isEmpty, spoken == incoming { return text.count }
        let anchor = String(spoken.suffix(6))
        guard anchor.count == 6, let match = incoming.range(of: anchor) else { return nil }
        let prefix = incoming[..<match.upperBound]
        let reference = spoken.suffix(prefix.count)
        if reference != prefix {
            guard prefix.count >= 10 else { return nil }
            let edits = prefix.difference(from: reference).count
            let common = (reference.count + prefix.count - edits) / 2
            guard common * 3 >= prefix.count * 2 else { return nil }
        }
        var remaining = prefix.count
        for (offset, character) in text.enumerated() where character.isLetter || character.isNumber {
            if remaining == 0 { return offset }
            remaining -= 1
        }
        return text.count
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
        status = .off
        lines = []
        confirmedEnding = ""
        voices = []
        captionOwners = [:]
        microphonePhrases = []
        attributedThrough = 0
        recording = UUID()
        corrections = [:]
        numbers = [:]
        streamIdentities = [:]
        shownUntil = 0
        captionsAreRemote = false
        matchedCaptionCache = nil
        startedAt = nil
        pauses = []
    }
}
