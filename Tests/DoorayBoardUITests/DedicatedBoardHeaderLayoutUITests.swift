import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class DedicatedBoardHeaderLayoutUITests: XCTestCase {
    func testPackedHeaderKeepsActionsSeparateFromReadableStateAtMinimumWidth() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let settings = SettingsSnapshot(
            filterMode: .dmAndMentionOnly,
            hiddenChannelTitles: ["숨긴 대화방"],
            isPaused: true,
            privacyModeEnabled: true
        )
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: BoardWindowGeometry.minimumWidth, height: 540),
            settings: settings,
            motionInputProvider: {
                AccessibilityMotionInput(reduceTransparency: true, differentiateWithoutColor: true)
            },
            displaysProvider: { [] },
            nowProvider: { now }
        )
        defer { board.close() }
        let message = DoorayNotification(
            recId: 1, title: "테스트 대화방", subtitle: nil, body: "확인 요청",
            priority: .mention, deliveredDate: now, isTest: true, channelId: "1"
        )
        let active = ChannelCard(channelId: "1", title: message.title, messages: [message])
        let snoozed = ChannelCard(channelId: "2", title: "보류 대화방", messages: [])
        let dismissed = ChannelCard(channelId: "3", title: "닫은 대화방", messages: [])
        func label(in view: NSView, text: String) -> NSTextField? {
            for subview in view.subviews where !subview.isHidden {
                if let field = subview as? NSTextField, field.stringValue == text { return field }
                if let field = label(in: subview, text: text) { return field }
            }
            return nil
        }

        for (status, badge) in [
            (ServerConnectionStatus.signedOut, "로그인 필요"), (.reconnecting, "연결 끊김"), (.limited, "알림 설정 확인 불가"),
        ] {
            board.update(
                snapshot: BoardSnapshot(
                    cards: [active],
                    snoozedCards: [SnoozedCard(card: snoozed, wakeAt: now.addingTimeInterval(600))],
                    dismissedHistory: [dismissed],
                    connectionStatus: status
                ),
                settings: settings
            )
            board.contentView?.layoutSubtreeIfNeeded()
            let header = board.headerViewForTesting
            let controls = board.headerRightFrameForTesting
            XCTAssertTrue(header.bounds.contains(controls), badge)
            XCTAssertLessThan(board.headerLeftFrameForTesting.maxX, controls.minX, badge)
            XCTAssertEqual(header.pauseButtonForTesting.title, "재개", badge)
            XCTAssertEqual(header.filterCycleButtonForTesting.title, "필터", badge)

            for text in ["대화방 1개", badge, "@멘션 1건", "보류 1건", "DM·멘션", "내용 가림"] {
                let field = try XCTUnwrap(label(in: header, text: text), "\(badge): \(text)")
                let rect = header.convert(field.bounds, from: field)
                XCTAssertTrue(header.bounds.contains(rect), "\(badge): \(text)")
                XCTAssertFalse(controls.intersects(rect), "\(badge): \(text)")
                XCTAssertGreaterThanOrEqual(rect.width + 1, field.intrinsicContentSize.width, "\(badge): \(text)")
            }
        }
    }
}
