import Foundation
import MM2TCore
import Testing
@testable import MM2TApp

@MainActor @Suite struct LiveSpeakerEditingTests {
    private let origin = Date(timeIntervalSince1970: 10_000)

    private func fixture() -> (LiveTranscript, LiveCaptions) {
        let transcript = LiveTranscript()
        transcript.begin(at: origin)
        let captions = LiveCaptions()
        captions.set(.live)
        return (transcript, captions)
    }

    private func word(_ text: String, _ start: Double, _ end: Double, speaker: String? = "A",
                      padding: IndexSet = []) throws -> CaptionSpan {
        var clock = CaptionTimeline()
        clock.append(start: 0, count: 80_000)
        return try #require(clock.map(.init(text: text, range: .init(start: start, end: end), speaker: speaker),
                                      rate: 16_000, unavailable: padding))
    }

    @Test(arguments: [0.0, 0.15])
    func pointPrefixJoinsOnlyOnScreenAndNeverSuppliesEvidence(gap: Double) throws {
        let (transcript, captions) = fixture()
        let a = try word("然", 1, 1), b = try word("後來測試", 1 + gap, 3)
        for _ in 0..<2 {
            captions.receive(.timed(final: [a, b], partial: []), session: 1)
        }
        #expect(captions.segments.map(\.text) == ["然", "後來測試"])
        #expect(captions.timedTurns.map(\.range) == [b.range])
        #expect(captions.segments.map(\.confirmed) == [false, true])
        #expect(transcript.displayBubbles(from: captions, recognizing: true).count == 2)
        transcript.previewVoices([.init(range: b.range, speaker: .me, appearance: .me, sourceKey: "stream-1-A")])
        let rows = transcript.displayBubbles(from: captions, recognizing: true)
        #expect(rows.map(\.text) == ["然後來測試"])
        #expect(rows.map(\.speaker) == [.me])
        let raw = transcript.conversationBubbles(from: captions, recognizing: true)
        #expect(raw.map(\.speaker) == [nil, .me])
        #expect(raw.map(\.text) == ["然", "後來測試"])
        transcript.setSpeaker(transcript.newSpeaker(), for: try #require(rows.first))
        #expect(transcript.displayBubbles(from: captions, recognizing: true).first?.speakerNumber == 1)
    }

    @Test(arguments: ["padding", "inside", "crosses", "source", "session", "long", "interjection", "pause", "otherWord", "unlabeled", "missing"])
    func unsafeBoundariesKeepTwoBubbles(_ kind: String) throws {
        let (transcript, captions) = fixture()
        let padding = ["padding", "crosses"].contains(kind) ? IndexSet(integersIn: 16_200..<16_300)
            : kind == "inside" ? IndexSet(integersIn: 16_000..<16_100) : []
        var a = try word(kind == "otherWord" ? "嗯" : "然", 1, kind == "crosses" ? 1.1 : 1,
                         speaker: kind == "source" ? "B" : kind == "unlabeled" ? nil : "A", padding: padding)
        if kind == "missing" { a.sourceRanges = []; a.speaker = nil }
        let b = try word("後來測試", kind == "long" ? 1.35 : 1.15, 3, padding: padding)
        captions.receive(.timed(final: [a], partial: []), session: 1)
        captions.receive(.timed(final: [b], partial: []), session: kind == "session" ? 2 : 1)
        if kind == "pause" {
            transcript.pause(at: origin.addingTimeInterval(1.05))
            transcript.resume(at: origin.addingTimeInterval(1.09))
        }
        var voices = [CaptionVoice(range: b.range, speaker: .me, appearance: .me)]
        if kind == "interjection" {
            voices.append(.init(range: .init(start: 1, end: 1.1), speaker: .unnamed("other"), appearance: .init(key: "other")))
        }
        transcript.previewVoices(voices)
        #expect(transcript.displayBubbles(from: captions, recognizing: true).map(\.text) == [a.text, b.text])
    }

    @Test func fullTimedRevisionReplacesPointAtTheSameFrame() throws {
        let (transcript, captions) = fixture()
        let a = try word("然", 1, 1), b = try word("然後開始", 1, 3)
        for part in [a, b, a, b] { captions.receive(.timed(final: [part], partial: []), session: 1) }
        #expect(captions.segments.map(\.text) == ["然後開始"])
        #expect(transcript.displayBubbles(from: captions, recognizing: true).map(\.text) == ["然後開始"])
        #expect(captions.timedTurns.map(\.range) == [b.range])
    }

    @Test func ordinaryShortWordKeepsOriginalAcousticTurn() throws {
        let (transcript, captions) = fixture()
        let a = try word("然", 1, 1.10), b = try word("後來測試", 1.15, 3)
        for part in [a, b] { captions.receive(.timed(final: [part], partial: []), session: 1) }
        #expect(captions.timedTurns.map(\.range) == [.init(start: 1, end: 3)])
        transcript.previewVoices([.init(range: b.range, speaker: .me, appearance: .me)])
        #expect(transcript.displayBubbles(from: captions, recognizing: true).map(\.text) == ["然後來測試"])
    }

    @Test func manualEditFollowsOnlyTheSelectedBubbleAndRestoresLatestEvidence() throws {
        let (transcript, captions) = fixture()
        let a = try word("發言", 0, 1), b = try word("第二段", 2, 3)
        captions.receive(.timed(final: [a], partial: []), session: 1)
        captions.receive(.timed(final: [b], partial: []), session: 1)
        func rows() -> [LiveTranscript.Bubble] { transcript.displayBubbles(from: captions, recognizing: true) }
        let original = try #require(rows().first)
        #expect(original.speaker == nil && original.speakerNumber == nil)
        transcript.setSpeaker(.me, for: original)
        transcript.previewVoices([.init(range: .init(start: 0, end: 3), speaker: .unnamed("one"), appearance: .init(key: "one"))])
        #expect(rows().map(\.speaker) == [.me, .unnamed("one")])
        #expect(transcript.conversationBubbles(from: captions, recognizing: true).map(\.speaker) == [.unnamed("one"), .unnamed("one")])
        let known = try #require(transcript.numberedSpeakers.first)
        transcript.setSpeaker(known, for: original)
        #expect(rows().map(\.speakerNumber) == [1, 1])
        let guest = transcript.newSpeaker()
        transcript.setSpeaker(guest, for: original)
        #expect(rows().map(\.speakerNumber) == [2, 1])
        let person = PersonRow(id: PersonID(), name: "測試成員", appearance: .init(key: "p"), voiceprintCount: 1, channels: [])
        transcript.setSpeaker(.person(person), for: original)
        #expect(rows().first?.speaker == .person(person.name))
        #expect(rows().first?.appearance == person.appearance)
        transcript.setSpeaker(nil, for: original)
        #expect(rows().map(\.speakerNumber) == [1, 1])
        #expect(rows().allSatisfy { !$0.manuallyAssigned })
        transcript.setSpeaker(.me, for: original)
        transcript.begin(at: origin)
        #expect(transcript.numberedSpeakers.isEmpty)
        transcript.setSpeaker(.me, for: original) // A menu left open when the session ended.
        #expect(rows().first?.speaker == nil)
    }

    @Test func editSurvivesPartialGrowthButDoesNotFollowAnUnrelatedRevision() throws {
        let (transcript, captions) = fixture()
        func partial(_ text: String, speaker: String = "A") throws -> LiveTranscript.Bubble {
            captions.receive(.timed(final: [], partial: [try word(text, 0, 1, speaker: speaker)]), session: 1)
            return try #require(transcript.displayBubbles(from: captions, recognizing: true).first)
        }
        transcript.setSpeaker(.me, for: try partial("開始"))
        #expect(try partial("開始測試").speaker == .me)
        #expect(try partial("開始測試", speaker: "B").speaker == nil)
        #expect(try partial("新內容").speaker == nil)
        captions.receive(.timed(final: [], partial: [try word("開始", 2, 3)]), session: 1)
        #expect(transcript.displayBubbles(from: captions, recognizing: true).first?.speaker == nil)
    }

    @Test func editsCoverGroupedLinesButDoNotChangeFollowingSpeechOrBatchData() throws {
        let (transcript, captions) = fixture()
        let first = LiveTranscriptLine(start: 0, end: 1, speaker: .unnamed("one"), text: "先")
        let second = LiveTranscriptLine(start: 1, end: 2, speaker: .unnamed("one"), text: "說")
        transcript.publish([first, second])
        func rows() -> [LiveTranscript.Bubble] { transcript.displayBubbles(from: captions, recognizing: true) }
        let row = try #require(rows().first)
        #expect(row.text == "先說")
        transcript.setSpeaker(.me, for: row)
        transcript.publish([first, second, .init(start: 2, end: 3, speaker: .unnamed("one"), text: "其他")])
        #expect(rows().map(\.text) == ["先說", "其他"])
        #expect(rows().map(\.speaker) == [.me, .unnamed("one")])
        #expect(transcript.lines.first == first)
        transcript.setSpeaker(nil, for: try #require(rows().first))
        #expect(rows().map(\.text) == ["先說其他"])
    }
}
