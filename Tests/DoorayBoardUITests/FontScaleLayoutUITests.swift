import AppKit
import DoorayBoardCore
import DoorayBoardUI
import XCTest

@MainActor
final class FontScaleLayoutUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private static let percents = [FontScale.minPercent, FontScale.defaultPercent, FontScale.maxPercent]

    private func sampleCards(now: Date) -> [ChannelCard] {
        let identity = ThreadIdentity(channelId: "301", parentRoom: "질문방", topic: "배포 일정 관련 글타래 제목이 길게 이어지는 경우")
        let threadTitle = "\(identity.parentRoom) | \(identity.topic)"
        let thread = ChannelCard(
            channelId: "301",
            title: threadTitle,
            messages: [
                DoorayNotification(recId: 3, title: threadTitle, subtitle: nil, body: "김개발: 최신 답글", sender: "김개발", cleanBody: "최신 답글이 여러 줄로 길게 이어집니다. 확인 부탁드립니다. 오늘 오후까지 반영 예정입니다.", priority: .mention, deliveredDate: now, isTest: false, channelId: "301", thread: identity),
                DoorayNotification(recId: 2, title: threadTitle, subtitle: nil, body: "박리드: 이전 답글", sender: "박리드", cleanBody: "이전 답글", priority: .group, deliveredDate: now.addingTimeInterval(-60), isTest: false, channelId: "301", thread: identity),
            ],
            isPinned: true,
            summaryText: "배포 일정 확인 요청"
        )
        let attachment = NotificationAttachment(title: "빌드 결과 문서", text: "첫 줄 설명\n둘째 줄 설명", titleLink: "https://example.dooray.com/1", colorHex: "#ff9f0a")
        let dm = ChannelCard(
            channelId: "302",
            title: "이디자인",
            messages: [
                DoorayNotification(recId: 4, title: "이디자인", subtitle: nil, body: "이디자인: 시안 공유", sender: "이디자인", cleanBody: "시안 공유드립니다", priority: .dm, deliveredDate: now, isTest: false, channelId: "302", attachment: attachment),
            ]
        )
        let bot = ChannelCard(
            channelId: "303",
            title: "[CI] 빌드 알림",
            messages: [
                DoorayNotification(recId: 5, title: "[CI] 빌드 알림", subtitle: nil, body: "빌드 성공", cleanBody: "빌드 성공", priority: .bot, deliveredDate: now, isTest: false, channelId: "303"),
            ]
        )
        return [thread, dm, bot]
    }

    func testBoardCardsHeaderAndTickerLayOutWithoutClippingAcrossFontScaleRange() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let snapshot = BoardSnapshot(cards: sampleCards(now: now))
        for width in [BoardWindowGeometry.minimumWidth, 1280.0, 1920.0] {
            let board = DedicatedBoardPanel(
                frame: NSRect(x: -5000, y: -5000, width: width, height: 800),
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
                nowProvider: { now }
            )
            defer { board.close() }
            var previousSize: CGFloat = 0
            for percent in Self.percents {
                let settings = SettingsSnapshot(fontScalePercent: percent)
                board.update(snapshot: snapshot, settings: settings)
                board.contentView?.layoutSubtreeIfNeeded()

                XCTAssertEqual(board.cardViewsForTesting.count, 2)
                for card in board.cardViewsForTesting {
                    XCTAssertEqual(card.layoutIssuesForTesting, [], "card \(card.displayedTitleTextForTesting ?? "") at \(percent)% / \(Int(width))pt")
                }
                XCTAssertEqual(board.botTickerLayoutIssuesForTesting, [], "bot ticker at \(percent)% / \(Int(width))pt")
                XCTAssertLessThanOrEqual(board.headerLeftFrameForTesting.maxX, board.headerRightFrameForTesting.minX + 0.5, "header at \(percent)%")

                let fields = board.cardViewsForTesting.flatMap { collectSubviews(ofType: NSTextField.self, in: $0) }
                let latest = try XCTUnwrap(fields.first { $0.stringValue.contains("최신 답글") })
                let earlier = try XCTUnwrap(fields.first { $0.stringValue.contains("이전 답글") })
                let size = bodyFontSize(latest)
                XCTAssertGreaterThan(size, previousSize, "live scale change did not resize the reply at \(percent)% / \(width)pt")
                previousSize = size
                XCTAssertLessThanOrEqual(bodyFontSize(earlier), size, "older reply outgrows the latest at \(percent)%")
            }
        }
    }

    func testStandbyClockFitsSmallestBoardWindowAcrossFontScaleRange() {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        for percent in Self.percents {
            let settings = SettingsSnapshot(fontScalePercent: percent)
            let board = DedicatedBoardPanel(
                frame: NSRect(x: -5000, y: -5000, width: BoardWindowGeometry.minimumWidth, height: BoardWindowGeometry.minimumHeight),
                settings: settings,
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
                nowProvider: { now }
            )
            defer { board.close() }
            board.update(snapshot: BoardSnapshot(cards: [], dailyHandledCount: 4, lastHandledAt: now), settings: settings)
            let standby = board.standbyViewForTesting
            XCTAssertEqual(standby?.clockFontSizeForTesting, round(56 * CGFloat(percent) / 100))
            XCTAssertEqual(standby?.layoutIssuesForTesting, [], "standby at \(percent)%")
        }
    }

    private func bodyFontSize(_ field: NSTextField) -> CGFloat {
        let text = field.attributedStringValue
        var largest: CGFloat = 0
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            largest = max(largest, (value as? NSFont)?.pointSize ?? 0)
        }
        return largest
    }

    private func collectSubviews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        root.subviews.flatMap { sub -> [T] in
            ((sub as? T).map { [$0] } ?? []) + collectSubviews(ofType: type, in: sub)
        }
    }

    func testSettingsWindowFontScaleResetButtonRestoresDefault100Percent() {
        var selectedPercents: [Int] = []
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectFontScalePercent = { selectedPercents.append($0) }

        func makeState(percent: Int) -> QuickControlState {
            let display = DisplayDescriptor(
                displayId: 1,
                name: "Offscreen Display",
                frame: DisplayRect(x: 0, y: 0, width: 1280, height: 800),
                visibleFrame: DisplayRect(x: 0, y: 0, width: 1280, height: 775),
                isPrimary: true
            )
            return QuickControlState(
                settings: SettingsSnapshot(fontScalePercent: percent),
                watcherStatus: .watching(appId: 59, lastRecId: 10),
                displays: [display],
                resolvedDisplay: display,
                targetDisplayName: display.name,
                highPriorityItems: [],
                recentItems: [],
                dismissedHistory: [],
                snoozedCards: [],
                recentTitles: [],
                visibleCount: 0,
                hasPinnedCards: false,
                hasUnpinnedCards: false,
                isSummarizerAvailable: true,
                updateStatus: .idle,
                loginItemState: nil,
                appVersion: "1.13.1",
                now: Date(timeIntervalSince1970: 1_800_000_000),
                calendar: Calendar(identifier: .gregorian)
            )
        }

        let controller = SettingsWindowController(state: makeState(percent: 100), callbacks: callbacks)
        defer { controller.close() }

        let resetBtn = controller.fontScaleResetButtonForTesting
        XCTAssertEqual(resetBtn.title, "100%")
        XCTAssertFalse(resetBtn.isEnabled)

        controller.refresh(state: makeState(percent: 135))
        XCTAssertTrue(resetBtn.isEnabled)
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "135%")

        resetBtn.sendAction(resetBtn.action, to: resetBtn.target)
        XCTAssertEqual(selectedPercents, [100])
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "100%")
        XCTAssertFalse(resetBtn.isEnabled)
    }
}
