import Foundation
import MM2TCore
import MM2TProviders
import Testing
@testable import MM2TApp

@MainActor
@Suite struct CloudServiceSelectionTests {
    @Test func modelSelectionsRoundTripAndReachTheirOwnProviders() throws {
        let world = try World()
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        var settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(settings.speechModelID(for: .elevenLabs, live: true) == "scribe_v3_live")
        #expect(settings.speechModelID(for: .elevenLabs, live: false) == "scribe_v2")
        #expect(settings.summaryModelID(for: .gemini) == "gemini-4-hydrogen")
        settings.summaryService = .gemini
        settings.captionService = .elevenLabs
        settings.transcriptionService = .elevenLabs
        settings.cloudSummaryModel = "gemini-4-carbon"
        settings.cloudTranscriptionModel = "scribe_v3"
        let processing = settings.forProcessing
        settings.cloudCaptionModel = "scribe_v2_realtime"
        #expect(settings.forProcessing == processing)
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        world.catalog.modelsUsed.set([])
        #expect(setup.buildCaptions(saved) != nil)
        #expect(try setup.transcriptionRoute(saved, accountURL: nil) != nil)
        _ = try setup.buildLLM(saved)
        #expect(world.catalog.modelsUsed.get == ["scribe_v2_realtime", "scribe_v3", "gemini-4-carbon"])
        settings.cloudSummaryModel = "gemini-4-neon"
        #expect(settings.forProcessing != processing)
        #expect(settings.summaryModelID(for: .openAI) == "gpt-6-luna")
        #expect(settings.speechModelID(for: .microsoft, live: true).isEmpty)
    }

    @Test func cloudEndpointsResolveOnlyModelsForTheirJob() throws {
        var settings = AppSettings()
        for service in [ModelService.openAI, .claude, .grok, .deepSeek, .qwen] {
            #expect(!service.summaryModels.isEmpty)
            for model in service.summaryModels {
                settings.cloudSummaryModel = model.id
                #expect(service.cloudEndpoint(settings)?.model == model.id)
            }
        }
        settings.azureSpeechResource = "example"
        settings.cloudCaptionModel = "MAI-Transcribe-2"
        settings.cloudTranscriptionModel = "MAI-Transcribe-2.5"
        settings.cloudSummaryModel = "grok-4.6"
        #expect(ModelService.microsoft.cloudEndpoint(settings, speechLive: true)?.model == "MAI-Transcribe-2")
        #expect(ModelService.microsoft.cloudEndpoint(settings, speechLive: false)?.model == "MAI-Transcribe-2.5")
        #expect(ModelService.grok.cloudEndpoint(settings, speechLive: false)?.model == "grok-voice-transcribe-2.0")
        #expect(ModelService.grok.cloudEndpoint(settings)?.model == "grok-4.6")
    }

    @Test(arguments: [CaptionService.elevenLabs, .grok, .soniox, .microsoft])
    func explicitCaptionsUseTheirOwnCredentialEvenOnFreePlan(source: CaptionService) throws {
        let world = try World(keys: false)
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        var settings = AppSettings()
        settings.transcriptionService = .mm2t
        settings.azureSpeechResource = "speech-test"
        settings.captionService = .cloud
        try world.credentials.save(Secret("already saved"), for: .geminiAPIKey)
        #expect(setup.buildCaptions(settings, hostedCaptionsAllowed: false) == nil)
        settings.captionService = source
        #expect(source.mode == .cloud)
        #expect(setup.buildCaptions(settings, hostedCaptionsAllowed: false) == nil)
        let credential = try #require(source.connection?.credential)
        try world.credentials.save(Secret("selected"), for: credential)
        let chain = try #require(setup.buildCaptions(settings, hostedCaptionsAllowed: false))
        #expect(chain.routes.map(\.source) == [.cloud])
        #expect(try setup.transcriptionRoute(settings, accountURL: nil) == nil)
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(saved.captionService == source)
    }

    @Test(arguments: [SummaryService.openAI, .claude, .grok, .deepSeek, .qwen])
    func eachLLMRequiresItsOwnKey(source: SummaryService) throws {
        let world = try World(keys: false)
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        var settings = AppSettings()
        settings.summaryService = source
        try world.credentials.save(Secret("custom-server"), for: .openAICompatibleAPIKey)
        guard case .needsSetup(let issues) = try setup.buildLLM(settings) else { Issue.record("Wrong key accepted"); return }
        #expect(issues == [.summaryServiceNotConfigured(source)])
        try world.credentials.save(Secret("selected"), for: try #require(source.connection.credential))
        guard case .ready = try setup.buildLLM(settings) else { Issue.record("Missing cloud LLM"); return }
    }

    @Test func sharedGrokKeyConfiguresBothFirstRunChoices() throws {
        let world = try World(keys: false)
        let flow = world.app.onboarding
        #expect(flow.advance())
        flow.ownTranscription = .grok
        flow.ownSummary = .grok
        #expect(flow.services == [.grok])
        #expect(!flow.canContinue)
        let field = world.app.setup.field(.grokAPIKey)
        field.text = "selected"
        field.save()
        #expect(flow.advance())
        #expect(world.app.settings.settings.transcriptionService == .grok)
        #expect(world.app.settings.settings.summaryService == .grok)
    }
}
