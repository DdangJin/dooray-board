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
        try click(NSPoint(x: 50, y: 10), in: card)
        XCTAssertEqual(opened, [false])
        try click(body, in: card)
        XCTAssertTrue(card.isExpanded)
        try click(aboveHeader, in: card)
        XCTAssertFalse(card.isExpanded)
        try click(aboveHeader, in: card)
        XCTAssertTrue(card.isExpanded)
        try click(body, in: card, flags: .option)
        XCTAssertEqual(opened, [false, false, true])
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
