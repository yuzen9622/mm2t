import Foundation
import Testing
@testable import MM2TCore

@Suite struct MbotCorrectionTests {
    private func sample(_ world: World) async throws -> Meeting {
        var meeting = try await world.processed()
        let texts = ["線長三米", "外殼厚三米"] + (1...5).map { "星河二號第\($0)階段" }
        meeting.utterances = texts.enumerated().map { index, text in
            let start = Double(740 + index * 10)
            return Utterance(id: UtteranceID("u\(index)"), speaker: index.isMultiple(of: 2) ? .me : SpeakerID("r1"),
                             range: TimeRange(start: start, end: start + 3), isOverlapping: false, text: text, words: [])
        }
        let clean = CleanedTranscript(paragraphs: meeting.utterances.map {
            .init(speaker: $0.speaker, text: $0.text, sources: [$0.id])
        })
        meeting.outputs.cleaned = clean
        meeting.translation = .init(target: "en", source: clean,
            paragraphs: [0: "Cable length: 3 m", 1: "Case thickness: 3 m", 2: "星河二號 phase 1"])
        meeting.outputs.summary = Summary(decisions: meeting.utterances.map { .init(text: $0.text, sources: [$0.id]) },
            discussionPoints: [.init(text: "人工備註保留三米", sources: [])],
            actionItems: [.init(text: "確認外殼厚三米", owner: nil, sources: [UtteranceID("u1")]),
                          .init(text: "採購星河二號", owner: nil, sources: [UtteranceID("u2")])])
        try await world.library.save(meeting)
        return try await world.library.meeting(meeting.id)
    }

    @Test func targetedCorrectionOnlyChangesItsOwnSourcesAndRetainsPlayback() async throws {
        let world = try await World()
        let before = try await sample(world)
        let editor = TranscriptEditing(library: world.library)
        _ = try await editor.edit(UtteranceID("u1"), in: before.id, to: "外殼厚三毫米")
        let reopened = try await world.library.meeting(before.id)
        #expect(reopened.utterances[0].text == "線長三米")
        #expect(reopened.utterances[1].range.start == 750)
        #expect(reopened.utterances.map(\.id) == before.utterances.map(\.id))
        #expect(reopened.outputs.cleaned?.paragraphs[1].text == "外殼厚三毫米")
        #expect(reopened.outputs.summary?.decisions[0].text == "線長三米")
        #expect(reopened.outputs.summary?.decisions[1].text == "外殼厚三毫米")
        #expect(reopened.outputs.summary?.actionItems[0].text == "確認外殼厚三毫米")
        #expect(reopened.outputs.summary?.discussionPoints.first?.text == "人工備註保留三米")
        #expect(reopened.currentTranslation?.paragraphs[0] == "Cable length: 3 m")
        #expect(reopened.currentTranslation?.paragraphs[1] == "Case thickness: 3 mm")
    }

    @Test func undoRestoresFourUncontestedSourcesAcrossShapeChangesAndIsIdempotent() async throws {
        let world = try await World()
        let before = try await sample(world)
        let other = try await sample(world)
        let editor = TranscriptEditing(library: world.library)
        let change = try await editor.propagate([.init(incorrect: "星河二號", correct: "星河二代")], in: before.id)
        #expect(change.meeting.utterances.filter { $0.text.contains("星河二代") }.count == 5)
        #expect(change.meeting.currentTranslation?.paragraphs[2] == "星河二代 phase 1")
        _ = try await editor.edit(UtteranceID("u6"), in: before.id, to: "星河三代由人確認")
        _ = try await editor.addActionItem("保留新待辦", owner: nil, due: nil, in: before.id)
        let fresh = TranscriptEditing(library: MeetingLibrary(root: world.root.appending(path: "meetings")))
        let undone = try await fresh.revert(change, in: before.id)
        #expect(undone.utterances.filter { $0.text.contains("星河二號") }.count == 4)
        #expect(undone.outputs.summary?.decisions.filter { $0.text.contains("星河二號") }.count == 4)
        #expect(undone.utterances.last?.text == "星河三代由人確認")
        #expect(undone.outputs.summary?.decisions.last?.text == "星河三代由人確認")
        #expect(undone.outputs.summary?.actionItems.last?.text == "保留新待辦")
        #expect(undone.outputs.summary?.actionItems[1].text == "採購星河二號")
        #expect(undone.currentTranslation?.paragraphs[2] == "星河二號 phase 1")
        let repeatUndo = try await fresh.revert(change, in: before.id)
        #expect(repeatUndo == undone)
        let untouched = try await world.library.meeting(other.id)
        #expect(untouched == other)
    }
}
