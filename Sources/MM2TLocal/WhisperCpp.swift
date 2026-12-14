import CWhisperCPU
import Foundation
import MM2TCore
import MM2TProviders

/// Both the live-edge recorder and file import use the same resident model.
public protocol TrackTranscriber: TranscriptionProvider {
    func transcribeTracks(_ tracks: [[Float]], hints: [String]) async throws -> [[TimedWord]]
}

extension LocalTranscription: TrackTranscriber {}

/// Whisper models in whisper.cpp's format. Captions and recorded audio share one loaded model.
/// Captions go first: a recording piece waits for the GPU while captions are being decoded, and a
/// caption waits at most for the one track window already running. Two decoders running at
/// once on the GPU were slower for both.
public struct WhisperCpp: TrackTranscriber, ClipTranscriber {
    public var acceptsVoiceprintNames: Bool { false }
    static let cpuModelFile = "ggml-base.bin"
    static let breezeModelFile = "ggml-breeze-asr-25-q8_0.bin"
    static let vadModelFile = "ggml-silero-v6.2.0.bin"
    private let decoder: Decoder
    private let gpu: Turns
    private let language: TranscriptionLanguage

    /// Whisper Base on the CPU, for Intel Macs.
    public static func cpu(folder: URL) -> Self {
        Self(weights: Weights(file: folder.appending(path: cpuModelFile), gpu: false), vad: nil)
    }

    /// Breeze-ASR-25 in 8-bit on the GPU. Recorded audio skips the stretches the VAD model hears no
    /// speech in: they cost decode time and are where Whisper invents text.
    public static func breeze(folder: URL) -> Self {
        Self(weights: Weights(file: folder.appending(path: breezeModelFile), gpu: true), vad: folder.appending(path: vadModelFile))
    }

    private init(weights: Weights, vad: URL?) {
        decoder = Decoder(weights: weights, vad: vad)
        gpu = Turns()
        language = .auto
    }

    private init(decoder: Decoder, gpu: Turns, language: TranscriptionLanguage) {
        self.decoder = decoder
        self.gpu = gpu
        self.language = language
    }

    public var usesSpeechBoundaries: Bool { decoder.hasVAD }

    public func pause(mic: [Int16], remote: [Int16], earliest: Int) async throws -> Int? {
        try await decoder.pause(mic: mic, remote: remote, earliest: earliest)
    }

    public func speaking(_ language: TranscriptionLanguage) -> Self { Self(decoder: decoder, gpu: gpu, language: language) }
    public func prepare() async throws { try await cancellableInference { try await decoder.prepare() } }

    public func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
        try await transcribeAudioWindows(audio) { samples in
            try await gpu.run(urgent: false) {
                try await decoder.decode(samples, language: language.code, hints: hints, skipSilence: true).words
            }
        }
    }

    package func recordingTrack(_ samples: [Float], hints: [String]) async throws -> (words: [TimedWord], context: String) {
        try await gpu.run(urgent: false) {
            try await decoder.decode(samples, language: language.code, hints: hints, skipSilence: true, recording: true)
        }
    }

    public func transcribeTracks(_ tracks: [[Float]], hints: [String]) async throws -> [[TimedWord]] {
        var result: [[TimedWord]] = []
        for track in tracks {
            result.append(try await recordingTrack(track, hints: hints).words)
        }
        return result
    }

    /// A caption window is short and its edges matter, so the VAD never trims it.
    public func transcribe(clip: [Float], request: StreamingTranscriptionRequest) async throws -> String {
        let pcm = LocalTranscription.resampled(clip, from: request.sampleRate, to: 16_000)
        return Alignment.joined(try await gpu.run(urgent: true) {
            try await decoder.decode(pcm, language: request.languageCode, hints: request.hints, skipSilence: false).words
        })
    }
}

