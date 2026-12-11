import AVFoundation
import Foundation
import Testing
@testable import MM2TCore

@Suite struct SpeakerGateTests {
    private let a = ClusterID("near"), b = ClusterID("neighbour"), tv = ClusterID("tv")

    @Test func backgroundPlaybackStartsInsideTheLongestUncontestedTurn() async throws {
        let world = try await World()
        var meeting = try await world.record()
        let candidate = SpeakerID.remote(3)
        meeting.remoteSegments = [
            SpeakerSegment(speaker: candidate, range: TimeRange(start: 20, end: 25)),
            SpeakerSegment(speaker: candidate, range: TimeRange(start: 51, end: 56)),
            SpeakerSegment(speaker: .remote(1), range: TimeRange(start: 19, end: 23))
        ]
        meeting.micSegments = [SpeakerSegment(speaker: .me, range: TimeRange(start: 50, end: 52))]
        #expect(meeting.backgroundPlaybackStart(for: candidate) == 52)
        meeting.micSegments = [SpeakerSegment(speaker: .me, range: TimeRange(start: 0, end: 60))]
        #expect([20.0, 51.0].contains(meeting.backgroundPlaybackStart(for: candidate) ?? -1))
        #expect(meeting.backgroundPlaybackStart(for: .remote(4)) == nil)
    }

