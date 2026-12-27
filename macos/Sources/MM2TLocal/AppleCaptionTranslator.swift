import Foundation
import MM2TCore
import Translation

/// A target the system can reach from the requested sources. A pair absent from
/// `missingSources` is ready, including routes that need no translation model.
public struct AppleCaptionLanguage: Sendable {
    public let target: CaptionTarget
    public let identifier: String
    public let missingSources: [String]
}

public struct AppleCaptionTranslator: CaptionTranslator {
    public init() {}

    public static var isAvailable: Bool {
        if #available(macOS 26, *) { true } else { false }
    }

    public static func supportedLanguages() async -> [CaptionLanguage] {
        guard #available(macOS 26, *) else { return [] }
        let languages = await LanguageAvailability().supportedLanguages
        return Set(languages.compactMap { CaptionLanguage(languageCode: $0.minimalIdentifier) })
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Check only the actual sources. An automatic live session can encounter a
    /// new language later and request its pack without blocking installed pairs.
    public static func languages(sources: [CaptionLanguage]? = nil) async -> [AppleCaptionLanguage] {
        guard #available(macOS 26, *) else { return [] }
        let system = LanguageAvailability()
        var choices: [AppleCaptionLanguage] = []
        let languages = await supportedLanguages()
        // Before any speech arrives, offer setup using the Mac’s preferred languages.
        // Never require every system language pack to start an automatic session.
        let preferred = Locale.preferredLanguages.compactMap { CaptionLanguage(languageCode: $0) }
            .filter { languages.contains($0) }
        for target in languages {
            if Task.isCancelled { return [] }
            let initial = (preferred + [.english] + languages).first {
                guard languages.contains($0), case .models = target.route(from: $0, engine: .apple) else { return false }
                return true
            }
            let requested = sources ?? initial.map { [$0] } ?? []
            if let choice = await availability(of: target, sources: requested, system: system) { choices.append(choice) }
        }
        return choices
    }

    public static func canStart(for target: CaptionTarget, source: CaptionLanguage?) async -> Bool {
        guard #available(macOS 26, *) else { return false }
        guard let source else { return await supportedLanguages().contains(target) }
        return await availability(of: target, sources: [source], system: LanguageAvailability())?.missingSources.isEmpty == true
    }

    @available(macOS 26, *)
    private static func availability(of target: CaptionTarget, sources: [CaptionLanguage], system: LanguageAvailability) async -> AppleCaptionLanguage? {
        let id = target.code.replacingOccurrences(of: "_", with: "-")
        let destination = Locale.Language(identifier: id)
        var missing: [String] = []
        for source in sources {
            guard case .models = target.route(from: source, engine: .apple) else { continue }
            let from = source.code.replacingOccurrences(of: "_", with: "-")
            switch await system.status(from: .init(identifier: from), to: destination) {
            case .installed: break
            case .supported: missing.append(from)
            default: return nil
            }
        }
        return .init(target: target, identifier: id, missingSources: missing)
    }

    public struct MissingPack: Error {
        public let source: CaptionLanguage
    }

    public func translate(_ text: String, through languages: [String]) async throws -> String {
        guard #available(macOS 26, *), let first = languages.first, let last = languages.last else {
            throw CocoaError(.featureUnsupported)
        }
        let source = Locale.Language(identifier: first.replacingOccurrences(of: "_", with: "-"))
        let target = Locale.Language(identifier: last.replacingOccurrences(of: "_", with: "-"))
        switch await LanguageAvailability().status(from: source, to: target) {
        case .installed: break
        case .supported:
            guard let language = CaptionLanguage(languageCode: first) else { throw CocoaError(.featureUnsupported) }
            throw MissingPack(source: language)
        default: throw CocoaError(.featureUnsupported)
        }
        let session = TranslationSession(installedSource: source, target: target)
        return try await session.translate(text).targetText
    }
}
