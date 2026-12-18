import Foundation
import MM2TCore

/// The words the presentation and export need, supplied by the app from its String Catalog so this
/// target stays free of UI strings.
public struct PresentationLabels: Sendable {
    public var me: String
    public var viewTitle: @Sendable (TranscriptView) -> String
    public var microphone = "Microphone"
    public var remoteAudio = "Remote audio"
    public var overlapping: String
    public var notGenerated: String
    public var stale: String
    public var decisions: String
    public var discussionPoints: String
    public var actionItems: String
    public var owner: @Sendable (String) -> String
    public var unassignedOwner: String

    public init(
        me: String, viewTitle: @escaping @Sendable (TranscriptView) -> String, overlapping: String,
        notGenerated: String, stale: String, decisions: String, discussionPoints: String,
        actionItems: String, owner: @escaping @Sendable (String) -> String,
        microphone: String = "Microphone", remoteAudio: String = "Remote audio",
        unassignedOwner: String = "Awaiting confirmation"
    ) {
        self.me = me
        self.microphone = microphone
        self.remoteAudio = remoteAudio
        self.viewTitle = viewTitle
        self.overlapping = overlapping
        self.notGenerated = notGenerated
        self.stale = stale
        self.decisions = decisions
        self.discussionPoints = discussionPoints
        self.actionItems = actionItems
        self.owner = owner
        self.unassignedOwner = unassignedOwner
    }
}

/// Where selecting a generated item takes the user: its earliest source utterance.
public struct JumpTarget: Hashable, Sendable {
    public let utterance: UtteranceID
    public let time: TimeInterval
}

public struct UtteranceRow: Hashable, Sendable, Identifiable {
    public let id: UtteranceID
    public let start: TimeInterval
    public let end: TimeInterval
    public let speaker: SpeakerID
    public let speakerName: String
    public let text: String
    public let isOverlapping: Bool
    public let isHighlighted: Bool
    /// What the speech service heard, with times, for lighting up the line as it is played.
    public var words: [TimedWord] = []
}

public struct SourcedRow: Hashable, Sendable, Identifiable {
    /// Unique across the whole view, since lists show several sections at once.
    public let id: String
    public let speakerName: String?
    public var speakerID: SpeakerID? = nil
    public let text: String
    public let jump: JumpTarget?
    /// When the last source utterance ends, so playback can tell which paragraph it is in.
    public var end: TimeInterval?
    /// When each source utterance was spoken, in order: the rewritten text has no word times of
    /// its own, so playback spreads it across these.
    public var spans: [TimeRange] = []
    public var due: ActionDeadline? = nil
}

public struct DigestSection: Hashable, Sendable, Identifiable {
    public let id: SpeakerID
    public let speakerName: String
    public let points: [SourcedRow]
}

public struct SummarySections: Hashable, Sendable {
    public let decisions: [SourcedRow]
    public let discussionPoints: [SourcedRow]
    /// `speakerName` holds the owner.
    public let actionItems: [SourcedRow]
}

/// The four views as rows, with names substituted at display time (a rename never regenerates).
public struct MeetingPresentation: Sendable {
    public let meeting: Meeting
    public let names: [PersonID: String]
    public let labels: PresentationLabels

    private let trackPreview: [Utterance]

    public init(meeting: Meeting, names: [PersonID: String], labels: PresentationLabels, trackPreview: [Utterance]? = nil) {
        self.trackPreview = trackPreview ?? meeting.rawTrackPreview
        self.meeting = meeting
        self.names = names
        self.labels = labels
    }

    public func speakerName(_ id: SpeakerID) -> String {
        let id = meeting.resolve(id)
        if id == .me { return labels.me }
        return MeetingRenderer(meeting: meeting, names: names).displayName(id)
    }

    public var raw: [UtteranceRow] {
        if !trackPreview.isEmpty {
            return trackPreview.map {
                UtteranceRow(id: UtteranceID("track-" + $0.id.rawValue), start: $0.range.start, end: $0.range.end,
                             speaker: $0.speaker, speakerName: $0.speaker == .me ? labels.microphone : labels.remoteAudio,
                             text: $0.text, isOverlapping: false, isHighlighted: false, words: $0.words)
            }
        }
        return meeting.utterances.map {
            UtteranceRow(id: $0.id, start: $0.range.start, end: $0.range.end, speaker: meeting.resolve($0.speaker),
                         speakerName: speakerName($0.speaker), text: $0.text,
                         isOverlapping: $0.isOverlapping, isHighlighted: meeting.isHighlighted($0), words: $0.words)
        }
    }

    public func cleanedRowID(containing source: UtteranceID) -> String? {
        meeting.outputs.cleaned?.paragraphs.firstIndex { $0.sources.contains(source) }.map { "cleaned-\($0)" }
    }

