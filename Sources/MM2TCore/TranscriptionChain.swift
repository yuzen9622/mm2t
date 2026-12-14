import Foundation

/// Tries transcription sources in the order settings give (normally self-hosted, cloud, local),
/// falling through only when a source is unreachable.
public struct TranscriptionChain: Sendable {
    public struct Route: Sendable {
        public let source: TranscriptionSource
        public let provider: any TranscriptionProvider
        public init(_ source: TranscriptionSource, _ provider: any TranscriptionProvider) {
            self.source = source
            self.provider = provider
        }
    }

    public let routes: [Route]

    public init(_ routes: [Route]) {
        self.routes = routes
    }

    public func recognitionHints(voiceprints: VoiceprintStore, vocabulary: [String]) async -> [String] {
        guard routes.allSatisfy({ $0.provider.acceptsVoiceprintNames }) else { return vocabulary }
        let names = await voiceprints.spokenNames()
        return names + vocabulary.filter { !names.contains($0) }
    }

    public func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TrackTranscript {
        var lastError = TranscriptionError.unreachable("no transcription source configured")
        for route in routes {
            try Task.checkCancellation()
            do {
                let content = try await route.provider.transcribe(audio: audio, hints: hints, labelSpeakers: labelSpeakers)
                return TrackTranscript(source: route.source, content: content)
            } catch let error as TranscriptionError {
                guard case .unreachable = error else { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    public func finishSession(meeting: String) async {
        for route in routes { await route.provider.finishSession(meeting: meeting) }
    }
}
