import Foundation

/// Mono audio and its position in the aligned recording, before any caption queue.
public struct CaptionAudioChunk: Sendable {
    public let start: Int
    public let samples: [Float]
    public let unavailable: IndexSet
    public var range: Range<Int> { start..<(start + samples.count) }

    public init(start: Int, samples: [Float], unavailable: IndexSet = .init()) {
        precondition(start >= 0 && start <= Int.max - samples.count)
        self.start = start
        self.samples = samples
        self.unavailable = unavailable
    }
}

/// Only file positions, never PCM. Includes drops that may have no subsequent chunk.
public struct CaptionSourceSnapshot: Sendable {
    public var end: Int
    public var dropped = IndexSet()
    public var microphonePadding = IndexSet()
    public var systemPadding = IndexSet()
    public init(end: Int = 0) { self.end = end }
}
