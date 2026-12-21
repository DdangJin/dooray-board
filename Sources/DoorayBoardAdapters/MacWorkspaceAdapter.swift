import AppKit
import DoorayBoardCore
import Foundation

public struct MacWorkspaceAdapter: WorkspacePort {
    public init() {}

    public func isDoorayMessengerRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.doorayBundleID).isEmpty
    }

    public func activateDoorayMessenger() -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.doorayBundleID)
        if let app = running.first {
            return app.activate()
        }
        return NSWorkspace.shared.open(URL(fileURLWithPath: AppConstants.doorayAppPath))
    }

    public func openURL(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    public func accessibilityMotionInput() -> AccessibilityMotionInput {
        AccessibilityMotionInput(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            differentiateWithoutColor: NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
        )
    }

    public func playHighPrioritySound() {
        playHighPrioritySound(named: "Glass")
    }

    public func playHighPrioritySound(named soundName: String) {
        let trimmed = soundName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "none" || lower == "무음" || lower == "silent" {
            return
        }
        let resolvedName = trimmed.isEmpty ? "Glass" : trimmed
        if let sound = NSSound(named: NSSound.Name(resolvedName)) {
            sound.play()
        } else {
            NSSound(named: NSSound.Name("Glass"))?.play()
        }
    }
}
