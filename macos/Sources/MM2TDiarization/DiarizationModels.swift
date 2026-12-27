import CryptoKit
import FluidAudio
import Foundation

public enum DiarizationModelError: Error, Equatable, Sendable {
    /// The models are not on disk. Diarizing never downloads; the app calls `DiarizationModels.download`.
    case missing(directory: URL)
    case downloadFailed(String)
}

/// Installed Nemotron-3 diarization and ERes2NetV2 voiceprint models.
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

    /// Names, directly under `directory`, of what the current models occupy.
    public var currentEntryNames: [String] { [Repo.nemotron3Diarization.folderName, speakerFile.lastPathComponent] }

    public var isDownloaded: Bool { nemotronIsComplete && voiceprintIsComplete }

    /// Whether only the voiceprint model is missing, as after updating from an earlier voiceprint model.
    public var needsCompleting: Bool { nemotronIsComplete && !voiceprintIsComplete }

    private let nemotronBytes: Int64 = 199_162_417
    private let speakerBytes: Int64 = 71_441_527
    private static let speakerSHA = "eda0bf86422a9725a3523d5a1d3d75dedf340664e0ba65cfc1c7b2a78b6cf0b5"
    private static let speakerURL = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_eres2netv2_sv_zh-cn_16k-common.onnx")!
    private var speakerFile: URL { directory.appending(path: "eres2netv2-eda0bf86.onnx") }
    public var downloadBytes: Int64 { nemotronBytes + speakerBytes }

    public func download(progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try await download(received: { _ in }, progress: progress)
    }

    public func download(received: @escaping @Sendable (Int64) -> Void, progress: @escaping @Sendable (Double) -> Void) async throws {
        let diarizerFraction = Double(nemotronBytes) / Double(downloadBytes)
        do {
            if !nemotronIsComplete {
                let meter = DownloadEstimate(total: nemotronBytes)
                _ = try await Nemotron3Models.loadFromHuggingFace(
                    config: .offline, cacheDirectory: directory,
                    progressHandler: {
                        if case .downloading = $0.phase { received(meter.delta($0.fractionCompleted)) }
                        progress(diarizerFraction * $0.fractionCompleted)
                    })
            }
            progress(diarizerFraction)
            if !voiceprintIsComplete {
                let meter = SpeakerDownloadMeter { bytes, delta in
                    received(delta)
                    progress(diarizerFraction + (1 - diarizerFraction) * min(1, Double(bytes) / Double(speakerBytes)))
                }
                let (temporary, response) = try await URLSession.shared.download(from: Self.speakerURL, delegate: meter)
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      Self.verified(temporary) else { throw DiarizationModelError.downloadFailed("Invalid ERes2NetV2 download") }
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                // Atomic installation also works when the download temp file lives on another volume.
                try Data(contentsOf: temporary, options: .mappedIfSafe).write(to: speakerFile, options: .atomic)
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

    func voiceprintModel() throws -> URL {
        guard voiceprintIsComplete else { throw DiarizationModelError.missing(directory: directory) }
        return speakerFile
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

    // Settings queries availability frequently. Recheck the digest when the installed file changes.
    private static let verifiedFiles = VerifiedModelFiles()
    private var voiceprintIsComplete: Bool {
        guard let attributes = try? speakerFile.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey]),
              attributes.fileSize == Int(speakerBytes), let date = attributes.contentModificationDate else { return false }
        let stamp = "\(date.timeIntervalSinceReferenceDate)-\(String(describing: attributes.fileResourceIdentifier))" as NSString
        if Self.verifiedFiles.object(forKey: speakerFile as NSURL) == stamp { return true }
        guard Self.verified(speakerFile) else { return false }
        Self.verifiedFiles.setObject(stamp, forKey: speakerFile as NSURL)
        return true
    }

    private static func verified(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == speakerSHA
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

// NSCache synchronizes access to its immutable keys and values across threads.
private final class VerifiedModelFiles: NSCache<NSURL, NSString>, @unchecked Sendable {}

private final class SpeakerDownloadMeter: NSObject, URLSessionDownloadDelegate {
    let report: @Sendable (Int64, Int64) -> Void
    init(report: @escaping @Sendable (Int64, Int64) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        report(totalBytesWritten, bytesWritten)
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
