import Foundation

extension SpeakerID: CodingKeyRepresentable {
    public var codingKey: CodingKey { StringKey(stringValue: rawValue) }
    public init?<T: CodingKey>(codingKey: T) { self.init(codingKey.stringValue) }
}

private struct StringKey: CodingKey {
    let stringValue: String
    init(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { nil }
}

/// The guest link and owner needed to request a fresh host code for a saved meeting.
public struct MeetingRoom: Codable, Hashable, Sendable {
    public let roomId: String
    public let shareUrl: URL
    public let owner: String

    public init(roomId: String, shareUrl: URL, owner: String) {
        self.roomId = roomId
        self.shareUrl = shareUrl
        self.owner = owner
    }
}

/// The persisted record of one meeting: recording, speakers, transcript, LLM outputs and processing state.
public struct Meeting: Codable, Hashable, Sendable, Identifiable {
    public let id: MeetingID
    public let room: MeetingRoom?
    public var metadata: MeetingMetadata
    public private(set) var audio: RecordingAudio
    public let highlights: [Highlight]

    /// Everyone but the user, who is `SpeakerID.me` and has no record: the remote track's speakers,
    /// then anyone else the mic heard in the room.
    public internal(set) var speakers: [RemoteSpeaker] = []
    public internal(set) var backgroundSpeakers: [RemoteSpeaker] = []
    public internal(set) var backgroundUtterances: [Utterance] = []
    /// Kept across the diarize → match → align checkpoints, then cleared by alignment.
    var pendingBackgroundSpeakerIDs: [SpeakerID]?
    /// Deleted word ranges are removed from the source transcription; keep the deleted IDs'
    /// audio spans as well so a fresh separation does not revive them as empty speaker rows.
    var deletedSpeakerRanges: [Track: [TimeRange]]?
    // Shared time cannot be cut from all tracks. Remember only distinguishable deleted turns.
    var deletedSpeakerSharedRanges: [Track: [TimeRange]]?
    /// Speakers removed by a merge, mapped to the speaker they were merged into.
    public internal(set) var mergedSpeakers: [SpeakerID: SpeakerID] = [:]
    var sharedAudioRanges: [TimeRange]?
    public internal(set) var remoteSegments: [SpeakerSegment] = []
    /// The track `speakers` and `remoteSegments` describe. nil means the remote track; `.me` when
    /// nothing was heard on the remote track, so the room's voices on the mic were separated instead.
    public internal(set) var separatedTrack: Track?
    /// Who spoke when on the mic track of a call where it heard more than the user: the user as
    /// `.me`, anyone else in the room as one of `speakers`. nil when every mic word is the user's.
    public internal(set) var micSegments: [SpeakerSegment]?
    /// Acoustic and text matches needed if processing resumes between separation and alignment.
    var pendingPlaybackWords: Set<TimedWord>?
    public internal(set) var attribution: SpeakerAttribution?
    public internal(set) var transcription: Transcription?
    public internal(set) var utterances: [Utterance] = []

    public var rawTrackPreview: [Utterance] {
        guard utterances.isEmpty, let step = status.resumeStep, step <= .align else { return [] }
        return transcription?.trackPreview(duration: metadata.duration) ?? []
    }
    public internal(set) var suggestions = NameSuggestions()
    public internal(set) var translation: TranscriptTranslation?
    public var currentTranslation: TranscriptTranslation? {
        guard let translation, translation.source == outputs.cleaned else { return nil }
        return translation
    }
    /// User-authored Markdown. Meetings without edits render from their structured outputs.
    public internal(set) var summaryMarkdown: String?
    public internal(set) var perPersonMarkdown: String?

    public func editedMarkdown(_ kind: MeetingDocumentKind) -> String? {
        kind == .summary ? summaryMarkdown : perPersonMarkdown
    }

    // Saved with the document so a crash cannot separate a correction from its undo data.
    var importedTaskIDs: Set<UUID>?
    var agentEdits: [String: AgentEdit]?
    public internal(set) var outputs = LLMOutputs()
    public internal(set) var status: ProcessingStatus = .pending(next: .transcribe)
    public internal(set) var deferredAIStep: ProcessingStep?

    init(id: MeetingID, metadata: MeetingMetadata, audio: RecordingAudio, highlights: [Highlight], room: MeetingRoom? = nil) {
        self.id = id
        self.room = room
        self.metadata = metadata
        self.audio = audio
        self.highlights = highlights.sorted { $0.time < $1.time }
    }

