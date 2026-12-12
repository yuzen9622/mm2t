import Foundation

/// A transient model result used to verify which term changed; only the corrected term is saved.
public struct VocabularyCorrection: Hashable, Sendable {
    public let incorrect: String
    public let correct: String

    public init(incorrect: String, correct: String) {
        self.incorrect = incorrect
        self.correct = correct
    }
}

/// Grounds the model's noun corrections in the exact edit. Semantic classification belongs to
/// the model; this boundary rejects invented spellings, insertions, punctuation and sentence edits.
public enum VocabularyLearning {
    public static func validated(_ corrections: [VocabularyCorrection], from old: String, to new: String) -> [VocabularyCorrection] {
        guard normalized(old) != normalized(new) else { return [] }
        var seen = Set<VocabularyCorrection>()
        let candidates = corrections.filter { pair in
            validTerm(pair.incorrect) && validTerm(pair.correct)
                && normalized(pair.incorrect) != normalized(pair.correct)
                && !addsWords(around: pair.incorrect, in: pair.correct)
                && !addsWords(around: pair.correct, in: pair.incorrect)
                && old.contains(pair.incorrect) && new.contains(pair.correct)
                && seen.insert(pair).inserted
        }
        let before = normalized(old), after = normalized(new)
        let distance = editCost(from: before, to: after)
        return candidates.filter { pair in
            let incorrect = normalized(pair.incorrect), correct = normalized(pair.correct)
            let correctionCost = editCost(from: incorrect, to: correct)
            return before.ranges(of: incorrect).contains { range in
                var replaced = before
                replaced.replaceSubrange(range, with: correct)
                // Applying this replacement must account for that part of the actual edit.
                // Merely finding the two spellings elsewhere in the passage is insufficient.
                return distance - editCost(from: replaced, to: after) == correctionCost
            }
        }
    }

    private static func editCost(from old: String, to new: String) -> Int {
        Array(new).difference(from: Array(old)).count
    }

    private static func validTerm(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text == trimmed && !text.isEmpty && text.count <= 80
            && (text.count > 1 || text.first?.isASCII == true)
            && text.contains(where: \.isLetter)
            && !text.contains(where: { $0.isNewline || "。！？!?，,；;：:".contains($0) })
            && text.split(whereSeparator: \.isWhitespace).count <= 6
    }

    private static func addsWords(around term: String, in text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.count > 1 && words.contains(Substring(term))
    }

    private static func normalized(_ text: String) -> String {
        String(text.filter { !$0.isWhitespace })
    }
}

extension VocabularyLearning {
    /// The lines a document edit changed, so only that passage is sent to the model. Nil when nothing
    /// changed or the change is a rewrite too long to be a correction.
    public static func changedPassage(from old: String, to new: String, limit: Int = 2000) -> (old: String, new: String)? {
        let before = old.split(separator: "\n", omittingEmptySubsequences: false)
        let after = new.split(separator: "\n", omittingEmptySubsequences: false)
        var head = 0
        while head < before.count, head < after.count, before[head] == after[head] { head += 1 }
        var tail = 0
        while tail < before.count - head, tail < after.count - head,
              before[before.count - 1 - tail] == after[after.count - 1 - tail] { tail += 1 }
        let removed = before[head..<(before.count - tail)].joined(separator: "\n")
        let added = after[head..<(after.count - tail)].joined(separator: "\n")
        guard removed != added, !removed.isEmpty, !added.isEmpty, removed.count <= limit, added.count <= limit else { return nil }
        return (removed, added)
    }
}

/// Carries a confirmed correction to every other place the same misheard term appears.
public enum TermReplacement {
    /// All corrections are matched against the original text in one pass, so one correction never
    /// rewrites another's result. Latin terms match whole words only, so fixing "RAE" leaves "RAES"
    /// alone. An occurrence already inside the corrected spelling ("Graph" in "GraphRAG") or inside a
    /// speaker mention token is left as it is.
    public static func apply(_ corrections: [VocabularyCorrection], to text: String) -> String {
        let mentions = speakerMentions(in: text)
        var matches: [(range: Range<String.Index>, correct: String)] = []
        for correction in corrections where !correction.incorrect.isEmpty {
            let protected = mentions + text.ranges(of: correction.correct)
            for range in text.ranges(of: correction.incorrect)
            where !protected.contains(where: { $0.overlaps(range) })
                && !joinsWord(text, before: range.lowerBound, term: correction.incorrect)
                && !joinsWord(text, after: range.upperBound, term: correction.incorrect) {
                matches.append((range, correction.correct))
            }
        }
        guard !matches.isEmpty else { return text }
        var result = "", copied = text.startIndex
        for match in matches.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) where match.range.lowerBound >= copied {
            result += text[copied..<match.range.lowerBound] + match.correct
            copied = match.range.upperBound
        }
        return result + text[copied...]
    }

    private static func speakerMentions(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var rest = text.startIndex
        while let open = text[rest...].range(of: "{{speaker:"), let close = text[open.upperBound...].range(of: "}}") {
            ranges.append(open.lowerBound..<close.upperBound)
            rest = close.upperBound
        }
        return ranges
    }

    private static func isWordCharacter(_ character: Character?) -> Bool {
        guard let character, character.isASCII else { return false }
        return character.isLetter || character.isNumber
    }

    private static func joinsWord(_ text: String, before index: String.Index, term: String) -> Bool {
        isWordCharacter(term.first) && index > text.startIndex && isWordCharacter(text[text.index(before: index)])
    }

    private static func joinsWord(_ text: String, after index: String.Index, term: String) -> Bool {
        isWordCharacter(term.last) && index < text.endIndex && isWordCharacter(text[index])
    }
}