    public var cleaned: [SourcedRow]? {
        meeting.outputs.cleaned.map { cleaned in
            cleaned.paragraphs.enumerated().map { index, paragraph in
                SourcedRow(id: "cleaned-\(index)", speakerName: speakerName(paragraph.speaker), speakerID: paragraph.speaker,
                           text: substitute(paragraph.text), jump: jump(paragraph.sources),
                           end: paragraph.sources.compactMap { meeting.utterance($0)?.range.end }.max(),
                           spans: paragraph.sources.compactMap { meeting.utterance($0)?.range }.sorted { $0.start < $1.start })
            }
        }
    }

    public func translationHeadings(_ view: TranscriptView) -> [String: String] {
        guard view == .cleaned, let translation = meeting.currentTranslation else { return [:] }
        return Dictionary(uniqueKeysWithValues: translation.paragraphs.map { ("cleaned-\($0.key)", $0.value) })
    }

    public var digests: [DigestSection]? {
        meeting.outputs.digests.map { digests in
            digests.filter { meeting.resolve($0.speaker) != .sharedAudio }.map { digest in
                DigestSection(id: digest.speaker, speakerName: speakerName(digest.speaker),
                              points: rows(digest.points, section: "digest-\(digest.speaker.rawValue)"))
            }
        }
    }

    public var summary: SummarySections? {
        meeting.outputs.summary.map { summary in
            SummarySections(
                decisions: rows(summary.decisions, section: "decision"),
                discussionPoints: rows(summary.discussionPoints, section: "discussion"),
                actionItems: summary.actionItems.enumerated().map { index, item in
                    let owner = item.owner.flatMap { meeting.resolve($0) == .sharedAudio ? nil : $0 }
                    return SourcedRow(id: "action-\(index)", speakerName: owner.map(speakerName), speakerID: owner,
                               text: substitute(item.text), jump: jump(item.sources),
                               due: item.due)
                })
        }
    }

    public func jump(_ sources: [UtteranceID]) -> JumpTarget? {
        sources.compactMap { meeting.utterance($0) }.min { $0.range.start < $1.range.start }
            .map { JumpTarget(utterance: $0.id, time: $0.range.start) }
    }