    private enum CodingKeys: String, CodingKey {
        case id, room, metadata, audio, highlights, speakers, mergedSpeakers, remoteSegments, separatedTrack
        case sharedAudioRanges
        case pendingPlaybackWords, micSegments, attribution, transcription, utterances, suggestions, translation
        case summaryMarkdown, perPersonMarkdown, outputs, status, deferredAIStep, agentEdits, importedTaskIDs
        case backgroundSpeakers, backgroundUtterances, pendingBackgroundSpeakerIDs, deletedSpeakerRanges, deletedSpeakerSharedRanges
    }

    public init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decode(MeetingID.self, forKey: .id)
        room = try box.decodeIfPresent(MeetingRoom.self, forKey: .room)
        metadata = try box.decode(MeetingMetadata.self, forKey: .metadata)
        audio = try box.decode(RecordingAudio.self, forKey: .audio)
        highlights = try box.decode([Highlight].self, forKey: .highlights)
        speakers = try box.decode([RemoteSpeaker].self, forKey: .speakers)
        backgroundSpeakers = try box.decodeIfPresent([RemoteSpeaker].self, forKey: .backgroundSpeakers) ?? []
        backgroundUtterances = try box.decodeIfPresent([Utterance].self, forKey: .backgroundUtterances) ?? []
        pendingBackgroundSpeakerIDs = try box.decodeIfPresent([SpeakerID].self, forKey: .pendingBackgroundSpeakerIDs)
        deletedSpeakerRanges = try box.decodeIfPresent([Track: [TimeRange]].self, forKey: .deletedSpeakerRanges)
        deletedSpeakerSharedRanges = try box.decodeIfPresent([Track: [TimeRange]].self, forKey: .deletedSpeakerSharedRanges)
        mergedSpeakers = try box.decode([SpeakerID: SpeakerID].self, forKey: .mergedSpeakers)
        sharedAudioRanges = try box.decodeIfPresent([TimeRange].self, forKey: .sharedAudioRanges)
        remoteSegments = try box.decode([SpeakerSegment].self, forKey: .remoteSegments)
        separatedTrack = try box.decodeIfPresent(Track.self, forKey: .separatedTrack)
        pendingPlaybackWords = try box.decodeIfPresent(Set<TimedWord>.self, forKey: .pendingPlaybackWords)
        micSegments = try box.decodeIfPresent([SpeakerSegment].self, forKey: .micSegments)
        attribution = try box.decodeIfPresent(SpeakerAttribution.self, forKey: .attribution)
        transcription = try box.decodeIfPresent(Transcription.self, forKey: .transcription)
        utterances = try box.decode([Utterance].self, forKey: .utterances)
        suggestions = try box.decode(NameSuggestions.self, forKey: .suggestions)
        translation = try box.decodeIfPresent(TranscriptTranslation.self, forKey: .translation)
        summaryMarkdown = try box.decodeIfPresent(String.self, forKey: .summaryMarkdown)
        perPersonMarkdown = try box.decodeIfPresent(String.self, forKey: .perPersonMarkdown)
        importedTaskIDs = try box.decodeIfPresent(Set<UUID>.self, forKey: .importedTaskIDs)
        agentEdits = try box.decodeIfPresent([String: AgentEdit].self, forKey: .agentEdits)
        outputs = try box.decode(LLMOutputs.self, forKey: .outputs)
        status = try box.decode(ProcessingStatus.self, forKey: .status)
        deferredAIStep = try box.decodeIfPresent(ProcessingStep.self, forKey: .deferredAIStep)
        restoreSharedAudio()
        if let summary = outputs.summary {
            setGeneratedSummary(summary, updateTitle: metadata.title == summary.title)
        }
        joinCleanedFragments()
    }

    mutating func setGeneratedSummary(_ generated: Summary, updateTitle: Bool = true) {
        let summary = generated.removingSourceCitations(from: utterances)
        if summary.actionItems.contains(where: { $0.owner.map(resolve) == .sharedAudio }) {
            outputs.summary = Summary(headline: summary.headline, title: summary.title, terms: summary.terms,
                                      formattedMarkdown: summary.formattedMarkdown, decisions: summary.decisions,
                                      discussionPoints: summary.discussionPoints, actionItems: summary.actionItems.map { item in
                guard item.owner.map(resolve) == .sharedAudio else { return item }
                return .init(text: item.text, owner: nil, sources: item.sources, due: item.due)
            })
        } else {
            outputs.summary = summary
        }
        if updateTitle, !metadata.isTitleEdited, let title = summary.title { metadata.title = title }
    }

