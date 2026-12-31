import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerPanelRegionTests: XCTestCase {
    private enum Media: CaseIterable {
        case none, photo, sticker

        var body: String {
            switch self {
            case .none: "A message with a link."
            case .photo: "[사진]"
            case .sticker: "스티커를 보냈습니다"
            }
        }

        var kind: MediaKind? {
            switch self {
            case .none: nil
            case .photo: .photo
            case .sticker: .sticker
            }
        }

        @MainActor var png: String? {
            switch self {
            case .none: nil
            case .photo: BannerMediaTests.photo
            case .sticker: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC"
            }
        }
    }

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testAttachmentPressSurvivesAccessibilityRepaint() throws {
        final class Appearance {
            var increaseContrast = false
        }
        let appearance = Appearance()
        let area = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: area, visibleFrame: area, isPrimary: true)
        let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 0)
        let overlay = OverlayCoordinator(
            displaysProvider: { [display] }, settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true, increaseContrast: appearance.increaseContrast) }
        )
        defer { overlay.stop() }

        var links: [URL] = []
        overlay.onActivationAction = { action in
            guard case .openExternalURL(let url) = action else { return false }
            links.append(url)
            return true
        }
        let link = try XCTUnwrap(URL(string: "https://example.com/attachment"))
        overlay.apply([.showBanner(DoorayNotification(
            title: "Example room", subtitle: nil, body: "A message with a link.",
            deliveredDate: Date(timeIntervalSince1970: 1), isTest: false, channelId: "region-test",
            attachment: NotificationAttachment(title: "Example attachment", text: nil,
                                               titleLink: link.absoluteString, colorHex: nil), channelSeq: 1
        ))])
        let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
        XCTAssertTrue(panel.isVisible)
        XCTAssertFalse(panel.isExpanded)
        let root = try XCTUnwrap(panel.contentView)
        root.layoutSubtreeIfNeeded()
        let card = try XCTUnwrap(firstView(BannerCardView.self, in: root))
        let attachment = try XCTUnwrap(card.attachmentBoxes.first)
        let point = rect(of: attachment, in: card).center

        for releaseInside in [false, true] {
            let pressed = try XCTUnwrap(hit(at: point, through: root, card: card))
            XCTAssertTrue(pressed === attachment || pressed.isDescendant(of: attachment))
            try pressed.mouseDown(with: mouse(.leftMouseDown, at: point, card: card))

            appearance.increaseContrast.toggle()
            overlay.refreshAppearance()
            root.layoutSubtreeIfNeeded()
            let release = releaseInside ? point : NSPoint(x: card.bounds.minX + 1, y: point.y)
            let releaseTarget = try XCTUnwrap(hit(at: release, through: root, card: card))
            XCTAssertEqual(releaseTarget === attachment || releaseTarget.isDescendant(of: attachment), releaseInside)
            try pressed.mouseUp(with: mouse(.leftMouseUp, at: release, card: card))
            XCTAssertEqual(links, releaseInside ? [link] : [])
        }
    }

    func testInterruptedAttachmentPressCannotOpenReplacementLink() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: false, media: .none)
        defer { panel.close() }
        panel.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        panel.showWithoutActivating()
        XCTAssertTrue(panel.isVisible)
        var links: [URL] = []
        panel.onOpenAttachmentLinkRequested = { _, url in links.append(url) }

        let original = try XCTUnwrap(card.attachmentBoxes.first)
        let point = rect(of: original, in: card).center
        let pressed = try XCTUnwrap(hit(at: point, through: root, card: card))
        XCTAssertTrue(pressed === original || pressed.isDescendant(of: original))
        try pressed.mouseDown(with: mouse(.leftMouseDown, at: point, card: card))

        let newLink = try XCTUnwrap(URL(string: "https://example.com/replacement"))
        panel.coalesce(DoorayNotification(
            title: "Example room", subtitle: nil, body: "A message with a link.",
            deliveredDate: Date(timeIntervalSince1970: 8), isTest: false, channelId: "region-test",
            attachment: NotificationAttachment(title: "Example attachment", text: nil,
                                               titleLink: newLink.absoluteString, colorHex: nil), channelSeq: 8
        ))
        root.layoutSubtreeIfNeeded()
        let replacement = try XCTUnwrap(card.attachmentBoxes.first)
        XCTAssertTrue(rect(of: replacement, in: card).contains(point))
        try pressed.mouseUp(with: mouse(.leftMouseUp, at: point, card: card))
        XCTAssertTrue(links.isEmpty, "Interrupted press opened \(links)")
        try click(point, through: root, card: card, owner: replacement)
        XCTAssertEqual(links, [newLink])
    }

    func testInterruptedExpandedAttachmentPressCannotOpenReplacementLink() throws {
        let (panel, root, card, originalLink) = try makePanel(scale: 100, withSummary: false, media: .none)
        defer { panel.close() }
        panel.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        panel.showWithoutActivating()
        let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 0)
        panel.setExpanded(true, maxHeight: 220)
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.isExpanded)
        var links: [URL] = []
        panel.onOpenAttachmentLinkRequested = { _, url in links.append(url) }

        let original = try XCTUnwrap(card.actionButtons.first { $0.toolTip == "첨부 링크 열기" })
        let point = rect(of: original, in: card).center
        try click(point, through: root, card: card, owner: original)
        XCTAssertEqual(links, [originalLink])
        links.removeAll()

        let pressed = try XCTUnwrap(hit(at: point, through: root, card: card))
        XCTAssertTrue(pressed === original || pressed.isDescendant(of: original))
        try pressed.mouseDown(with: mouse(.leftMouseDown, at: point, card: card))

        let newLink = try XCTUnwrap(URL(string: "https://example.com/replacement"))
        var group = panel.groupedNotifications
        let latestIndex = try XCTUnwrap(group.indices.last)
        group[latestIndex].attachment = NotificationAttachment(
            title: "Example attachment", text: nil, titleLink: newLink.absoluteString, colorHex: nil
        )
        panel.replaceBannerGroup(group, settings: settings, animatingArrival: false)
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.isExpanded)
        let replacement = try XCTUnwrap(card.actionButtons.first { $0.toolTip == "첨부 링크 열기" })
        XCTAssertTrue(rect(of: replacement, in: card).contains(point))

        try pressed.mouseUp(with: mouse(.leftMouseUp, at: point, card: card))
        XCTAssertEqual(links, [], "Interrupted expanded press must not open either URL")
        links.removeAll()
        try click(point, through: root, card: card, owner: replacement)
        XCTAssertEqual(links, [newLink])
    }

    func testRealPanelClickRegionsAtAllScales() throws {
        for scale in [70, 100, 160] {
            for withSummary in [false, true] {
                for media in Media.allCases {
                    try exercisePanel(scale: scale, withSummary: withSummary, media: media)
                }
            }
        }
    }

    private func exercisePanel(scale: Int, withSummary: Bool, media: Media) throws {
        let (panel, root, card, link) = try makePanel(scale: scale, withSummary: withSummary, media: media)
        defer { panel.close() }
        let context = "scale=\(scale) summary=\(withSummary) media=\(media)"
        var opened: [Bool] = []
        var links: [URL] = []
        panel.onActivateRequested = { _, option in opened.append(option) }
        panel.onOpenAttachmentLinkRequested = { _, url in links.append(url) }

        let attachment = try XCTUnwrap(card.attachmentBoxes.first)
        try click(rect(of: attachment, in: card).center, through: root, card: card, owner: attachment)
        XCTAssertEqual(links, [link], context)
        XCTAssertFalse(panel.isExpanded, context)

        let preview = firstView(BannerMediaPreviewView.self, in: card)
        let firstClick: NSPoint
        if media == .none {
            XCTAssertNil(preview, context)
            firstClick = NSPoint(x: 3, y: card.bounds.midY)
        } else {
            let preview = try XCTUnwrap(preview, context)
            XCTAssertNotNil(preview.image, context)
            firstClick = rect(of: preview, in: card).center
        }
        try click(firstClick, through: root, card: card, owner: card)
        XCTAssertTrue(panel.isExpanded, context)
        XCTAssertTrue(opened.isEmpty, context)
        root.layoutSubtreeIfNeeded()

        let list = try XCTUnwrap(card.messageList)
        let listRect = rect(of: list, in: card)
        let clip = list.contentView
        let viewport = rect(of: clip, in: card)
        let header = try XCTUnwrap(card.expansionHeader)
        let headerRect = rect(of: header, in: card)
        let bounds = card.bounds
        let headerBand = NSPoint(x: bounds.minX + 3, y: (headerRect.maxY + bounds.maxY) / 2)
        let headerGap = (listRect.maxY + headerRect.minY) / 2
        let footer = (bounds.minY + listRect.minY) / 2
        XCTAssertLessThan(listRect.maxY, headerRect.minY, context)
        XCTAssertLessThan(headerRect.maxY, bounds.maxY, context)
        let xs = [bounds.minX + 3, viewport.minX + 4, viewport.midX, bounds.maxX - 3]
        for y in [bounds.minY + 2, viewport.midY, headerGap] {
            for x in xs {
                let point = NSPoint(x: x, y: y)
                let count = opened.count
                try click(point, through: root, card: card, owner: card)
                XCTAssertEqual(opened.count, count + 1, "\(context) \(point)")
                XCTAssertEqual(opened.last, false, context)
                XCTAssertTrue(panel.isExpanded, context)
            }
        }
        try click(NSPoint(x: bounds.minX + 3, y: footer), through: root, card: card, owner: card)
        XCTAssertEqual(opened.count, 13, context)

        if withSummary {
            let document = try XCTUnwrap(list.documentView)
            clip.scroll(to: .zero)
            list.reflectScrolledClipView(clip)
            let summary = try XCTUnwrap(firstView(BannerSummaryView.self, in: document))
            let visibleSummary = rect(of: summary, in: card).intersection(viewport)
            XCTAssertFalse(visibleSummary.isEmpty, context)
            try click(visibleSummary.center, through: root, card: card, owner: card)
            XCTAssertEqual(opened.count, 14, context)
            XCTAssertTrue(panel.isExpanded, context)
        }

        let footerLink = try XCTUnwrap(card.actionButtons.first { $0.toolTip == "첨부 링크 열기" })
        let countBeforeLink = opened.count
        try click(rect(of: footerLink, in: card).center, through: root, card: card, owner: footerLink)
        XCTAssertEqual(links, [link, link], context)
        XCTAssertEqual(opened.count, countBeforeLink, context)
        XCTAssertTrue(panel.isExpanded, context)

        try click(headerBand, through: root, card: card, owner: card, flags: .option)
        XCTAssertEqual(opened.last, true, context)
        XCTAssertTrue(panel.isExpanded, context)
        try click(headerBand, through: root, card: card, owner: card)
        XCTAssertFalse(panel.isExpanded, context)
        XCTAssertEqual(opened.count, countBeforeLink + 1, context)
    }

    func testRealPanelPrivacyAndSyntheticVoiceOverClicksRequireExplicitActions() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: true, media: .sticker)
        defer { panel.close() }
        var opened: [Bool] = []
        panel.onActivateRequested = { _, option in opened.append(option) }
        let body = NSPoint(x: 4, y: 24)
        card.pointerSource = { _ in "com.apple.VoiceOver" }
        try click(body, through: root, card: card, owner: card)
        XCTAssertFalse(panel.isExpanded)
        XCTAssertTrue(opened.isEmpty)
        try performAction("메시지 \(card.messageCount)건 펼치기", on: card)
        XCTAssertTrue(panel.isExpanded)
        try click(body, through: root, card: card, owner: card, flags: .option)
        XCTAssertTrue(opened.isEmpty)
        try performAction("대화방 열기", on: card)
        XCTAssertEqual(opened, [false])

        panel.updateSettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0, privacyModeEnabled: true))
        root.layoutSubtreeIfNeeded()
        card.pointerSource = { _ in nil }
        XCTAssertFalse(panel.isExpanded)
        XCTAssertFalse(card.accessibilityCustomActions()?.contains { $0.name.hasSuffix("펼치기") } ?? false)
        XCTAssertEqual(panel.bodyTextForTesting, "새 알림")
        try click(body, through: root, card: card, owner: card)
        XCTAssertEqual(opened, [false])
        try click(body, through: root, card: card, owner: card, flags: .option)
        XCTAssertEqual(opened, [false, true])
    }

    func testRealPanelTakesDragsEverywhereButTheScrollbar() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: false, media: .photo)
        defer { panel.close() }
        var hidden = 0, dismissed = 0, opened = 0
        panel.onHideBannerStackRequested = { hidden += 1 }
        panel.onDismissRequested = { _ in dismissed += 1 }
        panel.onActivateRequested = { _, _ in opened += 1 }
        panel.setExpanded(true, maxHeight: 220)
        root.layoutSubtreeIfNeeded()
        let header = rect(of: try XCTUnwrap(card.expansionHeader), in: card)
        let headerBand = NSPoint(x: 3, y: header.midY)
        let headerPoint = NSPoint(x: header.minX + 3, y: header.midY)
        let list = try XCTUnwrap(card.messageList)
        let viewport = rect(of: list.contentView, in: card)
        for (count, point) in [headerBand, viewport.center, headerPoint].enumerated() {
            try drag(from: point, to: NSPoint(x: point.x, y: point.y + 30), through: root, card: card)
            XCTAssertEqual(hidden, count + 1, "\(point)")
        }
        try drag(from: viewport.center, to: NSPoint(x: viewport.midX - 64, y: viewport.midY), through: root, card: card)
        XCTAssertEqual(dismissed, 1)
        XCTAssertEqual(opened, 0)

        XCTAssertGreaterThan(list.contentHeight, list.contentView.bounds.height)
        list.scrollerStyle = .legacy
        list.autohidesScrollers = false
        list.tile()
        let scroller = try XCTUnwrap(list.verticalScroller)
        let scrollRect = rect(of: scroller, in: card)
        let inside = NSPoint(x: scrollRect.minX + 1, y: scrollRect.midY)
        let outside = NSPoint(x: scrollRect.minX - 1, y: scrollRect.midY)
        let hit = try XCTUnwrap(hit(at: inside, through: root, card: card))
        XCTAssertTrue(hit === scroller || hit.isDescendant(of: scroller))
        let pressTarget = try XCTUnwrap(self.hit(at: outside, through: root, card: card))
        XCTAssertTrue(pressTarget === card)
        // AppKit sends mouse-up to the view that received mouse-down. A short slip
        // into the scrollbar must not open the room or start native tracking.
        try pressTarget.mouseDown(with: mouse(.leftMouseDown, at: outside, card: card))
        try pressTarget.mouseUp(with: mouse(.leftMouseUp, at: inside, card: card))
        XCTAssertEqual(opened, 0)
        try click(outside, through: root, card: card, owner: card)
        XCTAssertEqual(opened, 1)
    }

    func testTrackpadSwipeStartingOnScrollbarDoesNotDismissBanner() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: false, media: .none)
        defer { panel.close() }
        panel.setExpanded(true, maxHeight: 220)
        root.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(card.messageList)
        XCTAssertGreaterThan(list.contentHeight, list.contentView.bounds.height)
        list.scrollerStyle = .legacy
        list.autohidesScrollers = false
        list.tile()
        let scroller = try XCTUnwrap(list.verticalScroller)
        let scrollbarPoint = rect(of: scroller, in: card).center
        let viewportPoint = rect(of: list.contentView, in: card).center
        let scrollbarHit = try XCTUnwrap(hit(at: scrollbarPoint, through: root, card: card))
        XCTAssertTrue(scrollbarHit === scroller || scrollbarHit.isDescendant(of: scroller))

        var dismissed = 0
        panel.onDismissRequested = { _ in dismissed += 1 }
        func swipe(at point: NSPoint, responder: NSView) throws {
            for (phase, delta): (CGScrollPhase, Int32) in [(.began, 0), (.changed, -80), (.ended, 0)] {
                let event = try scrollEvent(phase, dx: delta, at: point, card: card)
                XCTAssertEqual(event.scrollingDeltaX, CGFloat(delta))
                responder.scrollWheel(with: event)
            }
        }

        try MessageCopyMenuTests.withSilentHaptics {
            try swipe(at: viewportPoint, responder: list)
            XCTAssertEqual(dismissed, 1, "Horizontal gestures in the message viewport still dismiss")
            dismissed = 0
            try swipe(at: scrollbarPoint, responder: scrollbarHit)
            XCTAssertEqual(dismissed, 0, "A gesture beginning on the native scrollbar must not dismiss")
        }
    }

    func testTrackpadSwipeOverCloseButtonDismissesBanner() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: false, media: .photo)
        defer { panel.close() }
        var dismissed = 0
        panel.onDismissRequested = { _ in dismissed += 1 }
        let close = try XCTUnwrap(card.actionButtons.first { $0.toolTip?.hasPrefix("배너 닫기") == true })
        let start = rect(of: close, in: card).center
        let nativeHit = try XCTUnwrap(hit(at: start, through: root, card: card))
        XCTAssertTrue(nativeHit === close || nativeHit.isDescendant(of: close))

        let surface = NSPoint(x: card.bounds.midX, y: start.y)
        XCTAssertTrue(hit(at: surface, through: root, card: card) === card)
        func swipe(from point: NSPoint, finishingAt end: NSPoint) throws {
            let startEvent = try mouse(.leftMouseDown, at: point, card: card)
            let endEvent = try mouse(.leftMouseUp, at: end, card: card)
            card.trackSwipe(phase: .began, dx: 0, dy: 0, event: startEvent)
            card.trackSwipe(phase: .changed, dx: -64, dy: 0, event: endEvent)
            card.trackSwipe(phase: .ended, dx: 0, dy: 0, event: endEvent)
        }

        try MessageCopyMenuTests.withSilentHaptics {
            try swipe(from: surface, finishingAt: start)
            XCTAssertEqual(dismissed, 1, "A card-owned gesture may pass over a control")
            try swipe(from: start, finishingAt: surface)
            XCTAssertEqual(dismissed, 2, "Scrolling is not a press, so a control does not block it")
        }
        let beforePress = dismissed
        XCTAssertTrue(close.accessibilityPerformPress())
        XCTAssertEqual(dismissed - beforePress, 1, "The native close action remains available")
    }

    func testDragStartingOnAControlMovesTheBannerInsteadOfPressing() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: false, media: .none)
        defer { panel.close() }
        var hidden = 0, dismissed = 0, opened = 0
        panel.onHideBannerStackRequested = { hidden += 1 }
        panel.onDismissRequested = { _ in dismissed += 1 }
        panel.onActivateRequested = { _, _ in opened += 1 }
        panel.onOpenAttachmentLinkRequested = { _, _ in opened += 1 }
        root.layoutSubtreeIfNeeded()
        let close = try XCTUnwrap(card.actionButtons.first { $0.toolTip?.hasPrefix("배너 닫기") == true })
        let link = try XCTUnwrap(card.attachmentBoxes.first { !$0.isHiddenOrHasHiddenAncestor })
        try MessageCopyMenuTests.withSilentHaptics {
            for (index, control) in [close, link].enumerated() {
                let start = rect(of: control, in: card).center
                XCTAssertFalse(hit(at: start, through: root, card: card) === card)
                try drag(from: start, to: NSPoint(x: start.x, y: start.y + 24), through: root, card: card)
                XCTAssertEqual(hidden, index + 1)
                XCTAssertEqual(dismissed, 0, "A drag must not also press the control")
                // Returning to the start cancels the drag without pressing the control.
                let target = try XCTUnwrap(hit(at: start, through: root, card: card))
                try target.mouseDown(with: mouse(.leftMouseDown, at: start, card: card))
                try target.mouseDragged(with: mouse(.leftMouseDragged, at: NSPoint(x: start.x, y: start.y + 30), card: card))
                try target.mouseUp(with: mouse(.leftMouseUp, at: start, card: card))
                XCTAssertEqual([hidden, dismissed, opened], [index + 1, 0, 0])
            }
            let start = rect(of: link, in: card).center
            try drag(from: start, to: NSPoint(x: start.x - 64, y: start.y), through: root, card: card)
            XCTAssertEqual([dismissed, opened], [1, 0])
        }
        // A press that barely moves is still a press.
        let start = rect(of: close, in: card).center
        let target = try XCTUnwrap(hit(at: start, through: root, card: card))
        try target.mouseDown(with: mouse(.leftMouseDown, at: start, card: card))
        try target.mouseDragged(with: mouse(.leftMouseDragged, at: NSPoint(x: start.x + 2, y: start.y), card: card))
        try target.mouseUp(with: mouse(.leftMouseUp, at: NSPoint(x: start.x + 2, y: start.y), card: card))
        XCTAssertEqual(dismissed, 2)
    }

    func testPanelShowsWhichGestureWillCommitAndKeepsLiftDuringFade() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: false, media: .none)
        defer { panel.close() }
        card.motionInputProvider = { AccessibilityMotionInput(reduceMotion: false) }
        panel.onHideBannerStackRequested = { [weak panel] in panel?.markClosing() }
        panel.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        panel.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        let layer = try XCTUnwrap(card.layer)
        card.trackSwipe(phase: .began, dx: 0, dy: 18)
        CATransaction.flush()
        card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        let spring = try XCTUnwrap(layer.animation(forKey: "bannerSwipeSnap") as? CASpringAnimation)
        XCTAssertEqual(spring.keyPath, "transform.translation.y")
        XCTAssertTrue(layer.affineTransform().isIdentity)
        for dx: CGFloat in [-64, 64] {
            card.trackSwipe(phase: .began, dx: dx, dy: 0)
            XCTAssertEqual(card.gestureHintText, "놓으면 이 배너 닫기")
            card.trackSwipe(phase: .changed, dx: -dx / 2, dy: 0)
            XCTAssertNil(card.gestureHintText)
            card.trackSwipe(phase: .cancelled, dx: 0, dy: 0)
            XCTAssertTrue(layer.affineTransform().isIdentity)
        }
        card.trackSwipe(phase: .began, dx: 0, dy: 48)
        XCTAssertEqual(card.gestureHintText, "놓으면 모두 가리기")
        let lift = layer.affineTransform().ty
        XCTAssertGreaterThan(lift, 0)
        card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        XCTAssertNil(card.gestureHintText)
        XCTAssertEqual(layer.affineTransform().ty, lift)
        XCTAssertTrue(panel.ignoresMouseEvents)
    }

    func testTrackpadScrollsTheListUntilItsEndThenHides() throws {
        let (panel, root, card, _) = try makePanel(scale: 100, withSummary: false, media: .none)
        defer { panel.close() }
        var hidden = 0
        panel.onHideBannerStackRequested = { hidden += 1 }
        panel.setExpanded(true, maxHeight: 220)
        root.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(card.messageList)
        let end = list.contentHeight - list.contentView.bounds.height
        XCTAssertGreaterThan(end, 60)
        card.motionInputProvider = { AccessibilityMotionInput(reduceMotion: false) }
        let layer = try XCTUnwrap(card.layer)
        let point = rect(of: list.contentView, in: card).center
        for inverted in [true, false] {
            // Fingers moving up show later messages with natural scrolling, and earlier ones without it.
            let sign: Int32 = inverted ? -1 : 1
            let limit = inverted ? end : 0
            func swipe(_ up: Int32, then back: Int32 = 0, from offset: CGFloat) throws {
                list.contentView.scroll(to: NSPoint(x: 0, y: offset))
                for (phase, delta): (CGScrollPhase, Int32) in [(.began, 0), (.changed, up), (.changed, back), (.ended, 0)] {
                    let event = try scrollEvent(phase, dy: delta * sign, at: point, card: card)
                    card.trackSwipe(phase: event.phase, dx: 0, dy: event.scrollingDeltaY, event: event, inverted: inverted)
                    if phase == .changed {
                        XCTAssertEqual(layer.affineTransform().ty > 0, offset == limit && up > 0 && delta >= 0)
                    }
                }
                XCTAssertNil(card.gestureHintText)
            }
            hidden = 0
            try swipe(60, from: abs(limit - 40))
            XCTAssertEqual(hidden, 0, "The list still has messages to show")
            try swipe(47, from: limit)
            try swipe(-60, from: limit)
            try swipe(60, then: -80, from: limit)
            XCTAssertEqual(hidden, 0)
            try swipe(60, from: limit)
            XCTAssertEqual(hidden, 1)
        }
    }

    private func makePanel(scale: Int, withSummary: Bool, media: Media) throws -> (BannerPanel, NSView, BannerCardView, URL) {
        func message(_ index: Int, body: String) -> DoorayNotification {
            DoorayNotification(title: "Example room", subtitle: nil, body: body,
                               sender: nil, deliveredDate: Date(timeIntervalSince1970: Double(index)),
                               isTest: false, channelId: "region-test", channelSeq: Int64(index))
        }
        let text = String(repeating: "Review the sample message in this room. ", count: 8)
        let panel = BannerPanel(notification: message(1, body: text),
                                settings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, fontScalePercent: scale),
                                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
        for index in 2...6 { panel.coalesce(message(index, body: text)) }
        let link = try XCTUnwrap(URL(string: "https://example.com/attachment"))
        var item = message(7, body: media.body)
        item.mediaKind = media.kind
        let previewData = try media.png.map { try XCTUnwrap(Data(base64Encoded: $0)) }
        item.attachment = NotificationAttachment(title: "Example attachment", text: nil, titleLink: link.absoluteString,
                                                 colorHex: nil, previewData: previewData)
        panel.coalesce(item)
        if withSummary { panel.displaySummary(CardSummaryResult(text: "Review the example attachment.", actionTag: "확인")) }
        let root = try XCTUnwrap(panel.contentView)
        root.layoutSubtreeIfNeeded()
        let card = try XCTUnwrap(firstView(BannerCardView.self, in: root))
        card.pointerSource = { _ in nil }
        return (panel, root, card, link)
    }

    private func performAction(_ name: String, on card: BannerCardView) throws {
        let action = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == name })
        XCTAssertTrue(action.handler?() == true)
    }

    private func firstView<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T, !match.isHiddenOrHasHiddenAncestor { return match }
        return view.subviews.lazy.compactMap { self.firstView(type, in: $0) }.first
    }

    private func rect(of view: NSView, in card: BannerCardView) -> NSRect {
        card.convert(view.bounds, from: view)
    }

    private func hit(at point: NSPoint, through root: NSView, card: BannerCardView) -> NSView? {
        let rootPoint = root.convert(point, from: card)
        return root.hitTest(root.convert(rootPoint, to: root.superview))
    }

    private func click(_ point: NSPoint, through root: NSView, card: BannerCardView, owner: NSView,
                       flags: NSEvent.ModifierFlags = []) throws {
        let target = try XCTUnwrap(hit(at: point, through: root, card: card), "No hit at \(point)")
        XCTAssertTrue(target === owner || (owner !== card && target.isDescendant(of: owner)), "Wrong hit at \(point): \(target)")
        try target.mouseDown(with: mouse(.leftMouseDown, at: point, card: card, flags: flags))
        try target.mouseUp(with: mouse(.leftMouseUp, at: point, card: card, flags: flags))
    }

    private func scrollEvent(
        _ phase: CGScrollPhase, dx: Int32 = 0, dy: Int32 = 0, at point: NSPoint, card: BannerCardView
    ) throws -> NSEvent {
        let windowPoint = card.convert(point, to: nil)
        // These events are never posted. A windowless event reports a screen point,
        // so encode the desired window-local numbers in Quartz screen coordinates.
        // AppKit's screen transform can differ from the current main display after a display change.
        let origin = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0
        ))
        origin.location = .zero
        let screenHeight = try XCTUnwrap(NSEvent(cgEvent: origin)).locationInWindow.y
        let raw = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0
        ))
        raw.location = CGPoint(x: windowPoint.x, y: screenHeight - windowPoint.y)
        raw.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        let event = try XCTUnwrap(NSEvent(cgEvent: raw))
        XCTAssertEqual(event.phase, phase == .began ? .began : phase == .ended ? .ended : .changed)
        XCTAssertEqual(event.locationInWindow.x, windowPoint.x, accuracy: 1)
        XCTAssertEqual(event.locationInWindow.y, windowPoint.y, accuracy: 1)
        return event
    }

    private func drag(from start: NSPoint, to end: NSPoint, through root: NSView, card: BannerCardView) throws {
        let target = try XCTUnwrap(hit(at: start, through: root, card: card))
        try target.mouseDown(with: mouse(.leftMouseDown, at: start, card: card))
        try target.mouseDragged(with: mouse(.leftMouseDragged, at: end, card: card))
        try target.mouseUp(with: mouse(.leftMouseUp, at: end, card: card))
    }

    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, card: BannerCardView,
                       flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: card.convert(point, to: nil), modifierFlags: flags,
                                       timestamp: 0, windowNumber: try XCTUnwrap(card.window).windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
}

private extension NSRect {
    var center: NSPoint { NSPoint(x: midX, y: midY) }
}
