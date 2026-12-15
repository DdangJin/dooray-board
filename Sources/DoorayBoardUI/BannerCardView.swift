import AppKit
import DoorayBoardCore
import Foundation

@MainActor
final class BannerMediaPreviewView: NSImageView {
    private var previewData: Data?
    private var previewSize: NSSize = .zero

    override var intrinsicContentSize: NSSize { previewSize }

    // The preview is part of the banner body, not a separate control.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(data: Data?, maxSize: NSSize) {
        guard data != previewData else { return }
        previewData = data
        if let data, let decoded = NSImage(data: data), decoded.size.width > 0, decoded.size.height > 0 {
            let size = decoded.size
            let scale = min(1, maxSize.width / size.width, maxSize.height / size.height)
            previewSize = NSSize(width: size.width * scale, height: size.height * scale)
            image = decoded
        } else {
            image = nil
            previewSize = .zero
        }
        isHidden = image == nil
        invalidateIntrinsicContentSize()
    }
}

@MainActor
public final class BannerCardView: AccessibleCardContainerView {
    public var onActivate: ((Bool) -> Void)?
    public var onDismiss: (() -> Void)?
    public var onSnooze: (() -> Void)?
    public var onCopy: (() -> Void)?
    public var onHoverChanged: ((Bool) -> Void)?
    public var onContextMenuRequested: ((NSPoint, NSView) -> Void)?
    public var actionButtons: [NSView] = []
    public var attachmentBoxes: [NSView] = []

    private var trackingArea: NSTrackingArea?
    private var isCursorInside = false
    private var isBodyPressed = false
    private var swipeDeltaX: CGFloat = 0
    private var swipeDeltaY: CGFloat = 0
    public var motionInputProvider: @MainActor () -> AccessibilityMotionInput = { AccessibilityMotionInput() }

    public func simulateSwipeForTesting(deltaX: CGFloat, deltaY: CGFloat) {
        if abs(deltaX) > abs(deltaY) && abs(deltaX) >= 64 {
            onDismiss?()
        }
    }

    public func applyDragVisualForTesting(deltaX: CGFloat) {
        applyDragVisual(deltaX: deltaX)
    }

    public func resetDragVisualForTesting() {
        resetDragVisual(animated: false)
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
        alphaValue = 1.0
        swipeDeltaX = 0
        swipeDeltaY = 0
        resetDragVisual(animated: false)
        if isCursorInside {
            isCursorInside = false
            onHoverChanged?(false)
        }
    }

    override public func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override public func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions: [NSAccessibilityCustomAction] = [
            NSAccessibilityCustomAction(name: "대화방 열기") { [weak self] in
                self?.onActivate?(false)
                return true
            },
        ]
        if onCopy != nil {
            actions.append(NSAccessibilityCustomAction(name: "메시지 복사") { [weak self] in
                guard let self, let onCopy = self.onCopy else { return false }
                onCopy()
                return true
            })
        }
        if onSnooze != nil {
            actions.append(NSAccessibilityCustomAction(name: "30분 뒤 다시 알림") { [weak self] in
                guard let self, let onSnooze = self.onSnooze else { return false }
                onSnooze()
                return true
            })
        }
        actions.append(NSAccessibilityCustomAction(name: "닫기") { [weak self] in
            self?.onDismiss?()
            return true
        })
        return actions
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
        alphaValue = 0.88
        if !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            wantsLayer = true
            layer?.setAffineTransform(CGAffineTransform(scaleX: 0.992, y: 0.992))
        }
    }

    override public func mouseUp(with event: NSEvent) {
        let wasPressed = isBodyPressed
        isBodyPressed = false
        alphaValue = 1.0
        if wasPressed {
            layer?.setAffineTransform(.identity)
        }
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
            if abs(swipeDeltaX) > abs(swipeDeltaY) {
                applyDragVisual(deltaX: swipeDeltaX)
            }
        case .ended:
            if abs(swipeDeltaX) > abs(swipeDeltaY) && abs(swipeDeltaX) >= 64 {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                onDismiss?()
            } else {
                resetDragVisual(animated: true)
            }
            swipeDeltaX = 0
            swipeDeltaY = 0
        case .cancelled:
            swipeDeltaX = 0
            swipeDeltaY = 0
            resetDragVisual(animated: true)
        default:
            break
        }
    }

    private func applyDragVisual(deltaX: CGFloat) {
        let clamped = max(-140.0, min(140.0, deltaX))
        alphaValue = max(0.28, 1.0 - abs(clamped) / 140.0)
        guard !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) else { return }
        wantsLayer = true
        layer?.setAffineTransform(CGAffineTransform(translationX: clamped, y: 0))
    }

    private func resetDragVisual(animated: Bool) {
        let reduceMotion = MotionPolicy.shouldReduceMotion(input: motionInputProvider())
        let startTx = layer?.presentation()?.affineTransform().tx ?? layer?.affineTransform().tx ?? 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAnimation(forKey: "bannerSwipeSnap")
        layer?.setAffineTransform(.identity)
        CATransaction.commit()

        if animated && !reduceMotion && window?.isVisible == true {
            if abs(startTx) > 0.5 {
                let spring = CASpringAnimation(keyPath: "transform.translation.x")
                spring.fromValue = startTx
                spring.toValue = 0
                spring.mass = 1.0
                spring.stiffness = 380
                spring.damping = 26
                spring.duration = spring.settlingDuration
                spring.isRemovedOnCompletion = true
                layer?.add(spring, forKey: "bannerSwipeSnap")
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                animator().alphaValue = 1.0
            }
        } else {
            alphaValue = 1.0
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
        guard bounds.contains(pt) else { return }
        if let onContextMenuRequested {
            onContextMenuRequested(pt, self)
        } else {
            onDismiss?()
        }
    }
}