    mutating func relabelSpeakers() {
        var starts: [SpeakerID: TimeInterval] = [:]
        for segment in remoteSegments + (micSegments ?? []) {
            starts[segment.speaker] = min(starts[segment.speaker] ?? .infinity, segment.range.start)
        }
        for utterance in utterances where starts[utterance.speaker] == nil {
            starts[utterance.speaker] = utterance.range.start
        }
        speakers = speakers.enumerated().sorted {
            (starts[$0.element.id] ?? .infinity, $0.offset) < (starts[$1.element.id] ?? .infinity, $1.offset)
        }.map(\.element)
        for index in speakers.indices where !speakers[index].id.rawValue.hasPrefix("mbot-") { speakers[index].label = MeetingProcessingPipeline.label(index) }
        for index in backgroundSpeakers.indices {
            backgroundSpeakers[index].label = MeetingProcessingPipeline.label(speakers.count + index)
        }
    }

    mutating func invalidateSpeakerOutputs() {
        suggestions.isStale = true
        if outputs.cleaned != nil || outputs.digests != nil || outputs.summary != nil ||
            summaryMarkdown != nil || perPersonMarkdown != nil {
            outputs.isStale = true
        }
    }

    package var cloudDocumentHasUnorderedFields: Bool {
        pendingPlaybackWords != nil || deletedSpeakerRanges != nil || deletedSpeakerSharedRanges != nil
    }

    package func cloudDocument(names: [PersonID: String]) -> Self {
        var copy = self
        copy.agentEdits = nil
        for index in copy.speakers.indices {
            Self.removeVoiceprints(from: &copy.speakers[index], names: names)
        }
        for index in copy.backgroundSpeakers.indices {
            Self.removeVoiceprints(from: &copy.backgroundSpeakers[index], names: names)
        }
        copy.suggestions.items.removeAll { if case .voiceprint = $0.source { true } else { false } }
        return copy
    }

    private static func removeVoiceprints(from speaker: inout RemoteSpeaker, names: [PersonID: String]) {
        speaker.label = speaker.person.flatMap { names[$0] } ?? speaker.label
        speaker.embeddings = []
        speaker.meetingPhoto = nil
        speaker.briefEmbeddings = nil
    }

    mutating func preserveLocalAudioAndVoiceprints(from local: Self) {
        agentEdits = local.agentEdits
        audio = local.audio
        let priors = local.speakers + local.backgroundSpeakers
        let merged = Dictionary(grouping: priors, by: { resolve($0.id) })
        func restore(_ speaker: inout RemoteSpeaker) {
            if let prior = priors.first(where: { $0.id == speaker.id }) {
                speaker.meetingPhoto = prior.meetingPhoto
                speaker.embeddings = prior.embeddings
                speaker.briefEmbeddings = prior.briefEmbeddings
            }
            for source in merged[speaker.id] ?? [] where source.id != speaker.id {
                speaker.absorbVoiceprints(from: source)
            }
        }
        for index in speakers.indices {
            var speaker = speakers[index]
            restore(&speaker)
            speakers[index] = speaker
        }
        for index in backgroundSpeakers.indices {
            var speaker = backgroundSpeakers[index]
            restore(&speaker)
            backgroundSpeakers[index] = speaker
        }
        let unnamed = Set((speakers + backgroundSpeakers).filter { $0.person == nil }.map(\.id))
        suggestions.items += local.suggestions.items.filter {
            if case .voiceprint = $0.source { return unnamed.contains($0.speaker) }
            return false
        }
    }

    public func speaker(_ id: SpeakerID) -> RemoteSpeaker? {
        speakers.first { $0.id == resolve(id) }
    }

    /// Follows merges so references kept in stale LLM outputs still land on a live speaker.
    public func resolve(_ id: SpeakerID) -> SpeakerID {
        var current = id
        var visited: Set<SpeakerID> = []
        while let next = mergedSpeakers[current], visited.insert(current).inserted { current = next }
        return current
    }

    public func utterance(_ id: UtteranceID) -> Utterance? {
        utterances.first { $0.id == id }
    }

