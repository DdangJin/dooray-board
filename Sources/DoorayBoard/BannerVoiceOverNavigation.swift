import AppKit
import DoorayBoardUI

@MainActor
enum BannerVoiceOverNavigation {
    static func explore(_ overlay: OverlayCoordinator) {
        // Capture the selected panel before the menu unwinds. A new arrival must not
        // redirect the user's close action to another conversation.
        guard NSWorkspace.shared.isVoiceOverEnabled,
              let button = overlay.beginBannerNavigation() else { return }
        DispatchQueue.main.async { [weak button, weak overlay] in
            guard NSWorkspace.shared.isVoiceOverEnabled, let button,
                  button.isEnabled, button.window?.isVisible == true else {
                overlay?.endBannerNavigation()
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            NSAccessibility.post(element: button, notification: .focusedUIElementChanged)
        }
    }
}
