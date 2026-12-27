import Foundation

/// Rebuilds incompatible voiceprints from their source recordings and replaces learned samples.
/// Each meeting is checkpointed after updating its person's samples so interruption is retryable.
public struct VoiceprintMigration: Sendable {
    public struct Outcome: Equatable, Sendable {
        public var meetings = 0
        public var unreadable = 0
        /// Old vectors no meeting rebuilt, now gone from the voiceprints.
        public var dropped = 0
        /// Calls the user's own voice was rebuilt from; 0 leaves them to enroll again.
        public var userCalls = 0
    }

    /// Calls the user's voice is rebuilt from, newest first: as many as an enrollment plus a couple
    /// of claimed meetings would have held, without reading every call they ever had.
    static let userCalls = 3

    let library: MeetingLibrary
    let voiceprints: VoiceprintStore
    let embedder: any SpeakerEmbedder

    public init(library: MeetingLibrary, voiceprints: VoiceprintStore, embedder: any SpeakerEmbedder) {
        self.library = library
        self.voiceprints = voiceprints
        self.embedder = embedder
    }

    /// `progress` receives meetings rebuilt and meetings to rebuild, first with none done.
    public func run(progress: @Sendable (_ done: Int, _ total: Int) async -> Void = { _, _ in }) async throws -> Outcome {
        var outcome = Outcome()
        let meetings = try await library.list()
        let outdated = meetings.filter { holdsOldVectors($0) }
        await progress(0, outdated.count)
        for stale in outdated {
            try Task.checkCancellation()
            // Only a recording that is gone counts as unreadable; any other failure, such as the
            // model not loading, stops the run so the next launch tries again with nothing lost.
            let (heard, missingAudio) = try await voices(in: stale)
            if missingAudio { outcome.unreadable += 1 }
            try Task.checkCancellation()
            var meeting = try await library.meetingForVoiceprintUpdate(stale)
            for group in [\Meeting.speakers, \Meeting.backgroundSpeakers] {
                for index in meeting[keyPath: group].indices {
                    var speaker = meeting[keyPath: group][index]
                    let old = (speaker.embeddings + (speaker.briefEmbeddings ?? [])).filter(isOld)
                    guard !old.isEmpty else { continue }
                    let voice = heard[speaker.id] ?? Voice(kept: [], brief: nil)
                    try await voiceprints.replace(old, with: voice.learnable)
                    speaker.embeddings = Self.replacingOld(in: speaker.embeddings, with: voice.kept, old: old)
                    let brief = Self.replacingOld(in: speaker.briefEmbeddings ?? [], with: voice.brief ?? [], old: old)
                    speaker.briefEmbeddings = brief.isEmpty ? nil : brief
                    meeting[keyPath: group][index] = speaker
                }
            }
            try await library.saveMigratedVoices(meeting, replacing: stale)
            outcome.meetings += 1
            await progress(outcome.meetings, outdated.count)
        }
        if let user = await voiceprints.user(), user.embeddings.contains(where: isOld) {
            let rebuilt = try await userVoice(from: meetings)
            try await voiceprints.addUserEmbeddings(rebuilt)
            outcome.userCalls = rebuilt.count
        }
        try Task.checkCancellation()
        outcome.dropped = try await voiceprints.dropVectors(otherThan: embedder.dimensions, modelID: embedder.modelID)
        return outcome
    }

    /// One vector per recent call where the mic was the user's alone and they spoke enough: their
    /// words, less any moment the call itself was talking, which the mic may have picked up.
    private func userVoice(from meetings: [Meeting]) async throws -> [Embedding] {
        let me = ClusterID("me")
        var vectors: [Embedding] = []
        for meeting in meetings where meeting.separatedTrack == nil
            && meeting.transcription != nil {
            guard vectors.count < Self.userCalls else { break }
            let mic = await library.audioURL(meeting, track: .me)
            guard FileManager.default.fileExists(atPath: mic.path) else { continue }
            let spoken = meeting.utterances.filter { meeting.resolve($0.speaker) == .me }.map(\.range)
            // When the microphone separated several people, use only spans attributed to the user.
            let others = (meeting.micSegments ?? []).filter { meeting.resolve($0.speaker) != .me }
            let clean = Self.subtracting((meeting.remoteSegments + others).map(\.range), from: spoken)
            guard !clean.isEmpty else { continue }
            let heard = try await embedder.voiceprints(
                track: mic, segments: clean.map { Diarization.Segment(cluster: me, range: $0) }, includingBrief: false)
            vectors += (heard.kept[me] ?? []).map { $0.heard(on: .room) }
        }
        return vectors
    }

