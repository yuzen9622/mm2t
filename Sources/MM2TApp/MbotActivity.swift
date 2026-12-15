import Foundation

/// A recording stays idle visually. Its amplitude comes from the two existing audio meters.
public enum MbotActivity: String, Equatable, Sendable {
    case idle, thinking, working, waiting, blocked, done

    public static func resolve(capture: CaptureState, thinking: Bool, processing: Bool = false,
                               waiting: Bool = false, failed: Bool = false, finished: Bool = false) -> Self {
        if failed { return .blocked }

        switch capture {
        case .failed: return .blocked
        case _ where thinking: return .thinking
        case .prompting, .awaitingMicrophone, .paused, .endingSoon: return .waiting
        case .stopping: return .working
        case .recording, .starting: return .idle
        case .idle: break
        }
        if processing { return .working }
        if finished { return .done }
        return waiting ? .waiting : .idle
    }

    public static func level(capture: CaptureState, local: Float, remote: Float) -> Double {
        guard case .recording = capture else { return 0 }
        return Double(min(1, max(0, max(local, remote))))
    }
}
