import Foundation
import MM2TCore
import MM2TSystem
import Testing
@testable import MM2TApp

private actor TwoVoiceSession: StreamingDiarizationSession {
    private var samples: [Track: Int] = [:]
    /// Speaker turns on the track that holds the words.
    let turns: [Track: [(String, Double, Double)]]
    init(turns: [Track: [(String, Double, Double)]]) { self.turns = turns }
    func append(samples: [Float], track: Track) { self.samples[track, default: 0] += samples.count }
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
    private func processor(session: TwoVoiceSession) async throws -> (LiveRecordingProcessor, URL, URL) {
        let world = try World()
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        guard case .ready(let pipeline) = try setup.build(world.app.settings.settings) else { throw SetupFailure() }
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
        #expect(transcript.conversationLines.first?.speaker == .me)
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
        let moving = try #require(LiveTranscript.attributionTransition(from: before, to: after))
        #expect(moving.map(\.text) == ["怎麼說，它怎麼會變成一段一段？"])
        #expect(moving.first?.speaker == .me)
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
        let moving = try #require(LiveTranscript.attributionTransition(from: before, to: after))
        #expect(moving.map(\.speaker) == [.me, nil])
        #expect(moving.map(\.text) == ["第一段", "下一段"])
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