    static func subtracting(_ holes: [TimeRange], from ranges: [TimeRange]) -> [TimeRange] {
        let holes = holes.sorted { $0.start < $1.start }
        return ranges.flatMap { range -> [TimeRange] in
            var pieces: [TimeRange] = []
            var start = range.start
            for hole in holes where hole.end > start && hole.start < range.end {
                if hole.start > start { pieces.append(TimeRange(start: start, end: hole.start)) }
                start = max(start, hole.end)
            }
            if start < range.end { pieces.append(TimeRange(start: start, end: range.end)) }
            return pieces
        }
    }

    /// Whether anything still holds a vector of an earlier model.
    public func isNeeded() async throws -> Bool {
        if await voiceprints.hasVectors(otherThan: embedder.dimensions, modelID: embedder.modelID) { return true }
        return try await library.list().contains { holdsOldVectors($0) }
    }

    private struct Voice {
        let kept: [Embedding]
        let brief: [Embedding]?
        var learnable: [Embedding] { kept.isEmpty ? brief ?? [] : kept }
    }

    fileprivate enum MigrationError: Error { case meetingChanged }

    private func isOld(_ vector: Embedding) -> Bool {
        !vector.belongs(to: embedder.modelID, dimensions: embedder.dimensions)
    }

    private func holdsOldVectors(_ meeting: Meeting) -> Bool {
        (meeting.speakers + meeting.backgroundSpeakers).contains {
            ($0.embeddings + ($0.briefEmbeddings ?? [])).contains(where: isOld)
        }
    }

    private static func replacingOld(in vectors: [Embedding], with rebuilt: [Embedding], old: [Embedding]) -> [Embedding] {
        let current = vectors.filter { !old.contains($0) }
        return current + rebuilt.filter { !current.contains($0) }
    }

    /// Every speaker's voice, from the track and segments that separated them: the remote track
    /// on a call, the mic for a room recording and for anyone the mic heard beside the user.
    private func voices(in meeting: Meeting) async throws -> ([SpeakerID: Voice], missingAudio: Bool) {
        var sources: [(track: Track, segments: [SpeakerSegment], channel: VoiceChannel)] =
            [(meeting.separatedTrack ?? .remote, meeting.remoteSegments, meeting.separatedTrack == .me ? .room : .call)]
        if let mic = meeting.micSegments { sources.append((.me, mic, .room)) }
        var voices: [SpeakerID: Voice] = [:]
        var missingAudio = false
        for source in sources where !source.segments.isEmpty {
            let track = await library.audioURL(meeting, track: source.track)
            guard FileManager.default.fileExists(atPath: track.path) else {
                missingAudio = true
                continue
            }
            let segments = source.segments.map {
                Diarization.Segment(cluster: ClusterID($0.speaker.rawValue), range: $0.range)
            }
            let heard = try await embedder.voiceprints(
                track: track, segments: segments, includingBrief: true)
            // A speaker merged with someone the mic heard has speech on both tracks and keeps both voices.
            for speaker in meeting.speakers + meeting.backgroundSpeakers {
                let cluster = ClusterID(speaker.id.rawValue)
                guard heard.kept[cluster] != nil || heard.brief[cluster] != nil else { continue }
                let earlier = voices[speaker.id]
                let brief = (earlier?.brief ?? []) + (heard.brief[cluster] ?? []).map { $0.heard(on: source.channel) }
                voices[speaker.id] = Voice(
                    kept: (earlier?.kept ?? []) + (heard.kept[cluster] ?? []).map { $0.heard(on: source.channel) },
                    brief: brief.isEmpty ? nil : brief)
            }
        }
        return (voices, missingAudio)
    }
}

extension MeetingLibrary {
    fileprivate func meetingForVoiceprintUpdate(_ source: Meeting) throws -> Meeting {
        let current = try meeting(source.id)
        guard current.audio == source.audio, current.separatedTrack == source.separatedTrack,
              current.remoteSegments == source.remoteSegments, current.micSegments == source.micSegments,
              current.speakers == source.speakers, current.backgroundSpeakers == source.backgroundSpeakers
        else { throw VoiceprintMigration.MigrationError.meetingChanged }
        return current
    }

    fileprivate func saveMigratedVoices(_ updated: Meeting, replacing original: Meeting) throws {
        var current = try meetingForVoiceprintUpdate(original)
        current.speakers = updated.speakers
        current.backgroundSpeakers = updated.backgroundSpeakers
        try save(current)
    }
}
