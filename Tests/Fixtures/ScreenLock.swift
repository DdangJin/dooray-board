import AppKit
import CoreGraphics
import DoorayBoardAdapters
import DoorayBoardUI

@main
struct ScreenLockFixture {
    @MainActor
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        precondition(AppDelegate.isSessionLocked(["CGSSessionScreenIsLocked": true, kCGSessionOnConsoleKey: true]),
                     "an already locked console must suppress presentation")
        precondition(AppDelegate.isSessionLocked([kCGSessionOnConsoleKey: false]),
                     "an inactive console session must suppress presentation")
        precondition(!AppDelegate.isSessionLocked([kCGSessionOnConsoleKey: true]),
                     "an unlocked console can omit the private lock flag")
        let suite = "ScreenLockFixture-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let app = AppDelegate(settingsStore: UserDefaultsSettingsStore(defaults: defaults),
                              logger: ConsoleLogger(filePath: directory.appendingPathComponent("app.log").path))
        var escapeCancels = 0
        let panel = QuickControlPanel(callbacks: QuickControlCallbacks(), registerEscapeDismiss: { _ in
            { escapeCancels += 1 }
        })
        app.quickControlPanel = panel
        let anchor = NSRect(x: 400, y: 800, width: 40, height: 24)
        panel.show(anchoredTo: anchor, state: app.buildQuickControlState(),
                   visibleFrameOverride: NSRect(x: 0, y: 0, width: 1200, height: 900))
        precondition(panel.isPanelVisibleForTesting, "expected Quick Control to be open before lock")
        app.handleScreenLocked()
        precondition(!panel.isPanelVisibleForTesting && escapeCancels == 1, "lock must dismiss Quick Control and release its Escape action")

        let anchorView = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 28))
        app.openBoardSettingsMenu(from: anchorView)
        precondition(!panel.isPanelVisibleForTesting, "Quick Control must not reopen while locked")
        app.sessionCoordinator.handleScreenUnlocked()
        precondition(!panel.isPanelVisibleForTesting, "unlock must not reveal the old panel")
        app.openBoardSettingsMenu(from: anchorView)
        precondition(panel.isPanelVisibleForTesting, "Quick Control can open on request after unlock")
        panel.dismiss()
    }
}
