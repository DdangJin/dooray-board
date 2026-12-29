import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerMediaTests: XCTestCase {
    static let photo = "iVBORw0KGgoAAAANSUhEUgAAAUAAAACgAQAAAABV2IgxAAAALklEQVR4nO3KoQEAAAwCIP9/Wl9YWIRMehRRFEVRFEVRFEVRFEVRFEVRFEXxIw58nuhpBhoosQAAAABJRU5ErkJggg=="
    private static let sticker = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC"

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testPhotoCollapseRoundTrip() async throws {
        let first = makeNotification(body: "이전")
        let second = makeNotification(body: "다음", rec: 2)
        var photo = makeNotification(body: "[사진]", rec: 3, mediaKind: .photo)
        let panel = BannerPanel(notification: first)
        let control = BannerPanel(notification: first)
        defer { panel.close(); control.close() }
        for p in [panel, control] { p.coalesce(second); p.coalesce(photo) }
        panel.setExpanded(true, maxHeight: 480)
        photo.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.photo)))
        for p in [panel, control] {
            p.update(with: photo)
            p.displaySummary(CardSummaryResult(text: "사진 공유"))
        }
        let root = try XCTUnwrap(panel.contentView)
        for _ in 0..<2 {
            panel.setExpanded(true, maxHeight: 480)
            panel.setExpanded(false, maxHeight: 0)
            for delay in [0, 220] {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                root.layoutSubtreeIfNeeded()
                XCTAssertEqual(panel.cardSize, control.cardSize)
                XCTAssertEqual(panel.frame.height, panel.cardSize.height, accuracy: 1)
                XCTAssertEqual(root.bounds.height, panel.cardSize.height, accuracy: 1)
                XCTAssertEqual(try XCTUnwrap(root.subviews.map(\.frame.height).max()), panel.cardSize.height - 8, accuracy: 1)
                XCTAssertEqual(try XCTUnwrap(panel.contentBottomInsetForTesting), 14, accuracy: 1)
                let size = try XCTUnwrap(findPreview(in: root)).frame.size
                XCTAssertGreaterThan(size.height, 0)
                XCTAssertLessThanOrEqual(size.height, 72)
                XCTAssertEqual(size.width, 2 * size.height, accuracy: 1)
            }
        }
    }

    func testLatePhotoPreviewFitsBannerAndPreservesSpokenBody() throws {
        var notification = makeNotification(body: "[사진]", mediaKind: .photo)
        let panel = BannerPanel(notification: notification, settings: SettingsSnapshot(fontScalePercent: 160))
        defer { panel.close() }
        let initialHeight = panel.cardSize.height
        XCTAssertEqual(panel.bodyTextForTesting, "[사진]")

        notification.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.photo)))
        panel.update(with: notification)

        let root = try XCTUnwrap(panel.contentView)
        root.layoutSubtreeIfNeeded()
        let preview = try XCTUnwrap(findPreview(in: root))
        let rect = root.convert(preview.bounds, from: preview)
        XCTAssertNotNil(preview.image)
        XCTAssertFalse(preview.isAccessibilityElement())
        XCTAssertNil(panel.bodyTextForTesting)
        XCTAssertTrue(panel.accessibilitySummaryForTesting?.contains("[사진]") == true)
        XCTAssertGreaterThan(panel.cardSize.height, initialHeight)
        XCTAssertEqual(panel.frame.height, panel.cardSize.height, accuracy: 0.5)
        XCTAssertGreaterThan(rect.height, 0)
        XCTAssertLessThan(rect.height, 160)
        XCTAssertEqual(rect.width, 2 * rect.height, accuracy: 1)
        XCTAssertGreaterThanOrEqual(rect.minY, 13)
        XCTAssertLessThanOrEqual(rect.maxX, root.bounds.maxX - 13)
        XCTAssertTrue(panel.compressedLabelsForTesting.isEmpty)
    }

    func testLateCaptionedThreadPhotoKeepsVisibleBodyInSingleAndGroupedBanners() throws {
        let caption = "Review draft"
        let sender = "Photo sender"
        let expectedBody = "\(sender): \(caption)"
        let thread = ThreadIdentity(channelId: "demo-media", parentRoom: "Example room", topic: "Draft")
        var older = makeNotification(body: "An earlier reply", sender: "Another sender")
        older.thread = thread
        var photo = makeNotification(body: caption, sender: sender, rec: 2, mediaKind: .photo)
        photo.thread = thread
        photo.isCaptionedPhoto = true
        let data = try XCTUnwrap(Data(base64Encoded: Self.photo))

        for grouped in [false, true] {
            let mode = grouped ? "grouped" : "single"
            let panel = BannerPanel(
                notification: grouped ? older : photo,
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
            )
            defer { panel.close() }
            if grouped { panel.coalesce(photo) }
            XCTAssertFalse(panel.isVisible, mode)
            XCTAssertEqual(panel.bodyTextForTesting, expectedBody, "\(mode), before preview")

            var enriched = photo
            enriched.attachment = mediaAttachment(Data([0]))
            panel.update(with: enriched)
            XCTAssertEqual(panel.bodyTextForTesting, expectedBody, "\(mode), invalid preview")

            enriched.attachment = mediaAttachment(data)
            panel.update(with: enriched)
            let card = try XCTUnwrap(panel.contentView as? BannerCardView)
            card.layoutSubtreeIfNeeded()
            let preview = try XCTUnwrap(findPreview(in: card))
            XCTAssertNotNil(preview.image, mode)
            XCTAssertFalse(preview.isHidden, mode)
            XCTAssertEqual(panel.bodyTextForTesting, expectedBody, "\(mode), decoded preview")
            XCTAssertTrue(panel.accessibilitySummaryForTesting?.contains(caption) == true, mode)

            if grouped {
                panel.setExpanded(true, maxHeight: 480)
                let rows = try XCTUnwrap(card.messageList?.documentView?.subviews)
                let captionRow = try XCTUnwrap(rows.first { $0.accessibilityLabel()?.contains(caption) == true })
                XCTAssertNotNil(findPreview(in: captionRow)?.image)
                XCTAssertTrue(captionRow.subviews.contains { view in
                    guard let text = view as? NSTextField else { return false }
                    return !text.isHidden && text.stringValue == caption
                })
            }
        }
    }

    func testPrivacyClearsExistingImageAndInvalidDataKeepsFallback() throws {
        var notification = makeNotification(body: "스티커를 보냈습니다", sender: "테스트 사용자", mediaKind: .sticker)
        notification.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.sticker)))
        var settings = SettingsSnapshot(displayMode: .banner, toastDuration: 0)
        let panel = BannerPanel(notification: notification, settings: settings)
        defer { panel.close() }
        let root = try XCTUnwrap(panel.contentView)
        let preview = try XCTUnwrap(findPreview(in: root))
        XCTAssertNotNil(preview.image)
        XCTAssertEqual(panel.bodyTextForTesting, "테스트 사용자")
        let visibleHeight = panel.cardSize.height

        settings.privacyModeEnabled = true
        panel.updateSettings(settings)
        root.layoutSubtreeIfNeeded()
        XCTAssertNil(preview.image)
        XCTAssertTrue(preview.isHidden)
        XCTAssertEqual(panel.bodyTextForTesting, "새 알림")
        XCTAssertFalse(panel.accessibilitySummaryForTesting?.contains("스티커를 보냈습니다") == true)
        XCTAssertFalse(panel.accessibilitySummaryForTesting?.contains("테스트 사용자") == true)
        XCTAssertLessThan(panel.cardSize.height, visibleHeight)

        settings.privacyModeEnabled = false
        panel.updateSettings(settings)
        XCTAssertNotNil(preview.image)
        XCTAssertFalse(preview.isHidden)

        notification.attachment = mediaAttachment(Data([0x00]))
        panel.update(with: notification)
        XCTAssertNil(preview.image)
        XCTAssertTrue(preview.isHidden)
        XCTAssertEqual(panel.bodyTextForTesting, "테스트 사용자: 스티커를 보냈습니다")
    }

    func testContextAndSummarySurviveStickerWithoutChangingTimer() throws {
        let text = makeNotification(body: "일정 변경", sender: "기획")
        var sticker = makeNotification(body: "[스티커]", sender: "개발", rec: 2, mediaKind: .sticker)
        let panel = BannerPanel(notification: text)
        defer { panel.close() }
        panel.coalesce(sticker)
        panel.scheduleDismiss(after: 10)
        XCTAssertEqual(panel.contextText, "기획: 일정 변경")
        XCTAssertEqual(panel.bodyTextForTesting, "개발: [스티커]")
        sticker.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.sticker)))
        panel.update(with: sticker)
        let root = try XCTUnwrap(panel.contentView)
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(panel.contextText, "기획: 일정 변경")
        XCTAssertNotNil(findPreview(in: root)?.image)
        let height = panel.cardSize.height
        panel.displaySummary(CardSummaryResult(text: "회의 시간이 바뀌었습니다."))
        root.layoutSubtreeIfNeeded()
        XCTAssertNil(panel.contextText)
        let summary = try XCTUnwrap(panel.collapsedSummary)
        XCTAssertEqual(summary.accessibilityLabel(), "AI 요약, 회의 시간이 바뀌었습니다.")
        XCTAssertGreaterThan(panel.cardSize.height, height)
        XCTAssertEqual(try XCTUnwrap(panel.contentBottomInsetForTesting), 14, accuracy: 1)
        XCTAssertGreaterThan(try XCTUnwrap(findPreview(in: root)).frame.height, 0)
        XCTAssertTrue(panel.hasDismissTimerForTesting)
        panel.setExpanded(true, maxHeight: 480)
        let card = try XCTUnwrap(root as? BannerCardView)
        XCTAssertTrue(card.messageList?.documentView?.subviews.contains { $0.accessibilityLabel()?.contains("AI 요약") == true } == true)
        panel.updateSettings(SettingsSnapshot(privacyModeEnabled: true))
        XCTAssertNil(panel.contextText)
        XCTAssertNil(panel.summaryResult)
        XCTAssertFalse(card.accessibilitySummary.contains("시간이"))
    }

    func testGroupedPhotoResizesDecodedPreviewWithoutDuplicatingMediaText() throws {
        var photo = makeNotification(body: "[사진]", rec: 2, mediaKind: .photo)
        photo.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.photo)))
        let panel = BannerPanel(notification: photo)
        defer { panel.close() }
        let preview = try XCTUnwrap(findPreview(in: try XCTUnwrap(panel.contentView)))
        let image = try XCTUnwrap(preview.image)
        let older = makeNotification(body: "[스티커]", mediaKind: .sticker)
        panel.coalesce(older)
        XCTAssertNil(panel.contextText)
        XCTAssertTrue(preview.image === image)
        XCTAssertEqual(preview.intrinsicContentSize.height, 72)
        XCTAssertTrue(panel.removeNotification(id: older.id))
        XCTAssertTrue(preview.image === image)
        XCTAssertEqual(preview.intrinsicContentSize.height, 112)
    }

    func testOlderPreviewDoesNotReplaceNewerCoalescedMessage() throws {
        var older = makeNotification(body: "[사진]", mediaKind: .photo)
        var newer = makeNotification(body: "[스티커]", rec: 2, mediaKind: .sticker)
        newer.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.sticker)))
        let panel = BannerPanel(notification: older, motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
        defer { panel.close() }
        panel.coalesce(newer)
        let root = try XCTUnwrap(panel.contentView)
        let preview = try XCTUnwrap(findPreview(in: root))
        let displayedSticker = try XCTUnwrap(preview.image)

        older.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.photo)))
        panel.update(with: older)

        XCTAssertEqual(panel.notification.id, newer.id)
        XCTAssertTrue(preview.image === displayedSticker)
        XCTAssertTrue(panel.removeNotification(id: newer.id))
        XCTAssertEqual(panel.notification.id, older.id)
        let displayedPhoto = try XCTUnwrap(preview.image)
        XCTAssertFalse(displayedPhoto === displayedSticker)
        XCTAssertEqual(displayedPhoto.size.width, 2 * displayedPhoto.size.height, accuracy: 1)
    }

    func testLatePreviewDoesNotOpenMissingBanner() throws {
        var notification = makeNotification(body: "[사진]", mediaKind: .photo)
        notification.attachment = mediaAttachment(try XCTUnwrap(Data(base64Encoded: Self.photo)))
        var displayLookups = 0
        let overlay = OverlayCoordinator(displaysProvider: {
            displayLookups += 1
            return []
        }, settingsProvider: { SettingsSnapshot(displayMode: .banner) })
        overlay.apply([.updateBanner(notification)])
        XCTAssertEqual(displayLookups, 0)
        XCTAssertEqual(overlay.activeBannerCount, 0)
    }

    private func findPreview(in root: NSView) -> BannerMediaPreviewView? {
        if let preview = root as? BannerMediaPreviewView { return preview }
        return root.subviews.lazy.compactMap { self.findPreview(in: $0) }.first
    }

    private func mediaAttachment(_ data: Data) -> NotificationAttachment {
        NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: data)
    }

    private func makeNotification(body: String, sender: String? = nil, rec: Int64 = 1, mediaKind: MediaKind? = nil) -> DoorayNotification {
        DoorayNotification(
            title: "예제 대화방",
            subtitle: nil,
            body: body,
            sender: sender,
            deliveredDate: Date(timeIntervalSince1970: 1_800_000_000 + Double(rec)),
            isTest: false,
            channelId: "demo-media", channelSeq: rec, mediaKind: mediaKind
        )
    }
}
