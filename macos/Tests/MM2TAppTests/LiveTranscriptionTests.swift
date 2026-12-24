import Foundation
import MM2TCore
import MM2TLocal
import MM2TSystem
import Testing
@testable import MM2TApp

/// Answers each piece with one word spanning the first second of the file it was given.
struct PieceSTT: TranscriptionProvider {
    let files = Box<[String]>([])
    let fails = Box(false)

    func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
        files.update { $0.append(audio.lastPathComponent) }
        if fails.get { throw TranscriptionError.failed("no credit") }
        let seconds = try WAVFormat.read(audio).duration
        return .unlabeled([TimedWord(String(format: "%.0fs", seconds), 0, 1)])
    }
}

private struct HeldPieceSTT: TranscriptionProvider {
    let started = Gate<Bool>()
    let release = Gate<Bool>()
    let cancelled = Box(false)
    let pieces = PieceSTT()

    func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
        await started.open(true)
        _ = await withTaskCancellationHandler { await release.wait() } onCancel: { cancelled.set(true) }
        return try await pieces.transcribe(audio: audio, hints: hints, labelSpeakers: labelSpeakers)
    }
}

private actor ConfigurationSpeakerSession: StreamingDiarizationSession {
    let holdsAppend: Bool
    let holdsSnapshot: Bool
    let appendStarted = Gate<Bool>()
    let releaseAppend = Gate<Bool>()
    let snapshotStarted = Gate<Bool>()
    let releaseSnapshot = Gate<Bool>()
    private(set) var snapshots: [Bool] = []
    private(set) var frames: [Track: Int] = [:]

    init(holdsAppend: Bool = false, holdsSnapshot: Bool = false) {
        self.holdsAppend = holdsAppend
        self.holdsSnapshot = holdsSnapshot
    }

    func append(samples: [Float], track: Track) async throws {
        if holdsAppend {
            await appendStarted.open(true)
            _ = await releaseAppend.wait()
        }
        try Task.checkCancellation()
        frames[track, default: 0] += samples.count
    }

    func snapshot(tracks: [Track: URL], final: Bool) async -> StreamingDiarizationSnapshot {
        snapshots.append(final)
        if holdsSnapshot {
            await snapshotStarted.open(true)
            _ = await releaseSnapshot.wait()
        }
        return StreamingDiarizationSnapshot(diarizations: [.me: Script.diarization, .remote: Script.diarization],
                                            processedSeconds: frames.mapValues { Double($0) / 16_000 })
    }
}

@Suite struct LiveTranscriptionTests {
    static let rate = 1000

    @Test func growingTracksKeepTheFirstSharedPauseAcrossAnUnevenFlush() async throws {
        let dir = try temporaryDirectory()
        let mic = try WAVWriter(url: dir.appending(path: "mic.wav"), sampleRate: Self.rate)
        let remote = try WAVWriter(url: dir.appending(path: "remote.wav"), sampleRate: Self.rate)
        defer { try? mic.close(); try? remote.close() }
        let live = LiveTranscriber(mic: mic.url, remote: remote.url, chain: TranscriptionChain([.init(.cloud, PieceSTT())]),
                                   hints: [], scratch: dir.appending(path: "phrases"))
        // The last shared 250 ms on the grid is just short of a complete pause.
        let tone = Self.tone(32)
        mic.appendPCM(Array(tone.prefix(30_100)))
        mic.appendSilence(frames: 1_037)
        remote.appendPCM(Array(tone.prefix(30_350)))
        remote.appendSilence(frames: 287)
        try mic.flush()
        try remote.flush()
        await live.advance()
        #expect(await live.transcribedSeconds == 0)
        remote.appendSilence(frames: 500)
        try remote.flush()
        await live.advance()
        #expect(await live.transcribedSeconds == 30.5)
    }

