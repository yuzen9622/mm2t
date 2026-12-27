import Foundation
import MM2TCore
@testable import MM2TProviders
import Testing
@testable import MM2TApp

private final class ClockSession: RotatingCaptionSession {
    enum Outcome: Sendable { case success, closing, unknown }
    let (events, replies) = AsyncThrowingStream.makeStream(of: StreamingTranscriptEvent.self)
    let sent = Box<[[Float]]>([])
    let result = Gate<Outcome>()
    let attempted = Box(false)
    let closed = Box(false)

    func send(_ samples: [Float]) async throws {
        attempted.set(true)
        switch await result.wait() {
        case .success: sent.update { $0.append(samples) }
        case .closing: throw CaptionSessionClosing()
        case .unknown: throw URLError(.timedOut)
        }
    }
    func close() async { closed.set(true); replies.finish() }
}

private final class ClockProvider: StreamingTranscriptionProvider {
    let sessions = Box<[ClockSession]>([])
    let requests = Box<[StreamingTranscriptionRequest]>([])
    let opening = Gate<Bool>()
    let heldFirst: Bool
    init(heldFirst: Bool = false) { self.heldFirst = heldFirst }
    func open(_ request: StreamingTranscriptionRequest) async throws -> any StreamingTranscriptionSession {
        let session = ClockSession()
        requests.update { $0.append(request) }
        sessions.update { $0.append(session) }
        if heldFirst, sessions.get.first === session { _ = await opening.wait() }
        return session
    }
}

@MainActor
@Suite struct CaptionTimelineTests {
    private let rate = 16_000
    private func packet(_ start: Int, _ n: Int, _ value: Float = 0.1) -> CaptionAudioChunk {
        .init(start: start, samples: .init(repeating: value, count: n))
    }
    private func word(_ start: Double, _ end: Double, _ text: String = "好", _ speaker: String = "A") -> CaptionSpan {
        .init(text: text, range: .init(start: start, end: end), speaker: speaker)
    }
    private func open(_ provider: ClockProvider, _ captions: LiveCaptions, start: Int = 0, grace: Duration = .seconds(5)) async -> CaptionStream {
        let stream = CaptionStream(provider: provider, languageCode: nil, hints: [], captions: captions,
                                   closeGrace: grace, sleep: { _ in })
        await stream.start(audio: AsyncStream { $0.finish() }, sampleRate: rate, expectedStart: start)
        #expect(await eventually { !provider.sessions.get.isEmpty && (provider.heldFirst || captions.status == .live) })
        return stream
    }

    @Test func fixedVectorsIncludePaddingReplayBoundsAndOverflow() {
        var map = CaptionTimeline()
        let firstRun = map.append(start: 0, count: 64_000)
        #expect(firstRun)
        let pad = map.append(start: nil, count: 8_000)
        #expect(pad)
        let secondRun = map.append(start: 96_000, count: 64_000)
        #expect(secondRun)
        for (wire, file): (Int, Int?) in [(3999,3999), (4000,nil), (4499,nil), (4500,6000), (4700,6200), (8499,9999)] {
            #expect(map.position(wire * 16) == file.map { $0 * 16 })
        }
        #expect(map.ranges(from: 62_400, to: 64_000) == [62_400..<64_000])
        #expect(map.ranges(from: 64_000, to: 72_000) == [])
        #expect(map.ranges(from: 62_400, to: 75_200) == [62_400..<64_000, 96_000..<99_200])
        #expect(map.position(-1) == nil)
        #expect(map.position(map.wireEnd) == nil)
        #expect(map.ranges(from: 100, to: 99) == nil)
        #expect(map.ranges(from: 100, to: Int.max) == nil)
        let invalidStart = !map.append(start: Int.max, count: 1)
        #expect(invalidStart)
        let invalidLength = !map.append(start: 0, count: Int.max)
        #expect(invalidLength)
        #expect(CaptionTimeline.frame(.infinity, rate: rate) == nil)
        #expect(CaptionTimeline.frame(-1, rate: rate) == nil)
        #expect(CaptionTimeline.frame(.greatestFiniteMagnitude, rate: rate) == nil)
        #expect(map.map(word(3.9, 4.7), rate: rate, unavailable: [])?.eligibleForVoiceMatch == false)
        #expect(map.map(word(4.1, 4.2), rate: rate, unavailable: []) == nil)
        #expect(map.map(word(3, 3), rate: rate, unavailable: [])?.eligibleForVoiceMatch == false)
        var replay = CaptionTimeline()
        for first in [5, 5, 6] { replay.append(start: first * rate, count: rate) }
        #expect([100,1100,2100].map { replay.position($0 * 16) } == [81_600,81_600,97_600])
        #expect(replay.ranges(from: 1600, to: 4800) == [81_600..<84_800])
        #expect(replay.ranges(from: 17_600, to: 20_800) == [81_600..<84_800])
        var gap = CaptionTimeline()
        gap.append(start: 0, count: 20 * rate)
        gap.append(start: 25 * rate, count: 35 * rate)
        #expect([18,20,23,53].map { gap.position($0 * rate) } == [18,25,28,58].map { $0 * rate })
        #expect(gap.ranges(from: 19_900 * 16, to: 20_100 * 16) == [318_400..<320_000,400_000..<401_600])
        #expect(gap.ranges(from: 54_900 * 16, to: 55_000 * 16) == [958_400..<960_000])
        var rotation = CaptionTimeline()
        rotation.append(start: 21 * rate, count: 15 * rate)
        #expect([0,1,7].map { rotation.position($0 * rate) } == [21,22,28].map { $0 * rate })
        #expect(rotation.ranges(from: 0, to: 15 * rate) == [336_000..<576_000])
    }