    /// LLM text names speakers as `{{speaker:r2}}` tokens.
    public func substitute(_ text: String) -> String {
        var result = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{speaker:"), let close = rest[open.upperBound...].range(of: "}}") {
            result += rest[..<open.lowerBound]
            result += speakerName(SpeakerID(String(rest[open.upperBound..<close.lowerBound])))
            rest = rest[close.upperBound...]
        }
        return result + rest
    }

    private func rows(_ items: [SourcedText], section: String) -> [SourcedRow] {
        items.enumerated().map {
            SourcedRow(id: "\(section)-\($0)", speakerName: nil, text: substitute($1.text), jump: jump($1.sources))
        }
    }

    // MARK: Export

    private var summaryHeadline: String? {
        guard let summary = meeting.outputs.summary, let raw = summary.headline else { return nil }
        let text = substitute(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != meeting.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        // The task list owns visibility and completion marks. A generated preview can
        // otherwise bring back a deleted task or repeat a completed task as still open.
        for item in summary.actionItems {
            let task = substitute(item.text).trimmingCharacters(in: .whitespacesAndNewlines)
            if !task.isEmpty && text.contains(task) { return nil }
        }
        return text
    }

    /// The same editable source feeds the document page, Markdown download and Word layout.
    public func documentMarkdown(_ kind: MeetingDocumentKind, actionItems: [SourcedRow]? = nil, completed: Set<String> = []) -> String {
        if let edited = meeting.editedMarkdown(kind) { return edited }
        if kind == .summary, let markdown = meeting.outputs.summary?.formattedMarkdown { return substitute(markdown) }
        var out = ExportText(format: .markdown)
        out.heading(1, labels.viewTitle(kind.view))
        out.line(meeting.metadata.title)
        func section(_ title: String, _ rows: [SourcedRow], showOwner: Bool = false) {
            guard !rows.isEmpty else { return }
            out.heading(2, title)
            for row in rows {
                var details = row.speakerName.map { [labels.owner($0)] } ?? []
                if showOwner && row.speakerName == nil { details.append(labels.owner(labels.unassignedOwner)) }
                if let due = row.due {
                    details.append(due.date.formatted(Date.FormatStyle(date: .abbreviated,
                        time: due.hasTime ? .shortened : .omitted, timeZone: TimeZone(identifier: due.timeZoneIdentifier) ?? .current)))
                }
                let text = completed.contains(row.id) ? "✓ ~~" + row.text + "~~" : row.text
                out.bullet(text + (details.isEmpty ? "" : " (" + details.joined(separator: " · ") + ")"))
            }
        }
        switch kind {
        case .summary:
            if let summary {
                if let summaryHeadline { out.line(summaryHeadline) }
                section(labels.decisions, summary.decisions)
                section(labels.discussionPoints, summary.discussionPoints)
                section(labels.actionItems, actionItems ?? summary.actionItems, showOwner: true)
            }
        case .perPerson:
            for digest in digests ?? [] { section(digest.speakerName, digest.points) }
        }
        return out.text
    }

    public func export(_ view: TranscriptView, as format: ExportFormat, includeTranslation: Bool = false) -> String {
        if let kind = view.document, format == .markdown { return documentMarkdown(kind) }
        if let kind = view.document, let edited = meeting.editedMarkdown(kind) {
            return MeetingMarkdown.attributed(edited).string
        }
        if view == .summary, let markdown = meeting.outputs.summary?.formattedMarkdown {
            return MeetingMarkdown.attributed(substitute(markdown)).string
        }
        let headings = includeTranslation ? translationHeadings(view) : [:]
        func bilingual(_ id: String, _ original: String) -> String {
            guard let text = headings[id], !text.isEmpty else { return original }
            return TranscriptTranslation.pairs(original: original, translated: text)
                .map { $0.translated + "\n" + $0.original }.joined(separator: "\n")
        }
        var out = ExportText(format: format)
        out.heading(1, "\(meeting.metadata.title): \(labels.viewTitle(view))")
        switch view {
        case .raw:
            for row in raw {
                out.entry(time: row.start, speaker: row.speakerName,
                          text: row.text + (row.isOverlapping ? " (\(labels.overlapping))" : ""))
            }
        case .cleaned:
            guard let cleaned else { return out.finished(labels.notGenerated) }
            if meeting.outputs.isStale { out.line(labels.stale) }
            for row in cleaned { out.entry(time: row.jump?.time, speaker: row.speakerName ?? "", text: bilingual(row.id, row.text)) }
        case .perPerson:
            guard let digests else { return out.finished(labels.notGenerated) }
            if meeting.outputs.isStale { out.line(labels.stale) }
            for digest in digests {
                out.heading(2, digest.speakerName)
                for point in digest.points { out.bullet(point.text) }
            }
        case .summary:
            guard let summary else { return out.finished(labels.notGenerated) }
            if meeting.outputs.isStale { out.line(labels.stale) }
            if let summaryHeadline { out.line(summaryHeadline) }
            for (title, items) in [(labels.decisions, summary.decisions), (labels.discussionPoints, summary.discussionPoints)] {
                out.heading(2, title)
                for item in items { out.bullet(item.text) }
            }
            out.heading(2, labels.actionItems)
            for item in summary.actionItems {
                out.bullet(item.text + (item.speakerName.map { " (\(labels.owner($0)))" } ?? ""))
            }
        }
        return out.text
    }

    /// Meeting lengths use minutes/seconds below an hour and hours/minutes from an hour onward.
    public static func duration(_ seconds: TimeInterval, locale: Locale = .current) -> String {
        let seconds = seconds.isFinite ? max(0, seconds.rounded(.down)) : 0
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 3600 ? [.minutes, .seconds] : [.hours, .minutes]
        return Duration.seconds(seconds).formatted(
            .units(allowed: units, width: .wide, maximumUnitCount: 2,
                   zeroValueUnits: .show(length: 1), fractionalPart: .hide(rounded: .down)).locale(locale))
    }

    /// `hh:mm:ss`, as exports and the transcript show it.
    public static func timestamp(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

private struct ExportText {
    let format: ExportFormat
    private(set) var text = ""

    init(format: ExportFormat) { self.format = format }

    mutating func heading(_ level: Int, _ title: String) {
        if !text.isEmpty, !text.hasSuffix("\n\n") { text += "\n" }
        switch format {
        case .markdown: line(String(repeating: "#", count: level) + " " + title)
        case .plainText: line(title)
        }
        text += "\n"
    }

    mutating func line(_ content: String) { text += content + "\n" }

    mutating func entry(time: TimeInterval?, speaker: String, text content: String) {
        let stamp = time.map { "[\(MeetingPresentation.timestamp($0))] " } ?? ""
        switch format {
        case .markdown: line("\(stamp)**\(speaker)**: \(content)\n")
        case .plainText: line("\(stamp)\(speaker): \(content)")
        }
    }

    /// Only the transcript views carry timestamps; the summary and by-person views are copied without them.
    mutating func bullet(_ content: String) { line("- " + content) }

    mutating func finished(_ last: String) -> String {
        line(last)
        return text
    }
}
