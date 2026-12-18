import AppKit
import WebKit
import MM2TApp
import SwiftUI

/// Keep meter updates local to the avatar, especially when the sidebar is open.
@MainActor struct MbotStatus {
    let capture: CaptureController
    var queue: ProcessingQueue?
    var assistant: AssistantModel?
    var awaitingSpeaker = false
    var attendances: MbotAttendances?

    init(app: AppController, assistant: AssistantModel? = nil, awaitingSpeaker: Bool = false,
         attendances: MbotAttendances? = nil) {
        capture = app.capture
        queue = app.queue
        self.assistant = assistant
        self.awaitingSpeaker = awaitingSpeaker
        self.attendances = attendances
    }

    init(capture: CaptureController) { self.capture = capture }

    func activity(at date: Date) -> MbotActivity {
        let live = capture.liveAssistant
        let active = capture.state.isCapturing
        let thinking = assistant?.isRunning == true || (active && (live.isRunning || live.sending ||
            live.timeline.turns.last?.state == .running))
        let processing = queue?.activeJob != nil || attendances?.followUps.contains { ["ready", "claimed"].contains($0.status) } == true
        let age = queue?.summaryFinishedAt.map { date.timeIntervalSince($0) } ?? .infinity
        var failed = active && (capture.meters.writeFailed || live.sendFailed || live.providerError != nil)
        if !active && !processing, case .failed = queue?.lastResult?.outcome { failed = true }
        if let attendances, attendances.error != nil { failed = true }
        let waiting = awaitingSpeaker || queue?.pendingSetup.isEmpty == false ||
            attendances?.items.contains { $0.status == "waiting_admission" || ($0.status == "in_call" && $0.capture == "paused") } == true
        return .resolve(capture: capture.state, thinking: thinking, processing: processing, waiting: waiting,
                        failed: failed, finished: age >= 0 && age < 4.1)
    }
}

struct RecordingMbot: View {
    let capture: CaptureController
    let size: CGFloat

    var body: some View {
        MbotAvatar(status: MbotStatus(capture: capture), size: size)
            .accessibilityLabel(isPaused ? "Paused" : "Recording")
    }

    private var isPaused: Bool { if case .paused = capture.state { true } else { false } }
}

struct MbotAvatar: View {
    let status: MbotStatus
    let size: CGFloat
    var gaze: CGPoint?
    /// A short-lived pose that wins over the status: a click, a connection that just worked.
    var reaction: MbotReaction?
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var started = Date()

    var body: some View {
        let meter = status.capture.meters
        let level = MbotActivity.level(capture: status.capture.state, local: meter.me.meter(floor: -45),
                                       remote: meter.remote.meter(floor: -45))
        TimelineView(.animation(minimumInterval: 1 / 12, paused: reduce)) { clock in
            let mode = reaction?.state ?? status.activity(at: reduce ? .distantFuture : clock.date)
            let pulse = reduce || mode != .idle ? 1 : 1 + level * 0.085
            Group {
                if size > 40 {
                    LiveMbot(mode: mode, happy: reaction?.happy == true, pointer: gaze, reduce: reduce)
                } else {
                    let elapsed = clock.date.timeIntervalSince(started)
                    let index = reduce ? 96 : Int(max(0, elapsed) * 12) % 96
                    // Sheets from renderAvatarSvg. The last frame respects Reduce Motion.
                    if let frame = Self.frame(mode, index) {
                        Image(decorative: frame, scale: 2).resizable().interpolation(.high)
                            .frame(width: size, height: size)
                    }
                }
            }
            .scaleEffect(pulse)
            .animation(reduce ? nil : .easeOut(duration: 0.11), value: pulse)
            .onChange(of: mode) { started = clock.date }
        }
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "Mbot"))
    }

    private static var sheets = [MbotActivity: CGImage]()

    private static func frame(_ mode: MbotActivity, _ index: Int) -> CGImage? {
        if sheets[mode] == nil,
           let url = Bundle.main.url(forResource: "Mbot-" + mode.rawValue, withExtension: "png"),
           let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            sheets[mode] = CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        return sheets[mode]?.cropping(to: CGRect(x: index % 12 * 64, y: index / 12 * 64, width: 64, height: 64))
    }
}

/// Only the large interactive avatar uses a live canvas. Both scripts and the
/// definition are app resources. The web view never loads a remote page.
private struct LiveMbot: NSViewRepresentable {
    let mode: MbotActivity
    let happy: Bool
    let pointer: CGPoint?
    let reduce: Bool

    struct Input: Equatable {
        let mode: MbotActivity
        let happy: Bool
        let pointer: CGPoint?
        let reduce: Bool
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var input: Input?
        var ready = false

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            apply(to: webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            webView.loadHTMLString(LiveMbot.html, baseURL: nil)
        }

