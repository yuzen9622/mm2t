import Foundation

enum QuietSpeechBoundary {
    struct Ending {
        let index: Int
        let segment: Diarization.Segment
    }

    /// A short detected turn can interrupt a longer quiet aside. Check whole adjacent
    /// phrases, but never bridge a phrase mostly supported by an actual user turn.
    static func unsupportedPhrases(words: [TimedWord], turns: [TimeRange], energy: SpeechEnergy) -> [TimeRange] {
        let turns = turns.sorted { $0.start < $1.start }
        guard let reference = energy.voicedMedian(in: turns), reference.db.isFinite else { return [] }
        var phrases: [TimeRange] = [], run: TimeRange?, phrase: TimeRange?, index = 0
        func finishRun() {
            if let run, run.duration >= SpeakerGate.minForegroundSpeech,
               let level = energy.voicedMedian(in: [run]), level.seconds > 0,
               level.db <= reference.db - SpeakerGate.roomDrop { phrases.append(run) }
            run = nil
        }
        func finishPhrase() {
            guard let span = phrase else { return }
            phrase = nil
            while index < turns.count && turns[index].end <= span.start { index += 1 }
            var i = index, covered = 0.0
            while i < turns.count && turns[i].start < span.end {
                covered += turns[i].overlap(with: span)
                i += 1
            }
            guard span.duration > 0, covered * 3 < span.duration else { finishRun(); return }
            if let run, span.start - run.end > 0.45 { finishRun() }
            run = TimeRange(start: run?.start ?? span.start, end: span.end)
        }
        for word in words.sorted(by: { $0.range.start < $1.range.start }) {
            if let phrase, word.range.start - phrase.end > Alignment.maxPause { finishPhrase(); finishRun() }
            phrase = TimeRange(start: phrase?.start ?? word.range.start, end: max(phrase?.end ?? 0, word.range.end))
            if word.text.last.map({ "。！？.!?".contains($0) }) == true { finishPhrase() }
        }
        finishPhrase(); finishRun()
        return phrases
    }

    struct PhraseCore {
        let phrase: TimeRange
        let evidence: Diarization.Segment
    }

    /// The loud edge of a nearby user turn can dominate a whole-phrase voiceprint.
    /// Verify the quiet interior only when it accounts for most of the spoken phrase.
    static func callPhraseCores(words: [TimedWord], turns: [SpeakerSegment], energy: SpeechEnergy) -> [PhraseCore] {
        let ordered = turns.sorted { $0.range.start < $1.range.start }
        guard let reference = energy.voicedMedian(in: ordered.filter { $0.speaker == .me }.map(\.range)), reference.db.isFinite else { return [] }
        let utterances = Alignment.utterances(me: words, remote: [], segments: [], overlaps: [], micSegments: ordered)
        var result: [PhraseCore] = [], first = 0
        var precedingTurnEnd = 0.0, precedingWordEnd = 0.0
        func assess(_ phrase: TimeRange, after wordEnd: TimeInterval) {
            while first < ordered.count && ordered[first].range.end <= phrase.start {
                precedingTurnEnd = max(precedingTurnEnd, ordered[first].range.end)
                first += 1
            }
            let turns = ordered[first...].prefix { $0.range.start < phrase.end }.filter { $0.range.overlap(with: phrase) > 0 }
            guard turns.allSatisfy({ $0.speaker == .me }) else { return }
            let interior = turns.reduce([phrase]) { pieces, turn in pieces.flatMap { $0.subtracting(turn.range) } }
            guard let core = interior.max(by: { $0.duration < $1.duration }),
                  core.duration * 3 >= phrase.duration * 2, core.start - phrase.start <= 0.45, phrase.end - core.end <= 0.45,
                  let level = energy.voicedMedian(in: [core]), level.seconds > 0, level.db <= reference.db - SpeakerGate.roomDrop else { return }
            // ASR may start just after speech onset. If the clean core is barely too
            // short for a voiceprint, use unassigned lead-in, never the following reply.
            var sample = core
            if core.duration < 1 {
                let start = max(core.end - 1, core.start - EchoProfile.margin, precedingTurnEnd, wordEnd)
                guard core.start == phrase.start, start >= 0, core.end - start >= 1 else { return }
                sample = TimeRange(start: start, end: core.end)
            }
            result.append(.init(phrase: phrase, evidence: .init(cluster: ClusterID("core-\(result.count)"), range: sample)))
        }
        for utterance in utterances {
            guard utterance.speaker == .me else {
                precedingWordEnd = max(precedingWordEnd, utterance.range.end)
                continue
            }
            var start: TimeInterval?
            var prior = precedingWordEnd
            for word in utterance.words {
                if start == nil { start = word.range.start; prior = precedingWordEnd }
                precedingWordEnd = max(precedingWordEnd, word.range.end)
                if word.text.last.map({ "。！？.!?".contains($0) }) == true, let from = start {
                    assess(TimeRange(start: from, end: word.range.end), after: prior)
                    start = nil
                }
            }
        }
        return result
    }

    /// Recheck a short user turn surrounded by independently detected quiet speech on the call mic.
    /// The caller still needs a voiceprint from the intervening phrase before moving it to background.
    static func callIslands(gaps: [TimeRange], turns: [SpeakerSegment]) -> [Diarization.Segment] {
        let turns = turns.sorted { $0.range.start < $1.range.start }
        var result: [Diarization.Segment] = [], first = 0
        for (left, right) in zip(gaps, gaps.dropFirst()) {
            let duration = right.start - left.end
            guard duration > 0, duration < SpeakerGate.minForegroundSpeech else { continue }
            let range = TimeRange(start: left.end, end: right.start)
            while first < turns.count && turns[first].range.end <= range.start { first += 1 }
            let overlapping = turns[first...].prefix { $0.range.start < range.end }.filter { $0.range.overlap(with: range) > 0 }
            guard overlapping.count == 1, let turn = overlapping.first, turn.speaker == .me,
                  turn.range.start >= range.start, turn.range.end <= range.end, turn.range.duration <= duration / 2 else { continue }
            result.append(.init(cluster: ClusterID("island-\(result.count)"), range: range))
        }
        return result
    }

    /// Check only a short sentence ending cut off by the return of a detected voice.
    /// A punctuation mark alone isn't evidence about who said the sentence.
    static func endings(words: [TimedWord], gaps: [TimeRange]) -> [Ending] {
        let words = words.sorted { $0.range.start < $1.range.start }
        var result: [Ending] = [], first = 0
        for (index, gap) in gaps.enumerated() {
            while first < words.count && words[first].range.start < gap.start { first += 1 }
            var start = gap.start
            for word in words[first...] {
                if word.range.end > gap.end + 0.45 { break }
                guard word.text.last.map({ "。！？.!?".contains($0) }) == true else { continue }
                if word.range.end <= gap.end {
                    start = word.range.end
                    continue
                }
                guard gap.end - start >= 1, index + 1 == gaps.count || word.range.end < gaps[index + 1].start else { break }
                result.append(Ending(index: index, segment: .init(cluster: ClusterID("gap-\(index)"),
                    range: TimeRange(start: start, end: word.range.end))))
                break
            }
        }
        return result
    }
}
