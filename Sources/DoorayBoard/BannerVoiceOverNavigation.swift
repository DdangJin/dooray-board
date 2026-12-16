import AppKit
import DoorayBoardUI

// An accessory app with only non-key panels otherwise reports neither AXFocusedWindow
// nor AXFocusedUIElement, even after it becomes the frontmost application.
@MainActor
final class DoorayBoardApplication: NSApplication {
    weak var bannerOverlay: OverlayCoordinator?

    private var bannerFocus: PillActionButton? {
        guard isActive, keyWindow == nil, NSWorkspace.shared.isVoiceOverEnabled else { return nil }
        return bannerOverlay?.bannerAccessibilityFocus
    }

    override func accessibilityFocusedWindow() -> Any? {
        bannerFocus?.window ?? super.accessibilityFocusedWindow()
    }

    override nonisolated var accessibilityFocusedUIElement: Any? {
        guard Thread.isMainThread else { return super.accessibilityFocusedUIElement }
        // The legacy AX getter is nonisolated. The button never leaves this synchronous
        // main-thread call; don't make NSView Sendable or dispatch a blocking lookup.
        nonisolated(unsafe) var target: Any?
        MainActor.assumeIsolated { target = self.bannerFocus }
        return target ?? super.accessibilityFocusedUIElement
    }
}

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
            if NSApp.isActive {
                focusIfReady(overlay)
            } else {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    static func didBecomeActive(_ overlay: OverlayCoordinator) {
        // AppKit finishes handing off from the menu before VoiceOver receives the target.
        DispatchQueue.main.async { [weak overlay] in
            focusIfReady(overlay)
        }
    }

    private static func focusIfReady(_ overlay: OverlayCoordinator?) {
        guard NSWorkspace.shared.isVoiceOverEnabled else {
            overlay?.endBannerNavigation()
            return
        }
        guard let app = NSApp as? DoorayBoardApplication,
              let button = overlay?.takeBannerFocusTarget(applicationActive: app.isActive) else { return }
        app.bannerOverlay = overlay
        NSAccessibility.post(element: app, notification: .focusedWindowChanged)
        NSAccessibility.post(element: button, notification: .focusedUIElementChanged)
    }
}
