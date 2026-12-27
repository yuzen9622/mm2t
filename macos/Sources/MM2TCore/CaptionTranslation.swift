import Foundation
import NaturalLanguage

/// Sources and destinations share the same identifiers and engine catalogs.
public typealias CaptionLanguage = CaptionTarget

extension CaptionLanguage {
    /// Pick the source independently for each passage. Kana and Hangul are more
    /// informative than the percentage of Han characters in Japanese or Korean.
    public static func of(_ text: String, override: Self? = nil) -> Self? {
        var letters = 0, han = 0, kana = 0, hangul = 0
        for scalar in text.unicodeScalars where scalar.properties.isAlphabetic {
            if let override { return override }
            letters += 1
            switch scalar.value {
            case 0x3041...0x309F, 0x30A1...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: kana += 1
            case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF, 0xFFA0...0xFFDC: hangul += 1
            default: if scalar.properties.isIdeographic { han += 1 }
            }
        }
        guard letters > 0 else { return nil }
        if hangul > kana { return .korean }
        if kana > 0 { return .japanese }
        // Preserve Chinese with embedded product names. The speech pipeline
        // normally emits Traditional Chinese, but imported text can be Simplified.
        if han * 10 > letters * 3 {
            return TraditionalChinese.convert(text) == text ? .traditionalChinese : .simplifiedChinese
        }
        guard let language = NLLanguageRecognizer.dominantLanguage(for: text) else { return nil }
        return Self(languageCode: language.rawValue)
    }
}

/// A language live captions can be translated into, shown by its flag and its own name. Adding
/// one is a row in `all` and its model files in `TranslationModels.mozilla`.
public struct CaptionTarget: Hashable, Sendable, Identifiable {
    /// What settings store.
    public let id: String
    /// The language's name in that language; never localized.
    public let name: String
    public let flag: String
    /// Mozilla's code for the language in its translation models.
    public let code: String

    public static let traditionalChinese = CaptionTarget(id: "traditionalChinese", name: "繁體中文", flag: "🇹🇼", code: "zh_hant")
    public static let simplifiedChinese = CaptionTarget(id: "simplifiedChinese", name: "简体中文", flag: "🇨🇳", code: "zh")
    public static let korean = CaptionTarget(id: "korean", name: "한국어", flag: "🇰🇷", code: "ko")
    public static let japanese = CaptionTarget(id: "japanese", name: "日本語", flag: "🇯🇵", code: "ja")
    public static let english = CaptionTarget(id: "english", name: "English", flag: "🇺🇸", code: "en")
    public static let german = CaptionTarget(id: "german", name: "Deutsch", flag: "🇩🇪", code: "de")
    public static let czech = CaptionTarget(id: "czech", name: "Čeština", flag: "🇨🇿", code: "cs")

    /// In the order a menu lists them.
    public static let all: [CaptionTarget] = [traditionalChinese, simplifiedChinese, korean, japanese, english, german, czech]

    public static func with(id: String) -> CaptionTarget? {
        if id.hasPrefix("lang:") { return Self(languageCode: String(id.dropFirst(5))) }
        return all.first { $0.id == id }
    }

    /// How a caption in `source` reaches this language.
    public func route(from source: CaptionLanguage, engine: CaptionEngine = .firefox) -> CaptionRoute {
        if self == source { return .none }
        if source == .traditionalChinese && self == .simplifiedChinese { return .simplify }
        if source == .simplifiedChinese && self == .traditionalChinese { return .traditionalize }
        switch engine {
        case .firefox:
            guard Self.all.contains(source), Self.all.contains(self) else { return .unsupported }
            if source != .english && self != .english { return .models([source.code, "en", code]) }
        case .hyMT2:
            guard Self.hyTargets.contains(source), Self.hyTargets.contains(self) else { return .unsupported }
        case .apple:
            break // System availability is checked for the actual language pair.
        }
        return .models([source.code, code])
    }

    /// Every model a recording translating into this language may use, as source-target codes.
    public var modelPairs: [ModelPair] { modelPairs(from: Set(Self.all)) }

    public func modelPairs(from sources: Set<CaptionLanguage>) -> [ModelPair] {
        var pairs: [ModelPair] = []
        for source in Self.all where sources.contains(source) {
            guard case .models(let path) = route(from: source) else { continue }
            for pair in zip(path, path.dropFirst()).map(ModelPair.init) where !pairs.contains(pair) { pairs.append(pair) }
        }
        return pairs
    }
}

/// One translation model's direction, by Mozilla's language codes.
public struct ModelPair: Hashable, Sendable, CustomStringConvertible {
    public let source: String
    public let target: String

    public init(_ source: String, _ target: String) {
        self.source = source
        self.target = target
    }

    public var description: String { "\(source)-\(target)" }
}

/// What turning a caption into the target language takes.
public enum CaptionRoute: Equatable, Sendable {
    /// It is already in the target language.
    case none
    /// Chinese into Simplified characters: a script conversion, no model.
    case simplify, traditionalize
    case unsupported
    /// Through these languages in turn, one model per step.
    case models([String])
}

/// Translates a caption or transcript passage on this Mac.
public protocol CaptionTranslator: Sendable {
    /// Translates `text` from `languages[0]` into the last language, one model per step.
    func translate(_ text: String, through languages: [String]) async throws -> String
}

/// Which part of an unfinished caption is worth translating now. Machine translation of a clause
/// still being spoken rewrites its earlier words, so only settled clauses are sent, and only when
/// they have grown since the last send.
public enum PartialTranslationPolicy {
    /// Clause boundaries in English and Chinese text.
    public static let boundaries: Set<Character> = [",", ".", "?", "!", ";", ":", "，", "。", "？", "！", "；", "：", "、"]
    /// Without a boundary, a partial this much longer than the last send is sent up to its last whole word.
    public static let wordGrowth = 8
    public static let hanGrowth = 16
    /// The least time between two sends of the same unfinished caption.
    public static let minimumGap: TimeInterval = 0.25

    /// The text to translate now, or nil to keep showing the last translation. `lastSent` is what
    /// was last sent for this same unfinished caption.
    public static func stablePart(of partial: String, lastSent: String?) -> String? {
        let sent = lastSent ?? ""
        let candidate: String
        if let boundary = partial.lastIndex(where: boundaries.contains) {
            candidate = String(partial[...boundary]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            guard words(partial) - words(sent) >= wordGrowth || han(partial) - han(sent) >= hanGrowth,
                  let whole = wholeWords(partial) else { return nil }
            candidate = whole
        }
        return candidate.count > sent.count ? candidate : nil
    }

    /// Everything up to the last word known to be complete: a Han or kana character always is, a
    /// word in a spaced script (English, Korean) only once a space follows it.
    static func wholeWords(_ text: String) -> String? {
        guard let last = text.last else { return nil }
        if last.isWhitespace || isHan(last) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let space = text.lastIndex(where: \.isWhitespace) else { return nil }
        let trimmed = String(text[..<space]).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func words(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).filter { $0.contains { !isHan($0) && ($0.isLetter || $0.isNumber) } }.count
    }

    static func han(_ text: String) -> Int {
        text.filter(isHan).count
    }

    /// Han and Japanese kana: scripts written without spaces, where each character stands alone.
    static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            scalar.properties.isIdeographic || (0x3040...0x30FF).contains(scalar.value)
        }
    }
}
