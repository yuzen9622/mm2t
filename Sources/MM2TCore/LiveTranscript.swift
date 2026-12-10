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
