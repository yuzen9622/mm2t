import MM2TProviders

public struct CloudModel: Hashable, Sendable {
    public let id: String
    public let title: String

    init(_ id: String, _ title: String) {
        self.id = id
        self.title = title
    }
}

extension ModelService {
    // Keep the previous default first for settings saved before model selection.
    public var summaryModels: [CloudModel] {
        switch self {
        case .gemini:
            [.init(GeminiLLM.defaultModel, "Gemini 4 Hydrogen"), .init("gemini-4-neon", "Gemini 4 Neon"),
             .init("gemini-4-carbon", "Gemini 4 Carbon")]
        case .openAI:
            [.init("gpt-6-luna", "GPT-6 Luna"), .init("gpt-6.2-sol", "GPT-6.2 Sol"),
             .init("gpt-6.2-astra", "GPT-6.2 Astra"), .init("gpt-6.1-terra", "GPT-6.1 Terra")]
        case .claude:
            [.init("claude-haiku-5-5", "Claude Haiku 5.5"), .init("claude-opus-5-5", "Claude Opus 5.5")]
        case .grok:
            [.init("grok-4.7", "Grok 4.7"), .init("grok-4.6", "Grok 4.6"),
             .init("grok-4.5", "Grok 4.5"), .init("grok-4.3", "Grok 4.3")]
        case .deepSeek:
            [.init("deepseek-flash", "DeepSeek V4.1 Flash")]
        case .qwen:
            [.init("qwen3.7-plus", "Qwen 3.7 Plus"), .init("qwen3.8-max", "Qwen 3.8 Max"),
             .init("qwen3.8-flash", "Qwen 3.8 Flash"), .init("qwen3.6-plus", "Qwen 3.6 Plus")]
        default: []
        }
    }

    public func speechModels(live: Bool) -> [CloudModel] {
        switch self {
        case .elevenLabs:
            live ? [.init(ElevenLabsRealtime.model, "Scribe v3 Live"), .init("scribe_v2_realtime", "Scribe v2 Realtime")]
                 : [.init(ElevenLabsScribe.model, "Scribe v2"), .init("scribe_v3", "Scribe v3")]
        case .microsoft:
            [.init("", "Azure Speech"), .init("MAI-Transcribe-2.5", "MAI-Transcribe 2.5"),
             .init("MAI-Transcribe-2", "MAI-Transcribe 2.0")]
        case .grok:
            live ? [.init("", "Grok Realtime STT")] : [.init("grok-voice-transcribe-2.0", "Grok Voice Transcribe 2.0")]
        case .soniox:
            live ? [.init("stt-rt-v6", "STT-RT v6")] : [.init("stt-async-v6", "STT-Async v6")]
        default: []
        }
    }
}

extension AppSettings {
    public func speechModelID(for service: ModelService, live: Bool) -> String {
        let models = service.speechModels(live: live)
        let saved = live ? cloudCaptionModel : cloudTranscriptionModel
        return models.first { $0.id == saved }?.id ?? models.first?.id ?? ""
    }

    public func summaryModelID(for service: ModelService) -> String {
        let models = service.summaryModels
        return models.first { $0.id == cloudSummaryModel }?.id ?? models.first?.id ?? ""
    }
}
