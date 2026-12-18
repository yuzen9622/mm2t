import Foundation
import Testing
@testable import MM2TCore

@Suite struct TranscriptEditingTests {
    @Test func sharedAudioKeepsTextButHasNoEditableSpeakerOrTranscript() async throws {
        let world = try await World()
        var meeting = try await world.processed()
        let text = meeting.utterances.map(\.text)
        for i in meeting.utterances.indices { meeting.utterances[i].speaker = SpeakerID("r1") }
        meeting.useMeetingSpeakers([MeetingSpeakerTurn(speakerId: SpeakerID.sharedAudioWireID, name: "Host",
                                                       startMs: 0, endMs: 999999, avatar: Data([1]))])
        #expect(meeting.speakers.isEmpty)
        #expect(meeting.utterances.map(\.text) == text)
        #expect(meeting.utterances.allSatisfy { $0.speaker == .sharedAudio })
        meeting.outputs.cleaned = CleanedTranscript(paragraphs: [
            .init(speaker: .sharedAudio, text: text[0], sources: [meeting.utterances[0].id])
        ])
        try await world.library.save(meeting)
        let editing = TranscriptEditing(library: world.library)
        await #expect(throws: TranscriptEditError.readOnlySharedAudio) {
            try await editing.edit(meeting.utterances[0].id, in: meeting.id, to: "X")
        }
        await #expect(throws: TranscriptEditError.readOnlySharedAudio) {
            try await editing.editCleaned(paragraph: 0, in: meeting.id, to: "X")
        }
        await #expect(throws: SpeakerEditError.unknownSpeaker(.sharedAudio)) {
            _ = try await world.editing.rename(.sharedAudio, in: meeting.id, to: .newPerson(name: "X"))
        }
    }

    @Test func legacyMeetPresentationIsReadOnlyOnReopenAndRealParticipantsSurvive() async throws {
        let world = try await World()
        var meeting = try await world.processed()
        let id = SpeakerID("mbot-123")
        let originals = meeting.speakers.map(\.id)
        meeting.speakers.append(RemoteSpeaker(id: id, label: "689 的簡報", person: nil, embeddings: []))
        meeting.utterances[0].speaker = id
        let saved = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        #expect(saved.speakers.map(\.id) == originals)
        #expect(saved.utterances[0].speaker == .sharedAudio)
        #expect(saved.resolve(id) == .sharedAudio)
        #expect(saved.savedShareTurns.count == 1)
        #expect(!SpeakerID.isPresentation(id: "abc", label: "簡報講師"))
    }

    @Test func aCorrectedUtteranceAndParagraphAreSaved() async throws {
        let world = try await World()
        let meeting = try await world.processed()
        let editing = TranscriptEditing(library: world.library)

        try await editing.edit(meeting.utterances[1].id, in: meeting.id, to: " 我覺得不行 ")
        try await editing.editCleaned(paragraph: 0, in: meeting.id, to: "Hi team")
        let saved = try await world.library.meeting(meeting.id)

        #expect(saved.utterances[1].text == "我覺得不行")
        #expect(saved.utterances[1].words == meeting.utterances[1].words)
        #expect(saved.outputs.cleaned?.paragraphs[0].text == "Hi team")
        await #expect(throws: TranscriptEditError.unknownParagraph(99)) {
            try await editing.editCleaned(paragraph: 99, in: meeting.id, to: "x")
        }
    }

    @Test func shortConsecutiveCleanedFragmentsKeepTheirSourcesAndTranslationOnReopen() async throws {
        let world = try await World()
        var meeting = try await world.processed()
        let texts = ["餵，餵，餵，王老師。", "抓，明天才回來。", "投公投啊。", "真的嗎？", "好。"]
        let speakers: [SpeakerID] = [.me, .me, .me, SpeakerID("r1"), SpeakerID("r1")]
        let starts = [2.25, 5.43, 9.63, 12.09, 25.0]
        meeting.utterances = texts.indices.map { i in
            Utterance(id: UtteranceID("u" + String(i)), speaker: speakers[i],
                      range: TimeRange(start: starts[i], end: starts[i] + 1.5),
                      isOverlapping: false, text: texts[i], words: [])
        }
        let old = CleanedTranscript(paragraphs: meeting.utterances.map {
            .init(speaker: $0.speaker, text: $0.text, sources: [$0.id])
        })
        meeting.outputs.cleaned = old
        meeting.translation = .init(target: "en", source: old,
                                    paragraphs: [0: "Hello.", 1: "Tomorrow.", 2: "Voting.", 3: "Really?"])
        let reopened = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        let cleaned = try #require(reopened.outputs.cleaned)
        #expect(cleaned.paragraphs.map(\.text) == [texts.prefix(3).joined(), texts[3], texts[4]])
        #expect(cleaned.paragraphs[0].sources == meeting.utterances.prefix(3).map(\.id))
        #expect(reopened.currentTranslation?.paragraphs == [0: "Hello. Tomorrow. Voting.", 1: "Really?"])
        let again = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(reopened))
        #expect(again.outputs.cleaned == cleaned)
    }

    @Test func meetingCorrectionsAndUndoIncludeInferredNamesButLeaveVoiceprintsAlone() async throws {
        let world = try await World()
        var meeting = try await world.processed()
        let voice = NameSuggestion(speaker: SpeakerID("r2"), source: .voiceprint(PersonID(), similarity: 0.8))
        meeting.suggestions.items = [
            NameSuggestion(speaker: SpeakerID("r1"), source: .inferred(name: "小林", reason: "由小林負責")),
            voice
        ]
        try await world.library.save(meeting)
        let editing = TranscriptEditing(library: world.library)
        let change = try await editing.propagate([.init(incorrect: "小林", correct: "林經理")], in: meeting.id)
        #expect(change.meeting.suggestions.items.first?.source == .inferred(name: "林經理", reason: "由林經理負責"))
        #expect(change.meeting.suggestions.items.last == voice)
        #expect(change.meeting.speakers == meeting.speakers)
        let reverted = try await editing.revert(change, in: meeting.id)
        #expect(reverted.suggestions == meeting.suggestions)
    }

    @Test func anAddedActionItemJoinsTheListWithoutSourceAndKeepsTheRest() async throws {
        let world = try await World()
        let meeting = try await world.processed()
        let before = try #require(meeting.outputs.summary)
        let editing = TranscriptEditing(library: world.library)
        let due = ActionDeadline(date: Date(timeIntervalSince1970: 1_800_000_000), hasTime: false, timeZoneIdentifier: "Asia/Taipei")

        try await editing.addActionItem(" 週五前寄新版報價給客戶 ", owner: nil, due: due, in: meeting.id)
        let saved = try #require(try await world.library.meeting(meeting.id).outputs.summary)

        #expect(saved.actionItems.dropLast() == before.actionItems[...])
        #expect(saved.actionItems.last == Summary.ActionItem(text: "週五前寄新版報價給客戶", owner: nil, sources: [], due: due))
        #expect(saved.decisions == before.decisions && saved.headline == before.headline)
        await #expect(throws: TranscriptEditError.meetingIsProcessing) {
            try await editing.addActionItem("x", owner: nil, due: nil, in: try await world.record().id)
        }
    }

    @Test func aMeetingBeingProcessedCannotBeEdited() async throws {
        let world = try await World()
        let meeting = try await world.record()
        await #expect(throws: TranscriptEditError.meetingIsProcessing) {
            try await TranscriptEditing(library: world.library).rename(meeting.id, to: "x")
        }
    }

    @Test func correctionsKeepBothSpellingsAndSupportSeveralTerms() {
        let pairs = [VocabularyCorrection(incorrect: "酷柏內提斯", correct: "Kubernetes"),
                     VocabularyCorrection(incorrect: "蘇里", correct: "舒立")]
        #expect(VocabularyLearning.validated(pairs, from: "請蘇里用酷柏內提斯部署", to: "請舒立用 Kubernetes 部署") == pairs)
        #expect(VocabularyLearning.validated([.init(incorrect: "kubernets", correct: "kubernetes")],
            from: "deploy to kubernets today", to: "deploy to kubernetes today").count == 1)
    }

    @Test func inventedSpellingsUnchangedWordsAndInsertionsAreNotCorrections() {
        let pairs = [VocabularyCorrection(incorrect: "酷柏內提斯", correct: "Kubernetes"),
                     VocabularyCorrection(incorrect: "部署", correct: "production"),
                     VocabularyCorrection(incorrect: "部署", correct: "部署"),
                     VocabularyCorrection(incorrect: "用", correct: "用 Kubernetes")]
        #expect(VocabularyLearning.validated(pairs, from: "我們用部署", to: "我們用 Kubernetes 部署").isEmpty)
        #expect(VocabularyLearning.validated([.init(incorrect: "Kubernets", correct: "Kubernetes Cloud")],
            from: "使用 Kubernets", to: "使用 Kubernetes").isEmpty)
        #expect(VocabularyLearning.validated([.init(incorrect: "Foo", correct: "Baz")],
            from: "Use Foo and Bar", to: "Use Foo and Baz").isEmpty,
            "an unchanged occurrence elsewhere must not become an invented correction")
        #expect(VocabularyLearning.validated([.init(incorrect: "，", correct: "。")],
            from: "好的，謝謝", to: "好的。謝謝").isEmpty)
    }

    @Test func subtitlesCutLongLinesAndShareTheTimeByLength() async throws {
        let cues = Subtitles.cues("第一句話到這裡。第二句話比較長一點，後面還有，然後繼續說下去直到超過一行的長度為止", in: TimeRange(start: 10, end: 20))
        #expect(cues.allSatisfy { $0.text.count <= Subtitles.maxCueCharacters })
        #expect(cues.first?.range.start == 10)
        #expect(cues.last?.range.end == 20)
        #expect(zip(cues, cues.dropFirst()).allSatisfy { $0.range.end == $1.range.start })
        #expect(Subtitles.timestamp(3725.5) == "01:02:05,500")
    }

    @Test func srtNumbersCuesAndNamesSpeakers() async throws {
        let world = try await World()
        let meeting = try await world.processed()
        let srt = try #require(Subtitles.srt(meeting, view: .raw) { $0 == .me ? "Me" : $0.rawValue })

        #expect(srt.hasPrefix("1\n00:00:00,500 --> "))
        #expect(srt.contains("r2: 我覺得可以"))
        #expect(Subtitles.srt(meeting, view: .summary) { $0.rawValue } == nil)
    }

    @Test func findsTheCallLinkAmongEventText() {
        #expect(MeetingLink.find(in: ["", "Room 4", "Join: https://meet.google.com/abc-defg-hij now"])?.absoluteString == "https://meet.google.com/abc-defg-hij")
        #expect(MeetingLink.find(in: ["https://us02web.zoom.us/j/123?pwd=x"])?.host() == "us02web.zoom.us")
        #expect(MeetingLink.find(in: ["https://example.com/agenda", "see notzoom.us.evil.com"]) == nil)
    }
}

