import Foundation

/// A speaker edit acts on the displayed words, not on a fresh estimate of who
/// spoke at their timestamps. Duplicate occurrences and the two source tracks matter.
enum SpeakerWordDeletion {
    enum Failure: LocalizedError, CustomStringConvertible {
        case ambiguousSource
        var errorDescription: String? { description }
        var description: String {
            String(localized: "The source of these words is ambiguous. Nothing was deleted.")
        }
    }

    static func removing(_ words: [TimedWord], from transcription: Transcription, tracks: Set<Track>) throws -> Transcription {
        guard !words.isEmpty else { return transcription }
        let target = counts(words)
        let mic = counts(transcription.me.words), remote = counts(transcription.remote.words)
        var removeMic: [TimedWord: Int] = [:], removeRemote: [TimedWord: Int] = [:]
        for (word, n) in target {
            let m = tracks.isEmpty || tracks.contains(.me) ? mic[word, default: 0] : 0
            let r = tracks.isEmpty || tracks.contains(.remote) ? remote[word, default: 0] : 0
            // If both tracks contain the same word at the same time, delete only
            // when the required number on each track is uniquely determined.
            let minMic = max(0, n - r), maxMic = min(m, n)
            guard minMic == maxMic else { throw Failure.ambiguousSource }
            removeMic[word] = minMic
            removeRemote[word] = n - minMic
        }
        return try Transcription(me: removing(removeMic, from: transcription.me), remote: removing(removeRemote, from: transcription.remote))
    }

    private static func counts(_ words: [TimedWord]) -> [TimedWord: Int] {
        words.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    private static func removing(_ counts: [TimedWord: Int], from transcript: TrackTranscript) throws -> TrackTranscript {
        var remaining = counts
        func keep(_ word: TimedWord) -> Bool {
            guard let n = remaining[word], n > 0 else { return true }
            remaining[word] = n - 1
            return false
        }
        switch transcript.content {
        case .unlabeled(let words): return .init(source: transcript.source, content: .unlabeled(words.filter(keep)))
        case .labeled(let words):
            // Identical timestamps and text may still carry different provider labels.
            // A partial deletion cannot identify the right occurrence in that case.
            let targets = words.filter { counts[$0.word, default: 0] > 0 }
            for (word, matches) in Dictionary(grouping: targets, by: \.word) where counts[word, default: 0] < matches.count {
                guard Set(matches.map(\.speaker)).count == 1 else { throw Failure.ambiguousSource }
            }
            return .init(source: transcript.source, content: .labeled(words.filter { keep($0.word) }))
        }
    }
}
