import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerCardInputTests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testFirstClickExpandsThenListOpensAndHeaderCollapses() throws {
        let (window, card) = makeCard()
        defer { window.close() }
        let header = NSView(frame: NSRect(x: 20, y: 140, width: 320, height: 25))
        card.addSubview(header)
        card.expansionHeader = header
        let list = BannerMessageListView(frame: NSRect(x: 20, y: 30, width: 320, height: 100))
        card.addSubview(list)
        card.messageList = list
        var opened: [Bool] = []
        var toggled = 0
        var dismissed = 0
        card.onActivate = { opened.append($0) }
        card.onDismiss = { dismissed += 1 }
        let body = NSPoint(x: 180, y: 75)
        let aboveHeader = NSPoint(x: 180, y: 175)

        try click(body, in: card)
        card.messageCount = 2
        card.onToggleExpansion = { [weak card] in
            guard let card else { return }
            card.isExpanded.toggle()
            toggled += 1
        }
        try click(body, in: card)
        XCTAssertTrue(card.isExpanded)
        XCTAssertEqual(opened, [false])
        // The icon gutter, gap below the header and footer padding belong to the expanded body.
        for point in [NSPoint(x: 10, y: 75), NSPoint(x: 180, y: 135), NSPoint(x: 50, y: 10)] {
            let previous = opened.count
            try click(point, in: card)
            XCTAssertEqual(opened.count, previous + 1, "Expected room activation at \(point)")
            XCTAssertTrue(card.isExpanded)
        }
        try click(body, in: card)
        XCTAssertTrue(card.isExpanded)
        try click(aboveHeader, in: card)
        XCTAssertFalse(card.isExpanded)
        try click(aboveHeader, in: card)
        XCTAssertTrue(card.isExpanded)
        try click(body, in: card, flags: .option)
        XCTAssertEqual(opened, [false, false, false, false, false, true])
        XCTAssertEqual(toggled, 3)
        XCTAssertEqual(dismissed, 0)
    }

    func testPrivateGroupNeedsAnExplicitOpenAndRejectsSyntheticVoiceOverClick() throws {
        let (window, card) = makeCard()
        defer { window.close() }
        var opened: [Bool] = []
        var toggled = 0
        card.messageCount = 2
        card.onActivate = { opened.append($0) }
        let body = NSPoint(x: 180, y: 75)
        try click(body, in: card)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertFalse(card.accessibilityCustomActions()?.contains { $0.name.hasSuffix("펼치기") } ?? false)
        try click(body, in: card, flags: .option)
        XCTAssertEqual(opened, [true])

        card.onToggleExpansion = { [weak card] in
            card?.isExpanded.toggle()
            toggled += 1
        }
        card.pointerSource = { _ in "com.apple.VoiceOver" }
        try click(body, in: card)
        XCTAssertEqual(toggled, 0)
        let expand = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "메시지 2건 펼치기" })
        XCTAssertTrue(expand.handler?() == true)
        XCTAssertTrue(card.isExpanded)
        let collapse = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "메시지 접기" })
        XCTAssertTrue(collapse.handler?() == true)
        XCTAssertFalse(card.isExpanded)
        card.onToggleExpansion = nil
        XCTAssertFalse(expand.handler?() ?? true)
        XCTAssertEqual(toggled, 2)
        let open = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "대화방 열기" })
        XCTAssertTrue(open.handler?() == true)
        XCTAssertEqual(opened, [true, false])
    }

    func testExpandedListKeepsMouseDragsOnCardWithoutInterceptingControls() throws {
        let (window, card) = makeCard()
        defer { window.close() }
        let list = BannerMessageListView(frame: NSRect(x: 20, y: 30, width: 320, height: 100))
        card.addSubview(list)
        card.messageList = list
        card.isExpanded = true
        card.messageCount = 2
        var dismissed = 0
        var opens = 0
        card.onActivate = { _ in opens += 1 }
        card.onDismiss = { dismissed += 1 }
        card.onToggleExpansion = { XCTFail("Dragging messages must not toggle expansion") }
        let footerButton = NSButton(frame: NSRect(x: 160, y: 0, width: 120, height: 26))
        card.addSubview(footerButton)
        card.actionButtons = [footerButton]
        XCTAssertTrue(card.hitTest(NSPoint(x: 170, y: 12)) === footerButton)

        let start = NSPoint(x: 170, y: 65)
        XCTAssertTrue(card.hitTest(start) === card)
        try card.mouseDown(with: mouse(.leftMouseDown, at: start, in: card))
        try card.mouseDragged(with: mouse(.leftMouseDragged, at: NSPoint(x: 169, y: 79), in: card))
        try card.mouseUp(with: mouse(.leftMouseUp, at: NSPoint(x: 80, y: 79), in: card))
        XCTAssertEqual(dismissed, 0)
        try card.mouseDown(with: mouse(.leftMouseDown, at: start, in: card))
        try card.mouseDragged(with: mouse(.leftMouseDragged, at: NSPoint(x: 106, y: 65), in: card))
        try card.mouseUp(with: mouse(.leftMouseUp, at: NSPoint(x: 106, y: 65), in: card))
        XCTAssertEqual(dismissed, 1)
        XCTAssertEqual(opens, 0)
    }

    func testPhaseLocksVerticalScrollBeforeLaterHorizontalDelta() {
        let card = BannerCardView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
        card.isExpanded = true
        var dismissed = 0
        card.onDismiss = { dismissed += 1 }
        card.trackSwipe(phase: .began, dx: 0, dy: 1)
        card.trackSwipe(phase: .changed, dx: 90, dy: 0)
        card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        XCTAssertEqual(dismissed, 0)
        card.trackSwipe(phase: .began, dx: 0, dy: 0)
        card.trackSwipe(phase: .changed, dx: -64, dy: 1)
        card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        XCTAssertEqual(dismissed, 1)
    }

    func testHideFollowsPointerAndTrackpadWithoutLeavingAnOffset() throws {
        let (window, card) = makeCard()
        defer { window.close() }
        card.wantsLayer = true
        card.motionInputProvider = { AccessibilityMotionInput(reduceMotion: false) }
        var hidden = 0
        card.onHideBannerStack = { hidden += 1 }
        let layer = try XCTUnwrap(card.layer)
        let start = NSPoint(x: 140, y: 75)
        try card.mouseDown(with: mouse(.leftMouseDown, at: start, in: card))
        try card.mouseDragged(with: mouse(.leftMouseDragged, at: NSPoint(x: 142, y: 87), in: card))
        let lift = layer.affineTransform().ty
        XCTAssertGreaterThan(lift, 0)
        XCTAssertEqual(layer.affineTransform().tx, 0)
        try card.mouseDragged(with: mouse(.leftMouseDragged, at: NSPoint(x: 142, y: 105), in: card))
        XCTAssertGreaterThan(layer.affineTransform().ty, lift)
        try card.mouseUp(with: mouse(.leftMouseUp, at: start, in: card))
        XCTAssertTrue(layer.affineTransform().isIdentity)
        for inverted in [false, true] {
            let sign: CGFloat = inverted ? -1 : 1
            card.trackSwipe(phase: .began, dx: 0, dy: 50 * sign, inverted: inverted)
            XCTAssertGreaterThan(layer.affineTransform().ty, 0)
            card.trackSwipe(phase: .cancelled, dx: 0, dy: 0)
            XCTAssertTrue(layer.affineTransform().isIdentity)
            card.trackSwipe(phase: .began, dx: 0, dy: 500 * sign, inverted: inverted)
            XCTAssertLessThan(layer.affineTransform().ty, card.bounds.height / 2)
            card.trackSwipe(phase: .changed, dx: 0, dy: -510 * sign, inverted: inverted)
            XCTAssertTrue(layer.affineTransform().isIdentity)
            card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        }
        XCTAssertEqual(hidden, 0)
        card.trackSwipe(phase: .began, dx: 0, dy: 50)
        card.trackSwipe(phase: .began, dx: 0, dy: 0)
        XCTAssertTrue(layer.affineTransform().isIdentity)
        card.motionInputProvider = { AccessibilityMotionInput(reduceMotion: true) }
        card.trackSwipe(phase: .changed, dx: 0, dy: 48)
        XCTAssertTrue(layer.affineTransform().isIdentity)
        card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        XCTAssertEqual(hidden, 1)
    }

    func testUpwardDragBoundariesAndReversal() throws {
        let (window, card) = makeCard()
        defer { window.close() }
        let header = NSView(frame: NSRect(x: 20, y: 140, width: 320, height: 25))
        card.addSubview(header)
        card.expansionHeader = header
        var hidden = 0, dismissed = 0
        card.onHideBannerStack = { hidden += 1 }
        card.onDismiss = { dismissed += 1 }
        card.onActivate = { _ in XCTFail("drag opened room") }
        let start = NSPoint(x: 140, y: 150)
        func drag(_ dx: CGFloat, _ dy: CGFloat, from p: NSPoint, reverse: Bool = false) throws {
            let end = NSPoint(x: p.x + dx, y: p.y + dy)
            try card.mouseDown(with: mouse(.leftMouseDown, at: p, in: card))
            try card.mouseDragged(with: mouse(.leftMouseDragged, at: end, in: card))
            if p == start && dx == 0 && dy >= 6 {
                XCTAssertEqual(card.gestureHintText, dy >= 24 ? "놓으면 모두 가리기" : "위로 쓸어 모두 가리기")
            }
            try card.mouseUp(with: mouse(.leftMouseUp, at: reverse ? p : end, in: card))
            XCTAssertNil(card.gestureHintText)
        }
        try drag(0, 6, from: start)
        try drag(0, 23, from: start)
        try drag(0, -50, from: start)
        try drag(20, 24, from: start)
        try drag(0, 30, from: start, reverse: true)
        XCTAssertEqual(hidden, 0)
        // The body, the band above the header and the header itself all take the same gesture.
        for point in [NSPoint(x: 140, y: 70), NSPoint(x: 140, y: 170), start] {
            let before = hidden
            try drag(0, 23, from: point)
            XCTAssertEqual(hidden, before, "\(point)")
            try drag(0, 24, from: point)
            XCTAssertEqual(hidden, before + 1, "\(point)")
        }
        for sign: CGFloat in [-1, 1] {
            try drag(sign * 63, 0, from: start)
            try drag(sign * 64, 0, from: start)
        }
        XCTAssertEqual(hidden, 3)
        XCTAssertEqual(dismissed, 2)
    }

    func testTrackpadLocksDirectionAndClearsHint() throws {
        let (window, card) = makeCard()
        defer { window.close() }
        let header = NSView(frame: NSRect(x: 20, y: 140, width: 320, height: 25))
        card.addSubview(header)
        card.expansionHeader = header
        var hidden = 0, dismissed = 0
        card.onHideBannerStack = { hidden += 1 }
        card.onDismiss = { dismissed += 1 }
        let start = try mouse(.leftMouseDown, at: NSPoint(x: 140, y: 150), in: card)
        let body = try mouse(.leftMouseDown, at: NSPoint(x: 140, y: 90), in: card)
        for inverted in [false, true] {
            let sign: CGFloat = inverted ? -1 : 1
            func swipe(_ dy: CGFloat, dx: CGFloat = 0, end: NSEvent.Phase = .ended, back: CGFloat = 0) {
                card.trackSwipe(phase: .began, dx: 0, dy: 0, event: start, inverted: inverted)
                card.trackSwipe(phase: .changed, dx: dx, dy: dy * sign, inverted: inverted)
                card.trackSwipe(phase: end, dx: 0, dy: back * sign, inverted: inverted)
                XCTAssertNil(card.gestureHintText)
            }
            let before = hidden
            swipe(47); swipe(-60); swipe(48, dx: 40); swipe(60, end: .cancelled); swipe(60, back: -20)
            XCTAssertEqual(hidden, before)
            swipe(48)
            XCTAssertEqual(hidden, before + 1)
        }
        card.trackSwipe(phase: .began, dx: 0, dy: 6, event: start)
        card.handleMomentum(.changed, event: start)
        card.handleMomentum(.ended, event: start)
        XCTAssertNil(card.gestureHintText)
        card.trackSwipe(phase: .ended, dx: 0, dy: 60, event: start)
        XCTAssertEqual(hidden, 2)
        card.trackSwipe(phase: .began, dx: 0, dy: 10, event: body)
        XCTAssertEqual(card.gestureHintText, "위로 쓸어 모두 가리기")
        card.trackSwipe(phase: .ended, dx: 0, dy: 38, event: start)
        XCTAssertEqual(hidden, 3)
        card.trackSwipe(phase: .began, dx: 0, dy: 50, event: start)
        XCTAssertEqual(card.gestureHintText, "놓으면 모두 가리기")
        card.isExpanded = true
        XCTAssertNil(card.gestureHintText)
        card.trackSwipe(phase: .ended, dx: 0, dy: 60, event: start)
        for dx: CGFloat in [-64, -63, 63, 64] {
            card.trackSwipe(phase: .began, dx: dx, dy: 0, event: start)
            card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        }
        XCTAssertEqual(hidden, 3)
        XCTAssertEqual(dismissed, 2)
    }

    private func makeCard() -> (NSWindow, BannerCardView) {
        let bounds = NSRect(x: 0, y: 0, width: 360, height: 180)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let card = BannerCardView(frame: bounds)
        card.motionInputProvider = { AccessibilityMotionInput(reduceMotion: true) }
        card.pointerSource = { _ in nil }
        window.contentView = card
        return (window, card)
    }

    private func click(_ point: NSPoint, in card: BannerCardView, flags: NSEvent.ModifierFlags = []) throws {
        try card.mouseDown(with: mouse(.leftMouseDown, at: point, in: card, flags: flags))
        try card.mouseUp(with: mouse(.leftMouseUp, at: point, in: card, flags: flags))
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in card: BannerCardView,
                       flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: card.convert(point, to: nil), modifierFlags: flags,
            timestamp: 0, windowNumber: try XCTUnwrap(card.window).windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }
}
