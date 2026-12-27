import Foundation
import Testing
@testable import MM2TApp
@testable import MM2TCore

@MainActor @Suite struct TermPropagationTests {
    @Test func aCorrectedTermIsFixedEverywhereItWasMisheard() async throws {
        let world = try World()
        var meeting = try await world.recordedMeeting()
        let sources = Array(meeting.utterances.prefix(1).map(\.id))
        meeting.metadata.title = "RAE 架構會議"
        meeting.utterances[0].text = "我們用 RAE 做檢索"
        meeting.utterances[1].text = "RAE 的成本，還有 RAES 跟 GRAE"
        let cleaned = CleanedTranscript(paragraphs: [.init(speaker: .me, text: "我們用 RAE 做檢索。", sources: sources)])
        meeting.outputs.cleaned = cleaned
        meeting.translation = .init(target: "en", source: cleaned, paragraphs: [0: "We use RAE for retrieval."])
        meeting.outputs.summary = Summary(headline: "討論 RAE", title: "RAE 架構會議", terms: ["RAE"],
            decisions: [.init(text: "採用 RAE", sources: sources)],
            discussionPoints: [.init(text: "RAE 成本", sources: sources)],
            actionItems: [.init(text: "研究 RAE 架構", owner: .me, sources: sources)])
        meeting.perPersonMarkdown = "- RAE 很好"
        try await world.library.save(meeting)

        let detail = world.detail(meeting.id)
        await detail.load()
        let todos = world.app.todoStatus
        let action = try #require(detail.presentation?.summary?.actionItems.first)
        let oldKey = try #require(detail.markKey(action))
        todos.set(.pinned, for: oldKey, enabled: true)
        detail.toggleDone(action)

        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAG 做檢索")

        let saved = try await world.library.meeting(meeting.id)
        #expect(saved.metadata.title == "RAG 架構會議")
        #expect(saved.utterances[1].text == "RAG 的成本，還有 RAES 跟 GRAE")
        #expect(saved.outputs.cleaned?.paragraphs.first?.text == "我們用 RAG 做檢索。")
        #expect(saved.currentTranslation?.paragraphs[0] == "We use RAG for retrieval.")
        let summary = try #require(saved.outputs.summary)
        #expect(summary.headline == "討論 RAG")
        #expect(summary.title == "RAG 架構會議")
        #expect(summary.terms == ["RAG"])
        #expect(summary.decisions.map(\.text) == ["採用 RAG"])
        #expect(summary.discussionPoints.map(\.text) == ["RAG 成本"])
        #expect(summary.actionItems.map(\.text) == ["研究 RAG 架構"])
        #expect(saved.perPersonMarkdown == "- RAG 很好")
        #expect(detail.meeting == saved)

        let moved = try #require(detail.presentation?.summary?.actionItems.first)
        let newKey = try #require(detail.markKey(moved))
        #expect(newKey != oldKey)
        #expect(todos.marks[newKey] == [.pinned])
        #expect(todos.marks[oldKey] == nil)
        #expect(detail.isDone(moved))
        let id = TodoStatus.id(meeting: meeting.id, index: 0)
        #expect(todos.snapshot.anchors[id] == AssistantTaskRef.fingerprint(summary.actionItems[0]))
    }

    @Test func nothingElseChangesWithoutAConfirmedTerm() async throws {
        let world = try World()
        var meeting = try await world.recordedMeeting()
        meeting.utterances[0].text = "我們用 RAE 做檢索"
        meeting.utterances[1].text = "RAE 的成本"
        try await world.library.save(meeting)
        let detail = world.detail(meeting.id)
        await detail.load()

        world.catalog.llm.corrections.set([])
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAG 做檢索")
        #expect(try await world.library.meeting(meeting.id).utterances[1].text == "RAE 的成本")
    }

    private func meetingWithMisheardTerm(_ world: World) async throws -> Meeting {
        var meeting = try await world.recordedMeeting()
        let sources = Array(meeting.utterances.prefix(1).map(\.id))
        meeting.metadata.title = "RAE 架構會議"
        meeting.utterances[0].text = "我們用 RAE 做檢索"
        meeting.outputs.cleaned = CleanedTranscript(paragraphs: [.init(speaker: .me, text: "我們用 RAE 做檢索。", sources: sources)])
        meeting.outputs.summary = Summary(headline: "討論 RAE", decisions: [.init(text: "採用 RAE", sources: sources)],
                                          discussionPoints: [], actionItems: [])
        meeting.perPersonMarkdown = "- RAE 很好"
        try await world.library.save(meeting)
        return meeting
    }

    @Test func aCorrectionTypedInTheSummaryReachesTheTranscriptAndOtherDocuments() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        detail.documentLearningDelay = .zero
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        let markdown = try #require(detail.export(.summary, as: .markdown))
        let line = try #require(markdown.split(separator: "\n").first { $0.contains("採用 RAE") })
        detail.updateDocument(markdown.replacingOccurrences(of: line, with: line.replacingOccurrences(of: "RAE", with: "RAG")), kind: .summary)

