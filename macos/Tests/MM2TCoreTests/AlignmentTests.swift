import Foundation
import Testing
@testable import MM2TCore

@Suite struct AlignmentTests {
    @Test func missingPlatformTurnsStillMatchTheOwnerOnlyForBotRecordings() async throws {
        let script = Script.diarization
        let world = try await World(diarization: .init(segments: script.segments, overlaps: [], embeddings: script.embeddings))
        try await world.voiceprints.enrollUser(name: "Owner", embeddings: [Embedding([0, 1, 0])])
        var bot = world.pipeline
        bot.meetingSpeakers = []
        let call = try await bot.process(world.record().id)
        #expect(call.utterances.contains { $0.speaker == .me && $0.range.start == 4.5 })
        #expect(call.speakers.contains { $0.person == world.aliceID })
        let normal = try await world.pipeline.process(world.record().id)
        #expect(!normal.utterances.contains { $0.speaker == .me && $0.range.start == 4.5 })
    }

    @Test func platformTurnsMatchLocalProfilesAfterAttributionAndIgnorePresentations() async throws {
        let script = Script.diarization
        let world = try await World(diarization: .init(segments: script.segments, overlaps: [], embeddings: script.embeddings))
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([0, 1, 0])])
        let before = await world.voiceprints.allPersons()
        let source = try await world.record()
        var pipeline = world.pipeline
        pipeline.meetingSpeakers = [
            .init(speakerId: "one", name: "Alias", startMs: 0, endMs: 3900, avatar: Data([1])),
            .init(speakerId: "two", name: "Alias", startMs: 4000, endMs: 8000, avatar: Data([2])),
            .init(speakerId: SpeakerID.sharedAudioWireID, name: "Alias", startMs: 40000, endMs: 44000, avatar: nil)
        ]
        let result = try await pipeline.process(source.id)
        let one = SpeakerID("mbot-one"), two = SpeakerID("mbot-two")
        #expect(result.speaker(one)?.person == world.aliceID)
        #expect(result.speaker(one)?.embeddings.isEmpty == false)
        #expect(result.resolve(two) == .me)
        #expect(result.speaker(two) == nil)
        #expect(result.utterances.contains { $0.speaker == .me && $0.range.start == 4.5 })
        #expect(result.utterances.contains { $0.speaker == .sharedAudio })
        #expect(!world.embedder.calls.get.flatMap { $0 }.contains { $0.contains("screenShare") || $0.contains("@40.") })
        let directory = SpeakerAppearanceDirectory(before)
        #expect(directory.appearance(for: two, in: result).isUser)
        #expect(directory.appearance(for: one, in: result).key == world.aliceID.description)
        #expect(await world.voiceprints.allPersons() == before)
    }

    @Test func platformNameAndPhotoAloneCannotClaimTheAccount() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Oscar", embeddings: [Embedding([0, 1, 0])])
        world.embedder.fails.update { $0 = true }
        var pipeline = world.pipeline
        pipeline.meetingSpeakers = [.init(speakerId: "abc", name: "Oscar", startMs: 0, endMs: 3900, avatar: Data([1]))]
        let result = try await pipeline.process(world.record().id)
        let speaker = try #require(result.speaker(SpeakerID("mbot-abc")))
        #expect(speaker.person == nil && speaker.label == "Oscar")
        #expect(speaker.meetingPhoto == Data([1]))
    }

    private func words(_ prefix: String, count: Int, offset: TimeInterval = 0) -> [TimedWord] {
        (0..<count).map { TimedWord("\(prefix)\($0)", offset + Double($0), offset + Double($0 + 1)) }
    }

    private func remote(_ words: [TimedWord]) -> [Utterance] {
        Alignment.utterances(me: [], remote: words,
                             segments: [.init(speaker: SpeakerID("r1"), range: TimeRange(start: 0, end: 300))],
                             overlaps: [])
    }

    @Test func continuousSpeechClosesTwentySecondUtterancesWithoutLosingWords() {
        let input = words("word", count: 65)
        let result = remote(input)
        #expect(result.map(\.range) == [TimeRange(start: 0, end: 20), TimeRange(start: 20, end: 40),
                                       TimeRange(start: 40, end: 60), TimeRange(start: 60, end: 65)])
        #expect(result.flatMap(\.words) == input)
        #expect(result.map(\.id.rawValue) == ["u1", "u2", "u3", "u4"])
        #expect(result[0].text == input.prefix(20).map(\.text).joined(separator: " "))
    }

    @Test func extendingARecordingKeepsClosedUtteranceIDsAndTextStable() {
        let input = words("word", count: 85)
        let first = remote(Array(input.prefix(45)))
        let second = remote(Array(input.prefix(65)))
        let final = remote(input)
        #expect(Array(first.prefix(2)) == Array(second.prefix(2)))
        #expect(Array(first.prefix(2)) == Array(final.prefix(2)))
        #expect(Array(second.prefix(3)) == Array(final.prefix(3)))
        #expect(first.map(\.id) == Array(final.prefix(first.count)).map(\.id),
                "only the open tail's text and end time may grow")
        #expect(final.flatMap(\.words) == input)
    }

    @Test func exactlyTwentySecondsStaysTogetherAndALongSingleWordIsNeverSplit() {
        let exact = remote(words("word", count: 20))
        #expect(exact.count == 1 && exact[0].range == TimeRange(start: 0, end: 20))
        let input = [TimedWord("before", 0, 1), TimedWord("long-word", 1, 27),
                     TimedWord("after", 27, 28), TimedWord("next", 28, 29)]
        let result = remote(input)
        #expect(result.map(\.text) == ["before", "long-word", "after next"])
        #expect(result.flatMap(\.words) == input)
        #expect(result[1].range.duration == 26)
    }

    @Test func theSameSpeakerOnTwoTracksStillHasSeparateStableUtterances() {
        let mic = words("mic", count: 65, offset: 0.5)
        let call = words("call", count: 65)
        let segment = SpeakerSegment(speaker: .me, range: TimeRange(start: 0, end: 100))
        func align(_ count: Int) -> [Utterance] {
            Alignment.utterances(me: Array(mic.prefix(count)), remote: Array(call.prefix(count)),
                                 segments: [segment], overlaps: [], micSegments: [segment])
        }
        let prefix = align(45)
        let full = align(65)
        #expect(Array(prefix.prefix(4)) == Array(full.prefix(4)))
        #expect(full.count == 8)
        for utterance in full {
            #expect(utterance.range.duration <= 20)
            let fromMic = utterance.words.first!.text.hasPrefix("mic")
            #expect(utterance.words.allSatisfy { $0.text.hasPrefix(fromMic ? "mic" : "call") })
        }
        #expect(full.flatMap(\.words).filter { $0.text.hasPrefix("mic") } == mic)
        #expect(full.flatMap(\.words).filter { $0.text.hasPrefix("call") } == call)
    }

    @Test func anOverlappingPlaybackClusterDoesNotClaimTheUsersMicWord() {
        let playback = SpeakerSegment(speaker: SpeakerID("playback"), range: TimeRange(start: 22.87, end: 36))
        let user = SpeakerSegment(speaker: .me, range: TimeRange(start: 33.78, end: 36.57))
        let mic = [TimedWord("我", 34.14, 34.20)]
        let remote = [TimedWord("word", 34.14, 34.20)]
        for turns in [[playback, user], [user, playback]] {
            let utterances = Alignment.utterances(me: mic, remote: remote, segments: [playback],
                                                  overlaps: [], micSegments: turns)
            #expect(utterances.first { $0.words == mic }?.speaker == .me)
            #expect(utterances.first { $0.words == remote }?.speaker == playback.speaker)
        }
    }

    @Test func pausesAndSpeakerChangesStillCloseShortUtterances() {
        let input = [TimedWord("one", 0, 1), TimedWord("two", 2.5, 3),
                     TimedWord("three", 4.6, 5), TimedWord("four", 5, 6)]
        let result = Alignment.utterances(me: [], remote: input,
                                         segments: [.init(speaker: SpeakerID("r1"), range: TimeRange(start: 0, end: 5)),
                                                    .init(speaker: SpeakerID("r2"), range: TimeRange(start: 5, end: 6))],
                                         overlaps: [])
        #expect(result.map(\.text) == ["one two", "three", "four"])
        #expect(result.map(\.speaker.rawValue) == ["r1", "r1", "r2"])
        #expect(result.flatMap(\.words) == input)
    }
}

