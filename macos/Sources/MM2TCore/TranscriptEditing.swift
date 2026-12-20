import Foundation

public enum TranscriptEditError: Error, Equatable {
    case readOnlySharedAudio
    case unknownUtterance(UtteranceID)
    case unknownParagraph(Int)
    /// The pipeline saves its own copy of the meeting after each step, so an edit made meanwhile would be lost.
    case meetingIsProcessing
}

extension TranscriptEditError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .meetingIsProcessing: InterfaceLanguage.localized("This meeting hasn’t finished processing. Edit it after it finishes.", table: nil, bundle: nil, comment: nil)
        case .readOnlySharedAudio: SpeakerID.sharedAudioLabel
        case .unknownUtterance, .unknownParagraph: nil
        }
    }
}

/// The user's corrections to a meeting's words and title.
public struct TranscriptEditing: Sendable {
    public let library: MeetingLibrary

    public init(library: MeetingLibrary) { self.library = library }

    /// Update quotes tied to this utterance without changing identical words in unrelated sources.
    @discardableResult
    public func edit(_ utterance: UtteranceID, in meetingID: MeetingID, to text: String) async throws -> Meeting {
        var meeting = try await editable(meetingID)
        guard let index = meeting.utterances.firstIndex(where: { $0.id == utterance }) else {
            throw TranscriptEditError.unknownUtterance(utterance)
        }
        guard meeting.resolve(meeting.utterances[index].speaker) != .sharedAudio else { throw TranscriptEditError.readOnlySharedAudio }
        let old = meeting.utterances[index].text
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
        meeting.correctReferences(to: utterance, from: old, to: new)
        meeting.utterances[index].text = new
        try await library.save(meeting)
        return meeting
    }

    /// Adds a follow-up the meeting itself did not produce, e.g. one an agent was asked to add afterwards. It has
    /// no source line; a missing owner or deadline stays empty and shows as unassigned. A user-edited summary
    /// document is left as written; the item joins the meeting's action list.
    @discardableResult
    public func addActionItem(_ text: String, owner: SpeakerID?, due: ActionDeadline?, in meetingID: MeetingID) async throws -> Meeting {
        var meeting = try await editable(meetingID)
        if let owner, meeting.resolve(owner) == .sharedAudio { throw TranscriptEditError.readOnlySharedAudio }
        let item = Summary.ActionItem(text: text.trimmingCharacters(in: .whitespacesAndNewlines), owner: owner, sources: [], due: due)
        let summary = meeting.outputs.summary
        meeting.outputs.summary = Summary(headline: summary?.headline, title: summary?.title, terms: summary?.terms,
                                          formattedMarkdown: summary?.formattedMarkdown, decisions: summary?.decisions ?? [],
                                          discussionPoints: summary?.discussionPoints ?? [], actionItems: (summary?.actionItems ?? []) + [item])
        try await library.save(meeting)
        return meeting
    }

    @discardableResult
    public func editCleaned(paragraph index: Int, in meetingID: MeetingID, to text: String) async throws -> Meeting {
        var meeting = try await editable(meetingID)
        guard var cleaned = meeting.outputs.cleaned, cleaned.paragraphs.indices.contains(index) else {
            throw TranscriptEditError.unknownParagraph(index)
        }
        guard meeting.resolve(cleaned.paragraphs[index].speaker) != .sharedAudio else { throw TranscriptEditError.readOnlySharedAudio }
        cleaned.paragraphs[index].text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        meeting.outputs.cleaned = cleaned
        try await library.save(meeting)
        return meeting
    }

    /// A blank title is ignored. The name sticks: a later summary no longer renames the meeting.
    @discardableResult
    public func rename(_ meetingID: MeetingID, to title: String) async throws -> Meeting {
        var meeting = try await editable(meetingID)
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != meeting.metadata.title else { return meeting }
        meeting.metadata.title = title
        meeting.metadata.titleEdited = true
        try await library.save(meeting)
        return meeting
    }

    /// Fixes the same misheard terms in the rest of the meeting: other transcript lines, the cleaned
    /// transcript and its translation, the summary, per-person notes and the title. A document in
    /// `leaving` is being edited by the user and keeps its text. Saves only when something changed.
    @discardableResult
    public func propagate(_ corrections: [VocabularyCorrection], in meetingID: MeetingID,
                          leaving: Set<MeetingDocumentKind> = []) async throws -> TermPropagation {
        var meeting = try await editable(meetingID)
        let original = meeting
        let changes = meeting.transformText(leaving: leaving) { _, text in
            TermReplacement.apply(corrections, to: text)
        }
        let propagation = TermPropagation(meeting: meeting, changes: changes)
        if meeting != original { try await library.save(meeting) }
        return propagation
    }

    /// Revert only fields which still have the exact value written by this operation.
    @discardableResult
    public func revert(_ propagation: TermPropagation, in meetingID: MeetingID) async throws -> Meeting {
        var meeting = try await editable(meetingID)
        guard meetingID == propagation.meeting.id else { return meeting }
        let changed = meeting.undo(propagation.changes)
        if !changed.isEmpty { try await library.save(meeting) }
        return meeting
    }

    private func editable(_ id: MeetingID) async throws -> Meeting {
        let meeting = try await library.meeting(id)
        if case .pending = meeting.status { throw TranscriptEditError.meetingIsProcessing }
        return meeting
    }
}