        #expect(await eventually { detail.meeting?.utterances[0].text == "我們用 RAG 做檢索" })
        let saved = try await world.library.meeting(meeting.id)
        #expect(world.catalog.llm.correctionRequests.get.map(\.0) == [String(line)])
        #expect(saved.metadata.title == "RAG 架構會議")
        #expect(saved.outputs.cleaned?.paragraphs.first?.text == "我們用 RAG 做檢索。")
        #expect(saved.perPersonMarkdown == "- RAG 很好")
        #expect(saved.summaryMarkdown?.contains("RAE") == false)
        #expect(saved.outputs.summary?.headline == "討論 RAG")
        #expect(world.app.settings.settings.learnedVocabulary == ["RAG"])
    }

    @Test func renamingTheMeetingCarriesTheCorrectionEverywhere() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        await detail.rename(to: "RAG 架構會議")

        let saved = try await world.library.meeting(meeting.id)
        #expect(saved.metadata.title == "RAG 架構會議")
        #expect(saved.utterances[0].text == "我們用 RAG 做檢索")
        #expect(saved.outputs.summary?.decisions.first?.text == "採用 RAG")
        #expect(saved.perPersonMarkdown == "- RAG 很好")
    }

    @Test func aCorrectionTypedInThePerPersonNotesReachesEverythingElse() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        detail.documentLearningDelay = .zero
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        detail.updateDocument("- RAG 很好", kind: .perPerson)

        #expect(await eventually { detail.meeting?.utterances[0].text == "我們用 RAG 做檢索" })
        let saved = try await world.library.meeting(meeting.id)
        #expect(saved.metadata.title == "RAG 架構會議")
        #expect(saved.outputs.summary?.decisions.first?.text == "採用 RAG")
        #expect(saved.perPersonMarkdown == "- RAG 很好")
    }

    @Test func typingAgainWhileTheModelAnswersKeepsTheFirstCorrection() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        detail.documentLearningDelay = .zero
        await detail.load()
        let gate = Gate<Bool>()
        world.catalog.llm.holds.set(["vocabularyCorrections": gate])
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        detail.updateDocument("- RAG 很好", kind: .perPerson)
        #expect(await eventually { world.catalog.llm.correctionRequests.get.count == 1 })

        detail.updateDocument("- RAG 很好\n- 補充", kind: .perPerson)
        world.catalog.llm.holds.set([:])
        await gate.open(true)
        #expect(await eventually { world.catalog.llm.correctionRequests.get.count == 2 })
        #expect(world.catalog.llm.correctionRequests.get.last?.0 == "- RAE 很好")
        #expect(await eventually { detail.meeting?.utterances[0].text == "我們用 RAG 做檢索" })
    }

    @Test func aCorrectionThatReachesElsewhereAndANewTermAreAnnounced() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        detail.noticeDuration = .milliseconds(100)
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAG 做檢索")
        #expect(detail.notices.map(\.kind) == [.synced, .learned])
        #expect(detail.notices.allSatisfy { $0.terms == ["RAG"] })
        #expect(await eventually { detail.notices.isEmpty })

        // The same term again: nothing left to fix and already in the vocabulary.
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAE 做檢索")
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAG 做檢索")
        #expect(detail.notices.isEmpty)
    }

    @Test func aCorrectionWithNowhereElseToGoIsNotAnnouncedAsSynced() async throws {
        let world = try World()
        var meeting = try await world.recordedMeeting()
        meeting.utterances[0].text = "我們用 RAE 做檢索"
        try await world.library.save(meeting)
        world.app.settings.settings.addVocabulary("RAG", source: .manual)
        let detail = world.detail(meeting.id)
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAG 做檢索")
        #expect(detail.notices.isEmpty)
    }

    @Test func undoingTheSyncRestoresOtherPlacesButKeepsTheUsersEdits() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        await detail.rename(to: "RAG 架構會議")
        // Edited by hand after the sync: the undo leaves it alone.
        await detail.editCleaned(try #require(detail.presentation?.cleaned?.first), to: "我們用 RAG 做向量檢索。")

        let synced = try #require(detail.notices.first { $0.kind == .synced })
        await detail.undo(synced)

        let saved = try await world.library.meeting(meeting.id)
        #expect(saved.metadata.title == "RAG 架構會議")
        #expect(saved.utterances[0].text == "我們用 RAE 做檢索")
        #expect(saved.outputs.cleaned?.paragraphs.first?.text == "我們用 RAG 做向量檢索。")
        #expect(saved.outputs.summary?.decisions.first?.text == "採用 RAE")
        #expect(saved.perPersonMarkdown == "- RAE 很好")
        #expect(detail.meeting == saved)
        #expect(!detail.notices.contains(synced))
        #expect(world.app.settings.settings.vocabulary.contains("RAG"), "undoing the sync keeps the learned term")
    }

    @Test func undoingALearnedTermRemovesItForGood() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAG 做檢索")

        await detail.undo(try #require(detail.notices.first { $0.kind == .learned }))
        #expect(!world.app.settings.settings.vocabulary.contains("RAG"))
        #expect(try await world.library.meeting(meeting.id).metadata.title == "RAG 架構會議", "the sync stands")

        world.app.settings.settings.addVocabulary("RAG", source: .learned)
        #expect(!world.app.settings.settings.vocabulary.contains("RAG"), "a term the user took back is not learned again")
    }

    @Test func noticesStayWhileThePointerRestsOnThem() async throws {
        let world = try World()
        let meeting = try await meetingWithMisheardTerm(world)
        let detail = world.detail(meeting.id)
        detail.noticeDuration = .milliseconds(60)
        await detail.load()
        world.catalog.llm.corrections.set([.init(incorrect: "RAE", correct: "RAG")])
        detail.holdNotices(true)
        await detail.edit(meeting.utterances[0].id, to: "我們用 RAG 做檢索")
        try await Task.sleep(for: .milliseconds(200))
        #expect(detail.notices.count == 2)
        detail.holdNotices(false)
        #expect(await eventually { detail.notices.isEmpty })
    }
}
