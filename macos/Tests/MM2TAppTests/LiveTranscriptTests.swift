import Foundation
import MM2TCore
import MM2TSystem
import Testing
@testable import MM2TApp

private actor TwoVoiceSession: CaptionDiarizationSession {
    private var samples: [Track: Int] = [:]
    /// Speaker turns on the track that holds the words.
    let turns: [Track: [(String, Double, Double)]]
    let brief: [ClusterID: [Embedding]]
    init(turns: [Track: [(String, Double, Double)]],
         brief: [ClusterID: [Embedding]] = [ClusterID("S1"): [Embedding([1, 0])], ClusterID("S2"): [Embedding([0, 1])]]) {
        self.turns = turns
        self.brief = brief
    }
    func append(samples: [Float], track: Track) { self.samples[track, default: 0] += samples.count }
    func captionPreview(track: Track, audio: URL, through samples: Int) -> Diarization {
        let end = Double(samples) / 16_000
        let segments = (turns[track] ?? []).filter { $0.1 < end }.map {
            Diarization.Segment(cluster: ClusterID($0.0), range: TimeRange(start: $0.1, end: min($0.2, end)))
        }
        return Diarization(segments: segments, overlaps: [], embeddings: [:],
                           briefEmbeddings: brief)
    }
    func snapshot(tracks: [Track: URL], final: Bool) async -> StreamingDiarizationSnapshot {
        let seconds = samples.mapValues { Double($0) / 16_000 }
        var heard: [Track: Diarization] = [:]
        for track in [Track.me, .remote] {
            let segments = (turns[track] ?? []).map {
                Diarization.Segment(cluster: ClusterID($0.0), range: TimeRange(start: $0.1, end: $0.2))
            }
            heard[track] = Diarization(segments: segments, overlaps: [], embeddings: [:])
        }
        return StreamingDiarizationSnapshot(diarizations: heard, processedSeconds: seconds)
    }
}

private struct SetupFailure: Error {}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [[LiveTranscriptLine]] = []
    func add(_ lines: [LiveTranscriptLine]) { lock.withLock { all.append(lines) } }
    var latest: [LiveTranscriptLine]? { lock.withLock { all.last } }
}

@MainActor @Suite struct LiveTranscriptTests {
    private func processor(session: TwoVoiceSession, embedder: (any SpeakerEmbedder)? = nil) async throws -> (LiveRecordingProcessor, URL, URL) {
        let world = try World()
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        guard case .ready(let base) = try setup.build(world.app.settings.settings) else { throw SetupFailure() }
        let pipeline = embedder.map {
            MeetingProcessingPipeline(library: world.library, voiceprints: world.app.voiceprints, diarizer: nil,
                                      embedder: $0, transcription: TranscriptionChain([]), llm: nil,
                                      thresholds: .init(autoName: 0.70, suggest: 0.36, user: 0.62), vocabulary: [])
        } ?? base
        let directory = try temporaryDirectory()
        let mic = directory.appending(path: "mic.wav"), remote = directory.appending(path: "remote.wav")
        for url in [mic, remote] {
            let writer = try WAVWriter(url: url, sampleRate: 16_000)
            writer.appendSilence(frames: 60 * 16_000)
            try writer.close()
        }
        let processor = LiveRecordingProcessor(pipeline: pipeline, session: session,
                                               scratch: directory.appending(path: "spans"), checkpointsEnabled: false)
        return (processor, mic, remote)
    }

    private let manifest = RecordingManifest(title: "Live", startedAt: Date(timeIntervalSince1970: 1_800_000_000),
                                             platform: nil, targetBundleID: nil)

    private func transcription(me: [TimedWord] = [], remote: [TimedWord] = []) -> Transcription {
        Transcription(me: TrackTranscript(source: .cloud, content: .unlabeled(me)),
                      remote: TrackTranscript(source: .cloud, content: .unlabeled(remote)))
    }

    @Test func aRoomMicrophoneShowsEachVoiceAsItsOwnSpeaker() async throws {
        let session = TwoVoiceSession(turns: [.me: [("S1", 1, 5), ("S2", 6, 10)]])
        let (processor, mic, remote) = try await processor(session: session)
        let sink = Lines()
        await processor.setTranscriptSink { lines, _ in sink.add(lines) }
        await processor.append(mic: mic, remote: remote, range: 0..<40 * 16_000)
        let words = [TimedWord("大家好", 1, 3), TimedWord("我先報告", 6, 8)]
        await processor.updateTranscript(transcription(me: words), manifest: manifest)
        #expect(await eventually { sink.latest?.count == 2 })
        let lines = try #require(sink.latest)
        #expect(lines.map(\.text) == ["大家好", "我先報告"])
        guard case .unnamed(let first) = lines[0].speaker, case .unnamed(let second) = lines[1].speaker else {
            Issue.record("expected two unnamed speakers, got \(lines.map(\.speaker))")
            return
        }
        #expect(first != second)
        #expect(lines.map(\.end) == [3, 8])
        await processor.finish()
    }

    @Test func callAudioSeparatesTheRemoteVoiceFromTheUserWithoutTalkTimeGuessing() async throws {
        let session = TwoVoiceSession(turns: [.remote: [("R1", 0, 12)]])
        let (processor, mic, remote) = try await processor(session: session)
        let sink = Lines()
        await processor.setTranscriptSink { lines, _ in sink.add(lines) }
        await processor.append(mic: mic, remote: remote, range: 0..<40 * 16_000)
        await processor.updateTranscript(transcription(remote: [TimedWord("請看第一頁", 2, 4)]), manifest: manifest)
        #expect(await eventually { sink.latest?.count == 1 })
        #expect(sink.latest?.first?.text == "請看第一頁")
        #expect(sink.latest?.first?.speaker != .me)
        await processor.finish()
    }

    @Test func nothingIsPublishedBeyondWhatDiarizationHasSettled() async throws {
        let session = TwoVoiceSession(turns: [.remote: [("R1", 0, 30)]])
        let (processor, mic, remote) = try await processor(session: session)
        let sink = Lines()
        await processor.setTranscriptSink { lines, _ in sink.add(lines) }
        await processor.append(mic: mic, remote: remote, range: 0..<10 * 16_000)
        await processor.updateTranscript(transcription(remote: [TimedWord("已處理", 1, 3), TimedWord("尚未處理", 20, 22)]), manifest: manifest)
        #expect(await eventually { sink.latest != nil })
        #expect(sink.latest?.map(\.text).joined().contains("尚未處理") == false)
        await processor.finish()
    }

    @Test func theCurrentTurnAppearsAsSoonAsItsAudioHasBeenAttributed() async throws {
        let session = TwoVoiceSession(turns: [.remote: [("R1", 0, 10)]])
        let (processor, mic, remote) = try await processor(session: session)
        let sink = Lines()
        await processor.setTranscriptSink { lines, _ in sink.add(lines) }
        await processor.append(mic: mic, remote: remote, range: 0..<10 * 16_000)
        let word = TimedWord("Friday", 9, 9.9)
        await processor.updateTranscript(transcription(remote: [word]), manifest: manifest)
        #expect(await eventually { sink.latest?.first?.text == "Friday" })
        await processor.finish()
    }

