import Foundation
import MM2TCore
import Testing
@testable import MM2TSystem

@Suite struct CaptionSourceTests {
    @Test(arguments: [false, true])
    func boundedSourceRecordsActualDiscardedFrames(variable: Bool) async {
        var snapshot = CaptionSourceSnapshot()
        let (stream, sink) = AsyncStream<CaptionAudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(100))
        for i in 0..<120 {
            let length = variable ? (i.isMultiple(of: 2) ? 320 : 1120) : 800
            snapshot.publish(.init(start: snapshot.end, samples: Array(repeating: 0, count: length)), to: sink)
        }
        sink.finish()
        let missing = variable ? 14_400 : 16_000
        #expect(snapshot.dropped == IndexSet(integersIn: 0..<missing))
        var last = missing
        for await chunk in stream {
            #expect(chunk.start == last)
            last = chunk.range.upperBound
        }
        #expect(last == snapshot.end)
    }

    @Test func aPacketStraddlingPauseKeepsOnlyRecordedFrames() throws {
        var timeline = RecordingTimeline(startedAt: 1000)
        timeline.pause(at: 1020)
        timeline.resume(at: 1025)
        let before = try #require(timeline.clip(start: 1019.96, duration: 0.1))
        let after = try #require(timeline.clip(start: 1024.96, duration: 0.1))
        #expect(Int((before.keep * 16_000).rounded()) == 640)
        #expect(Int((after.skip * 16_000).rounded()) == 640)
        #expect(Int((after.keep * 16_000).rounded()) == 960)
        #expect(after.position == 20)
    }

    @Test(arguments: ["continuous", "pause", "device"])
    func tappingPreservesBothWAVTracksAndTheSixCues(mode: String) throws {
        let directory = try temporaryDirectory()
        let rate = 16_000
        var input = Array(repeating: [Float](repeating: 0, count: 60 * rate), count: 2)
        let positions = [5, 18, 22, 28, 45, 58]
        for (i, second) in positions.enumerated() {
            let cue: [Float]
            if let folder = ProcessInfo.processInfo.environment["MM2T_TIMELINE_CUES"] {
                let bytes = try Data(contentsOf: URL(fileURLWithPath: folder).appending(path: "voice\(i+1).raw"))
                cue = bytes.withUnsafeBytes { Array($0.bindMemory(to: Int16.self).map { Float($0) / 32768 }.drop(while: { abs($0) < 0.003 })) }
            } else {
                cue = [Float](repeating: Float(i + 1) / 10, count: rate / 4)
            }
            input[i % 2].replaceSubrange(second * rate..<(second * rate + cue.count), with: cue)
        }
        for i in 320_000..<324_800 { input[0][i] = 0.03; input[1][i] = 0.03 }
        var baseline: [[Int16]] = []
        for tap in [false, true] {
            let tracks = try [Track.me, .remote].map {
                try TrackPipeline(track: $0, url: directory.appending(path: "\($0.rawValue)-\(tap).wav"), sampleRate: rate)
            }
            var timer = RecordingTimeline(startedAt: 1000)
            for t in tracks { t.setTapping(tap) }
            var mixed: [Float] = [], unavailable = IndexSet()
            for tick in 0..<6000 {
                if mode == "pause" && tick == 2000 { timer.pause(at: 1020) }
                if mode == "pause" && tick == 2500 { timer.resume(at: 1025) }
                for j in 0...1 {
                    if mode == "device" && j == 0 && (2000..<2030).contains(tick) { continue }
                    let from = tick * 160
                    write(Array(input[j][from..<(from + 160)]), to: tracks[j].ring,
                          hostSeconds: 1000 + Double(tick) / 100, rate: Double(rate))
                    if tick % 5 == 4 { tracks[j].drain(timer) }
                }
                if tap, tick % 5 == 4, let chunk = CaptionAudio.take(from: tracks[1], mixing: tracks[0]) {
                    #expect(chunk.start == mixed.count)
                    mixed += chunk.samples
                    unavailable.formUnion(chunk.unavailable)
                }
            }
            timer.stop(at: 1060)
            for j in 0...1 {
                try tracks[j].finish(duration: timer.elapsed(at: 1060))
                let samples = try WAVFormat.read(tracks[j].writer.url).samples
                #expect(samples.count == (mode == "pause" ? 880_000 : 960_000))
                if tap { #expect(samples.elementsEqual(baseline[j])) } else { baseline.append(samples) }
                var expected = input[j]
                if mode == "pause" { expected.removeSubrange(320_000..<400_000) }
                if mode == "device" && j == 0 {
                    expected.replaceSubrange(320_000..<324_800, with: repeatElement(Float.zero, count: 4800))
                }
                #expect(samples.elementsEqual(expected.map { Int16($0 * 32767) }))
            }
            if tap {
                #expect(mixed.count == baseline[0].count)
                #expect(unavailable == (mode == "device" ? IndexSet(integersIn: 320_000..<324_800) : IndexSet()))
                if mode == "device" { #expect(mixed[320_000..<324_800].allSatisfy { $0 == 0.03 }) }
                for second in positions where mode != "pause" || second != 22 {
                    let t = mode == "pause" && second >= 25 ? second - 5 : second
                    #expect(abs(mixed[t * rate]) > 0.002)
                }
            }
        }
    }
}
