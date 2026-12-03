import AppKit
import DoorayBoardCore
import Foundation

public struct MacWorkspaceAdapter: WorkspacePort {
    public init() {}

    public func isDoorayMessengerRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.doorayBundleID).isEmpty
    }

    public func activateDoorayMessenger() {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.doorayBundleID)
        if let app = running.first {
            app.activate()
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: AppConstants.doorayAppPath))
        }
    }

    public func openURL(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    public func accessibilityMotionInput() -> AccessibilityMotionInput {
        AccessibilityMotionInput(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        )
    }

    public func playHighPrioritySound() {
        NSSound(named: NSSound.Name("Glass"))?.play()
    }
}