/// Hands the decoder to one caller at a time. Urgent callers go first, and the others wait until
/// no urgent work has run for `quiet`: while people talk, captions keep the GPU, and recording
/// pieces catch up in the pauses or after the meeting.
actor Turns {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let quiet: Duration
    private var busy = false
    private var lastUrgent: ContinuousClock.Instant?
    private var urgent: [Waiter] = []
    private var others: [Waiter] = []
    private var wake: Task<Void, Never>?

    init(quiet: Duration = .milliseconds(1500)) { self.quiet = quiet }

    func run<T: Sendable>(urgent isUrgent: Bool, _ work: @Sendable () async throws -> T) async throws -> T {
        try await take(urgent: isUrgent)
        defer { pass(afterUrgent: isUrgent) }
        return try await work()
    }

    private var isQuiet: Bool { lastUrgent.map { $0 + quiet <= .now } ?? true }

    private func take(urgent isUrgent: Bool) async throws {
        try Task.checkCancellation()
        if !busy, isUrgent || isQuiet { busy = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(id: id, continuation: continuation)
                if isUrgent { urgent.append(waiter) } else { others.append(waiter) }
                grantNext()
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        if let index = urgent.firstIndex(where: { $0.id == id }) {
            urgent.remove(at: index).continuation.resume(throwing: CancellationError())
        } else if let index = others.firstIndex(where: { $0.id == id }) {
            others.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func pass(afterUrgent: Bool) {
        if afterUrgent { lastUrgent = .now }
        busy = false
        grantNext()
    }

    private func grantNext() {
        guard !busy else { return }
        if !urgent.isEmpty {
            busy = true
            urgent.removeFirst().continuation.resume()
        } else if !others.isEmpty {
            if isQuiet {
                busy = true
                others.removeFirst().continuation.resume()
            } else if wake == nil, let lastUrgent {
                let deadline = lastUrgent + quiet
                wake = Task {
                    try? await Task.sleep(until: deadline)
                    await self.woke()
                }
            }
        }
    }

    private func woke() {
        wake = nil
        grantNext()
    }
}

/// The weights, loaded on first use and kept until every decoder using them is gone.
private final class Weights: @unchecked Sendable {
    private let file: URL
    private let gpu: Bool
    private let lock = NSLock()
    private var model: OpaquePointer?

    init(file: URL, gpu: Bool) {
        self.file = file
        self.gpu = gpu
    }

    deinit { if let model { mm2t_whisper_model_free(model) } }

    func loaded() throws -> OpaquePointer {
        try lock.withLock {
            if let model { return model }
            guard let loaded = mm2t_whisper_model_load(file.path, gpu) else {
                throw ProviderError(.localTranscription, .modelUnavailable).asTranscriptionError
            }
            model = loaded
            return loaded
        }
    }
}

private actor Decoder {
    private nonisolated let queue = DispatchSerialQueue(label: "dev.mm2t.whisper")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private final class Model {
        let context: OpaquePointer
        // Freed after this decoder's state.
        private let weights: Weights

        init(weights: Weights, vad: URL?) throws {
            guard let context = mm2t_whisper_load(try weights.loaded(), vad?.path) else {
                throw ProviderError(.localTranscription, .modelUnavailable).asTranscriptionError
            }
            self.context = context
            self.weights = weights
        }

        deinit { mm2t_whisper_free(context) }
    }

    private let weights: Weights
    private let vad: URL?
    private var model: Model?

    init(weights: Weights, vad: URL?) {
        self.weights = weights
        self.vad = vad
    }

    nonisolated var hasVAD: Bool { vad != nil }

    func pause(mic: [Int16], remote: [Int16], earliest: Int) throws -> Int? {
        try prepare()
        guard let model, mic.count == remote.count else { return nil }
        let cut = mm2t_whisper_pause(model.context, mic.map { Float($0) / 32768 },
                                     remote.map { Float($0) / 32768 }, Int32(mic.count), Int32(earliest))
        return cut >= 0 ? Int(cut) : nil
    }

    func prepare() throws {
        try Task.checkCancellation()
        if model == nil { model = try Model(weights: weights, vad: vad) }
    }

    nonisolated func decode(_ samples: [Float], language: String?, hints: [String], skipSilence: Bool, recording: Bool = false) async throws -> (words: [TimedWord], context: String) {
        let cancelled = Flag()
        return try await withTaskCancellationHandler {
            try await cancellableInference {
                try await self.words(samples, language: language, hints: hints, skipSilence: skipSilence, recording: recording, cancelled: cancelled)
            }
        } onCancel: { cancelled.set(true) }
    }

    private func words(_ samples: [Float], language: String?, hints: [String], skipSilence: Bool, recording: Bool, cancelled: Flag) throws -> (words: [TimedWord], context: String) {
        try PromptEcho.checked(hints: hints, text: { Alignment.joined($0.words) }) { terms in
            try generate(samples, language: language, hints: terms, skipSilence: skipSilence, recording: recording, cancelled: cancelled)
        }
    }

    private func generate(_ samples: [Float], language: String?, hints: [String], skipSilence: Bool,
                          recording: Bool, cancelled: Flag) throws -> (words: [TimedWord], context: String) {
        // A muted PCM16 track may contain only zeros or one rounding bit after conversion.
        // Sending that window to Whisper can invent a speaker on a silent microphone.
        try Task.checkCancellation()
        guard samples.contains(where: { abs($0) > 1.0 / 32_768 }) else { return ([], "") }
        try prepare()
        guard let context = model?.context else { throw ProviderError(.localTranscription, .modelUnavailable).asTranscriptionError }
        try Task.checkCancellation()
        let count = mm2t_whisper_decode(context, samples, Int32(samples.count), language ?? "auto",
                                        hints.joined(separator: "、"), skipSilence, recording, { state in
            Unmanaged<Flag>.fromOpaque(state!).takeUnretainedValue().get
        }, Unmanaged.passUnretained(cancelled).toOpaque())
        try Task.checkCancellation()
        guard count >= 0 else { throw TranscriptionError.failed("Whisper transcription failed.") }
        var result: [TimedWord] = []
        var original = ""
        let duration = Double(samples.count) / 16_000
        for index in 0..<count {
            var start: Int64 = 0, end: Int64 = 0
            guard let segment = mm2t_whisper_segment(context, index, &start, &end) else { continue }
            if recording { original += String(cString: segment) }
            let from = min(duration, max(0, Double(start) / 100))
            let until = min(duration, max(from, Double(end) / 100))
            var tokens = WhisperWords()
            for token in 0..<mm2t_whisper_token_count(context, index) {
                var t0: Int64 = 0, t1: Int64 = 0
                guard let bytes = mm2t_whisper_token(context, index, token, &t0, &t1) else { continue }
                let lower = min(until, max(from, Double(t0) / 100))
                let upper = min(until, max(lower, Double(t1) / 100))
                tokens.append(bytes: UnsafeRawBufferPointer(start: bytes, count: strlen(bytes)), start: lower, end: upper)
            }
            let words = tokens.finish()
            if words.isEmpty {
                let text = String(cString: segment).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { result.append(TimedWord(text, from, until)) }
            } else {
                result += words
            }
        }
        return (result, original)
    }
}

/// Whisper tokens can split a UTF-8 scalar or an English word. Keep both intact for alignment.
struct WhisperWords {
    private var bytes = Data()
    private var byteStart = 0.0
    private var pendingSpace = false
    private var word = ""
    private var wordStart = 0.0
    private var wordEnd = 0.0
    private var words: [TimedWord] = []

    mutating func append(bytes token: UnsafeRawBufferPointer, start: Double, end: Double) {
        if bytes.isEmpty { byteStart = start }
        bytes.append(contentsOf: token)
        guard let text = String(data: bytes, encoding: .utf8) else { return }
        bytes.removeAll(keepingCapacity: true)
        for character in text {
            if character.isWhitespace {
                flush()
                pendingSpace = true
                continue
            }

            // Han and kana have no required space between words. Preserve their token times,
            // while keeping punctuation inside strings such as "3.14" and "example.com".
            let separate = character.unicodeScalars.first?.properties.isIdeographic == true
                || (!character.isASCII && String(character).wholeMatch(of: /[\p{Hiragana}\p{Katakana}]/) != nil)
            if separate { flush() }
            if word.isEmpty {
                wordStart = byteStart
                if pendingSpace && !words.isEmpty { word = " " }
            }
            pendingSpace = false
            word.append(character)
            wordEnd = end
            if separate { flush() }
        }
    }

    mutating func finish() -> [TimedWord] {
        flush()
        return words
    }

    private mutating func flush() {
        if !word.isEmpty { words.append(TimedWord(word, wordStart, wordEnd)) }
        word = ""
    }
}
