import Foundation
import Testing
import MM2TCore
import MM2TLocal

struct ExperimentalSeparatedRecognition {
    struct Row: Decodable { let id: String; let windows: [Window] }
    struct Window: Decodable { let owner: Int?; let paths: [String] }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SEPARATED_STREAMS"] != nil))
    func decodeVerifiedStreams() async throws {
        let env = ProcessInfo.processInfo.environment
        let file = URL(fileURLWithPath: try #require(env["SEPARATED_STREAMS"]))
        let models = URL(fileURLWithPath: try #require(env["LOCAL_BREEZE_FOLDER"]))
        let provider = WhisperCpp.breeze(folder: models)
        for row in try JSONDecoder().decode([Row].self, from: Data(contentsOf: file)) {
            for window in row.windows where window.owner != nil {
                for path in window.paths {
                    let url = URL(fileURLWithPath: path)
                    let words = try await provider.transcribe(audio: url, hints: [], labelSpeakers: false).words
                    try JSONEncoder().encode(words).write(to: url.deletingPathExtension().appendingPathExtension("words.json"), options: .atomic)
                }
            }
        }
    }
}
