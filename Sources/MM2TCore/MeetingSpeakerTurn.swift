import Foundation

extension SpeakerID {
    /// A transcript source only. There must never be a RemoteSpeaker or voiceprint for it.
    public static let sharedAudio = SpeakerID("screenShare")
    public static var sharedAudioLabel: String {
        InterfaceLanguage.localized("Screen share audio", table: nil, bundle: nil, comment: nil)
    }

    // The worker reserves this value in the existing 32-hex wire format.
    // Older Meet imports have only the platform-generated presentation label.
    package static let sharedAudioWireID = String(repeating: "0", count: 32)
    package static func isPresentation(id: String?, label: String) -> Bool {
        if id == sharedAudioWireID { return true }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["的簡報", "的演示文稿", "'s presentation", "’s presentation", " (presentation)"].contains { name.hasSuffix($0) }
    }
}

package struct MeetingSpeakerTurn: Decodable, Sendable {
    package let speakerId: String
    package let name: String
    package let startMs: Int
    package let endMs: Int
    package let avatar: Data?

    package var source: SpeakerID {
        SpeakerID.isPresentation(id: speakerId, label: name) ? .sharedAudio : SpeakerID("mbot-" + speakerId)
    }

    // Local ASR may return a complete sentence as one timed word. Restore turn
    // boundaries before any summaries refer to the aligned utterance IDs.
    static func split(_ utterances: [Utterance], using turns: [Self]) -> [Utterance] {
        guard turns.count > 1 else { return utterances }
        var result: [Utterance] = []
        for line in utterances {
            let candidates = turns.filter { Double($0.startMs) < line.range.end * 1000 && Double($0.endMs) > line.range.start * 1000 }
            guard line.speaker != .me, !line.isOverlapping, line.words.count > 1,
                  Set(candidates.map(\.source)).count > 1 else { result.append(line); continue }
            // A word spanning multiple turns keeps its local speaker without hiding its neighbours.
            var ids = line.words.map { singleSpeaker(candidates, during: $0.range)?.source }
            // A trailing punctuation token can lie past a speaker boundary but has no voice.
            for i in line.words.indices.dropFirst() where line.words[i].range.duration == 0 &&
                line.words[i].text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)).isEmpty {
                ids[i] = ids[i - 1]
            }
            guard Set(ids).count > 1 else { result.append(line); continue }
            var start = 0
            for end in 1...ids.count where end == ids.count || ids[end] != ids[start] {
                let words = Array(line.words[start..<end])
                let range = TimeRange(start: words[0].range.start, end: words.reduce(words[0].range.end) { max($0, $1.range.end) })
                result.append(Utterance(id: line.id, speaker: line.speaker, range: range, isOverlapping: false,
                                        text: Alignment.joined(words), words: words))
                start = end
            }
        }
        guard result.count != utterances.count else { return utterances }
        return result.enumerated().map { index, line in
            Utterance(id: UtteranceID("u\(index + 1)"), speaker: line.speaker, range: line.range,
                      isOverlapping: line.isOverlapping, text: line.text, words: line.words)
        }
    }

    package static func singleSpeaker(_ turns: [Self], during range: TimeRange, allowGap: Bool = true) -> Self? {
        let start = range.start * 1000, end = range.end * 1000
        var matches = turns.filter { Double($0.startMs) < end && Double($0.endMs) > start }
        // Match the worker's Speakers.match clock tolerance only in a gap.
        // Never let a nearby speaker displace or resolve an actual overlap.
        if matches.isEmpty && allowGap {
            matches = turns.filter { Double($0.startMs) <= end + 200 && Double($0.endMs) >= start - 350 }
        }
        guard Set(matches.map(\.source)).count == 1 else { return nil }
        return matches.first { $0.avatar != nil } ?? matches.first
    }
}

extension Meeting {
    public var hasOnlySharedAudio: Bool {
        !utterances.isEmpty && backgroundSpeakers.isEmpty && utterances.allSatisfy { resolve($0.speaker) == .sharedAudio }
    }

    // Normalize only platform-supplied identities, never a manually named local speaker.
    mutating func restoreSharedAudio() {
        let legacy = Set(speakers.filter {
            $0.id.rawValue.hasPrefix("mbot-") && SpeakerID.isPresentation(id: String($0.id.rawValue.dropFirst(5)), label: $0.label)
        }.map(\.id))
        guard !legacy.isEmpty else { return }
        for id in legacy { mergedSpeakers[id] = .sharedAudio }
        for i in utterances.indices where legacy.contains(utterances[i].speaker) { utterances[i].speaker = .sharedAudio }
        remoteSegments = remoteSegments.map { legacy.contains($0.speaker) ? SpeakerSegment(speaker: .sharedAudio, range: $0.range) : $0 }
        speakers.removeAll { legacy.contains($0.id) }
        suggestions.items.removeAll { legacy.contains($0.speaker) }
        outputs.digests?.removeAll { legacy.contains($0.speaker) }
        if sharedAudioRanges == nil { sharedAudioRanges = utterances.filter { $0.speaker == .sharedAudio }.map(\.range) }
    }