/// The video-call address in a calendar event.
public enum MeetingLink {
    static let hosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft", "webex.com", "whereby.com", "meet.jit.si"]

    /// The first address of a known meeting service in `texts` (an event's URL, location and notes, in that order).
    public static func find(in texts: [String]) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        for text in texts {
            let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
            for url in matches.compactMap(\.url) {
                guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      let host = url.host()?.lowercased() else { continue }
                if hosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return url }
            }
        }
        return nil
    }
}

/// A correction carried through a meeting by `TranscriptEditing.propagate`, kept so it can be taken back.
public struct TermPropagation: Sendable {
    public let meeting: Meeting
    let changes: [MeetingTextChange]
}

struct MeetingTextChange: Codable, Hashable, Sendable {
    struct Field: Codable, Hashable, Sendable {
        let area: String
        let sources: [UtteranceID]
        let index: Int
    }
    let field: Field
    let before: String
    let after: String
}

extension Meeting {
    /// IDs keep a later insertion in a different section from shifting the undo targets.
    @discardableResult
    mutating func transformText(leaving: Set<MeetingDocumentKind> = [],
                                _ transform: (MeetingTextChange.Field, String) -> String) -> [MeetingTextChange] {
        var changes: [MeetingTextChange] = []
        var counts: [MeetingTextChange.Field: Int] = [:]
        func fix(_ area: String, _ text: String, _ sources: [UtteranceID] = []) -> String {
            let group = MeetingTextChange.Field(area: area, sources: sources, index: 0)
            let field = MeetingTextChange.Field(area: area, sources: sources, index: counts[group, default: 0])
            counts[group, default: 0] += 1
            let new = transform(field, text)
            if text != new { changes.append(.init(field: field, before: text, after: new)) }
            return new
        }
        func points(_ area: String, _ values: [SourcedText]) -> [SourcedText] {
            values.map { .init(text: fix(area, $0.text, $0.sources), sources: $0.sources) }
        }
        metadata.title = fix("title", metadata.title)
        for i in utterances.indices where resolve(utterances[i].speaker) != .sharedAudio {
            utterances[i].text = fix("utterance", utterances[i].text, [utterances[i].id])
        }
        suggestions.items = suggestions.items.map { item in
            guard case let .inferred(name, reason) = item.source else { return item }
            let key = item.speaker.rawValue
            return NameSuggestion(speaker: item.speaker, source: .inferred(name: fix("name/" + key, name), reason: fix("reason/" + key, reason)))
        }
        if var cleaned = outputs.cleaned {
            let translated = currentTranslation
            var translations = translated?.paragraphs ?? [:]
            for i in cleaned.paragraphs.indices where resolve(cleaned.paragraphs[i].speaker) != .sharedAudio {
                let paragraph = cleaned.paragraphs[i]
                cleaned.paragraphs[i].text = fix("cleaned", paragraph.text, paragraph.sources)
                if let value = translations[i], let translated {
                    translations[i] = fix("translation/" + translated.target, value, paragraph.sources)
                }
            }
            outputs.cleaned = cleaned
            if let translated { translation = .init(target: translated.target, source: cleaned, paragraphs: translations) }
        }
        if !leaving.contains(.summary) {
            summaryMarkdown = summaryMarkdown.map { fix("summaryMarkdown", $0) }
            outputs.summary = outputs.summary.map { summary in
                Summary(headline: summary.headline.map { fix("headline", $0) }, title: summary.title.map { fix("summaryTitle", $0) },
                        terms: summary.terms?.map { fix("term", $0) }, formattedMarkdown: summary.formattedMarkdown.map { fix("formatted", $0) },
                        decisions: points("decision", summary.decisions), discussionPoints: points("discussion", summary.discussionPoints),
                        actionItems: summary.actionItems.map {
                            .init(text: fix("action", $0.text, $0.sources), owner: $0.owner, sources: $0.sources, due: $0.due)
                        })
            }
        }
        if !leaving.contains(.perPerson) {
            perPersonMarkdown = perPersonMarkdown.map { fix("perPersonMarkdown", $0) }
            outputs.digests = outputs.digests?.map { .init(speaker: $0.speaker, points: points("digest/" + $0.speaker.rawValue, $0.points)) }
        }
        return changes
    }

    func conflicts(_ changes: [MeetingTextChange]) -> Set<UtteranceID> {
        Set(changes.compactMap { change in
            guard change.field.area == "utterance", let id = change.field.sources.first,
                  utterance(id)?.text != change.after else { return nil }
            return id
        })
    }

    @discardableResult
    mutating func undo(_ changes: [MeetingTextChange]) -> [MeetingTextChange] {
        let conflicts = conflicts(changes)
        let lookup = Dictionary(uniqueKeysWithValues: changes.map { ($0.field, $0) })
        return transformText { field, current in
            guard let change = lookup[field], current == change.after,
                  conflicts.isDisjoint(with: field.sources) else { return current }
            return change.before
        }
    }

    @discardableResult
    mutating func correctReferences(to id: UtteranceID, from old: String, to new: String) -> [MeetingTextChange] {
        guard old != new, !old.isEmpty else { return [] }
        let correction = SourceCorrection(old: old, new: new)
        return transformText { field, value in
            guard field.sources.contains(id), field.area != "utterance" else { return value }
            if value.contains(old) { return value.replacingOccurrences(of: old, with: new) }
            guard field.sources == [id] else { return value }
            return correction.apply(to: value, translated: field.area.hasPrefix("translation/"))
        }
    }
}