    @Test(arguments: [false, true])
    func droppedFiveSecondsPreservePositionsAcrossConnections(rotate: Bool) async throws {
        let provider = ClockProvider(), live = LiveCaptions()
        let stream = await open(provider, live)
        let first = try #require(provider.sessions.get.first)
        await first.result.open(.success)
        for second in 0..<20 { await stream.feed(packet(second * rate, rate)) }
        if rotate {
            await first.close()
            #expect(await eventually { provider.sessions.get.count == 2 && live.status == .live })
        }
        let active = try #require(provider.sessions.get.last)
        await active.result.open(.success)
        for second in 25..<60 { await stream.feed(packet(second * rate, rate)) }
        let offset: Double = rotate ? 20 : 0
        active.replies.yield(.timed(final: [word(23-offset,23.2-offset), word(53-offset,53.2-offset)], partial: []))
        #expect(await eventually { live.segments.count == 2 })
        #expect(live.segments.compactMap { $0.span?.range.start } == [28,58])
        #expect(await stream.coverage.missing == IndexSet(integersIn: 320_000..<400_000))
        #expect(await stream.coverage.submitted.count == 55 * rate)
        #expect(await stream.coverage.comparedFinalWords == 2)
        #expect(await stream.coverage.shiftedFinalWords == 2)
        await stream.stop()
    }

    @Test func delayedFirstGrantUsesRetainedAudioNotTheRequestedOffset() async throws {
        let p = ClockProvider(heldFirst: true), live = LiveCaptions()
        let stream = await open(p, live, start: 20 * rate)
        let line = try #require(p.sessions.get.first)
        await stream.feed(packet(20 * rate, 16 * rate))
        await line.result.open(.success)
        await p.opening.open(true)
        #expect(await eventually { line.sent.get.count == 60 })
        #expect(p.requests.get.first?.recordingOffsetMs == 20_000)
        line.replies.yield(.timed(final: [word(0, 0.1)], partial: []))
        #expect(await eventually { live.segments.first?.span?.range.start == 21 })
        #expect(await stream.coverage.missing == IndexSet(integersIn: 320_000..<336_000))
        await stream.stop()
    }

    @Test(arguments: [0, 10])
    func requestedStartDistinguishesLateJoinFromDisabledTime(start: Int) async throws {
        let p = ClockProvider(), live = LiveCaptions()
        let stream = await open(p, live, start: start * rate)
        let line = try #require(p.sessions.get.first)
        await line.result.open(.success)
        await stream.feed(packet(max(1,start) * rate, rate))
        #expect(await stream.coverage.missing.count == (start == 0 ? rate : 0))
        let frame = (max(1,start)+1) * rate
        await stream.feed(packet(frame, 640))
        await stream.stop(snapshot: .init(end: frame + 800))
        #expect(await stream.coverage.missing.contains(integersIn: frame..<(frame + 800)))
        #expect(live.status == .off && live.segments.isEmpty)
    }

