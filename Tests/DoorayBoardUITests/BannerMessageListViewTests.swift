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

    func testTimesAndSummaryLabelsAreNotCutOffAtAnyFontScale() {
        for scale in stride(from: 0.7, through: 1.6, by: 0.1) {
            let list = makeList()
            let builder = MentionAttributedTextBuilder(matcher: DefaultMentionRangeMatcher(), rule: SettingsSnapshot().mentionRule)
            list.update(messages: makeMessages(count: 3), width: 300, fontScale: scale, calendar: calendar, mentionBuilder: builder,
                        reduceMotion: true, summary: CardSummaryResult(text: "회의 시간이 바뀌었습니다.", actionTag: "일정 변경"))
            guard let document = list.documentView else { return XCTFail("missing document") }
            document.layoutSubtreeIfNeeded()
            for view in document.subviews { view.layoutSubtreeIfNeeded(); view.subviews.forEach { $0.layoutSubtreeIfNeeded() } }
            XCTAssertEqual(LayoutAudit.clippedViews(in: document, container: document), [], "scale \(scale)")
        }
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

    func testSameMinuteDMsKeepSixDistinctSingleLineRowsAndFiveDividers() throws {
        let list = makeList()
        var messages = makeMessages(count: 6)
        for index in messages.indices {
            messages[index].sender = nil
        }
        update(list, messages)
        let time = BoardFormatters.formatTime(messages[0].deliveredDate, calendar: calendar)
        var previous: NSView?
        for index in messages.indices {
            let message = messages[index]
            let row = try row(at: index, in: list)
            let timestamp = try visibleLabel(time, in: row)
            let body = try visibleLabel(message.body, in: row)
            XCTAssertEqual(row.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.count, 2)
            XCTAssertEqual(timestamp.frame.minY, body.frame.minY, accuracy: 0.5)
            XCTAssertEqual(body.frame.minX - timestamp.frame.maxX, 8, accuracy: 0.5)
            XCTAssertEqual(row.bounds.maxX - body.frame.maxX, 14, accuracy: 0.5)
            XCTAssertEqual(body.frame.minY, 6, accuracy: 0.5)
            XCTAssertLessThan(body.frame.height, 24)
            XCTAssertEqual(row.accessibilityLabel(), "\(time), \(message.body)")
            let dividers = visibleDividers(in: row)
            XCTAssertEqual(dividers.count, index == messages.count - 1 ? 0 : 1)
            XCTAssertEqual(row.bounds.maxY - max(timestamp.frame.maxY, body.frame.maxY), 6 + CGFloat(dividers.count), accuracy: 0.5)
            if let divider = dividers.first {
                XCTAssertEqual(divider.frame.maxY, row.bounds.maxY, accuracy: 0.5)
                XCTAssertFalse(divider.isAccessibilityElement())
            }
            if let previous {
                XCTAssertEqual(previous.frame.maxY, row.frame.minY, accuracy: 0.5)
            }
            previous = row
        }

        let first = try row(at: 0, in: list)
        let divider = try XCTUnwrap(visibleDividers(in: first).first)
        let normalOpacity = divider.alphaValue
        update(list, messages, highContrast: true)
        XCTAssertGreaterThan(try XCTUnwrap(visibleDividers(in: first).first).alphaValue, normalOpacity)

        let oldLast = try row(at: 5, in: list)
        update(list, messages + makeMessages(count: 1, startingAt: 6))
        XCTAssertEqual(visibleDividers(in: oldLast).count, 1)
        update(list, messages)
        XCTAssertTrue(try row(at: 5, in: list) === oldLast)
        XCTAssertTrue(visibleDividers(in: oldLast).isEmpty)
    }

    func testEmptyDisplayBodyDoesNotExposeRawPayloadInRowOrVoiceOver() throws {
        let list = makeList()
        var messages = makeMessages(count: 1)
        messages[0].cleanBody = ""
        messages[0].attachment = NotificationAttachment(title: "Report", text: nil, titleLink: nil, colorHex: nil)
        update(list, messages)
        let item = try row(at: 0, in: list)
        XCTAssertTrue(item.accessibilityLabel()?.contains("Report") == true)
        XCTAssertFalse(item.accessibilityLabel()?.contains(messages[0].body) == true)
        XCTAssertFalse(item.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == messages[0].body })
    }

    func testRowsWrapSpeakOriginalAndReleaseMediaWhenCleared() throws {
        let list = makeList()
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAUAAAACgAQAAAABV2IgxAAAALklEQVR4nO3KoQEAAAwCIP9/Wl9YWIRMehRRFEVRFEVRFEVRFEVRFEVRFEVRFEXxIw58nuhpBhoosQAAAABJRU5ErkJggg=="))
        var messages = makeMessages(count: 3)
        messages[0].cleanBody = String(repeating: "Original text without clipping. ", count: 20)
        messages[1].cleanBody = "[사진]"
        messages[1].mediaKind = .photo
        messages[1].attachment = NotificationAttachment(title: "Synthetic attachment", text: "Full attachment text", titleLink: nil, colorHex: nil, previewData: png)
        messages[2].cleanBody = "[스티커]"
        messages[2].mediaKind = .sticker
        messages[2].attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([0]))
        update(list, messages, width: 190, fontScale: 1.6)

        let long = try row(at: 0, in: list)
        let sender = "Example Sender"
        let time = BoardFormatters.formatTime(messages[0].deliveredDate, calendar: calendar)
        let timestamp = try visibleLabel(time, in: long)
        let senderLabel = try visibleLabel(sender, in: long)
        let longBody = try visibleLabel(messages[0].cleanBody, in: long)
        XCTAssertGreaterThan(longBody.frame.height, senderLabel.frame.height)
        XCTAssertEqual(senderLabel.frame.minY, timestamp.frame.minY, accuracy: 0.5)
        XCTAssertEqual(senderLabel.frame.minX - timestamp.frame.maxX, 8, accuracy: 0.5)
        XCTAssertEqual(longBody.frame.minX, senderLabel.frame.minX, accuracy: 0.5)
        XCTAssertEqual(longBody.frame.minY - senderLabel.frame.maxY, 3, accuracy: 0.5)
        XCTAssertEqual(long.accessibilityLabel(), "\(sender), \(time), \(messages[0].cleanBody)")

        let photo = try row(at: 1, in: list)
        XCTAssertEqual(long.frame.maxY, photo.frame.minY, accuracy: 0.5)
        XCTAssertEqual(photo.accessibilityLabel(), "\(sender), \(time), [사진], Synthetic attachment, Full attachment text")
        let photoBody = try visibleLabel("[사진]", in: photo)
        let title = try visibleLabel("Synthetic attachment", in: photo)
        let text = try visibleLabel("Full attachment text", in: photo)
        let preview = try XCTUnwrap(photo.subviews.compactMap { $0 as? BannerMediaPreviewView }.first)
        XCTAssertLessThan(preview.frame.height, 72)
        XCTAssertEqual(preview.frame.width, 2 * preview.frame.height, accuracy: 0.5)
        XCTAssertFalse(preview.animates)
        for (upper, lower) in zip([photoBody.frame, preview.frame, title.frame], [preview.frame, title.frame, text.frame]) {
            XCTAssertEqual(lower.minY - upper.maxY, 3, accuracy: 0.5)
            XCTAssertEqual(lower.minX, longBody.frame.minX, accuracy: 0.5)
            XCTAssertLessThanOrEqual(lower.maxX, photo.bounds.maxX - 14)
        }
        let sticker = try row(at: 2, in: list)
        XCTAssertTrue(try visibleLabel("[스티커]", in: sticker).frame.height > 0)
        XCTAssertEqual(photo.frame.maxY, sticker.frame.minY, accuracy: 0.5)
        XCTAssertLessThan(photo.frame.minY + text.frame.maxY, sticker.frame.minY)

        update(list, messages)
        XCTAssertTrue(try row(at: 1, in: list) === photo)
        XCTAssertEqual(preview.frame.height, 72, accuracy: 0.5)
        XCTAssertEqual(preview.frame.width, 2 * preview.frame.height, accuracy: 0.5)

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
                title: "Example", subtitle: nil, body: "Original message \($0)",
                sender: "Example Sender", deliveredDate: Date(timeIntervalSince1970: 1_800_000_000 + Double($0)), isTest: false, channelId: "224", channelSeq: Int64($0 + 1)
            )
        }
    }

    private func update(
        _ list: BannerMessageListView, _ messages: [DoorayNotification], width: CGFloat = 300,
        fontScale: CGFloat = 1, highContrast: Bool = false
    ) {
        list.update(
            messages: messages, width: width, fontScale: fontScale, calendar: calendar,
            mentionBuilder: MentionAttributedTextBuilder(), reduceMotion: true, highContrast: highContrast
        )
        list.layoutSubtreeIfNeeded()
    }

    private func visibleLabel(_ text: String, in row: NSView) throws -> NSTextField {
        try XCTUnwrap(row.subviews.compactMap { $0 as? NSTextField }.first { !$0.isHidden && $0.stringValue == text })
    }

    private func visibleDividers(in row: NSView) -> [NSView] {
        row.subviews.filter { !$0.isHidden && $0.frame.height == 1 }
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