    var savedShareTurns: [MeetingSpeakerTurn] {
        (sharedAudioRanges ?? []).map {
            MeetingSpeakerTurn(speakerId: SpeakerID.sharedAudioWireID, name: "", startMs: Int(($0.start * 1000).rounded()),
                               endMs: Int(($0.end * 1000).rounded()), avatar: nil)
        }
    }

    @discardableResult
    mutating func useMeetingSpeakers(_ turns: [MeetingSpeakerTurn]) -> [SpeakerID: Set<SpeakerID>] {
        var clusters: [SpeakerID: Set<SpeakerID>] = [:]
        var assigned: [SpeakerID: MeetingSpeakerTurn] = [:]
        for index in utterances.indices where utterances[index].speaker != .me {
            let line = utterances[index]
            guard let turn = MeetingSpeakerTurn.singleSpeaker(turns, during: line.range, allowGap: !line.isOverlapping) else { continue }
            let id = turn.source
            if case .local = attribution, !line.isOverlapping, line.range.duration > 0, id != .sharedAudio {
                clusters[id, default: []].insert(line.speaker)
            }
            utterances[index].speaker = id
            if assigned[id] == nil || turn.avatar != nil { assigned[id] = turn }
        }
        guard !assigned.isEmpty else { return [:] }
        for turn in turns where turn.avatar != nil && assigned[turn.source] != nil && assigned[turn.source]?.avatar == nil {
            assigned[turn.source] = turn
        }
        let speaking = Set(utterances.map(\.speaker))
        speakers.removeAll { !speaking.contains($0.id) }
        suggestions.items.removeAll { !speaking.contains($0.speaker) }
        for utterance in utterances {
            guard utterance.speaker != .sharedAudio, let turn = assigned.removeValue(forKey: utterance.speaker) else { continue }
            if let index = speakers.firstIndex(where: { $0.id == utterance.speaker }) {
                if let avatar = turn.avatar { speakers[index].meetingPhoto = avatar }
            } else {
                speakers.append(RemoteSpeaker(id: utterance.speaker, label: turn.name, person: nil, embeddings: [], meetingPhoto: turn.avatar))
            }
        }
        remoteSegments = utterances.filter { $0.speaker != .me }.map { SpeakerSegment(speaker: $0.speaker, range: $0.range) }
        return clusters
    }

    // Keep edited text and source links when a corrected boundary (such as a
    // standalone period) joins old lines without splitting any of their words.
    mutating func preserveMbotSources(from previous: Meeting) {
        let wordSpeakers = utterances.flatMap { line in line.words.map { _ in line.speaker } }
        guard !wordSpeakers.isEmpty, utterances.flatMap(\.words) == previous.utterances.flatMap(\.words) else { return }
        var restored = previous.utterances
        var offset = 0
        for i in restored.indices {
            let end = offset + restored[i].words.count
            guard end > offset, wordSpeakers[offset..<end].allSatisfy({ $0 == wordSpeakers[offset] }) else { return }
            restored[i].speaker = wordSpeakers[offset]
            offset = end
        }
        utterances = restored
        guard let cleaned = outputs.cleaned else { return }
        let translated = currentTranslation
        let speakers = Dictionary(restored.map { ($0.id, $0.speaker) }, uniquingKeysWith: { first, _ in first })
        let updated = CleanedTranscript(paragraphs: cleaned.paragraphs.map { paragraph in
            guard let first = paragraph.sources.first, let speaker = speakers[first],
                  paragraph.sources.allSatisfy({ speakers[$0] == speaker }) else { return paragraph }
            return .init(speaker: speaker, text: paragraph.text, sources: paragraph.sources)
        })
        outputs.cleaned = updated
        if let translated {
            translation = .init(target: translated.target, source: updated, paragraphs: translated.paragraphs)
        }
    }

    package var hasMbotSpeakers: Bool {
        speakers.contains { $0.id.rawValue.hasPrefix("mbot-") } || mergedSpeakers.keys.contains { $0.rawValue.hasPrefix("mbot-") }
    }

    // Older imports could link a Meet speaker to the user's Person without
    // merging the speaker. Normalize a display copy without rewriting the file.
    package func displayingMbotOwner(_ owner: PersonID?) -> Meeting {
        guard let owner, hasMbotSpeakers else { return self }
        let linked = speakers.filter { $0.person == owner }
        guard !linked.isEmpty else { return self }
        var copy = self
        copy.mergeIntoOwner(Set(linked.map(\.id)))
        return copy
    }

    mutating func mergeIntoOwner(_ ids: Set<SpeakerID>) {
        guard !ids.isEmpty else { return }
        for id in ids { mergedSpeakers[id] = .me }
        speakers.removeAll { ids.contains($0.id) }
        suggestions.items.removeAll { ids.contains($0.speaker) }
        for i in utterances.indices where ids.contains(utterances[i].speaker) { utterances[i].speaker = .me }
        func remap(_ segment: SpeakerSegment) -> SpeakerSegment {
            ids.contains(segment.speaker) ? .init(speaker: .me, range: segment.range, requiresOverlap: segment.requiresOverlap) : segment
        }
        remoteSegments = remoteSegments.map(remap)
        micSegments = micSegments?.map(remap)
    }
}

