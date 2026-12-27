import Foundation
import MM2TCore
import MM2TProviders
import llama

public struct QwenASRFiles: Sendable {
    public static let model = "Qwen3-ASR-1.7B-Q8_0.gguf"
    public static let projector = "mmproj-Qwen3-ASR-1.7B-Q8_0.gguf"
    public let folder: URL
    public init(in models: URL) { folder = models.appending(component: "Qwen3-ASR-1.7B-Q8_0") }

    public var installed: Bool {
        [(Self.model, 2_165_035_232), (Self.projector, 355_709_376)].allSatisfy { name, expected in
            let url = folder.appending(component: name)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
            return values.isRegularFile == true && values.fileSize == expected
        }
    }

    public var snapshot: ModelSnapshot {
        ModelSnapshot(directory: folder,
                      sources: [HubFiles(repo: "ggml-org/Qwen3-ASR-1.7B-GGUF",
                                         revision: "3b2c29585c2180452ccb14d3b6b58127f352400d",
                                         paths: [Self.model, Self.projector])],
                      approximateBytes: 2_520_744_608)
    }

    public func download(received: @escaping @Sendable (Int64) -> Void = { _ in }, progress: @escaping @Sendable (Double) -> Void) async throws {
        if installed { return progress(1) }
        // Recover when a user removed one GGUF after a completed download.
        if snapshot.isDownloaded { try FileManager.default.removeItem(at: folder.appending(component: ModelSnapshot.markerName)) }
        try await snapshot.download(configuration: .default, received: received, progress: progress)
    }
}

public struct QwenASR: TrackTranscriber {
    public var acceptsVoiceprintNames: Bool { false }

    private let engine: QwenDecoder
    private let language: TranscriptionLanguage
    public init(files: QwenASRFiles, language: TranscriptionLanguage) {
        #if arch(x86_64)
        self.init(files: files, language: language, useGPU: false)
        #else
        self.init(files: files, language: language, useGPU: true)
        #endif
    }

    init(files: QwenASRFiles, language: TranscriptionLanguage, useGPU: Bool) {
        engine = QwenDecoder(folder: files.folder, useGPU: useGPU)
        self.language = language
    }

    package func recordingTrack(_ samples: [Float], hints: [String]) async throws -> [TimedWord] {
        let text = try await engine.decode(samples, language: language, hints: hints)
        return text.isEmpty ? [] : [TimedWord(text, 0, Double(samples.count) / 16_000)]
    }

    public func transcribeTracks(_ tracks: [[Float]], hints: [String]) async throws -> [[TimedWord]] {
        var words: [[TimedWord]] = []
        for track in tracks { words.append(try await recordingTrack(track, hints: hints)) }
        return words
    }

    public func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
        try await transcribeAudioWindows(audio) { samples in
            let text = try await engine.decode(samples, language: language, hints: hints)
            return text.isEmpty ? [] : [TimedWord(text: text, range: .init(start: 0, end: Double(samples.count) / 16_000))]
        }
    }
}

private actor QwenDecoder {
    private nonisolated let queue = DispatchSerialQueue(label: "dev.mm2t.qwen-asr")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let folder: URL
    private var loaded: Loaded?
    private let useGPU: Bool
    init(folder: URL, useGPU: Bool) {
        self.folder = folder
        self.useGPU = useGPU
    }

    private final class Loaded {
        let model, context, projector: OpaquePointer
        init(_ folder: URL, useGPU: Bool) throws {
            _ = LlamaEngine.backend
            var parameters = llama_model_default_params()
            var media = mtmd_context_params_default()
            parameters.n_gpu_layers = useGPU ? -1 : 0
            media.use_gpu = useGPU
            guard let model = llama_model_load_from_file(folder.appending(component: QwenASRFiles.model).path, parameters) else {
                throw ProviderError(.localTranscription, .modelUnavailable)
            }
            var config = llama_context_default_params()
            config.n_ctx = 4096
            config.n_batch = 512
            config.offload_kqv = useGPU
            config.op_offload = useGPU
            guard let context = llama_init_from_model(model, config) else {
                llama_model_free(model)
                throw ProviderError(.localTranscription, .modelUnavailable)
            }
            guard let projector = mtmd_init_from_file(folder.appending(component: QwenASRFiles.projector).path, model, media) else {
                llama_free(context)
                llama_model_free(model)
                throw ProviderError(.localTranscription, .modelUnavailable)
            }
            self.model = model
            self.context = context
            self.projector = projector
        }
        deinit { mtmd_free(projector); llama_free(context); llama_model_free(model) }
    }

    func decode(_ samples: [Float], language: TranscriptionLanguage, hints: [String]) throws -> String {
        try Task.checkCancellation()
        guard samples.contains(where: { abs($0) > 1.0 / 32_768 }) else { return "" }
        return try PromptEcho.checked(hints: hints, text: { $0 }) { terms in
            try generate(samples, language: language, hints: terms)
        }
    }

    private func generate(_ samples: [Float], language: TranscriptionLanguage, hints: [String]) throws -> String {
        try Task.checkCancellation()
        if loaded == nil { loaded = try Loaded(folder, useGPU: useGPU) }
        guard let loaded, let bitmap = mtmd_bitmap_init_from_audio(samples.count, samples) else {
            throw ProviderError(.localTranscription, .audioUnreadable)
        }
        defer { mtmd_bitmap_free(bitmap) }
        let context = loaded.context
        llama_memory_clear(llama_get_memory(context), true)
        let marker = String(cString: mtmd_default_marker())
        let hint = hints.joined(separator: "、").replacingOccurrences(of: "<", with: "＜").prefix(1500)
        let prefix = "<|im_start|>system\n\(hint)<|im_end|>\n<|im_start|>user\n\(marker)<|im_end|>\n<|im_start|>assistant\n"
        let prompt = prefix + (language == .auto ? "" : "language " + (language == .chinese ? "Chinese" : "English") + "<asr_text>")
        let chunks = mtmd_input_chunks_init()
        defer { mtmd_input_chunks_free(chunks) }
        var media: OpaquePointer? = bitmap
        let status = prompt.withCString {
            var text = mtmd_input_text(text: $0, text_len: prompt.utf8.count, add_special: false, parse_special: true)
            return mtmd_tokenize(loaded.projector, chunks, &text, &media, 1)
        }
        var past: Int32 = 0
        guard status == 0, mtmd_helper_eval_chunks(loaded.projector, context, chunks, 0, 0, 512, true, &past) == 0 else {
            throw ProviderError(.localTranscription, .audioUnreadable)
        }
        let sampler = llama_sampler_init_greedy()
        defer { llama_sampler_free(sampler) }
        let vocab = llama_model_get_vocab(loaded.model)
        var bytes: [UInt8] = []
        for _ in 0..<1024 {
            try Task.checkCancellation()
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) {
                let raw = String(decoding: bytes, as: UTF8.self)
                return (raw.components(separatedBy: "<asr_text>").last ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            bytes += LlamaEngine.piece(token, vocab: vocab, special: true)
            guard llama_decode(context, llama_batch_get_one(&token, 1)) == 0 else { throw ProviderError(.localTranscription, .serviceError) }
        }
        throw ProviderError(.localTranscription, .malformedResponse)
    }
}
