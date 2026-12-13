import Foundation
import MM2TCore

/// A speaker may really have read the list. Verify against the audio once instead of deleting words.
enum PromptEcho {
    static func checked<Result>(hints: [String], text: (Result) -> String,
                                decode: ([String]) throws -> Result) rethrows -> Result {
        let result = try decode(hints)
        guard hints.count > 1, containsList(text(result), hints: hints) else { return result }
        return try decode([])
    }

    static func containsList(_ text: String, hints: [String]) -> Bool {
        guard hints.count > 1, !text.isEmpty else { return false }
        func normalized(_ value: String) -> String {
            TraditionalChinese.convert(value).lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let heard = normalized(text)
        let terms = hints.map(normalized).filter { !$0.isEmpty }
        return zip(terms, terms.dropFirst()).contains { heard.contains($0 + $1) }
    }
}
