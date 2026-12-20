import Foundation
import Testing
@testable import MM2TCore

@Suite struct MeetIdentityTests {
    private let guest = MeetingSpeakerTurn(speakerId: "guest", name: "Guest", startMs: 4000, endMs: 7500, avatar: Data([1]))
    private let early = MeetingSpeakerTurn(speakerId: "early", name: "Oscar", startMs: 0, endMs: 1500, avatar: Data([2]))
    private let late = MeetingSpeakerTurn(speakerId: "late", name: "oscar", startMs: 39000, endMs: 42000, avatar: Data([3]))

    // Two different Meet participants pass the owner threshold on the mixed audio.
    // The first, short caption from the owner has no usable voiceprint.
    private struct Voices: SpeakerEmbedder {
        let dimensions = 3
        func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
            [ClusterID("mbot-guest"): [Embedding([0, 0.7, -0.714])],
             ClusterID("mbot-late"): [Embedding([0, 1, 0])]]
        }
    }

    @Test func meetKeepsTheGuestAndConnectsShortBlocksOfTheConfirmedOwner() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([0, 1, 0])])
        let original = await world.voiceprints.allPersons()
        var pipeline = MeetingProcessingPipeline(library: world.library, voiceprints: world.voiceprints,
            diarizer: world.diarizer, embedder: Voices(), transcription: world.pipeline.transcription,
            llm: nil, thresholds: thresholds, vocabulary: [])
        pipeline.meetingSpeakers = [early, guest, late]
        pipeline.meetingOwnerName = "OSCAR"
        let result = try await pipeline.process(world.record().id)
        #expect(result.resolve(early.source) == .me)
        #expect(result.resolve(late.source) == .me)
        #expect(result.speaker(guest.source)?.label == guest.name)
        #expect(result.speaker(guest.source)?.meetingPhoto == guest.avatar)
        #expect(result.utterances.first { $0.range.start == 4.5 }?.speaker == guest.source)
        #expect(await world.voiceprints.allPersons() == original)
    }

    @Test func selectingMyProfileForAMeetSpeakerMergesInsteadOfRenaming() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([0, 1, 0])])
        let owner = try #require(await world.voiceprints.user())
        var pipeline = world.pipeline
        pipeline.meetingSpeakers = [early]
        let meeting = try await pipeline.process(world.record().id)
        let before = await world.voiceprints.allPersons()
        _ = try await world.editing.rename(early.source, in: meeting.id, to: .existing(owner.id), learn: false)
        let saved = try await world.library.meeting(meeting.id)
        #expect(saved.resolve(early.source) == .me)
        #expect(!saved.speakers.contains { $0.person == owner.id })
        #expect(saved.utterances.first?.speaker == .me)
        #expect(!saved.remoteSegments.contains { $0.speaker == early.source })
        #expect(saved.outputs.isStale)
        #expect(await world.voiceprints.allPersons() == before)
    }

    @Test func punctuationCannotCreateAnotherSpeakerDuringOverlap() {
        let words = [TimedWord("Hi", 1.96, 2.28), TimedWord("。", 2.28, 2.28)]
        let lines = Alignment.utterances(me: [], remote: words, segments: [.init(speaker: .remote(1),
            range: .init(start: 1, end: 3))], overlaps: [])
        let turns = [MeetingSpeakerTurn(speakerId: "a", name: "A", startMs: 1469, endMs: 2219, avatar: nil),
                     MeetingSpeakerTurn(speakerId: "b", name: "B", startMs: 1810, endMs: 2560, avatar: nil)]
        #expect(MeetingSpeakerTurn.split(lines, using: turns) == lines)
    }

    @Test func liveConfirmationIsLimitedToTheOwnerAndNonconflictingLocalVoice() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([0, 1, 0])])
        world.embedder.fails.update { $0 = true }
        var pipeline = world.pipeline
        pipeline.meetingOwnerName = " Oscar "
        let other = MeetingSpeakerTurn(speakerId: "other", name: early.name, startMs: 4000, endMs: 7500, avatar: early.avatar)
        pipeline.meetingSpeakers = [early, other, late]
        let unconfirmed = try await pipeline.process(world.record().id)
        #expect(unconfirmed.resolve(early.source) == early.source)
        pipeline.liveOwnerSources = [late.source]
        let confirmed = try await pipeline.withLLM(world.llm).process(world.record().id)
        #expect(confirmed.resolve(early.source) == .me)
        #expect(confirmed.resolve(late.source) == .me)
        #expect(confirmed.resolve(other.source) == other.source)
        let concurrent = MeetingSpeakerTurn(speakerId: "another", name: early.name, startMs: 10, endMs: 90, avatar: early.avatar)
        pipeline.meetingSpeakers = [early, late, concurrent]
        let ambiguous = try await pipeline.process(world.record().id)
        #expect(ambiguous.resolve(early.source) == early.source)
    }

    @Test func anOwnerNameWithoutSupportingVoiceCannotPromoteAGuest() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([0, 1, 0])])
        var pipeline = world.pipeline
        pipeline.meetingOwnerName = early.name
        pipeline.meetingSpeakers = [early, guest]
        let meeting = try await pipeline.process(world.record().id)
        #expect(meeting.speaker(early.source)?.person == world.aliceID)
        #expect(meeting.speaker(guest.source)?.meetingPhoto == guest.avatar)
    }

    @Test func regroupingKeepsEditedWordsAndTranslatedParagraphsOnTheirOriginalSources() async throws {
        let world = try await World()
        var previous = try await world.processed()
        let words = [TimedWord("Hi", 1.96, 2.28), TimedWord("。", 2.28, 2.28)]
        previous.utterances = words.enumerated().map { index, word in
            Utterance(id: UtteranceID("old-\(index)"), speaker: early.source, range: word.range,
                      isOverlapping: false, text: index == 0 ? "Hello" : word.text, words: [word])
        }
        let cleaned = CleanedTranscript(paragraphs: [.init(speaker: early.source, text: "Hello.",
                                                            sources: previous.utterances.map(\.id))])
        previous.outputs.cleaned = cleaned
        previous.translation = .init(target: "zh", source: cleaned, paragraphs: [0: "你好。"])
        var updated = previous
        updated.utterances = [.init(id: .init("new"), speaker: .me, range: .init(start: 1.96, end: 2.28),
                                    isOverlapping: false, text: "Hi。", words: words)]
        updated.preserveMbotSources(from: previous)
        #expect(updated.utterances.map(\.id) == previous.utterances.map(\.id))
        #expect(updated.utterances.map(\.text) == ["Hello", "。"])
        #expect(updated.utterances.allSatisfy { $0.speaker == .me })
        #expect(updated.outputs.cleaned?.paragraphs.first?.speaker == .me)
        #expect(updated.currentTranslation?.paragraphs[0] == "你好。")
    }
}
