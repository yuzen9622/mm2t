import Foundation
import MM2TCore

public enum Service: String, Sendable, CaseIterable {
    case mm2tPlan
    case elevenLabs
    case grok, soniox, microsoft, openAI, claude, deepSeek, qwen
    case selfHosted
    case gemini
    case openAICompatible
    case localTranscription
    case localLLM

    /// User-facing text here is looked up in the app's String Catalog (`Bundle.main`), so it shows in the UI language.
    var displayName: String {
        switch self {
        case .mm2tPlan: String(localized: "mm2t plan", bundle: .main)
        case .elevenLabs: "ElevenLabs"
        case .grok: "Grok"
        case .soniox: "Soniox"
        case .microsoft: "Microsoft Azure Speech"
        case .openAI: "OpenAI"
        case .claude: "Claude"
        case .deepSeek: "DeepSeek"
        case .qwen: "Qwen"
        case .selfHosted: String(localized: "the self-hosted transcription server", bundle: .main)
        case .gemini: "Gemini"
        case .openAICompatible: String(localized: "the OpenAI-compatible large language model", bundle: .main)
        case .localTranscription: String(localized: "the on-device transcription model", bundle: .main)
        case .localLLM: String(localized: "the on-device large language model", bundle: .main)
        }
    }

    var keyName: String {
        switch self {
        case .elevenLabs: "ElevenLabs API Key"
        case .selfHosted: String(localized: "the self-hosted server token", bundle: .main)
        case .grok, .soniox, .microsoft, .openAI, .claude, .deepSeek, .qwen: "\(displayName) API Key"
        case .gemini: "Gemini API Key"
        case .openAICompatible: String(localized: "the large language model API key", bundle: .main)
        case .mm2tPlan, .localTranscription, .localLLM: displayName
        }
    }
}

/// A provider failure in words the user can act on. `description` is the text shown in the UI;
/// it never contains a key, a token, or a raw response body.
public struct ProviderError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    public enum Kind: Equatable, Sendable {
        /// No connection: offline, DNS failure, refused, timed out.
        case unreachable
        /// The service answered that it is down or overloaded (502/503/504).
        case unavailable
        case invalidCredential
        case permissionDenied
        case outOfCredit
        case rateLimited
        case rejectedInput
        case audioTooLarge
        case audioUnreadable
        case serviceError
        case malformedResponse
        case blocked
        case meetingTooLong
        /// An on-device model is missing, incomplete, or failed to load.
        case modelUnavailable
        /// The meeting reached the plan's length for one meeting; what was transcribed so far is kept.
        case sessionLimitReached
        /// Another Mac on the same account is transcribing with the plan.
        case sessionActive
        /// The plan's AI allowance for this purpose is used up.
        case aiQuotaExceeded(AIQuotaScope)
    }

    /// Which allowance the backend says is used up (`ai_quota_exceeded.scope`).
    public enum AIQuotaScope: String, Sendable {
        /// Free plan questions and rewrites.
        case asks
        /// Summaries after a meeting, earned by the plan's transcription minutes.
        case auto
        case daily
        case monthly
    }

    public let service: Service
    public let kind: Kind

    public init(_ service: Service, _ kind: Kind) {
        self.service = service
        self.kind = kind
    }

    /// Whether the transcription chain should move on to the next source.
    public var isFallthrough: Bool { kind == .unreachable || kind == .unavailable }

    public var errorDescription: String? { description }

    public var description: String {
        if service == .mm2tPlan {
            if kind == .invalidCredential { return String(localized: "Sign in to use your mm2t plan.", bundle: .main) }
            if kind == .outOfCredit { return String(localized: "Your mm2t plan has no minutes left this month.", bundle: .main) }
            if kind == .permissionDenied { return String(localized: "Your mm2t plan is suspended for this account.", bundle: .main) }
            if kind == .rateLimited { return String(localized: "Too many mm2t plan requests at once. Try again in a minute.", bundle: .main) }
        }
        let name = service.displayName
        let key = service.keyName
        let text = switch kind {
        case .unreachable where service == .selfHosted || service == .openAICompatible:
            String(localized: "Couldn't reach \(name). Check that the host is on, on the same local network or Tailscale as this Mac, and that the URL in Settings is correct.", bundle: .main)
        case .unreachable:
            String(localized: "Couldn't reach \(name). Check your internet connection and try again.", bundle: .main)
        case .unavailable:
            String(localized: "\(name) is temporarily unavailable (busy or under maintenance). Try again later.", bundle: .main)
        case .invalidCredential:
            String(localized: "\(key) is invalid or has expired. Enter it again in Settings and save.", bundle: .main)
        case .permissionDenied:
            String(localized: "\(key) isn't allowed to use this feature, or the account or project is restricted. Check the key's permissions and the account status in the \(name) console.", bundle: .main)
        case .outOfCredit:
            String(localized: "Your \(name) account is out of credit. Top up or upgrade your plan in the \(name) console, then try again.", bundle: .main)
        case .rateLimited:
            String(localized: "\(name) reports that a usage or rate limit was reached. Try again later, or check your plan's quota in the \(name) console.", bundle: .main)
        case .rejectedInput:
            String(localized: "\(name) rejected this request. Try again; if it keeps failing, please report it.", bundle: .main)
        case .audioTooLarge:
            String(localized: "The recording is larger than \(name) accepts. Use another transcription source.", bundle: .main)
        case .audioUnreadable:
            String(localized: "\(name) couldn't read this recording. The file may be damaged or silent.", bundle: .main)
        case .serviceError:
            String(localized: "\(name) had an internal error. Try again later.", bundle: .main)
        case .malformedResponse:
            String(localized: "\(name) returned a result in an unexpected format. Try again; if it keeps failing, please report it.", bundle: .main)
        case .blocked:
            String(localized: "\(name) declined to process this meeting under its content safety policy.", bundle: .main)
        case .meetingTooLong:
            String(localized: "This meeting is longer than \(name) can process at once.", bundle: .main)
        case .modelUnavailable:
            String(localized: "\(name) isn't fully downloaded or couldn't load. Download the model again in Settings.", bundle: .main)
        case .sessionLimitReached:
            String(localized: "This meeting reached the length your mm2t plan transcribes per meeting. The recording is kept.", bundle: .main)
        case .sessionActive:
            String(localized: "Another Mac on this account is transcribing with the mm2t plan. Try again when it finishes.", bundle: .main)
        case .aiQuotaExceeded(.asks):
            String(localized: "This question reached the assistant's usage limit. Check your monthly question usage in Account settings.", bundle: .main)
        case .aiQuotaExceeded(.auto):
            String(localized: "Summaries with the mm2t plan come with the plan's transcription minutes, and none are left for this meeting.", bundle: .main)
        case .aiQuotaExceeded(.daily):
            String(localized: "Today's mm2t plan AI usage is used up. It resets tomorrow.", bundle: .main)
        case .aiQuotaExceeded(.monthly):
            String(localized: "This month's mm2t plan AI usage is used up.", bundle: .main)
        }
        // Service names are lowercase so they read well mid-sentence; a sentence still starts with a capital.
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    package var asTranscriptionError: TranscriptionError {
        isFallthrough ? .unreachable(description) : .failed(description)
    }
}
