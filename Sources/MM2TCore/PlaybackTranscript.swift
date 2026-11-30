import Foundation

/// Resolve ASR differences inside a phrase heard on both tracks. Exact text alone is
/// insufficient to discard an intervening word: the acoustic profile must also show playback.
enum PlaybackTranscript {
    private struct Token {
        let text: String
        let word: Int
        let range: TimeRange
    }

    private static func tokens(_ words: [TimedWord]) -> [Token] {
        words.enumerated().flatMap { index, word in
            word.text.lowercased().split { $0.isWhitespace || $0 == "-" || $0 == "‐" || $0 == "‑" }
                .compactMap { part in
                    let key = part.filter { $0.isLetter || $0.isNumber }
                    return key.isEmpty ? nil : Token(text: key, word: index, range: word.range)
                }
        }
    }

    /// Hosted ASR may time a whole Chinese sentence at its final syllable on one
    /// track and time each character separately on the other. Match complete
    /// words and require evidence over the spoken interval before removing any.
    private static func sentenceEchoes(mic: [TimedWord], remote: [TimedWord], profile: EchoProfile) -> Set<TimedWord> {
        func parts(_ words: [TimedWord]) -> [Token] {
            words.enumerated().compactMap { index, word in
                let text = word.text.lowercased().filter { $0.isLetter || $0.isNumber }
                return text.isEmpty ? nil : Token(text: text, word: index, range: word.range)
            }
        }
        let capture = parts(mic), reference = parts(remote)
        var dropped = Set<TimedWord>()
        func match(_ sentences: [Token], against words: [Token], sentenceOnMic: Bool) {
            var first = 0
            let reach = Alignment.maxUtteranceDuration + Alignment.repeatWindow
            for sentence in sentences where sentence.range.duration <= Alignment.maxUtteranceDuration
                && sentence.text.count >= Alignment.repeatRun
                && sentence.text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                while first < words.count && words[first].range.end < sentence.range.start - reach { first += 1 }
                var best: Range<Int>?
                var bestDistance = Double.infinity
                for start in first..<words.count {
                    let onset = words[start].range.start
                    if onset > sentence.range.end + Alignment.repeatWindow { break }
                    var remaining = sentence.text[...]
                    for end in start..<words.count {
                        let part = words[end]
                        if end > start && part.range.start - words[end - 1].range.end > EchoProfile.runGap { break }
                        guard remaining.hasPrefix(part.text) else { break }
                        remaining = remaining.dropFirst(part.text.count)
                        guard remaining.isEmpty else { continue }
                        let span = TimeRange(start: onset, end: max(onset, part.range.end))
                        let distance = span.distance(to: sentence.range)
                        if span.duration <= Alignment.maxUtteranceDuration, distance <= Alignment.repeatWindow,
                           distance < bestDistance {
                            let spoken = sentenceOnMic ? sentence.range : span
                            // A recognizer can extend the last character deep into the next
                            // sound. The other individually timed mic words still have evidence.
                            let group = words[start...end]
                            let supportedByWords = !sentenceOnMic && group.count >= Alignment.repeatRun
                                && group.filter { profile.referenceExplains($0.range) }.count * 2 > group.count
                            if supportedByWords || profile.referenceExplains(spoken) {
                                best = start..<(end + 1)
                                bestDistance = distance
                            }
                        }
                        break
                    }
                }
                guard let best else { continue }
                if sentenceOnMic { dropped.insert(mic[sentence.word]) }
                else { dropped.formUnion(words[best].map { mic[$0.word] }) }
            }
        }
        match(reference, against: capture, sentenceOnMic: false)
        match(capture, against: reference, sentenceOnMic: true)
        return dropped
    }

    /// Used only after the mic diarizer completed without detecting a speaker.
    static func unconfirmedRuns(mic: [TimedWord], remote: [TimedWord], removed: Set<TimedWord>,
                                profile: EchoProfile) -> [TimeRange] {
        let words = Alignment.dropping(repeatsOf: remote, from: mic)
            .filter { !removed.contains($0) }
        return profile.wordRuns(words).filter { run in
            let text = Alignment.joined(Array(words[run.indices])).filter { $0.isLetter || $0.isNumber }
            // A single quiet syllable can be stretched across seconds of silence by ASR.
            // Keep it in review when neither track supports a speaker turn.
            if !run.playbackNearby, text.count == 1, profile.isQuietCapture(run.range) { return true }
            if run.range.duration < 0.2 {
                return !profile.hasRetainedMicAudio(from: run.range.start - EchoProfile.runGap, through: run.range.end + EchoProfile.margin)
            }
            // With no detected mic speaker, a partial transcription of a simultaneous
            // playback phrase is ambiguous. Keep the whole run available for review.
            guard run.playbackNearby, text.count >= Alignment.repeatRun,
                  text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) else { return false }
            let reference = remote.filter {
                $0.range.distance(to: run.range) <= EchoProfile.margin
            }.map(\.text).joined().filter { $0.isLetter || $0.isNumber }
            return text.indices.contains { index in
                let phrase = text[index...].prefix(Alignment.repeatRun)
                return phrase.count == Alignment.repeatRun && reference.contains(phrase)
            }
        }.map(\.range)
    }

    static func echoes(mic: [TimedWord], remote: [TimedWord], profile: EchoProfile) -> Set<TimedWord> {
        guard !mic.isEmpty, !remote.isEmpty else { return [] }
        let capture = tokens(mic)
        let parts = Dictionary(grouping: capture, by: \.word).mapValues(\.count)
        let reference = tokens(remote)
        var matches: [(mic: Token, remote: Int)] = []
        var dropped = sentenceEchoes(mic: mic, remote: remote, profile: profile)
        func finish() {
            defer { matches.removeAll(keepingCapacity: true) }
            guard Set(matches.map { $0.mic.word }).count >= Alignment.repeatRun else { return }
            let evidence = matches.map(\.mic).filter { profile.isEcho($0.range) }
            guard !evidence.isEmpty else { return }
            let matchedParts = Dictionary(grouping: matches, by: { $0.mic.word })
            var supported: Set<Int> = []
            var next = 0
            // Require playback evidence locally, even for a long uninterrupted stream of matching text.
            let reach = 3 * Alignment.repeatWindow
            for match in matches {
                let token = match.mic
                while next < evidence.count && evidence[next].range.end < token.range.start - reach { next += 1 }
                if next < evidence.count, evidence[next].range.start <= token.range.end + reach,
                   matchedParts[token.word]?.count == parts[token.word] {
                    dropped.insert(mic[token.word])
                    supported.insert(token.word)
                }
            }
            for (left, right) in zip(matches, matches.dropFirst()) {
                let gap = (left.mic.word + 1)..<max(left.mic.word + 1, right.mic.word)
                guard !gap.isEmpty, right.remote > left.remote + 1,
                      supported.contains(left.mic.word), supported.contains(right.mic.word) else { continue }
                // A substitution occupies a gap on both tracks. Keep an independent
                // interjection, including a different script spoken over the playback.
                let missed = reference[(left.remote + 1)..<right.remote]
                for i in gap {
                    let letters = mic[i].text.unicodeScalars.filter(CharacterSet.letters.contains)
                    guard !letters.isEmpty else { continue }
                    let latin = letters.allSatisfy { $0.isASCII }
                    let range = mic[i].range
                    if latin && profile.hasActivePlayback(during: range) && missed.contains(where: {
                        $0.text.allSatisfy { $0.isASCII && $0.isLetter } &&
                            abs($0.range.start - range.start) <= Alignment.repeatWindow
                    }) { dropped.insert(mic[i]) }
                }
            }
        }
        var start = 0
        var preceding: Token?
        for token in capture {
            if let preceding, token.range.start - preceding.range.end > EchoProfile.runGap { finish() }
            preceding = token
            let time = token.range.start
            while start < reference.count && reference[start].range.start < time - Alignment.repeatWindow { start += 1 }
            if let last = matches.last, time - last.mic.range.end > 2 * Alignment.repeatWindow { finish() }
            var index = max(start, matches.last.map { $0.remote + 1 } ?? start)
            while index < reference.count && reference[index].range.start <= time + Alignment.repeatWindow {
                if reference[index].text == token.text {
                    if let last = matches.last, reference[index].range.start - reference[last.remote].range.end > 2 * Alignment.repeatWindow {
                        finish()
                    }
                    matches.append((token, index))
                    break
                }
                index += 1
            }
        }
        finish()
        return dropped
    }
}