    @Test(arguments: [false, true])
    func refusedFirstPacketRestoresOriginalPositionsEvenAfterRotation(rotateFirst: Bool) async throws {
        let provider = ClockProvider(), live = LiveCaptions()
        let stream = await open(provider, live)
        let first = try #require(provider.sessions.get.first)
        let blocked = Task { await stream.feed(packet(0, 1600, 0)) }
        #expect(await eventually { first.attempted.get })
        for i in 1...160 { await stream.feed(packet(i * 1600, 1600, Float(i))) }
        #expect(await stream.queuedFrames == 240_000)
        if rotateFirst {
            await first.close()
            #expect(await eventually { provider.sessions.get.count == 2 && live.status == .live })
            #expect(provider.sessions.get.last?.attempted.get == false)
        }
        await first.result.open(.closing)
        if !rotateFirst { await blocked.value; await first.close() }
        #expect(await eventually { provider.sessions.get.count == 2 })
        let second = try #require(provider.sessions.get.last)
        await second.result.open(.success)
        await blocked.value
        #expect(await eventually { second.sent.get.count == 60 })
        let sentSamples = second.sent.get.flatMap { $0 }
        let expectedSamples: [Float] = (11...160).flatMap { Array(repeating: Float($0), count: 1600) }
        #expect(sentSamples == expectedSamples)
        #expect(await stream.coverage.missing == IndexSet(integersIn: 0..<17_600))
        #expect(await stream.coverage.uncertain.isEmpty)
        await stream.stop()
    }

    @Test(arguments: [ClockSession.Outcome.success, .closing, .unknown])
    private func earlyWordWaitsForSendAndNeverReplaysContradictoryEvidence(outcome: ClockSession.Outcome) async throws {
        let p = ClockProvider(), live = LiveCaptions()
        var callbacks = 0
        live.onFinalized = { _ in callbacks += 1 }
        let stream = await open(p, live)
        let line = try #require(p.sessions.get.first)
        await stream.feed(packet(0, 800))
        let blocked = Task { await stream.feed(packet(800, 800)) }
        #expect(await eventually { line.attempted.get })
        line.replies.yield(.timed(final: [word(0,0.1)], partial: []))
        for _ in 0..<1000 {
            if await stream.bufferedResponses == 1 { break }
            await Task.yield()
        }
        #expect(await stream.bufferedResponses == 1)
        #expect(live.segments.isEmpty && callbacks == 0)
        await line.result.open(outcome)
        await blocked.value
        #expect(live.segments.map(\.text) == ["好"])
        #expect(callbacks == (outcome == .success ? 1 : 0))
        #expect(await stream.queuedFrames == 0)
        #expect(await stream.coverage.uncertain.count == (outcome == .success ? 0 : 1600))
        #expect(live.timedTurns.count == (outcome == .success ? 1 : 0))
        await stream.stop()
    }

    @Test func pauseDuringOpeningAndStopWithSendOutstandingCannotReviveOldWords() async throws {
        let p = ClockProvider(heldFirst: true), live = LiveCaptions()
        let stream = await open(p, live)
        let stale = try #require(p.sessions.get.first)
        await stream.pause()
        await stream.resume()
        #expect(await eventually { p.sessions.get.count == 2 && live.status == .live })
        await p.opening.open(true)
        #expect(await eventually { stale.closed.get })
        let next = try #require(p.sessions.get.last)
        let blocked = Task { await stream.feed(packet(0,1600)) }
        #expect(await eventually { next.attempted.get })
        await stream.stop()
        await next.result.open(.success)
        next.replies.yield(.final("舊訊息"))
        await blocked.value
        #expect(await stream.coverage.uncertain == IndexSet(integersIn: 0..<1600))
        #expect(live.segments.isEmpty && live.status == .off)
    }

    @Test func onlyConfirmedUniqueCurrentWordsReachCollaboration() {
        let live = LiveCaptions()
        var calls: [String] = []
        live.onFinalized = { calls.append($0.text) }
        live.set(.live)
        let a = word(1,1.2), b = word(2,2.2)
        live.receive(.timed(final: [a], partial: [a,b]), session: 1)
        #expect(live.partial == "好")
        live.receive(.timed(final: [a,b], partial: []), session: 2)
        live.receive(.partial("現在"))
        live.receive(.timed(final: [word(0.3,0.6,"前句"),a], partial: []), session: 1, historical: true)
        #expect(live.partial == "現在")
        #expect(live.segments.map(\.text) == ["前句","好","好"])
        live.set(.reconnecting)
        #expect(live.segments.last?.confirmed == false)
        #expect(calls == ["好","好"])
    }

