import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BoardMediaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let photoPlaceholder = "사진을 보냈습니다."
    private let stickerPlaceholder = "스티커를 보냈습니다."

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func animatedGIF() throws -> Data {
        try XCTUnwrap(Data(base64Encoded: "R0lGODlhDAAMAPAAAP8A/wAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQADAAAACwAAAAADAAMAAACCoSPqcvtD6OclBUAIfkEAAwAAAAsAAAAAAwADACAAIAAAAAAAgqEj6nL7Q+jnJQVADs="))
    }

    func testLongMessagesWrapInsideCardAfterUpdate() throws {
        let size = NSSize(width: 540, height: 360)
        var card = makeCard(body: "Short")
        let view = makeView(card, size: size, dense: false)
        let panel = NSPanel(contentRect: NSRect(origin: NSPoint(x: -9000, y: -9000), size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer { panel.orderOut(nil) }
        panel.contentView = view
        panel.orderFrontRegardless()
        card.messages[0].cleanBody = String(repeating: "다음 달 출시 일정을 확인해 주세요. ", count: 5)
        update(view, card: card, dense: false)
        panel.layoutIfNeeded()
        let label = try XCTUnwrap(subviews(NSTextField.self, in: view).first { $0.stringValue.contains("출시") })
        XCTAssertLessThanOrEqual(label.frame.width, size.width)
        XCTAssertGreaterThan(label.frame.height, 24)
    }

    func testMessageEditsAndArrivalsReuseVisibleTextFields() throws {
        var card = makeCard(body: "Latest message")
        card.messages.append(makeCard(body: "Older message").messages[0])
        let view = makeView(card, size: NSSize(width: 540, height: 360), dense: false)
        func field(_ text: String) throws -> NSTextField {
            try XCTUnwrap(subviews(NSTextField.self, in: view).first { $0.stringValue.contains(text) })
        }
        let latest = try field("Latest message")
        let older = try field("Older message")
        let builds = view.contentRebuildCountForTesting
        card.messages[0].cleanBody = "Edited message"
        update(view, card: card, dense: false)
        XCTAssertTrue(try field("Edited message") === latest)
        XCTAssertTrue(try field("Older message") === older)
        XCTAssertEqual(view.contentRebuildCountForTesting, builds)
        XCTAssertFalse(hasVisibleText("Latest message", in: view))

        card.messages.insert(makeCard(body: "Incoming message").messages[0], at: 0)
        update(view, card: card, dense: false)
        XCTAssertTrue(try field("Edited message") === latest)
        XCTAssertFalse(hasVisibleText("Older message", in: view))
        XCTAssertTrue(hasVisibleText("Incoming message", in: view))
        XCTAssertTrue(hasVisibleText("3건", in: view))

        let afterExpansionControl = view.contentRebuildCountForTesting
        card.messages.insert(makeCard(body: "Next message").messages[0], at: 0)
        update(view, card: card, dense: false)
        XCTAssertEqual(view.contentRebuildCountForTesting, afterExpansionControl)
        XCTAssertEqual(view.expandButtonForTesting?.title, "이전 메시지 2건 펼치기")
        XCTAssertTrue(hasVisibleText("4건", in: view))
        XCTAssertTrue(hasVisibleText("Next message", in: view))
        XCTAssertFalse(hasVisibleText("Edited message", in: view))
        update(view, card: card, dense: false, privacy: true)
        XCTAssertFalse(hasVisibleText("Next message", in: view))
        XCTAssertFalse(hasVisibleText("Edited message", in: view))
        XCTAssertFalse(latest.isDescendant(of: view))
    }

    func testAnimatedOriginalSurvivesPauseResumeAndRespectsReducedMotion() throws {
        let gif = try animatedGIF()
        for reduceMotion in [false, true] {
            let card = makeCard(body: "스티커를 전송했습니다.", previewData: gif)
            let view = makeView(card, size: NSSize(width: 320, height: 212), dense: false, reduceMotion: reduceMotion)
            let preview = try XCTUnwrap(subviews(BoardMediaPreviewView.self, in: view).first)
            let rep = try XCTUnwrap(preview.image?.representations.first as? NSBitmapImageRep)
            XCTAssertEqual(rep.value(forProperty: .frameCount) as? Int, 2)
            XCTAssertEqual(preview.animates, !reduceMotion)
            view.setAnimationsPaused(true)
            XCTAssertFalse(preview.animates)
            view.setAnimationsPaused(false)
            XCTAssertEqual(preview.animates, !reduceMotion)
        }
    }

    func testReduceMotionStopsBoardAnimationsDuringResizeWithoutReflow() throws {
        @MainActor final class MotionPreference {
            var reduceMotion = false
        }
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(
            displayId: 1, name: "Offscreen", frame: frame, visibleFrame: frame, isPrimary: true
        )
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard, boardPlacement: .window)
        let motion = MotionPreference()
        let coordinator = OverlayCoordinator(
            displaysProvider: { [display] }, settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: motion.reduceMotion) },
            snoozeOptionsProvider: { [] }
        )
        DedicatedBoardPanel.setBackgroundCursorEnablerForTesting { false }
        defer {
            coordinator.stop()
            DedicatedBoardPanel.setBackgroundCursorEnablerForTesting(nil)
        }

        var card = makeCard(body: stickerPlaceholder, mediaKind: .sticker, previewData: try animatedGIF())
        card.isSummarizing = true
        coordinator.apply([.renderBoard(BoardSnapshot(cards: [card], displayMode: .dedicatedBoard))])
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        panel.setOcclusionVisible(true)
        let view = try XCTUnwrap(panel.cardViewsForTesting.first)
        let preview = try XCTUnwrap(subviews(BoardMediaPreviewView.self, in: view).first)
        let rep = try XCTUnwrap(preview.image?.representations.first as? NSBitmapImageRep)
        XCTAssertEqual(rep.value(forProperty: .frameCount) as? Int, 2)
        let boardWidth = panel.frame.width
        let cardWidth = view.frame.width
        XCTAssertTrue(preview.animates)
        XCTAssertTrue(view.hasActiveShimmerAnimationForTesting)

        panel.simulateWindowInteractionForTesting(resizeEdges: .right, mouseFrom: .zero,
                                                  to: NSPoint(x: 180, y: 0), finish: false)
        XCTAssertTrue(panel.isWindowInteractionActive)
        XCTAssertGreaterThan(panel.frame.width, boardWidth)
        XCTAssertTrue(preview.animates, "Resizing alone does not stop GIF playback")
        XCTAssertTrue(view.hasActiveShimmerAnimationForTesting)
        motion.reduceMotion = true
        coordinator.refreshAppearance()

        XCTAssertTrue(panel.isWindowInteractionActive)
        XCTAssertTrue(panel.cardViewsForTesting.first === view)
        XCTAssertEqual(view.frame.width, cardWidth, "Reduce Motion must not force an early canvas reflow")
        XCTAssertFalse(preview.animates, "The looping GIF must stop without waiting for mouse-up")
        XCTAssertFalse(view.hasActiveShimmerAnimationForTesting, "The pending summary must stop shimmering without waiting for mouse-up")

        motion.reduceMotion = false
        coordinator.refreshAppearance()
        XCTAssertTrue(panel.isWindowInteractionActive)
        XCTAssertEqual(view.frame.width, cardWidth)
        XCTAssertTrue(preview.animates)
        XCTAssertTrue(view.hasActiveShimmerAnimationForTesting)
        motion.reduceMotion = true
        coordinator.refreshAppearance()

        panel.finishWindowInteractionForTesting()
        XCTAssertFalse(panel.isWindowInteractionActive)
        let resized = try XCTUnwrap(panel.cardViewsForTesting.first)
        XCTAssertGreaterThan(resized.frame.width, cardWidth)
        XCTAssertFalse(try XCTUnwrap(subviews(BoardMediaPreviewView.self, in: resized).first).animates)
        XCTAssertFalse(resized.hasActiveShimmerAnimationForTesting)

        motion.reduceMotion = false
        coordinator.refreshAppearance()
        let restored = try XCTUnwrap(panel.cardViewsForTesting.first)
        XCTAssertTrue(try XCTUnwrap(subviews(BoardMediaPreviewView.self, in: restored).first).animates)
        XCTAssertTrue(restored.hasActiveShimmerAnimationForTesting)
    }

    func testLatePreviewReplacesPlaceholderAndInvalidatesOnReplacementAndRemoval() throws {
        var card = makeCard(body: photoPlaceholder, mediaKind: .photo)
        let view = makeView(card, size: NSSize(width: 284, height: 186), dense: true)
        XCTAssertTrue(hasVisibleText(photoPlaceholder, in: view))
        XCTAssertTrue(subviews(BoardMediaPreviewView.self, in: view).isEmpty)

        card.messages[0].attachment = attachment(try previewPNG(width: 192, height: 84, color: .magenta))
        update(view, card: card, dense: true)
        XCTAssertFalse(hasVisibleText(photoPlaceholder, in: view))
        XCTAssertTrue(hasVisibleText("Sample sender", in: view))
        XCTAssertTrue(try XCTUnwrap(view.accessibilityLabel()).contains(photoPlaceholder))
        XCTAssertTrue(view.layoutIssuesForTesting.isEmpty)
        let photo = try XCTUnwrap(subviews(BoardMediaPreviewView.self, in: view).first)
        XCTAssertFalse(photo.isAccessibilityElement())
        XCTAssertGreaterThan(photo.bounds.height, 0)
        XCTAssertLessThanOrEqual(photo.bounds.height, 66)
        let initial = try render(view)
        XCTAssertTrue(containsMediaColor(in: initial, magenta: true))

        card.messages[0].attachment = attachment(try previewPNG(width: 192, height: 84, color: .green))
        update(view, card: card, dense: true)
        let replacement = try render(view)
        XCTAssertTrue(containsMediaColor(in: replacement, magenta: false))
        XCTAssertFalse(containsMediaColor(in: replacement, magenta: true))

        card.messages[0].attachment = attachment(Data("not an image".utf8))
        update(view, card: card, dense: true)
        XCTAssertTrue(hasVisibleText(photoPlaceholder, in: view))
        XCTAssertTrue(subviews(BoardMediaPreviewView.self, in: view).isEmpty)
        XCTAssertFalse(containsMediaColor(in: try render(view), magenta: false))

        card.messages[0].attachment = nil
        update(view, card: card, dense: true)
        XCTAssertTrue(hasVisibleText(photoPlaceholder, in: view))
        XCTAssertTrue(subviews(BoardMediaPreviewView.self, in: view).isEmpty)
    }

    func testPrivacyRemovesStickerFromBitmapAndAccessibilityAndCanRestoreIt() throws {
        let card = makeCard(body: stickerPlaceholder, mediaKind: .sticker, previewData: try previewPNG(width: 100, height: 100, color: .magenta))
        let view = makeView(card, size: NSSize(width: 380, height: 230), dense: false)
        XCTAssertTrue(containsMediaColor(in: try render(view), magenta: true))
        XCTAssertFalse(hasVisibleText(stickerPlaceholder, in: view))
        XCTAssertTrue(try XCTUnwrap(view.accessibilityLabel()).contains(stickerPlaceholder))

        update(view, card: card, dense: false, privacy: true)
        XCTAssertTrue(subviews(BoardMediaPreviewView.self, in: view).isEmpty)
        XCTAssertFalse(hasVisibleText("Sample sender", in: view))
        XCTAssertFalse(try XCTUnwrap(view.accessibilityLabel()).contains(stickerPlaceholder))
        XCTAssertFalse(containsMediaColor(in: try render(view), magenta: true))

        update(view, card: card, dense: false)
        XCTAssertTrue(containsMediaColor(in: try render(view), magenta: true))
    }

    func testStickerAndPhotoRenderWithoutReplacingOrdinaryText() throws {
        let sticker = makeCard(body: stickerPlaceholder, mediaKind: .sticker, previewData: try previewPNG(width: 100, height: 100, color: .magenta))
        let photo = makeCard(body: photoPlaceholder, mediaKind: .photo, previewData: try previewPNG(width: 240, height: 110, color: .green))
        var conversation = photo
        conversation.messages.append(contentsOf: makeCard(body: "Sample caption").messages)
        let photoView = makeView(conversation, size: NSSize(width: 456, height: 280), dense: false)
        let stickerView = makeView(sticker, size: NSSize(width: 284, height: 186), dense: true)
        XCTAssertTrue(hasVisibleText("Sample caption", in: photoView))
        XCTAssertTrue(photoView.layoutIssuesForTesting.isEmpty)
        XCTAssertTrue(stickerView.layoutIssuesForTesting.isEmpty)

        let canvas = NSView(frame: NSRect(x: 0, y: 0, width: 788, height: 328))
        stickerView.setFrameOrigin(NSPoint(x: 24, y: 118))
        photoView.setFrameOrigin(NSPoint(x: 324, y: 24))
        canvas.addSubview(stickerView)
        canvas.addSubview(photoView)
        let bitmap = try render(canvas)
        XCTAssertTrue(containsMediaColor(in: bitmap, magenta: true))
        XCTAssertTrue(containsMediaColor(in: bitmap, magenta: false))
        if ProcessInfo.processInfo.environment["BOARD_MEDIA_CAPTURE"] == "1" {
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: "/tmp/dooray-board-media.png"), options: .atomic)
        }

        conversation.messages[0].cleanBody = photoPlaceholder
        conversation.messages[0].isCaptionedPhoto = true
        update(photoView, card: conversation, dense: false)
        XCTAssertTrue(hasVisibleText(photoPlaceholder, in: photoView))

        conversation.messages[0].cleanBody = "Sample photo caption"
        update(photoView, card: conversation, dense: false)
        XCTAssertTrue(hasVisibleText("Sample photo caption", in: photoView))
        XCTAssertTrue(containsMediaColor(in: try render(photoView), magenta: false))
    }

    private func makeCard(body: String, mediaKind: MediaKind? = nil, previewData: Data? = nil) -> ChannelCard {
        ChannelCard(channelId: "sample", title: "Sample conversation", messages: [
            DoorayNotification(
                title: "Sample conversation", subtitle: nil, body: body, sender: "Sample sender",
                deliveredDate: now, isTest: false, channelId: "sample", attachment: previewData.map(attachment),
                channelSeq: 1, mediaKind: mediaKind
            ),
        ])
    }

    private func attachment(_ data: Data) -> NotificationAttachment {
        NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: data)
    }

    private func makeView(_ card: ChannelCard, size: NSSize, dense: Bool, reduceMotion: Bool = true) -> BoardCardView {
        let now = self.now
        return BoardCardView(
            frame: NSRect(origin: .zero, size: size), card: card, isHighlighted: false,
            scale: dense ? .compact : .medium, isDense: dense,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: reduceMotion, reduceTransparency: true) },
            nowProvider: { now }, onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
    }

    func testBadgesHugTheirTextAtEveryScale() {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        var message = DoorayNotification(
            title: "개발팀", subtitle: nil, body: "짧은 글", sender: "김개발", priority: .group,
            deliveredDate: now, isTest: false, channelId: "101",
            attachment: NotificationAttachment(title: "제목", text: "내용", titleLink: "https://example.com", colorHex: nil, extraCount: 1), channelSeq: 1
        )
        message.repeatCount = 2
        let card = ChannelCard(channelId: "101", title: "개발팀", messages: [message], summaryText: "짧은 요약",
                               summaryActionTag: "승인 필요", isVIP: true)
        for (scale, height) in [(CardScale.hero, 600.0), (.large, 420), (.medium, 320), (.compact, 260)] {
            for width in [420.0, 940] {
                let view = BoardCardView(
                    frame: NSRect(x: 0, y: 0, width: width, height: height), card: card, isHighlighted: false, scale: scale,
                    isDense: false, motionInputProvider: { AccessibilityMotionInput(reduceMotion: true, reduceTransparency: true) },
                    nowProvider: { now }, onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {},
                    onOpenAttachmentLink: { _ in }
                )
                XCTAssertEqual(view.layoutIssuesForTesting, [], "\(scale) at \(width)")
            }
        }
    }

    private func update(_ view: BoardCardView, card: ChannelCard, dense: Bool, privacy: Bool = false) {
        view.configure(
            frame: view.frame, card: card, isHighlighted: false, scale: dense ? .compact : .medium,
            isDense: dense, isExpanded: false, fontMultiplier: 1, useDeepLinkOnCardClick: true,
            privacyModeEnabled: privacy, mentionMatcher: DefaultMentionRangeMatcher(), mentionRule: MentionRule()
        )
        view.layoutSubtreeIfNeeded()
    }

    private func subviews<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        root.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? subviews(type, in: child)
        }
    }

    private func hasVisibleText(_ text: String, in view: NSView) -> Bool {
        subviews(NSTextField.self, in: view).contains { !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains(text) }
    }

    private func previewPNG(width: Int, height: Int, color: NSColor) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        let bounds = NSRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.cgContext.clear(bounds)
        color.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
        NSColor.black.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: bounds.width * 0.35, dy: bounds.height * 0.35)).fill()
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func render(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func containsMediaColor(in bitmap: NSBitmapImageRep, magenta: Bool) -> Bool {
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.6 else {
                    continue
                }
                let (red, green, blue) = (color.redComponent, color.greenComponent, color.blueComponent)
                if magenta ? (red > 0.7 && blue > 0.7 && green < 0.25) : (green > 0.7 && red < 0.25 && blue < 0.25) {
                    return true
                }
            }
        }
        return false
    }
}
