import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerSummaryTests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testActionTagKeepsLabelInsideCollapsedBounds() throws {
        let tag = BannerActionTagView(frame: .zero)
        tag.configure("완료", scale: 1, highContrast: true)
        let label = try XCTUnwrap(tag.subviews.first as? NSTextField)
        for size in [NSSize.zero, NSSize(width: 8, height: 1), tag.intrinsicContentSize] {
            tag.setFrameSize(size)
            tag.layout()
            XCTAssertTrue(label.frame.origin.x.isFinite && label.frame.origin.y.isFinite)
            XCTAssertGreaterThanOrEqual(label.frame.minX, 0)
            XCTAssertLessThanOrEqual(label.frame.maxX, size.width)
            XCTAssertLessThanOrEqual(label.frame.maxY, size.height)
        }
        XCTAssertGreaterThanOrEqual(label.frame.width, label.fittedFrameSize.width)
        XCTAssertEqual(label.frame.midX, tag.bounds.midX, accuracy: 0.5)
    }

    func testLongSummaryKeepsTagBesideTitleAndWrapsAcrossFullWidth() throws {
        let summary = BannerSummaryView()
        let text = String(repeating: "Review the draft with the team. ", count: 10)
        let result = CardSummaryResult(text: text, actionTag: "일정 변경")
        let width: CGFloat = 250

        let scales: [CGFloat] = [0.7, 1, 1.6]
        for scale in scales {
            configure(summary, result, width: width, scale: scale, highContrast: scale == 1.6)
            let (title, body, tag) = try elements(in: summary)
            XCTAssertFalse(tag.isHidden)
            XCTAssertFalse(title.frame.intersects(tag.frame))
            XCTAssertTrue(title.frame.minY < tag.frame.maxY && tag.frame.minY < title.frame.maxY)
            XCTAssertEqual(body.frame.minY, max(title.frame.maxY, tag.frame.maxY) + 4, accuracy: 0.5)
            XCTAssertEqual(body.frame.minX, 8, accuracy: 0.5)
            XCTAssertEqual(body.frame.width, width - 16, accuracy: 0.5)
            XCTAssertEqual(body.frame.height, ceil(body.intrinsicContentSize.height), accuracy: 0.5)
            XCTAssertEqual(summary.bounds.maxY, body.frame.maxY + 6, accuracy: 0.5)
            XCTAssertLessThanOrEqual(tag.frame.maxX, body.frame.maxX)
            XCTAssertEqual(summary.accessibilityLabel(), "AI 요약, 일정 변경, \(text)")
            XCTAssertFalse(title.isAccessibilityElement())
            XCTAssertFalse(body.isAccessibilityElement())
            XCTAssertFalse(tag.isAccessibilityElement())
            XCTAssertEqual(summary.layer?.borderWidth, scale == 1.6 ? 1 : 0)
        }
    }

    func testCollapsedSummaryLimitsHardBreaksButStillSpeaksFullText() throws {
        let summary = BannerSummaryView()
        let result = CardSummaryResult(text: Array(repeating: "Review the draft with the team.", count: 10).joined(separator: "\n"))
        configure(summary, result, maxLines: 0)
        let (_, body, tag) = try elements(in: summary)
        let fullHeight = body.frame.height
        XCTAssertEqual(body.stringValue, result.text)
        XCTAssertTrue(tag.isHidden)

        configure(summary, result, maxLines: 2)
        let twoLineHeight = body.frame.height
        configure(summary, result, maxLines: 1)
        let oneLineHeight = body.frame.height

        XCTAssertGreaterThan(twoLineHeight, oneLineHeight)
        XCTAssertLessThanOrEqual(twoLineHeight, 2 * oneLineHeight + 1)
        XCTAssertGreaterThan(fullHeight, twoLineHeight)
        XCTAssertEqual(summary.accessibilityLabel(), "AI 요약, \(result.text)")

        configure(summary, CardSummaryResult(text: "Reviewed."), maxLines: 2)
        XCTAssertEqual(body.frame.height, oneLineHeight, accuracy: 1)
        XCTAssertEqual(summary.accessibilityLabel(), "AI 요약, Reviewed.")
    }

    func testRemovingSummaryFromListClearsItsContentsAndHeight() throws {
        let list = BannerMessageListView(frame: NSRect(x: 0, y: 0, width: 250, height: 80))
        list.update(messages: [], width: 250, fontScale: 1, calendar: .current,
                    mentionBuilder: MentionAttributedTextBuilder(), reduceMotion: true,
                    summary: CardSummaryResult(text: "Reviewed.", actionTag: "완료"))
        let document = try XCTUnwrap(list.documentView)
        let summary = try XCTUnwrap(document.subviews.compactMap { $0 as? BannerSummaryView }.first)
        let (_, body, tag) = try elements(in: summary)
        XCTAssertGreaterThan(list.contentHeight, 0)

        list.clear()

        XCTAssertEqual(list.contentHeight, 0)
        XCTAssertTrue(summary.isHidden)
        XCTAssertEqual(summary.intrinsicContentSize.height, 0)
        XCTAssertEqual(summary.frame.height, 0)
        XCTAssertEqual(body.stringValue, "")
        XCTAssertTrue(tag.isHidden)
        XCTAssertNil(summary.accessibilityLabel())
        XCTAssertFalse(summary.isAccessibilityElement())
        XCTAssertTrue(document.accessibilityChildren()?.isEmpty == true)

        configure(summary, CardSummaryResult(text: "Ready."))
        XCTAssertFalse(summary.isHidden)
        XCTAssertTrue(summary.isAccessibilityElement())
        XCTAssertEqual(summary.accessibilityLabel(), "AI 요약, Ready.")
    }

    private func configure(
        _ view: BannerSummaryView, _ result: CardSummaryResult, width: CGFloat = 250,
        scale: CGFloat = 1, highContrast: Bool = false, maxLines: Int = 0
    ) {
        view.configure(result, width: width, fontScale: scale, highContrast: highContrast, maxLines: maxLines)
        view.setFrameSize(view.intrinsicContentSize)
        view.layoutSubtreeIfNeeded()
    }

    private func elements(in view: BannerSummaryView) throws -> (NSTextField, NSTextField, BannerActionTagView) {
        let labels = view.subviews.compactMap { $0 as? NSTextField }
        let title = try XCTUnwrap(labels.first { $0.stringValue == "AI 요약" })
        let body = try XCTUnwrap(labels.first { $0 !== title })
        let tag = try XCTUnwrap(view.subviews.compactMap { $0 as? BannerActionTagView }.first)
        return (title, body, tag)
    }
}
