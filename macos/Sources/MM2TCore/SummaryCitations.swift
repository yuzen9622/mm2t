import Foundation

extension Summary {
    /// Clean model-authored prose before it feeds the editor, exports or search. The same
    /// operation runs when loading older meetings. User-authored Markdown is stored separately.
    func removingSourceCitations(from utterances: [Utterance]) -> Summary {
        lazy var sourceIDs = Set(utterances.map(\.id.rawValue))
        lazy var spokenIDs: Set<String> = {
            var ids = Set<String>()
            // A literal identifier discussed in the meeting can legitimately appear in parentheses.
            for line in utterances where line.text.contains("u") || line.text.contains("U") {
                ids.formUnion(Self.identifiers(in: line.text.lowercased()))
            }
            return ids
        }()

        func clean(_ text: String) -> String {
            guard text.contains("u") else { return text }
            let input = text as NSString
            let matches = Self.citations.matches(in: text, range: NSRange(location: 0, length: input.length))
            let output = NSMutableString(string: text)
            for match in matches.reversed() where match.range(at: 2).location != NSNotFound {
                let ids = Self.identifiers(in: input.substring(with: match.range(at: 2)))
                if ids.allSatisfy(sourceIDs.contains), !ids.allSatisfy(spokenIDs.contains) {
                    output.deleteCharacters(in: match.range)
                }
            }
            return output as String
        }
        func optional(_ text: String?) -> String? {
            guard let text else { return nil }
            let result = clean(text)
            return result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : result
        }
        func point(_ item: SourcedText) -> SourcedText {
            SourcedText(text: clean(item.text), sources: item.sources)
        }

        return Summary(headline: optional(headline), title: optional(title), terms: terms,
                       formattedMarkdown: optional(formattedMarkdown), decisions: decisions.map(point),
                       discussionPoints: discussionPoints.map(point), actionItems: actionItems.map {
                           .init(text: clean($0.text), owner: $0.owner, sources: $0.sources, due: $0.due)
                       })
    }

    private static let identifier = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])u[0-9]+(?![A-Za-z0-9_])"#)

    private static func identifiers(in text: String) -> [String] {
        let input = text as NSString
        return identifier.matches(in: text, range: NSRange(location: 0, length: input.length))
            .map { input.substring(with: $0.range) }
    }

    private static let citations: NSRegularExpression = {
        let ids = #"u[0-9]+(?:(?:\h*[,，、;；/–—-]\h*|\h+)u[0-9]+)*"#
        let content = #"\h*(?:(?:來源|發言|sources?)\h*[:：]\h*)?"# + ids + #"\h*"#
        let group = #"(?:\("# + content + #"\)|（"# + content + #"）|\["# + content + #"\]|【"# + content + #"】)"#
        // Skip Markdown code spans/fences. Keep link labels, destinations and reference
        // definitions intact. A citation may follow the final punctuation or precede it.
        let code = #"(?s)(\x60+|~{3,}).*?\1"#
        let bare = #"(?<=[。！？.!?])\h+"# + ids
        let boundary = #"(?=\h+"# + group + #"|\h*(?:$|[。，、！？；：,.!?;|]|\*{1,3}$))"#
        let citation = #"(\h*(?<![\\!\]])"# + group + "|" + bare + ")" + boundary
        return try! NSRegularExpression(pattern: code + "|" + citation, options: .anchorsMatchLines)
    }()
}