    @Test func gapInsideOneWordCannotBorrowEitherVoice() async throws {
        let p = ClockProvider(), live = LiveCaptions()
        let stream = await open(p, live)
        let line = try #require(p.sessions.get.first)
        await line.result.open(.success)
        await stream.feed(packet(0,1600))
        await stream.feed(packet(3200,1600))
        line.replies.yield(.timed(final: [word(0.05,0.15,"收到")], partial: []))
        #expect(await eventually { live.segments.count == 1 })
        let segment = try #require(live.segments.first)
        #expect(segment.span?.sourceRanges == [.init(start: 0.05,end: 0.1), .init(start: 0.2,end: 0.25)])
        #expect(!segment.confirmed && live.timedTurns.isEmpty)
        let transcript = LiveTranscript()
        transcript.begin()
        transcript.previewVoices([.init(range: .init(start: 0,end: 1), speaker: .me, appearance: .me)])
        #expect(transcript.conversationBubbles(from: live, recognizing: true).first?.speaker == nil)
        await stream.stop()
    }

    @Test func firstFailedSendOnlyMarksItsOwnRangeAsUncertain() async throws {
        let p = ClockProvider(), live = LiveCaptions()
        let stream = await open(p, live)
        let first = try #require(p.sessions.get.first)
        await stream.feed(packet(0, 800))
        let blocked = Task { await stream.feed(packet(800, 800)) }
        #expect(await eventually { first.attempted.get })
        await stream.feed(packet(1600, 3200))
        await first.result.open(.unknown)
        await blocked.value
        #expect(await eventually { p.sessions.get.count == 2 })
        let next = try #require(p.sessions.get.last)
        await next.result.open(.success)
        #expect(await eventually { next.sent.get.first?.count == 3200 })
        next.replies.yield(.timed(final: [word(0,0.1)], partial: []))
        #expect(await eventually { live.segments.first?.span?.range.start == 0.1 })
        #expect(await stream.coverage.uncertain == IndexSet(integersIn: 0..<1600))
        #expect(await stream.coverage.missing.isEmpty)
        await stream.stop()
    }

    @Test func expiredSenderCannotStealNewConnectionOrModifyCoverage() async throws {
        let p = ClockProvider(), live = LiveCaptions()
        let stream = await open(p, live, grace: .milliseconds(20))
        let first = try #require(p.sessions.get.first)
        let blocked = Task { await stream.feed(packet(0, 1600)) }
        #expect(await eventually { first.attempted.get })
        await stream.feed(packet(1600, 1600, 0.2))
        await first.close()
        #expect(await eventually { p.sessions.get.count == 2 })
        let next = try #require(p.sessions.get.last)
        await next.result.open(.success)
        #expect(await eventually { next.sent.get.count == 1 })
        await first.result.open(.closing)
        await blocked.value
        #expect(next.sent.get == [packet(1600,1600,0.2).samples])
        #expect(await stream.coverage.uncertain == IndexSet(integersIn: 0..<1600))
        #expect(await stream.coverage.submitted == IndexSet(integersIn: 1600..<3200))
        await stream.stop()
    }

    @Test func backfillWhileOpeningAndSourceOverlapDoNotSendTwice() async throws {
        let p = ClockProvider(heldFirst: true), live = LiveCaptions()
        let stream = await open(p, live, start: 20 * rate)
        let first = try #require(p.sessions.get.first)
        await stream.feed(packet(20 * rate, 5 * rate))
        await stream.feed(packet(20 * rate, 5 * rate))
        await stream.feed(packet(24 * rate, rate, 0.5))
        #expect(await stream.queuedFrames == 80_000)
        await first.result.open(.success)
        await p.opening.open(true)
        #expect(await eventually { first.sent.get.count == 20 })
        await stream.feed(packet(25 * rate, 4 * rate))
        first.replies.yield(.timed(final: [word(2,2.1,"火車"),word(8,8.1,"海洋")], partial: []))
        #expect(await eventually { live.segments.count == 2 })
        #expect(live.segments.compactMap { $0.span?.range.start } == [22,28])
        #expect(first.sent.get.flatMap { $0 }.count == 9 * rate)
        #expect(await stream.coverage.missing.isEmpty)
        #expect(await stream.coverage.conflicting == IndexSet(integersIn: (24 * rate)..<(25 * rate)))
        await stream.stop()
    }

    @Test func groupingCannotBridgeEvenAShortSourceHoleOrDevicePadding() async throws {
        let p = ClockProvider(), live = LiveCaptions()
        let stream = await open(p, live)
        let first = try #require(p.sessions.get.first)
        await first.result.open(.success)
        await stream.feed(packet(0,800))
        await stream.feed(packet(1600,1600))
        await stream.feed(.init(start: 3200, samples: packet(3200,1600).samples, unavailable: .init(integersIn: 3200..<4800)))
        #expect(first.sent.get.map(\.count) == [800,1600,1600])
        first.replies.yield(.timed(final: [word(0,0.05,"前"), word(0.05,0.15,"後"), word(0.15,0.25,"缺音")], partial: []))
        #expect(await eventually { live.segments.count == 3 })
        #expect(live.timedTurns.map(\.range) == [.init(start: 0, end: 0.05), .init(start: 0.1, end: 0.2)])
        #expect(live.segments.last?.confirmed == false)
        await stream.stop()
    }

