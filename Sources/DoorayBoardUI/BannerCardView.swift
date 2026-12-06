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

    override public func mouseDown(with event: NSEvent) {}

    override public func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        for btn in actionButtons where !btn.isHidden {
            let btnRect = convert(btn.bounds, from: btn)
            if btnRect.contains(pt) {
                return
            }
        }
        for box in attachmentBoxes where !box.isHidden {
            let boxRect = convert(box.bounds, from: box)
            if boxRect.contains(pt) {
                return
            }
        }
        if bounds.contains(pt) {
            onActivate?(event.modifierFlags.contains(.option))
        }
    }

    override public func rightMouseDown(with event: NSEvent) {}

    override public func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismiss?()
        }
    }
}
