import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class SettingsNavigationUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testCategoryShortcutKeepsSizeAndRoomSearch() throws {
        let controller = makeController()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let initialSize = window.frame.size

        XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("3", in: window)))
        XCTAssertEqual(window.toolbar?.selectedItemIdentifier?.rawValue, "rooms")
        XCTAssertEqual(controller.tabViewForTesting.selectedTabViewItem?.identifier as? String, "rooms")
        controller.setRoomsSearchQueryForTesting("주간")

        XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("1", in: window)))
        XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("3", in: window)))
        XCTAssertEqual(window.frame.size, initialSize)
        XCTAssertEqual(controller.hiddenRoomRowTitlesForTesting, ["주간 회의"])
    }

    func testSectionJumpRevealsQuietHoursWhileKeepingNavigationVisible() throws {
        let controller = makeController()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: window.contentRect(forFrameRect: window.frame).width, height: 340))
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()

        let quietHoursLink = try XCTUnwrap(descendants(of: NSButton.self, in: content).first { $0.title == "방해 금지" })
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        let scroller = try XCTUnwrap(descendants(of: NSScrollView.self, in: page).first)
        let doc = try XCTUnwrap(scroller.documentView)
        let heading = try XCTUnwrap(descendants(of: NSTextField.self, in: doc).first { $0.stringValue == "자동 정리 및 방해 금지" })
        let headingFrame = doc.convert(heading.bounds, from: heading)
        XCTAssertFalse(scroller.documentVisibleRect.contains(headingFrame))

        quietHoursLink.performClick(nil)

        XCTAssertTrue(scroller.documentVisibleRect.contains(headingFrame))
        XCTAssertFalse(quietHoursLink.isDescendant(of: scroller))
    }

    private func commandKey(_ key: String, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
        ))
    }

    private func descendants<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? descendants(of: type, in: child)
        }
    }

    private func makeController() -> SettingsWindowController {
        SettingsWindowController(
            state: QuickControlState(
                settings: SettingsSnapshot(hiddenChannelTitles: ["주간 회의", "일일 회의"]),
                watcherStatus: .initializing,
                displays: [], resolvedDisplay: nil, targetDisplayName: "테스트 모니터",
                highPriorityItems: [], recentItems: [], dismissedHistory: [], snoozedCards: [],
                recentTitles: [], visibleCount: 0, hasPinnedCards: false, hasUnpinnedCards: false,
                isSummarizerAvailable: false, updateStatus: .idle, loginItemState: nil,
                appVersion: "1.0.0", now: Date(timeIntervalSince1970: 1_800_000_000),
                calendar: Calendar(identifier: .gregorian)
            ),
            callbacks: SettingsWindowCallbacks()
        )
    }
}
