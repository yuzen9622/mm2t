import Foundation
import MM2TCore
import MM2TProviders
import Testing
@testable import MM2TApp

@MainActor @Suite struct LiveGuidanceTests {
    let guidance = LiveGuidance()
    let model = FakeLLM()
    let mine = LiveTranscriptLine(start: 0, speaker: .me, text: "What is the rollout plan?")
    let theirs = LiveTranscriptLine(start: 3, speaker: .person("Alice"), text: "Can we include the third office?")
    let reply = #"{"index":1,"kind":"reply","title":"Third office","suggestion":"When would that office need to join?"}"#

    @Test func exhaustedPlanShowsTheProviderReasonUntilAnExplicitRetry() async {
        let failure = ProviderError(.mm2tPlan, .aiQuotaExceeded(.asks))
        await guidance.refresh([theirs]) { throw failure }
        await guidance.refresh([theirs, mine]) { .ready(model) }
        #expect(guidance.providerError == failure)
        #expect(model.answerInputs.get.isEmpty)
        guidance.allowRetry()
        model.answerChunks.set(["[]"])
        await guidance.refresh([theirs, mine]) { .ready(model) }
        #expect(guidance.status == .ready && guidance.providerError == nil)
    }

    @Test func groundsCardsInOtherParticipantsActualWordsAndSkipsRepeatRequests() async throws {
        model.answerChunks.set(["[", reply, ",", reply, ",", reply.replacingOccurrences(of: "index\":1", with: "index\":0"), "]"])
        await guidance.refresh([mine, theirs]) { .ready(model) }
        let card = try #require(guidance.cards.first)
        #expect(guidance.cards.count == 1)
        #expect(card.source == theirs && card.kind == .reply)
        #expect(!model.answerInputs.get[0].contains("Alice"))
        await guidance.refresh([mine, theirs]) { .ready(model) }
        #expect(model.answerInputs.get.count == 1)
        await guidance.refresh([mine]) { .ready(model) }
        #expect(guidance.cards.isEmpty && guidance.status == .waiting)
    }

    @Test func stoppingDuringARequestDropsEvenALateAnswer() async {
        let gate = Gate<Bool>()
        model.holds.set(["answer": gate])
        model.answerChunks.set(["[", reply, "]"])
        let loading = Task { await guidance.refresh([mine, theirs]) { .ready(model) } }
        #expect(await eventually { !model.answerInputs.get.isEmpty })
        guidance.reset()
        await gate.open(true)
        await loading.value
        #expect(guidance.cards.isEmpty && guidance.status == .waiting)
    }

    @Test func aRevisedSpeakerInvalidatesAPendingReply() async {
        let gate = Gate<Bool>()
        model.holds.set(["answer": gate])
        model.answerChunks.set(["[", reply, "]"])
        let loading = Task { await guidance.refresh([mine, theirs]) { .ready(model) } }
        #expect(await eventually { !model.answerInputs.get.isEmpty })
        let corrected = LiveTranscriptLine(start: theirs.start, speaker: .me, text: theirs.text)
        await guidance.refresh([mine, corrected]) { .ready(model) }
        await gate.open(true)
        await loading.value
        #expect(guidance.cards.isEmpty && guidance.status == .waiting)
        #expect(model.answerInputs.get.count == 1)
    }

    @Test func canRetryAfterConfigurationOrResponseFailure() async {
        await guidance.refresh([theirs]) { .needsSetup([]) }
        #expect(guidance.status == .needsModel)
        model.answerChunks.set(["Invalid JSON"])
        await guidance.refresh([theirs]) { .ready(model) }
        #expect(guidance.status == .failed)
        model.answerChunks.set(["[]"])
        await guidance.refresh([theirs]) { .ready(model) }
        #expect(guidance.status == .ready && guidance.cards.isEmpty)
    }

    @Test func captionOnlySessionsKeepTheSegmentIdentityAndExcludeSettledWords() {
        let time = Box(Date(timeIntervalSince1970: 100))
        let captions = LiveCaptions(now: { time.get })
        let transcript = LiveTranscript()
        transcript.begin(at: time.get)
        time.set(Date(timeIntervalSince1970: 101))
        captions.receive(.final("Can we roll out in March?"))
        time.set(Date(timeIntervalSince1970: 104))
        captions.receive(.final("Who will train the team?"))
        transcript.markUnavailable(.speakers)
        #expect(transcript.pendingCaptions(from: captions).map(\.id) == captions.segments.map(\.id))
        transcript.begin(at: Date(timeIntervalSince1970: 100))
        transcript.publish([.init(start: 0, end: 2, speaker: .me, text: "Settled.")])
        let pending = transcript.pendingCaptions(from: captions)
        #expect(pending.count == 1 && pending[0].line.text == "Who will train the team?")
        #expect(pending.first?.line.end == 4)
    }

    @Test func translatedBubblesTrackRevisedWordsAndClearWithTheRecording() async {
        let harness = LiveTranslationTests.Harness(target: .traditionalChinese)
        await harness.captions.translateLines([mine, theirs])
        await harness.captions.translateLines([mine, theirs])
        #expect(harness.texts.count == 2)
        let revised = LiveTranscriptLine(start: mine.start, speaker: .me, text: "Revised question")
        await harness.captions.translateLines([revised])
        #expect(harness.captions.lineTranslations[revised.text] == "⟨Revised question⟩")
        harness.captions.clear()
        #expect(harness.captions.lineTranslations.isEmpty)
    }
}
