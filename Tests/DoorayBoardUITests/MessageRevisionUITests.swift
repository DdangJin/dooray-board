import AppKit
@testable import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

/// The words "수정되었음" and "삭제되었음" must reach every surface, together with the delivered text.
@MainActor
final class MessageRevisionUITests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_173_200)
    private let edited = MessageRevision(editedText: "회의는 4시입니다")
    private let cardID = UUID()
    private let deleted = MessageRevision(isDeleted: true)

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func message(_ revision: MessageRevision?, id: Int64 = 1, body: String = "회의는 3시입니다",
                         priority: PriorityTier = .group) -> DoorayNotification {
        var item = DoorayNotification(
            id: UUID(uuidString: "00000000-0000-0000-0000-00000000000\(id)")!, title: "개발팀", subtitle: nil,
            body: body, sender: "김철수", priority: priority, deliveredDate: now.addingTimeInterval(Double(id)),
            isTest: false, channelId: "101", channelSeq: id
        )
        item.revision = revision
        return item
    }

    private func fields(in root: NSView) -> [NSTextField] {
        root.subviews.flatMap { child in ((child as? NSTextField).map { [$0] } ?? []) + fields(in: child) }
            .filter { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func struckText(in text: NSAttributedString) -> String {
        var result = ""
        text.enumerateAttribute(.strikethroughStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if let style = value as? Int, style != 0 { result += (text.string as NSString).substring(with: range) }
        }
        return result
    }

    private func boardCard(_ messages: [DoorayNotification], privacy: Bool = false, dense: Bool = false) -> BoardCardView {
        let now = now
        return BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 260),
            card: ChannelCard(id: cardID, channelId: "101", title: "개발팀", messages: messages),
            isHighlighted: false, scale: dense ? .compact : .large, isDense: dense, privacyModeEnabled: privacy,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true, reduceTransparency: true) },
            nowProvider: { now }, onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
    }

    func testBoardCardShowsBothTextsAndUpdatesInPlace() throws {
        let view = boardCard([message(nil)])
        XCTAssertTrue(fields(in: view).contains { $0.stringValue == "김철수  회의는 3시입니다" })
        func configure(_ revision: MessageRevision) {
            let card = ChannelCard(id: cardID, channelId: "101", title: "개발팀", messages: [message(revision)])
            view.configure(
                frame: view.frame, card: card, isHighlighted: false, scale: .large, isDense: false, isExpanded: false,
                fontMultiplier: 1, useDeepLinkOnCardClick: true, privacyModeEnabled: false,
                mentionMatcher: DefaultMentionRangeMatcher(), mentionRule: MentionRule()
            )
        }
        configure(edited)
        let editedLabel = try XCTUnwrap(fields(in: view).first { $0.stringValue.contains("수정되었음") })
        XCTAssertEqual(editedLabel.stringValue, "김철수  수정 전  회의는 3시입니다\n수정되었음  회의는 4시입니다")
        XCTAssertEqual(struckText(in: editedLabel.attributedStringValue), "회의는 3시입니다")
        XCTAssertTrue((view.accessibilityLabel() ?? "").contains("수정되었음 · 회의는 4시입니다 (수정 전: 회의는 3시입니다)"))

        configure(deleted)
        let deletedLabel = try XCTUnwrap(fields(in: view).first { $0.stringValue.contains("삭제되었음") })
        XCTAssertEqual(deletedLabel.stringValue, "김철수  삭제되었음  회의는 3시입니다")
        XCTAssertEqual(struckText(in: deletedLabel.attributedStringValue), "회의는 3시입니다")
    }

    func testForwardedOriginReachesEverySurface() throws {
        func forwarded(_ id: Int64 = 1, body: String = "점검 부탁드립니다") -> DoorayNotification {
            var item = message(nil, id: id, body: body)
            item.forwardedFrom = "장애 알림 · Incoming 작성"
            return item
        }
        let heading = "FW: 장애 알림 · Incoming 작성"
        let view = boardCard([forwarded()])
        XCTAssertTrue(fields(in: view).contains { $0.stringValue == "김철수  \(heading)\n점검 부탁드립니다" })
        XCTAssertTrue((view.accessibilityLabel() ?? "").contains("FW: 점검 부탁드립니다 (장애 알림 · Incoming 작성)"))
        for text in fields(in: boardCard([forwarded()], privacy: true)).map(\.stringValue) {
            XCTAssertFalse(text.contains("Incoming"), text)
        }
        // A picture stands in for its file name, not for where it came from.
        XCTAssertTrue(fields(in: boardCard([forwarded(body: "")])).contains { $0.stringValue == "김철수  \(heading)" })

        let panel = BannerPanel(notification: message(nil))
        defer { panel.close() }
        let height = panel.cardSize.height
        panel.update(with: forwarded())
        XCTAssertEqual(panel.bodyTextForTesting, "김철수: \(heading)\n점검 부탁드립니다")
        XCTAssertGreaterThan(panel.cardSize.height, height)
        // One line keeps the message ahead of the origin, which may be cut off.
        panel.coalesce(forwarded(2))
        XCTAssertEqual(panel.bodyTextForTesting, "김철수: FW: 점검 부탁드립니다  (장애 알림 · Incoming 작성)")
        XCTAssertTrue(fields(in: try XCTUnwrap(panel.contentView)).contains {
            $0.stringValue == "김철수: FW: 점검 부탁드립니다 (장애 알림 · Incoming 작성)"
        })
        XCTAssertEqual(MessageCopy.text(for: forwarded(), conversationTitle: "개발팀"),
                       "[개발팀] 김철수: \(heading)\n점검 부탁드립니다")
    }

    func testPrivacyMaskingHidesRevisions() {
        let view = boardCard([message(edited)], privacy: true)
        let panel = BannerPanel(notification: message(edited), settings: SettingsSnapshot(privacyModeEnabled: true))
        defer { panel.close() }
        for text in fields(in: view).map(\.stringValue) + [(view.accessibilityLabel() ?? ""), panel.bodyTextForTesting ?? ""] {
            XCTAssertFalse(text.contains("3시") || text.contains("4시"), text)
        }
    }

    func testBannerShowsRevisionWhileSingleGroupedAndExpanded() throws {
        let panel = BannerPanel(notification: message(nil))
        defer { panel.close() }
        let height = panel.cardSize.height
        panel.update(with: message(edited))
        XCTAssertEqual(panel.bodyTextForTesting, "김철수: 수정 전  회의는 3시입니다\n수정되었음  회의는 4시입니다")
        XCTAssertGreaterThan(panel.cardSize.height, height)
        XCTAssertTrue(try XCTUnwrap(panel.accessibilitySummaryForTesting).contains("수정되었음"))

        // A grouped banner has one line for its latest message.
        panel.coalesce(message(deleted, id: 2, body: "지운 말"))
        XCTAssertEqual(panel.bodyTextForTesting, "김철수: 삭제되었음  지운 말")
        XCTAssertTrue(fields(in: try XCTUnwrap(panel.contentView)).contains {
            $0.stringValue == "김철수: 수정되었음 · 회의는 4시입니다 (수정 전: 회의는 3시입니다)"
        })
        panel.update(with: { var item = message(edited, id: 2, body: "지운 말"); item.revision?.isDeleted = true; return item }())
        XCTAssertEqual(panel.bodyTextForTesting, "김철수: 삭제되었음  회의는 4시입니다  (수정 전  지운 말)")
    }

    func testExpandedListShowsWholeOriginal() throws {
        let long = String(repeating: "긴 원문 ", count: 40) + "\n둘째 줄"
        let list = BannerMessageListView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3_600)!
        list.update(messages: [message(edited, body: long)], width: 300, fontScale: 1, calendar: calendar,
                    mentionBuilder: MentionAttributedTextBuilder(), reduceMotion: true, summary: nil)
        let body = try XCTUnwrap(fields(in: list).first { $0.stringValue.contains("수정되었음") })
        XCTAssertEqual(body.stringValue, "수정 전  \(long)\n수정되었음  회의는 4시입니다")
        XCTAssertEqual(struckText(in: body.attributedStringValue), long)
        XCTAssertGreaterThan(body.frame.height, 80)
    }

    func testCopyMenusAndTickerNameTheChange() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 9 * 3_600)!
        XCTAssertEqual(MessageCopy.text(for: message(edited), conversationTitle: "개발팀"),
                       "[개발팀] 김철수: 수정되었음 · 회의는 4시입니다 (수정 전: 회의는 3시입니다)")
        XCTAssertTrue(MessageCopy.conversation([message(deleted)], title: "개발팀", calendar: calendar)
            .hasSuffix("김철수: 삭제되었음 · 회의는 3시입니다"))
        XCTAssertTrue(DefaultBannerPresenter.accessibilitySummary(for: message(deleted)).contains("삭제되었음 · 회의는 3시입니다"))
        let ticker = BotTickerBarView(
            frame: NSRect(x: 0, y: 0, width: 600, height: 32),
            botCards: [ChannelCard(channelId: "101", title: "배포 봇", messages: [message(deleted, priority: .bot)])],
            onActivate: { _ in }, onDismissAll: {}
        )
        XCTAssertTrue(fields(in: ticker).contains { $0.stringValue == "[배포 봇] 삭제되었음 · 회의는 3시입니다" })
    }
}
