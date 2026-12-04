import Accelerate
import Foundation

/// Windowed transforms of one frame length. The square-root Hann window is applied going in and
/// coming out, so frames half a frame apart add back up to the signal.
final class WindowedFourierTransform {
    private let frame: Int
    private let window: [Float]
    private let forwardSetup: vDSP_DFT_Setup
    private let inverseSetup: vDSP_DFT_Setup
    private var inR: [Float], inI: [Float], outR: [Float], outI: [Float]

    init(_ frame: Int) {
        self.frame = frame
        window = (0..<frame).map { Float((0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(frame))).squareRoot()) }
        forwardSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(frame), .FORWARD)!
        inverseSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(frame), .INVERSE)!
        inR = [Float](repeating: 0, count: frame)
        inI = inR
        outR = inR
        outI = inR
    }

    deinit {
        vDSP_DFT_DestroySetup(forwardSetup)
        vDSP_DFT_DestroySetup(inverseSetup)
    }

    /// Writes the lower half of the spectrum, which is all a real signal has, at `row`.
    func forward(_ signal: [Float], at offset: Int, real: inout [Float], imaginary: inout [Float], row: Int) {
        vDSP.multiply(signal[offset..<offset + frame], window, result: &inR)
        vDSP.fill(&inI, with: 0)
        vDSP_DFT_Execute(forwardSetup, inR, inI, &outR, &outI)
        let bins = frame / 2 + 1
        real.replaceSubrange(row..<row + bins, with: outR[..<bins])
        imaginary.replaceSubrange(row..<row + bins, with: outI[..<bins])
    }

    func inverse(real: [Float], imaginary: [Float], addingTo out: inout [Float], at offset: Int) {
        let bins = frame / 2 + 1
        for bin in 0..<bins {
            inR[bin] = real[bin]
            inI[bin] = imaginary[bin]
        }
        for bin in 1..<bins - 1 {
            inR[frame - bin] = real[bin]
            inI[frame - bin] = -imaginary[bin]
        }
        vDSP_DFT_Execute(inverseSetup, inR, inI, &outR, &outI)
        let scale = 1 / Float(frame)
        for index in 0..<frame { out[offset + index] += outR[index] * window[index] * scale }
    }
}
