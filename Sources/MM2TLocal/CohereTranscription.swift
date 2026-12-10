import AVFAudio
import CryptoKit
import Foundation
import MM2TCore

public struct CohereFiles: Sendable {
    static let filename = "cohere-transcribe-2-q8_0.gguf"
    private static let digest = "4f9e7fa9b5af1f4f993d6984f2218ffa38502a8578dc821f99aecefbea561820"
    public let snapshot: ModelSnapshot
    public var model: URL { snapshot.directory.appending(component: Self.filename) }
    private var verified: URL { snapshot.directory.appending(component: ".verified-" + Self.digest) }

    public init(in directory: URL) {
        snapshot = ModelSnapshot(directory: directory.appending(component: "Cohere-Transcribe-2-Q8"), sources: [
            HubFiles(repo: "cstr/cohere-transcribe-2.0-GGUF", revision: "22225efed010d41d55c7b6e188111088fab07be4", paths: [Self.filename])
        ], approximateBytes: 2_313_732_064)
    }

    public var installed: Bool {
        guard let size = try? model.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
        return Int64(size) == snapshot.approximateBytes && FileManager.default.fileExists(atPath: verified.path)
    }

    public func download(received: @escaping @Sendable (Int64) -> Void, progress: @escaping @Sendable (Double) -> Void) async throws {
        if installed { return progress(1) }
        if snapshot.isDownloaded { try FileManager.default.removeItem(at: snapshot.directory.appending(component: ModelSnapshot.markerName)) }
        try await snapshot.download(configuration: .default, received: received, progress: progress)
        let file = try FileHandle(forReadingFrom: model)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == Self.digest else {
            try FileManager.default.removeItem(at: model)
            throw LocalModelError.downloadFailed("Cohere Transcribe 2: SHA-256 mismatch")
        }
        try Data().write(to: verified, options: .atomic)
    }
}

public struct CohereTranscription: TranscriptionProvider {
    public let model: URL
    public let executable: URL
    public let language: TranscriptionLanguage

    public init(model: URL, executable: URL, language: TranscriptionLanguage) {
        self.model = model
        self.executable = executable
        self.language = language
    }

    public func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
        let input = try AVAudioFile(forReading: audio)
        let duration = Double(input.length) / input.processingFormat.sampleRate
        let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appending(component: "transcript")
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-m", model.path, "-f", audio.path, "-l", language.code ?? "auto", "-ojf", "-of", output.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        try await withTaskCancellationHandler {
            while process.isRunning { try? await Task.sleep(for: .milliseconds(100)); if Task.isCancelled { process.waitUntilExit(); throw CancellationError() } }
        } onCancel: { if process.isRunning { process.terminate() } }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw TranscriptionError.failed("CrispASR exited with status \(process.terminationStatus)") }
        return .unlabeled(try Self.decode(Data(contentsOf: output.appendingPathExtension("json")), duration: duration, language: language))
    }

    static func decode(_ data: Data, duration: Double, language: TranscriptionLanguage) throws -> [TimedWord] {
        struct Offset: Decodable { let from, to: Int }
        struct Word: Decodable { let text: String; let offsets: Offset }
        struct Segment: Decodable { let text: String; let offsets: Offset; let words: [Word]? }
        struct Result: Decodable { let transcription: [Segment] }
        func timed(_ text: String, _ offsets: Offset) -> TimedWord {
            let start = min(duration, max(0, Double(offsets.from) / 1000))
            return TimedWord(text, start, max(start, min(duration, Double(offsets.to) / 1000)))
        }
        let segments = try JSONDecoder().decode(Result.self, from: data).transcription
        let words: [TimedWord] = segments.flatMap { segment -> [TimedWord] in
            guard !segment.text.isEmpty else { return [] }
            var rest = segment.text[...], aligned: [TimedWord] = []
            for word in segment.words ?? [] where !word.text.isEmpty {
                guard let match = rest.range(of: word.text) else { return [timed(segment.text, segment.offsets)] }
                aligned.append(timed(String(rest[..<match.upperBound]), word.offsets))
                rest = rest[match.upperBound...]
            }
            guard let last = aligned.popLast() else { return [timed(segment.text, segment.offsets)] }
            aligned.append(TimedWord(text: last.text + rest, range: last.range))
            return aligned
        }
        return TaiwaneseTranscript.convert(words, language: language.code)
    }
}