    @Test func fallbackAtTheLimitStillSeesAnEarlyDropAboveTheSilenceFloor() async throws {
        let dir = try temporaryDirectory()
        let mic = try WAVWriter(url: dir.appending(path: "mic.wav"), sampleRate: Self.rate)
        let remote = try WAVWriter(url: dir.appending(path: "remote.wav"), sampleRate: Self.rate)
        defer { try? mic.close(); try? remote.close() }
        let live = LiveTranscriber(mic: mic.url, remote: remote.url, chain: TranscriptionChain([.init(.local, PieceSTT())]),
                                   hints: [], scratch: dir.appending(path: "phrases"))
        var samples = Self.tone(39)
        for i in 30_600..<31_000 { samples[i] = 100 }
        mic.appendPCM(samples)
        remote.appendSilence(frames: samples.count)
        try mic.flush()
        try remote.flush()
        await live.advance()
        #expect(await live.transcribedSeconds == 0)
        mic.appendPCM(Self.tone(1))
        remote.appendSilence(frames: Self.rate)
        try mic.flush()
        try remote.flush()
        await live.advance()
        #expect(await live.transcribedSeconds == 30.75)
    }

    @Test func resumedSearchMatchesFullScanAtEveryGridOffset() {
        for rate in [1_000, 16_000, 44_100, 48_000] {
            let frame = rate / 20
            let pause = 14 * frame
            let samples = [Int16](repeating: 8000, count: pause) + [Int16](repeating: 0, count: 6 * frame)
            let full = QuietCut.firstPause(mic: samples, remote: samples, rate: rate)
            #expect(full == pause + 3 * frame)
            for remainder in 0..<frame {
                let checked = pause + 5 * frame + remainder
                let offset = QuietCut.resumeOffset(checkedSamples: checked, rate: rate)
                #expect(offset == pause)
            }
            let tail = Array(samples[QuietCut.resumeOffset(checkedSamples: samples.count - 1, rate: rate)...])
            #expect(QuietCut.firstPause(mic: tail, remote: tail, rate: rate).map { pause + $0 } == full)
        }
    }