    @Test func callMicKeepsClosePeopleAndCutsDistantTurnsEvenInsideTheirCluster() throws {
        let heard = Diarization(segments: [turn(a, 0, 4), turn(b, 4, 8), turn(tv, 8, 12), turn(a, 12, 16)],
                                overlaps: [], embeddings: [:])
        let energy = try #require(syntheticEnergy([0.2, 0.1, 0.001, 0.001]))
        #expect(SpeakerGate().destinations(for: heard, mode: .callMic, energy: energy) ==
                [.foreground(a), .foreground(b), .background(tv), .background(a)])
    }

    @Test func callMicRejectsAClusterWithTooLittleSpeechAfterQuietTurnsAreRemoved() throws {
        let heard = Diarization(segments: [turn(a, 0, 4), turn(b, 4, 4.2), turn(b, 8, 12)],
                                overlaps: [], embeddings: [:])
        let energy = try #require(syntheticEnergy([0.2, 0.2, 0.001]))
        #expect(SpeakerGate().destinations(for: heard, mode: .callMic, energy: energy) ==
                [.foreground(a), .background(b), .background(b)])
    }

    @Test func callMergesOnlyASimilarShortVoiceAndDoesNotUseLoudness() throws {
        let fragment = ClusterID("fragment")
        let heard = Diarization(segments: [turn(a, 0, 4), turn(b, 4, 8), turn(tv, 8, 8.2), turn(fragment, 9, 9.2)],
                                overlaps: [], embeddings: [a: [Embedding([1, 0])], b: [Embedding([0, 1])]],
                                briefEmbeddings: [fragment: [Embedding([0.8, 0.1])], tv: [Embedding([-1, -1])]])
        let energy = try #require(syntheticEnergy([0.2, 0.001, 0.001]))
        #expect(SpeakerGate().destinations(for: heard, mode: .call, energy: energy) ==
                [.foreground(a), .foreground(b), .background(tv), .foreground(a)])
    }

    @Test func roomKeepsALongQuietSpeakerAndProtectsTheEnrolledUser() throws {
        let distant = ClusterID("distant")
        let heard = Diarization(segments: [turn(a, 0, 8), turn(b, 8, 8.2), turn(tv, 12, 16), turn(distant, 16, 32)],
                                overlaps: [], embeddings: [:])
        let energy = try #require(syntheticEnergy([0.2, 0.2, 0.001, 0.001] + Array(repeating: 0.001, count: 4)))
        #expect(SpeakerGate().destinations(for: heard, mode: .room, energy: energy, protecting: b) ==
                [.foreground(a), .foreground(b), .background(tv), .foreground(distant)])
    }

    @Test func micWithoutDetectedTurnsKeepsARealPhraseAndSetsUnconfirmedBlipAside() async throws {
        let world = try await World()
        let record = try await world.record()
        let near = TimedWord("我補充一下", 6, 6.8)
        let unsupported = TimedWord("不存在的長句", 9, 9.12)
        let compressed = TimedWord("我還有問題", 2.18, 2.26)
        let pair = transcript(mic: [compressed, near, unsupported], remote: [TimedWord("遠端發言", 4, 4.6)])
        var original = [Float](repeating: 0, count: 220)
        var processed = original
        var playback = original
        for i in 32..<45 {
            original[i] = 0.0012
            processed[i] = 0.001
            playback[i] = 0.01
        }
        for i in 80..<92 {
            original[i] = 0.2
            processed[i] = 0.01
            playback[i] = 0.1
        }
        for i in 120..<136 {
            original[i] = 0.1
            processed[i] = 0.1
        }
        let echo = EchoProfile(frameDuration: 0.05, before: original, after: processed, remote: playback)
        let mic = Diarization(segments: [], overlaps: [], embeddings: [:])
        let far = Diarization(segments: [turn(a, 3, 5.8)], overlaps: [], embeddings: [:])
        let draft = await world.pipeline.recordingDraft(transcription: pair, diarizations: [.me: mic, .remote: far],
            echo: echo, metadata: record.metadata, highlights: [])
        #expect(draft.utterances.contains { $0.text == "我還有問題" && $0.speaker == .me })
        #expect(draft.utterances.contains { $0.text == "我補充一下" && $0.speaker == .me })
        #expect(draft.backgroundUtterances.map(\.text) == ["不存在的長句"])
    }

    @Test func shortCallMicTurnsKeepTheOriginalSpeakerGate() async throws {
        let world = try await World()
        let record = try await world.record()
        let mic = Diarization(segments: [turn(a, 4, 5.8)], overlaps: [], embeddings: [:])
        let far = Diarization(segments: [turn(b, 3, 6)], overlaps: [], embeddings: [:])
        let original = [Float](repeating: 0.01, count: 200)
        var cleaned = original
        for i in 60..<80 { cleaned[i] = 0.0001 }
        let echo = EchoProfile(frameDuration: 0.05, before: original, after: cleaned, remote: original)
        let played = TimedWord("我們開四家新店", 5.81, 5.89)
        let noise = TimedWord("嗯", 8.3, 8.35)
        for text in ["年輕人比較多", "我們開四家新店"] {
            let pair = transcript(mic: [TimedWord(text, 5.6, 5.68), noise], remote: [played])
            let draft = await world.pipeline.recordingDraft(transcription: pair, diarizations: [.me: mic, .remote: far],
                echo: echo, metadata: record.metadata, highlights: [], micEnergy: syntheticEnergy([0.1, 0.1, 0.1]))
            #expect(!draft.utterances.contains { $0.speaker == .me && $0.text == text })
            #expect(!draft.utterances.contains { $0.text.contains("嗯") })
        }
    }

    @Test func roomKeepsAQuietParticipantWhoseOnlyWordHasItsOwnTurn() async throws {
        let heard = Diarization(segments: [turn(a, 0, 4), turn(b, 5, 5.6), turn(tv, 1, 1.7)],
                                overlaps: [.init(start: 1, end: 1.7)], embeddings: [:])
        let world = try await World(diarization: heard)
        let record = try await world.record()
        let micURL = await world.library.audioURL(record, track: .me)
        try writeMic([0.2, 0.002], to: micURL)
        let words = transcript(mic: [TimedWord("開會", 2, 3), TimedWord("同意", 5.1, 5.5)], remote: [])
        _ = try await world.library.attach(words, to: record.id)
        let meeting = try await world.pipeline.process(record.id)
        #expect(meeting.utterances.contains { $0.text == "同意" })
        #expect(meeting.backgroundUtterances.allSatisfy { $0.text != "同意" })
        let supported = SpeakerGate.independentRoomVoices(segments: heard.segments,
            words: [TimedWord("一起", 1.1, 1.4), TimedWord("同意", 5.1, 5.5)])
        #expect(supported == [b])
    }

    @Test func singleRoomVoiceKeepsAFullQuietTurnSupportedByTheTranscript() async throws {
        let sentence = TimedWord("大多都是年輕人比較多一些。", 4.96, 5.04)
        let full = [turn(a, 3.03, 5.04)]
        #expect(SpeakerGate.independentRoomVoices(segments: full, words: [sentence]) == [a])
        #expect(SpeakerGate.independentRoomVoices(segments: [turn(a, 4.8, 5.04)], words: [sentence]).isEmpty)
        #expect(SpeakerGate.independentRoomVoices(segments: full, words: [TimedWord("嗯", 6, 6.2)]).isEmpty)
        let atEnd = TimedWord(sentence.text, 5.04, 5.04)
        #expect(SpeakerGate.independentRoomVoices(segments: full, words: [atEnd]) == [a])
        #expect(SpeakerGate.independentRoomVoices(segments: full + [turn(b, 5.04, 6)], words: [atEnd]).isEmpty)
        #expect(SpeakerGate.independentRoomVoices(segments: full, words: [TimedWord("嗯", 5.04, 5.04)]).isEmpty)
        let world = try await World()
        let record = try await world.record()
        let heard = Diarization(segments: full, overlaps: [], embeddings: [:])
        let draft = await world.pipeline.recordingDraft(transcription: transcript(mic: [sentence], remote: []),
            diarizations: [.me: heard], echo: nil, metadata: record.metadata, highlights: [],
            micEnergy: syntheticEnergy([0, 0.006]))
        #expect(draft.utterances.map(\.text) == [sentence.text])
        #expect(draft.backgroundUtterances.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_SOLO_ROOM_MEETING"] != nil))
    func replaysSavedSoloUtteranceWithItsMeasuredMicEnergy() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MM2T_SOLO_ROOM_MEETING"])
        let folder = URL(fileURLWithPath: path)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let source = try decoder.decode(Meeting.self, from: Data(contentsOf: folder.appending(path: "meeting.json")))
        let words = try #require(source.transcription)
        let energy = try SpeechEnergy(reading: folder.appending(path: "mic.wav"))
        let turns = source.remoteSegments.map { Diarization.Segment(cluster: ClusterID($0.speaker.rawValue), range: $0.range) }
        let heard = Diarization(segments: turns, overlaps: [], embeddings: [:])
        let world = try await World()
        let draft = await world.pipeline.recordingDraft(transcription: words, diarizations: [.me: heard], echo: nil,
            metadata: source.metadata, highlights: [], micEnergy: energy)
        #expect(draft.utterances.map(\.text) == ["大多都是年輕人比較多一些。"])
        #expect(draft.backgroundUtterances.isEmpty)
    }

    @Test func dualThresholdKeepsSoftTurnsOnlyForEstablishedVoices() throws {
        let heard = Diarization(segments: [turn(a, 0, 4), turn(a, 4, 8), turn(tv, 8, 12), turn(a, 12, 16)],
                                overlaps: [], embeddings: [:])
        let energy = try #require(syntheticEnergy([0.2, 0.05, 0.05, 0.006]))
        let evidence = SpeakerGate.Evidence(for: heard, energy: energy, measuringMicGroups: true)
        let limits = SpeakerGate.CallMicThresholds(createDrop: 8, keepDrop: 18)
        let route = SpeakerGate().callMicDestinations(for: evidence, thresholds: limits, userEmbeddings: [], matchThresholds: thresholds, allowUnanchoredDual: true)
        // Give the established voice a majority of near-level frames, not just one loud spike.
        let established = Diarization(segments: [turn(a, 0, 4), turn(a, 4, 5), turn(tv, 8, 12), turn(a, 12, 13)],
                                      overlaps: [], embeddings: [:])
        let establishedEvidence = SpeakerGate.Evidence(for: established, energy: energy, measuringMicGroups: true)
        #expect(route == [.background(a), .background(a), .background(tv), .background(a)])
        #expect(SpeakerGate().callMicDestinations(for: establishedEvidence, thresholds: limits,
            userEmbeddings: [], matchThresholds: thresholds, allowUnanchoredDual: true) == [.foreground(a), .foreground(a), .background(tv), .background(a)])
    }

    @Test func unlimitedKeepPreservesSoftTurnsButDoesNotCreateSubsecondVoices() throws {
        let heard = Diarization(segments: [turn(a, 0, 4), turn(a, 4, 8), turn(tv, 8, 8.5)], overlaps: [], embeddings: [:])
        let energy = try #require(syntheticEnergy([0.2, 0.003, 0.2]))
        let evidence = SpeakerGate.Evidence(for: heard, energy: energy, measuringMicGroups: true)
        let limits = SpeakerGate.CallMicThresholds(createDrop: 14, keepDrop: .infinity)
        #expect(SpeakerGate().callMicDestinations(for: evidence, thresholds: limits,
            userEmbeddings: [], matchThresholds: thresholds, allowUnanchoredDual: true) == [.foreground(a), .foreground(a), .background(tv)])
        let noEnergy = SpeakerGate.Evidence(for: heard, energy: nil, measuringMicGroups: true)
        #expect(SpeakerGate().callMicDestinations(for: noEnergy, thresholds: limits,
            userEmbeddings: [], matchThresholds: thresholds, allowUnanchoredDual: true) == [.foreground(a), .foreground(a), .background(tv)])
    }

    @Test func dualThresholdAnchorsAtBestEnrolledVoiceAndProtectsConfirmedMe() throws {
        let match = MatchThresholds(autoName: 0.7, suggest: 0.60, user: 0.62)
        let person = Embedding([1, 0, 0])
        let near = Embedding([0.61, 0.7924, 0])
        let worse = Embedding([0.60, 0, 0.80])
        let turns = [turn(a, 0, 4), turn(b, 4, 8), turn(tv, 8, 12)]
        let energy = try #require(syntheticEnergy([0.05, 0.2, 0.035]))
        let gate = SpeakerGate()
        let limits = SpeakerGate.CallMicThresholds(createDrop: 6, keepDrop: 14)
        func decisions(_ embeddings: [ClusterID: [Embedding]], enrolled: [Embedding], experimental: Bool = false) -> [SpeakerGate.Destination] {
            let heard = Diarization(segments: turns, overlaps: [], embeddings: embeddings)
            let evidence = SpeakerGate.Evidence(for: heard, energy: energy, measuringMicGroups: true)
            return gate.callMicDestinations(for: evidence, thresholds: limits, userEmbeddings: enrolled, matchThresholds: match, allowUnanchoredDual: experimental)
        }
        #expect(decisions([a: [near], b: [worse]], enrolled: [person]) == [.foreground(a), .foreground(b), .foreground(tv)])
        let fallback: [SpeakerGate.Destination] = [.background(a), .foreground(b), .background(tv)]
        #expect(decisions([a: [near], b: [worse]], enrolled: [], experimental: true) == fallback)
        #expect(decisions([a: [Embedding([0, 1, 0])]], enrolled: [person]) == [.foreground(a), .foreground(b), .foreground(tv)])
        let short = Diarization(segments: [turn(a, 0, 0.5), turn(a, 4, 4.5), turn(b, 4.5, 8)],
                                overlaps: [], embeddings: [a: [person]])
        let quiet = try #require(syntheticEnergy([0.0001, 0.2]))
        let evidence = SpeakerGate.Evidence(for: short, energy: quiet, measuringMicGroups: true)
        #expect(gate.callMicDestinations(for: evidence, thresholds: limits,
            userEmbeddings: [person], matchThresholds: match) == [.foreground(a), .foreground(a), .foreground(b)])
    }

    @Test func offlineBackgroundNeverMatchesNamesOrEntersTheGeneratedTranscript() async throws {
        let heard = Diarization(segments: [turn(tv, 0.1, 0.3), turn(a, 4, 8), turn(b, 8, 12)], overlaps: [],
                                embeddings: [a: [Embedding([1, 0, 0])], b: [Embedding([0, 1, 0])], tv: [Embedding(bob)]])
        let world = try await World(diarization: heard)
        let record = try await world.record()
        _ = try await world.library.attach(transcript(remote: [TimedWord("TV", 0.11, 0.23), TimedWord("First", 6, 7),
                                                                TimedWord("Second", 9, 10)]), to: record.id)
        let meeting = try await world.pipeline.process(record.id)
        #expect(meeting.utterances.map(\.text) == ["First", "Second"])
        #expect(meeting.backgroundUtterances.map(\.text) == ["TV"])
        #expect(meeting.backgroundSpeakers.map(\.id) == [.remote(1)])
        #expect(meeting.backgroundSpeakers.map(\.label) == ["C"])
        #expect(meeting.backgroundSpeakers.first?.person == nil)
        #expect(!meeting.suggestions.items.contains { $0.speaker == .remote(1) })
        #expect(meeting.speakers.map(\.label) == ["A", "B"])
        #expect(world.llm.summaryRequests.get.first?.transcript.utterances.map(\.text) == ["First", "Second"])
        #expect(try await world.library.meeting(meeting.id).backgroundUtterances == meeting.backgroundUtterances)
    }

    @Test(arguments: [Track.me, .remote])
    func aRecordingWithOnlyAShortUnidentifiedVoiceStaysRestorable(_ track: Track) async throws {
        let heard = Diarization(segments: [turn(a, 0, 0.6)], overlaps: [], embeddings: [:])
        let world = try await World(diarization: heard)
        let record = try await world.record()
        let line = TimedWord("Checking", 0.1, 0.5)
        let words = transcript(mic: track == .me ? [line] : [], remote: track == .remote ? [line] : [])
        _ = try await world.library.attach(words, to: record.id)
        let meeting = try await world.pipeline.process(record.id)
        #expect(meeting.utterances.isEmpty)
        #expect(meeting.backgroundUtterances.map(\.text) == ["Checking"])
        #expect(world.llm.summaryRequests.get.isEmpty)
        let speaker = try #require(meeting.backgroundSpeakers.first)
        let restored = try await world.editing.restoreBackground(speaker.id, in: record.id)
        #expect(restored.utterances.map(\.text) == ["Checking"])
        #expect(restored.backgroundSpeakers.isEmpty)
    }

    @Test(arguments: [true, false])
    func calibratedMicPolicyUsesDualGateOnlyWithEnrollment(_ enrolled: Bool) async throws {
        let world = try await World()
        if enrolled { try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])]) }
        let mic = Diarization(segments: [turn(tv, 0, 4), turn(a, 4, 8), turn(b, 8, 12), turn(a, 12.25, 13.25),
                                         turn(b, 16.4, 17.4), turn(b, 20.4, 21.4)],
                              overlaps: [], embeddings: [a: [Embedding([1, 0, 0])], b: [Embedding([0, 1, 0])]])
        world.diarizer.micOnCall.update { $0 = mic }
        let words = transcript(mic: [TimedWord("TV", 1, 2), TimedWord("Near", 5, 6), TimedWord("Beside", 9, 10),
                                     TimedWord("Soft", 12.4, 13), TimedWord("Aside", 16.5, 17.2),
                                     TimedWord("Faint", 20.5, 21.2)], remote: [TimedWord("Call", 25, 26)])
        let record = try await world.record()
        let micURL = await world.library.audioURL(record, track: .me)
        let amplitudes: [Float] = [0.05, 0.2, 0.1, 0.01, 0.05, 0.03]
        try writeMic(amplitudes, to: micURL)
        let disk = try SpeechEnergy(reading: micURL, through: 21.4)
        let soft = try #require(disk.level(in: TimeRange(start: 12.25, end: 13.25)))
        #expect(soft.db < -35)
        _ = try await world.library.attach(words, to: record.id)
        let processed = try await world.pipeline.process(record.id)
        let live = try await world.record()
        let energy = try #require(syntheticEnergy(amplitudes))
        let remote = Diarization(segments: [turn(b, 24, 28)], overlaps: [], embeddings: [:])
        let tracks: [Track: Diarization] = [.me: mic, .remote: remote]
        let draft = await world.pipeline.recordingDraft(transcription: words, diarizations: tracks, echo: nil,
            metadata: live.metadata, highlights: [], micEnergy: energy)
        try await world.pipeline.attachRecording(words, diarizations: tracks, echo: nil, to: live.id, micEnergy: energy)
        for (path, meeting) in [("offline", processed), ("draft", draft), ("final", try await world.library.meeting(live.id))] {
            #expect(meeting.utterances.map(\.text) == (enrolled ? ["Near", "Beside", "Soft", "Aside", "Call"] : ["TV", "Near", "Beside", "Aside", "Faint", "Call"]), "\(path)")
            #expect(meeting.backgroundUtterances.map(\.text) == (enrolled ? ["TV", "Faint"] : ["Soft"]), "\(path)")
            #expect((meeting.utterances.first { $0.text == "Near" }?.speaker == .me) == enrolled)
            if enrolled { #expect(meeting.utterances.first { $0.text == "Soft" }?.speaker == .me) }
        }
    }

    @Test func offlineCallMicReadsTheTrackAndKeepsALoudNeighbour() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])])
        world.diarizer.micOnCall.update {
            $0 = Diarization(segments: [turn(tv, 0, 4), turn(a, 4, 8), turn(b, 8, 12)], overlaps: [],
                             embeddings: [a: [Embedding([1, 0, 0])], b: [Embedding([0, 1, 0])]])
        }
        let record = try await world.record()
        let url = await world.library.audioURL(record, track: .me)
        try writeMic([0.001, 0.2, 0.1], to: url)
        _ = try await world.library.attach(transcript(mic: [TimedWord("TV", 1, 2), TimedWord("Near", 5, 6),
                                                            TimedWord("Beside", 9, 10)],
                                                      remote: [TimedWord("Call", 13, 14)]), to: record.id)
        let meeting = try await world.pipeline.process(record.id)
        #expect(meeting.backgroundUtterances.map(\.text) == ["TV"])
        #expect(meeting.utterances.first?.speaker == .me)
        #expect(meeting.utterances.first(where: { $0.text == "Beside" })?.speaker != .me)
    }

    @Test func recordedDraftAndFinalAttachmentGateTheMicBeforeVoiceprintAssignment() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])])
        let mic = Diarization(segments: [turn(tv, 0, 4), turn(a, 4, 8), turn(b, 8, 12)], overlaps: [],
                             embeddings: [a: [Embedding([1, 0, 0])], b: [Embedding([0, 1, 0])], tv: [Embedding(bob)]])
        let remote = Diarization(segments: [turn(a, 12, 16)], overlaps: [], embeddings: [:])
        let recorded: [Track: Diarization] = [.me: mic, .remote: remote]
        let words = transcript(mic: [TimedWord("TV", 1, 2), TimedWord("Near", 5, 6), TimedWord("Beside", 9, 10)],
                               remote: [TimedWord("Call", 13, 14)])
        let energy = try #require(syntheticEnergy([0.001, 0.2, 0.1]))
        let record = try await world.record()
        let draft = await world.pipeline.recordingDraft(transcription: words, diarizations: recorded, echo: nil,
                                                        metadata: record.metadata, highlights: [], micEnergy: energy)
        try await world.pipeline.attachRecording(words, diarizations: recorded, echo: nil, to: record.id, micEnergy: energy)
        let final = try await world.library.meeting(record.id)
        for meeting in [draft, final] {
            #expect(meeting.utterances.map(\.text) == ["Near", "Beside", "Call"])
            #expect(meeting.utterances.first?.speaker == .me)
            let neighbour = try #require(meeting.utterances.first { $0.text == "Beside" })
            #expect(neighbour.speaker != .me)
            #expect(meeting.backgroundUtterances.map(\.text) == ["TV"])
            #expect(meeting.backgroundSpeakers.count == 1)
        }
    }

    @Test func restoreAndDeletePersistAndDeletionForgetsOnlyThisMeetingsVectors() async throws {
        let world = try await World()
        var meeting = try await world.processed()
        let first = try #require(meeting.speakers.first)
        let lines = meeting.utterances.filter { $0.speaker == first.id }
        meeting.backgroundSpeakers = [first]
        meeting.backgroundUtterances = lines
        meeting.speakers.removeAll { $0.id == first.id }
        meeting.utterances.removeAll { $0.speaker == first.id }
        try await world.library.save(meeting)
        let restored = try await world.editing.restoreBackground(first.id, in: meeting.id)
        #expect(restored.backgroundSpeakers.isEmpty && restored.backgroundUtterances.isEmpty)
        #expect(restored.utterances.filter { $0.speaker == first.id } == lines)
        #expect(restored.utterances.map(\.range.start) == restored.utterances.map(\.range.start).sorted())
        #expect(restored.speakers.map(\.label) == ["A", "B", "C"])
        #expect(restored.outputs.isStale && restored.suggestions.isStale)
        try await world.editing.learnVoice(of: first.id, in: meeting.id)
        #expect(await world.voiceprints.person(world.aliceID)?.embeddings.count == 2)
        let deleted = try await world.editing.delete(first.id, in: meeting.id)
        #expect(deleted.utterances.allSatisfy { $0.speaker != first.id })
        #expect(deleted.remoteSegments.allSatisfy { $0.speaker != first.id })
        #expect(deleted.suggestions.items.allSatisfy { $0.speaker != first.id })
        #expect(deleted.outputs.isStale)
        #expect(deleted.speakers.map(\.label) == ["A", "B"])
        #expect(await world.voiceprints.person(world.aliceID)?.embeddings == [Embedding(alice)])
        #expect(try await world.library.meeting(meeting.id) == deleted)
        let rebuilt = try await world.pipeline.reseparateSpeakers(meeting.id)
        #expect(rebuilt.speakers.count == 2)
        #expect(rebuilt.utterances.allSatisfy { !$0.text.contains("Ship") && !$0.text.contains("Hi") })
        await #expect(throws: SpeakerEditError.cannotEditMe) {
            try await world.editing.delete(.me, in: meeting.id)
        }
        let pending = try await world.record()
        await #expect(throws: SpeakerEditError.meetingIsProcessing) {
            try await world.editing.delete(first.id, in: pending.id)
        }
        await #expect(throws: SpeakerEditError.meetingIsProcessing) {
            try await world.editing.restoreBackground(first.id, in: pending.id)
        }
    }

    @Test func meetingsWithoutBackgroundKeysStillDecode() async throws {
        let world = try await World()
        let meeting = try await world.processed()
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(meeting)) as? [String: Any])
        legacy.removeValue(forKey: "backgroundSpeakers")
        legacy.removeValue(forKey: "backgroundUtterances")
        let reopened = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(reopened == meeting)
        #expect(reopened.backgroundSpeakers.isEmpty && reopened.backgroundUtterances.isEmpty)
    }

    @Test func regeneratingAfterDeletingTheLastSpeakerClearsSavedOutputs() async throws {
        let world = try await World(diarization: Diarization(segments: [turn(a, 0, 4)], overlaps: [], embeddings: [:]))
        let record = try await world.record()
        _ = try await world.library.attach(transcript(remote: [TimedWord("Only speaker", 1, 2)]), to: record.id)
        var meeting = try await world.pipeline.process(record.id)
        #expect(meeting.outputs.cleaned != nil && meeting.outputs.summary != nil && meeting.outputs.digests != nil)
        meeting.summaryMarkdown = "Old custom summary"
        meeting.perPersonMarkdown = "Old custom notes"
        try await world.library.save(meeting)
        let speaker = try #require(meeting.speakers.first)
        let deleted = try await world.editing.delete(speaker.id, in: record.id)
        #expect(deleted.utterances.isEmpty && deleted.outputs.isStale)
        let calls = world.llm.calls.get
        _ = try await world.pipeline.regenerateLLMOutputs(record.id)
        let saved = try await world.library.meeting(record.id)
        #expect(saved.status == .completed)
        #expect(saved.outputs == LLMOutputs())
        #expect(saved.suggestions == NameSuggestions())
        #expect(saved.summaryMarkdown == nil && saved.perPersonMarkdown == nil)
        #expect(world.llm.calls.get == calls)
    }

    @Test(arguments: ["enrolled-match", "enrolled-other", "enrolled-no-vector", "unenrolled-single", "unenrolled-filtered"])
    func aSingleForegroundMicVoiceUsesEnrollmentOrTheOriginalSingleClusterShortcut(_ scenario: String) async throws {
        let world = try await World()
        let enrolled = scenario.hasPrefix("enrolled")
        if enrolled { try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])]) }
        let filtered = scenario == "unenrolled-filtered"
        let vectors: [ClusterID: [Embedding]] = scenario == "enrolled-no-vector" ? [:]
            : [a: [Embedding(scenario == "enrolled-match" ? [1, 0, 0] : [0, 1, 0])]]
        let mic = Diarization(segments: [turn(a, 0, 4)] + (filtered ? [turn(tv, 4, 8)] : []), overlaps: [], embeddings: vectors)
        let words = transcript(mic: [TimedWord("Near", 1, 2)] + (filtered ? [TimedWord("TV", 5, 6)] : []),
                               remote: [TimedWord("Call", 9, 10)])
        let record = try await world.record()
        let draft = await world.pipeline.recordingDraft(transcription: words, diarizations: [.me: mic], echo: nil,
            metadata: record.metadata, highlights: [], micEnergy: try #require(syntheticEnergy([0.2, 0.001])))
        let near = try #require(draft.utterances.first { $0.text == "Near" })
        #expect((near.speaker == .me) == (scenario == "enrolled-match" || scenario == "unenrolled-single"))
        if near.speaker != .me { #expect(draft.speaker(near.speaker) != nil) }
        #expect(draft.backgroundUtterances.map(\.text) == (filtered ? ["TV"] : []))
    }

    @Test func unreadableMicEnergyStillGatesShortSpeechOfflineAndAtFinalAttachment() async throws {
        let mic = Diarization(segments: [turn(a, 0, 4), turn(tv, 4, 4.5)], overlaps: [], embeddings: [:])
        let words = transcript(mic: [TimedWord("Near", 1, 2), TimedWord("Short", 4.1, 4.4)],
                               remote: [TimedWord("Call", 9, 10)])
        let world = try await World()
        world.diarizer.micOnCall.update { $0 = mic }
        let offline = try await world.record()
        let attached = try await world.record()
        _ = try await world.library.attach(words, to: offline.id)
        let processed = try await world.pipeline.process(offline.id)
        try await world.pipeline.attachRecording(words, diarizations: [.me: mic, .remote: Script.diarization], echo: nil, to: attached.id)
        for meeting in [processed, try await world.library.meeting(attached.id)] {
            #expect(meeting.utterances.map(\.text) == ["Near", "Call"])
            #expect(meeting.backgroundUtterances.map(\.text) == ["Short"])
        }
    }

    @Test func anOverlappedDeletedSpeakerDoesNotReappearAfterReseparation() async throws {
        let heard = Diarization(segments: [turn(b, 2, 5), turn(a, 0, 8)], overlaps: [TimeRange(start: 2, end: 5)],
                                embeddings: [a: [Embedding([1, 0, 0])], b: [Embedding([0, 1, 0])]])
        let world = try await World(diarization: heard)
        let record = try await world.record()
        _ = try await world.library.attach(transcript(remote: [TimedWord("Keep", 0.5, 1), TimedWord("Remove", 3, 4), TimedWord("Stays", 4.5, 5.5)]), to: record.id)
        let meeting = try await world.pipeline.process(record.id)
        let removed = try #require(meeting.utterances.first { $0.text == "Remove" })
        _ = try await world.editing.delete(removed.speaker, in: record.id)
        // Boundaries shifted on rerun. Without the overlapping tombstone, the deleted turn
        // would steal the retained "Stays" word, so pruning empty speakers alone cannot pass.
        let shifted = Diarization(segments: [turn(b, 2.01, 5.01), turn(a, 0, 1.5), turn(a, 5.25, 8), turn(tv, 20, 24)],
                                  overlaps: [], embeddings: heard.embeddings)
        let rerun = MeetingProcessingPipeline(library: world.library, voiceprints: world.voiceprints,
            diarizer: ScriptedDiarizer(shifted), embedder: nil, transcription: TranscriptionChain([]),
            llm: nil, thresholds: thresholds, vocabulary: [])
        let again = try await rerun.reseparateSpeakers(record.id)
        #expect(again.utterances.flatMap(\.words).map(\.text) == ["Keep", "Stays"])
        #expect(again.speakers.count == 1 && again.backgroundSpeakers.isEmpty)
        #expect(again.remoteSegments.map(\.range) == [TimeRange(start: 0, end: 1.5), TimeRange(start: 5.25, end: 8)])
    }

    @Test(arguments: [Track.remote, .me])
    func sttLabelWithLongPausesIsStillAShortBackgroundVoice(_ track: Track) async throws {
        let world = try await World(localModel: .none, diarizationOrder: [.transcription])
        let record = try await world.record()
        let labeled = [LabeledWord(TimedWord("First", 0, 0.4), speaker: a),
                       LabeledWord(TimedWord("Second", 5, 5.4), speaker: a),
                       LabeledWord(TimedWord("Main speaker", 6, 9), speaker: b)]
        let empty = transcript(remote: []).me
        let speech = TrackTranscript(source: .cloud, content: .labeled(labeled))
        let words = Transcription(me: track == .me ? speech : empty, remote: track == .remote ? speech : empty)
        _ = try await world.library.attach(words, to: record.id)
        let meeting = try await world.pipeline.process(record.id)
        #expect(meeting.utterances.map(\.text) == ["Main speaker"])
        #expect(meeting.backgroundUtterances.flatMap(\.words).map(\.text) == ["First", "Second"])
    }

    @Test func quietMicWordsWithoutATurnStayRestorableAndDoNotBorrowTheNextVoice() async throws {
        let world = try await World()
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])])
        let mic = Diarization(segments: [turn(a, 0, 4), turn(a, 8, 12), turn(a, 12, 16)],
                              overlaps: [], embeddings: [a: [Embedding([1, 0, 0])]])
        let words = transcript(mic: [TimedWord("Near", 2, 3), TimedWord("Quiet", 4.5, 5.5),
                                     TimedWord("aside", 6, 7), TimedWord("Soft reply", 8.2, 9),
                                     TimedWord("Next", 13, 15)], remote: [TimedWord("Call", 1, 2)])
        let record = try await world.record()
        try await world.pipeline.attachRecording(words, diarizations: [.me: mic], echo: nil, to: record.id,
            micEnergy: try #require(syntheticEnergy([0.2, 0.001, 0.001, 0.2])))
        let saved = try await world.library.meeting(record.id)
        #expect(saved.backgroundUtterances.flatMap(\.words).map(\.text) == ["Quiet", "aside"])
        #expect(saved.utterances.filter { $0.speaker == .me }.flatMap(\.words).map(\.text) == ["Near", "Soft reply", "Next"])
    }

    @Test func quietRoomDialogueAfterLastUserTurnCanBeDeletedSeparately() async throws {
        let heard = Diarization(segments: [turn(a, 0, 4)], overlaps: [], embeddings: [a: [Embedding([1, 0, 0])]])
        let world = try await World(diarization: heard)
        try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])])
        let record = try await world.record()
        try writeMic([0.2, 0.002], to: await world.library.audioURL(record, track: .me))
        let words = transcript(mic: [TimedWord("Mine", 1, 2), TimedWord("Quiet", 4, 5.2), TimedWord("dialogue", 5.3, 6.5)], remote: [])
        _ = try await world.library.attach(words, to: record.id)
        let meeting = try await world.pipeline.process(record.id)
        let other = try #require(meeting.speakers.first?.id)
        #expect(meeting.utterances.map(\.speaker) == [.me, other])
        let edited = try await SpeakerEditing(library: world.library, voiceprints: world.voiceprints).delete(other, in: record.id)
        #expect(edited.utterances.map(\.text) == ["Mine"])
        #expect(edited.transcription?.me.words.map(\.text) == ["Mine"])
    }

    @Test func quietSentenceEndingNeedsVoiceEvidenceBeforeCrossingUserTurn() async throws {
        for hasEvidence in [false, true] {
            let heard = Diarization(segments: [turn(a, 0, 4), turn(a, 8, 12)], overlaps: [], embeddings: [a: [Embedding([0, 0, 1])]])
            let world = try await World(diarization: heard)
            world.embedder.fails.update { $0 = !hasEvidence }
            try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([0, 0, 1])])
            let record = try await world.record()
            try writeMic([0.2, 0.002, 0.2], to: await world.library.audioURL(record, track: .me))
            let words = transcript(mic: [TimedWord("本人。", 1, 2), TimedWord("電視對白", 4.5, 7.9),
                                         TimedWord("完了。", 8, 8.12), TimedWord("本人回應。", 8.2, 10)], remote: [])
            _ = try await world.library.attach(words, to: record.id)
            let result = try await world.pipeline.process(record.id)
            let other = try #require(result.speakers.first?.id)
            let edited = try await world.editing.delete(other, in: record.id)
            #expect(edited.transcription?.me.words.map(\.text) == (hasEvidence ? ["本人。", "本人回應。"] : ["本人。", "完了。", "本人回應。"]))
        }
    }

    @Test func briefDetectedTurnDoesNotBreakAQuietAsideIntoUserWords() async throws {
        let heard = Diarization(segments: [turn(a, 0, 4), turn(a, 5.8, 6.1), turn(a, 8, 12)], overlaps: [],
                                embeddings: [a: [Embedding([0, 0, 1])]])
        for noVoiceprint in [true, false] {
            let world = try await World(diarization: heard)
            world.embedder.fails.update { $0 = noVoiceprint }
            try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([0, 0, 1])])
            let record = try await world.record()
            try writeMic([0.2, 0.002, 0.2], to: await world.library.audioURL(record, track: .me))
            let words = transcript(mic: [TimedWord("Near.", 1, 3), TimedWord("Quiet?", 4.5, 5.9),
                                         TimedWord("Reply.", 6, 7.5), TimedWord("Near again.", 8.2, 10)], remote: [])
            _ = try await world.library.attach(words, to: record.id)
            let saved = try await world.pipeline.process(record.id)
            let mine = saved.utterances.filter { $0.speaker == .me }.flatMap(\.words)
            #expect(mine.map(\.text) == (noVoiceprint ? words.me.words.map(\.text) : ["Near.", "Near again."]))
        }
    }

    @Test func callMicShortTurnBetweenQuietRunsNeedsContraryVoiceEvidence() async throws {
        let words = transcript(mic: [TimedWord("Me", 1, 3), TimedWord("Before", 4.2, 7.2),
                                     TimedWord("Aside", 7.2, 8.5), TimedWord("After", 8.5, 11.6),
                                     TimedWord("Reply", 12.3, 15)], remote: [TimedWord("Remote", 6, 8)])
        for (voice, unavailable, keep) in [([Float(1), 0, 0], true, true), ([0, 1, 0], false, true), ([1, 0, 0], false, false)] {
            let mic = Diarization(segments: [turn(a, 0, 4), turn(a, 7.6, 8.1), turn(a, 12, 16)], overlaps: [],
                              embeddings: [a: [Embedding(voice)]])
            let world = try await World()
            try await world.voiceprints.enrollUser(name: "Me", embeddings: [Embedding(voice)])
            world.embedder.fails.update { $0 = unavailable }
            let record = try await world.record()
            try await world.pipeline.attachRecording(words, diarizations: [.me: mic], echo: nil, to: record.id,
                micEnergy: try #require(syntheticEnergy([0.2, 0.001, 0.001, 0.2])))
            let saved = try await world.library.meeting(record.id)
            #expect(saved.utterances.filter { $0.speaker == .me }.flatMap(\.words).map(\.text) ==
                    (keep ? ["Me", "Aside", "Reply"] : ["Me", "Reply"]))
            #expect(saved.backgroundUtterances.flatMap(\.words).contains(words.me.words[2]) == !keep)
            #expect(saved.transcription?.remote == words.remote)
        }
    }

    @Test func callMicChecksQuietPhraseInteriorWithoutTakingTheLoudReply() async throws {
        for (enrolled, expectBackground) in [([Float(1), 0, 0], true), ([0, 1, 0], false)] {
            let world = try await World()
            let voice = Embedding(enrolled)
            try await world.voiceprints.enrollUser(name: "Me", embeddings: [voice])
            let mic = Diarization(segments: [turn(a, 0, 4), turn(a, 5.6, 7.2), turn(a, 8, 12)],
                                  overlaps: [], embeddings: [a: [voice]])
            let words = transcript(mic: [TimedWord("Before.", 1, 2), TimedWord("Aside.", 3.85, 5.75),
                                         TimedWord("Reply.", 5.8, 7.1)], remote: [TimedWord("Call", 4, 5)])
            let record = try await world.record()
            try await world.pipeline.attachRecording(words, diarizations: [.me: mic], echo: nil, to: record.id,
                micEnergy: try #require(syntheticEnergy([0.2, 0.001, 0.2])))
            let saved = try await world.library.meeting(record.id)
            #expect(saved.backgroundUtterances.flatMap(\.words).contains(words.me.words[1]) == expectBackground)
            #expect(saved.utterances.filter { $0.speaker == .me }.flatMap(\.words).map(\.text) ==
                (expectBackground ? ["Before.", "Reply."] : ["Before.", "Aside.", "Reply."]))
            #expect(saved.transcription?.remote == words.remote)
        }
    }

    @Test func shortQuietSentenceCanUseFreeLeadInButNeverTheAdjacentWords() throws {
        let energy = try #require(syntheticEnergy([0.2, 0.001, 0.2]))
        let turns = [SpeakerSegment(speaker: .me, range: .init(start: 0, end: 4)),
                     SpeakerSegment(speaker: .me, range: .init(start: 6, end: 6.5)),
                     SpeakerSegment(speaker: .me, range: .init(start: 8, end: 12))]
        let aside = TimedWord("旁白。", 5.04, 6.16), reply = TimedWord("哦。", 6.2, 6.8)
        func candidates(after lastWord: Double) -> [QuietSpeechBoundary.PhraseCore] {
            QuietSpeechBoundary.callPhraseCores(words: [TimedWord("前一句。", 3, lastWord), aside, reply],
                                                turns: turns, energy: energy)
        }
        let candidatesWithSilence = candidates(after: 4.9)
        #expect(candidatesWithSilence.map(\.phrase) == [aside.range])
        #expect(candidatesWithSilence.map(\.evidence.range) == [.init(start: 5, end: 6)])
        #expect(candidates(after: 5.02).isEmpty)
    }

    private func writeMic(_ amplitudes: [Float], to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let frames: AVAudioFrameCount = 64_000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        let channel = try #require(buffer.floatChannelData?[0])
        let audio = try AVAudioFile(forWriting: url, settings: format.settings)
        buffer.frameLength = frames
        for amplitude in amplitudes {
            channel.update(repeating: amplitude, count: Int(frames))
            try audio.write(from: buffer)
        }
    }

    private func syntheticEnergy(_ amplitudes: [Float]) -> SpeechEnergy? {
        var builder = SpeechEnergy.Builder()
        // An intentionally non-frame-aligned append verifies the pending-frame carry.
        for amplitude in amplitudes {
            builder.append(Array(repeating: amplitude, count: 15_999))
            builder.append(Array(repeating: amplitude, count: 48_001))
        }
        return builder.energy
    }

    private func turn(_ id: ClusterID, _ start: Double, _ end: Double) -> Diarization.Segment {
        .init(cluster: id, range: TimeRange(start: start, end: end))
    }

    private func transcript(mic: [TimedWord] = [], remote: [TimedWord]) -> Transcription {
        Transcription(me: TrackTranscript(source: .local, content: .unlabeled(mic)),
                      remote: TrackTranscript(source: .local, content: .unlabeled(remote)))
    }
}
