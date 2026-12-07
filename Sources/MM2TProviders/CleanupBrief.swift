import Foundation
import MM2TCore

/// What the whole meeting says about itself, read once before any chunk is cleaned: its topic,
/// and the words speech recognition got wrong that only that topic resolves (目標課群 in a
/// marketing meeting is 目標客群). A chunk sees a few lines around it; the brief is how it
/// knows the rest of the meeting.
struct CleanupBrief: Hashable, Sendable {
    /// A misheard form and the utterances where it is wrong: the same characters can be right
    /// elsewhere in the meeting (台中這個城市 beside a 程式 heard as 城市).
    struct Term: Hashable, Sendable {
        let heard: String
        let correct: String
        var sources: [UtteranceID]
    }

    var topic: String
    var terms: [Term]

    static let empty = CleanupBrief(topic: "", terms: [])

    /// The topic and the corrections cited in these lines, so a chunk's request changes only
    /// when something it contains changes.
    func lines(for chunk: [LLMUtterance]) -> String? {
        let ids = Set(chunk.map(\.id))
        let relevant = terms.compactMap { term -> String? in
            let cited = term.sources.filter(ids.contains)
            return cited.isEmpty ? nil : "\(term.heard)→\(term.correct)（\(cited.map(\.rawValue).joined(separator: "、"))）"
        }
        guard !topic.isEmpty || !relevant.isEmpty else { return nil }
        var lines: [String] = []
        if !topic.isEmpty { lines.append("主題：" + topic) }
        if !relevant.isEmpty { lines.append("已確認的辨識錯字（括號內是寫錯的發言）：" + relevant.joined(separator: "、")) }
        return lines.joined(separator: "\n")
    }

    /// A later brief of the same recording keeps the first topic and every confirmed correction,
    /// so a checkpoint's chunks keep the requests they were cached under.
    func merging(_ later: CleanupBrief) -> CleanupBrief {
        var merged = terms
        for term in later.terms {
            guard let index = merged.firstIndex(where: { $0.heard == term.heard }) else {
                merged.append(term)
                continue
            }
            guard merged[index].correct == term.correct else { continue }
            merged[index].sources += term.sources.filter { !merged[index].sources.contains($0) }
        }
        return CleanupBrief(topic: topic.isEmpty ? later.topic : topic, terms: merged)
    }

    /// A model may propose a rewrite or an invented word. A correction stands only when the
    /// misheard form is in the transcript and the correct form sounds like it: the same number
    /// of characters with near syllables, or a Latin term the meeting or glossary spells out.
    static func validated(_ proposals: [(heard: String, correct: String, sources: [String])], transcript: LLMTranscript) -> [Term] {
        let text = transcript.utterances.map(\.text).joined(separator: "\n")
        let spelled = (text + "\n" + transcript.glossary.joined(separator: "\n")).lowercased()
        let lines = Dictionary(transcript.utterances.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return proposals.compactMap { proposal in
            let heard = proposal.heard.trimmingCharacters(in: .whitespacesAndNewlines)
            let correct = proposal.correct.trimmingCharacters(in: .whitespacesAndNewlines)
            // Models sometimes cite "[u1]", copying the transcript's brackets.
            let cited = proposal.sources.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[]{} ")) }
            var sources: [UtteranceID] = []
            for line in cited.compactMap({ lines[$0] }) where line.text.contains(heard) && !sources.contains(line.id) {
                sources.append(line.id)
            }
            guard heard != correct, heard.count >= 2, !correct.isEmpty, !sources.isEmpty,
                  !heard.contains(where: \.isNumber), seen.insert(heard).inserted else { return nil }
            if transcript.glossary.contains(correct) || (isLatin(correct) && spelled.contains(correct.lowercased())) || soundsAlike(heard, correct) {
                return Term(heard: heard, correct: correct, sources: sources)
            }
            return nil
        }
    }

    private static func isLatin(_ text: String) -> Bool {
        text.range(of: #"[A-Za-z]"#, options: .regularExpression) != nil
            && text.range(of: #"\p{Han}"#, options: .regularExpression) == nil
    }

    /// Character by character, Mandarin syllables that match once Taiwanese accents merge
    /// (zh/z, ch/c, sh/s, n/l, -ng/-n), or that share an initial or a final: 顯住 and 顯著 do,
    /// 跟 and 與 do not.
    static func soundsAlike(_ heard: String, _ correct: String) -> Bool {
        let a = Array(heard), b = Array(correct)
        guard a.count == b.count, a.allSatisfy(isHan), b.allSatisfy(isHan) else { return false }
        var exact = 0
        for (x, y) in zip(a, b) {
            if x == y { exact += 1; continue }
            guard let p = syllable(x), let q = syllable(y) else { return false }
            if p == q { exact += 1; continue }
            guard (!p.initial.isEmpty && p.initial == q.initial) || p.final == q.final else { return false }
        }
        return exact * 2 >= a.count
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }
    }

    private struct Syllable: Equatable { let initial: String; let final: String }

    private static func syllable(_ character: Character) -> Syllable? {
        let latin = NSMutableString(string: String(character))
        guard CFStringTransform(latin, nil, kCFStringTransformMandarinLatin, false),
              CFStringTransform(latin, nil, kCFStringTransformStripDiacritics, false) else { return nil }
        var sound = (latin as String).lowercased().replacingOccurrences(of: "ü", with: "v")
        guard sound.allSatisfy(\.isLetter) else { return nil }
        for (accent, plain) in [("zh", "z"), ("ch", "c"), ("sh", "s"), ("ng", "n")] {
            sound = sound.replacingOccurrences(of: accent, with: plain)
        }
        if sound.hasPrefix("l") { sound = "n" + sound.dropFirst() }
        let initials = ["b", "p", "m", "f", "d", "t", "n", "g", "k", "h", "j", "q", "x", "z", "c", "s", "r", "y", "w"]
        let initial = initials.first { sound.hasPrefix($0) } ?? ""
        return Syllable(initial: initial, final: String(sound.dropFirst(initial.count)))
    }
}