    @Test func recordingWaitsForBothTracksAndPassesTheSameTrackText() async throws {
        let files = try recording(mic: Self.tone(70, quietEnds: [31, 35]), remote: Self.tone(70, quietEnds: [32, 35]))
        let stt = ContextSTT()
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: files.directory.appending(path: "phrases"))
        let result = try #require(await live.finish(mic: files.mic, remote: files.remote))
        for track in [Track.me, .remote] {
            let offsets = await stt.requests[track] ?? []
            #expect(offsets.count == 2)
            #expect(offsets.first?.previousText == nil)
            #expect(offsets.last?.previousText == track.rawValue)
            #expect(offsets.last?.recordingOffset == 34)
        }
        #expect(result.remote.words.map(\.range.start) == [0, 34.65])
    }

    @Test func onlineLocalMicPreviewsTheOpeningPhraseWhileTheRemoteTrackIsSilent() async throws {
        let files = try recording(mic: Self.tone(9, quietEnds: [6]), remote: Array(repeating: 0, count: 9 * Self.rate))
        let stt = PieceSTT()
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.local, stt)]),
                                   hints: [], scratch: files.directory.appending(path: "pieces"))
        let previews = Box<[TimedWord]>([])
        await live.showMicrophonePreview { previews.set($0) }
        await live.advance()
        #expect(!previews.get.isEmpty)
        #expect(await live.transcribedSeconds < 9)
        #expect(stt.files.get.count == 1)
    }

    @Test func movingTheWAVDoesNotRestartAnInMemoryLocalDecode() async throws {
        let files = try recording(mic: Self.tone(42), remote: Array(repeating: 0, count: 42 * Self.rate))
        let stt = HeldTrackSTT()
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.local, stt)]),
                                   hints: [], scratch: files.directory.appending(path: "pieces"))
        let advancing = Task { await live.advance() }
        _ = await stt.started.wait()
        await live.prepareForMove()
        let moved = files.directory.appending(path: "saved.wav")
        try FileManager.default.moveItem(at: files.mic, to: moved)
        let finish = Task { await live.finish(mic: moved, remote: files.remote) }
        await stt.release.open(true)
        await advancing.value
        let result = try #require(await finish.value)
        #expect(result.me.words.count == 2)
        #expect(await stt.calls == 2)
    }

    @Test func recordingUsesHostedRoutesWithoutSkippingOverALocalPreference() async throws {
        let hosted = FakeSTT(.unreachable), cloud = FakeSTT(.unreachable), local = FakeSTT()
        let full = TranscriptionChain([.init(.selfHosted, hosted), .init(.cloud, cloud), .init(.local, local)])
        let live = try #require(LiveTranscriber.recordingChain(full))
        #expect(live.routes.map(\.source) == [.selfHosted, .cloud])
        let files = try recording(mic: Self.tone(1), remote: Self.tone(1))
        #expect((try? await live.transcribe(audio: files.mic, hints: [], labelSpeakers: false)) == nil)
        #expect(local.calls.get.isEmpty, "the recording never starts the on-device fallback")
        #expect(try await full.transcribe(audio: files.mic, hints: [], labelSpeakers: true).source == .local)

        #expect(LiveTranscriber.recordingChain(TranscriptionChain([.init(.local, local), .init(.cloud, cloud)])) == nil)
        let prioritized = try #require(LiveTranscriber.recordingChain(
            TranscriptionChain([.init(.selfHosted, hosted), .init(.local, local), .init(.cloud, cloud)])))
        #expect(prioritized.routes.map(\.source) == [.selfHosted], "do not skip a local preference to use a lower-priority cloud source")
        #expect(LiveTranscriber.recordingChain(TranscriptionChain([])) == nil)
    }

    @Test func localFirstRecognizerTranscribesPiecesAlone() throws {
        let local = TrackSTT(), cloud = FakeSTT()
        let live = try #require(LiveTranscriber.recordingChain(TranscriptionChain([.init(.local, local), .init(.cloud, cloud)])))
        #expect(live.routes.map(\.source) == [.local])
    }

    /// `seconds` of a loud tone with a silent half-second ending at each of `quietEnds`.
    static func tone(_ seconds: Int, quietEnds: [Double] = []) -> [Int16] {
        (0..<seconds * rate).map { frame in
            let time = Double(frame) / Double(rate)
            if quietEnds.contains(where: { time >= $0 - 0.5 && time < $0 }) { return 0 }
            return frame % 2 == 0 ? 8000 : -8000
        }
    }

    func recording(mic: [Int16], remote: [Int16]) throws -> (directory: URL, mic: URL, remote: URL) {
        let directory = try temporaryDirectory()
        let micURL = directory.appending(path: "mic.wav"), remoteURL = directory.appending(path: "remote.wav")
        try WAVFormat.write(WAVAudio(sampleRate: Self.rate, samples: mic), to: micURL)
        try WAVFormat.write(WAVAudio(sampleRate: Self.rate, samples: remote), to: remoteURL)
        return (directory, micURL, remoteURL)
    }

    func transcriber(_ files: (directory: URL, mic: URL, remote: URL), _ stt: PieceSTT,
                     now: @escaping @Sendable () -> Date = Date.init) -> LiveTranscriber {
        LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                        hints: [], scratch: files.directory.appending(path: "scratch"), pieceSeconds: 20, now: now)
    }

    @Test func piecesAreCutAtQuietPlacesAndTimedFromTheStart() async throws {
        let files = try recording(mic: Self.tone(50, quietEnds: [17, 33]), remote: [Int16](repeating: 0, count: 50 * Self.rate))
        let stt = PieceSTT()
        let live = transcriber(files, stt)

        await live.advance()
        #expect(abs(await live.transcribedSeconds - 32.65) < 0.01, "two pieces, each ended in the quiet half-second")
        let transcription = try #require(await live.finish(mic: files.mic, remote: files.remote))

        let starts = transcription.me.words.map(\.range.start)
        #expect(starts.count == 3)
        #expect(abs(starts[1] - 16.65) < 0.01 && abs(starts[2] - 32.65) < 0.01)
        #expect(transcription.remote.words.isEmpty)
        #expect(stt.files.get.allSatisfy { $0.hasPrefix("me-") }, "a silent track is never uploaded")
        #expect(!FileManager.default.fileExists(atPath: files.directory.appending(path: "scratch").path))
    }

    @Test func aRecordingShorterThanAPieceIsTranscribedWholeAtTheEnd() async throws {
        let files = try recording(mic: Self.tone(8), remote: Self.tone(8))
        let stt = PieceSTT()
        let live = transcriber(files, stt)

        await live.advance()
        #expect(stt.files.get.isEmpty)
        let transcription = try #require(await live.finish(mic: files.mic, remote: files.remote))
        #expect(transcription.me.words.map(\.text) == ["8s"])
        #expect(transcription.remote.words.map(\.text) == ["8s"])
    }

    @Test func aPieceOfTheMicThatOnlyHeardTheSpeakersHasNoWords() async throws {
        var state: UInt64 = 7
        let played = (0..<8 * Self.rate).map { _ -> Int16 in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int16(truncatingIfNeeded: Int(state >> 48) - 32768) / 2
        }
        let heard = (0..<played.count).map { $0 >= 30 ? played[$0 - 30] / 3 : 0 }
        let files = try recording(mic: heard, remote: played)
        let transcription = try #require(await transcriber(files, PieceSTT()).finish(mic: files.mic, remote: files.remote))

        #expect(transcription.me.words.isEmpty)
        #expect(transcription.remote.words.map(\.text) == ["8s"])
    }

    @Test func aFailedPieceMeansNoLiveTranscription() async throws {
        let files = try recording(mic: Self.tone(30), remote: Self.tone(30))
        let stt = PieceSTT()
        stt.fails.set(true)
        let live = transcriber(files, stt)

        await live.advance()
        #expect(await live.finish(mic: files.mic, remote: files.remote) == nil)
    }

    @Test func aTemporaryFailureRetriesOnlyTheUnfinishedAudio() async throws {
        let files = try recording(mic: Self.tone(20, quietEnds: [17]), remote: [Int16](repeating: 0, count: 20 * Self.rate))
        let stt = PieceSTT()
        let clock = Box(Date(timeIntervalSince1970: 0))
        let live = transcriber(files, stt, now: { clock.get })
        await live.advance()
        let completed = await live.transcribedSeconds
        #expect(completed > 0)

        try WAVFormat.write(WAVAudio(sampleRate: Self.rate, samples: Self.tone(50, quietEnds: [17, 33])), to: files.mic)
        try WAVFormat.write(WAVAudio(sampleRate: Self.rate, samples: [Int16](repeating: 0, count: 50 * Self.rate)), to: files.remote)
        stt.fails.set(true)
        await live.advance()
        #expect(await live.transcribedSeconds == completed)

        stt.fails.set(false)
        let attempts = stt.files.get.count
        await live.advance()
        #expect(stt.files.get.count == attempts, "a transient failure backs off instead of retrying every poll")
        clock.update { $0 += 30 }
        await live.advance()
        #expect(await live.transcribedSeconds > completed, "recording resumes transcription without waiting for stop")
        let result = try #require(await live.finish(mic: files.mic, remote: files.remote))
        #expect(stt.files.get.filter { $0 == "me-0.wav" }.count == 1, "successful audio is never uploaded again")
        #expect(result.me.words.count == 3)
        #expect(result.me.words.map(\.range.start) == result.me.words.map(\.range.start).sorted())
        #expect(await live.transcribedSeconds == 50)
    }

    @Test func repeatedFailuresBackOffWhileRecording() async throws {
        let files = try recording(mic: Self.tone(20), remote: [Int16](repeating: 0, count: 20 * Self.rate))
        let stt = PieceSTT()
        stt.fails.set(true)
        let clock = Box(Date(timeIntervalSince1970: 0))
        let live = transcriber(files, stt, now: { clock.get })
        for (seconds, attempts) in [(0.0, 1), (29, 1), (30, 2), (89, 2), (90, 3), (209, 3), (210, 4)] {
            clock.set(Date(timeIntervalSince1970: seconds))
            await live.advance()
            #expect(stt.files.get.count == attempts)
        }
        stt.fails.set(false)
        #expect(await live.finish(mic: files.mic, remote: files.remote) != nil, "stop bypasses the remaining backoff")
    }

    @Test func movingTheRecordingCancelsTheActivePieceWithoutWaitingForItsProvider() async throws {
        let files = try recording(mic: Self.tone(50, quietEnds: [17, 33]), remote: [Int16](repeating: 0, count: 50 * Self.rate))
        let stt = HeldPieceSTT()
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: files.directory.appending(path: "scratch"), pieceSeconds: 20)
        let advancing = Task { await live.advance() }
        _ = await stt.started.wait()
        let library = MeetingLibrary(root: files.directory.appending(path: "library"))
        let moved = Box(false)
        let moving = Task {
            await live.prepareForMove()
            let meeting = try await library.create(Recording(micTrack: files.mic, remoteTrack: files.remote, highlights: [],
                metadata: MeetingMetadata(title: "Recording", startedAt: Date(), duration: 50)))
            moved.set(true)
            return await live.finish(mic: library.audioURL(meeting, track: .me), remote: library.audioURL(meeting, track: .remote))
        }
        #expect(await eventually { moved.get && stt.cancelled.get })
        #expect(!FileManager.default.fileExists(atPath: files.mic.path))
        await stt.release.open(true)
        await advancing.value
        let result = try #require(try await moving.value)
        #expect(result.me.words.count == 3)
        #expect(stt.pieces.files.get.filter { $0 == "me-0.wav" }.count == 2)
        #expect(await live.transcribedSeconds == 50)
    }

    @MainActor @Test func finalSpeakerSnapshotCompletesWhileTailRecognitionIsPending() async throws {
        let files = try configurationRecording()
        let session = ConfigurationSpeakerSession()
        let processor = try configurationProcessor(World(), session: session, directory: files.directory)
        let stt = HeldPieceSTT()
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: files.directory.appending(path: "scratch"), pieceSeconds: 90,
                                   processing: processor)
        let finishing = Task { await live.finish(mic: files.mic, remote: files.remote) }
        _ = await stt.started.wait()
        for _ in 0..<1_000 {
            if await session.snapshots == [true] { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await session.snapshots == [true])
        await stt.release.open(true)
        #expect(await finishing.value?.me.words.count == 1)
        #expect(await session.frames == [.me: 80 * 16_000, .remote: 80 * 16_000])
    }

    @MainActor @Test(arguments: [false, true])
    func stoppingDuringAnUploadOrAppendKeepsTheTailWithoutStartingACheckpoint(holdAppend: Bool) async throws {
        let files = try configurationRecording()
        let world = try World()
        let stt = HeldPieceSTT()
        let session = ConfigurationSpeakerSession(holdsAppend: holdAppend)
        let processor = try configurationProcessor(world, session: session, directory: files.directory)
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: files.directory.appending(path: "scratch"), pieceSeconds: 40,
                                   processing: processor)
        if holdAppend { await stt.release.open(true) }
        let advancing = Task { await live.advance() }
        if holdAppend { _ = await session.appendStarted.wait() }
        else { _ = await stt.started.wait() }
        let returned = Box(false)
        let preparing = Task { await live.prepareForMove(); returned.set(true) }
        #expect(await eventually { returned.get })
        await stt.release.open(true)
        await session.releaseAppend.open(true)
        await advancing.value
        await preparing.value
        #expect(await session.snapshots.isEmpty, "stopping skips the otherwise eligible recording checkpoint")
        #expect(world.catalog.llm.calls.get.isEmpty)
        #expect(await processor.progress(transcribedSeconds: 0).recordingProcessingEnabled,
                "quiescing checkpoints must not discard audio-derived results")

        let transcription = try #require(await live.finish(mic: files.mic, remote: files.remote))
        #expect(transcription.me.words.count == 3 && transcription.remote.words.isEmpty)
        #expect(stt.pieces.files.get.count == (holdAppend ? 3 : 4) && Set(stt.pieces.files.get).count == 3)
        #expect(await session.frames == [.me: 80 * 16_000, .remote: 80 * 16_000])
        #expect(await session.snapshots == [true], "only the complete final audio should be snapshotted")
        #expect(await live.transcribedSeconds == 80)
        #expect(world.catalog.llm.calls.get.isEmpty)
    }

    @Test func changingConfigurationStopsNewPiecesAndPermanentlyInvalidatesTheSession() async throws {
        let files = try recording(mic: Self.tone(20, quietEnds: [17]), remote: Array(repeating: 0, count: 20 * Self.rate))
        let stt = PieceSTT()
        let current = Box(true)
        let scratch = files.directory.appending(path: "scratch")
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: scratch, pieceSeconds: 20, configurationIsCurrent: { current.get })
        await live.advance()
        #expect(stt.files.get.count == 1)
        let completed = await live.transcribedSeconds
        #expect(completed > 0)
        #expect(FileManager.default.fileExists(atPath: scratch.path))

        current.set(false)
        try WAVFormat.write(WAVAudio(sampleRate: Self.rate, samples: Self.tone(50, quietEnds: [17, 33])), to: files.mic)
        try WAVFormat.write(WAVAudio(sampleRate: Self.rate, samples: Array(repeating: 0, count: 50 * Self.rate)), to: files.remote)
        await live.advance()
        #expect(stt.files.get.count == 1, "new audio must not use the old provider after settings change")
        #expect(await live.transcribedSeconds == completed)
        #expect(await live.isConfigurationCurrent() == false)

        current.set(true)
        await live.advance()
        #expect(await live.isConfigurationCurrent() == false, "returning to the former settings cannot resurrect invalidated work")
        #expect(stt.files.get.count == 1)
        #expect(await live.finish(mic: files.mic, remote: files.remote) == nil)
        #expect(stt.files.get.count == 1, "finish delegates to the ordinary pipeline instead of uploading a stale tail")
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }

    @MainActor @Test func changingConfigurationDuringAnUploadStartsNoNextPieceOrCheckpoint() async throws {
        let files = try configurationRecording()
        let world = try World()
        let session = ConfigurationSpeakerSession()
        let processor = try configurationProcessor(world, session: session, directory: files.directory)
        let current = Box(true)
        let stt = HeldPieceSTT()
        let scratch = files.directory.appending(path: "scratch")
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: scratch, pieceSeconds: 40, processing: processor,
                                   configurationIsCurrent: { current.get })
        let advancing = Task { await live.advance() }
        _ = await stt.started.wait()
        current.set(false)
        await stt.release.open(true)
        await advancing.value

        #expect(stt.pieces.files.get.count == 1, "the request already sent may finish, but queued audio must not upload")
        #expect(await session.snapshots.isEmpty, "the completed request must not initiate a stale speaker/LLM checkpoint")
        #expect(world.catalog.llm.calls.get.isEmpty)
        #expect(await live.isConfigurationCurrent() == false)
        current.set(true)
        await live.advance()
        #expect(stt.pieces.files.get.count == 1)
        #expect(await live.finish(mic: files.mic, remote: files.remote) == nil)
        #expect(await session.snapshots.isEmpty, "invalidated finish must not finalize the stale speaker session")
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
    }

    @MainActor @Test func changingConfigurationDuringSpeakerPreparationStartsNoCheckpoint() async throws {
        let files = try configurationRecording()
        let world = try World()
        let session = ConfigurationSpeakerSession(holdsAppend: true)
        let processor = try configurationProcessor(world, session: session, directory: files.directory)
        let current = Box(true)
        let stt = PieceSTT()
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: files.directory.appending(path: "scratch"), pieceSeconds: 40,
                                   processing: processor, configurationIsCurrent: { current.get })
        let advancing = Task { await live.advance() }
        _ = await session.appendStarted.wait()
        current.set(false)
        await session.releaseAppend.open(true)
        await advancing.value

        #expect(stt.files.get.count == 1)
        #expect(await session.snapshots.isEmpty, "settings must be checked again after awaiting local speaker work")
        #expect(world.catalog.llm.calls.get.isEmpty)
        #expect(await live.finish(mic: files.mic, remote: files.remote) == nil)
    }

    @Test func changingConfigurationDuringTheFinalUploadDiscardsItsResultAndScratch() async throws {
        let files = try recording(mic: Self.tone(8), remote: Array(repeating: 0, count: 8 * Self.rate))
        let current = Box(true)
        let stt = HeldPieceSTT()
        let scratch = files.directory.appending(path: "scratch")
        let live = LiveTranscriber(mic: files.mic, remote: files.remote, chain: TranscriptionChain([.init(.cloud, stt)]),
                                   hints: [], scratch: scratch, pieceSeconds: 20, configurationIsCurrent: { current.get })
        let finishing = Task { await live.finish(mic: files.mic, remote: files.remote) }
        _ = await stt.started.wait()
        #expect(FileManager.default.fileExists(atPath: scratch.path))
        current.set(false)
        await stt.release.open(true)

        #expect(await finishing.value == nil, "even a final piece that completed successfully cannot reuse stale settings")
        #expect(stt.pieces.files.get.count == 1)
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
        current.set(true)
        #expect(await live.isConfigurationCurrent() == false)
    }

    @MainActor @Test func changingConfigurationDuringASpeakerSnapshotNeverStartsSpeculativeLLMWork() async throws {
        let files = try configurationRecording()
        let world = try World()
        let current = Box(true)
        let session = ConfigurationSpeakerSession(holdsSnapshot: true)
        let processor = try configurationProcessor(world, session: session, directory: files.directory,
                                                   configurationIsCurrent: { current.get })
        await processor.append(mic: files.mic, remote: files.remote, range: 0..<(32 * 16_000))
        let transcript = Transcription(me: TrackTranscript(source: .cloud, content: .unlabeled([TimedWord("完成進度", 0, 1)])),
                                       remote: TrackTranscript(source: .cloud, content: .unlabeled([])))
        let manifest = try RecordingManifest.read(from: files.directory)
        let checkpoint = Task { await processor.checkpoint(transcript, manifest: manifest) }
        _ = await session.snapshotStarted.wait()
        current.set(false)
        await session.releaseSnapshot.open(true)
        await checkpoint.value

        #expect(await session.snapshots == [false], "the snapshot already in progress can finish")
        #expect(world.catalog.llm.calls.get.isEmpty, "returning from speaker inference must recheck settings before sending a new LLM request")
        let progress = await processor.progress(transcribedSeconds: 32)
        #expect(!progress.recordingProcessingEnabled)
        #expect(!progress.checkpointBusy)
        #expect(progress.checkpointSeconds == 0)
        #expect(!FileManager.default.fileExists(atPath: files.directory.appending(path: "spans").path))

        current.set(true)
        await processor.checkpoint(transcript, manifest: manifest)
        #expect(await session.snapshots == [false], "discarded preparation cannot restart when settings are switched back")
        #expect(world.catalog.llm.calls.get.isEmpty)
    }

    private func configurationRecording() throws -> (directory: URL, mic: URL, remote: URL) {
        let directory = try temporaryDirectory()
        let mic = directory.appending(path: "mic.wav"), remote = directory.appending(path: "remote.wav")
        // The real recording processor requires 16 kHz. A 35-second quiet cut crosses its
        // checkpoint threshold, and 80 seconds leaves another complete upload waiting.
        let samples = Self.tone(80, quietEnds: [35, 69]).flatMap { Array(repeating: $0, count: 16) }
        try WAVFormat.write(WAVAudio(sampleRate: 16_000, samples: samples), to: mic)
        try WAVFormat.write(WAVAudio(sampleRate: 16_000, samples: Array(repeating: 0, count: samples.count)), to: remote)
        try RecordingManifest(title: "Recording", startedAt: Date(), platform: nil, targetBundleID: nil).write(to: directory)
        return (directory, mic, remote)
    }

    @MainActor private func configurationProcessor(_ world: World, session: ConfigurationSpeakerSession,
                                                   directory: URL,
                                                   configurationIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) throws -> LiveRecordingProcessor {
        let setup = PipelineSetup(library: world.library, voiceprints: world.app.voiceprints,
                                  credentials: world.credentials, catalog: world.catalog)
        guard case .ready(let pipeline) = try setup.build(world.app.settings.settings) else {
            throw ConfigurationTestError.setup
        }
        return LiveRecordingProcessor(pipeline: pipeline, session: session, scratch: directory.appending(path: "spans"),
                                      configurationIsCurrent: configurationIsCurrent)
    }

    private enum ConfigurationTestError: Error { case setup }

    @MainActor @Test func wordsHeardWhileRecordingLetProcessingStartAtSpeakerSeparation() async throws {
        let world = try World()
        let meeting = try await world.recordedMeeting()
        let fresh = try await world.library.create(Recording(
            micTrack: try copy(await world.library.audioURL(meeting, track: .me)),
            remoteTrack: try copy(await world.library.audioURL(meeting, track: .remote)),
            highlights: [], metadata: MeetingMetadata(title: "現場", startedAt: Date(), duration: 10)))
        let heard = Transcription(
            me: TrackTranscript(source: .cloud, content: .unlabeled([TimedWord("软件", 0, 1)])),
            remote: TrackTranscript(source: .cloud, content: .unlabeled([])))

        let attached = try await world.library.attach(heard, to: fresh.id)
        #expect(attached.status == .pending(next: .diarize))
        #expect(attached.transcription?.me.words.map(\.text) == ["軟件"])
        #expect(try await world.library.attach(heard, to: meeting.id).status == .completed, "a processed meeting is left alone")
    }

    private func copy(_ url: URL) throws -> URL {
        let target = try temporaryDirectory().appending(path: url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: target)
        return target
    }
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["MM2T_ROUTE_SWITCH_RECORDING"] != nil))
struct LiveOutputRouteChangeTests {
    @Test func livePlaybackMatchesFinishedFileAcrossOutputSwitch() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["MM2T_ROUTE_SWITCH_RECORDING"])
        let source = URL(fileURLWithPath: path)
        let dir = try temporaryDirectory()
        let mic = dir.appending(path: "mic.wav"), remote = dir.appending(path: "remote.wav")
        for name in ["mic.wav", "remote.wav"] {
            try FileManager.default.copyItem(at: source.appending(path: name), to: dir.appending(path: name))
        }
        let changes = try OutputRouteChanges.read(beside: source.appending(path: "mic.wav"))
        try OutputRouteChanges.write(changes, beside: mic)
        let live = LiveTranscriber(mic: mic, remote: remote, chain: TranscriptionChain([.init(.cloud, PieceSTT())]),
                                   hints: [], scratch: dir.appending(path: "scratch"),
                                   hostedMeeting: "route-regression", keepsPlayback: true)
        await live.advance()
        _ = try #require(await live.finish(mic: mic, remote: remote))
        let finished = try #require(try EchoRemover().clean(mic: mic, remote: remote))
        defer { try? FileManager.default.removeItem(at: finished.audio) }
        let playback = try WAVFormat.read(PlaybackMic.url(beside: mic))
        let expected = try WAVFormat.read(finished.audio)
        #expect(playback.samples == expected.samples)
    }
}

private struct TrackSTT: TrackTranscriber {
    func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords { .unlabeled([]) }
    func transcribeTracks(_ tracks: [[Float]], hints: [String]) async throws -> [[TimedWord]] { tracks.map { _ in [] } }
}


private actor ContextSTT: TranscriptionProvider {
    var requests: [Track: [TranscriptionContext]] = [:]
    func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords {
        let context = try #require(TranscriptionContext.current)
        requests[context.track, default: []].append(context)
        return .unlabeled([TimedWord(context.track.rawValue, 0, 1)])
    }
}


private actor HeldTrackSTT: TrackTranscriber {
    let started = Gate<Bool>(), release = Gate<Bool>()
    var calls = 0
    func transcribe(audio: URL, hints: [String], labelSpeakers: Bool) async throws -> TranscribedWords { .unlabeled([]) }
    func transcribeTracks(_ tracks: [[Float]], hints: [String]) async throws -> [[TimedWord]] {
        calls += 1
        if calls == 1 {
            await started.open(true)
            _ = await release.wait()
            try Task.checkCancellation()
        }
        return tracks.map { _ in [TimedWord("同一片", 0, 1)] }
    }
}
