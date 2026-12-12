import Foundation
import MM2TDiarization
import MM2TLocal

public enum ModelCategory: String, CaseIterable, Sendable {
    case transcription, translation, llm, speaker, other
}

/// A model folder (or loose file) directly addressed by the catalog, with its size.
public struct ModelEntry: Sendable, Equatable {
    /// Path relative to the Models directory, such as `transcription/breeze-asr-25-4bit`.
    public let path: String
    public let category: ModelCategory
    public let size: Int64
    /// No current model definition uses it, so it can be removed.
    public let isLegacy: Bool
}

/// Knows which folders under the Models directory the current model definitions use.
public enum ModelCatalog {
    struct Unit: Equatable {
        let path: String
        let category: ModelCategory
        let isLegacy: Bool
    }

    /// Folders that the current definitions use, relative to `models`.
    static func currentFolders(in models: URL) -> [(path: String, category: ModelCategory)] {
        func relative(_ url: URL) -> String {
            let base = models.path.hasSuffix("/") ? models.path : models.path + "/"
            return url.path.hasPrefix(base) ? String(url.path.dropFirst(base.count)) : url.lastPathComponent
        }
        var result: [(String, ModelCategory)] = []
        for model in LocalSpeechModel.allCases { result.append((relative(model.snapshot(in: models).directory), .transcription)) }
        result.append((relative(LocalTranscriptionModel.breezeGGML(in: models).snapshot.directory), .transcription))
        result.append((relative(CohereFiles(in: models).snapshot.directory), .transcription))
        result.append((relative(QwenASRFiles(in: models).folder), .transcription))
        result.append((relative(LocalLLMModel.qwen35(in: models).snapshot.directory), .llm))
        let translation = TranslationModels.mozilla(in: models)
        for direction in translation.directions {
            result.append((relative(translation.directory.appending(path: direction.folder)), .translation))
        }
        // The file sits in a pinned-revision folder; the revision folder is the unit.
        result.append((relative(HyTranslationModels(in: models).file.deletingLastPathComponent()), .translation))
        for name in DiarizationModels(directory: models).currentEntryNames { result.append((name, .speaker)) }
        return result
    }

    /// Voiceprint and diarization folders that earlier versions left behind. No current definition names them.
    static let oldSpeakerFolders: Set<String> = ["campplus", "speaker-diarization"]

    /// Splits `models` into units: a current model, an unused folder, or a loose file.
    static func units(in models: URL) -> [Unit] {
        let current = currentFolders(in: models)
        let files = FileManager.default
        var units: [Unit] = []
        func walk(_ directory: String, inherited: ModelCategory?) {
            let url = directory.isEmpty ? models : models.appending(path: directory)
            guard let children = try? files.contentsOfDirectory(
                at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let path = directory.isEmpty ? child.lastPathComponent : directory + "/" + child.lastPathComponent
                if let match = current.first(where: { $0.path == path }) {
                    units.append(Unit(path: path, category: match.category, isLegacy: false))
                } else if let inside = current.first(where: { $0.path.hasPrefix(path + "/") }) {
                    walk(path, inherited: inside.category)
                } else {
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    let folder = values?.isDirectory == true && values?.isSymbolicLink != true
                    let category = inherited ?? (oldSpeakerFolders.contains(child.lastPathComponent) ? .speaker : .other)
                    units.append(Unit(path: path, category: category, isLegacy: folder && !child.lastPathComponent.hasPrefix(".")))
                }
            }
        }
        walk("", inherited: nil)
        return units
    }

    /// Whether `path` is a folder that may be removed: unused by every current model definition.
    static func isRemovable(_ path: String, in models: URL) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        return units(in: models).contains { $0.path == path && $0.isLegacy }
    }
}

public struct StorageUsage: Sendable {
    public private(set) var total: Int64 = 0
    public private(set) var recordings: Int64 = 0
    public private(set) var models: Int64 = 0
    /// Every model folder and loose file under Models, with its category and size.
    public private(set) var modelEntries: [ModelEntry] = []

    public var legacyModels: [ModelEntry] { modelEntries.filter(\.isLegacy) }

    public func size(of category: ModelCategory) -> Int64 {
        modelEntries.filter { $0.category == category }.reduce(0) { $0 + $1.size }
    }

    public static func measure(_ paths: AppPaths) throws -> Self {
        var usage = Self()
        let files = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        for child in try files.contentsOfDirectory(at: paths.root, includingPropertiesForKeys: keys) {
            let name = child.lastPathComponent
            let root = child.resolvingSymlinksInPath()
            func count(_ file: URL, _ values: URLResourceValues) {
                guard values.isRegularFile == true, let size = values.fileSize else { return }
                usage.total += Int64(size)
                if name == paths.models.lastPathComponent { usage.models += Int64(size) }
                if (name == paths.recordings.lastPathComponent || name == paths.meetings.lastPathComponent),
                   ["wav", "m4a", "mp3", "flac", "aiff", "caf", "mp4", "aac", "ogg"].contains(file.pathExtension.lowercased()) {
                    usage.recordings += Int64(size)
                }
            }
            let values = try root.resourceValues(forKeys: Set(keys))
            if values.isDirectory != true { count(root, values); continue }
            var failure: Error?
            guard let entries = files.enumerator(at: root, includingPropertiesForKeys: keys,
                                                  errorHandler: { _, error in failure = error; return false }) else {
                throw CocoaError(.fileReadUnknown)
            }
            for case let file as URL in entries {
                try Task.checkCancellation()
                count(file, try file.resourceValues(forKeys: Set(keys)))
            }
            if let failure { throw failure }
        }
        usage.modelEntries = try entries(in: paths.models.resolvingSymlinksInPath())
        return usage
    }

    private static func entries(in models: URL) throws -> [ModelEntry] {
        guard FileManager.default.fileExists(atPath: models.path) else { return [] }
        return try ModelCatalog.units(in: models).map { unit in
            ModelEntry(path: unit.path, category: unit.category,
                       size: try bytes(under: models.appending(path: unit.path)),
                       isLegacy: unit.isLegacy)
        }
    }

    private static func bytes(under url: URL) throws -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        var size: Int64 = 0
        if let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true {
            return Int64(values.fileSize ?? 0)
        }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return 0 }
        for case let file as URL in walker {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true { size += Int64(values.fileSize ?? 0) }
        }
        return size
    }

    public enum RemovalError: Error, Equatable { case notRemovable(String) }

    /// Removes one unused model folder inside the real Models directory. Never follows or removes the
    /// Models symlink, and refuses anything a current model definition uses or sits inside.
    public static func removeLegacyModel(_ path: String, _ paths: AppPaths) throws {
        let models = paths.models.resolvingSymlinksInPath()
        guard ModelCatalog.isRemovable(path, in: models) else { throw RemovalError.notRemovable(path) }
        let target = models.appending(path: path)
        let base = models.standardizedFileURL.path + "/"
        guard target.standardizedFileURL.path.hasPrefix(base) else { throw RemovalError.notRemovable(path) }
        try FileManager.default.removeItem(at: target)
    }
}
