import AppKit
import DoorayBoardCore
import Foundation

@MainActor
final class BannerMediaPreviewView: NSImageView {
    private var previewData: Data?
    private var previewSize: NSSize = .zero
    private var sizeLimit: NSSize = .zero

    override var intrinsicContentSize: NSSize { previewSize }

    // The preview is part of the banner body, not a separate control.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(data: Data?, maxSize: NSSize) {
        guard data != previewData || sizeLimit != maxSize else { return }
        sizeLimit = maxSize
        let decoded = data == previewData ? image : data.flatMap { NSImage(data: $0) }
        previewData = data
        if let decoded, decoded.size.width > 0, decoded.size.height > 0 {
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
    var onCopy: (() -> Bool)?
    public var onHoverChanged: ((Bool) -> Void)?
    public var onContextMenuRequested: ((NSPoint, NSView) -> Void)?
    public var actionButtons: [NSView] = []
    public var attachmentBoxes: [NSView] = []

    var onToggleExpansion: (() -> Void)?
    var makeRoomRuleAccessibilityActions: (() -> [NSAccessibilityCustomAction])?
    var onHideBannerStack: (() -> Void)? {
        didSet { if onHideBannerStack == nil { cancelGestures() } }
    }
    var cardRoomOpening: () -> CardRoomOpening = { CardRoomOpening(click: true, optionClick: false) }

    static func openActionTitle(for opening: CardRoomOpening) -> String {
        opening.click ? "대화방 열기" : "두레이 메신저 열기"
    }
    var messageCount = 1 {
        didSet {
            // A reused banner can switch between opening and expanding while pressed.
            if press != nil && (oldValue > 1) != (messageCount > 1) {
                cancelGestures()
            }
        }
    }
    var isExpanded = false {
        didSet {
            guard isExpanded != oldValue else { return }
            cancelGestures()
        }
    }
    weak var messageList: BannerMessageListView?
    weak var expansionHeader: NSView?

    var logger: (any LoggerPort)?
    var pointerSource: (NSEvent) -> String? = { event in
        guard let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID),
              let pid = pid_t(exactly: source), pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    private var trackingArea: NSTrackingArea?
    private var isCursorInside = false
    private var press: (origin: NSPoint, opening: CardRoomOpening)?
    private var didDrag = false
    private var verticalDrag = false
    // An upward gesture hides the stack from anywhere on the banner, unless it still scrolls the message list.
    private var canHideStack = false
    private var gestureHint: NSTextField?
    var gestureHintText: String? { gestureHint?.stringValue }
    private var committingGesture = false

    private enum PointerRegion {
        case outside, control, scrollbar(BannerMessageListView)
        case header, list(BannerMessageListView), body

        var isCardSurface: Bool {
            switch self {
            case .outside, .control, .scrollbar: false
            case .header, .list, .body: true
            }
        }

        var isHeader: Bool {
            if case .header = self { return true }
            return false
        }

        var scrollList: BannerMessageListView? {
            switch self {
            case let .list(list), let .scrollbar(list): list
            default: nil
            }
        }
    }

    private enum ScrollAxis { case horizontal, vertical }
    private var scrollAxis: ScrollAxis?
    private var scrollOffset: NSPoint?
    private var scrollStartEvent: NSEvent?
    private weak var scrollList: BannerMessageListView?
    private var forwardingListScroll = false
    public var motionInputProvider: @MainActor () -> AccessibilityMotionInput = { AccessibilityMotionInput() }

    override public func isAccessibilityElement() -> Bool { true }

    override public func accessibilityHelp() -> String? {
        if onActivate == nil { return "탐색 끝내기" }
        if messageCount > 1 && onToggleExpansion != nil {
            return isExpanded
                ? "원문을 스크롤해 읽거나 동작 메뉴에서 메시지를 접을 수 있습니다."
                : "원문을 읽으려면 동작 메뉴에서 메시지 펼치기를 선택하세요."
        }
        return "동작 메뉴에서 \(Self.openActionTitle(for: cardRoomOpening())) 또는 닫기를 선택하세요."
    }

    public func applyDragVisualForTesting(deltaX: CGFloat) {
        updateSwipe(deltaX, 0)
    }

    public func resetDragVisualForTesting() {
        clearHint()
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
        cancelGestures()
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
        var actions: [NSAccessibilityCustomAction] = []
        if messageCount > 1 && onToggleExpansion != nil {
            let expanded = isExpanded
            actions.append(NSAccessibilityCustomAction(name: expanded ? "메시지 접기" : "메시지 \(messageCount)건 펼치기") { [weak self] in
                guard let self, self.messageCount > 1, self.isExpanded == expanded,
                      let toggle = self.onToggleExpansion else { return false }
                toggle()
                return true
            })
        }
        if onActivate != nil {
            let opening = cardRoomOpening()
            actions.append(NSAccessibilityCustomAction(name: Self.openActionTitle(for: opening)) { [weak self] in
                guard let self, let activate = self.onActivate, opening.matches(self.cardRoomOpening()) else { return false }
                self.logger?.log("activate", "bannerOpenRequested", fields: ["input": "accessibilityAction"])
                activate(false)
                return true
            })
        }
        if onCopy != nil {
            actions.append(NSAccessibilityCustomAction(name: "메시지 복사") { [weak self] in
                self?.onCopy?() == true
            })
        }
        if onSnooze != nil {
            actions.append(NSAccessibilityCustomAction(name: "30분 뒤 다시 알림") { [weak self] in
                guard let self, let onSnooze = self.onSnooze else { return false }
                onSnooze()
                return true
            })
        }
        if let makeRoomRuleAccessibilityActions {
            actions.append(contentsOf: makeRoomRuleAccessibilityActions())
        }
        if onHideBannerStack != nil {
            actions.append(NSAccessibilityCustomAction(name: "새 알림까지 모두 가리기") { [weak self] in
                guard let hide = self?.onHideBannerStack else { return false }
                hide()
                return true
            })
        }
        if onDismiss != nil {
            actions.append(NSAccessibilityCustomAction(name: onActivate == nil ? "탐색 끝내기" : "닫기") { [weak self] in
                guard let dismiss = self?.onDismiss else { return false }
                dismiss()
                return true
            })
        }
        return actions
    }

    override public func accessibilityLabel() -> String? {
        if !accessibilitySummary.isEmpty {
            return accessibilitySummary
        }
        return toolTip ?? "두레이 알림 배너"
    }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        let region = pointerRegion(at: convert(point, from: superview), nativeHit: hit)
        return region.isCardSurface ? self : hit
    }

