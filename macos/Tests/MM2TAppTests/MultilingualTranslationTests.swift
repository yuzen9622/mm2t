import Foundation
@testable import MM2TCore
import MM2TDiarization
import MM2TLocal
import Testing
@testable import MM2TApp

@MainActor @Suite struct MultilingualTranslationTests {
    @Test func everyHyLanguageCanBeSelectedInEitherDirection() throws {
        for source in CaptionTarget.hyTargets {
            #expect(CaptionLanguage.of("Example", override: source) == source)
            #expect(CaptionLanguage.of("123", override: source) == nil)
            for target in CaptionTarget.hyTargets {
                let route = target.route(from: source, engine: .hyMT2)
                if source == target { #expect(route == .none) }
                else if source == .traditionalChinese && target == .simplifiedChinese { #expect(route == .simplify) }
                else if source == .simplifiedChinese && target == .traditionalChinese { #expect(route == .traditionalize) }
                else { #expect(route == .models([source.code, target.code])) }
            }
        }
    }

    @Test func appleUsesTheActualSystemSourceForEveryLanguage() async throws {
        guard AppleCaptionTranslator.isAvailable else { return }
        let languages = await AppleCaptionTranslator.supportedLanguages()
        let targets = await AppleCaptionTranslator.languages(sources: [])
        #expect(Set(targets.map(\.target)) == Set(languages))
        print("Apple source languages", languages.map(\.code))
        let selected = languages.filter { $0 == .japanese || $0 == .korean }
        if !selected.isEmpty, languages.contains(.traditionalChinese) {
            let choices = await AppleCaptionTranslator.languages(sources: selected)
            let chinese = try #require(choices.first { $0.target == .traditionalChinese })
            for source in selected {
                let ready = await AppleCaptionTranslator.canStart(for: .traditionalChinese, source: source)
                #expect(chinese.missingSources.contains(source.code) == !ready)
            }
            print("Apple missing packs for Chinese", chinese.missingSources)
        }
        for source in languages {
            let destination: CaptionTarget = source == .english ? .traditionalChinese : .english
            #expect(destination.route(from: source, engine: .apple) == .models([source.code, destination.code]))
        }
    }

    @Test func sourceOverridesAreScopedToTheEngineAndRecording() async throws {
        let world = try World()
        let app = world.app
        await app.setCaptionEngine(.hyMT2)
        await app.setCaptionTranslation(CaptionTranslation(.english))
        let captions = world.capture.captions
        let meeting = MeetingID()
        captions.translationSession = meeting
        let french = try #require(CaptionLanguage(languageCode: "fr"))
        await app.setLiveTranslationSource(french, for: meeting)
        captions.receive(.final("Paris"))
        #expect(await eventually { world.catalog.translator.calls.get.first?.languages == ["fr", "en"] })
        await app.setCaptionEngine(.firefox)
        #expect(captions.sourceOverride == nil)
        await app.setLiveTranslationSource(.japanese, for: meeting)
        captions.clear()
        #expect(captions.sourceOverride == nil)
    }

    @Test func transcriptUsesTheChosenSourceAndDoesNotSaveBrokenOrUnsupportedTranslations() async throws {
        let world = try World()
        var meeting = try await world.recordedMeeting()
        let text = "明日"
        meeting.outputs.cleaned = .init(paragraphs: [.init(speaker: .me, text: text, sources: [meeting.utterances[0].id])])
        try await world.library.save(meeting)
        let detail = world.detail(meeting.id)
        await detail.load()
        world.catalog.translationDownloaded.set(true)
        world.catalog.translator.answers.set([text: "明天"])
        await detail.translate(target: .traditionalChinese, engine: .firefox, sourceLanguage: .japanese, catalog: world.catalog)
        #expect(world.catalog.translator.calls.get.first?.languages == ["ja", "en", "zh_hant"])
        let saved = try #require(try await world.library.meeting(meeting.id).translation)
        #expect(saved.paragraphs[0] == "明天")
        world.catalog.translator.answers.set([text: "錯�"])
        await detail.translate(target: .english, engine: .firefox, sourceLanguage: .japanese, catalog: world.catalog)
        #expect(detail.translationError != nil)
        let french = try #require(CaptionLanguage(languageCode: "fr"))
        await detail.translate(target: .english, engine: .firefox, sourceLanguage: french, catalog: world.catalog)
        #expect(detail.translationError != nil)
        #expect(try await world.library.meeting(meeting.id).translation == saved)
        #expect(world.catalog.translator.calls.get.count == 2)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_LOCAL_MODELS"].map {
        TranslationModels.mozilla(in: URL(filePath: $0)).for(.traditionalChinese, sources: [.english, .korean, .japanese]).isDownloaded
    } == true))
    func realFirefoxLiveAndReopenedTranscriptAgree() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["MM2T_LOCAL_MODELS"]))
        let models = TranslationModels.mozilla(in: root)
        let legacy = models.for(.traditionalChinese, sources: [.english])
        #expect(legacy.canTranslate(to: .traditionalChinese, from: nil))
        #expect(legacy.canTranslate(to: .traditionalChinese, from: .english))
        #expect(!legacy.canTranslate(to: .traditionalChinese, from: .japanese))
        let catalog = LiveProviderCatalog(models: DiarizationModels(directory: root), transcriptionModel: .breezeGGML(in: root),
                                          translationModels: models)
        let texts = ["駅の向こうには公園があると、友達が言った。", "山の向こうには、どんな町があるんだろう。",
                     "오늘 회의는 오후 세 시에 시작합니다.", "The train leaves at nine.", "中文原文。"]
        let world = try World()
        var meeting = try await world.recordedMeeting()
        meeting.outputs.cleaned = .init(paragraphs: [.init(speaker: .me, text: texts.joined(separator: "\n\n"),
                                                          sources: meeting.utterances.map(\.id))])
        try await world.library.save(meeting)
        let detail = world.detail(meeting.id)
        await detail.load()
        await detail.translate(target: .traditionalChinese, engine: .firefox, catalog: catalog)
        #expect(detail.translationError == nil)
        let reopened = world.detail(meeting.id)
        await reopened.load()
        let saved = try #require(reopened.meeting?.translation?.paragraphs[0])
        let translated = TranscriptTranslation.passages(saved)
        try #require(translated.count == texts.count)
        let captions = LiveCaptions()
        captions.translationSession = meeting.id
        var settings = AppSettings()
        settings.captionEngine = .firefox
        settings.translationEnabled = true
        settings.captionTranslation = CaptionTranslation(.traditionalChinese)
        await captions.configureTranslation(settings: settings, catalog: catalog)
        for text in texts { captions.receive(.final(text)) }
        #expect(await eventually { captions.awaitingTranslation.isEmpty })
        #expect(captions.segments.compactMap { captions.mainText(of: $0) } == translated)
        #expect(translated.last == texts.last)
        for (original, output) in zip(texts.dropLast(), translated) {
            #expect(output != original && output.range(of: "[ぁ-ヿ가-힣�]", options: .regularExpression) == nil)
            #expect(output.unicodeScalars.contains { $0.properties.isIdeographic })
        }
        print("Live and saved translations", translated)
    }
}
