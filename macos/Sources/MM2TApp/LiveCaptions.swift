import Foundation
import MM2TCore
import Observation

/// What the caption bar and the live page show while a recording runs. Display only: none of it
/// is saved, and the transcript of record still comes from the recording after the meeting.
@MainActor @Observable
public final class LiveCaptions {
    public enum Status: Equatable, Sendable {
        case off
        case connecting
        case live
        case reconnecting
        /// Captions stopped for this recording and will not come back without the user; the reason is shown once.
        case unavailable(String)
    }

    public struct Segment: Identifiable, Equatable, Sendable {
        public let id: Int
        public let text: String
        /// When its first words appeared and when it was settled, to group close segments into paragraphs.
        public let started: Date
        public let ended: Date
        /// Its translation on this Mac, when live translation is on and it is not already in the
        /// target language.
        public var translation: String?
        /// How the text grew: at each time, how many characters it had. Lets a surface cut a long
        /// segment by time. Empty when unknown.
        public var marks: [Mark] = []
        var span: CaptionSpan?
        var confirmed = true
    }

    public struct Mark: Equatable, Sendable {
        public let time: Date
        public let count: Int
        public init(time: Date, count: Int) { self.time = time; self.count = count }
    }

    /// Finished segments older than this many are dropped.
    public static let limit = 200
    /// Segments that follow each other more closely than this read as one paragraph.
    public static let paragraphGap: TimeInterval = 2

    public private(set) var segments: [Segment] = []
    /// The unfinished segment, replaced as the service revises it.
    public private(set) var partial = ""
    /// How the unfinished partial has grown; reset with it.
    public private(set) var partialMarks: [Mark] = []
    public private(set) var status: Status = .off
    /// When text last changed; the bar dims after a long quiet stretch.
    public private(set) var lastActivity: Date?
    /// The bar was hidden by the user for this recording.
    public var isBarHidden = false

    /// The language captions are translated into for this recording; nil when translation is off.
    public private(set) var translationTarget: CaptionTarget?
    /// Segments whose final translation has been asked for and has not come back.
    public private(set) var awaitingTranslation: Set<Int> = []
    /// The latest translation of the unfinished partial's settled part. It stays on screen while
    /// the partial grows and is replaced only by a newer one; it is never blanked.
    public private(set) var partialTranslation: String?
    /// What a finished segment shows until its own translation arrives: the last translation of
    /// it while it was still a partial. Kept after a failure, so a shown translation never goes away.
    public private(set) var provisionalTranslations: [Int: String] = [:]

    @ObservationIgnored var onFinalized: ((Segment) -> Void)?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var historyID = -1
    @ObservationIgnored private var committed: [CaptionSpan] = []
    @ObservationIgnored private(set) var partialRevision = 0
    private(set) var timingConflicts = 0
    @ObservationIgnored private var partialStarted: Date?
    @ObservationIgnored private var fixedTranslationSource: CaptionLanguage?
    @ObservationIgnored private var translation: LiveTranslation?
    public private(set) var translationRevision = UUID()
    /// Keyed by the actual utterance, since new snapshots can revise a line at the same time.
    public private(set) var lineTranslations: [String: String] = [:]
    public func translateLines(_ lines: [LiveTranscriptLine]) async {
        guard let translation else { return }
        for line in lines.reversed() {
            guard !Task.isCancelled, self.translation === translation else { return }
            guard lineTranslations[line.text] == nil else { continue }
            if let result = await translation.translatedLine(line.text), !Task.isCancelled, self.translation === translation {
                lineTranslations[line.text] = result
            }
        }
    }

    public internal(set) var translationSession: MeetingID?
    public internal(set) var sourceOverride: CaptionLanguage?
    @ObservationIgnored var translationOverride: Bool?
    public private(set) var preparingTranslation = false

    public init(now: @escaping @Sendable () -> Date = Date.init) {
        self.now = now
    }

    /// Whether a caption surface has anything to do: captions run for this recording.
    public var isActive: Bool { status != .off }
    /// Set when a recording asks for captions, to time how long they take to appear.
    @ObservationIgnored var timer: CaptionTimer?

    struct Turn: Sendable {
        let id: Int
        let source: String
        var range: TimeRange
        var settled: Bool
        var members: [Int] = []
    }