    /// Where the UI jumps to (and plays from) for an LLM output item.
    public func timeRange(of sources: [UtteranceID]) -> TimeRange? {
        let ranges = sources.compactMap { utterance($0)?.range }
        guard let start = ranges.map(\.start).min(), let end = ranges.map(\.end).max() else { return nil }
        return TimeRange(start: start, end: end)
    }

    public func isHighlighted(_ utterance: Utterance) -> Bool {
        highlights.contains { utterance.range.intersects($0.window) }
    }
}

public struct MeetingMetadata: Codable, Hashable, Sendable {
    public var title: String
    public var startedAt: Date
    public var duration: TimeInterval
    public var platform: MeetingPlatform?
    /// Retained so relative deadlines keep the meeting's local date after travelling.
    public var timeZoneIdentifier: String?
    /// Set once the user names the meeting, so a regenerated summary does not rename it.
    public var titleEdited: Bool?
    public var isTitleEdited: Bool { titleEdited ?? false }

    public init(title: String, startedAt: Date, duration: TimeInterval, platform: MeetingPlatform? = nil,
                timeZoneIdentifier: String = TimeZone.current.identifier) {
        self.title = title
        self.startedAt = startedAt
        self.duration = duration
        self.platform = platform
        self.timeZoneIdentifier = timeZoneIdentifier
    }
}

/// File names inside the meeting's directory in the library.
public struct RecordingAudio: Codable, Hashable, Sendable {
    public let micFile: String
    public let remoteFile: String
}

/// A moment the user starred during recording.
public struct Highlight: Codable, Hashable, Sendable {
    public let time: TimeInterval
    public init(time: TimeInterval) { self.time = time }

    /// The user presses the star after hearing something, so the mark covers the speech just before it.
    static let lookback: TimeInterval = 20
    var window: TimeRange { TimeRange(start: max(0, time - Self.lookback), end: time + 1) }
}

public struct RemoteSpeaker: Codable, Hashable, Sendable, Identifiable {
    public let id: SpeakerID
    /// "A", "B", "C" in order of first appearance; shown while the speaker has no person.
    public internal(set) var label: String
    public internal(set) var person: PersonID?
    public internal(set) var embeddings: [Embedding]
    /// Vectors of a speaker with too little clean speech for `embeddings`. Never matched against
    /// voiceprints, but naming the speaker by hand teaches them. nil in meetings processed before.
    public internal(set) var briefEmbeddings: [Embedding]?
    /// Small meeting-scoped portrait. Excluded from cloud documents and voiceprints.
    public internal(set) var meetingPhoto: Data?

    mutating func absorbVoiceprints(from speaker: Self) {
        embeddings += speaker.embeddings.filter { !embeddings.contains($0) }
        let existing = briefEmbeddings ?? []
        let brief = existing + (speaker.briefEmbeddings ?? []).filter { !existing.contains($0) }
        briefEmbeddings = brief.isEmpty ? nil : brief
    }

    /// What naming this speaker teaches their person's voiceprint.
    public var learnableEmbeddings: [Embedding] { embeddings.isEmpty ? briefEmbeddings ?? [] : embeddings }
}

/// How remote speech was split into speakers and what that split can tell the UI.
public enum SpeakerAttribution: Codable, Hashable, Sendable {
    /// The local diarizer split the speakers and detected overlaps. A speaker with too little clean
    /// speech to embed gets no voiceprint, so it is neither matched nor written back on edits.
    case local(overlaps: [TimeRange])
    /// The STT's speaker labels split the speakers; nil `voiceprintsUnavailable` means the embedder ran.
    case transcription(voiceprintsUnavailable: Unavailable?)
    /// All remote speech sits under one unnamed speaker.
    case unseparated(Unavailable)

    public enum Unavailable: Codable, Hashable, Sendable {
        /// Nothing could run: no local model is configured, or the STT returned no speaker labels.
        case noSource
        /// The local model threw; `reason` is its error. Re-running separation may succeed.
        case failed(reason: String)
    }

    public var source: DiarizationSource? {
        switch self {
        case .local: .local
        case .transcription: .transcription
        case .unseparated: nil
        }
    }

    /// nil when the source cannot detect overlapping speech, which is not the same as none detected.
    public var overlaps: [TimeRange]? {
        if case .local(let overlaps) = self { return overlaps }
        return nil
    }

    /// false when no local model embedded the speakers: nothing is matched against or written to voiceprints.
    public var hasVoiceprints: Bool {
        switch self {
        case .local, .transcription(voiceprintsUnavailable: nil): true
        case .transcription, .unseparated: false
        }
    }
}

