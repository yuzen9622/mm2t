import MM2TApp
import SwiftUI

struct MainApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        AppScenes(delegate: delegate).window
        MenuScene(delegate: delegate)
    }
}

/// Wait for the old session to release its data before presenting any windows.
@available(macOS 15, *)
struct TransitionApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        AppScenes(delegate: delegate).window
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
        MenuScene(delegate: delegate)
    }
}

@MainActor
private struct AppScenes {
    let delegate: AppDelegate

    var window: some Scene {
        // SwiftUI gives the first scene the primary window role, including native full screen.
        Window(Text("mm2t"), id: WindowID.main) {
            RootGuard(delegate: delegate) { app in MainWindow(app: app) }
                .background {
                    // Also accept the unshifted plus key on US keyboards.
                    Button("Increase Text Size") { TextSize.shared.increase() }
                        .keyboardShortcut("=").hidden()
                }
                .windowSharingNone()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 980, height: 680)
        // The window follows its content's size limits: fixed while setup shows, at least the
        // app's minimum otherwise. `MainWindow` sets those limits and animates the frame between them.
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdatesButton() }
            CommandGroup(after: .undoRedo) {
                Button("Undo move") { delegate.app?.folders.undo() }
                    .disabled(delegate.app?.folders.canUndo != true)
            }
            CommandGroup(replacing: .sidebar) {
                Button("Toggle Sidebar") {
                    MainNavigation.shared.sidebarCollapsed.toggle()
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .disabled(delegate.app?.showsSetup ?? true)
            }
            CommandGroup(after: .sidebar) {
                let size = TextSize.shared
                Divider()
                Button("Increase Text Size") { size.increase() }
                    .keyboardShortcut("+")
                    .disabled(!size.canIncrease)
                Button("Decrease Text Size") { size.decrease() }
                    .keyboardShortcut("-")
                    .disabled(!size.canDecrease)
                Button("Actual Text Size") { size.reset() }
                    .keyboardShortcut("0")
                    .disabled(size.offset == 0)
            }
            CommandGroup(after: .textEditing) {
                Button("Search…") { MainNavigation.shared.searchOpen.toggle() }
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(delegate.app?.showsSetup ?? true)
            }
        }
    }
}

private struct MenuScene: Scene {
    @ObservedObject var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra(isInserted: .constant(delegate.showsMenu)) {
            RootGuard(delegate: delegate) { app in MenuBarContent(app: app) }
                .windowSharingNone()
        } label: {
            MenuBarLabel(app: delegate.app)
        }
        .menuBarExtraStyle(.window)
    }
}

enum WindowID {
    static let main = "main"
}

/// Shows the startup error instead of a view when the data folder could not be opened.
struct RootGuard<Content: View>: View {
    @ObservedObject var delegate: AppDelegate
    @ViewBuilder let content: (AppController) -> Content

    var body: some View {
        if let app = delegate.app {
            content(app)
                .font(.system(size: Typo.adjusted(NSFont.systemFontSize)))
                .liveLanguage()
        } else if let error = delegate.startupError {
            ContentUnavailableView {
                Label("mm2t could not start", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            }
            .padding()
        }
    }
}
