import Foundation
import MM2TCore
import Testing
@testable import MM2TLocal

struct WhisperCPUTests {
    @Test func mutedWindowsReturnNoSpeechEvenWithoutModelFiles() async throws {
        let decoder = WhisperCpp.cpu(folder: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let muted = (0..<16_000).map { Float($0 % 3 - 1) / 32_768 }
        let text = try await decoder.transcribe(clip: muted, request: .init(languageCode: "zh", hints: [], sampleRate: 16_000))
        #expect(text.isEmpty)
    }

    @Test(arguments: ["Version 3.14", "Open example.com", "café noir", "開會時間 3.14，請確認", "서울 회의"])
    func preservesRecognitionTextAcrossTokenBoundaries(_ source: String) {
        var tokens = WhisperWords()
        for (index, scalar) in source.unicodeScalars.enumerated() {
            Array(String(scalar).utf8).withUnsafeBytes {
                tokens.append(bytes: $0, start: Double(index), end: Double(index + 1))
            }
        }
        #expect(Alignment.joined(tokens.finish()) == source)
    }

    @Test func keepsSplitUTF8AndGroupsEnglishSubwordsWithTheirTimes() {
        var tokens = WhisperWords()
        let han = Array("好".utf8)
        for (bytes, start, end) in [(Array(han.prefix(2)), 0.0, 0.2), (Array(han.suffix(1)), 0.2, 0.4),
                                    (Array(" meet".utf8), 0.6, 0.8), (Array("ing".utf8), 0.8, 1.0)] {
            bytes.withUnsafeBytes { tokens.append(bytes: $0, start: start, end: end) }
        }
        let words = tokens.finish()
        #expect(words == [TimedWord("好", 0, 0.4), TimedWord(" meeting", 0.6, 1)])
    }

    @Test func captionsTakeTheDecoderBeforeWaitingRecordingWork() async throws {
        let turns = Turns(quiet: .milliseconds(100))
        let order = Order()
        let (release, holding) = AsyncStream<Void>.makeStream()
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let first = Task { try await turns.run(urgent: false) { didStart.yield(); for await _ in release {} } }
        for await _ in started { break }
        let recording = Task { try await turns.run(urgent: false) { await order.add("recording") } }
        try await Task.sleep(for: .milliseconds(50))
        let caption = Task { try await turns.run(urgent: true) { await order.add("caption") } }
        try await Task.sleep(for: .milliseconds(50))
        holding.finish()
        try await first.value
        try await recording.value
        try await caption.value
        #expect(await order.items == ["caption", "recording"])
    }

    @Test func aCancelledWaiterLeavesTheQueue() async throws {
        let turns = Turns(quiet: .zero)
        let (release, holding) = AsyncStream<Void>.makeStream()
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let first = Task { try await turns.run(urgent: false) { didStart.yield(); for await _ in release {} } }
        for await _ in started { break }
        let waiting = Task { try await turns.run(urgent: false) { 1 } }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        holding.finish()
        try await first.value
        #expect(try await turns.run(urgent: false) { 2 } == 2)
    }
}

extension WhisperCPUTests {
    @Test func recordingWorkWaitsForAPauseInTheCaptions() async throws {
        let turns = Turns(quiet: .milliseconds(300))
        try await turns.run(urgent: true) {}
        let clock = ContinuousClock()
        let start = clock.now
        try await turns.run(urgent: false) {}
        #expect(start.duration(to: clock.now) >= .milliseconds(250))
        let again = clock.now
        try await turns.run(urgent: false) {}
        #expect(again.duration(to: clock.now) < .milliseconds(200), "only captions start the quiet period")
    }
}

private actor Order {
    var items: [String] = []
    func add(_ item: String) { items.append(item) }
}
