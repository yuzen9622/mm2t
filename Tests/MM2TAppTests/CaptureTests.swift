import Foundation
import MM2TCore
@testable import MM2TSystem
import Testing
@testable import MM2TApp

@MainActor @Suite struct CaptureTests {
    let zoom = DetectedMeeting.zoomDesktop

    @Test func recordingStorageWarnings() async throws {
        let world = try World()
        let bytes = Box<Int64?>(0)
        let capture = CaptureController(recorder: world.recorder, permissions: world.permissions,
            library: world.library, recordingsDirectory: world.root, availableBytes: { _ in bytes.get },
            now: { world.now.get })
        await capture.startNow(title: "Test")
        #expect(capture.state == .failed(.insufficientSpace))
        #expect(world.recorder.last == nil)
        capture.acknowledgeFailure()
        bytes.update { $0 = 1 << 30 }
        await capture.startNow(title: "Test")
        let session = try #require(world.recorder.last)
        #expect(capture.meters.lowStorage)
        bytes.update { $0 = 4 << 30 }
        world.now.update { $0 += 16 }
        session.send(.levels(.init(me: .silent, remote: .silent)))
        #expect(await eventually { !capture.meters.lowStorage })
        bytes.set(32 << 20)
        world.now.update { $0 += 16 }
        session.send(.levels(.init(me: .silent, remote: .silent)))
        #expect(await eventually { capture.meters.lowStorage })
        #expect(capture.state.isCapturing)
        session.send(.writeFailed("private file path"))
        #expect(await eventually { capture.meters.writeFailed })
        await capture.stop()
        #expect(!capture.meters.writeFailed)
    }

    @Test func legacyDiskErrorsAreRecognizedWithoutMatchingOtherIOFailures() {
        #expect(RecordingStorage.isFull("Error Domain=NSCocoaErrorDomain Code=640 \"path\""))
        #expect(RecordingStorage.isFull("Error Domain=NSPOSIXErrorDomain Code=28 \"No space left on device\""))
        #expect(!RecordingStorage.isFull("Error Domain=NSPOSIXErrorDomain Code=280"))
        #expect(!RecordingStorage.isFull("HTTP 640"))
    }

    @Test func aDetectedMeetingOnlyPromptsAndRecordsOnceTheUserStarts() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        #expect(world.capture.state == .prompting(zoom))
        #expect(world.recorder.sessions.get.isEmpty, "story 4: nothing records without a click")

