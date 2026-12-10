import MM2TApp
import SpriteKit
import SwiftUI

struct OnboardingGlow: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var scene = GlowScene()
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .background { background }
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let point):
                    scene.pointer.vectorFloat2Value = SIMD2(Float(point.x), Float(point.y))
                    if !scene.hovering { scene.hovering = true }
                case .ended:
                    scene.hovering = false
                }
            }
    }

    private var background: some View {
        SpriteView(scene: scene, preferredFramesPerSecond: reduceMotion && !scene.hovering ? 1 : 30,
                   options: [.allowsTransparency])
            .onChange(of: reduceMotion, initial: true) { _, reduced in
                scene.reduceMotion = reduced
            }
            .onChange(of: scheme, initial: true) { _, scheme in
                scene.dark.floatValue = scheme == .dark ? 1 : 0
            }
            .opacity(visible ? 1 : 0)
            .onAppear {
                withAnimation(.easeOut(duration: reduceMotion ? 0.12 : 0.7)) { visible = true }
            }
            .background(Palette.window)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The capsule reacts to either track, including recordings with only system audio.
struct RecordingGlow: View {
    let capture: CaptureController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @StateObject private var scene = GlowScene(recording: true)

    @State private var paused = false

    private var active: Bool {
        switch capture.state {
        case .recording, .endingSoon: true
        default: false
        }
    }

    var body: some View {
        RecordingGlowView(scene: scene, paused: paused)
            .opacity(active ? 1 : 0)
            .animation(.easeOut(duration: reduceMotion ? 0.10 : 0.18), value: active)
            .task(id: active) {
                if active {
                    paused = false
                } else {
                    // Keep the renderer for the next recording, but stop drawing after the fade.
                    try? await Task.sleep(for: .milliseconds(200))
                    if !Task.isCancelled { paused = true }
                }
            }
            .onChange(of: active ? max(capture.meters.me.meter(), capture.meters.remote.meter()) : 0, initial: true) { _, level in scene.inputLevel = level }
            .onChange(of: reduceMotion, initial: true) { _, reduced in scene.reduceMotion = reduced }
            .onChange(of: scheme, initial: true) { _, scheme in
                scene.dark.floatValue = scheme == .dark ? 1 : 0
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// An `SKView` that draws only while its window is on screen, and starts again by itself when the
/// window comes back (closed to the menu bar and reopened, uncovered, restored from the Dock, app
/// activated). `SpriteView`'s `isPaused` is only what SwiftUI last asked for and never follows the
/// window, so a glow whose view had stopped while the window was away stayed frozen.
private struct RecordingGlowView: NSViewRepresentable {
    let scene: SKScene
    let paused: Bool

    func makeNSView(context: Context) -> WindowAwareSKView {
        let view = WindowAwareSKView()
        view.allowsTransparency = true
        view.preferredFramesPerSecond = 30
        view.wantsPaused = paused
        view.presentScene(scene)
        return view
    }

    func updateNSView(_ view: WindowAwareSKView, context: Context) { view.wantsPaused = paused }
}

private final class WindowAwareSKView: SKView {
    var wantsPaused = false { didSet { if wantsPaused != oldValue { sync(restart: false) } } }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return sync(restart: false) }
        let center = NotificationCenter.default
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didBecomeKeyNotification, NSWindow.didMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(windowChanged), name: NSApplication.didBecomeActiveNotification, object: nil)
        sync(restart: true)
    }

    @objc private func windowChanged() { sync(restart: true) }

    private var onScreen: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }

    /// `restart` forces the render loop through a pause first, which revives one that stopped
    /// without `isPaused` ever saying so.
    private func sync(restart: Bool) {
        guard onScreen, !wantsPaused else { isPaused = true; return }
        if restart { isPaused = true }
        isPaused = false
    }
}

private final class GlowScene: SKScene, ObservableObject {
    let dark = SKUniform(name: "dark", float: 0)
    let pointer = SKUniform(name: "pointer", vectorFloat2: .zero)
    private let highlight = SKUniform(name: "highlight", float: 0)
    @Published var hovering = false
    private let dimensions = SKUniform(name: "size", vectorFloat2: SIMD2<Float>(1, 1))
    private let travel = SKUniform(name: "time", float: 0)
    private let field = SKSpriteNode(color: .white, size: CGSize(width: 1, height: 1))
    private var lastFrame: TimeInterval?
    var reduceMotion = false

    var inputLevel: Float = 0
    private let driftOffset = SKUniform(name: "driftOffset", vectorFloat2: .zero)
    private var driftVelocity = SIMD2<Float>.zero
    private var targetVelocity = SIMD2<Float>.zero
    private var timeUntilTurn: Float = 0
    private let recording: Bool
    private let audio = SKUniform(name: "audio", vectorFloat2: .zero)

    init(recording: Bool = false) {
        self.recording = recording
        super.init(size: field.size)
        if recording { travel.floatValue = Float.random(in: 0..<256) }
        scaleMode = .resizeFill
        backgroundColor = .clear
        field.anchorPoint = .zero
        let shader = SKShader(fileNamed: "OnboardingGlow.fsh")
        shader.uniforms = [dimensions, travel, dark, pointer, highlight, audio, driftOffset,
                           SKUniform(name: "perimeter", float: recording ? 1 : 0)]
        field.shader = shader
        addChild(field)
    }

    required init?(coder: NSCoder) { nil }

    override func didChangeSize(_ oldSize: CGSize) {
        field.size = size
        dimensions.vectorFloat2Value = SIMD2(Float(size.width), Float(size.height))
    }

    override func update(_ currentTime: TimeInterval) {
        let elapsed = Float(min(currentTime - (lastFrame ?? currentTime), 0.1))
        if recording {
            if !reduceMotion { advanceDrift(elapsed) }
            let previous = audio.vectorFloat2Value.y
            let response: Float = inputLevel > previous ? 0.06 : 0.35
            let level = previous + (inputLevel - previous) * (1 - exp(-elapsed / response))
            audio.vectorFloat2Value = SIMD2(reduceMotion ? 0 : level, level)
        }
        let target: Float = hovering ? 1 : 0
        if reduceMotion {
            highlight.floatValue = target
        } else {
            highlight.floatValue += (target - highlight.floatValue) * (1 - exp(-elapsed * 14))
            // Resume from the last visible frame after the scene has been paused.
            travel.floatValue += elapsed * 3.5
        }
        lastFrame = currentTime
    }

    private func advanceDrift(_ elapsed: Float) {
        timeUntilTurn -= elapsed
        if timeUntilTurn <= 0 {
            let angle = Float.random(in: 0..<(2 * .pi))
            targetVelocity = SIMD2(cos(angle), sin(angle)) * Float.random(in: 0.24...0.65)
            timeUntilTurn = Float.random(in: 0.9...3.6)
        }
        driftVelocity += (targetVelocity - driftVelocity) * (1 - exp(-elapsed * 2.2))
        driftOffset.vectorFloat2Value += driftVelocity * elapsed
    }
}
