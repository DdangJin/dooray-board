import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerMediaTests: XCTestCase {
    private static let photo = "iVBORw0KGgoAAAANSUhEUgAAAUAAAACgAQAAAABV2IgxAAAALklEQVR4nO3KoQEAAAwCIP9/Wl9YWIRMehRRFEVRFEVRFEVRFEVRFEVRFEXxIw58nuhpBhoosQAAAABJRU5ErkJggg=="
    private static let sticker = "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC"

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testLatePhotoPreviewFitsBannerAndPreservesSpokenBody() throws {
        var notification = makeNotification(body: "[사진]")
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

    func testPrivacyClearsExistingImageAndInvalidDataKeepsFallback() throws {
        var notification = makeNotification(body: "스티커를 보냈습니다", sender: "테스트 사용자")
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

    func testOlderPreviewDoesNotReplaceNewerCoalescedMessage() throws {
        var older = makeNotification(body: "[사진]")
        var newer = makeNotification(body: "[스티커]")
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
        var notification = makeNotification(body: "[사진]")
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

    private func makeNotification(body: String, sender: String? = nil) -> DoorayNotification {
        DoorayNotification(
            recId: 1,
            title: "예제 대화방",
            subtitle: nil,
            body: body,
            sender: sender,
            deliveredDate: Date(timeIntervalSince1970: 1_800_000_000),
            isTest: false,
            channelId: "demo-media"
        )
    }
}
