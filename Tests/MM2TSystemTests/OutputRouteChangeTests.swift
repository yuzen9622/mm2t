import Foundation
import MM2TCore
import Testing
@testable import MM2TSystem

struct OutputRouteChangeTests {
    @Test func consecutiveSwitchesInsideOneProfileFramePreservePCMAndProfileLength() {
        let rate = 16_000
        let samples = (0..<3_201).map { Int16($0 % 127) }
        let cleaner = RouteAwareEchoCleaner()
        let result = cleaner.clean(mic: samples, remote: [], start: rate, rate: rate,
                                   changes: [1, 1.000125, 1.00025, 1.05, 1.1999, 2])
        #expect(result.samples == samples)
        #expect(result.echo.before.count == 5)
        #expect(result.echo.before == EchoCanceller.unchangedProfile(mic: samples, sampleRate: rate).before)
    }

    @Test func sidecarSupportsRecordingsWithoutRouteHistory() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mic = dir.appending(path: "mic.wav")
        #expect(try OutputRouteChanges.read(beside: mic).isEmpty)
        try OutputRouteChanges.write([2.14, 4.83], beside: mic)
        #expect(try OutputRouteChanges.read(beside: mic) == [2.14, 4.83])
    }
}
