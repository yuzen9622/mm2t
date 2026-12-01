import Foundation
import MM2TCore
@testable import MM2TLocal
import Testing

struct QwenASRTests {
    @Test func downloadsBothQ8FilesFromThePinnedRepository() {
        let files = QwenASRFiles(in: URL(filePath: "/Models"))
        #expect(files.snapshot.sources.first?.paths == [QwenASRFiles.model, QwenASRFiles.projector])
        #expect(files.snapshot.sources.first?.repo == "ggml-org/Qwen3-ASR-1.7B-GGUF")
    }

    // The fixture contains a 16 kHz recording saying "The meeting starts at nine tomorrow."
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_QWEN_FIXTURE"] != nil))
    func downloadsAndTranscribesOffline() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MM2T_QWEN_FIXTURE"])
        let root = URL(filePath: path)
        let files = QwenASRFiles(in: root.appending(component: "Models"))
        try await files.download { _ in }
        let provider = QwenASR(files: files, language: .auto, useGPU: ProcessInfo.processInfo.environment["MM2T_QWEN_CPU"] == nil)
        let result = try await provider.transcribe(audio: root.appending(component: "meeting.wav"), hints: [], labelSpeakers: false)
        let text = Alignment.joined(result.words).lowercased()
        try text.write(to: root.appending(component: "recognized.txt"), atomically: true, encoding: .utf8)
        #expect(text.contains("meeting") && text.contains("tomorrow"))
        #expect(!text.contains("asr_text") && !text.contains("language english"))
    }
}
