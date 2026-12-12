import Foundation
import MM2TProviders

extension ModelService {
    public func cloudEndpoint(_ settings: AppSettings, speechLive: Bool? = nil) -> CloudEndpoint? {
        let service: Service
        let root: String
        let model = speechLive.map { settings.speechModelID(for: self, live: $0) }
            ?? (summaryModels.isEmpty ? settings.speechModelID(for: self, live: false) : settings.summaryModelID(for: self))
        switch self {
        case .openAI:
            (service, root) = (.openAI, "https://api.openai.com/v1")
        case .claude:
            (service, root) = (.claude, "https://api.anthropic.com/v1")
        case .grok:
            (service, root) = (.grok, "https://api.x.ai/v1")
        case .deepSeek:
            (service, root) = (.deepSeek, "https://api.deepseek.com/v1")
        case .qwen:
            let host = settings.qwenWorkspaceHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // Keep the region and routing of previously configured workspaces.
            let apiHost: String
            if host.isEmpty {
                apiHost = "dashscope-intl.aliyuncs.com"
            } else {
                guard host.wholeMatch(of: /[a-z0-9-]+\.(ap-southeast-1|us-east-1|cn-beijing|cn-hongkong|ap-northeast-1)\.maas\.aliyuncs\.com/) != nil else { return nil }
                apiHost = host
            }
            (service, root) = (.qwen, "https://\(apiHost)/compatible-mode/v1")
        case .soniox:
            (service, root) = (.soniox, "https://api.soniox.com/v1")
        case .microsoft:
            let name = settings.azureSpeechResource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else { return nil }
            (service, root) = (.microsoft, "https://\(name).cognitiveservices.azure.com")
        default: return nil
        }
        guard let url = URL(string: root) else { return nil }
        return CloudEndpoint(service: service, url: url, model: model)
    }
}
