import Foundation

/// Where to cut a recording into pieces without cutting through a word.
public enum QuietCut {
    /// The middle of the quietest stretch of `window` frames, counting both tracks, as an index
    /// into the samples. The tracks cover the same span; the shorter one decides how far to look.
    public static func index(mic: [Int16], remote: [Int16], window: Int) -> Int {
        let count = min(mic.count, remote.count)
        guard window > 0, count > window else { return count }
        var energy = 0.0
        func square(_ i: Int) -> Double {
            let a = Double(mic[i]), b = Double(remote[i])
            return a * a + b * b
        }
        for i in 0..<window { energy += square(i) }
        var best = energy, bestStart = 0
        for start in 1...(count - window) {
            energy += square(start + window - 1) - square(start - 1)
            if energy < best {
                best = energy
                bestStart = start
            }
        }
        return bestStart + window / 2
    }

    private static let pauseFrames = 6

    /// The first grid position whose pause window was incomplete in the previous read.
    /// Keep the grid relative to the original search start, even for unaligned WAV flushes.
    package static func resumeOffset(checkedSamples: Int, rate: Int) -> Int {
        let frame = max(1, rate / 20)
        return max(0, checkedSamples / frame - (pauseFrames - 1)) * frame
    }

    /// First sustained pause shared by both tracks, searched on the echo timeline's 50 ms grid.
    public static func firstPause(mic: [Int16], remote: [Int16], rate: Int) -> Int? {
        let frame = max(1, rate / 20)
        let window = pauseFrames * frame
        let count = min(mic.count, remote.count)
        guard count >= window else { return nil }
        let threshold = Double(33 * 33 * window)
        for start in stride(from: 0, through: count - window, by: frame) {
            func quiet(_ samples: [Int16]) -> Bool {
                var energy = 0.0
                for sample in samples[start..<start + window] {
                    energy += Double(sample) * Double(sample)
                    if energy >= threshold { return false }
                }
                return true
            }
            if quiet(mic), quiet(remote) { return start + window / 2 }
        }
        return nil
    }

    /// Detect a shared drop in speech energy above the digital-silence floor, e.g. with a fan
    /// in the room. Each track has its own reference level and must stay quiet for 300 ms.
    public static func pauseAboveNoiseFloor(mic: [Int16], remote: [Int16], rate: Int) -> Int? {
        let frame = max(1, rate / 20)
        let count = min(mic.count, remote.count) / frame
        guard count >= 6 else { return nil }
        func levels(_ samples: [Int16]) -> [Double] {
            (0..<count).map { index in
                let start = index * frame
                return samples[start..<(start + frame)].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(frame)
            }
        }
        let left = levels(mic), right = levels(remote)
        func threshold(_ energies: [Double]) -> Double {
            // At least 18 dB below the louder frames, with a -40 dBFS ceiling.
            min(328 * 328, max(33 * 33, energies.sorted()[count * 9 / 10] / 64))
        }
        let leftLimit = threshold(left), rightLimit = threshold(right)
        var quietFrames = 0
        for i in 0..<count {
            quietFrames = left[i] < leftLimit && right[i] < rightLimit ? quietFrames + 1 : 0
            if quietFrames == 6 { return (i - 2) * frame }
        }
        return nil
    }

    /// Whether a stretch holds nothing worth sending to speech recognition: a track nobody played
    /// into is exact zeros, and a muted one is close to it.
    public static func isSilent(_ samples: [Int16]) -> Bool {
        guard !samples.isEmpty else { return true }
        let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (sum / Double(samples.count)).squareRoot() < 33  // -60 dBFS
    }
}