extension AlignmentTests {
    @Test func meetShortReplyUsesTheLiveClockToleranceWithoutGuessingBetweenPeople() {
        let reply = TimeRange(start: 227.236, end: 227.796)
        let prior = MeetingSpeakerTurn(speakerId: "one", name: "Guest", startMs: 226322, endMs: 227072, avatar: nil)
        let next = MeetingSpeakerTurn(speakerId: "two", name: "Guest", startMs: 227900, endMs: 229000, avatar: nil)
        #expect(MeetingSpeakerTurn.singleSpeaker([prior], during: reply)?.source == prior.source)
        #expect(MeetingSpeakerTurn.singleSpeaker([next], during: reply)?.source == next.source)
        #expect(MeetingSpeakerTurn.singleSpeaker([prior, next], during: reply) == nil)
        #expect(MeetingSpeakerTurn.singleSpeaker([prior], during: .init(start: 227.423, end: 228)) == nil)
        #expect(MeetingSpeakerTurn.singleSpeaker([next], during: .init(start: 227, end: 227.699)) == nil)
        let share = MeetingSpeakerTurn(speakerId: SpeakerID.sharedAudioWireID, name: "", startMs: 227300, endMs: 227400, avatar: nil)
        #expect(MeetingSpeakerTurn.singleSpeaker([prior, share], during: reply)?.source == .sharedAudio)
    }

