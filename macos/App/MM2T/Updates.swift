import Foundation
import Sparkle
import SwiftUI

@MainActor @Observable
final class Updates: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    static let shared = Updates()
    @ObservationIgnored lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self
    )

    static let isConfigured: Bool = {
        guard let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              let data = Data(base64Encoded: key) else { return false }
        return data.count == 32
    }()

    private var hasActiveWork: () -> Bool = { false }
    private(set) var version: String?
    private(set) var toastVersion: String?
    private var install: (() -> Void)?

    func start(hasActiveWork: @escaping () -> Bool) {
        guard Self.isConfigured else { return }
        self.hasActiveWork = hasActiveWork
        controller.startUpdater()
        // Sparkle accepts a launch check before its first scheduled cycle starts.
        let updater = controller.updater
        if updater.automaticallyChecksForUpdates && !updater.sessionInProgress {
            updater.checkForUpdatesInBackground()
        }
    }

    var title: LocalizedStringKey {
        if install != nil { return "Restart to Update" }
        return version == nil ? "Check for Updates…" : "View Update…"
    }

    var readyToInstall: Bool { install != nil }
    var canRestart: Bool { !hasActiveWork() }

    func performAction() {
        if let install {
            if canRestart { install() }
        } else if controller.updater.canCheckForUpdates {
            controller.checkForUpdates(nil)
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        if !item.isCriticalUpdate { toastVersion = item.displayVersionString }
    }

    func dismissToast() {
        toastVersion = nil
    }

    // Sparkle still installs on normal quit. Keep its prepared installer for a one-click restart.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        guard !item.isCriticalUpdate else { return false }
        version = item.displayVersionString
        install = immediateInstallHandler
        return true
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { canRestart }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        dismissToast()
        version = nil
        install = nil
    }

    // When downloads need approval, show an in-app reminder until the user asks for Sparkle's UI.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        update.isCriticalUpdate
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if handleShowingUpdate {
            dismissToast()
        } else {
            version = update.displayVersionString
        }
    }
}

struct CheckForUpdatesButton: View {
    private let updates = Updates.shared
    @State private var canCheck = false

    var body: some View {
        if Updates.isConfigured {
            Button(updates.title) { updates.performAction() }
                .disabled(updates.readyToInstall ? !updates.canRestart : !canCheck)
                .onReceive(updates.controller.updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
        }
    }
}

struct PendingUpdateButton: View {
    private let updates = Updates.shared

    var body: some View {
        if let version = updates.version {
            PillButton(updates.title, icon: "refresh") { updates.performAction() }
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .disabled(updates.readyToInstall && !updates.canRestart)
                .help("mm2t \(version)")
        }
    }
}

struct UpdateToast: View {
    private let updates = Updates.shared
    @Environment(\.controlActiveState) private var windowState

    var body: some View {
        ZStack {
            if windowState == .key, let version = updates.toastVersion {
                let message = updates.version == nil
                    ? String(localized: "Downloading mm2t \(version)…")
                    : String(localized: "mm2t \(version) is available")
                HStack(spacing: 10) {
                    if updates.version == nil {
                        ProgressView().controlSize(.small)
                    }
                    Text(verbatim: message).font(Typo.bodyStrong).foregroundStyle(Palette.text)
                    PendingUpdateButton()
                    Button { updates.dismissToast() } label: {
                        Icon("x", size: 15).frame(width: 24, height: 24).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
                .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 9)
                .background(Palette.panel, in: Capsule())
                .shadow(color: Palette.shadow, radius: 14, y: 4)
                .entrance(from: .top, distance: 10)
                .task(id: message) {
                    AccessibilityNotification.Announcement(message).post()
                    guard updates.version != nil else { return }
                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                    updates.dismissToast()
                }
            }
        }
        .motion(Motion.reveal, value: updates.toastVersion)
    }
}

struct UpdateSettings: View {
    private let updater = Updates.shared.controller.updater
    @State private var checks = false
    @State private var downloads = false

    var body: some View {
        Toggle("Automatically check for updates", isOn: Binding(
            get: { checks }, set: { updater.automaticallyChecksForUpdates = $0 }
        ))
        .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) { checks = $0 }
        Toggle("Download updates and install on quit", isOn: Binding(
            get: { downloads }, set: { updater.automaticallyDownloadsUpdates = $0 }
        ))
        .disabled(!checks)
        .onReceive(updater.publisher(for: \.automaticallyDownloadsUpdates)) { downloads = $0 }
    }
}
