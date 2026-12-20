import Foundation

public struct CloudEndpoint: Hashable, Sendable {
    let service: Service
    let url: URL
    public let model: String

    package init(service: Service, url: URL, model: String) {
        self.service = service
        self.url = url
        self.model = model
    }

    package func llm(_ key: Secret) -> OpenAICompatibleLLM {
        OpenAICompatibleLLM(baseURL: url, apiKey: key, model: model, cloudService: service)
    }

    package func validate(_ key: Secret) async -> KeyCheck {
        let target: URL
        switch service {
        case .microsoft:
            target = url.appending(path: "speechtotext/transcriptions/locales")
                .appending(queryItems: [URLQueryItem(name: "api-version", value: "2025-10-15")])
        case .soniox: target = url.appending(path: "files").appending(queryItems: [.init(name: "limit", value: "1")])
        default: target = url.appending(path: "models")
        }
        var request = URLRequest(url: target, timeoutInterval: 30)
        authorize(&request, key: key)
        do {
            let response = try await URLSession.shared.send(request, for: service)
            if (200..<300).contains(response.status) { return .valid }
            return .from(ProviderError(service, response.commonFailure))
        } catch {
            return .inconclusive(ProviderError(service, .unreachable).description)
        }
    }

    func authorize(_ request: inout URLRequest, key: Secret) {
        switch service {
        case .microsoft: request.setValue(key.revealed, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        case .claude:
            request.setValue(key.revealed, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        default: request.setValue("Bearer \(key.revealed)", forHTTPHeaderField: "Authorization")
        }
    }
}