    override public func mouseDown(with event: NSEvent) {
        let region = pointerRegion(at: convert(event.locationInWindow, from: nil))
        guard region.isCardSurface else { return }
        // VO-Space on a non-actionable child can synthesize a click in a new
        // background banner. VoiceOver must use an explicit accessibility action.
        guard pointerSource(event) != "com.apple.VoiceOver" else {
            press = nil
            resetDragVisual(animated: false)
            logger?.log("activate", "bannerClickIgnored", fields: ["input": "voiceOverPointer"])
            return
        }
        resetScrollGesture()
        resetDragVisual(animated: false)
        press = (event.locationInWindow, cardRoomOpening())
        canHideStack = onHideBannerStack != nil
        didDrag = false
        alphaValue = 0.88
        if !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            wantsLayer = true
            layer?.setAffineTransform(CGAffineTransform(scaleX: 0.992, y: 0.992))
        }
    }

    /// A control handles its own press. Once the pointer moves on, the press becomes a drag of the banner.
    private func takeOverPress(at point: NSPoint) {
        let controls = (actionButtons + attachmentBoxes).lazy.compactMap { $0 as? any DragYieldingControl }
        guard let control = controls.first(where: { $0.pressOrigin != nil }), let origin = control.pressOrigin,
              max(abs(point.x - origin.x), abs(point.y - origin.y)) >= 5 else { return }
        control.yieldPress()
        resetScrollGesture()
        press = (origin, cardRoomOpening())
        canHideStack = onHideBannerStack != nil
        didDrag = false
    }

    override public func mouseDragged(with event: NSEvent) {
        if press == nil { takeOverPress(at: event.locationInWindow) }
        guard let press else { return }
        let point = event.locationInWindow
        let dx = point.x - press.origin.x, dy = point.y - press.origin.y
        guard didDrag || max(abs(dx), abs(dy)) >= 5 else { return }
        if !didDrag {
            didDrag = true
            verticalDrag = abs(dy) >= abs(dx)
        }
        if verticalDrag {
            updateHideGesture(dx: dx, up: dy, threshold: 24)
        } else {
            updateSwipe(dx, dy)
        }
    }

    override public func mouseUp(with event: NSEvent) {
        guard let press else { return }
        self.press = nil
        defer { canHideStack = false }
        let point = event.locationInWindow
        let dx = point.x - press.origin.x, dy = point.y - press.origin.y
        if didDrag || max(abs(dx), abs(dy)) >= 5 {
            let vertical = didDrag ? verticalDrag : abs(dy) >= abs(dx)
            if vertical { finishHideGesture(dx: dx, up: dy, threshold: 24) }
            else { finishSwipe(dx, dy) }
            return
        }
        resetDragVisual(animated: false)
        let region = pointerRegion(at: convert(point, from: nil))
        guard region.isCardSurface else { return }
        let optionPressed = event.modifierFlags.contains(.option)
        if !optionPressed && messageCount > 1 && (!isExpanded || region.isHeader) {
            onToggleExpansion?()
            return
        }
        guard let onActivate, press.opening.matches(cardRoomOpening(), optionPressed: optionPressed) else { return }
        logger?.log("activate", "bannerOpenRequested", fields: ["input": "pointer"])
        onActivate(optionPressed)
    }

    override public func scrollWheel(with event: NSEvent) {
        // At a scroll limit AppKit may send the event back up the responder chain.
        guard !forwardingListScroll else { return }
        if !event.momentumPhase.isEmpty {
            handleMomentum(event.momentumPhase, event: event)
        } else if !event.phase.isEmpty && event.hasPreciseScrollingDeltas {
            trackSwipe(phase: event.phase, dx: event.scrollingDeltaX, dy: event.scrollingDeltaY,
                       event: event, inverted: event.isDirectionInvertedFromDevice)
        } else if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
                  let list = pointerRegion(at: convert(event.locationInWindow, from: nil)).scrollList {
            forwardScroll(event, to: list)
        } else {
            super.scrollWheel(with: event)
        }
    }

    func handleMomentum(_ phase: NSEvent.Phase, event: NSEvent) {
        if scrollAxis == .vertical { forwardToScrollList(event) }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            if scrollOffset != nil { resetDragVisual(animated: true) }
            resetScrollGesture()
        }
    }

    func trackSwipe(phase: NSEvent.Phase, dx: CGFloat, dy: CGFloat, event: NSEvent? = nil, inverted: Bool = false) {
        guard press == nil else { return }
        if phase.contains(.began) {
            if scrollOffset != nil { resetDragVisual(animated: false) }
            resetScrollGesture()
            if let event {
                let region = pointerRegion(at: convert(event.locationInWindow, from: nil))
                scrollList = region.scrollList
                switch region {
                case .outside: return
                // Keep scrollbar input with AppKit, even if the gesture is horizontal.
                case .scrollbar: scrollAxis = .vertical
                // Scrolling does not press anything, so the gesture may start on a control.
                case .control, .header, .list, .body: break
                }
            }
            scrollOffset = .zero
        }
        guard var offset = scrollOffset else { return }
        if phase.contains(.cancelled) {
            if scrollAxis == .vertical, !canHideStack, let event { forwardToScrollList(event) }
            if scrollAxis == .horizontal || canHideStack { resetDragVisual(animated: true) }
            resetScrollGesture()
            return
        }

        if scrollAxis == nil {
            if dx != 0 || dy != 0 {
                scrollAxis = abs(dy) >= abs(dx) ? .vertical : .horizontal
                if scrollAxis == .vertical {
                    let isUpward = (inverted ? -dy : dy) > 0
                    canHideStack = onHideBannerStack != nil
                        && (scrollList.map { isUpward && !$0.canScroll(by: dy) } ?? true)
                    if canHideStack, phase.contains(.began) { scrollStartEvent = event }
                }
                if !canHideStack { startListScroll() }
            } else if phase.contains(.began), scrollList != nil {
                // While the axis is unknown, retain the native scroll's zero-delta start.
                scrollStartEvent = event
            }
        }

        switch scrollAxis {
        case .vertical:
            offset.x += dx
            offset.y += inverted ? -dy : dy
            scrollOffset = offset
            if canHideStack, offset.y < 0, scrollList != nil {
                // Turning back at the end of the list resumes reading.
                canHideStack = false
                clearHint()
                resetDragVisual(animated: false)
                startListScroll()
            }
            if canHideStack {
                if phase.contains(.ended) {
                    finishHideGesture(dx: offset.x, up: offset.y, threshold: 48)
                } else {
                    updateHideGesture(dx: offset.x, up: offset.y, threshold: 48)
                }
            } else if let event { forwardToScrollList(event) }
        case .horizontal:
            offset.x += dx
            offset.y += dy
            scrollOffset = offset
            if phase.contains(.ended) {
                finishSwipe(offset.x, offset.y)
            } else {
                updateSwipe(offset.x, offset.y)
            }
        case nil:
            break
        }
        if phase.contains(.ended) {
            scrollOffset = nil
            scrollStartEvent = nil
            canHideStack = false
            // Keep the chosen axis and list for any following momentum events.
        }
    }

    private func updateHideGesture(dx: CGFloat, up: CGFloat, threshold: CGFloat) {
        // The panel clips its content. Keep the release hint inside even on short banners.
        let lift = canHideStack ? min(max(0, up), 32, bounds.height / 4) : 0
        applyDragVisual(x: 0, y: lift)
        guard canHideStack, up >= 6 else { clearHint(); return }
        showHint(up >= max(threshold, 1.5 * abs(dx)) ? "놓으면 모두 가리기" : "위로 쓸어 모두 가리기")
    }

    private func showHint(_ text: String) {
        guard let header = expansionHeader else { return }
        let label = gestureHint ?? NSTextField(labelWithString: "")
        if gestureHint == nil {
            label.setAccessibilityElement(false)
            label.textColor = .white
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.drawsBackground = true
            label.backgroundColor = .black
            addSubview(label)
            gestureHint = label
        }
        if label.stringValue != text {
            label.stringValue = text
            label.sizeToFit()
        }
        let offset = layer?.affineTransform() ?? .identity
        let top = min(convert(header.bounds, from: header).minY, bounds.maxY - offset.ty)
        label.setFrameOrigin(NSPoint(x: floor(bounds.midX - (label.frame.width + offset.tx) / 2),
                                     y: top - label.frame.height - 3))
    }

    private func finishHideGesture(dx: CGFloat, up: CGFloat, threshold: CGFloat) {
        finishGesture(canHideStack && up >= max(threshold, 1.5 * abs(dx)) ? onHideBannerStack : nil)
    }

    private func clearHint() {
        gestureHint?.removeFromSuperview()
        gestureHint = nil
    }

    private func cancelGestures() {
        press = nil
        resetScrollGesture()
        if !committingGesture { resetDragVisual(animated: false) }
    }

    private func resetScrollGesture() {
        canHideStack = false
        clearHint()
        scrollAxis = nil
        scrollOffset = nil
        scrollStartEvent = nil
        scrollList = nil
    }

    // The list needs the event that began the gesture, which waits until the gesture is known to scroll.
    private func startListScroll() {
        if scrollAxis == .vertical, let start = scrollStartEvent { forwardToScrollList(start) }
        scrollStartEvent = nil
    }

    private func forwardToScrollList(_ event: NSEvent) {
        guard let list = scrollList, list === visibleMessageList else { return }
        forwardScroll(event, to: list)
    }

    private func forwardScroll(_ event: NSEvent, to list: BannerMessageListView) {
        forwardingListScroll = true
        defer { forwardingListScroll = false }
        list.scrollVertically(with: event)
    }

    private func updateSwipe(_ dx: CGFloat, _ dy: CGFloat) {
        let distance = abs(dx) > abs(dy) ? dx : 0
        applyDragVisual(x: max(-140, min(140, distance)), y: 0)
        if abs(distance) >= 64 { showHint("놓으면 이 배너 닫기") }
        else { clearHint() }
    }

    private func finishSwipe(_ dx: CGFloat, _ dy: CGFloat) {
        finishGesture(abs(dx) > abs(dy) && abs(dx) >= 64 ? onDismiss : nil)
    }

    private func finishGesture(_ action: (() -> Void)?) {
        clearHint()
        guard let action else {
            resetDragVisual(animated: true)
            return
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
        // Closing revokes the gesture handlers synchronously. Keep the offset through the panel fade.
        committingGesture = true
        action()
        committingGesture = false
        if (window as? BannerPanel)?.isRetired != true { resetDragVisual(animated: false) }
    }

    private func applyDragVisual(x: CGFloat, y: CGFloat) {
        layer?.removeAnimation(forKey: "bannerSwipeSnap")
        alphaValue = max(0.45, 1.0 - (abs(x) + y) / 180.0)
        guard !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) else {
            layer?.setAffineTransform(.identity)
            return
        }
        wantsLayer = true
        layer?.setAffineTransform(CGAffineTransform(translationX: x, y: y))
    }

    private func resetDragVisual(animated: Bool) {
        let reduceMotion = MotionPolicy.shouldReduceMotion(input: motionInputProvider())
        let start = layer?.presentation()?.affineTransform() ?? layer?.affineTransform() ?? .identity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.removeAnimation(forKey: "bannerSwipeSnap")
        layer?.setAffineTransform(.identity)
        CATransaction.commit()

        if animated && !reduceMotion && window?.isVisible == true {
            let vertical = abs(start.ty) > abs(start.tx)
            let distance = vertical ? start.ty : start.tx
            if abs(distance) > 0.5 {
                let spring = CASpringAnimation(keyPath: vertical ? "transform.translation.y" : "transform.translation.x")
                spring.fromValue = distance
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

    private var visibleMessageList: BannerMessageListView? {
        guard isExpanded, let messageList, !messageList.isHiddenOrHasHiddenAncestor else { return nil }
        return messageList
    }

    private func pointerRegion(at point: NSPoint, nativeHit: NSView? = nil) -> PointerRegion {
        guard bounds.contains(point) else { return .outside }
        let list = visibleMessageList
        if let list, let scroller = list.verticalScroller {
            var hit = nativeHit
            // A mouse-up can arrive at the card even when the pointer now hits the scroller.
            // Ask AppKit only near the scroller; an overlay scroller may not capture hits.
            if hit == nil, contains(point, in: scroller) {
                hit = super.hitTest(convert(point, to: superview))
            }
            if let hit, hit === scroller || hit.isDescendant(of: scroller) {
                return .scrollbar(list)
            }
        }
        for button in actionButtons where contains(point, in: button) { return .control }
        for link in attachmentBoxes where contains(point, in: link) { return .control }
        if let header = expansionHeader, !header.isHiddenOrHasHiddenAncestor {
            // The icon gutter and top padding belong to the header as well.
            if point.y >= convert(header.bounds, from: header).minY { return .header }
        }
        if let list, list.bounds.contains(list.convert(point, from: self)) { return .list(list) }
        return .body
    }

    private func contains(_ point: NSPoint, in view: NSView) -> Bool {
        !view.isHiddenOrHasHiddenAncestor && view.bounds.contains(view.convert(point, from: self))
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
