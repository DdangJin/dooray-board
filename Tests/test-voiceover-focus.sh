#!/usr/bin/env bash
set -euo pipefail
case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/.."
root=$PWD
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

# Compile the production focus adapter unchanged, with process-local synthetic
# framework inputs: no WindowServer, application activation, or VoiceOver changes.
cat > AppKit.swift <<'SWIFT'
@_exported import Foundation

@MainActor public final class FocusElement { public init() {} }
@MainActor public final class NSWindow {
    public init() {}
    public var isVisible = true
    public let focus = FocusElement()
    public func orderFrontRegardless() {}
}
@MainActor open class NSApplication {
    public init() {}
    public var isActive = true
    public var keyWindow: NSWindow?
    open func accessibilityFocusedWindow() -> Any? { keyWindow }
    open nonisolated var accessibilityFocusedUIElement: Any? {
        let focus: FocusElement? = MainActor.assumeIsolated { keyWindow?.focus }
        return focus
    }
    public private(set) var activationRequests = 0
    public func activate(ignoringOtherApps: Bool) { activationRequests += 1 }
}
@MainActor public var NSApp: NSApplication! = nil
@MainActor public final class NSWorkspace {
    public static let shared = NSWorkspace()
    public var isVoiceOverEnabled = true
}
@MainActor public enum NSAccessibility {
    public enum Notification { case focusedWindowChanged, focusedUIElementChanged }
    public static func post(element: Any, notification: Notification) {}
}
SWIFT
cat > DoorayBoardUI.swift <<'SWIFT'
import AppKit

@MainActor public final class PillActionButton {
    public init() {}
    public var isEnabled = true
    public let window: NSWindow? = NSWindow()
}
@MainActor public final class OverlayCoordinator {
    public init() {}
    public let close = PillActionButton()
    public private(set) var bannerAccessibilityFocus: PillActionButton?
    private var pending = false
    public func beginBannerNavigation() -> PillActionButton? { pending = true; return close }
    public func endBannerNavigation() { pending = false; bannerAccessibilityFocus = nil }
    public func takeBannerFocusTarget(applicationActive: Bool) -> PillActionButton? {
        guard applicationActive, pending else { return nil }
        pending = false
        bannerAccessibilityFocus = close
        return close
    }
}
SWIFT
# Compile the actual Settings action without starting the application.
{
    printf '%s\n' 'import AppKit' 'import DoorayBoardUI' 'extension AppDelegate {'
    awk '
        /^    @objc func openSettingsWindow\(\)/ { copying = 1 }
        copying { print }
        copying && /^    }$/ { found = 1; exit }
        END { if (!found) exit 1 }
    ' "$root/Sources/DoorayBoard/AppDelegate+Actions.swift"
    printf '}\n'
} > SettingsAction.swift
cat > Probe.swift <<'SWIFT'
import AppKit
import DoorayBoardUI

@MainActor final class QuickControlPanel {
    func dismiss() {}
}
@MainActor final class SettingsWindowController {
    let window: NSWindow? = NSWindow()
    init(state: Int, callbacks: Int) {}
    func refresh(state: Int) {}
    func showWindow(_ sender: Any?) { NSApp.keyWindow = window }
}
@MainActor final class AppDelegate: NSObject {
    var quickControlPanel: QuickControlPanel?
    var settingsWindowController: SettingsWindowController?
    let overlayCoordinator = OverlayCoordinator()
    func buildQuickControlState() -> Int { 0 }
    func buildSettingsWindowCallbacks() -> Int { 0 }
}

@main struct Probe {
    @MainActor static func main() async {
        let app = DoorayBoardApplication()
        NSApp = app
        let delegate = AppDelegate()
        let settingsController = SettingsWindowController(state: 0, callbacks: 0)
        delegate.settingsWindowController = settingsController
        let settings = settingsController.window!
        app.keyWindow = settings
        let overlay = delegate.overlayCoordinator
        var failures = 0

        func expect(_ label: String, window: NSWindow?, element: AnyObject?) {
            let actualWindow = app.accessibilityFocusedWindow() as? NSWindow
            let actualElement = app.accessibilityFocusedUIElement as AnyObject?
            if actualWindow !== window {
                failures += 1
                print("\(label) AXFocusedWindow: expected \(window === overlay.close.window ? "banner" : "Settings"); actual \(actualWindow === overlay.close.window ? "banner" : "other")")
            }
            if actualElement !== element {
                failures += 1
                print("\(label) AXFocusedUIElement: expected \(element === overlay.close ? "banner close" : "Settings control"); actual \(actualElement === overlay.close ? "banner close" : "other")")
            }
        }

        func drainMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        func explore() async {
            BannerVoiceOverNavigation.explore(overlay)
            await drainMainQueue()
        }

        expect("passive key window", window: settings, element: settings.focus)
        NSWorkspace.shared.isVoiceOverEnabled = false
        await explore()
        expect("VoiceOver off", window: settings, element: settings.focus)
        NSWorkspace.shared.isVoiceOverEnabled = true
        await explore()
        expect("explicit exploration while Settings is key", window: overlay.close.window, element: overlay.close)

        delegate.openSettingsWindow()
        await drainMainQueue()
        expect("explicit Settings reopen during exploration", window: settings, element: settings.focus)

        overlay.endBannerNavigation()
        expect("after exploration ends", window: settings, element: settings.focus)
        app.keyWindow = nil
        await explore()
        expect("explicit exploration without key window", window: overlay.close.window, element: overlay.close)

        delegate.settingsWindowController = nil
        delegate.openSettingsWindow()
        await drainMainQueue()
        let newlyOpened = delegate.settingsWindowController!.window!
        expect("explicit first Settings opening during exploration", window: newlyOpened, element: newlyOpened.focus)

        overlay.endBannerNavigation()
        app.isActive = false
        let activationRequests = app.activationRequests
        await explore()
        if app.activationRequests - activationRequests != 1 {
            failures += 1
            print("Expected one activation request; actual \(app.activationRequests - activationRequests)")
        }
        app.keyWindow = settings
        app.isActive = true
        BannerVoiceOverNavigation.didBecomeActive(overlay)
        await drainMainQueue()
        expect("explicit exploration after activation restores Settings", window: overlay.close.window, element: overlay.close)
        if failures > 0 { exit(1) }
    }
}
SWIFT

for module in AppKit DoorayBoardUI; do
    swiftc -swift-version 6 -warnings-as-errors -I . -emit-library -emit-module -static \
        -module-name "$module" "$module.swift"
done
swiftc -swift-version 6 -warnings-as-errors -I . -L . -lDoorayBoardUI -lAppKit \
    "$root/Sources/DoorayBoard/BannerVoiceOverNavigation.swift" SettingsAction.swift Probe.swift -o probe
./probe