    @Test func aStoppedProcessorPublishesNothingMore() async throws {
        let session = TwoVoiceSession(turns: [.remote: [("R1", 0, 12)]])
        let (processor, mic, remote) = try await processor(session: session)
        let sink = Lines()
        await processor.setTranscriptSink { lines, _ in sink.add(lines) }
        await processor.append(mic: mic, remote: remote, range: 0..<40 * 16_000)
        await processor.finish()
        await processor.updateTranscript(transcription(remote: [TimedWord("太晚", 2, 4)]), manifest: manifest)
        try await Task.sleep(for: .milliseconds(30))
        #expect(sink.latest == nil)
    }

    @Test func unnamedSpeakersKeepTheirNumbersForTheWholeRecording() {
        let transcript = LiveTranscript()
        transcript.begin()
        transcript.publish([.init(start: 1, speaker: .unnamed("S2"), text: "甲"), .init(start: 5, end: 10, speaker: .unnamed("S1"), text: "乙")])
        #expect(transcript.number(of: "S2") == 1 && transcript.number(of: "S1") == 2)
        // A later snapshot lists them in another order; the labels do not move.
        transcript.publish([.init(start: 1, speaker: .unnamed("S1"), text: "甲"), .init(start: 5, end: 10, speaker: .unnamed("S3"), text: "乙")])
        #expect(transcript.number(of: "S2") == 1 && transcript.number(of: "S1") == 2 && transcript.number(of: "S3") == 3)
        #expect(transcript.lines.first?.id == 1000, "a revised row keeps its identity")
    }

    @Test func unresolvedCaptionExpiresWithoutAnotherEventAndCanStillBeIdentified() throws {
        let start = Self.t0
        let captions = LiveCaptions(now: { start })
        let transcript = LiveTranscript()
        transcript.begin(at: start)
        captions.receive(.partial("Hello"))
        func row() throws -> LiveTranscript.Bubble {
            try #require(transcript.conversationBubbles(from: captions, recognizing: true).first)
        }
        let pending = try row()
        #expect(!pending.isUnidentified(at: start.addingTimeInterval(7.9)))
        #expect(pending.isUnidentified(at: start.addingTimeInterval(8)))
        #expect(pending.speaker == nil && pending.speakerNumber == nil)
        transcript.previewVoices([.init(range: .init(start: 0, end: 2), speaker: .person("Alex"), appearance: .init(key: "alex"))])
        let matched = try row()
        #expect(matched.id == pending.id && matched.speaker == .person("Alex"))
        #expect(!matched.isUnidentified(at: start.addingTimeInterval(12)))
    }

    @Test func batchAndCaptionJoinOnlyWhenBothAreMine() {
        let now = Self.t0.addingTimeInterval(2.5)
        let captions = LiveCaptions(now: { now })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.publish([.init(start: 0, end: 2, speaker: .me, text: "我想知道")])
        captions.receive(.partial("現在怎麼做"))
        func rows() -> [LiveTranscript.Bubble] { transcript.conversationBubbles(from: captions, recognizing: true) }
        let original = rows()
        #expect(original.map(\.speaker) == [.me, nil])
        let range = TimeRange(start: 2.1, end: 2.5)
        transcript.previewVoices([.init(range: range, speaker: .me, appearance: .init(key: "me"))])
        #expect(rows().map(\.text) == ["我想知道現在怎麼做"])
        #expect(rows().first?.id == original.first?.id)
        transcript.previewVoices([.init(range: range, speaker: .person("Alex"), appearance: .init(key: "alex"))])
        #expect(rows().map(\.speaker) == [.me, .person("Alex")])
        #expect(rows().last?.id == original.last?.id)
    }

    @Test func changingStreamLabelInvalidatesCachedSelfMatch() {
        let captions = LiveCaptions()
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin()
        let range = TimeRange(start: 1, end: 3)
        func show(_ source: String) -> LiveTranscript.Bubble? {
            captions.receive(.timed(final: [], partial: [.init(text: "測試", range: range, speaker: source)]))
            return transcript.conversationBubbles(from: captions, recognizing: true).first
        }
        transcript.previewVoices([.init(range: range, speaker: .me, appearance: .init(key: "me"), sourceKey: "stream-0-A")])
        let first = show("A")
        #expect(first?.speaker == .me)
        transcript.previewVoices([])
        let revised = show("B")
        #expect(revised?.id == first?.id)
        #expect(revised?.speaker == nil)
    }

    @Test func streamedPunctuationOnlyAttachesToAnExistingBubbleFromTheSameSource() {
        let captions = LiveCaptions()
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin()
        captions.receive(.timed(final: [
            .init(text: "…", range: .init(start: 0, end: 1), speaker: nil),
            .init(text: "收到", range: .init(start: 2, end: 3), speaker: "A"),
            .init(text: "。", range: .init(start: 5, end: 6), speaker: "A")
        ], partial: [.init(text: "？", range: .init(start: 6, end: 7), speaker: "B")]))
        let rows = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(rows.map(\.text) == ["…", "收到。", "？"])
    }

