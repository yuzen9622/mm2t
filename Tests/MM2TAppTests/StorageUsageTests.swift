import Foundation
import MM2TDiarization
import MM2TLocal
@testable import MM2TApp
import Testing

struct StorageUsageTests {
    @Test func includesSavedAndInProgressAudioAndExternalModelDirectory() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let paths = AppPaths(root: base.appending(component: "mm2t"))
        let external = base.appending(component: "drive")
        for folder in [paths.meetings, paths.recordings, external] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(at: paths.models, withDestinationURL: external)
        for (url, size) in [(paths.meetings.appending(component: "mic.wav"), 13),
                            (paths.recordings.appending(component: "remote.wav"), 19),
                            (paths.meetings.appending(component: "meeting.json"), 7),
                            (external.appending(component: "model.gguf"), 23)] {
            try Data(repeating: 0, count: size).write(to: url)
        }
        let result = try StorageUsage.measure(paths)
        #expect(result.total == 62)
        #expect(result.recordings == 32)
        #expect(result.models == 23)
    }
}

struct ModelCategoryTests {
    private func makeModels() throws -> (AppPaths, URL, URL) {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(component: UUID().uuidString)
        let paths = AppPaths(root: base.appending(component: "mm2t"))
        let external = base.appending(component: "drive")
        try files.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try files.createDirectory(at: external, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: paths.models, withDestinationURL: external)
        return (paths, external.resolvingSymlinksInPath(), base)
    }

    private func hyPath(_ models: URL) -> String {
        let file = HyTranslationModels(in: models).file
        return String(file.path.dropFirst(models.path.count + 1))
    }

    private func put(_ root: URL, _ path: String, _ size: Int) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0, count: size).write(to: url)
    }

    @Test func groupsByCategoryAndFlagsOnlyUnusedFolders() throws {
        let (paths, models, base) = try makeModels()
        defer { try? FileManager.default.removeItem(at: base) }
        try put(models, "llm/qwen3.5-9b-q4_k_m/m.gguf", 50)
        try put(models, "transcription/breeze-asr-25-ggml-q8_0/m.bin", 40)
        try put(models, "transcription/breeze-asr-25-4bit/m.bin", 30)
        try put(models, "transcription/parakeet-v3/m.bin", 20)
        try put(models, hyPath(models), 11)
        try put(models, "translation/hy-mt2/oldrev/m.gguf", 4)
        try put(models, "translation/en-zh/m.bin", 12)
        try put(models, "translation/.mm2t-translation", 1)
        try put(models, "nemotron-3-diarization/m.bin", 7)
        try put(models, "eres2netv2-eda0bf86.onnx", 3)
        try put(models, "campplus/m.onnx", 5)
        try put(models, "mystery/x", 2)
        try put(models, ".DS_Store", 1)

        let usage = try StorageUsage.measure(paths)
        #expect(usage.size(of: .llm) == 50)
        #expect(usage.size(of: .transcription) == 90)
        #expect(usage.size(of: .translation) == 28)
        #expect(usage.size(of: .speaker) == 15)
        #expect(usage.size(of: .other) == 3)
        #expect(usage.models == 186)
        #expect(Set(usage.legacyModels.map(\.path)) == ["transcription/breeze-asr-25-4bit", "translation/hy-mt2/oldrev", "campplus", "mystery"])
    }

    @Test func removalDeletesOnlyThatFolderInsideTheResolvedModelsDirectory() throws {
        let (paths, models, base) = try makeModels()
        defer { try? FileManager.default.removeItem(at: base) }
        try put(models, "transcription/breeze-asr-25-4bit/m.bin", 30)
        try put(models, "transcription/parakeet-v3/m.bin", 20)
        try StorageUsage.removeLegacyModel("transcription/breeze-asr-25-4bit", paths)
        let files = FileManager.default
        #expect(!files.fileExists(atPath: models.appending(path: "transcription/breeze-asr-25-4bit").path))
        #expect(files.fileExists(atPath: models.appending(path: "transcription/parakeet-v3/m.bin").path))
        #expect((try? files.destinationOfSymbolicLink(atPath: paths.models.path)) != nil)
    }

    @Test func removalRefusesInUseFoldersParentsAndEscapes() throws {
        let (paths, models, base) = try makeModels()
        defer { try? FileManager.default.removeItem(at: base) }
        try put(models, "transcription/parakeet-v3/m.bin", 20)
        try put(models, "llm/qwen3.5-9b-q4_k_m/m.gguf", 50)
        try put(models, hyPath(models), 11)
        try put(models, "nemotron-3-diarization/m.bin", 7)
        try put(models, "eres2netv2-eda0bf86.onnx", 3)
        try put(base, "outside/keep", 1)
        let refused = ["transcription/parakeet-v3", "transcription", "llm", "llm/qwen3.5-9b-q4_k_m", "translation",
                       "translation/hy-mt2", String(hyPath(models).split(separator: "/").dropLast().joined(separator: "/")), "nemotron-3-diarization", "eres2netv2-eda0bf86.onnx",
                       "transcription/parakeet-v3/m.bin", "", ".", "..", "../outside", "transcription/../../outside"]
        for path in refused {
            #expect(throws: StorageUsage.RemovalError.self) { try StorageUsage.removeLegacyModel(path, paths) }
        }
        let files = FileManager.default
        #expect(files.fileExists(atPath: models.appending(path: "transcription/parakeet-v3/m.bin").path))
        #expect(files.fileExists(atPath: models.appending(path: "llm/qwen3.5-9b-q4_k_m/m.gguf").path))
        #expect(files.fileExists(atPath: base.appending(path: "outside/keep").path))
    }

    @Test func everyCurrentDefinitionIsInUse() throws {
        let (_, models, base) = try makeModels()
        defer { try? FileManager.default.removeItem(at: base) }
        for folder in ModelCatalog.currentFolders(in: models) { try put(models, folder.path + "/m.bin", 1) }
        #expect(ModelCatalog.units(in: models).allSatisfy { !$0.isLegacy })
    }
}
