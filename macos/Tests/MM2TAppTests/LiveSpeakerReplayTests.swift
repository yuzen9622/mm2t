import Foundation
import MM2TCore
import MM2TDiarization
import MM2TSystem
import Testing
@testable import MM2TApp

/// Opt in with MM2T_LIVE_SPEAKER_FIXTURES pointing to a folder of 16 kHz mono
/// WAV files and adjacent JSON arrays of {person, start, end} in seconds.
/// Use disjoint reference identities per recording. The recognizer receives
/// only caption times and a deliberately constant provider label.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MM2T_LIVE_SPEAKER_FIXTURES"] != nil,
                                        "requires labeled local speech and installed diarization models"))
struct LiveSpeakerReplayTests {
    struct Phrase: Decodable {
        let person: String
        let start: Double
        let end: Double
    }

    @Test func continuousSpeakerIdentity() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MM2T_LIVE_SPEAKER_FIXTURES"])
        let files = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        try #require(!files.isEmpty)
        let models = DiarizationModels.applicationSupport
        try #require(models.isDownloaded)
        let embedder = VoiceprintEmbedder(models: models)
        let factory = NemotronDiarizer(models: models, embedder: embedder)
        for file in files {
            let labels = file.deletingPathExtension().appendingPathExtension("json")
            let phrases = try JSONDecoder().decode([Phrase].self, from: Data(contentsOf: labels))
            try #require(!phrases.isEmpty)
            try await replay(file, phrases: phrases, factory: factory, embedder: embedder)
        }
    }

    private func replay(_ file: URL, phrases: [Phrase], factory: NemotronDiarizer, embedder: VoiceprintEmbedder) async throws {
        let root = try temporaryDirectory()
        let mic = root.appending(path: "input.wav")
        let writer = try WAVWriter(url: mic, sampleRate: 16_000)
        let audio = try WAVFormat.read(file)
        try #require(audio.sampleRate == 16_000)
        let store = try VoiceprintStore(fileURL: root.appending(path: "voiceprints.json"))
        let pipeline = MeetingProcessingPipeline(library: MeetingLibrary(root: root), voiceprints: store,
            diarizer: factory, embedder: embedder, transcription: TranscriptionChain([]), llm: nil,
            thresholds: .eres2NetV2, vocabulary: [])
        let session = try await factory.makeStreamingSession()
        let processor = LiveRecordingProcessor(pipeline: pipeline, session: session, scratch: root, checkpointsEnabled: false)
        let captions = LiveCaptions()
        captions.set(.live)
        let transcript = LiveTranscript()
        transcript.begin()
        let spans = phrases.enumerated().map { index, phrase in
            CaptionSpan(text: "[\(index)]", range: .init(start: phrase.start, end: phrase.end), speaker: "one-source")
        }
        var next = 0
        var assignments: [String: Int] = [:]
        var committed: [Int: Int] = [:]
        for end in stride(from: 8_000, through: audio.samples.count, by: 8_000) {
            writer.appendPCM(Array(audio.samples[(end - 8_000)..<end]))
            try writer.flush()
            let time = Double(end) / 16_000
            var final: [CaptionSpan] = []
            while next < spans.count && spans[next].range.end <= time {
                final.append(spans[next])
                next += 1
            }
            let partial = spans.dropFirst(next).filter { $0.range.start < time }.map {
                CaptionSpan(text: $0.text, range: .init(start: $0.range.start, end: time), speaker: $0.speaker)
            }
            captions.receive(.timed(final: final, partial: partial))
            let voices = try await processor.captionVoices(mic: mic, remote: mic, mode: .inPerson, turns: captions.timedTurns)
            transcript.previewVoices(try #require(voices))
            let rows = transcript.conversationBubbles(from: captions, recognizing: true)
            for i in spans.indices where spans[i].range.start < time {
                let matches = rows.filter { $0.text.contains(spans[i].text) }
                try #require(matches.count == 1, "\(file.lastPathComponent) phrase \(i) at \(time)")
                let number = matches[0].speakerNumber
                if let first = committed[i] { try #require(number == first, "Changed confirmed attribution") }
                guard let number else { continue }
                let person = phrases[i].person
                if let expected = assignments[person] {
                    try #require(number == expected, "\(file.lastPathComponent) split speaker at phrase \(i)")
                } else {
                    try #require(!assignments.values.contains(number), "\(file.lastPathComponent) merged two speakers")
                    assignments[person] = number
                }
                committed[i] = number
            }
        }
        try writer.close()
        #expect(committed.count == phrases.count, "\(file.lastPathComponent) has unresolved speech")
        #expect(await store.allPersons().isEmpty)
    }
}
