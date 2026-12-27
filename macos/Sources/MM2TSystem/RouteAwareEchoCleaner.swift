import Foundation
import MM2TCore

/// One ordered recording. The echo path changes when the playback device changes.
package final class RouteAwareEchoCleaner {
    private var aec: AEC3?

    package init() {}

    package func clean(mic: [Int16], remote: [Int16], start: Int, rate: Int,
                       changes: [TimeInterval]) -> EchoCanceller.Result {
        let grid = max(1, Int(EchoCanceller.profileFrame * Double(rate)))
        let boundaries = Set(changes.compactMap { time -> Int? in
            let position = (time * Double(rate)).rounded()
            guard position >= Double(start), position < Double(start + mic.count) else { return nil }
            return Int(position) - start
        }).sorted()
        if boundaries.isEmpty { return process(mic, remote, rate) }

        var samples: [Int16] = []
        var profile = EchoProfile(frameDuration: Double(grid) / Double(rate), before: [], after: [])
        var cursor = 0
        func append(through end: Int, bypass: Bool = false) {
            guard end > cursor else { return }
            let heard = Array(mic[cursor..<end])
            let played = Array(remote[min(cursor, remote.count)..<min(end, remote.count)])
            let result = bypass ? unchanged(heard, rate) : process(heard, played, rate)
            samples.append(contentsOf: result.samples)
            profile = profile.appending(result.echo, at: Double(cursor) / Double(rate))
            cursor = end
        }
        for boundary in boundaries {
            append(through: boundary / grid * grid)
            aec = nil
            // A 50 ms profile frame spanning two devices has no single acoustic path.
            // Preserve those mic samples and start estimation at the next full frame.
            if !boundary.isMultiple(of: grid) {
                append(through: min(mic.count, (boundary / grid + 1) * grid), bypass: true)
            }
        }
        append(through: mic.count)
        return .init(samples: samples, echo: profile)
    }

    private func process(_ mic: [Int16], _ remote: [Int16], _ rate: Int) -> EchoCanceller.Result {
        if rate == AEC3.sampleRate && aec == nil { aec = AEC3() }
        return aec?.clean(mic: mic, remote: remote)
            ?? EchoCanceller.clean(mic: mic, remote: remote, sampleRate: rate)
            ?? unchanged(mic, rate)
    }

    private func unchanged(_ mic: [Int16], _ rate: Int) -> EchoCanceller.Result {
        .init(samples: mic, echo: EchoCanceller.unchangedProfile(mic: mic, sampleRate: rate))
    }
}
