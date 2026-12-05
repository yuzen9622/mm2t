import Foundation
import MM2TSystem
import Testing

@Suite struct TrackBleedTests {
    @Test func attenuatesOnlyTheQuieterCorrelatedCopy() {
        let rate = 16_000
        let loud: [Int16] = (0..<rate).map { i in
            let envelope = 0.65 + 0.35 * sin(Double(i) / 730)
            return Int16(12_000 * envelope * sin(Double(i) / 8))
        }
        let leak = loud.map { $0 / 20 }
        let a = TrackBleed.suppress(mic: loud, remote: leak, rate: rate)
        #expect(a.mic == loud)
        #expect(a.remote.suffix(rate / 2).allSatisfy { $0 == 0 })
        let b = TrackBleed.suppress(mic: leak, remote: loud, rate: rate)
        #expect(a.remote == b.mic && b.remote == loud)
        let independent = (0..<(rate + 320)).map { Int16(600 * sin(Double($0) * 0.82)) }
        let c = TrackBleed.suppress(mic: loud, remote: independent, rate: rate)
        // Overlap-add and the end windows can change individual samples. Check speech-band
        // energy and verify that the unpaired tail is byte-for-byte identical.
        let residual = zip(c.remote, independent).map { abs(Int($0) - Int($1)) }.reduce(0, +)
        #expect(residual < independent.count * 12)
        #expect(Array(c.remote.suffix(320)) == Array(independent.suffix(320)))
    }
}
