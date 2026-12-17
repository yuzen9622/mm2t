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

    /// Views generated from the old wording are not regenerated: a corrected typo is not a reason to
    /// pay for it. `propagate` carries a corrected term into them instead.
    @discardableResult
    public func edit(_ utterance: UtteranceID, in meetingID: MeetingID, to text: String) async throws -> Meeting {
        var meeting = try await editable(meetingID)
        guard let index = meeting.utterances.firstIndex(where: { $0.id == utterance }) else {
            throw TranscriptEditError.unknownUtterance(utterance)
        }
        guard meeting.resolve(meeting.utterances[index].speaker) != .sharedAudio else { throw TranscriptEditError.readOnlySharedAudio }
        meeting.utterances[index].text = text.trimmingCharacters(in: .whitespacesAndNewlines)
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
        var texts: [TermPropagation.Text] = []
        meeting.replaceTerms(with: { text in
            let fixed = TermReplacement.apply(corrections, to: text)
            texts.append(.init(before: text, after: fixed))
            return fixed
        }, leaving: leaving)
        let propagation = TermPropagation(meeting: meeting, texts: texts, leaving: leaving)
        guard meeting != original else { return propagation }
        try await library.save(meeting)
        return propagation
    }

    /// Takes back what `propagation` changed. A text edited since keeps the newer wording; if the
    /// meeting's shape changed meanwhile (lines added or removed), nothing is reverted.
    @discardableResult
    public func revert(_ propagation: TermPropagation, in meetingID: MeetingID) async throws -> Meeting {
        var meeting = try await editable(meetingID)
        let current = meeting
        var index = 0
        meeting.replaceTerms(with: { text in
            defer { index += 1 }
            guard propagation.texts.indices.contains(index), text == propagation.texts[index].after else { return text }
            return propagation.texts[index].before
        }, leaving: propagation.leaving)
        guard index == propagation.texts.count, meeting != current else { return current }
        try await library.save(meeting)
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
    struct Text: Sendable {
        let before: String
        let after: String
    }

    public let meeting: Meeting
    /// Every text the propagation passed through, in the order `replaceTerms` visits them.
    let texts: [Text]
    let leaving: Set<MeetingDocumentKind>
}

extension Meeting {
    /// Visits every text in the same order each time, so `TranscriptEditing.revert` can pair them up.
    mutating func replaceTerms(with fix: (String) -> String, leaving: Set<MeetingDocumentKind>) {
        metadata.title = fix(metadata.title)
        for index in utterances.indices where resolve(utterances[index].speaker) != .sharedAudio { utterances[index].text = fix(utterances[index].text) }
        // Only inferred labels are transcript text. Linked people and voiceprint matches keep their identity.
        suggestions.items = suggestions.items.map { suggestion in
            guard case let .inferred(name, reason) = suggestion.source else { return suggestion }
            return NameSuggestion(speaker: suggestion.speaker, source: .inferred(name: fix(name), reason: fix(reason)))
        }
        if var cleaned = outputs.cleaned {
            let translated = currentTranslation
            for index in cleaned.paragraphs.indices where resolve(cleaned.paragraphs[index].speaker) != .sharedAudio { cleaned.paragraphs[index].text = fix(cleaned.paragraphs[index].text) }
            outputs.cleaned = cleaned
            // A Latin term the translation kept verbatim is misheard there too; keep the translation current.
            if let translated {
                translation = TranscriptTranslation(target: translated.target, source: cleaned,
                                                    paragraphs: Dictionary(uniqueKeysWithValues: translated.paragraphs
                                                        .sorted { $0.key < $1.key }.map { ($0.key, fix($0.value)) }))
            }
        }
        if !leaving.contains(.summary) {
            summaryMarkdown = summaryMarkdown.map(fix)
            outputs.summary = outputs.summary.map { summary in
                Summary(headline: summary.headline.map(fix), title: summary.title.map(fix), terms: summary.terms?.map(fix),
                        formattedMarkdown: summary.formattedMarkdown.map(fix),
                        decisions: summary.decisions.map { $0.fixed(fix) },
                        discussionPoints: summary.discussionPoints.map { $0.fixed(fix) },
                        actionItems: summary.actionItems.map {
                            .init(text: fix($0.text), owner: $0.owner, sources: $0.sources, due: $0.due)
                        })
            }
        }
        if !leaving.contains(.perPerson) {
            perPersonMarkdown = perPersonMarkdown.map(fix)
            outputs.digests = outputs.digests?.map { PersonDigest(speaker: $0.speaker, points: $0.points.map { $0.fixed(fix) }) }
        }
    }
}

private extension SourcedText {
    func fixed(_ fix: (String) -> String) -> SourcedText { SourcedText(text: fix(text), sources: sources) }
}
