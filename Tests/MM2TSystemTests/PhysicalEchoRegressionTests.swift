import Foundation
@testable import MM2TCore
import Testing
@testable import MM2TSystem

/// Original-volume mixed recording for which 98ff73f passed the microphone through unchanged.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MM2T_ORIGINAL_DOUBLE_TALK_RECORDING"] != nil))
struct PhysicalEchoRegressionTests {
    @Test func offlineCleaningPreservesTheOriginalDoubleTalkWaveform() throws {
        let path = try #require(ProcessInfo.processInfo.environment["MM2T_ORIGINAL_DOUBLE_TALK_RECORDING"])
        let root = URL(fileURLWithPath: path)
        let mic = root.appending(path: "mic.wav")
        let original = try WAVFormat.read(mic)
        let cleaned = try #require(try EchoRemover().clean(mic: mic, remote: root.appending(path: "remote.wav")))
        defer { try? FileManager.default.removeItem(at: cleaned.audio) }
        let processed = try WAVFormat.read(cleaned.audio)
        #expect(processed.samples == original.samples)
    }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["MM2T_ROUTE_SWITCH_RECORDING"] != nil))
struct PhysicalRouteChangeRegressionTests {
    @Test func fortyFiveSecondSwitchPreservesHeadsetInBothPaths() throws {
        let path = try #require(ProcessInfo.processInfo.environment["MM2T_ROUTE_SWITCH_RECORDING"])
        let directory = URL(fileURLWithPath: path)
        let mic = directory.appending(path: "mic.wav"), remote = directory.appending(path: "remote.wav")
        let heard = try WAVFormat.read(mic), played = try WAVFormat.read(remote)
        let changes = try OutputRouteChanges.read(beside: mic)
        #expect(changes == [45])
        let cleaner = RouteAwareEchoCleaner()
        let rate = heard.sampleRate
        var live = [Int16]()
        for start in stride(from: 0, to: heard.samples.count, by: 30 * rate) {
            let range = start..<min(start + 30 * rate, heard.samples.count)
            live += cleaner.clean(mic: Array(heard.samples[range]), remote: Array(played.samples[range]),
                                  start: start, rate: rate, changes: changes).samples
        }
        let cleaned = try #require(try EchoRemover().clean(mic: mic, remote: remote))
        defer { try? FileManager.default.removeItem(at: cleaned.audio) }
        let offline = try WAVFormat.read(cleaned.audio)
        #expect(offline.samples == live)
        #expect(live[(45 * rate)...] == heard.samples[(45 * rate)...])
    }
}

/// Replay the recognizer's saved timestamps, independently of any new ASR response.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MM2T_TOKENIZED_ECHO_MEETING"] != nil))
struct SavedPlaybackTranscriptRegressionTests {
    @Test func matchesTheFourStorePhraseUsingTheMeasuredAcousticProfile() throws {
        let path = try #require(ProcessInfo.processInfo.environment["MM2T_TOKENIZED_ECHO_MEETING"])
        let root = URL(fileURLWithPath: path)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let meeting = try decoder.decode(Meeting.self, from: Data(contentsOf: root.appending(path: "meeting.json")))
        let tracks = try #require(meeting.transcription)
        let cleaned = try #require(try EchoRemover().clean(mic: root.appending(path: "mic.wav"),
                                                           remote: root.appending(path: "remote.wav")))
        defer { try? FileManager.default.removeItem(at: cleaned.audio) }
        let expected = tracks.me.words.filter { (42.96...44.80).contains($0.range.start) }
        #expect(expected.map(\.text).joined() == "因為我們現在開四家新店然後")
        let repeats = PlaybackTranscript.echoes(mic: tracks.me.words, remote: tracks.remote.words, profile: cleaned.echo)
        #expect(Set(expected).isSubset(of: repeats))
        let removed = Set(tracks.me.words).subtracting(cleaned.echo.droppingEcho(from: tracks.me.words)).union(repeats)
        let reviewed = PlaybackTranscript.unconfirmedRuns(mic: tracks.me.words, remote: tracks.remote.words,
                                                          removed: removed, profile: cleaned.echo)
        let visible = Alignment.dropping(repeatsOf: tracks.remote.words, from: tracks.me.words).filter { !removed.contains($0) }
        #expect(!visible.isEmpty)
        #expect(visible.allSatisfy { word in reviewed.contains { $0.start <= word.range.start && word.range.end <= $0.end } })
        // A separately worded sentence at the same timestamp must stay available in the transcript.
        let local = TimedWord("明天下午確認交貨", 42.94, 45.15)
        #expect(PlaybackTranscript.unconfirmedRuns(mic: [local], remote: tracks.remote.words,
                                                   removed: [], profile: cleaned.echo).isEmpty)
    }
}
