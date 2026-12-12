import Foundation

/// One line of the transcript shown while a recording runs: display only, never saved.
public struct LiveTranscriptLine: Identifiable, Equatable, Sendable {
    public enum Speaker: Equatable, Sendable {
        /// The user, recognised by voiceprint.
        case me
        /// A voiceprint matched at the auto-name threshold.
        case person(String)
        /// Nobody matched; the key is stable for one speaker across the recording's snapshots.
        case unnamed(String)
    }

    /// The start in milliseconds: a later snapshot that revises the speaker keeps the same row.
    public let id: Int
    public let start: TimeInterval
    public let speaker: Speaker
    public let appearance: SpeakerAppearance?
    /// Where its last word ends, in recording seconds.
    public let end: TimeInterval
    public let text: String

    public init(start: TimeInterval, end: TimeInterval? = nil, speaker: Speaker, text: String, appearance: SpeakerAppearance? = nil) {
        id = Int((start * 1000).rounded())
        self.start = start
        self.end = max(end ?? start, start)
        self.appearance = appearance
        self.speaker = speaker
        self.text = text
    }
}

extension MeetingProcessingPipeline {
    /// The words heard so far, attributed to speakers the way the saved meeting will be. The
    /// transcript must cover no more than the diarization has settled.
    public func liveTranscript(transcription: Transcription, diarizations: [Track: Diarization], echo: EchoProfile?,
                               metadata: MeetingMetadata, audioURLs: [Track: URL], micEnergy: SpeechEnergy?) async -> [LiveTranscriptLine] {
        let draft = await attributedRecording(transcription: transcription, diarizations: diarizations, echo: echo,
                                              metadata: metadata, highlights: [], audioURLs: audioURLs, micEnergy: micEnergy)
        let people = await voiceprints.allPersons()
        let directory = SpeakerAppearanceDirectory(people)
        let names = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) })
        return draft.utterances.map { utterance in
            let id = draft.resolve(utterance.speaker)
            let speaker: LiveTranscriptLine.Speaker
            if id == .me {
                speaker = .me
            } else if let name = draft.speaker(id)?.person.flatMap({ names[$0] }) {
                speaker = .person(name)
            } else {
                speaker = .unnamed(id.rawValue)
            }
            return LiveTranscriptLine(start: utterance.range.start, end: utterance.range.end, speaker: speaker, text: utterance.text,
                                      appearance: directory.appearance(for: id, in: draft))
        }
    }
}

/// Display-only evidence for captions whose batch transcript has not arrived yet.
public struct CaptionVoice: Sendable, Equatable {
    public let range: TimeRange
    /// nil while the microphone cluster has too little audio to check enrollment.
    public let speaker: LiveTranscriptLine.Speaker?
    public let sourceKey: String
    public let appearance: SpeakerAppearance

    public init(range: TimeRange, speaker: LiveTranscriptLine.Speaker?, appearance: SpeakerAppearance, sourceKey: String? = nil) {
        self.sourceKey = sourceKey ?? appearance.key
        self.range = range
        self.speaker = speaker
        self.appearance = appearance
    }
}

extension MeetingProcessingPipeline {
    public func captionVoices(in heard: Diarization, track: Track) async -> [CaptionVoice] {
        guard !heard.segments.isEmpty else { return [] }
        let user = track == .me ? await claimUser(in: heard) : nil
        let people = await voiceprints.allPersons()
        let enrolled = track == .me && people.contains { $0.isUser == true }
        var identities: [ClusterID: (LiveTranscriptLine.Speaker?, SpeakerAppearance)] = [:]
        for id in Set(heard.segments.map(\.cluster)) {
            if id == user {
                let portrait = people.first { $0.isUser == true }.map { SpeakerAppearance(person: $0.id, portraitID: $0.portraitID) }
                identities[id] = (.me, portrait ?? SpeakerAppearance(key: SpeakerID.me.rawValue))
            } else if case .autoName(let person, _) = await voiceprints.match(heard.embeddings[id] ?? [], thresholds: thresholds),
                      let known = people.first(where: { $0.id == person }) {
                identities[id] = (.person(known.name), SpeakerAppearance(person: person, portraitID: known.portraitID))
            } else {
                let key = "caption-\(track.rawValue)-\(id.rawValue)"
                // A brief positive match can identify the user immediately. An
                // early miss is weaker evidence, so allow a few seconds of speech.
                let speech = heard.segments.lazy.filter { $0.cluster == id }.reduce(0.0) { $0 + $1.range.duration }
                let waiting = enrolled && heard.embeddings[id, default: []].isEmpty &&
                    (heard.briefEmbeddings[id, default: []].isEmpty || (user == nil && speech < 3))
                identities[id] = (waiting ? nil : .unnamed(key), SpeakerAppearance(key: key))
            }
        }
        return heard.segments.compactMap { turn in
            guard let (speaker, appearance) = identities[turn.cluster] else { return nil }
            return CaptionVoice(range: turn.range, speaker: speaker, appearance: appearance,
                                sourceKey: "caption-\(track.rawValue)-\(turn.cluster.rawValue)")
        }
    }
}