@Suite struct TermReplacementTests {
    @Test func latinTermsMatchWholeWordsOnly() {
        let fix = [VocabularyCorrection(incorrect: "RAE", correct: "RAG")]
        #expect(TermReplacement.apply(fix, to: "RAE、RAES、GRAE、用RAE做") == "RAG、RAES、GRAE、用RAG做")
    }

    @Test func anOccurrenceInsideTheCorrectSpellingStays() {
        let fix = [VocabularyCorrection(incorrect: "Graph", correct: "GraphRAG")]
        #expect(TermReplacement.apply(fix, to: "Graph 與 GraphRAG") == "GraphRAG 與 GraphRAG")
    }

    @Test func chineseTermsAndSeveralCorrectionsApply() {
        let fixes = [VocabularyCorrection(incorrect: "酷柏內提斯", correct: "Kubernetes"),
                     VocabularyCorrection(incorrect: "蘇里", correct: "舒立")]
        #expect(TermReplacement.apply(fixes, to: "請蘇里用酷柏內提斯部署") == "請舒立用Kubernetes部署")
    }
}

@Suite struct TermReplacementEdgeTests {
    @Test func speakerMentionsAreNeverRewritten() {
        let fix = [VocabularyCorrection(incorrect: "speaker", correct: "Speaker")]
        #expect(TermReplacement.apply(fix, to: "{{speaker:r1}} 說 speaker 壞了") == "{{speaker:r1}} 說 Speaker 壞了")
    }

    @Test func oneCorrectionDoesNotRewriteAnothersResult() {
        let fixes = [VocabularyCorrection(incorrect: "RAE", correct: "RAG"),
                     VocabularyCorrection(incorrect: "RAG", correct: "Ragas")]
        #expect(TermReplacement.apply(fixes, to: "RAE 與 RAG") == "RAG 與 Ragas")
    }
}

@Suite struct ChangedPassageTests {
    @Test func onlyTheChangedLinesAreSent() throws {
        let passage = try #require(VocabularyLearning.changedPassage(from: "# 摘要\n採用 RAE\n結尾", to: "# 摘要\n採用 RAG\n結尾"))
        #expect(passage.old == "採用 RAE")
        #expect(passage.new == "採用 RAG")
        #expect(VocabularyLearning.changedPassage(from: "a\nb", to: "a\nb") == nil)
        #expect(VocabularyLearning.changedPassage(from: "a", to: "a\nb") == nil)
    }
}
