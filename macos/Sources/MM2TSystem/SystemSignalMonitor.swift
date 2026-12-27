import AppKit
import ApplicationServices
import CoreAudio
import MM2TCore
import ScriptingBridge

/// Reads the raw inputs for `MeetingDetector` from the system. Each source degrades on its own:
///
/// - Mic use (Core Audio process objects): no permission needed.
/// - Frontmost app (NSWorkspace): no permission needed.
/// - Window title (Accessibility API): needs Accessibility; nil without it.
/// - Browser tab URL (Apple Events): needs Automation for that browser; nil without it, and never
///   prompts. Firefox has no scripting URL access, so it relies on the window title.
@MainActor
public enum SystemSignalReader {
    public static func read() -> RawSignals {
        let clients = ((try? AudioProcesses.list()) ?? []).map(\.client)
        let frontmost = NSWorkspace.shared.frontmostApplication
        let bundleID = frontmost?.bundleIdentifier
        return RawSignals(
            clients: clients,
            frontmostBundleID: bundleID,
            frontmostWindowTitle: frontmost.flatMap { focusedWindowTitle(pid: $0.processIdentifier) },
            browserURL: frontmost.flatMap { app in app.bundleIdentifier.flatMap { activeTabURL(bundleID: $0, pid: app.processIdentifier) } })
    }

    /// The name Finder shows for an installed app; nil when no app has `bundleID`.
    public static func appName(bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    public static func focusedWindowTitle(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window, CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title) == .success
        else { return nil }
        return title as? String
    }

    /// nil for non-browsers, for browsers without a scripting URL, and when Automation is not granted.
    public static func activeTabURL(bundleID: String) -> URL? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        // A browser driven by automation (such as the Mbot worker's) shares the user's bundle ID; ask the user's own.
        let app = running.first { $0 == NSWorkspace.shared.frontmostApplication }
            ?? running.first { !isAutomated($0.processIdentifier) } ?? running.first
        return activeTabURL(bundleID: bundleID, pid: app?.processIdentifier)
    }

    /// The active tab of one running instance. Apple Events sent by bundle ID reach whichever instance
    /// launched first, so they go to the process itself.
    public static func activeTabURL(bundleID: String, pid: pid_t?) -> URL? {
        guard BrowserScripting.scriptableBrowsers.contains(bundleID),
              Permissions.automation(of: bundleID) == .granted else { return nil }
        if bundleID == "com.apple.Safari" || pid == nil {
            guard let script = BrowserScripting.activeTabScript(bundleID) else { return nil }
            var error: NSDictionary?
            let result = NSAppleScript(source: script)?.executeAndReturnError(&error)
            return result?.stringValue.flatMap(URL.init(string:))
        }
        guard let pid, let browser = SBApplication(processIdentifier: pid) else { return nil }
        browser.timeout = 60
        // A process can return a plain SBApplication without Chromium's KVC
        // accessors. Use its dictionary codes (cwin, acTa, URL ) directly.
        guard let window = browser.elementArray(withCode: 0x6377696E).firstObject as? SBObject else { return nil }
        let tab = window.property(withCode: 0x61635461)
        return (tab.property(withCode: 0x55524C20).get() as? String).flatMap(URL.init(string:))
    }

    /// True for a browser started by test or bot automation, from its launch arguments.
    static func isAutomated(_ pid: pid_t) -> Bool {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return false }
        let text = String(decoding: buffer.prefix(size), as: UTF8.self)
        return text.contains("--enable-automation") || text.contains("--remote-debugging-pipe")
    }
}

public enum BrowserScripting {
    /// Firefox exposes no tab URL over Apple Events; detection falls back to the window title.
    static let unscriptable: Set<String> = ["org.mozilla.firefox"]

    /// Every browser `MeetingDetector` recognizes except Safari speaks the Chromium dictionary.
    public static func activeTabScript(_ bundleID: String) -> String? {
        guard scriptableBrowsers.contains(bundleID) else { return nil }
        let body = bundleID == "com.apple.Safari" ? "get URL of front document" : "get URL of active tab of front window"
        return """
        with timeout of 1 second
            tell application id "\(bundleID)" to \(body)
        end timeout
        """
    }

    public static var scriptableBrowsers: Set<String> { MeetingDetector.browsers.subtracting(unscriptable) }
}

/// Produces `SystemSignals` on a timer and immediately when any process starts or stops input,
/// so a meeting's end is seen within `releaseGrace` of the app releasing the mic, not a poll later.
@MainActor
public final class SystemSignalMonitor {
    public typealias Handler = @MainActor (SystemSignals, RawSignals) -> Void

    private var assembler: SignalAssembler
    private let interval: TimeInterval
    private var handler: Handler?
    private var timer: Timer?
    private var listListener: PropertyListener?
    private var inputListeners: [AudioObjectID: PropertyListener] = [:]
    private var activation: NSObjectProtocol?

    public init(interval: TimeInterval = 1, releaseGrace: TimeInterval = 3) {
        self.interval = interval
        assembler = SignalAssembler(ownPID: getpid(), releaseGrace: releaseGrace)
    }

    public func start(_ handler: @escaping Handler) {
        self.handler = handler
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        listListener = try? PropertyListener(systemObject, kAudioHardwarePropertyProcessObjectList, queue: .main) { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.watchProcesses(); self?.poll() } }
        }
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        watchProcesses()
        poll()
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        listListener?.remove()
        inputListeners.values.forEach { $0.remove() }
        inputListeners = [:]
        activation.map(NSWorkspace.shared.notificationCenter.removeObserver)
        handler = nil
    }

    public func poll() {
        guard let handler else { return }
        let raw = SystemSignalReader.read()
        handler(assembler.assemble(raw, now: ProcessInfo.processInfo.systemUptime), raw)
    }

    private func watchProcesses() {
        let objects = Set((try? CoreAudioProperty.array(systemObject, kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)) ?? [])
        for gone in Set(inputListeners.keys).subtracting(objects) {
            inputListeners.removeValue(forKey: gone)?.remove()
        }
        for object in objects.subtracting(inputListeners.keys) {
            inputListeners[object] = try? PropertyListener(object, kAudioProcessPropertyIsRunningInput, queue: .main) { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.poll() } }
            }
        }
    }
}
