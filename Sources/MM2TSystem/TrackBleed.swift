import Foundation
import Accelerate

/// Suppresses the distant copy of a voice in synchronized microphone and playback tracks.
/// Only the ASR input is processed. Independent frequency bands and unpaired tails pass through.
public enum TrackBleed {
    public static func suppress(mic: [Int16], remote: [Int16], rate: Int) -> (mic: [Int16], remote: [Int16]) {
        let length = min(mic.count, remote.count)
        guard rate > 0, length > 0 else { return (mic, remote) }
        // About 32 ms at the recording sample rate, with 50% overlapping sqrt-Hann windows.
        let frame = 1 << max(5, min(12, Int(log2(0.032 * Double(rate)).rounded())))
        let half = frame / 2, bins = half + 1
        let transform = WindowedFourierTransform(frame)
        let inputs = [mic, remote].map { [Float](repeating: 0, count: half) + $0.prefix(length).map(Float.init) + [Float](repeating: 0, count: frame) }
        let hops = (length + half - 1) / half + 1
        var output = Array(repeating: [Float](repeating: 0, count: inputs[0].count), count: 2)
        let radius = 2, period = 2 * radius + 1
        let empty = [Float](repeating: 0, count: bins)
        var real = Array(repeating: Array(repeating: empty, count: period), count: 2)
        var imag = real, powers = real
        var summed = [empty, empty]
        var er = empty, ei = empty
        for index in 0..<(hops + radius) {
            let slot = index % period
            for side in 0..<2 {
                if index < hops {
                    transform.forward(inputs[side], at: index * half, real: &real[side][slot], imaginary: &imag[side][slot], row: 0)
                    for k in 0..<bins {
                        let r = real[side][slot][k], i = imag[side][slot][k]
                        powers[side][slot][k] = r * r + i * i
                    }
                }
            }
            guard index >= radius else { continue }
            let center = index - radius, current = center % period
            for side in 0..<2 {
                vDSP.fill(&summed[side], with: 0)
                for pos in max(0, center - radius)...min(hops - 1, center + radius) {
                    vDSP.add(summed[side], powers[side][pos % period], result: &summed[side])
                }
            }
            let total = summed.map { max(1, vDSP.sum($0)) }
            for side in 0..<2 {
                let other = 1 - side
                let wideGain = gain(ratio: total[other] / total[side], low: 5, high: 20)
                // Require spectral overlap before closing the entire weak track. A faint
                // independent voice or instrument can occupy bands absent from the other track.
                var shared: Float = 0
                for k in 0..<bins where summed[other][k] > 3 * summed[side][k] { shared += summed[side][k] }
                let frameGain: Float = shared > total[side] * 0.85 ? wideGain : 1
                for k in 0..<bins {
                    // Preserve a weak talker's distinct bands even during louder simultaneous speech.
                    let ratio = max(0, summed[other][k]) / max(1, summed[side][k])
                    let spectralGain = gain(ratio: ratio, low: 5, high: 50)
                    let weight = spectralGain * frameGain
                    er[k] = real[side][current][k] * weight
                    ei[k] = imag[side][current][k] * weight
                }
                transform.inverse(real: er, imaginary: ei, addingTo: &output[side], at: center * half)
            }
        }
        func pcm(_ side: Int, original: [Int16]) -> [Int16] {
            var result = original
            for i in 0..<length { result[i] = Int16(clamping: Int(output[side][i + half].rounded())) }
            return result
        }
        return (pcm(0, original: mic), pcm(1, original: remote))
    }

    private static func gain(ratio: Float, low: Float, high: Float) -> Float {
        if ratio <= low { return 1 }
        if ratio >= high { return 0 }
        return logf(high / ratio) / logf(high / low)
    }
}
