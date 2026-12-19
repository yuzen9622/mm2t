import AppKit

/// A Dock quit hands the existing app's work to a windowless launch of the same signed
/// executable. The child registers with Launch Services before the UI exits, but does
/// not open the library, poll the account or watch the microphone until after exit.
@MainActor
enum BackgroundSession {
    private enum Launch: String {
        case background = "--mm2t-background"
        case reopen = "--mm2t-reopen"
        case handoff = "--mm2t-handoff"
    }

    private static let launch = CommandLine.arguments.dropFirst().first.flatMap(Launch.init(rawValue:))
    static var isHelper: Bool { launch == .background }
    static var isHandoff: Bool { launch == .handoff }
    static var isTransition: Bool { launch != nil }

    static func prepare() {
        guard isTransition else { return }
        guard CommandLine.arguments.count >= 3, let parent = pid_t(CommandLine.arguments[2]),
              parent > 1, parent != getpid(),
              NSRunningApplication(processIdentifier: parent)?.executableURL == Bundle.main.executableURL else { exit(EXIT_FAILURE) }
        if isHelper {
            guard getppid() == parent, NSApplication.shared.setActivationPolicy(.accessory) else { exit(EXIT_FAILURE) }
        }
    }

    /// Ignore logouts, restarts, updater requests and explicit termination of the helper.
    static var dockRequestedQuit: Bool {
        guard #available(macOS 27, *), let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEQuitApplication,
              event.paramDescriptor(forKeyword: kAEQuitReason) == nil,
              let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value else { return false }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock"
    }

    private static var launchArguments: [String] {
        var arguments = [String(getpid())]
        if let root = UserDefaults.standard.string(forKey: "MM2TDataRoot") {
            arguments += ["-MM2TDataRoot", root]
        }
        #if DEBUG
        if AssistantScenarioRunner.fixtureRoot != nil {
            for key in ["MM2TFixtureNoKeychain", "MM2TFixtureRunID", "MM2TFixtureDetectMeetings",
                        "MM2TFixtureFirstRun", "MM2TReplayCalendar", "MM2TFixtureIntel",
                        "MM2TReplayAudio", "MM2TReplaySkipCaptions", "MM2TReplayStopAfterDiarize"] {
                if let value = UserDefaults.standard.string(forKey: key) { arguments += ["-" + key, value] }
            }
        }
        #endif
        return arguments
    }

    // Launch Services must own each new foreground session. Promoting an accessory
    // in place loses the system's background indicator on the next Dock quit.
    static func openForeground(handoff: Bool = false) async -> Bool {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = !handoff
        config.arguments = [handoff ? Launch.handoff.rawValue : Launch.reopen.rawValue] + launchArguments
        #if DEBUG
        if AssistantScenarioRunner.fixtureRoot != nil {
            config.environment = ProcessInfo.processInfo.environment.filter { $0.key.hasPrefix("MM2T_COLLAB_") }
        }
        #endif
        let opened = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
        return opened != nil && opened?.processIdentifier != getpid()
    }

    static func start() async -> Bool {
        // An active recording can bring its helper to the foreground in place. In
        // that case let Launch Services register the next session before it quits.
        if isHelper { return await openForeground(handoff: true) }
        guard let executable = Bundle.main.executableURL else { return false }
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = [Launch.background.rawValue] + launchArguments
        do { try helper.run() } catch { return false }
        let deadline = ContinuousClock.now + .seconds(5)
        while helper.isRunning, ContinuousClock.now < deadline {
            if let child = NSRunningApplication(processIdentifier: helper.processIdentifier),
               child.isFinishedLaunching, child.activationPolicy == .accessory { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        if helper.isRunning { helper.terminate() }
        return false
    }

    static func waitForPreviousSession() async {
        let deadline = ContinuousClock.now + .seconds(10)
        guard let previous = pid_t(CommandLine.arguments[2]) else { exit(EXIT_FAILURE) }
        while kill(previous, 0) == 0 {
            guard ContinuousClock.now < deadline else { exit(EXIT_FAILURE) }
            try? await Task.sleep(for: .milliseconds(40))
        }
    }
}
