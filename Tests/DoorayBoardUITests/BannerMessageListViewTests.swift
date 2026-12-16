import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerMessageListViewTests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testNewRowsFollowBottomOnlyWithinTwoPoints() throws {
        let list = makeList()
        let messages = makeMessages(count: 20)
        update(list, messages)
        XCTAssertEqual(list.rowIDs, messages.map(\.id))
        XCTAssertEqual(offset(in: list), bottom(of: list), accuracy: 0.5)

        scroll(list, to: bottom(of: list) - 3)
        let readingOffset = offset(in: list)
        let newer = makeMessages(count: 2, startingAt: 20)
        update(list, messages + [newer[0]])
        XCTAssertEqual(offset(in: list), readingOffset, accuracy: 0.5)

        scroll(list, to: bottom(of: list) - 1)
        update(list, messages + newer)
        XCTAssertEqual(offset(in: list), bottom(of: list), accuracy: 0.5)
    }

    func testEditedAndRemovedRowsMaintainAnAnchor() throws {
        let list = makeList()
        var messages = makeMessages(count: 20)
        update(list, messages)
        let anchor = try row(at: 7, in: list)
        let successor = try row(at: 8, in: list)
        scroll(list, to: anchor.frame.minY + 5)

        messages[2].cleanBody = String(repeating: "This is a longer original message. ", count: 24)
        update(list, messages)
        XCTAssertTrue(try row(at: 7, in: list) === anchor)
        XCTAssertEqual(offset(in: list), anchor.frame.minY + 5, accuracy: 0.5)

        messages.remove(at: 7)
        update(list, messages)
        XCTAssertEqual(list.rowIDs, messages.map(\.id))
        XCTAssertTrue(try row(at: 7, in: list) === successor)
        XCTAssertEqual(offset(in: list), successor.frame.minY, accuracy: 0.5)

        let formerLast = try row(at: messages.count - 1, in: list)
        list.setFrameSize(NSSize(width: 300, height: 30))
        scroll(list, to: formerLast.frame.minY - 1)
        messages.removeLast(2)
        update(list, messages)
        XCTAssertEqual(offset(in: list), bottom(of: list), accuracy: 0.5)
    }

    func testLateSummaryKeepsVisibleMessageOffset() throws {
        let list = makeList()
        let messages = makeMessages(count: 20)
        update(list, messages)
        let anchor = try row(at: 8, in: list)
        scroll(list, to: anchor.frame.minY + 4)
        let builder = MentionAttributedTextBuilder(matcher: DefaultMentionRangeMatcher(), rule: SettingsSnapshot().mentionRule)
        list.update(messages: messages, width: 300, fontScale: 1, calendar: calendar, mentionBuilder: builder,
                    reduceMotion: true, summary: CardSummaryResult(text: String(repeating: "긴 요약 ", count: 12)))
        XCTAssertEqual(offset(in: list), anchor.frame.minY + 4, accuracy: 0.5)
    }

    func testResizePreservesBottomOrReadingPosition() throws {
        let list = makeList()
        update(list, makeMessages(count: 20))
        list.setFrameSize(NSSize(width: 300, height: 230))
        XCTAssertEqual(offset(in: list), bottom(of: list), accuracy: 0.5)
        list.setFrameSize(NSSize(width: 300, height: 90))
        XCTAssertEqual(offset(in: list), bottom(of: list), accuracy: 0.5)

        let anchor = try row(at: 6, in: list)
        scroll(list, to: anchor.frame.minY + 5)
        list.setFrameSize(NSSize(width: 300, height: 150))
        XCTAssertEqual(offset(in: list), anchor.frame.minY + 5, accuracy: 0.5)
    }

    func testRowsWrapSpeakOriginalAndReleaseMediaWhenCleared() throws {
        let list = makeList()
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAUAAAACgAQAAAABV2IgxAAAALklEQVR4nO3KoQEAAAwCIP9/Wl9YWIRMehRRFEVRFEVRFEVRFEVRFEVRFEVRFEXxIw58nuhpBhoosQAAAABJRU5ErkJggg=="))
        var messages = makeMessages(count: 3)
        messages[0].cleanBody = String(repeating: "Original text without clipping. ", count: 20)
        messages[1].cleanBody = "[사진]"
        messages[1].attachment = NotificationAttachment(title: "Synthetic attachment", text: "Full attachment text", titleLink: nil, colorHex: nil, previewData: png)
        messages[2].cleanBody = "[스티커]"
        messages[2].attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([0]))
        update(list, messages)

        let long = try row(at: 0, in: list)
        XCTAssertGreaterThan(long.frame.height, 120)
        XCTAssertTrue(long.accessibilityLabel()?.contains(messages[0].cleanBody) == true)
        XCTAssertTrue(long.accessibilityLabel()?.contains("Example Sender") == true)
        XCTAssertTrue(long.accessibilityLabel()?.contains(BoardFormatters.formatTime(messages[0].deliveredDate, calendar: calendar)) == true)
        let photo = try row(at: 1, in: list)
        XCTAssertTrue(photo.accessibilityLabel()?.contains("[사진]") == true)
        XCTAssertTrue(photo.accessibilityLabel()?.contains("Full attachment text") == true)
        let preview = try XCTUnwrap(photo.subviews.compactMap { $0 as? BannerMediaPreviewView }.first)
        XCTAssertEqual(preview.frame.height, 72, accuracy: 0.5)
        XCTAssertEqual(preview.frame.width, 2 * preview.frame.height, accuracy: 0.5)
        XCTAssertFalse(preview.animates)
        let sticker = try row(at: 2, in: list)
        XCTAssertTrue(sticker.subviews.compactMap { $0 as? NSTextField }.contains { !$0.isHidden && $0.stringValue == "[스티커]" })

        list.clear()
        XCTAssertEqual(list.rowIDs, [])
        XCTAssertEqual(list.contentHeight, 0)
        XCTAssertNil(preview.image)
        XCTAssertNil(photo.accessibilityLabel())
    }

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func makeList() -> BannerMessageListView {
        BannerMessageListView(frame: NSRect(x: 0, y: 0, width: 300, height: 130))
    }

    private func makeMessages(count: Int, startingAt start: Int = 0) -> [DoorayNotification] {
        (start..<(start + count)).map {
            DoorayNotification(
                recId: Int64($0 + 1), title: "Example", subtitle: nil, body: "Original message \($0)",
                sender: "Example Sender", deliveredDate: Date(timeIntervalSince1970: 1_800_000_000 + Double($0)), isTest: false
            )
        }
    }

    private func update(_ list: BannerMessageListView, _ messages: [DoorayNotification]) {
        list.update(messages: messages, width: 300, fontScale: 1, calendar: calendar, mentionBuilder: MentionAttributedTextBuilder(), reduceMotion: true)
        list.layoutSubtreeIfNeeded()
    }

    private func row(at index: Int, in list: BannerMessageListView) throws -> NSView {
        let rows = try XCTUnwrap(list.documentView).subviews.sorted { $0.frame.minY < $1.frame.minY }
        return try XCTUnwrap(rows.indices.contains(index) ? rows[index] : nil)
    }

    private func offset(in list: BannerMessageListView) -> CGFloat { list.contentView.bounds.minY }

    private func bottom(of list: BannerMessageListView) -> CGFloat {
        max(0, list.contentHeight - list.contentView.bounds.height)
    }

    private func scroll(_ list: BannerMessageListView, to y: CGFloat) {
        list.contentView.scroll(to: NSPoint(x: 0, y: y))
        list.reflectScrolledClipView(list.contentView)
    }
}