    // Keep fragments of a short partial together, but resample after a
    // complete phrase even if the provider reuses its speaker label.
    var timedTurns: [Turn] {
        var turns: [Turn] = []
        var continuity: Int?
        func add(_ span: CaptionSpan, id: Int, settled: Bool) {
            guard span.eligibleForVoiceMatch, let source = span.speaker, span.range.duration > 0 else {
                continuity = nil
                return
            }
            defer { continuity = span.continuity }
            if let last = turns.last, last.source == source, continuity == span.continuity,
               (0..<0.25).contains(span.range.start - last.range.end), last.range.duration <= 1 {
                turns[turns.count - 1].range = .init(start: last.range.start, end: max(last.range.end, span.range.end))
                turns[turns.count - 1].settled = settled
                turns[turns.count - 1].members.append(id)
            } else {
                turns.append(Turn(id: id, source: source, range: span.range, settled: settled, members: [id]))
            }
        }
        for item in segments {
            if item.confirmed, let span = item.span { add(span, id: item.id, settled: true) } else { continuity = nil }
        }
        for (index, span) in partialSpans.enumerated() { add(span, id: partialID + index, settled: false) }
        return turns
    }

    private(set) var partialSpans: [CaptionSpan] = []
    private(set) var partialUsesWordClock = false

    /// Before grouping, compare original words at the same recording positions. No text-only dedup.
    private func unique(_ words: [CaptionSpan], commit: Bool) -> [CaptionSpan] {
        var result: [CaptionSpan] = []
        for var word in words {
            guard word.eligibleForVoiceMatch || !word.sourceRanges.isEmpty else {
                result.append(word)
                continue
            }
            let original = word.originalText ?? word.text
            // A replay can split a committed word into smaller tokens and relabel the speaker.
            if committed.contains(where: {
                $0.range.start <= word.range.start && $0.range.end >= word.range.end &&
                $0.range != word.range && $0.sourceRanges.count <= 1 && word.sourceRanges.count <= 1 &&
                ($0.originalText ?? $0.text).contains(original)
            }) { continue }
            // A point token covers no audio. It must not consume a following word
            // starting at the same frame, or duplicate itself on a replay.
            if word.range.duration == 0, committed.contains(where: {
                $0.range == word.range && ($0.originalText ?? $0.text) == original
            }) { continue }
            let matches = committed.filter {
                $0.range.start >= word.range.start && $0.range.start < word.range.end && $0.range.duration > 0
            }
            if let same = matches.first(where: { $0.range == word.range && $0.sourceRanges == word.sourceRanges }) {
                if original != (same.originalText ?? same.text) && commit { timingConflicts += 1 }
                continue
            }
            if let first = matches.first, first.range.start == word.range.start {
                let prefix = matches.map { $0.originalText ?? $0.text }.joined()
                guard original.hasPrefix(prefix), let end = matches.last?.range.end, end < word.range.end,
                      original.count > prefix.count, word.sourceRanges.count <= 1 else {
                    if commit && prefix != original { timingConflicts += 1 }
                    continue
                }
                word.text = String(word.text.dropFirst(prefix.count))
                word.originalText = String(original.dropFirst(prefix.count))
                word.range = .init(start: end, end: word.range.end)
                word.sourceRanges = [word.range]
            } else if committed.contains(where: { $0.range.overlap(with: word.range) > 0 && $0.speaker == word.speaker && $0.range.end >= word.range.end }) {
                if commit { timingConflicts += 1 }
                continue
            }
            if commit {
                committed.append(word)
                if committed.count > 4096 { committed.removeFirst(512) }
            }
            result.append(word)
        }
        return result
    }

    private func grouped(_ words: [CaptionSpan]) -> [CaptionSpan] {
        var result: [CaptionSpan] = []
        for word in words {
            if let last = result.last, word.eligibleForVoiceMatch, last.eligibleForVoiceMatch,
               !word.sourceRanges.isEmpty, last.speaker == word.speaker, last.continuity == word.continuity,
               word.range.start - last.range.end < 1.5 {
                let i = result.count - 1
                result[i].text += word.text
                result[i].range = .init(start: last.range.start, end: max(last.range.end, word.range.end))
                result[i].sourceRanges = [result[i].range]
            } else { result.append(word) }
        }
        return result
    }

    func unconfirmed(_ event: StreamingTranscriptEvent) {
        guard case .timed(let final, _) = event else { return }
        let text = final.map(\.text).joined()
        if !text.isEmpty { append(text, at: now(), confirmed: false, historical: true) }
    }

