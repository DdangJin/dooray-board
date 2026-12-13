import AppKit
import Foundation

@MainActor
public final class BannerCardView: AccessibleCardContainerView {
    public var onActivate: ((Bool) -> Void)?
    public var onDismiss: (() -> Void)?
    public var onHoverChanged: ((Bool) -> Void)?
    public var actionButtons: [NSView] = []
    public var attachmentBoxes: [NSView] = []

    private var trackingArea: NSTrackingArea?
    private var isCursorInside = false
    private var isBodyPressed = false
    private var swipeDeltaX: CGFloat = 0
    private var swipeDeltaY: CGFloat = 0

    public func simulateSwipeForTesting(deltaX: CGFloat, deltaY: CGFloat) {
        if abs(deltaX) > abs(deltaY) && abs(deltaX) >= 64 {
            onDismiss?()
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea)
        if isCursorInside != inside {
            isCursorInside = inside
            onHoverChanged?(inside)
        }
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isCursorInside = true
        onHoverChanged?(true)
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isCursorInside = false
        onHoverChanged?(false)
    }

    override public func viewDidHide() {
        super.viewDidHide()
        isBodyPressed = false
        if isCursorInside {
            isCursorInside = false
            onHoverChanged?(false)
        }
    }

    override public func accessibilityLabel() -> String? {
        if !accessibilitySummary.isEmpty {
            return accessibilitySummary
        }
        return toolTip ?? "두레이 알림 배너"
    }

    override public func accessibilityPerformPress() -> Bool {
        guard let onActivate else { return false }
        onActivate(false)
        return true
    }

    override public func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), !isEventInSubview(pt) else { return }
        isBodyPressed = true
    }

    override public func mouseUp(with event: NSEvent) {
        let wasPressed = isBodyPressed
        isBodyPressed = false
        guard wasPressed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if isEventInSubview(pt) {
            return
        }
        if bounds.contains(pt) {
            onActivate?(event.modifierFlags.contains(.option))
        }
    }

    override public func scrollWheel(with event: NSEvent) {
        if !event.momentumPhase.isEmpty || event.phase.isEmpty {
            super.scrollWheel(with: event)
            return
        }
        switch event.phase {
        case .began:
            swipeDeltaX = 0
            swipeDeltaY = 0
        case .changed:
            swipeDeltaX += event.scrollingDeltaX
            swipeDeltaY += event.scrollingDeltaY
        case .ended:
            if abs(swipeDeltaX) > abs(swipeDeltaY) && abs(swipeDeltaX) >= 64 {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                onDismiss?()
            }
            swipeDeltaX = 0
            swipeDeltaY = 0
        case .cancelled:
            swipeDeltaX = 0
            swipeDeltaY = 0
        default:
            break
        }
    }

    private func isEventInSubview(_ pt: NSPoint) -> Bool {
        for btn in actionButtons where !btn.isHidden {
            let btnRect = convert(btn.bounds, from: btn)
            if btnRect.contains(pt) { return true }
        }
        for box in attachmentBoxes where !box.isHidden {
            let boxRect = convert(box.bounds, from: box)
            if boxRect.contains(pt) { return true }
        }
        return false
    }

    override public func rightMouseDown(with event: NSEvent) {}

    override public func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismiss?()
        }
    }
}