        await world.capture.startPrompted()
        let target = try #require(world.capture.state.target)
        #expect(world.capture.state == .recording(target))
        #expect(target.bundleID == "us.zoom.xos" && target.platform == .zoom)
        #expect(world.recorder.last?.configuration.systemAudio == .app("us.zoom.xos"))
    }

    @Test func acceptingGoogleMeetConsumesHoverUntilThePointerEntersAgain() async throws {
        let world = try World()
        let signals = SystemSignals(micBundleIDs: ["com.google.Chrome"], frontmostBundleID: "com.google.Chrome",
                                    browserURL: URL(string: "https://meet.google.com/abc-defg-hij"))
        await world.capture.handle(signals)
        guard case .prompting(let meeting) = world.capture.state else { Issue.record("Expected Meet prompt"); return }
        #expect(meeting.platform == .googleMeet)

        var hover = NotchHover.outside
        hover.pointerChanged(inside: true, alreadyOpen: true)
        #expect(hover == .inside)
        await world.capture.startPrompted()
        #expect(world.capture.state.isCapturing)
        hover.recordingBegan()
        hover.pointerChanged(inside: true)
        #expect(hover == .waitingForExit)
        await world.capture.handle(signals)
        #expect(world.capture.state.isCapturing)
        hover.pointerChanged(inside: false)
        hover.pointerChanged(inside: true)
        #expect(hover == .pending)
        hover.dwellCompleted()
        #expect(hover == .inside)
    }

    @Test func crossingTheRestingIslandDoesNotOpenIt() {
        var hover = NotchHover.outside
        hover.pointerChanged(inside: true)
        #expect(hover == .pending)
        hover.pointerChanged(inside: false)
        hover.dwellCompleted()
        #expect(hover == .outside)
    }

    @Test func aDismissedMeetingDoesNotPromptAgainUntilItHasReallyEnded() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        world.capture.dismiss()
        #expect(world.capture.state == .idle)

        await world.capture.handle(Signals.zoom())
        #expect(world.capture.state == .idle, "same meeting still running")

        await world.capture.handle(Signals.quiet)
        world.now.update { $0 += 30 }
        await world.capture.handle(Signals.zoom())
        #expect(world.capture.state == .idle, "a rejoin within the cooldown is the same meeting")

        await world.capture.handle(Signals.quiet)
        world.now.update { $0 += CaptureController.dismissalCooldown + 1 }
        await world.capture.handle(Signals.zoom())
        #expect(world.capture.state == .prompting(zoom), "a later meeting in the same app prompts again")
        #expect(world.recorder.sessions.get.isEmpty)
    }

    @Test func dismissingOneMeetingStillPromptsForAnotherApp() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        world.capture.dismiss()
        await world.capture.handle(Signals.quiet)
        await world.capture.handle(Signals.teams)
        #expect(world.capture.state == .prompting(DetectedMeeting.teamsDesktop))
    }

    @Test func aPromptDisappearsWhenTheMeetingEndsBeforeTheUserAnswers() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        await world.capture.handle(Signals.quiet)
        #expect(world.capture.state == .idle)
    }

    @Test func theMeetingEndingStopsTheRecordingAndProcessesIt() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        await world.capture.startPrompted()
        await world.capture.handle(Signals.quiet)

        #expect(world.capture.state == .idle)
        let meeting = try #require(try await world.library.list().first)
        #expect(world.queue.jobs[meeting.id] == .completed, "story 23: processing starts without a click")
        let processed = try await world.library.meeting(meeting.id)
        #expect(processed.status == .completed)
        #expect(processed.utterances.contains { $0.speaker == .me && $0.text.contains("決定") })
        #expect(Set(processed.speakers.map(\.label)) == ["A", "B"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: world.app.paths.recordings.path)
        #expect(leftovers.isEmpty, "the session folder is cleared once the library owns the tracks")
    }

    @Test func aPausedRecordingAlsoStopsWhenTheMeetingEnds() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        await world.capture.startPrompted()
        await world.capture.pause()
        #expect(world.capture.state.isCapturing)
        if case .paused = world.capture.state {} else { Issue.record("expected paused, got \(world.capture.state)") }
        #expect(await world.recorder.last?.isPaused == true)

        await world.capture.handle(Signals.quiet)
        #expect(world.capture.state == .idle)
        #expect(try await world.library.list().count == 1)
    }

    @Test func theMeetingEndingCountsDownAndTheUserCanKeepRecording() async throws {
        let world = try World(endCountdown: .seconds(30))
        await world.capture.handle(Signals.zoom())
        await world.capture.startPrompted()
        await world.capture.pause()
        await world.capture.handle(Signals.quiet)

        guard case .endingSoon(let target, let deadline) = world.capture.state else {
            Issue.record("expected a countdown, got \(world.capture.state)")
            return
        }
        #expect(world.capture.state.isCapturing && target.bundleID == "us.zoom.xos")
        #expect(deadline == world.now.get.addingTimeInterval(30))
        #expect(try await world.library.list().isEmpty, "nothing is saved while the user can still keep going")

        await world.capture.keepRecording()
        #expect(world.capture.state == .paused(target), "keeping it returns to where it was")
        await world.capture.stop()
        let saved = try await world.library.list().count
        #expect(world.capture.state == .idle && saved == 1)
    }

    @Test func theCountdownStopsTheRecordingWhenNobodyAnswers() async throws {
        let world = try World(endCountdown: .milliseconds(50))
        await world.capture.handle(Signals.zoom())
        await world.capture.startPrompted()
        await world.capture.handle(Signals.quiet)
        if case .endingSoon = world.capture.state {} else { Issue.record("expected a countdown, got \(world.capture.state)") }

        for _ in 0..<200 where !(try await world.library.list().count == 1) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await world.library.list().count == 1)
    }

    @Test func anAutomaticOnlineRecordingCountsDownWhenTheMeetingEnds() async throws {
        let world = try World(endCountdown: .seconds(30))
        await world.capture.startNow(title: "錄音")
        await world.capture.handle(Signals.zoom())
        await world.capture.handle(Signals.quiet)
        if case .endingSoon(let target, _) = world.capture.state {
            #expect(target.bundleID == nil)
        } else {
            Issue.record("expected a countdown, got \(world.capture.state)")
        }
    }

    @Test func anotherAppReleasingTheMicDoesNotStopAManualRecording() async throws {
        let world = try World()
        await world.capture.startManually(RecordingTarget(bundleID: "com.google.Chrome", name: "Chrome", platform: nil))
        await world.capture.handle(Signals.zoom())
        await world.capture.handle(Signals.quiet)
        #expect(world.capture.state.target?.bundleID == "com.google.Chrome")
        #expect(world.capture.state.isCapturing)
        #expect(world.capture.state.target?.isBrowser == true, "story 11: the UI warns about other tabs")
    }

    @Test func theRecordButtonPicksTheMeetingInProgressWithoutAsking() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        world.capture.dismiss()

        await world.capture.startNow(title: "錄音")
        #expect(world.recorder.last?.configuration.systemAudio == .app("us.zoom.xos"))
        #expect(world.capture.state.target?.platform == .zoom)
    }

    @Test func theRecordButtonUsesAutomaticAudioAndIgnoresSilencedApps() async throws {
        let world = try World()
        world.app.settings.settings.detectionRules.apps = [
            DetectionRule(key: "us.zoom.xos", name: "Zoom", prompts: false),
            DetectionRule(key: "com.apple.Safari", name: "Safari", prompts: true),
        ]
        await world.capture.startNow(title: "錄音")

        let target = try #require(world.capture.state.target)
        #expect(world.capture.state == .recording(target))
        #expect(target.bundleID == nil && !target.isBrowser)
        let configuration = try #require(world.recorder.last?.configuration)
        #expect(configuration.systemAudio == .automatic(ignoring: ["us.zoom.xos"]) && configuration.title == "錄音")
    }

    @Test func mbotRecordingUsesLocalPipelineAndNeverUploadsAgain() async throws {
        let world = try World()
        world.app.settings.settings.localSpeechModel = .whisperCPU
        world.catalog.offlineDownloaded[OfflineModel(.whisperCPU)]?.set(true)
        let id = UUID()
        let data = Data(#"{"attendanceId":"\#(id.uuidString)","platform":"meet","meetingUrl":"https://example.test","botName":"Mbot","status":"left","capture":"recording","postMode":"local"}"#.utf8)
        let item = try JSONDecoder().decode(MbotAttendances.Attendance.self, from: data)
        var downloads = 0
        for _ in 0..<2 {
            try await world.app.processMbot(item, accountURL: URL(string: "https://example.test")!, valid: { true }, speakers: {
                try JSONDecoder().decode([MeetingSpeakerTurn].self, from: Data(#"[{"speakerId":"p","name":"小林","avatar":"/9j/","startMs":0,"endMs":8000}]"#.utf8))
            }, download: { file in
                downloads += 1
                let writer = try WAVWriter(url: file, sampleRate: 16000)
                writer.appendPCM([Int16](repeating: 8000, count: 80000))
                try writer.close()
            })
        }
        #expect(downloads == 1)
        #expect(!world.catalog.onDeviceSTT.calls.get.isEmpty)
        #expect(!world.catalog.keysUsed.get.contains(where: { $0.hasPrefix("hosted-stt:") }))
        let meeting = try await world.library.meeting(MeetingID(id))
        #expect(meeting.transcription != nil)
        let speaker = try #require(meeting.speakers.first { $0.label == "小林" })
        #expect(SpeakerAppearanceDirectory([]).appearance(for: speaker.id, in: meeting).meetingPhoto == Data([255, 216, 255]))
        #expect(meeting.cloudDocument(names: [:]).speakers.allSatisfy { $0.meetingPhoto == nil })
    }

    @Test func importingAudioCreatesAMeetingAndQueuesItWithoutChangingRecordingMode() async throws {
        let world = try World()
        world.app.settings.settings.recordingMode = .inPerson
        let source = world.root.appending(path: "Interview.wav")
        let writer = try WAVWriter(url: source, sampleRate: 16_000)
        writer.appendPCM([Int16](repeating: 8_000, count: 16_000))
        try writer.close()

        let id = try await world.app.importRecording(source)
        let meeting = try await world.library.meeting(id)
        #expect(meeting.metadata.title == "Interview")
        #expect(meeting.metadata.duration == 1)
        #expect(world.queue.jobs[id] != nil)
        #expect(world.app.settings.settings.recordingMode == .inPerson)
        #expect(world.recorder.sessions.get.isEmpty)
        #expect(try WAVFormat.frameCount(source) == 16_000)
    }

    @Test func systemRecordingCapturesAllOutputWithMicrophoneDenied() async throws {
        let world = try World()
        world.permissions.mic.set(.denied)
        world.app.settings.settings.recordingMode = .systemOnly
        await world.capture.handle(Signals.zoom())
        await world.capture.startNow(title: "系統錄音")
        let configuration = try #require(world.recorder.last?.configuration)
        #expect(configuration.systemAudio == .allOutput)
        #expect(!configuration.captureMicrophone)
        #expect(world.permissions.micRequests.get == 0)
        await world.capture.handle(Signals.quiet)
        #expect(world.capture.state.isCapturing)
    }

    @Test func inPersonRecordingIgnoresADetectedCallAndKeepsRecordingWhenItEnds() async throws {
        let world = try World()
        world.app.settings.settings.recordingMode = .inPerson
        await world.capture.handle(Signals.zoom())
        #expect(world.capture.state == .prompting(zoom))

        await world.capture.startNow(title: "實體週會")
        let target = RecordingTarget(bundleID: nil, name: "實體週會", platform: nil, mode: .inPerson)
        #expect(world.capture.state == .recording(target))
        let configuration = try #require(world.recorder.last?.configuration)
        #expect(configuration.systemAudio == .off)
        #expect(configuration.captureMicrophone)

        await world.capture.handle(Signals.quiet)
        #expect(world.capture.state == .recording(target))
        #expect(try await world.library.list().isEmpty)
    }

    @Test func acceptingADetectedCallIsOnlineEvenWithInPersonSaved() async throws {
        let world = try World()
        world.app.settings.settings.recordingMode = .inPerson
        await world.capture.handle(Signals.zoom())
        await world.capture.startPrompted()
        #expect(world.capture.state.target?.mode == .online)
        #expect(world.recorder.last?.configuration.systemAudio == .app("us.zoom.xos"))
        #expect(world.app.settings.settings.recordingMode == .inPerson)
    }

    @Test func manualStartRecordsTheChosenApp() async throws {
        let world = try World()
        let target = RecordingTarget(bundleID: "com.apple.Safari", name: "週會", platform: nil)
        await world.capture.startManually(target)
        #expect(world.capture.state == .recording(target))
        #expect(world.recorder.last?.configuration.systemAudio == .app("com.apple.Safari"))
        #expect(world.recorder.last?.configuration.title == "週會")
    }

    @Test func recordingWaitsForTheMicrophoneAnswerBeforeStarting() async throws {
        let world = try World()
        world.permissions.mic.set(.notDetermined)
        await world.capture.handle(Signals.zoom())
        let start = Task { await world.capture.startPrompted() }

        #expect(await eventually { if case .awaitingMicrophone = world.capture.state { true } else { false } })
        #expect(world.recorder.sessions.get.isEmpty, "no recorder start while the prompt is open")

        await world.permissions.answer.open(true)
        await start.value
        #expect(world.capture.state.isCapturing)
        #expect(world.recorder.sessions.get.count == 1)
    }

    @Test func refusingTheMicrophoneFailsWithALinkToItsSettingsPane() async throws {
        let world = try World()
        world.permissions.mic.set(.notDetermined)
        await world.permissions.answer.open(false)
        await world.capture.startManually(RecordingTarget(bundleID: "us.zoom.xos", name: "Zoom", platform: .zoom))
        #expect(world.capture.state == .failed(.microphoneDenied))
        #expect(CaptureFailure.microphoneDenied.settingsPane == .microphone)
        #expect(world.recorder.sessions.get.isEmpty)

        world.capture.acknowledgeFailure()
        await world.capture.startManually(RecordingTarget(bundleID: "us.zoom.xos", name: "Zoom", platform: .zoom))
        #expect(world.capture.state == .failed(.microphoneDenied), "already denied: fail at once, no second prompt")
        #expect(world.permissions.micRequests.get == 1)
    }

    @Test func aRecorderErrorBecomesAFailureTheUserCanFixInSettings() async throws {
        let world = try World()
        let error = RecorderError.systemAudioCaptureUnavailable(CoreAudioError(operation: "tap", status: -1))
        world.recorder.failure.set(error)
        await world.capture.startManually(RecordingTarget(bundleID: "us.zoom.xos", name: "Zoom", platform: .zoom))
        guard case .failed(let failure) = world.capture.state else { Issue.record("not failed"); return }
        #expect(failure == .recorder(error))
        #expect(failure.settingsPane == .systemAudio)
    }

    @Test func highlightsAndSilentRemoteWarningsReachTheMeters() async throws {
        let world = try World()
        await world.capture.startManually(RecordingTarget(bundleID: "us.zoom.xos", name: "Zoom", platform: .zoom))
        let session = try #require(world.recorder.last)
        await session.advance(12)
        await world.capture.markHighlight()
        #expect(world.capture.meters.highlightCount == 1)

        session.send(.remoteSilentWhileTargetPlaying)
        #expect(await eventually { world.capture.meters.remoteSilentWhilePlaying })

        await world.capture.stop()
        let meeting = try #require(try await world.library.list().first)
        #expect(meeting.highlights == [Highlight(time: 12)], "story 20: the star reaches the meeting")
    }

    @Test func backgroundHandoffWaitsForRecordingAndProcessingButNotPrompts() async throws {
        let world = try World()
        let gate = Gate<Bool>()
        world.catalog.llm.holds.update { $0["summarize"] = gate }
        await world.capture.handle(Signals.zoom())
        #expect(!world.app.hasActiveRecordingWork)
        await world.capture.startPrompted()
        #expect(world.app.hasActiveRecordingWork)
        await world.capture.pause()
        #expect(world.app.hasActiveRecordingWork)
        let stopping = Task { await world.capture.stop() }
        #expect(await eventually { world.queue.activeJob != nil && world.capture.state == .idle })
        #expect(world.app.hasActiveRecordingWork)
        await gate.open(true)
        await stopping.value
        #expect(!world.app.hasActiveRecordingWork)
    }

    @Test func aNewMeetingCanBeRecordedWhileTheLastOneIsProcessing() async throws {
        let world = try World()
        let gate = Gate<Bool>()
        world.catalog.llm.holds.update { $0["summarize"] = gate }
        await world.capture.handle(Signals.zoom())
        await world.capture.startPrompted()
        let ending = Task { await world.capture.handle(Signals.quiet) }
        #expect(await eventually { world.queue.activeJob != nil && world.capture.state == .idle })

        await world.capture.handle(Signals.teams)
        #expect(world.capture.state == .prompting(DetectedMeeting.teamsDesktop))
        await gate.open(true)
        await ending.value
    }

    @Test func liveSetupFinishingAfterStopDoesNotLeakIntoTheNextMeeting() async throws {
        let root = try temporaryDirectory()
        let starting = Gate<Bool>(), release = Gate<Bool>(), returned = Gate<Bool>()
        var setups = 0
        var receivedLive: [Bool] = []
        let capture = CaptureController(
            recorder: FakeRecorder(), permissions: FakePermissions(), library: MeetingLibrary(root: root.appending(path: "meetings")),
            recordingsDirectory: root.appending(path: "recordings"),
            makeLive: { directory in
                setups += 1
                guard setups == 1 else { return nil }
                await starting.open(true)
                _ = await release.wait()
                await returned.open(true)
                return LiveTranscriber(mic: directory.appending(path: "mic.wav"), remote: directory.appending(path: "remote.wav"),
                    chain: TranscriptionChain([.init(.cloud, PieceSTT())]), hints: [], scratch: directory.appending(path: "scratch"))
            },
            onRecorded: { _, live in receivedLive.append(live != nil) })
        await capture.startNow(title: "First")
        _ = await starting.wait()
        await capture.stop()
        await release.open(true)
        _ = await returned.wait()
        try await Task.sleep(for: .milliseconds(20))

        await capture.startNow(title: "Second")
        await capture.stop()
        #expect(receivedLive == [false, false])
    }

    // MARK: Global shortcut

    @Test func theShortcutRecordsAPromptedMeetingWithoutAnsweringThePromptAndStopsOnTheNextPress() async throws {
        let world = try World()
        await world.capture.handle(Signals.zoom())
        #expect(world.capture.state == .prompting(zoom))

        await world.capture.toggle(title: "錄音")
        #expect(world.capture.state.isCapturing)
        #expect(world.recorder.last?.configuration.systemAudio == .app("us.zoom.xos"), "the meeting app's sound, as accepting would")

        await world.capture.toggle(title: "錄音")
        #expect(world.capture.state == .idle)
        #expect(try await world.library.list().count == 1)
        #expect(world.recorder.sessions.get.count == 1)
    }

    @Test func theShortcutWithNoMeetingStartsWhatTheRecordButtonStarts() async throws {
        let world = try World()
        await world.capture.toggle(title: "錄音")
        let configuration = try #require(world.recorder.last?.configuration)
        #expect(configuration.systemAudio == .automatic(ignoring: []) && configuration.title == "錄音")
        #expect(configuration.captureMicrophone)
    }

    @Test func theShortcutAlsoStopsAPausedRecordingOrOneCountingDown() async throws {
        let world = try World(endCountdown: .seconds(30))
        await world.capture.handle(Signals.zoom())
        await world.capture.toggle(title: "錄音")
        await world.capture.pause()
        await world.capture.toggle(title: "錄音")
        #expect(world.capture.state == .idle)

        await world.capture.handle(Signals.zoom())
        await world.capture.toggle(title: "錄音")
        await world.capture.handle(Signals.quiet)
        if case .endingSoon = world.capture.state {} else { Issue.record("expected a countdown, got \(world.capture.state)") }
        await world.capture.toggle(title: "錄音")
        #expect(world.capture.state == .idle)
        #expect(world.recorder.sessions.get.count == 2)
    }
}

extension DetectedMeeting {
    static var zoomDesktop: DetectedMeeting {
        MeetingDetector.evaluate(Signals.zoom(), current: nil).current!
    }
    static var teamsDesktop: DetectedMeeting {
        MeetingDetector.evaluate(Signals.teams, current: nil).current!
    }
}
