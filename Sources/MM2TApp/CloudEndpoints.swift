import Foundation
import MM2TProviders

extension ModelService {
    public func cloudEndpoint(_ settings: AppSettings) -> CloudEndpoint? {
        let service: Service
        let root: String
        let model: String
        switch self {
        case .openAI:
            (service, root, model) = (.openAI, "https://api.openai.com/v1", "gpt-6-luna")
        case .claude:
            (service, root, model) = (.claude, "https://api.anthropic.com/v1", "claude-haiku-5-5")
        case .grok:
            (service, root, model) = (.grok, "https://api.x.ai/v1", "grok-4.7")
        case .deepSeek:
            (service, root, model) = (.deepSeek, "https://api.deepseek.com/v1", "deepseek-flash")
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
            (service, root, model) = (.qwen, "https://\(apiHost)/compatible-mode/v1", "qwen3.7-plus")
        case .soniox:
            (service, root, model) = (.soniox, "https://api.soniox.com/v1", "stt-async-v6")
        case .microsoft:
            let name = settings.azureSpeechResource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil else { return nil }
            (service, root, model) = (.microsoft, "https://\(name).cognitiveservices.azure.com", "")
        default: return nil
        }
        guard let url = URL(string: root) else { return nil }
        return CloudEndpoint(service: service, url: url, model: model)
    }
}
