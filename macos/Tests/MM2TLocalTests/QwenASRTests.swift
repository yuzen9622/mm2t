import Foundation
import MM2TCore
@testable import MM2TLocal
import Testing

struct QwenASRTests {
    @Test func recordingHintsExcludeUnrelatedVoiceprintNames() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try VoiceprintStore(fileURL: directory.appending(path: "people.json"))
        _ = try await store.addPerson(name: "Other")
        let provider = QwenASR(files: .init(in: directory), language: .auto)
        let local: [any TranscriptionProvider] = [provider, WhisperCpp.cpu(folder: directory), WhisperCpp.breeze(folder: directory),
                                                  LocalTranscription(model: .breeze(in: directory))]
        for recognizer in local {
            let chain = TranscriptionChain([.init(.local, recognizer)])
            #expect(await chain.recognitionHints(voiceprints: store, vocabulary: ["TOE"]) == ["TOE"])
        }
    }

    @Test func repeatedVocabularyIsCheckedAgainstAudioWithoutHints() {
        let terms = ["中教大", "DODOMAN", "綠世界", "TOE"]
        #expect(PromptEcho.containsList("开头：绿世界、TOE。", hints: terms))
        #expect(!PromptEcho.containsList("我今天到了綠世界", hints: terms))
        var calls: [[String]] = []
        let result = PromptEcho.checked(hints: terms, text: { $0 }) { hints in
            calls.append(hints)
            return hints.isEmpty ? "今天開會" : "中教大、Dodoman，綠世界、TOE。今天開會"
        }
        #expect(calls == [terms, []])
        #expect(result == "今天開會")
        #expect(PromptEcho.checked(hints: terms, text: { $0 }) { _ in "中教大、DODOMAN" } == "中教大、DODOMAN")
        let single = PromptEcho.checked(hints: terms, text: { $0 }) { hints in hints.isEmpty ? "" : "今天到中教大" }
        #expect(single == "今天到中教大")
    }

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
