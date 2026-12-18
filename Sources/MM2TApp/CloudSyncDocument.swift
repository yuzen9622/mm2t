import Foundation
import MM2TCore

struct CloudSyncDocument: Codable {
    let meeting: Meeting
    let todoDone: [Int]
}

struct CloudSyncView: Encodable {
    struct Speaker: Encodable { let id: String; let name: String }
    struct Action: Encodable { let text: String; let owner: String?; let due: String?; let done: Bool; let sources: [String] }
    struct SummaryView: Encodable {
        let headline: String?
        let decisions: [String]
        let discussionPoints: [String]
        let decisionSources: [[String]]
        let discussionSources: [[String]]
        let actionItems: [Action]
    }
    struct Digest: Encodable { let speaker: String; let points: [String] }
    struct Paragraph: Encodable { let speaker: String; let text: String }
    struct Line: Encodable { let id: String; let speaker: String; let start: Double; let end: Double; let text: String }
    struct Translation: Encodable { let target: String; let paragraphs: [String] }

    let title: String
    let startedAt: Date
    let duration: Int
    let platform: String?
    let speakers: [Speaker]
    let summary: SummaryView?
    let summaryMarkdown: String?
    let perPersonMarkdown: String?
    let digests: [Digest]
    let cleaned: [Paragraph]
    let transcript: [Line]
    let translation: Translation?

    init(_ meeting: Meeting, done: Set<Int>, names: [PersonID: String], me: String) {
        let renderer = MeetingRenderer(meeting: meeting, names: names)
        func name(_ id: SpeakerID) -> String { meeting.resolve(id) == .me ? me : renderer.displayName(meeting.resolve(id)) }
        func text(_ value: String) -> String { SpeakerMention.substitute(in: value, name: name) }
        func speaker(_ id: SpeakerID) -> String { meeting.resolve(id).rawValue }
        title = text(meeting.metadata.title)
        startedAt = meeting.metadata.startedAt
        duration = Int(exactly: meeting.metadata.duration.rounded()) ?? 0
        platform = meeting.metadata.platform.map { $0 == .googleMeet ? "meet" : $0.rawValue }
        let ids = [SpeakerID.me] + meeting.speakers.map(\.id) + meeting.backgroundSpeakers.map(\.id)
            + meeting.utterances.map(\.speaker) + (meeting.outputs.cleaned?.paragraphs.map(\.speaker) ?? [])
            + (meeting.outputs.digests?.map(\.speaker) ?? [])
        var seen = Set<String>()
        speakers = ids.compactMap { id in
            guard !meeting.hasOnlySharedAudio, meeting.resolve(id) != .sharedAudio else { return nil }
            let key = speaker(id)
            return seen.insert(key).inserted ? Speaker(id: key, name: name(id)) : nil
        }
        summary = meeting.outputs.summary.map { summary in
            SummaryView(headline: summary.headline.map(text), decisions: summary.decisions.map { text($0.text) },
                        discussionPoints: summary.discussionPoints.map { text($0.text) },
                        decisionSources: summary.decisions.map { $0.sources.map(\.rawValue) },
                        discussionSources: summary.discussionPoints.map { $0.sources.map(\.rawValue) },
                        actionItems: summary.actionItems.enumerated().map { index, item in
                Action(text: text(item.text), owner: item.owner.flatMap { meeting.resolve($0) == .sharedAudio ? nil : name($0) }, due: item.due.map(Self.isoDay), done: done.contains(index), sources: item.sources.map(\.rawValue))
            })
        }
        summaryMarkdown = (meeting.summaryMarkdown ?? meeting.outputs.summary?.formattedMarkdown).map(text)
        perPersonMarkdown = meeting.perPersonMarkdown.map(text)
        digests = (meeting.outputs.digests ?? []).filter { meeting.resolve($0.speaker) != .sharedAudio }.map {
            Digest(speaker: speaker($0.speaker), points: $0.points.map { text($0.text) })
        }
        cleaned = (meeting.outputs.cleaned?.paragraphs ?? []).map { Paragraph(speaker: speaker($0.speaker), text: text($0.text)) }
        transcript = meeting.utterances.map {
            Line(id: $0.id.rawValue, speaker: speaker($0.speaker), start: $0.range.start, end: $0.range.end, text: text($0.text))
        }
        translation = meeting.currentTranslation.map {
            Translation(target: $0.target, paragraphs: $0.paragraphs.sorted { $0.key < $1.key }.map { text($0.value) })
        }
    }

    private static func isoDay(_ deadline: ActionDeadline) -> String {
        let day = deadline.dateComponents
        return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
    }

    private enum CodingKeys: String, CodingKey {
        case title, startedAt, duration, platform, speakers, summary, summaryMarkdown, perPersonMarkdown
        case digests, cleaned, transcript, translation
    }

    func encode(to encoder: Encoder) throws {
        var out = encoder.container(keyedBy: CodingKeys.self)
        try out.encode(title, forKey: .title)
        try out.encode(startedAt, forKey: .startedAt)
        try out.encode(duration, forKey: .duration)
        try out.encode(platform, forKey: .platform)
        try out.encode(speakers, forKey: .speakers)
        try out.encode(summary, forKey: .summary)
        try out.encode(summaryMarkdown, forKey: .summaryMarkdown)
        try out.encode(perPersonMarkdown, forKey: .perPersonMarkdown)
        try out.encode(digests, forKey: .digests)
        try out.encode(cleaned, forKey: .cleaned)
        try out.encode(transcript, forKey: .transcript)
        try out.encode(translation, forKey: .translation)
    }
}