    @Test func replayWithFinerTokensOnAnotherConnectionDoesNotRepeatTheSuffix() {
        let live = LiveCaptions()
        var calls: [String] = []
        live.onFinalized = { calls.append($0.text) }
        live.receive(.timed(final: [word(1, 2, "先說重點")], partial: []), session: 1)
        live.receive(.timed(final: [word(1, 1.5, "先說"), word(1.5, 2, "重點")], partial: []), session: 2)
        #expect(calls == ["先說重點"])
        #expect(live.segments.map(\.text) == calls)
    }

    @Test func retokenizedPrefixKeepsOnlyNewTextAndTranslatesConfirmedLinesOnce() async {
        let harness = LiveTranslationTests.Harness(target: .english)
        let live = harness.captions
        var calls: [String] = []
        live.onFinalized = { calls.append($0.text) }
        live.receive(.timed(final: [word(1,1.5,"先說")], partial: []), session: 1)
        live.receive(.timed(final: [word(1,1.5,"先說")], partial: []), session: 2)
        live.receive(.timed(final: [word(1,2,"先說重點")], partial: []), session: 2)
        live.receive(.timed(final: [word(1,2,"先說重點")], partial: []), session: 2)
        #expect(calls == ["先說","重點"])
        #expect(await eventually { harness.translator.calls.get.count == 2 })
        #expect(live.segments.map(\.text) == ["先說","重點"])
    }

    @Test func sourceDropNoticeAndIndexJumpAreCountedOnceAtStop() async throws {
        let p = ClockProvider(), live = LiveCaptions()
        let stream = await open(p, live)
        let first = try #require(p.sessions.get.first)
        await first.result.open(.success)
        await stream.feed(packet(16_000, 1600))
        var snapshot = CaptionSourceSnapshot(end: 18_400)
        snapshot.dropped = IndexSet(integersIn: 0..<16_000)
        await stream.freeze()
        await stream.stop(snapshot: snapshot)
        #expect(await stream.coverage.missing.count == 16_800)
        #expect(await stream.coverage.submitted == IndexSet(integersIn: 16_000..<17_600))
    }
}

extension CaptionTimelineTests {
    @Test func unknownPartialAndMixedFinalsCannotBorrowTheReceiptTimeVoice() {
        let start = Date().addingTimeInterval(-15)
        let captions = LiveCaptions(now: { start.addingTimeInterval(12) })
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin(at: start)
        transcript.previewVoices([.init(range: .init(start:11, end:12.2), speaker:.me, appearance:.me)])
        var unknown = word(-1, -1, "未知時間")
        unknown.eligibleForVoiceMatch = false
        captions.receive(.timed(final: [], partial: [unknown]), session: 1)
        let partial = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(partial.map(\.text) == ["未知時間"])
        #expect(partial.first?.speaker == nil)
        captions.receive(.timed(final: [unknown], partial: []), session: 1)
        var remote = word(0, 1, "先前的遠端聲音")
        remote.sourceRanges = [remote.range]
        captions.receive(.timed(final: [remote], partial: []), session: 1)
        let rows = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(rows.map(\.text) == ["未知時間", "先前的遠端聲音"])
        #expect(rows.allSatisfy { $0.speaker == nil })
    }

    @Test(arguments: [true, false])
    func sourcePaddingBetweenValidWordsSeparatesVoiceSamples(sameReply: Bool) throws {
        var clock = CaptionTimeline()
        clock.append(start: 0, count: rate)
        let live = LiveCaptions()
        live.set(.live)
        // A short gap also exercises the sub-250 ms merge across different replies.
        for end in [0.3, 0.5] {
            live.clear()
            live.set(.live)
            let padding = IndexSet(integersIn: 3200..<Int(end * Double(rate)))
            let a = try #require(clock.map(word(0, 0.2), rate: rate, unavailable: padding))
            let b = try #require(clock.map(word(end, 0.8), rate: rate, unavailable: padding))
            if sameReply { live.receive(.timed(final:[a,b], partial:[]), session:1) }
            else {
                live.receive(.timed(final:[a], partial:[]), session:1)
                live.receive(.timed(final:[b], partial:[]), session:1)
            }
            #expect(live.timedTurns.map(\.range) == [a.range, b.range])
        }
    }
}