    func receive(_ event: StreamingTranscriptEvent, offset: TimeInterval = 0, session: Int = 0, historical: Bool = false, requiresWordClock: Bool = false) {
        let time = now()
        switch event {
        case .timed(let final, let partial):
            func aligned(_ input: CaptionSpan) -> CaptionSpan {
                var span = input
                span.range = .init(start: offset + input.range.start, end: offset + input.range.end)
                // Preserve a mapped point's provider label for typography only.
                // It is never confirmed, never a turn and never voice evidence.
                let mappedPoint = input.range.duration == 0 && input.sourceRanges.count == 1
                let label = input.speaker.map { "stream-\(session)-\($0)" }
                span.speaker = input.eligibleForVoiceMatch ? label ?? "unlabeled-\(session)" : (mappedPoint ? label : nil)
                return span
            }
            let accepted = grouped(unique(final.map(aligned), commit: true))
            for span in accepted {
                let timed = span.eligibleForVoiceMatch || !span.sourceRanges.isEmpty
                let old = historical || (timed && segments.last?.span.map { span.range.start < $0.range.start } == true)
                append(span.text, at: time, span: timed ? span : nil, confirmed: span.eligibleForVoiceMatch, historical: old)
            }
            guard !historical else { return }
            let tail = grouped(unique(partial.map(aligned), commit: false))
            receive(.partial(tail.map(\.text).joined()), requiresWordClock: true)
            partialSpans = tail.allSatisfy { $0.eligibleForVoiceMatch || !$0.sourceRanges.isEmpty } ? tail : []
            lastActivity = time
        case .partial(let text):
            partialUsesWordClock = requiresWordClock
            partialSpans = []
            let text = TraditionalChinese.convert(text)
            guard text != partial else { return }
            if !text.hasPrefix(partial) {
                partialRevision += 1
                partialTranslation = nil
                translation?.partialFinished()
            }
            if partial.isEmpty, !text.isEmpty { partialStarted = time }
            partial = text
            if text.isEmpty { partialMarks = [] } else { partialMarks.append(Mark(time: time, count: text.count)) }
            lastActivity = time
            partialChanged()
        case .final(let text):
            append(TraditionalChinese.convert(text), at: time, confirmed: !requiresWordClock)
            lastActivity = time
        }
        if status == .connecting || status == .reconnecting { status = .live }
    }

    private func append(_ text: String, at time: Date, span: CaptionSpan? = nil, confirmed: Bool = true, historical: Bool = false) {
        if let span, confirmed {
            segments.removeAll { earlier in
                guard !earlier.confirmed, let prior = earlier.span else { return false }
                if prior.range.overlap(with: span.range) > 0 { return true }
                // The provider may send the complete word again with a duration.
                // A point at the same start covers no frames, so overlap alone misses it.
                return prior.range.duration == 0 && prior.range.start == span.range.start &&
                    prior.speaker != nil && prior.speaker == span.speaker && prior.continuity == span.continuity &&
                    span.text.hasPrefix(prior.text)
            }
        }
        if historical {
            guard !text.isEmpty else { return }
            let item = Segment(id: historyID, text: text, started: time, ended: time, span: span, confirmed: confirmed)
            historyID -= 1
            let index = span.flatMap { incoming in segments.firstIndex { ($0.span?.range.start ?? -.infinity) > incoming.range.start } }
            segments.insert(item, at: index ?? segments.count)
            prune()
            return
        }
        partialSpans = []
        partialUsesWordClock = false
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let started = partialStarted ?? time
        let carried = partialTranslation
        var marks = partialMarks
        partial = ""
        partialMarks = []
        partialStarted = nil
        partialTranslation = nil
        translation?.partialFinished()
        guard !text.isEmpty else { return }
        marks.append(Mark(time: time, count: text.count))
        let segment = Segment(id: nextID, text: text, started: started, ended: time, marks: marks, span: span, confirmed: confirmed)
        segments.append(segment)
        if let carried, needsTranslation(text) { provisionalTranslations[segment.id] = carried }
        nextID += 1
        prune()
        if confirmed {
            translation?.finished(segment)
            onFinalized?(segment)
        }
    }

    private func prune() {
        if segments.count > Self.limit {
            segments.removeFirst(segments.count - Self.limit)
            let kept = Set(segments.map(\.id))
            awaitingTranslation.formIntersection(kept)
            provisionalTranslations = provisionalTranslations.filter { kept.contains($0.key) }
        }
    }

    /// A session ended mid-segment: its unfinished words stay as they were last heard, since the
    /// next session will not hear that audio again.
    func settlePartial() {
        guard !partial.isEmpty else { return }
        if partialSpans.isEmpty { append(partial, at: now(), confirmed: false) }
        else { for span in partialSpans { append(span.text, at: now(), span: span, confirmed: false) } }
    }

    func set(_ status: Status) {
        if status == .reconnecting { settlePartial() }
        self.status = status
    }

    /// The recording stopped: everything goes.
    func clear() {
        committed = []
        timingConflicts = 0
        partialRevision += 1
        segments = []
        partialSpans = []
        partialUsesWordClock = false
        partial = ""
        partialMarks = []
        partialStarted = nil
        status = .off
        lastActivity = nil
        isBarHidden = false
        translationSession = nil
        translationOverride = nil
        sourceOverride = nil
        resetTranslation()
    }

