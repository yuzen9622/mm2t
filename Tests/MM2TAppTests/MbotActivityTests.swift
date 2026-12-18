import MM2TApp
import Testing

@Suite struct MbotActivityTests {
    let target = RecordingTarget(bundleID: nil, name: "Test", platform: .googleMeet)

    @Test func pulseUsesLouderTrackOnlyDuringRecording() {
        #expect(MbotActivity.level(capture: .idle, local: 1, remote: 1) == 0)
        #expect(MbotActivity.level(capture: .paused(target), local: 1, remote: 1) == 0)
        #expect(MbotActivity.level(capture: .recording(target), local: 0, remote: 0) == 0)
        #expect(MbotActivity.level(capture: .recording(target), local: 0.25, remote: 0.75) == 0.75)
        #expect(MbotActivity.level(capture: .recording(target), local: 0.75, remote: 0.25) == 0.75)
    }

    @Test func activeMeetingTakesPriorityOverPriorBackgroundWork() {
        #expect(MbotActivity.resolve(capture: .idle, thinking: false) == .idle)
        #expect(MbotActivity.resolve(capture: .recording(target), thinking: false, processing: true) == .idle)
        #expect(MbotActivity.resolve(capture: .recording(target), thinking: true) == .thinking)
        #expect(MbotActivity.resolve(capture: .paused(target), thinking: false) == .waiting)
        #expect(MbotActivity.resolve(capture: .failed(.microphoneDenied), thinking: true) == .blocked)
        #expect(MbotActivity.resolve(capture: .idle, thinking: false, processing: true) == .working)
        #expect(MbotActivity.resolve(capture: .idle, thinking: false, waiting: true) == .waiting)
        #expect(MbotActivity.resolve(capture: .idle, thinking: false, failed: true) == .blocked)
        #expect(MbotActivity.resolve(capture: .idle, thinking: false, finished: true) == .done)
    }
}
