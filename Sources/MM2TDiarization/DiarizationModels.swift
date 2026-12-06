import FluidAudio
import Foundation

public enum DiarizationModelError: Error, Equatable, Sendable {
    /// The models are not on disk. Diarizing never downloads; the app calls `DiarizationModels.download`.
    case missing(directory: URL)
    case downloadFailed(String)
}

/// Where the Nemotron-3 offline diarizer and the CAM++ voiceprint model live, in FluidAudio's
/// cache layout (`nemotron-3-diarization/`, `campplus/`), about 230 MB together.
public struct DiarizationModels: Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// `~/Library/Application Support/mm2t/Models` (inside the container when sandboxed).
    public static var applicationSupport: DiarizationModels {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return DiarizationModels(directory: base.appending(path: "mm2t/Models"))
    }

    public var isDownloaded: Bool { nemotronIsComplete && campPlusIsComplete }

    /// Whether only the voiceprint model is missing, as after updating from a WeSpeaker version.
    public var needsCompleting: Bool { nemotronIsComplete && !campPlusIsComplete }

    /// Both models' files as installed (Nemotron-3 199,162,417 bytes on 2026-11-16, CAM++ 29,418,980
    /// on 2026-11-17). Hugging Face serves them uncompressed, so this is also what a download fetches.
    private let nemotronBytes: Int64 = 199_162_417
    private let campPlusBytes: Int64 = 29_418_980
    public var downloadBytes: Int64 { nemotronBytes + campPlusBytes }

    /// Fetches whichever model is missing from Hugging Face. `progress` receives 0...1.
    /// Throws `DiarizationModelError.downloadFailed`; partial files resume on the next call.
    public func download(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try await download(received: { _ in }, progress: progress)
    }

    public func download(received: @escaping @Sendable (Int64) -> Void, progress: @escaping @Sendable (Double) -> Void) async throws {
        do {
            if !nemotronIsComplete {
                let meter = DownloadEstimate(total: nemotronBytes)
                _ = try await Nemotron3Models.loadFromHuggingFace(
                    config: .offline, cacheDirectory: directory,
                    progressHandler: {
                        if case .downloading = $0.phase { received(meter.delta($0.fractionCompleted)) }
                        progress(0.9 * $0.fractionCompleted)
                    })
            }
            progress(0.9)
            if !campPlusIsComplete {
                let meter = DownloadEstimate(total: campPlusBytes)
                try await ModelHub.download(
                    .campPlus, to: directory, progressHandler: {
                        // FluidAudio reserves the second half of whole-repo progress for compilation.
                        if case .downloading = $0.phase { received(meter.delta(2 * $0.fractionCompleted)) }
                        progress(0.9 + 0.1 * $0.fractionCompleted)
                    })
            }
        } catch {
            throw DiarizationModelError.downloadFailed(String(describing: error))
        }
        guard isDownloaded else { throw DiarizationModelError.downloadFailed("models incomplete after download") }
        progress(1)
    }

    func loadNemotron() async throws -> Nemotron3Models {
        guard nemotronIsComplete else { throw DiarizationModelError.missing(directory: directory) }
        // With the bundle, assets and weights marker present this only loads; it never downloads.
        return try await Nemotron3Models.loadFromHuggingFace(config: .offline, cacheDirectory: directory)
    }

    func loadCampPlus() throws -> CampPlusModels {
        guard campPlusIsComplete else { throw DiarizationModelError.missing(directory: directory) }
        return try CampPlusModels.load(from: campPlusDirectory)
    }

    /// Mirrors what `Nemotron3Models.loadFromHuggingFace` accepts without fetching: a compiled
    /// bundle, the silence embedding, and a weights marker for the current checkpoint (an older
    /// marker makes FluidAudio delete the cache and download again).
    private var nemotronIsComplete: Bool {
        let repo = directory.appending(path: Repo.nemotron3Diarization.folderName)
        let config = Nemotron3Config.offline
        let marker = try? String(
            contentsOf: repo.appending(path: ModelNames.Nemotron3.weightsVersionFile), encoding: .utf8)
        return marker?.trimmingCharacters(in: .whitespacesAndNewlines) == ModelNames.Nemotron3.weightsVersion
            && exists(repo.appending(path: "\(config.hubSubdirectory)/\(config.modelFileName)/coremldata.bin"))
            && exists(repo.appending(path: ModelNames.Nemotron3.silenceEmbeddingFile))
    }

    private var campPlusDirectory: URL { directory.appending(path: Repo.campPlus.folderName) }

    private var campPlusIsComplete: Bool {
        ModelNames.CampPlus.requiredModels.allSatisfy { exists(campPlusDirectory.appending(path: "\($0)/coremldata.bin")) }
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

// FluidAudio exposes byte-weighted progress, without raw network byte counts.
private final class DownloadEstimate: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64
    private var bytes: Int64 = 0

    init(total: Int64) { self.total = total }

    func delta(_ fraction: Double) -> Int64 {
        lock.withLock {
            let next = max(bytes, Int64(min(1, fraction) * Double(total)))
            defer { bytes = next }
            return next - bytes
        }
    }
}
