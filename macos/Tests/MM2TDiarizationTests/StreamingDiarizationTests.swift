import Foundation
import MM2TCore
import Testing
@testable import MM2TDiarization

@Suite struct StreamingDiarizationContractTests {
    private struct SnapshotOnlySession: StreamingDiarizationSession {
        func append(samples: [Float], track: Track) async throws {}
        func snapshot(tracks: [Track: URL], final: Bool) async throws -> StreamingDiarizationSnapshot {
            StreamingDiarizationSnapshot(diarizations: [:], processedSeconds: [.remote: 12])
        }
    }

    @Test func snapshotOnlyImplementationsKeepTheirExistingProgressContract() async throws {
        let session: any StreamingDiarizationSession = SnapshotOnlySession()
        #expect(await session.processedSeconds().isEmpty)
        #expect(try await session.snapshot(tracks: [:], final: false).processedSeconds == [.remote: 12])
    }
}

@Suite struct SpanAudioSourceTests {
    @Test func readsOnlyTheRequestedSamplesWithoutChangingTheirTimeline() throws {
        let samples = (0..<160_000).map { Float($0 % 127) / 127 }
        let url = try temporaryDirectory().appending(path: "span.wav")
        try writeAudio([samples], sampleRate: 16_000, to: url,
                       settings: wavSettings(sampleRate: 16_000, channels: 1, float: true))
        let source = try SpanAudioSource(url: url)
        #expect(source.sampleCount == samples.count)
        var read = [Float](repeating: 0, count: 83_040)
        try read.withUnsafeMutableBufferPointer { try source.copySamples(into: $0.baseAddress!, offset: 16_123, count: $0.count) }
        #expect(read == Array(samples[16_123..<99_163]))
    }

    @Test func rejectsAudioAtAnotherRateInsteadOfSilentlyShiftingSpans() throws {
        let url = try temporaryDirectory().appending(path: "wrong-rate.wav")
        try writeAudio([[Float](repeating: 0, count: 48_000)], sampleRate: 48_000, to: url,
                       settings: wavSettings(sampleRate: 48_000, channels: 1, float: true))
        #expect(throws: TrackAudioError.self) { try SpanAudioSource(url: url) }
    }
}

