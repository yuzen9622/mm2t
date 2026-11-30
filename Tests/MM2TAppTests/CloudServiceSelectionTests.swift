import Foundation
import MM2TCore
import MM2TProviders
import Testing
@testable import MM2TApp

@MainActor
@Suite struct CloudServiceSelectionTests {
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
        settings.qwenWorkspaceHost = "workspace.ap-southeast-1.maas.aliyuncs.com"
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