extension MeetingProcessingPipeline {
    // A platform participant may span several diarizer clusters, or just part of
    // one. Only compare the participant's own clean speech, never the mixed cluster.
    func matchMeetingVoices(_ meeting: inout Meeting, clusters: [SpeakerID: Set<SpeakerID>], audioURLs: [Track: URL]) async {
        let excluded = (meeting.sharedAudioRanges ?? []) + (meeting.attribution?.overlaps ?? [])
        let people = Set(meeting.speakers.map(\.id))
        let segments = meeting.utterances.flatMap { line -> [Diarization.Segment] in
            guard people.contains(line.speaker), line.speaker != .sharedAudio, !line.isOverlapping else { return [] }
            return VoiceprintMigration.subtracting(excluded, from: [line.range]).map {
                .init(cluster: ClusterID(line.speaker.rawValue), range: $0)
            }
        }
        let track = meeting.separatedTrack ?? .remote
        let audio: URL
        if let url = audioURLs[track] { audio = url }
        else { audio = await library.audioURL(meeting, track: track) }
        let voices = segments.isEmpty ? [:] : (try? await embedder?.embeddings(track: audio, segments: segments)) ?? [:]
        guard !Task.isCancelled else { return }
        var mine = liveOwnerSources.intersection(people)
        for i in meeting.speakers.indices {
            let id = meeting.speakers[i].id
            guard let samples = voices[ClusterID(id.rawValue)], !samples.isEmpty else { continue }
            let vectors = samples.map { $0.heard(on: .call) }
            meeting.speakers[i].embeddings = vectors
            meeting.speakers[i].person = nil
            meeting.suggestions.items.removeAll { $0.speaker == id }
            let match = await voiceprints.matchParticipant(vectors, thresholds: thresholds)
            switch match {
            case .autoName(let person, _):
                if await voiceprints.person(person)?.isUser == true { mine.insert(id) }
                else {
                    mine.remove(id)
                    meeting.speakers[i].person = person
                }
            case .suggest(let person, let score):
                mine.remove(id)
                meeting.suggestions.items.append(.init(speaker: id, source: .voiceprint(person, similarity: score)))
            case .none:
                mine.remove(id)
            }
        }
        if let meetingOwnerName {
            mine = meetOwnerSources(in: meeting, candidates: mine, account: meetingOwnerName, clusters: clusters)
        }
        meeting.mergeIntoOwner(mine)
    }

    // Meet can issue a fresh caption block ID after each speaker change. A name
    // can disambiguate voice matches, but cannot establish ownership on its own.
    private func meetOwnerSources(in meeting: Meeting, candidates: Set<SpeakerID>, account: String,
                                  clusters: [SpeakerID: Set<SpeakerID>]) -> Set<SpeakerID> {
        guard !candidates.isEmpty else { return [] }
        let name = account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let turns = (meetingSpeakers ?? []).filter {
            $0.source != .sharedAudio && !name.isEmpty && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == name
        }
        guard !turns.isEmpty else { return candidates }
        let sources = Set(turns.map(\.source))
        var mine = candidates.intersection(sources)
        guard !mine.isEmpty else { return [] }
        let confirmed = Set(mine.flatMap { clusters[$0] ?? [] })
        guard !confirmed.isEmpty, sources.count > mine.count else { return mine }
        var latest: MeetingSpeakerTurn?
        for turn in turns.sorted(by: { $0.startMs < $1.startMs }) {
            if let latest, latest.source != turn.source, latest.endMs > turn.startMs { return mine }
            if turn.endMs > (latest?.endMs ?? -1) { latest = turn }
        }
        // Only carry a confirmed identity to a short block supported by the
        // same local voice. Keep concurrent namesakes and contrary samples separate.
        for speaker in meeting.speakers where sources.contains(speaker.id) && !mine.contains(speaker.id) {
            guard speaker.person == nil, speaker.embeddings.isEmpty,
                  let ids = clusters[speaker.id], ids.count == 1, ids.isSubset(of: confirmed) else { continue }
            mine.insert(speaker.id)
        }
        return mine
    }
}


extension VoiceprintStore {
    // A bot hears the owner on the remote track too. A competing automatic
    // match is ambiguous; do not attach either identity in that case.
    package func matchParticipant(_ vectors: [Embedding], thresholds: MatchThresholds) -> VoiceprintMatch {
        let other = match(vectors, thresholds: thresholds)
        guard let owner = user(), let score = similarityToUser(vectors), score >= thresholds.user else { return other }
        if case .autoName = other { return .none }
        if case .suggest(_, let similarity) = other, similarity >= score { return .none }
        return .autoName(owner.id, similarity: score)
    }
}