public struct SpeakerSegment: Codable, Hashable, Sendable {
    public let speaker: SpeakerID
    public let range: TimeRange
    /// Inferred from unattributed words. Never extend this assignment to a neighbour.
    var requiresOverlap: Bool? = nil
}

extension Meeting {
    /// Start playback where the background voice can be heard most clearly. Recognition
    /// timestamps can put an entire sentence at the end of the wrong person's turn.
    public func backgroundPlaybackStart(for speaker: SpeakerID) -> TimeInterval? {
        let turns = remoteSegments + (micSegments ?? [])
        let target = turns.filter { $0.speaker == speaker }.map(\.range).sorted { $0.start < $1.start }
        let others = turns.filter { $0.speaker != speaker }.map(\.range).sorted { $0.start < $1.start }
        var best: TimeRange?
        func consider(_ start: TimeInterval, _ end: TimeInterval) {
            if end - start > (best?.duration ?? 0) { best = TimeRange(start: start, end: end) }
        }
        var firstOther = others.startIndex
        for turn in target {
            while firstOther < others.endIndex && others[firstOther].end <= turn.start { firstOther += 1 }
            var start = turn.start
            for other in others[firstOther...] {
                if other.start >= turn.end || start >= turn.end { break }
                if other.end <= start { continue }
                consider(start, other.start)
                start = max(start, other.end)
            }
            consider(start, turn.end)
        }
        return best?.start ?? target.max { $0.duration < $1.duration }?.start
            ?? backgroundUtterances.first(where: { $0.speaker == speaker })?.range.start
    }
}

public struct Transcription: Codable, Hashable, Sendable {
    public let me: TrackTranscript
    public let remote: TrackTranscript
    /// Temporary display grouped by audio track until speaker attribution is available.
    public func trackPreview(duration: TimeInterval) -> [Utterance] {
        let remoteTrack = SpeakerSegment(speaker: .remote(1), range: TimeRange(start: 0, end: duration))
        return Alignment.utterances(me: me.words, remote: remote.words, segments: [remoteTrack], overlaps: [])
    }

    public init(me: TrackTranscript, remote: TrackTranscript) {
        self.me = me
        self.remote = remote
    }
}

public struct TrackTranscript: Codable, Hashable, Sendable {
    /// The provider that actually produced the words after fallback.
    public let source: TranscriptionSource
    public let content: TranscribedWords
    public init(source: TranscriptionSource, content: TranscribedWords) {
        self.source = source
        self.content = content
    }

    public var words: [TimedWord] { content.words }
}

public struct Utterance: Codable, Hashable, Sendable, Identifiable {
    public let id: UtteranceID
    public internal(set) var speaker: SpeakerID
    public let range: TimeRange
    /// Another remote speaker talked at the same time, so attribution may be wrong. Always false
    /// when `Meeting.attribution` has no overlaps.
    public let isOverlapping: Bool
    /// The user may correct this; `words` keep what the speech service heard.
    public internal(set) var text: String
    public let words: [TimedWord]

    public var track: Track { speaker == .me ? .me : .remote }
}

public struct NameSuggestion: Codable, Hashable, Sendable {
    public enum Source: Codable, Hashable, Sendable {
        /// Voiceprint similarity between the suggest and auto-name thresholds.
        case voiceprint(PersonID, similarity: Double)
        /// Inferred by the LLM from the conversation; `reason` may contain speaker mentions.
        case inferred(name: String, reason: String)
    }

    public let speaker: SpeakerID
    public let source: Source
}

public struct NameSuggestions: Codable, Hashable, Sendable {
    public internal(set) var items: [NameSuggestion] = []
    public internal(set) var isStale = false
}

/// Everything the LLM wrote. Speakers appear only as `SpeakerID`s or `SpeakerMention` tokens.
public struct LLMOutputs: Codable, Hashable, Sendable {
    public internal(set) var cleaned: CleanedTranscript?
    public internal(set) var digests: [PersonDigest]?
    public internal(set) var summary: Summary?
    /// Set by a merge; the user decides whether to regenerate.
    public internal(set) var isStale = false
}

public struct SourcedText: Codable, Hashable, Sendable {
    public let text: String
    public let sources: [UtteranceID]
    public init(text: String, sources: [UtteranceID]) {
        self.text = text
        self.sources = sources
    }
}

public struct TranscriptTranslation: Codable, Hashable, Sendable {
    public let target: String
    public let source: CleanedTranscript
    public let paragraphs: [Int: String]

