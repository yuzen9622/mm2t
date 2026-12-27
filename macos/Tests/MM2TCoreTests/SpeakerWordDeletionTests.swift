import Testing
@testable import MM2TCore

@Suite struct SpeakerWordDeletionTests {
    private func track(_ words: [TimedWord]) -> TrackTranscript { .init(source:.local, content:.unlabeled(words)) }

    @Test func backgroundVoiceCanBeDeletedWithoutFirstRestoringIt() async throws {
        let world = try await World()
        var m = try await world.processed()
        let voice = try #require(m.speakers.first)
        let lines = m.utterances.filter { $0.speaker == voice.id }
        m.speakers.removeAll { $0.id == voice.id }
        m.utterances.removeAll { $0.speaker == voice.id }
        m.backgroundSpeakers = [voice]
        m.backgroundUtterances = lines
        try await world.library.save(m)
        let result = try await world.editing.delete(voice.id, in: m.id)
        let removed = Set(lines.flatMap(\.words))
        #expect(result.backgroundSpeakers.isEmpty && result.backgroundUtterances.isEmpty)
        #expect(result.utterances == m.utterances)
        #expect(result.transcription?.me == m.transcription?.me)
        #expect(result.transcription?.remote.words == m.transcription?.remote.words.filter { !removed.contains($0) })
        #expect(try await world.library.meeting(m.id) == result)
    }

    @Test func removesOnlyTheDisplayedMicOccurrenceEvenWhenTurnsOverlap() throws {
        let a = TimedWord("電視", 1, 2), b = TimedWord("我", 1, 2)
        let original = Transcription(me: track([a,b,a]), remote: track([a]))
        let edited = try SpeakerWordDeletion.removing([a], from: original, tracks:[.me])
        #expect(edited.me.words == [b,a])
        #expect(edited.remote == original.remote)
    }

    @Test func crossTrackCollisionWithOneRequestedOccurrenceFailsClosed() {
        let w = TimedWord("好", 2, 2), original = Transcription(me:track([w]),remote:track([w]))
        #expect(throws: SpeakerWordDeletion.Failure.self) { try SpeakerWordDeletion.removing([w], from:original, tracks:[.me,.remote]) }
        #expect(throws: SpeakerWordDeletion.Failure.self) { try SpeakerWordDeletion.removing([TimedWord("未出現",2,2)], from:original, tracks:[.me]) }
    }

    @Test func identicalMicOccurrencesWithDifferentSourceLabelsCannotBeGuessed() {
        let word = TimedWord("好", 1, 1.2)
        let mic = TrackTranscript(source: .local, content: .labeled([
            LabeledWord(word, speaker: ClusterID("first")), LabeledWord(word, speaker: ClusterID("second"))
        ]))
        #expect(throws: SpeakerWordDeletion.Failure.self) {
            try SpeakerWordDeletion.removing([word], from: Transcription(me: mic, remote: track([])), tracks: [.me])
        }
    }

    @Test func preservesProviderLabelsAndRemovesBothWhenBothWereSelected() throws {
        let a=TimedWord("同時",1,1.2), b=TimedWord("下一句",1.2,2)
        let tagged=TrackTranscript(source:.local,content:.labeled([LabeledWord(a,speaker:ClusterID("a")),LabeledWord(b,speaker:ClusterID("b"))]))
        let edited=try SpeakerWordDeletion.removing([a,a],from: .init(me:tagged, remote:track([a])),tracks:[.me,.remote])
        #expect(edited.me.content == .labeled([LabeledWord(b,speaker:ClusterID("b"))]))
        #expect(edited.remote.words.isEmpty)
    }
}
