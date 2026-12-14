import AppKit
import MM2TApp
import SwiftUI

/// Every color the app draws with. Two values each: light, dark.
enum Palette {
    static let windowHex: (light: UInt32, dark: UInt32) = (0xF6F5F1, 0x1B1B1D)
    static let cardHex: (light: UInt32, dark: UInt32) = (0xFFFFFF, 0x262628)
    static let window = dynamic(windowHex.light, windowHex.dark)
    static let backdrop = Color.black.opacity(0.28)
    static let sidebar = dynamic(0xEEEDE8, 0x151516)
    static let card = dynamic(cardHex.light, cardHex.dark)
    static let field = dynamic(0xEDECE7, 0x303033)
    /// Surfaces are told apart by tone, never by an outline: a raised panel, a selected row, a quiet button.
    static let panel = dynamic(0xFFFFFF, 0x222224)
    static let selected = Color(nsColor: NSColor(name: nil) { $0.isDark ? .white.withAlphaComponent(0.09) : .black.withAlphaComponent(0.06) })
    static let tonal = Color(nsColor: NSColor(name: nil) { $0.isDark ? .white.withAlphaComponent(0.06) : .black.withAlphaComponent(0.045) })
    static let shadow = Color(nsColor: NSColor(name: nil) { $0.isDark ? .black.withAlphaComponent(0.35) : .black.withAlphaComponent(0.06) })
    static let hover = Color(nsColor: NSColor(name: nil) { $0.isDark ? .white.withAlphaComponent(0.07) : .black.withAlphaComponent(0.05) })
    static let text = dynamic(0x1C1C1E, 0xF5F5F7)
    static let secondary = dynamic(0x6C6C70, 0xA1A1A6)
    static let muted = dynamic(0xA3A3A8, 0x6E6E73)
    static let orange = Color(hex: 0xF0700F)
    static let orangeSoft = Color(hex: 0xF0700F).opacity(0.14)
    static let danger = dynamic(0xD63B30, 0xFF6961)
    static let success = dynamic(0x2E9E4F, 0x30D158)

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { NSColor(hex: $0.isDark ? dark : light) })
    }
}

private extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255)
    }
}

/// Five corner sizes. A shape inside another takes the outer radius minus the inset between them.
enum Radius {
    static let tag: CGFloat = 4
    static let row: CGFloat = 8
    static let control: CGFloat = 10
    static let card: CGFloat = 14
    static let dialog: CGFloat = 20
}

@MainActor @Observable
final class TextSize {
    static let shared = TextSize()
    private static let key = "textSizeOffset"
    private static let limits = -2...8
    private(set) var offset: Int {
        didSet { UserDefaults.standard.set(offset, forKey: Self.key) }
    }

    private init() {
        let saved = UserDefaults.standard.integer(forKey: Self.key)
        offset = Self.limits.contains(saved) ? saved : 0
    }

    var canIncrease: Bool { offset < Self.limits.upperBound }
    var canDecrease: Bool { offset > Self.limits.lowerBound }
    func increase() { if canIncrease { offset += 1 } }
    func decrease() { if canDecrease { offset -= 1 } }
    func reset() { offset = 0 }
}

@MainActor enum Typo {
    static func adjusted(_ size: CGFloat) -> CGFloat { size + CGFloat(TextSize.shared.offset) }
    static var titleSize: CGFloat { adjusted(20) }
    static var readingSize: CGFloat { adjusted(16) }
    static var title: Font { .system(size: titleSize, weight: .semibold, design: .rounded) }
    static var heading: Font { .system(size: adjusted(15), weight: .semibold, design: .rounded) }
    static let defaultBodySize: CGFloat = 14
    static var bodySize: CGFloat { adjusted(defaultBodySize) }
    static var body: Font { .system(size: bodySize, weight: .regular, design: .rounded) }
    static var bodyStrong: Font { .system(size: bodySize, weight: .medium, design: .rounded) }
    static var caption: Font { .system(size: adjusted(12), weight: .regular, design: .rounded) }
    static var captionStrong: Font { captionStrong(size: 12) }
    static func captionStrong(size: CGFloat) -> Font { .system(size: adjusted(size), weight: .medium, design: .rounded) }
    static var reading: Font { .system(size: readingSize, weight: .regular) }
    static let readingLineSpacing: CGFloat = 6
}

extension MeetingMarkdown.Style {
    @MainActor static var onScreen: Self {
        meetingDocument(bodySize: Typo.readingSize, titleSize: Typo.titleSize)
    }

    static func meetingDocument(bodySize: CGFloat = 16, titleSize: CGFloat = 20) -> Self {
        Self(text: NSColor(Palette.text), secondary: NSColor(Palette.secondary),
             accent: NSColor(Palette.orange), surface: NSColor(Palette.field),
             separator: NSColor(Palette.tonal), bodySize: bodySize, titleSize: titleSize)
    }
}

/// The app's motion vocabulary. Each case is one kind of change, so the same change always moves
/// the same way.
enum Motion {
    /// A control answering the pointer: hover tint, press.
    static let touch = Animation.spring(response: 0.20, dampingFraction: 0.88)
    /// A selection moving between options: sidebar, segmented control, avatar stack.
    static let select = Animation.spring(response: 0.34, dampingFraction: 0.80)
    /// One screen replacing another: section change, list to detail.
    static let page = Animation.spring(response: 0.44, dampingFraction: 0.88)
    /// Content appearing or leaving in place: banners, tooltips, capsule states.
    static let reveal = Animation.spring(response: 0.30, dampingFraction: 0.84)

    /// The main window growing from setup into the app, or shrinking back. AppKit animates a
    /// window's frame, so this is a duration and a curve close to `page`'s spring.
    static let windowDuration: TimeInterval = 0.45
    static var windowCurve: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.25, 0.9, 0.3, 1) }
}

extension View {
    /// Animates with `animation` unless the user asked macOS to reduce motion, in which case the
    /// change is a short fade with no movement.
    func motion<V: Equatable>(_ animation: Animation, value: V) -> some View {
        modifier(MotionModifier(animation: animation, value: value))
    }
}

private struct MotionModifier<V: Equatable>: ViewModifier {
    let animation: Animation
    let value: V
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        content.animation(reduce ? .easeOut(duration: 0.12) : animation, value: value)
    }
}

/// Movement for a screen or element entering; plain fade under Reduce Motion.
struct Entrance: ViewModifier {
    let edge: Edge
    let distance: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduce

    func body(content: Content) -> some View {
        content.transition(reduce ? .opacity : .asymmetric(
            insertion: .offset(x: edge == .trailing ? distance : edge == .leading ? -distance : 0,
                               y: edge == .bottom ? distance : edge == .top ? -distance : 0).combined(with: .opacity),
            removal: .opacity))
    }
}

extension View {
    func entrance(from edge: Edge = .bottom, distance: CGFloat = 12) -> some View {
        modifier(Entrance(edge: edge, distance: distance))
    }
}
