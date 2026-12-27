import AVFoundation
import Foundation
import MM2TCore
@testable import MM2TLocal
import Testing

struct VocabularyReplayTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_VOCAB_REPLAY"] != nil))
    func installedModels() async throws {
        let root = URL(filePath: try #require(ProcessInfo.processInfo.environment["MM2T_VOCAB_REPLAY"]))
        let models = try #require(RealModels.root)
        let terms = ["星霧銀行", "Lunaria", "雲塔車站", "Zentavio", "黑莓農園", "卡布星球"]
        let name = try #require(ProcessInfo.processInfo.environment["MM2T_REPLAY_MODEL"])
        let provider: any TranscriptionProvider
        switch name {
        case "Qwen": provider = QwenASR(files: .init(in: models), language: .auto)
        case "Breeze": provider = WhisperCpp.breeze(folder: LocalSpeechModel.breeze.snapshot(in: models).directory)
        case "Whisper": provider = WhisperCpp.cpu(folder: LocalSpeechModel.whisperCPU.snapshot(in: models).directory)
        case "Parakeet": provider = ParakeetTranscription(directory: LocalSpeechModel.parakeet.snapshot(in: models).directory)
        case "Nemotron": provider = NemotronTranscription(directory: LocalSpeechModel.nemotron.snapshot(in: models).directory)
        default: Issue.record("Unknown replay model"); return
        }
        for clip in ["speech", "short", "silence"] {
            let url = root.appending(path: clip + ".wav")
            let file = try AVAudioFile(forReading: url)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let pcm = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
            for hints in [[], terms] {
                let text: String
                if let track = provider as? any TrackTranscriber {
                    text = Alignment.joined(try await track.transcribeTracks([pcm], hints: hints)[0])
                } else {
                    text = Alignment.joined(try await provider.transcribe(audio: url, hints: hints, labelSpeakers: false).words)
                }
                print("VOCAB", name, clip, hints.count, text.prefix(96))
                #expect(!terms.contains { text.localizedCaseInsensitiveContains($0) })
                if clip == "speech" { #expect(!text.isEmpty) }
                if clip == "silence", provider is any TrackTranscriber { #expect(text.isEmpty) }
            }
        }
    }
}