@Suite(.serialized, .enabled(if: EvaluationData.available, "needs Evaluation/diarization data and models"))
struct StreamingDiarizationRealAudioTests {
    @Test func interleavedTracksAndIncrementalVoiceprintsMatchWholeTrackProcessing() async throws {
        let data = EvaluationData()
        let source = try TrackAudio(converting: data.track)
        defer { source.remove() }
        let directory = try temporaryDirectory()
        let count = 95 * 16_000 + 137
        let samples: [Track: [Float]] = [
            .remote: source.samples(from: 0, count: count),
            .me: source.samples(from: 40 * 16_000, count: count),
        ]
        var urls: [Track: URL] = [:]
        for track in Track.allCases {
            let url = directory.appending(path: "\(track.rawValue).wav")
            try writeAudio([samples[track]!], sampleRate: 16_000, to: url,
                           settings: wavSettings(sampleRate: 16_000, channels: 1, float: true))
            urls[track] = url
        }
        let embedder = VoiceprintEmbedder(models: data.models)
        let factory = NemotronDiarizer(models: data.models, embedder: embedder)
        let session = try await factory.makeStreamingSession()
        #expect(await session.processedSeconds() == [.me: 0, .remote: 0])
        let captions = try #require(session as? any CaptionDiarizationSession)
        var slowest = Duration.zero
        var firstVoice: ClusterID?
        for second in 1...41 {
            let start = ContinuousClock.now
            let heard = try await captions.captionPreview(track: .remote, audio: urls[.remote]!, through: second * 16_000)
            slowest = max(slowest, ContinuousClock.now - start)
            func voice(_ time: Double) -> ClusterID? {
                heard.segments.first { $0.range.start <= time && $0.range.end >= time }?.cluster
            }
            if second == 4 { firstVoice = try #require(voice(3)) }
            if second == 10 { #expect(voice(9) == firstVoice) }
            if second == 40 {
                let next = try #require(voice(39))
                #expect(next != firstVoice)
            }
        }
        #expect(await session.processedSeconds() == [.me: 0, .remote: 0])
        print("[streaming real] slowest single-track caption update: \(slowest)")
        let block = 7 * 16_000 + 47
        var snapshots = 0
        var previousWatermarks: [Track: TimeInterval] = [.me: 0, .remote: 0]
        for start in stride(from: 0, to: count, by: block) {
            for track in Track.allCases {
                try await session.append(samples: Array(samples[track]![start..<min(start + block, count)]), track: track)
            }
            let watermarks = await session.processedSeconds()
            if start < 7 * block {
                let preview = try await session.preview(tracks: urls)
                let fed = Double(start + block) / 16_000
                for track in Track.allCases {
                    let covered = try #require(preview.processedSeconds[track])
                    #expect(covered > fed - 0.8 && covered <= fed)
                    if start >= block { #expect(preview.diarizations[track]?.segments.isEmpty == false) }
                }
                let remote = try #require(preview.diarizations[.remote])
                func speaker(at second: Double) -> ClusterID? {
                    remote.segments.first { $0.range.start <= second && $0.range.end >= second }?.cluster
                }
                let first = try #require(speaker(at: 3))
                if start >= block { #expect(speaker(at: 9) == first) }
                if start >= 5 * block {
                    let second = try #require(speaker(at: 39))
                    #expect(second != first)
                }
                #expect(await session.processedSeconds() == watermarks)
            }
            let secondsFed = Double(min(start + block, count)) / 16_000
            for track in Track.allCases {
                let watermark = try #require(watermarks[track])
                #expect(watermark >= previousWatermarks[track]! && watermark <= secondsFed)
                if secondsFed > 31 {
                    #expect(watermark > 0, "append progress must be observable before the first snapshot")
                }
            }
            #expect(await session.processedSeconds() == watermarks, "polling does not advance or finish the stream")
            previousWatermarks = watermarks
            if start > (snapshots + 1) * 32 * 16_000 {
                let snapshot = try await session.snapshot(tracks: urls, final: false)
                #expect(snapshot.processedSeconds == watermarks)
                for track in Track.allCases {
                    let watermark = try #require(snapshot.processedSeconds[track])
                    #expect(watermark > 0 && watermark <= Double(min(start + block, count)) / 16_000)
                }
                snapshots += 1
            }
        }
        let clock = ContinuousClock()
        let finishing = clock.now
        let final = try await session.snapshot(tracks: urls, final: true)
        #expect(await session.processedSeconds() == final.processedSeconds)
        print("[streaming real] finish two 95 s tracks + incremental embeddings: \(clock.now - finishing)")
        for track in Track.allCases {
            let expected = try await factory.diarize(track: urls[track]!)
            let actual = try #require(final.diarizations[track])
            #expect(frameAgreement(actual.segments, expected.segments, to: Double(count) / 16_000) > 0.9999)
            #expect(actual.overlaps == expected.overlaps)
            #expect(Set(actual.embeddings.keys) == Set(expected.embeddings.keys))
            #expect(Set(actual.briefEmbeddings.keys) == Set(expected.briefEmbeddings.keys))
            for (cluster, vectors) in expected.embeddings.merging(expected.briefEmbeddings, uniquingKeysWith: { a, _ in a }) {
                let actualVector = try #require((actual.embeddings[cluster] ?? actual.briefEmbeddings[cluster])?.first)
                #expect(actualVector.cosineSimilarity(to: vectors[0]) > 0.99999)
            }
            #expect(final.processedSeconds[track] == Double(count) / 16_000)
        }
        let completedTracks = urls
        async let repeatA = session.snapshot(tracks: completedTracks, final: true)
        async let repeatB = session.snapshot(tracks: completedTracks, final: true)
        for repeated in try await [repeatA, repeatB] {
            #expect(repeated.processedSeconds == final.processedSeconds)
            #expect(repeated.diarizations[.remote]?.segments.count == final.diarizations[.remote]?.segments.count)
        }
        await #expect(throws: StreamingDiarizationError.finished) {
            try await session.append(samples: [0], track: .remote)
        }
        let nextMeeting = try await factory.makeStreamingSession()
        #expect(await nextMeeting.processedSeconds() == [.me: 0, .remote: 0])
        let empty = try await nextMeeting.snapshot(tracks: [:], final: true)
        #expect(await nextMeeting.processedSeconds() == [.me: 0, .remote: 0])
        #expect(empty.processedSeconds.values.allSatisfy { $0 == 0 })
        #expect(empty.diarizations.values.allSatisfy { $0.segments.isEmpty && $0.embeddings.isEmpty })
    }
}