    @Test func oneTeamsParticipantKeepsOneIdentityAndPhotoAcrossASRBoundaries() async throws {
        let world = try await World()
        var meeting = try await world.processed()
        // Measured local ASR ranges and Teams activity windows from a single-mic call.
        let words = [TimedWord("A", 0.32, 3.60), TimedWord("B", 4.32, 4.40),
                     TimedWord("C", 5.04, 15.76), TimedWord("D", 15.84, 16.32)]
        let photo = Data([1, 2, 3])
        let turns = [(615, 1365), (3431, 5461), (14695, 18603)].enumerated().map { i, range in
            MeetingSpeakerTurn(speakerId: "one-tile", name: "Test", startMs: range.0, endMs: range.1,
                               avatar: i == 1 ? photo : nil)
        }
        meeting.utterances = words.enumerated().map { i, word in
            Utterance(id: UtteranceID("u"+String(i)), speaker: SpeakerID("r1"), range: word.range,
                      isOverlapping: false, text: word.text, words: [word])
        }
        let original = meeting.utterances
        for _ in 0..<2 {
            meeting.useMeetingSpeakers(turns)
            #expect(meeting.speakers.map(\.id) == [turns[0].source])
            #expect(meeting.speakers.first?.meetingPhoto == photo)
            #expect(meeting.utterances.allSatisfy { $0.speaker == turns[0].source })
            #expect(meeting.utterances.map(\.text) == original.map(\.text))
        }
        let other = MeetingSpeakerTurn(speakerId: "another-tile", name: "Test", startMs: 3431,
                                       endMs: 5461, avatar: photo)
        #expect(MeetingSpeakerTurn.singleSpeaker([turns[0], other], during: words[0].range) == nil)
    }

    @Test func mbotSeparatesLocallyMergedSentencesUsingPlatformTurns() {
        let words = [TimedWord("今天。", 7.84, 12.4), TimedWord("明天。", 12.88, 18.32), TimedWord("星期五。", 18.48, 21.12)]
        let merged = remote(words)
        #expect(merged.count == 1)
        let turns = [(7954, 10923), (13415, 16725), (19133, 22528)].enumerated().map { i, span in
            MeetingSpeakerTurn(speakerId: String(i), name: "來賓", startMs: span.0, endMs: span.1, avatar: Data([1]))
        }
        let split = MeetingSpeakerTurn.split(merged, using: turns)
        #expect(split.flatMap(\.words) == words)
        #expect(split.map(\.text) == words.map(\.text))
        #expect(split.map(\.id.rawValue) == ["u1", "u2", "u3"])
        #expect(split.map { MeetingSpeakerTurn.singleSpeaker(turns, during: $0.range)?.speakerId } == ["0", "1", "2"])
        let ambiguous = turns + [.init(speakerId: "other", name: "來賓", startMs: 8000, endMs: 10000, avatar: nil)]
        for partial in [ambiguous, Array(turns.dropLast())] {
            let lines = MeetingSpeakerTurn.split(merged, using: partial)
            #expect(lines.flatMap(\.words) == words)
            #expect(lines.compactMap { MeetingSpeakerTurn.singleSpeaker(partial, during: $0.range) }.count == 2)
        }
        let spanning = [words[0], TimedWord("明天。星期五。", 12.88, 21.12)]
        let mixed = MeetingSpeakerTurn.split(remote(spanning), using: turns)
        #expect(mixed.flatMap(\.words) == spanning)
        #expect(mixed.map { MeetingSpeakerTurn.singleSpeaker(turns, during: $0.range)?.speakerId } == ["0", nil])
    }
}
