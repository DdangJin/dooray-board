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
    private var startedOnHeader = false
    private var hideHint: NSTextField?
    var hideHintText: String? { hideHint?.stringValue }

    private enum PointerRegion {
        case outside, control, scrollbar(BannerMessageListView)
        case header, headerBand, list(BannerMessageListView), body

        var isCardSurface: Bool {
            switch self {
            case .outside, .control, .scrollbar: false
            case .header, .headerBand, .list, .body: true
            }
        }

        var isInHeaderClickBand: Bool {
            switch self {
            case .header, .headerBand: true
            default: false
            }
        }

        var isInsideHeader: Bool {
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
        startedOnHeader = region.isInsideHeader && onHideBannerStack != nil
        didDrag = false
        alphaValue = 0.88
        if !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            wantsLayer = true
            layer?.setAffineTransform(CGAffineTransform(scaleX: 0.992, y: 0.992))
        }
    }

    override public func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let point = event.locationInWindow
        let dx = point.x - press.origin.x, dy = point.y - press.origin.y
        guard didDrag || max(abs(dx), abs(dy)) >= 5 else { return }
        if !didDrag {
            didDrag = true
            verticalDrag = abs(dy) >= abs(dx)
        }
        updateSwipe(dx, dy, vertical: verticalDrag)
        if verticalDrag && startedOnHeader { showHideHint(dx: dx, up: dy, threshold: 24) }
    }

    override public func mouseUp(with event: NSEvent) {
        guard let press else { return }
        self.press = nil
        defer { startedOnHeader = false }
        let point = event.locationInWindow
        let dx = point.x - press.origin.x, dy = point.y - press.origin.y
        if didDrag || max(abs(dx), abs(dy)) >= 5 {
            let vertical = didDrag ? verticalDrag : abs(dy) >= abs(dx)
            if vertical && startedOnHeader { finishHeaderSwipe(dx: dx, up: dy, threshold: 24) }
            else { finishSwipe(dx, dy, vertical: vertical) }
            return
        }
        resetDragVisual(animated: false)
        let region = pointerRegion(at: convert(point, from: nil))
        guard region.isCardSurface else { return }
        let optionPressed = event.modifierFlags.contains(.option)
        if !optionPressed && messageCount > 1 && (!isExpanded || region.isInHeaderClickBand) {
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
        if phase.contains(.ended) || phase.contains(.cancelled) { resetScrollGesture() }
    }

    func trackSwipe(phase: NSEvent.Phase, dx: CGFloat, dy: CGFloat, event: NSEvent? = nil, inverted: Bool = false) {
        guard press == nil else { return }
        if phase.contains(.began) {
            resetScrollGesture()
            if let event {
                let region = pointerRegion(at: convert(event.locationInWindow, from: nil))
                scrollList = region.scrollList
                if !region.isCardSurface {
                    // Keep scrollbar input with AppKit, even if the gesture is horizontal.
                    guard scrollList != nil else { return }
                    scrollAxis = .vertical
                }
                startedOnHeader = region.isInsideHeader && onHideBannerStack != nil
            }
            scrollOffset = .zero
        }
        guard var offset = scrollOffset else { return }
        if phase.contains(.cancelled) {
            if scrollAxis == .vertical, let event { forwardToScrollList(event) }
            if scrollAxis == .horizontal { resetDragVisual(animated: true) }
            resetScrollGesture()
            return
        }

        if scrollAxis == nil {
            if dx != 0 || dy != 0 {
                scrollAxis = abs(dy) >= abs(dx) ? .vertical : .horizontal
                if scrollAxis == .vertical, let start = scrollStartEvent {
                    forwardToScrollList(start)
                }
                scrollStartEvent = nil
            } else if phase.contains(.began), scrollList != nil {
                // While the axis is unknown, retain the native scroll's zero-delta start.
                scrollStartEvent = event
            }
        }

        switch scrollAxis {
        case .vertical:
            if startedOnHeader {
                offset.x += dx
                offset.y += inverted ? -dy : dy
                scrollOffset = offset
                if phase.contains(.ended) {
                    finishHeaderSwipe(dx: offset.x, up: offset.y, threshold: 48)
                } else {
                    showHideHint(dx: offset.x, up: offset.y, threshold: 48)
                }
            } else if let event { forwardToScrollList(event) }
        case .horizontal:
            offset.x += dx
            offset.y += dy
            scrollOffset = offset
            if phase.contains(.ended) {
                finishSwipe(offset.x, offset.y, vertical: false)
            } else {
                updateSwipe(offset.x, offset.y, vertical: false)
            }
        case nil:
            break
        }
        if phase.contains(.ended) {
            scrollOffset = nil
            scrollStartEvent = nil
            startedOnHeader = false
            // Keep the chosen axis and list for any following momentum events.
        }
    }

    private func showHideHint(dx: CGFloat, up: CGFloat, threshold: CGFloat) {
        guard up >= 6, let header = expansionHeader else { clearHint(); return }
        let label = hideHint ?? NSTextField(labelWithString: "")
        if hideHint == nil {
            label.setAccessibilityElement(false)
            label.textColor = .white
            label.font = .systemFont(ofSize: 12, weight: .semibold)
            label.drawsBackground = true
            label.backgroundColor = .black
            addSubview(label)
            hideHint = label
        }
        label.stringValue = up >= max(threshold, 1.5 * abs(dx)) ? "놓으면 모두 가리기" : "위로 쓸어 모두 가리기"
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: floor(bounds.midX - label.frame.width / 2),
                                     y: convert(header.bounds, from: header).minY - label.frame.height - 3))
    }

    private func finishHeaderSwipe(dx: CGFloat, up: CGFloat, threshold: CGFloat) {
        cancelGestures()
        if up >= max(threshold, 1.5 * abs(dx)) { onHideBannerStack?() }
    }

    private func clearHint() {
        hideHint?.removeFromSuperview()
        hideHint = nil
    }

    private func cancelGestures() {
        press = nil
        resetScrollGesture()
        resetDragVisual(animated: false)
    }

    private func resetScrollGesture() {
        startedOnHeader = false
        clearHint()
        scrollAxis = nil
        scrollOffset = nil
        scrollStartEvent = nil
        scrollList = nil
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

    private func updateSwipe(_ dx: CGFloat, _ dy: CGFloat, vertical: Bool) {
        applyDragVisual(deltaX: !vertical && abs(dx) > abs(dy) ? dx : 0)
    }

    private func finishSwipe(_ dx: CGFloat, _ dy: CGFloat, vertical: Bool) {
        guard !vertical, abs(dx) > abs(dy), abs(dx) >= 64 else {
            resetDragVisual(animated: true)
            return
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
        onDismiss?()
    }

    private func applyDragVisual(deltaX: CGFloat) {
        let clamped = max(-140.0, min(140.0, deltaX))
        layer?.removeAnimation(forKey: "bannerSwipeSnap")
        alphaValue = max(0.45, 1.0 - abs(clamped) / 180.0)
        guard !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) else {
            layer?.setAffineTransform(.identity)
            return
        }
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
            let headerRect = convert(header.bounds, from: header)
            if headerRect.contains(point) { return .header }
            // Clicking also accepts the icon gutter and top padding; hiding by swipe does not.
            if point.y >= headerRect.minY { return .headerBand }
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