    @Test func timedCaptionBoundariesDoNotSplitAndRejoinWhenIdentityArrives() {
        let captions = LiveCaptions()
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin()
        let a = CaptionSpan(text: "甲", range: .init(start: 1, end: 3), speaker: "A")
        let b = CaptionSpan(text: "乙", range: .init(start: 4.6, end: 6.5), speaker: "A")
        captions.receive(.timed(final: [a, b], partial: []))
        let first = CaptionVoice(range: a.range, speaker: .me, appearance: .me, sourceKey: "stream-0-A")
        let second = CaptionVoice(range: b.range, speaker: .me, appearance: .me, sourceKey: "stream-0-A")
        let other = CaptionVoice(range: b.range, speaker: .unnamed("x"), appearance: .init(key: "x"), sourceKey: "stream-0-A")
        for voices in [[], [first], [first, second], [first, other]] {
            transcript.previewVoices(voices)
            let rows = transcript.conversationBubbles(from: captions, recognizing: true)
            #expect(rows.map(\.id) == [.caption(0), .caption(1)])
            #expect(rows.map(\.text) == ["甲", "乙"])
            if voices.count == 2 { #expect(rows.map(\.speaker) == [.me, .me]) }
        }
    }

    @Test func timedTurnsFollowAcousticClustersDespiteChangingProviderLabels() async throws {
        let session = TwoVoiceSession(turns: [.me: [("S1", 0, 2), ("S2", 2.1, 4.1), ("S3", 4.3, 6.3),
                                                   ("S2", 6.4, 8.4), ("S1", 8.6, 10.6), ("S3", 11, 13)]])
        let (processor, mic, remote) = try await processor(session: session)
        let turns = [0.0, 2.1, 4.3, 6.4, 8.6, 11].enumerated().map { i, start in
            LiveCaptions.Turn(id: i, source: "stream-0-\(i)", range: .init(start: start, end: start + 2), settled: true)
        }
        let voices = try await processor.captionVoices(mic: mic, remote: remote, mode: .inPerson, turns: turns)
        let speakers = try #require(voices).compactMap(\.speaker)
        try #require(speakers.count == 6)
        #expect(speakers[0] == speakers[4] && speakers[1] == speakers[3] && speakers[2] == speakers[5])
        #expect(speakers[0] != speakers[1] && speakers[1] != speakers[2] && speakers[0] != speakers[2])
    }

    @Test(arguments: [false, true])
    func briefPhrasesNeedTheSameClusterAndNoBetterCompetingEnrollment(competitor: Bool) async throws {
        struct Brief: RecordingVoiceprintFactory {
            let dimensions = 3
            func makeRecordingEmbedder() -> any SpeakerEmbedder { self }
            func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
                let segment = try #require(segments.first)
                let vector: [Float] = segment.range.start == 0 ? [0.55, 0.835, 0] : [0.55, 0.2, 0.81]
                return [segment.cluster: [Embedding(vector)]]
            }
        }
        let session = TwoVoiceSession(turns: [.me: [("S1", 0, 1.3), ("S1", 5, 6.3), ("S2", 7, 8.3)]], brief: [:])
        let (processor, mic, remote) = try await processor(session: session, embedder: Brief())
        let pipeline = try #require(await processor.pipeline)
        try await pipeline.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])])
        if competitor {
            _ = try await pipeline.voiceprints.addPerson(name: "Alex", embeddings: [Embedding([0, 1, 0])])
        }
        let turns = [0.0, 5, 7].enumerated().map { id, start in
            LiveCaptions.Turn(id: id, source: "stream-0-\(id)", range: .init(start: start, end: start + 1.3), settled: true)
        }
        let owners = try await processor.captionVoices(mic: mic, remote: remote, mode: .inPerson, turns: turns)
        let confirmed = try #require(owners)
        if competitor {
            #expect(confirmed.map(\.speaker) == [.person("Alex")])
        } else {
            #expect(confirmed.map(\.speaker) == [.me, .me])
            #expect(confirmed.map(\.captionID) == [0, 1])
        }
        #expect(await pipeline.voiceprints.user()?.embeddings == [Embedding([1, 0, 0])])
    }

    @Test func missingCloudSpeakerStillGetsItsOwnAcousticTurn() async throws {
        let captions = LiveCaptions()
        captions.set(.live)
        captions.receive(.timed(final: [
            .init(text: "甲", range: .init(start: 0, end: 2), speaker: nil),
            .init(text: "乙", range: .init(start: 2.1, end: 4.1), speaker: "A")
        ], partial: []))
        let session = TwoVoiceSession(turns: [.me: [("S1", 0, 2), ("S2", 2.1, 4.1)]])
        let (processor, mic, remote) = try await processor(session: session)
        let voices = try await processor.captionVoices(mic: mic, remote: remote, mode: .online, turns: captions.timedTurns)
        let transcript = LiveTranscript()
        transcript.begin()
        transcript.previewVoices(try #require(voices))
        let rows = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(rows.compactMap(\.speakerNumber) == [1, 2])
    }

    @Test func nearbySpeechCanCorroborateClippedAndSplitTurnsWithoutClaimingBackground() async throws {
        struct Clips: RecordingVoiceprintFactory {
            let dimensions = 4
            func makeRecordingEmbedder() -> any SpeakerEmbedder { self }
            func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
                let segment = try #require(segments.first)
                guard segment.range.duration >= 1 else { return [:] }
                let start = segment.range.start
                let vector: [Float] = start < 1 ? [0, 0, 0, 1] :
                    start < 4 ? [0.52, 0.854, 0, 0] : [0.58, 0.16, 0.799, 0]
                return [segment.cluster: [Embedding(vector)]]
            }
        }
        let session = TwoVoiceSession(turns: [.me: [("S1", 0, 1.2), ("S1", 2.4, 3.1), ("S1", 5, 6.2),
                                                   ("S2", 6.2, 7.4), ("S1", 8, 12)]],
                                      brief: [ClusterID("S1"): [Embedding([0, 0, 0, 1])]])
        let (processor, mic, remote) = try await processor(session: session, embedder: Clips())
        let pipeline = try #require(await processor.pipeline)
        try await pipeline.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0, 0])])
        let turns = [(0.0, 1.2), (2.4, 3.1), (5.0, 7.4)].enumerated().map { i, range in
            LiveCaptions.Turn(id: i, source: "stream-1-1", range: .init(start: range.0, end: range.1), settled: true)
        }
        let voices = try await processor.captionVoices(mic: mic, remote: remote, mode: .online, turns: turns)
        #expect(voices?.map(\.speaker) == [.unnamed("caption-me-S1"), .me, .me])
        #expect(await pipeline.voiceprints.user()?.embeddings.count == 1)
    }

    @Test(arguments: [true, false])
    func quietResponseRequiresAcousticContrastEvenWhenCloudLabelRepeats(sameVoice: Bool) async throws {
        struct Clips: RecordingVoiceprintFactory {
            let sameVoice: Bool
            let dimensions = 3
            func makeRecordingEmbedder() -> any SpeakerEmbedder { self }
            func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
                let segment = try #require(segments.first)
                let start = segment.range.start
                let vector: [Float] = start < 1 ? [0, 1, 0] : start < 3 ? [1, 0, 0] :
                    (sameVoice ? [0, 0.8, 0.6] : [0, 0, 1])
                return [segment.cluster: [Embedding(vector)]]
            }
        }
        let session = TwoVoiceSession(turns: [.me: [("quiet", 0, 1.2), ("host", 1.5, 2.7)]], brief: [:])
        let (processor, mic, remote) = try await processor(session: session, embedder: Clips(sameVoice: sameVoice))
        let pipeline = try #require(await processor.pipeline)
        try await pipeline.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])])
        let turns = [0.0, 1.5, 3].enumerated().map { i, start in
            LiveCaptions.Turn(id: i, source: "stream-1-\(i % 2)", range: .init(start: start, end: start + 1.2), settled: true)
        }
        let result = try await processor.captionVoices(mic: mic, remote: remote, mode: .online, turns: turns)
        let speakers = try #require(result).map(\.speaker)
        let quiet = LiveTranscriptLine.Speaker.unnamed("caption-me-quiet")
        #expect(speakers == (sameVoice ? [quiet, .me, quiet] : [.me]))
    }

    @Test func ambiguousTimedAudioDoesNotAllocateAnotherSpeaker() async throws {
        let session = TwoVoiceSession(turns: [.me: [("S1", 0, 3), ("S2", 0, 3)]])
        let (processor, mic, remote) = try await processor(session: session)
        let turn = LiveCaptions.Turn(id: 0, source: "A", range: .init(start: 0, end: 3), settled: true)
        let voices = try await processor.captionVoices(mic: mic, remote: remote, mode: .inPerson, turns: [turn])
        #expect(voices?.compactMap(\.speaker).isEmpty == true)
    }

    @Test func rapidSpeakerChangeDoesNotBorrowMyStreamingIdentity() {
        let captions = LiveCaptions()
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin()
        let mine = CaptionSpan(text: "我先說", range: .init(start: 1, end: 3), speaker: "A")
        let reply = CaptionSpan(text: "等一下", range: .init(start: 2.9, end: 4), speaker: "B")
        captions.receive(.timed(final: [mine], partial: [reply]))
        func rows() -> [LiveTranscript.Bubble] { transcript.conversationBubbles(from: captions, recognizing: true) }
        #expect(rows().map(\.text) == ["我先說", "等一下"])
        transcript.previewVoices([.init(range: mine.range, speaker: .me, appearance: .init(key: "me"), sourceKey: "stream-0-A")])
        #expect(rows().map(\.speaker) == [.me, nil])
    }

    @Test func freshCaptionNeedsNewEvidenceAfterMyLastWord() {
        let time = Box(Self.t0.addingTimeInterval(2))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.final("我先說"))
        transcript.previewVoices([.init(range: .init(start: 0, end: 2), speaker: .me, appearance: .init(key: "me"))])
        time.set(Self.t0.addingTimeInterval(2.4))
        captions.receive(.partial("換我"))
        #expect(transcript.pendingBubbles(from: captions).map(\.speaker) == [.me, nil])
    }

    @Test func delayedCloudFinalsNeverReassignThePreviousSpeakersWords() {
        let now = Self.t0.addingTimeInterval(12)
        let captions = LiveCaptions(now: { now })
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let first = CaptionSpan(text: "測試測試。", range: .init(start: 1, end: 3), speaker: "1")
        let second = CaptionSpan(text: "下一位。", range: .init(start: 5, end: 7), speaker: "2")
        func rows() -> [LiveTranscript.Bubble] { transcript.conversationBubbles(from: captions, recognizing: true) }
        captions.receive(.timed(final: [], partial: [first]))
        #expect(rows().first?.speaker == nil)
        transcript.previewVoices([.init(range: first.range, speaker: .me, appearance: .init(key: "me")),
                                  .init(range: second.range, speaker: .unnamed("S2"), appearance: .init(key: "S2"))])
        #expect(rows().map(\.speaker) == [.me])
        captions.receive(.timed(final: [first], partial: [second]))
        #expect(rows().map(\.speaker) == [.me, .unnamed("S2")])
        transcript.previewVoices([])
        transcript.publish([.init(start: 1, end: 3, speaker: .me, text: "測試，測試！")])
        captions.receive(.timed(final: [second], partial: []))
        #expect(rows().map(\.text) == ["測試測試。", "下一位。"])
        #expect(rows().map(\.speaker) == [.me, .unnamed("S2")])
        #expect(rows().last?.speakerNumber == 1)
    }

    @Test func aNewFinalBoundaryDoesNotResetTheSpeakerOfTheRemainingPartial() {
        let captions = LiveCaptions()
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin()
        let first = CaptionSpan(text: "今天確認", range: .init(start: 1, end: 2), speaker: "1")
        let tail = CaptionSpan(text: "開放時間。", range: .init(start: 2.1, end: 3), speaker: "1")
        captions.receive(.timed(final: [], partial: [first]), offset: 10, session: 2)
        transcript.previewVoices([.init(range: .init(start: 11, end: 12), speaker: .me, appearance: .init(key: "me"))])
        #expect(transcript.conversationBubbles(from: captions, recognizing: true).first?.speaker == .me)
        captions.receive(.timed(final: [first], partial: [tail]), offset: 10, session: 2)
        let rows = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(rows.map(\.text) == ["今天確認開放時間。"])
        #expect(rows.map(\.speaker) == [.me])
        #expect(captions.timedTurns.map(\.range) == [.init(start: 11, end: 13)])
        #expect(captions.timedTurns.first?.source == "stream-2-1")
    }

    @Test func finalSeparationOnlySplitsFullySupportedNonoverlappingVoices() {
        let segments = (0..<5).map { index in
            Diarization.Segment(cluster: ClusterID("S1"), range: .init(start: Double(index * 4), end: Double(index * 4 + 3)))
        }
        let evidence = segments.enumerated().map { index, segment in
            CaptionVoice(range: segment.range, speaker: .unnamed("v\(index)"), appearance: .init(key: "v\(index)"))
        }
        let source = Diarization(segments: segments, overlaps: [], embeddings: [:])
        let result = LiveRecordingProcessor.refinedSegments(source, evidence: evidence)
        #expect(result?.map(\.range) == segments.map(\.range))
        #expect(Set(result?.map(\.cluster) ?? []).count == 5)
        #expect(LiveRecordingProcessor.refinedSegments(source, evidence: Array(evidence.dropLast())) == nil)
        let overlap = Diarization(segments: segments, overlaps: [segments[0].range], embeddings: [:])
        #expect(LiveRecordingProcessor.refinedSegments(overlap, evidence: evidence) == nil)
    }

    @Test func fiveSpeakersKeepTheirNumbersWhenTheBatchReplacesCaptions() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let time = Box(Self.t0)
        let captions = LiveCaptions(now: { time.get })
        var turns: [CaptionVoice] = []
        var lines: [LiveTranscriptLine] = []
        for (index, id) in [4, 2, 5, 3, 1, 4].enumerated() {
            let start = Double(index * 4)
            let key = "caption-me-S\(id)"
            let text = "發言第\(index)段"
            turns.append(.init(range: .init(start: start, end: start + 3), speaker: .unnamed(key), appearance: .init(key: key)))
            time.set(Self.t0.addingTimeInterval(start + 2))
            captions.receive(.final(text))
            lines.append(.init(start: start, end: start + 3, speaker: .unnamed("r\(id)"), text: text))
        }
        transcript.previewVoices(turns)
        func numbers() -> [Int] { transcript.conversationBubbles(from: captions, recognizing: true).compactMap(\.speakerNumber) }
        #expect(numbers() == [1, 2, 3, 4, 5, 1])
        transcript.publish(lines)
        #expect(numbers() == [1, 2, 3, 4, 5, 1])
        transcript.begin(at: Self.t0)
        #expect(transcript.number(of: "r1") == 1)
    }

    @Test func linesPublishedAfterTheRecordingEndedAreIgnored() {
        let transcript = LiveTranscript()
        transcript.begin()
        transcript.markUnavailable(.speakers)
        transcript.publish([.init(start: 1, end: 10, speaker: .me, text: "略過")])
        #expect(transcript.lines.isEmpty && transcript.status == .unavailable(.speakers))
        transcript.clear()
        transcript.markUnavailable(.transcription)
        transcript.publish([.init(start: 1, end: 10, speaker: .me, text: "略過")])
        #expect(transcript.status == .off && transcript.lines.isEmpty)
    }

    @Test func aRecordingWithoutALiveTranscriberSaysSoInsteadOfShowingNothing() async throws {
        let root = try temporaryDirectory()
        let capture = CaptureController(
            recorder: FakeRecorder(), permissions: FakePermissions(), library: MeetingLibrary(root: root.appending(path: "meetings")),
            recordingsDirectory: root.appending(path: "recordings"))
        await capture.startNow(title: "No pieces")
        #expect(await eventually { capture.transcript.status == .unavailable(.transcription) })
        await capture.stop()
        #expect(capture.transcript.status == .off)
    }

    // MARK: Provisional tail

    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func segment(_ id: Int, _ text: String, _ started: Double, _ ended: Double) -> LiveCaptions.Segment {
        .init(id: id, text: text, started: Self.t0.addingTimeInterval(started), ended: Self.t0.addingTimeInterval(ended))
    }

    @Test func beforeAnyLinesEveryCaptionAndThePartialAreProvisional() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let segments = [segment(0, "大家好", 1, 3), segment(1, "我們開始", 4, 6)]
        #expect(transcript.provisional(segments: segments, partial: "今天討論") == "大家好我們開始今天討論")
    }

    @Test func captionsSettledBeforeTheBoundaryAreDropped() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.publish([.init(start: 1, end: 40, speaker: .me, text: "甲")])
        let segments = [segment(0, "舊的", 30, 38), segment(1, "跨界", 38, 42), segment(2, "新的", 45, 50)]
        #expect(transcript.provisional(segments: segments, partial: "") == "跨界新的")
        #expect(transcript.provisional(segments: segments, partial: "還在說") == "跨界新的還在說")
    }

    @Test func onlineMicrophoneWordsAppearUntilSpeakerAttributionCoversTheirAudio() {
        let transcript = LiveTranscript()
        transcript.begin()
        transcript.appendMicrophone([TimedWord("Hello", 1, 2), TimedWord("everyone", 3, 4)])
        #expect(transcript.conversationLines.map(\.text) == ["Hello everyone"])
        #expect(transcript.conversationBubbles(from: LiveCaptions(), recognizing: true).first?.speaker == nil)
        transcript.publish([.init(start: 1, end: 2, speaker: .person("Alex"), text: "Hello")], covered: 2.5)
        #expect(transcript.conversationLines.map(\.text) == ["Hello", "everyone"])
        transcript.publish([], covered: 4)
        transcript.appendMicrophone([TimedWord("late", 1, 2)])
        #expect(transcript.conversationLines.isEmpty)
        transcript.begin()
        transcript.appendMicrophone([TimedWord("New meeting", 0, 1)])
        #expect(transcript.conversationLines.map(\.text) == ["New meeting"])
    }

    @Test func attributionKeepsContinuousSpeechTogetherAndPreservesTheMovingText() throws {
        let time = Self.t0.addingTimeInterval(1)
        let captions = LiveCaptions(now: { time })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.final("怎麼說，"))
        captions.receive(.partial("它怎麼會變成一段一段？"))
        let before = transcript.conversationBubbles(from: captions, recognizing: true)
        transcript.publish([.init(start: 0, end: 1, speaker: .me, text: "怎麼說？"),
                            .init(start: 1.1, end: 2, speaker: .me, text: "怎麼會變成"),
                            .init(start: 2.3, end: 4, speaker: .me, text: "一段一段？")])
        let after = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(after.map(\.text) == ["怎麼說？怎麼會變成一段一段？"])
        #expect(before.map(\.text) == ["怎麼說，它怎麼會變成一段一段？"])
        #expect(after.first?.speaker == .me)
        #expect(transcript.conversationLines.count == 3)
    }

    @Test func movingAnAttributedParagraphLeavesOngoingSpeechOnTheLeft() throws {
        let time = Box(Self.t0.addingTimeInterval(1))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.final("第一段"))
        time.set(Self.t0.addingTimeInterval(4))
        captions.receive(.partial("下一段"))
        let before = transcript.conversationBubbles(from: captions, recognizing: true)
        transcript.publish([.init(start: 0, end: 2, speaker: .me, text: "第一段。")])
        captions.receive(.final("下一段"))
        let after = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(after.map(\.speaker) == [.me, nil])
        #expect(after.map(\.text) == ["第一段。", "下一段"])
        #expect(before.last?.id == after.last?.id)
    }

    @Test func separateParagraphsJoinVisuallyOnlyForTheSameSpeaker() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.pause(at: Self.t0.addingTimeInterval(4))
        transcript.resume(at: Self.t0.addingTimeInterval(4.5))
        transcript.publish([.init(start: 0, end: 1, speaker: .me, text: "第一段"),
                            .init(start: 3, end: 4, speaker: .me, text: "第二段"),
                            .init(start: 4.1, end: 5, speaker: .me, text: "繼續"),
                            .init(start: 5, end: 6, speaker: .unnamed("A"), text: "有作用啊"),
                            .init(start: 6, end: 7, speaker: .unnamed("B"), text: "我知道啊")])
        let rows = transcript.conversationBubbles(from: LiveCaptions(), recognizing: true)
        #expect(rows.map(\.text) == ["第一段", "第二段", "繼續", "有作用啊", "我知道啊"])
        #expect(rows[0].sameSpeaker(as: rows[1]))
        #expect(rows[1].sameSpeaker(as: rows[2]))
        #expect(!rows[2].sameSpeaker(as: rows[3]))
        #expect(!rows[3].sameSpeaker(as: rows[4]))
    }

    @Test func continuousCaptionFragmentsShareOneBubble() {
        let time = Box(Self.t0)
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let fragments = ["哈囉，哈囉。", "現在", "是應該是用那個", "Sonics 的那個", "，呃，轉錄", "模型。", "然後，但是", "它現在為什麼會是", "分這麼多段？"]
        for fragment in fragments {
            time.set(time.get.addingTimeInterval(0.8))
            captions.receive(.final(fragment))
        }
        #expect(transcript.pendingBubbles(from: captions).map(\.text) == [fragments.joined()])
        captions.receive(.partial("繼續"))
        captions.receive(.partial("繼續說"))
        #expect(transcript.pendingBubbles(from: captions).map(\.text) == [fragments.joined() + "繼續說"])
        captions.receive(.final("繼續說"))
        time.set(time.get.addingTimeInterval(2))
        captions.receive(.final("New"))
        captions.receive(.final("sentence"))
        #expect(transcript.pendingBubbles(from: captions).map(\.text) == [fragments.joined() + "繼續說", "New sentence"])
    }

    @Test func pendingBubblesRespectPauseAndAttributionAndKeepTranslations() {
        let time = Box(Self.t0.addingTimeInterval(1))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.final("今天"))
        captions.attach("Today", to: 0)
        time.set(Self.t0.addingTimeInterval(1.5))
        captions.receive(.final("開會"))
        captions.attach("we meet.", to: 1)
        transcript.pause(at: time.get)
        time.set(Self.t0.addingTimeInterval(2))
        transcript.resume(at: time.get)
        captions.receive(.final("繼續"))
        let bubbles = transcript.pendingBubbles(from: captions)
        #expect(bubbles.map(\.text) == ["今天開會", "繼續"])
        #expect(bubbles.first?.translation == "Today we meet.")
        transcript.publish([.init(start: 0, end: 1, speaker: .me, text: "今天")])
        #expect(transcript.pendingBubbles(from: captions).map(\.text) == ["開會", "繼續"])
    }

    @Test func onlyDirectEnrollmentMatchesCanAnchorTheNextMicrophoneTurn() async throws {
        struct RoomVoices: RecordingVoiceprintFactory {
            let dimensions = 3
            func makeRecordingEmbedder() -> any SpeakerEmbedder { self }
            func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
                let segment = try #require(segments.first)
                let voices: [[Float]] = [[0.8, 0.6, 0], [0.5, 0.6, 0.625], [0.4, -0.1, 0.91], [0.5, 0.6, 0.625]]
                return [segment.cluster: [Embedding(voices[Int(segment.range.start) / 4])]]
            }
        }
        let session = TwoVoiceSession(turns: [.me: [("S1", 0, 2), ("S1", 4, 6), ("S1", 8, 10)],
                                              .remote: [("S1", 12, 14)]],
                                      brief: [ClusterID("S1"): [Embedding([0, 1, 0])]])
        let (processor, mic, remote) = try await processor(session: session, embedder: RoomVoices())
        let pipeline = try #require(await processor.pipeline)
        try await pipeline.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0, 0])])
        let turns = (0..<4).map { id in
            LiveCaptions.Turn(id: id, source: "source-\(id)",
                              range: .init(start: Double(4 * id), end: Double(4 * id + 2)), settled: true)
        }
        let result = try await processor.captionVoices(mic: mic, remote: remote, mode: .inPerson, turns: Array(turns.prefix(3)))
        #expect(result?.map(\.speaker) == [.me, .me, .unnamed("caption-me-S1")])
        #expect(result?.map(\.appearance.isUser) == [true, true, false])
        try WAVFormat.write(WAVAudio(sampleRate: 16_000, samples: Array(repeating: 500, count: 61 * 16_000)), to: remote)
        let system = try await processor.captionVoices(mic: mic, remote: remote, mode: .systemOnly, turns: [turns[3]])
        #expect(system?.first?.speaker != .me)
        #expect(await pipeline.voiceprints.user()?.embeddings.count == 1)
    }

    @Test func microphoneRechecksAnEarlyMissWithoutLosingAConfirmedIdentity() async throws {
        struct GrowingVoice: RecordingVoiceprintFactory {
            let dimensions = 2
            func makeRecordingEmbedder() -> any SpeakerEmbedder { self }
            func embeddings(track: URL, segments: [Diarization.Segment]) async throws -> [ClusterID: [Embedding]] {
                let segment = try #require(segments.first)
                let match = segment.range.duration >= (segment.range.start == 0 ? 3 : 5)
                return [segment.cluster: [Embedding(match ? [1, 0] : [0.6, 0.8])]]
            }
        }
        let session = TwoVoiceSession(turns: [.me: [("S2", 0, 4), ("S3", 5, 10), ("S1", 10, 12)],
                                              .remote: [("S1", 13, 16)]],
                                      brief: [ClusterID("S1"): [Embedding([1, 0])],
                                              ClusterID("S2"): [Embedding([0.6, 0.8])],
                                              ClusterID("S3"): [Embedding([0.6, 0.8])]])
        let (processor, mic, remote) = try await processor(session: session, embedder: GrowingVoice())
        let pipeline = try #require(await processor.pipeline)
        try await pipeline.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0])])
        func hear(_ second: Int, start: Int = 0, mode: RecordingMode = .inPerson, settled: Bool = false) async throws -> LiveTranscriptLine.Speaker? {
            try WAVFormat.write(WAVAudio(sampleRate: 16_000, samples: Array(repeating: 500, count: second * 16_000)), to: mic)
            let turn = LiveCaptions.Turn(id: start, source: "voice-\(start)",
                                         range: .init(start: Double(start), end: Double(second)), settled: settled)
            return try await processor.captionVoices(mic: mic, remote: remote, mode: mode, turns: [turn])?.first?.speaker
        }
        #expect(try await hear(2) == nil)
        #expect(try await hear(3) == .me)
        #expect(try await hear(4) == .me)
        #expect(try await hear(7, start: 5) == nil)
        #expect(try await hear(8, start: 5) == nil)
        #expect(try await hear(9, start: 5) == nil)
        #expect(try await hear(10, start: 5) == .me)
        #expect(try await hear(12, start: 10, settled: true) != nil)
        #expect(try await hear(16, start: 13, mode: .systemOnly) != .me)
    }

    @Test func scratchWriteFailureDoesNotDisableIndependentSpeakerPreview() async throws {
        let session = TwoVoiceSession(turns: [.remote: [("S1", 0, 2)]])
        let (processor, mic, remote) = try await processor(session: session)
        // A file in place of the scratch directory makes the batch write fail deterministically.
        try Data().write(to: mic.deletingLastPathComponent().appending(path: "spans"))
        await processor.append(mic: mic, remote: remote, range: 0..<16_000)
        let voices = try await processor.captionVoices(mic: mic, remote: remote, mode: .online)
        #expect(voices?.first?.speaker != nil)
        await processor.stopCheckpoints()
        #expect(try await processor.captionVoices(mic: mic, remote: remote, mode: .online) == nil)
    }

    @Test func speakerPreviewUsesTheFirstFlushAndReusesTheVoiceBeforeBatchRecognition() async throws {
        let session = TwoVoiceSession(turns: [.me: [("S1", 0, 1.8), ("S1", 2.1, 3.8), ("S2", 4.1, 6)]])
        let (processor, mic, remote) = try await processor(session: session)
        let pipeline = try #require(await processor.pipeline)
        try await pipeline.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0])])
        let time = Box(Self.t0.addingTimeInterval(2))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        func flush(_ seconds: Int) async throws {
            try WAVFormat.write(WAVAudio(sampleRate: 16_000, samples: Array(repeating: 500, count: seconds * 16_000)), to: mic)
            let result = try await processor.captionVoices(mic: mic, remote: remote, mode: .inPerson)
            transcript.previewVoices(try #require(result))
            #expect(try await processor.captionVoices(mic: mic, remote: remote, mode: .inPerson) == nil)
        }
        func rows() -> [LiveTranscript.Bubble] { transcript.conversationBubbles(from: captions, recognizing: true) }
        captions.receive(.final("第一句。"))
        #expect(rows().first?.speaker == nil)
        try await flush(2)
        #expect(rows().first?.speaker == .me)
        time.set(Self.t0.addingTimeInterval(2.5))
        captions.receive(.partial("第二句"))
        #expect(rows().map(\.speaker) == [.me, nil])
        time.set(Self.t0.addingTimeInterval(3.9))
        captions.receive(.final("第二句。"))
        try await flush(4)
        #expect(rows().map(\.text) == ["第一句。第二句。"])
        time.set(Self.t0.addingTimeInterval(6))
        captions.receive(.final("換人了。"))
        try await flush(6)
        #expect(rows().map(\.speaker) == [.me, .unnamed("caption-me-S2")])
        #expect(transcript.lines.isEmpty && transcript.shownUntil == 0)
        transcript.publish([.init(start: 0, end: 4, speaker: .me, text: "第一句。第二句。"),
                            .init(start: 4.1, end: 6, speaker: .person("Alex"), text: "換人了。")])
        #expect(rows().map(\.speaker) == [.me, .person("Alex")])
        await processor.finish()
    }

    @Test func mixedVoicesAndPausesDoNotBorrowTheLastSpeaker() {
        let time = Box(Self.t0.addingTimeInterval(2))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let mine = CaptionVoice(range: .init(start: 0, end: 1.9), speaker: .me, appearance: .init(key: "me"))
        let other = CaptionVoice(range: .init(start: 1.6, end: 2), speaker: .person("Alex"), appearance: .init(key: "alex"))
        transcript.previewVoices([mine, other])
        captions.receive(.final("同時說話"))
        #expect(transcript.pendingBubbles(from: captions).first?.speaker == nil)
        transcript.pause(at: time.get)
        time.set(Self.t0.addingTimeInterval(6))
        transcript.resume(at: time.get)
        time.set(Self.t0.addingTimeInterval(6.3))
        captions.receive(.partial("新的一句"))
        transcript.previewVoices([mine])
        #expect(transcript.pendingBubbles(from: captions).last?.speaker == nil)
    }

    @Test func aGrowingCaptionKeepsItsSpeakerWhileTheNextFlushIsPending() {
        let time = Box(Self.t0.addingTimeInterval(2))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let mine = CaptionVoice(range: .init(start: 0, end: 1.9), speaker: .me, appearance: .init(key: "me"))
        func rows() -> [LiveTranscript.Bubble] { transcript.conversationBubbles(from: captions, recognizing: true) }
        captions.receive(.partial("有嗎？沒有"))
        transcript.previewVoices([mine])
        #expect(rows().map(\.speaker) == [.me])
        time.set(Self.t0.addingTimeInterval(3.3))
        captions.receive(.partial("有嗎？沒有嗎？"))
        #expect(rows().map(\.speaker) == [.me])
        captions.receive(.final("有嗎？沒有嗎？"))
        transcript.previewVoices([])
        #expect(rows().map(\.speaker) == [.me])
        time.set(Self.t0.addingTimeInterval(6))
        captions.receive(.partial("換人"))
        #expect(rows().map(\.speaker) == [.me, nil])
        transcript.previewVoices([.init(range: .init(start: 5, end: 6), speaker: .person("Alex"), appearance: .init(key: "alex"))])
        #expect(rows().map(\.speaker) == [.me, .person("Alex")])
    }

    @Test func anEnrolledVoiceWaitsForEvidenceBeforeShowingAnUnnamedSpeaker() async throws {
        let (processor, _, _) = try await processor(session: TwoVoiceSession(turns: [:]))
        let pipeline = try #require(await processor.pipeline)
        try await pipeline.voiceprints.enrollUser(name: "Me", embeddings: [Embedding([1, 0])])
        let turn = Diarization.Segment(cluster: ClusterID("S1"), range: .init(start: 0, end: 0.8))
        let short = Diarization(segments: [turn], overlaps: [], embeddings: [:])
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let receipt = Self.t0.addingTimeInterval(1)
        let captions = LiveCaptions(now: { receipt })
        captions.receive(.final("測試測試。"))
        transcript.previewVoices(await pipeline.captionVoices(in: short, track: .me))
        #expect(transcript.pendingBubbles(from: captions).first?.speaker == nil)
        let weak = Diarization(segments: [turn], overlaps: [], embeddings: [:], briefEmbeddings: [turn.cluster: [Embedding([0, 1])]])
        transcript.previewVoices(await pipeline.captionVoices(in: weak, track: .me))
        #expect(transcript.pendingBubbles(from: captions).first?.speaker == nil)
        let known = Diarization(segments: [turn], overlaps: [], embeddings: [:], briefEmbeddings: [turn.cluster: [Embedding([1, 0])]])
        transcript.previewVoices(await pipeline.captionVoices(in: known, track: .me))
        #expect(transcript.pendingBubbles(from: captions).first?.speaker == .me)
        #expect(transcript.pendingBubbles(from: captions).first?.appearance?.isUser == true)
        transcript.previewVoices(await pipeline.captionVoices(in: short, track: .me))
        #expect(transcript.pendingBubbles(from: captions).first?.speaker == .me)
    }

    @Test func revisedShortCaptionDisappearsEvenWhenTheNextInterjectionIsAlreadyConfirmed() {
        let time = Box(Self.t0.addingTimeInterval(10))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let phrase = LiveTranscriptLine(start: 7, end: 9, speaker: .me, text: "有點詭異呢。")
        captions.receive(.partial("有點詭異餒。"))
        transcript.publish([phrase])
        #expect(transcript.pendingPartial(from: captions).isEmpty)
        transcript.publish([phrase, .init(start: 9.1, end: 9.6, speaker: .me, text: "啊？")])
        #expect(transcript.pendingPartial(from: captions).isEmpty)
        captions.receive(.final("有點詭異餒。"))
        #expect(transcript.pendingBubbles(from: captions).isEmpty)
        time.set(Self.t0.addingTimeInterval(11))
        captions.receive(.final("有點詭異餒。"))
        #expect(transcript.pendingCaptions(from: captions).map(\.id) == [1])
    }

    @Test func aShortPhraseAlreadyCoveredByTimeDoesNotConsumeTheNextRepetition() {
        let time = Box(Self.t0.addingTimeInterval(2))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.final("測試測試。"))
        transcript.publish([.init(start: 0, end: 2.1, speaker: .me, text: "測試測試。")])
        time.set(Self.t0.addingTimeInterval(3))
        captions.receive(.final("測試測試。"))
        #expect(transcript.pendingCaptions(from: captions).map(\.id) == [1])
    }

    @Test func liveSpeakersAppearWithinTheOpeningTwelveSeconds() async throws {
        struct OpeningPhrase: TranscriptionProvider {
            func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
                .unlabeled([TimedWord("哈囉，哈囉。", 1, 3)])
            }
        }
        let session = TwoVoiceSession(turns: [.me: [("S1", 1, 4)]])
        let (processor, mic, remote) = try await processor(session: session)
        let directory = mic.deletingLastPathComponent()
        try manifest.write(to: directory)
        let samples = (0..<(12 * 16_000)).map { Int16($0 < 16_000 ? 0 : ($0 % 80 < 40 ? 5000 : -5000)) }
        try WAVFormat.write(WAVAudio(sampleRate: 16_000, samples: samples), to: mic)
        let sink = Lines()
        let live = LiveTranscriber(mic: mic, remote: remote, chain: TranscriptionChain([.init(.cloud, OpeningPhrase())]),
                                   hints: [], scratch: directory.appending(path: "pieces"), processing: processor)
        await live.showTranscript { lines in sink.add(lines) }
        await live.advance()
        #expect(await live.transcribedSeconds > 0)
        #expect(await eventually { sink.latest?.count == 1 })
        await processor.finish()
    }

    @Test func confirmedEndingSpansSeveralLateCaptionsAndKeepsTheNextRepetition() {
        let time = Box(Self.t0.addingTimeInterval(7))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.partial("阿彌陀佛。阿彌陀"))
        time.set(Self.t0.addingTimeInterval(10))
        captions.receive(.final("阿彌陀佛。阿彌陀佛。要來"))
        captions.receive(.final("測試"))
        captions.receive(.partial("一下"))
        let spoken = "阿彌陀佛，阿彌陀佛，阿彌陀佛，阿彌陀佛。要來測試一下。"
        transcript.publish([.init(start: 0, end: 8, speaker: .me, text: String(spoken.dropLast(4))),
                            .init(start: 8, end: 9, speaker: .me, text: String(spoken.suffix(4)))])
        #expect(transcript.conversationBubbles(from: captions, recognizing: true).map(\.text) == [spoken])
        captions.receive(.final("一下"))
        time.set(Self.t0.addingTimeInterval(13))
        let more = "阿彌陀佛。阿彌陀佛。欸，為什麼它這個都會這樣？"
        captions.receive(.partial("。" + more))
        #expect(transcript.pendingCaptions(from: captions).isEmpty)
        #expect(transcript.pendingPartial(from: captions) == more)
        captions.receive(.final("。" + more))
        #expect(transcript.pendingBubbles(from: captions).map(\.text) == [more])
    }

    @Test func matchingTheWholeEndingTakesPrecedenceOverItsLastSixCharacters() {
        let time = Self.t0.addingTimeInterval(10)
        let captions = LiveCaptions(now: { time })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.final("佛。"))
        captions.receive(.final("要來測試一下"))
        captions.receive(.partial("要來測試一下。"))
        transcript.publish([.init(start: 0, end: 9, speaker: .me, text: "阿彌陀佛。要來測試一下。")])
        #expect(transcript.pendingCaptions(from: captions).isEmpty)
        #expect(transcript.pendingPartial(from: captions) == "要來測試一下。")
        captions.receive(.final("要來測試一下。"))
        #expect(transcript.pendingCaptions(from: captions).map(\.line.text) == ["要來測試一下。"])
    }

    @Test func attributedSpeechReplacesRevisedPartialAndLateFinalOnlyOnce() {
        let time = Box(Self.t0.addingTimeInterval(10))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let heard = "真的是在停止的話，要等十幾秒嗎？"
        captions.receive(.partial(heard))
        transcript.publish([.init(start: 6, end: 9, speaker: .me, text: "這種是在停止後要等十幾秒嗎？")], covered: 11)
        #expect(transcript.pendingBubbles(from: captions).isEmpty)
        captions.receive(.partial(heard + "還有下一題"))
        #expect(transcript.pendingPartial(from: captions) == "還有下一題")
        captions.receive(.final(heard))
        #expect(transcript.pendingCaptions(from: captions).isEmpty)
        time.set(Self.t0.addingTimeInterval(11))
        captions.receive(.partial(heard))
        #expect(transcript.pendingPartial(from: captions) == heard)
        captions.receive(.final(heard))
        #expect(transcript.pendingCaptions(from: captions).map(\.id) == [1])
    }

    @Test func shortPartialOnlyDisappearsIfAlreadyHeardBeforeAttribution() {
        let time = Box(Self.t0.addingTimeInterval(8))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.partial("好了"))
        transcript.publish([.init(start: 7, end: 9, speaker: .me, text: "好了。")])
        #expect(transcript.pendingPartial(from: captions).isEmpty)
        time.set(Self.t0.addingTimeInterval(10))
        captions.receive(.final("好了"))
        #expect(transcript.pendingBubbles(from: captions).isEmpty)
        captions.receive(.partial("好了"))
        #expect(transcript.pendingPartial(from: captions) == "好了")
    }

    @Test func aDifferentQuestionWithTheSameEndingStaysVisible() {
        let time = Self.t0.addingTimeInterval(10)
        let captions = LiveCaptions(now: { time })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.publish([.init(start: 6, end: 9, speaker: .me, text: "這種是在停止後要等十幾秒嗎？")], covered: 11)
        captions.receive(.final("重新啟動電腦也要等十幾秒嗎？"))
        #expect(transcript.pendingCaptions(from: captions).count == 1)
    }

    @Test func delayedRemoteCaptionsYieldToNamedTextAndKeepOnlyTheUnconfirmedTail() {
        let time = Box(Self.t0.addingTimeInterval(29))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        captions.receive(.final("The library opens at nine."))
        time.set(Self.t0.addingTimeInterval(60))
        transcript.publish([.init(start: 5, end: 26, speaker: .person("Alex Chen"),
                                  text: "The library opens at nine. We have twenty seats available.")],
                           captionsAreRemote: true)
        #expect(transcript.pendingCaptions(from: captions).isEmpty)
        captions.receive(.final("We have twenty seats available. Who will handle the waiting list?"))
        #expect(transcript.pendingCaptions(from: captions).map(\.line.text) == ["Who will handle the waiting list?"])
        transcript.publish([.init(start: 5, end: 26, speaker: .person("Alex Chen"),
                                  text: "The library opens at nine. We have twenty seats available. Who"),
                            .init(start: 27, end: 35, speaker: .person("Alex Chen"), text: "will handle the waiting list?")],
                           captionsAreRemote: true)
        #expect(transcript.pendingCaptions(from: captions).isEmpty)
    }

    @Test func oneAttributedSentenceCannotConsumeTwoIdenticalCaptions() {
        let time = Box(Self.t0.addingTimeInterval(22))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        let phrase = "Please send the list."
        captions.receive(.final(phrase))
        time.set(Self.t0.addingTimeInterval(25))
        captions.receive(.final(phrase))
        transcript.publish([.init(start: 12, end: 20, speaker: .person("Alex Chen"), text: phrase)],
                           captionsAreRemote: true)
        #expect(transcript.pendingCaptions(from: captions).map(\.id) == [1])
    }

    @Test func pausedTimeDoesNotCountAsRecordedTime() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.pause(at: Self.t0.addingTimeInterval(20))
        transcript.resume(at: Self.t0.addingTimeInterval(80))
        // 30 s of audio = 20 s before the pause + 10 s after it: wall-clock 90 s.
        transcript.publish([.init(start: 1, end: 30, speaker: .me, text: "甲")])
        let segments = [segment(0, "暫停前", 15, 19), segment(1, "恢復後舊", 82, 89), segment(2, "恢復後新", 85, 95)]
        #expect(transcript.provisional(segments: segments, partial: "") == "恢復後新")
        // Still paused: the boundary cannot move past the pause.
        transcript.pause(at: Self.t0.addingTimeInterval(100))
        transcript.publish([.init(start: 50, end: 60, speaker: .me, text: "乙")])
        #expect(transcript.provisional(segments: [segment(0, "x", 90, 99)], partial: "") == "")
    }

    @Test func withoutCaptionsThereIsNoTail() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        #expect(transcript.provisional(segments: [], partial: "") == "")
        #expect(transcript.provisional(from: LiveCaptions()) == "")
    }

    @Test func clearingTakesTheBoundaryAway() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.publish([.init(start: 1, end: 40, speaker: .me, text: "甲")])
        transcript.clear()
        #expect(transcript.lines.isEmpty && transcript.shownUntil == 0)
    }

    private func marked(_ id: Int, _ text: String, _ started: Double, _ ended: Double, _ marks: [(Double, Int)]) -> LiveCaptions.Segment {
        .init(id: id, text: text, started: Self.t0.addingTimeInterval(started), ended: Self.t0.addingTimeInterval(ended),
              marks: marks.map { .init(time: Self.t0.addingTimeInterval($0.0), count: $0.1) })
    }

    @Test func aLongPartialLosesItsSettledPrefixButKeepsASmallOverlap() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.publish([.init(start: 1, end: 17, speaker: .me, text: "甲")])
        let text = "零一二三四五六七八九十甲乙丙丁戊己庚辛壬癸"
        let marks = [LiveCaptions.Mark(time: Self.t0.addingTimeInterval(5), count: 5),
                     .init(time: Self.t0.addingTimeInterval(16), count: 10),
                     .init(time: Self.t0.addingTimeInterval(18), count: 15),
                     .init(time: Self.t0.addingTimeInterval(25), count: 20)]
        #expect(transcript.provisional(segments: [], partial: text, partialMarks: marks) == "六七八九十甲乙丙丁戊己庚辛壬癸")
    }

    @Test func aLongFinalizedSegmentStraddlingTheBoundaryIsCutLikewise() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.publish([.init(start: 1, end: 17, speaker: .me, text: "甲")])
        let long = marked(0, "零一二三四五六七八九十甲乙丙丁戊己庚辛壬癸", 0, 25, [(5, 5), (16, 10), (25, 20)])
        let old = marked(1, "更早", 0, 10, [(10, 2)])
        let fresh = marked(2, "新", 20, 22, [(22, 1)])
        #expect(transcript.provisional(segments: [old, long, fresh], partial: "") == "六七八九十甲乙丙丁戊己庚辛壬癸新")
    }

    @Test func segmentsWithoutMarksKeepTheWholeSegmentRule() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        transcript.publish([.init(start: 1, end: 17, speaker: .me, text: "甲")])
        let straddling = segment(0, "跨界整段", 5, 25)
        #expect(transcript.provisional(segments: [straddling], partial: "") == "跨界整段")
    }

    @Test func wordsBeforeTheSettledAudioThatNoLineShowsStayInTheTail() {
        let transcript = LiveTranscript()
        transcript.begin(at: Self.t0)
        // The audio is settled to 40 s, but the open last utterance (17 s on) is in no line yet.
        transcript.publish([.init(start: 1, end: 17, speaker: .me, text: "這個誰可以負責")])
        let missing = segment(0, "我可以先做一個初版", 18, 25)
        #expect(transcript.provisional(segments: [segment(1, "舊的", 2, 16), missing], partial: "") == "我可以先做一個初版")
    }
}