        func apply(to view: WKWebView) {
            guard ready, let input else { return }
            var arguments: [String: Any] = ["state": input.mode.rawValue, "happy": input.happy, "reduce": input.reduce]
            if let p = input.pointer { arguments["x"] = p.x; arguments["y"] = p.y }
            view.callAsyncJavaScript("window.updateMbot(state, happy, reduce, typeof x === 'number' ? x : null, typeof y === 'number' ? y : null)",
                                     arguments: arguments, in: nil, in: .page, completionHandler: nil)
        }
    }

    private static let html = """
    <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
    <style>html,body{margin:0;width:100%;height:100%;overflow:hidden;background:transparent}#avatar{position:absolute;width:76%;height:76%;top:12%;left:12%}</style>
    <body><div id="avatar"></div></body>
    """

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if let asset = Bundle.main.url(forResource: "mm2t-bot-avatar", withExtension: "json"),
           let definition = try? String(contentsOf: asset, encoding: .utf8),
           let file = Bundle.main.url(forResource: "OpenBotAvatar", withExtension: "js"),
           let renderer = try? String(contentsOf: file, encoding: .utf8) {
            let script = WKUserScript(source: "window.definition = " + definition + ";\n" + renderer,
                                      injectionTime: .atDocumentEnd, forMainFrameOnly: true)
            config.userContentController.addUserScript(script)
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.underPageBackgroundColor = .clear
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = context.coordinator
        view.loadHTMLString(Self.html, baseURL: nil)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let next = Input(mode: mode, happy: happy, pointer: pointer, reduce: reduce)
        guard next != context.coordinator.input else { return }
        context.coordinator.input = next
        context.coordinator.apply(to: view)
    }
}

struct MbotReaction: Equatable {
    var state: MbotActivity?
    var happy = false
    /// Tells two equal reactions in a row apart, so a second double-click restarts the first.
    var id = 0
}

/// The big Mbot answers the pointer. A click makes it hop, a double-click makes it celebrate,
/// and a run of pokes makes it sigh and look away.
struct InteractiveMbot: View {
    let status: MbotStatus
    let size: CGFloat
    var gaze: CGPoint?
    /// A pose the page holds in place of the status, below any click reaction.
    var base: MbotReaction?
    /// A reaction the page asks for, such as an assistant that has just connected.
    var cue: MbotReaction?
    @State private var reaction: MbotReaction?
    @State private var pokes: [Date] = []
    @State private var squeeze = false
    @State private var hovering = false
    @State private var clear: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        MbotAvatar(status: status, size: size, gaze: gaze, reaction: reaction ?? base)
            .scaleEffect(squeeze ? 0.93 : hovering ? 1.025 : 1)
            .animation(reduce ? nil : .spring(response: 0.26, dampingFraction: 0.5), value: squeeze)
            .motion(Motion.touch, value: hovering)
            // The avatar itself never takes the pointer (its web view would swallow clicks).
            .overlay {
                Circle().fill(Color.clear).contentShape(Circle()).padding(size * 0.2)
                    // One gesture answers at once; the second click of a double-click turns the hop into a celebration.
                    .onTapGesture { poke(clicks: NSApp.currentEvent?.clickCount ?? 1) }
                    .onHover { inside in
                        hovering = inside
                        if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
                    }
            }
            .onChange(of: cue) { if let cue { react(cue, for: .seconds(4.2), haptic: false) } }
            .onDisappear { clear?.cancel(); if hovering { NSCursor.pop() } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Mbot"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: Text("Celebrate")) {
                react(.init(state: .done, happy: true), for: .seconds(3.2), haptic: false)
            }
    }

    private func poke(clicks: Int) {
        let now = Date()
        pokes = pokes.filter { now.timeIntervalSince($0) < 3 } + [now]
        squeeze = true
        Task { try? await Task.sleep(for: .milliseconds(120)); squeeze = false }
        if pokes.count >= 6 {
            pokes.removeAll()
            react(.init(state: .waiting), for: .seconds(2.6), haptic: false)
        } else if clicks == 2 {
            react(.init(state: .done, happy: true), for: .seconds(3.2), haptic: true)
        } else if reaction?.state != .done {
            react(.init(state: .idle, happy: true), for: .seconds(1.6), haptic: false)
        }
    }

    private func react(_ next: MbotReaction, for duration: Duration, haptic: Bool) {
        var next = next
        next.id = (reaction?.id ?? 0) + 1
        reaction = next
        if haptic { NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now) }
        clear?.cancel()
        clear = Task {
            do { try await Task.sleep(for: duration) } catch { return }
            reaction = nil
        }
    }
}