    // MARK: Translation

    private func resetTranslation() {
        lineTranslations = [:]
        translationRevision = UUID()
        preparingTranslation = false
        translation?.stop()
        translation = nil
        fixedTranslationSource = nil
        translationTarget = nil
        awaitingTranslation = []
        partialTranslation = nil
        provisionalTranslations = [:]
        for index in segments.indices where segments[index].translation != nil { segments[index].translation = nil }
    }

    /// Resolve just the translator. The audio stream and the caption segment identities stay live.
    func configureTranslation(settings: AppSettings, catalog: any ProviderCatalog, prepare: () async -> Void = {}) async {
        resetTranslation()
        let revision = translationRevision
        let target = settings.captionTranslation.target
        let wantsTranslation = translationSession != nil && (translationOverride ?? settings.translationEnabled) && target != nil
        preparingTranslation = wantsTranslation
        await prepare()
        timer?.log("caption_translation_prepared")
        guard revision == translationRevision else { return }
        defer { if revision == translationRevision { preparingTranslation = false } }
        guard wantsTranslation, let target else { return }
        let engine = settings.captionEngine
        let source = sourceOverride
        guard let translator = await catalog.captionTranslator(for: target, engine: engine, source: source),
              revision == translationRevision, !Task.isCancelled else { return }
        timer?.log("caption_translator_ready")
        translate(with: translator, to: target, engine: engine, source: source)
        translation?.partialChanged()
    }

    /// Translates this recording's captions into `target` from here on. The translation queue belongs to this target and engine.
    func translate(with translator: any CaptionTranslator, to target: CaptionTarget, engine: CaptionEngine = .firefox, source: CaptionLanguage? = nil,
                   sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        translation?.stop()
        fixedTranslationSource = source
        translationTarget = target
        translation = LiveTranslation(captions: self, translator: translator, target: target, engine: engine, source: source, now: now, sleep: sleep)
    }

    /// The id the unfinished partial will have once it settles.
    var partialID: Int { nextID }

    /// The text needs translating: translation is on and it is in the other language.
    func needsTranslation(_ text: String) -> Bool {
        guard let target = translationTarget, let language = CaptionLanguage.of(text) else { return false }
        return target.route(from: fixedTranslationSource ?? language) != .none
    }

    /// The translation a surface shows for a finished segment: its own, or until that arrives the
    /// one it had as a partial.
    public func shownTranslation(of segment: Segment) -> String? {
        segment.translation ?? provisionalTranslations[segment.id]
    }

    /// A segment's main text: its translation, its own words when none is needed or one failed
    /// before anything was shown, or nothing yet.
    public func mainText(of segment: Segment) -> String? {
        if let shown = shownTranslation(of: segment) { return shown }
        return awaitingTranslation.contains(segment.id) ? nil : segment.text
    }

    /// The same for the unfinished partial: its last translation, or its own words when it needs none.
    public var partialMainText: String {
        partialTranslation ?? (needsTranslation(partial) ? "" : partial)
    }

    /// Segments as a surface shows them as main text, leaving out those with nothing to show yet.
    public var displaySegments: [Segment] {
        segments.compactMap { segment in
            mainText(of: segment).map { Segment(id: segment.id, text: $0, started: segment.started, ended: segment.ended) }
        }
    }

    private func partialChanged() {
        translation?.partialChanged()
    }

    func willTranslate(_ id: Int) {
        if segments.contains(where: { $0.id == id }) { awaitingTranslation.insert(id) }
    }

    /// Attaches a final result to its own segment by identity, whatever order results come back in.
    /// A failure (nil) keeps whatever the segment already showed.
    func attach(_ text: String?, to id: Int) {
        awaitingTranslation.remove(id)
        guard let text, let index = segments.firstIndex(where: { $0.id == id }) else { return }
        segments[index].translation = text
        provisionalTranslations[id] = nil
    }

    /// A translation of part of the partial that will become segment `id`. It replaces the shown
    /// one in one step; one arriving after its segment settled updates that segment's interim text.
    func attachPartial(_ text: String, for id: Int) {
        if id == nextID {
            partialTranslation = text
        } else if let segment = segments.first(where: { $0.id == id }), segment.translation == nil,
                  needsTranslation(segment.text) {
            provisionalTranslations[id] = text
        }
    }

    /// The text the live page shows as paragraphs: consecutive segments less than `paragraphGap` apart join.
    public var paragraphs: [[Segment]] {
        var result: [[Segment]] = []
        for segment in segments {
            if let previous = result.last?.last, segment.started.timeIntervalSince(previous.ended) < Self.paragraphGap {
                result[result.count - 1].append(segment)
            } else {
                result.append([segment])
            }
        }
        return result
    }
}