    public struct Pair: Equatable, Sendable {
        public let original: String
        public let translated: String
    }

    public static func passages(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    public static func pairs(original: String, translated: String) -> [Pair] {
        let originals = passages(original), translations = passages(translated)
        guard originals.count > 1, originals.count == translations.count else {
            return [Pair(original: original, translated: translated)]
        }
        return zip(originals, translations).map { Pair(original: $0, translated: $1) }
    }

    public init(target: String, source: CleanedTranscript, paragraphs: [Int: String]) {
        self.target = target
        self.source = source
        self.paragraphs = paragraphs
    }
}

public struct CleanedTranscript: Codable, Hashable, Sendable {
    public struct Paragraph: Codable, Hashable, Sendable {
        public let speaker: SpeakerID
        public internal(set) var text: String
        public let sources: [UtteranceID]
        public init(speaker: SpeakerID, text: String, sources: [UtteranceID]) {
            self.speaker = speaker
            self.text = text
            self.sources = sources
        }
    }

    public internal(set) var paragraphs: [Paragraph]
    public init(paragraphs: [Paragraph]) { self.paragraphs = paragraphs }
}

public struct PersonDigest: Codable, Hashable, Sendable {
    public let speaker: SpeakerID
    public let points: [SourcedText]
    public init(speaker: SpeakerID, points: [SourcedText]) {
        self.speaker = speaker
        self.points = points
    }
}

public struct Summary: Codable, Hashable, Sendable {
    public struct ActionItem: Codable, Hashable, Sendable {
        public let text: String
        public let owner: SpeakerID?
        public let sources: [UtteranceID]
        public let due: ActionDeadline?
        public init(text: String, owner: SpeakerID?, sources: [UtteranceID], due: ActionDeadline? = nil) {
            self.text = text
            self.owner = owner
            self.sources = sources
            self.due = due
        }
    }

    public let formattedMarkdown: String?
    /// One or two sentences for the meeting list; nil when the provider gave none.
    public let headline: String?
    /// A short name for the meeting; nil when the provider gave none.
    public let title: String?
    /// Names, products and jargon heard in the meeting, offered to the vocabulary.
    public let terms: [String]?
    public let decisions: [SourcedText]
    public let discussionPoints: [SourcedText]
    public let actionItems: [ActionItem]
    public init(headline: String? = nil, title: String? = nil, terms: [String]? = nil, formattedMarkdown: String? = nil,
                decisions: [SourcedText], discussionPoints: [SourcedText], actionItems: [ActionItem]) {
        self.formattedMarkdown = formattedMarkdown
        self.headline = headline
        self.title = title
        self.terms = terms
        self.decisions = decisions
        self.discussionPoints = discussionPoints
        self.actionItems = actionItems
    }
}

/// How LLM free text refers to a speaker, e.g. `{{speaker:r2}}`; replaced with a name at render time.
public enum SpeakerMention {
    public static func token(_ id: SpeakerID) -> String { "{{speaker:\(id.rawValue)}}" }

    public static func substitute(in text: String, name: (SpeakerID) -> String) -> String {
        var result = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{speaker:"), let close = rest[open.upperBound...].range(of: "}}") {
            result += rest[..<open.lowerBound]
            result += name(SpeakerID(String(rest[open.upperBound..<close.lowerBound])))
            rest = rest[close.upperBound...]
        }
        return result + rest
    }
}

public enum ProcessingStep: String, Codable, Sendable, CaseIterable, Comparable {
    case transcribe
    case diarize
    case matchVoiceprints
    case align
    case inferNames
    case cleanTranscript
    case digestPerPerson
    case summarize

    public static func < (a: Self, b: Self) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }

    var next: ProcessingStep? {
        let all = Self.allCases
        let i = all.firstIndex(of: self)! + 1
        return i < all.count ? all[i] : nil
    }
}

/// Steps before `next` (or before the failed step) are complete and their results are in the meeting.
public enum ProcessingStatus: Codable, Hashable, Sendable {
    case pending(next: ProcessingStep)
    case failed(step: ProcessingStep, reason: String)
    case completed

    public var resumeStep: ProcessingStep? {
        switch self {
        case .pending(let step), .failed(let step, _): step
        case .completed: nil
        }
    }

    public func isComplete(_ step: ProcessingStep) -> Bool {
        guard let resume = resumeStep else { return true }
        return step < resume
    }
}
