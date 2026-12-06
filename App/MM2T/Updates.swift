import Foundation
import Sparkle
import SwiftUI

// A menu-bar app can otherwise leave Sparkle's scheduled update window behind other apps.
private final class UpdateReminder: NSObject, SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate {
            Task { @MainActor in Updates.controller.checkForUpdates(nil) }
        }
    }
}

@MainActor
enum Updates {
    private static let reminder = UpdateReminder()
    static let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: reminder)

    /// Builds from source keep the placeholder key, and Sparkle would greet them with an error alert,
    /// so they run without updates.
    static let isConfigured: Bool = {
        guard let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              let data = Data(base64Encoded: key) else { return false }
        return data.count == 32
    }()

    static func start() {
        if isConfigured { controller.startUpdater() }
    }
}

struct CheckForUpdatesButton: View {
    @State private var canCheck = false

    var body: some View {
        if Updates.isConfigured {
            Button("Check for Updates…") { Updates.controller.checkForUpdates(nil) }
                .disabled(!canCheck)
                .onReceive(Updates.controller.updater.publisher(for: \.canCheckForUpdates)) { canCheck = $0 }
        }
    }
}
