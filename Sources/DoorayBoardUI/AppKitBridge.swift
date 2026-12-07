import AppKit
import DoorayBoardCore
import Foundation

// MARK: - Core <-> AppKit Value Bridges

public extension NSColor {
    static func fromDoorayRGB(_ color: DoorayBoardCore.RGBColor) -> NSColor {
        NSColor(
            calibratedRed: CGFloat(color.red),
            green: CGFloat(color.green),
            blue: CGFloat(color.blue),
            alpha: CGFloat(color.alpha)
        )
    }
}

public enum ScreenBridge {
    @MainActor
    public static func descriptors(from screens: [NSScreen] = NSScreen.screens) -> [DisplayDescriptor] {
        screens.enumerated().compactMap { index, screen in
            let displayId = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return DisplayDescriptor(
                displayId: displayId,
                name: screen.localizedName,
                frame: DisplayRect(
                    x: Double(screen.frame.origin.x),
                    y: Double(screen.frame.origin.y),
                    width: Double(screen.frame.size.width),
                    height: Double(screen.frame.size.height)
                ),
                visibleFrame: DisplayRect(
                    x: Double(screen.visibleFrame.origin.x),
                    y: Double(screen.visibleFrame.origin.y),
                    width: Double(screen.visibleFrame.size.width),
                    height: Double(screen.visibleFrame.size.height)
                ),
                isPrimary: index == 0
            )
        }
    }
}

// MARK: - Non-Focus-Stealing Overlay Panel & Accessibility Primitives

@MainActor
open class NonActivatingOverlayPanel: NSPanel {
    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.appearance = NSAppearance(named: .darkAqua)
        self.isFloatingPanel = true
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    }

    override open var canBecomeKey: Bool { false }
    override open var canBecomeMain: Bool { false }

    public func showWithoutActivating() {
        orderFrontRegardless()
    }
}

@MainActor
open class AccessibleCardContainerView: NSView {
    public var accessibilitySummary: String = ""

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public func isAccessibilityElement() -> Bool {
        false
    }

    override public func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override public func accessibilityLabel() -> String? {
        accessibilitySummary
    }
}

@MainActor
open class AccessibleActionControlView: NSView {
    public var actionLabel: String = ""

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override public func isAccessibilityElement() -> Bool {
        true
    }

    override public func accessibilityRole() -> NSAccessibility.Role? {
        .button
    }

    override public func accessibilityLabel() -> String? {
        actionLabel
    }
}

// MARK: - Frozen Overlay Coordinator Contract (Stage 3 Worker 3)

@MainActor
public protocol OverlayCoordinatorProtocol: AnyObject {
    func apply(_ effects: [BoardEffect])
    func setScreenLocked(_ locked: Bool)
    func setDisplaySleeping(_ sleeping: Bool)
    func stop()
}

// MARK: - Swift 6 Nonisolated-Deinit Cleanup Boxes

final class MainActorTimerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timer != nil
    }

    func set(_ newTimer: Timer?) {
        lock.lock()
        let old = timer
        timer = newTimer
        lock.unlock()
        if let old {
            if Thread.isMainThread {
                old.invalidate()
            } else {
                nonisolated(unsafe) let timerToInvalidate = old
                DispatchQueue.main.async {
                    timerToInvalidate.invalidate()
                }
            }
        }
    }

    func invalidate() {
        set(nil)
    }
}

final class WorkItemBox: @unchecked Sendable {
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?

    var isPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return workItem != nil
    }

    func replace(with newItem: DispatchWorkItem?) {
        lock.lock()
        let old = workItem
        workItem = newItem
        lock.unlock()
        old?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }
}
