/// Accepting the recording prompt consumes the current hover. A fresh entry opens the controls.
public enum NotchHover: Sendable {
    case outside, pending, inside, waitingForExit

    public mutating func pointerChanged(inside: Bool, alreadyOpen: Bool = false) {
        if !inside { self = .outside }
        else if self == .outside { self = alreadyOpen ? .inside : .pending }
    }

    public mutating func dwellCompleted() {
        if self == .pending { self = .inside }
    }

    public mutating func recordingBegan() {
        if self == .inside || self == .pending { self = .waitingForExit }
    }
}
