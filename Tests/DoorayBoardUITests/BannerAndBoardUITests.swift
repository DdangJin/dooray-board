import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class BannerAndBoardUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func collectSubviews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        var result: [T] = []
        for sub in root.subviews {
            if let match = sub as? T {
                result.append(match)
            }
            result.append(contentsOf: collectSubviews(ofType: type, in: sub))
        }
        return result
    }

    private func accessibilityDescendants(of node: any NSAccessibilityProtocol) -> [AnyObject] {
        NSAccessibility.unignoredChildren(from: node.accessibilityChildren() ?? []).flatMap { child in
            let descendants = (child as? any NSAccessibilityProtocol).map(accessibilityDescendants(of:)) ?? []
            return [child as AnyObject] + descendants
        }
    }

    private func relativeLuminance(of color: NSColor) -> CGFloat? {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        return 0.2126 * srgb.redComponent + 0.7152 * srgb.greenComponent + 0.0722 * srgb.blueComponent
    }

    private func makeMouseEvent(
        type: NSEvent.EventType,
        in window: NSWindow,
        at viewPoint: NSPoint,
        from view: NSView,
        optionPressed: Bool = false
    ) throws -> NSEvent {
        let winPt = view.convert(viewPoint, to: nil)
        let flags: NSEvent.ModifierFlags = optionPressed ? [.option] : []
        return try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: winPt,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
    }

    private func makeMouseUpEvent(in window: NSWindow, at viewPoint: NSPoint, from view: NSView, optionPressed: Bool = false) throws -> NSEvent {
        try makeMouseEvent(type: .leftMouseUp, in: window, at: viewPoint, from: view, optionPressed: optionPressed)
    }

    private func performClick(on view: NSView, in window: NSWindow, at viewPoint: NSPoint, optionPressed: Bool = false) throws {
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: window, at: viewPoint, from: view, optionPressed: optionPressed))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: window, at: viewPoint, from: view, optionPressed: optionPressed))
    }

    func testVoiceOverFallbackClickCannotOpenBannerButExplicitActionsStillWork() throws {
        let panel = BannerPanel(notification: DoorayNotification(
            title: "Example", subtitle: nil, body: "Message", deliveredDate: Date(), isTest: true
        ))
        defer { panel.close() }
        panel.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        panel.showWithoutActivating()
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        card.layoutSubtreeIfNeeded()
        var opened: [Bool] = []
        var closed = 0
        panel.onActivateRequested = { _, option in opened.append(option) }
        panel.onDismissRequested = { _ in closed += 1 }
        let icon = NSPoint(x: 33, y: card.bounds.height - 33)
        let body = NSPoint(x: card.bounds.midX, y: card.bounds.midY)
        card.pointerSource = { _ in "com.apple.VoiceOver" }
        try performClick(on: card, in: panel, at: icon)
        try performClick(on: card, in: panel, at: body, optionPressed: true)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(closed, 0)
        let open = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "대화방 열기" })
        XCTAssertTrue(open.handler?() == true)
        XCTAssertEqual(opened, [false])
        card.pointerSource = { _ in nil }
        try performClick(on: card, in: panel, at: icon, optionPressed: true)
        try performClick(on: card, in: panel, at: body)
        XCTAssertEqual(opened, [false, true, false])
        XCTAssertEqual(closed, 0)
    }

    func testBannerDragNeverOpensRoomEvenWhenReturningToOrigin() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let card = BannerCardView(frame: window.frame)
        window.contentView = card
        var opens = 0, closes = 0
        card.onActivate = { _ in opens += 1 }
        card.onDismiss = { closes += 1 }
        let start = NSPoint(x: 150, y: 40)
        for distance in [0, 30, -90] {
            card.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: window, at: start, from: card))
            card.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: window, at: NSPoint(x: 60, y: 40), from: card))
            let end = NSPoint(x: start.x + CGFloat(distance), y: start.y)
            card.mouseUp(with: try makeMouseUpEvent(in: window, at: end, from: card))
            XCTAssertEqual(opens, 0)
            XCTAssertEqual(closes, distance == -90 ? 1 : 0)
        }
        try performClick(on: card, in: window, at: start)
        XCTAssertEqual(opens, 1)
    }

    func testBannerSwipeCancellationDirectionAndOrphanEvents() {
        let card = BannerCardView(frame: NSRect(x: 0, y: 0, width: 360, height: 100))
        var closed = 0
        card.onDismiss = { closed += 1 }
        for (x, y, endX, phase) in [
            (100.0, 0.0, 0.0, NSEvent.Phase.cancelled),
            (63, 0, 0, .ended), (90, 0, -70, .ended), (1, 18, 100, .ended)
        ] {
            card.trackSwipe(phase: .began, dx: x, dy: y)
            card.trackSwipe(phase: phase, dx: endX, dy: 0)
            XCTAssertEqual(card.alphaValue, 1)
            XCTAssertEqual(closed, 0)
        }
        card.trackSwipe(phase: .changed, dx: 120, dy: 0)
        card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        XCTAssertEqual(closed, 0)
        card.motionInputProvider = { AccessibilityMotionInput(reduceMotion: true) }
        card.trackSwipe(phase: .began, dx: -64, dy: 1)
        XCTAssertEqual(card.layer?.affineTransform().tx ?? 0, 0)
        card.trackSwipe(phase: .ended, dx: 0, dy: 0)
        card.trackSwipe(phase: .ended, dx: -100, dy: 0)
        XCTAssertEqual(closed, 1)
        XCTAssertTrue(card.isAccessibilityElement())
    }

    func testInitialBannerFocusWaitsForActivationAndIsDeliveredOnce() throws {
        let coordinator = makeBannerCoordinator(settings: SettingsSnapshot(displayMode: .banner, toastDuration: 10))
        defer { coordinator.stop() }
        let note = DoorayNotification(title: "Example", subtitle: nil, body: "Message",
                                      deliveredDate: Date(), isTest: true)
        coordinator.apply([.showBanner(note)])
        XCTAssertNil(coordinator.takeBannerFocusTarget(applicationActive: true))
        let button = try XCTUnwrap(coordinator.beginBannerNavigation())
        XCTAssertNil(coordinator.takeBannerFocusTarget(applicationActive: false))
        XCTAssertNil(coordinator.bannerAccessibilityFocus)
        coordinator.bringBannersToFrontIfNeeded()
        XCTAssertEqual(coordinator.bannerReassertCountForTesting, 0)
        XCTAssertTrue(coordinator.takeBannerFocusTarget(applicationActive: true) === button)
        XCTAssertNil(coordinator.takeBannerFocusTarget(applicationActive: true))
        XCTAssertTrue(coordinator.bannerAccessibilityFocus === button)
        XCTAssertFalse(try XCTUnwrap(button.window).canBecomeKey)

        _ = coordinator.beginBannerNavigation()
        coordinator.endBannerNavigation()
        XCTAssertNil(coordinator.bannerAccessibilityFocus)
        XCTAssertNil(coordinator.takeBannerFocusTarget(applicationActive: true))
        XCTAssertTrue(try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first).hasDismissTimerForTesting)

        _ = coordinator.beginBannerNavigation()
        coordinator.apply([.dismissBanner(note.id)])
        let retired = try XCTUnwrap(coordinator.takeBannerFocusTarget(applicationActive: true))
        XCTAssertTrue(retired === button)
        XCTAssertEqual(retired.accessibilityLabel(), "알림이 사라졌습니다 · 탐색 끝내기")
        coordinator.setScreenLocked(true)
        XCTAssertNil(coordinator.bannerAccessibilityFocus)
        XCTAssertNil(coordinator.takeBannerFocusTarget(applicationActive: true))
    }

    func testVoiceOverCloseTargetSurvivesNewBannerAndNeverOpensRoom() throws {
        let coordinator = makeBannerCoordinator(settings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { coordinator.stop() }
        var opened = 0
        var dismissed: [String] = []
        coordinator.onBannerActivated = { _, _ in opened += 1 }
        coordinator.onBannerDismissed = { dismissed.append($0.title) }
        for id in 1...2 {
            let message = DoorayNotification(
                title: "Example \(id)", subtitle: nil, body: "Message",
                sender: nil, cleanBody: "Message", deliveredDate: Date(), isTest: true
            )
            coordinator.apply([.showBanner(message)])
        }
        let target = try XCTUnwrap(coordinator.beginBannerNavigation())
        let panel = try XCTUnwrap(target.window as? BannerPanel)
        let initialFrame = panel.frame
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        XCTAssertFalse(card.accessibilityPerformPress())
        XCTAssertTrue(card.accessibilityCustomActions()?.contains { $0.name == "대화방 열기" } == true)
        coordinator.apply([.showBanner(DoorayNotification(
            title: "Another", subtitle: nil, body: "New",
            sender: nil, cleanBody: "New", deliveredDate: Date(), isTest: true
        ))])
        let pending = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.last)
        coordinator.bringBannersToFrontIfNeeded()
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(panel.frame, initialFrame)
        XCTAssertFalse(pending.isVisible)
        XCTAssertTrue(target.accessibilityPerformPress())
        XCTAssertTrue(pending.isVisible)
        XCTAssertEqual(dismissed, ["Example 2"])
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(coordinator.activeBannerPanelsForTesting.map(\.notification.title), ["Example 1", "Another"])
        XCTAssertFalse(target.isEnabled)
    }

    func testLeavingBannerNavigationShowsOnlyPendingUnreadBanners() throws {
        let coordinator = makeBannerCoordinator(settings: SettingsSnapshot(displayMode: .banner, toastDuration: 10))
        defer { coordinator.stop() }
        let notes = (1...3).map { id in
            DoorayNotification(title: "Room \(id)", subtitle: nil,
                               body: "Message", deliveredDate: Date(), isTest: true)
        }
        coordinator.apply([.showBanner(notes[0])])
        _ = try XCTUnwrap(coordinator.beginBannerNavigation())
        coordinator.apply([.showBanner(notes[1]), .showBanner(notes[2]), .dismissBanner(notes[1].id)])
        let pending = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.last)
        XCTAssertFalse(pending.isVisible)
        XCTAssertFalse(pending.hasDismissTimerForTesting)
        coordinator.endBannerNavigation()
        XCTAssertTrue(pending.hasDismissTimerForTesting)
        XCTAssertEqual(coordinator.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.title), ["Room 1", "Room 3"])
    }

    func testOlderBannerRetainsItsOwnVoiceOverActionWhenRead() throws {
        let coordinator = makeBannerCoordinator(settings: SettingsSnapshot(displayMode: .banner, toastDuration: 10))
        defer { coordinator.stop() }
        let notes = (1...3).map { id in
            DoorayNotification(title: "Room \(id)", subtitle: nil, body: "Message",
                               deliveredDate: Date(), isTest: false, channelId: String(id), channelSeq: Int64(id))
        }
        coordinator.apply([.showBanner(notes[0]), .showBanner(notes[1])])
        let latest = try XCTUnwrap(coordinator.beginBannerNavigation())
        let older = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
        let card = try XCTUnwrap(older.contentView as? BannerCardView)
        let button = try XCTUnwrap(card.actionButtons.last as? PillActionButton)
        let origin = older.frame
        XCTAssertFalse(older.hasDismissTimerForTesting)
        coordinator.apply([.showBanner(notes[2]), .dismissBanner(notes[0].id)])
        coordinator.relayoutIfNeeded()
        XCTAssertEqual(older.frame, origin)
        XCTAssertTrue(older.isVisible)
        XCTAssertEqual(older.accessibilityActionsForTesting, ["탐색 끝내기"])
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertFalse(older.isVisible)
        XCTAssertTrue(latest.isEnabled)
        XCTAssertEqual(coordinator.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.channelSeq), [2, 3])
        XCTAssertTrue(coordinator.activeBannerPanelsForTesting.allSatisfy(\.hasDismissTimerForTesting))
    }

    func testNavigationRemovalHandlesPartialReadsResignationAndTeardown() throws {
        for teardown in ["resign", "lock", "stop", "clear"] {
            let coordinator = makeBannerCoordinator(settings: SettingsSnapshot(displayMode: .banner, toastDuration: 10))
            defer { coordinator.stop() }
            let notes = (Int64(1)...3).map { id -> DoorayNotification in
                let (title, channelID) = id < 3 ? ("Group", "1") : ("Next", "2")
                return DoorayNotification(title: title, subtitle: nil, body: "Text \(id)",
                                          deliveredDate: Date(), isTest: false, channelId: channelID, channelSeq: id)
            }
            coordinator.apply([.showBanner(notes[0]), .showBanner(notes[1])])
            let target = try XCTUnwrap(coordinator.beginBannerNavigation())
            let window = try XCTUnwrap(target.window as? BannerPanel)
            coordinator.apply([.showBanner(notes[2]), .dismissBanner(notes[0].id)])
            XCTAssertTrue(window.contentView is BannerCardView)
            XCTAssertEqual(window.groupedNotifications.map(\.id), [notes[1].id])
            coordinator.apply([.dismissBanner(notes[1].id), .dismissBanner(notes[1].id), .updateBanner(notes[1])])
            XCTAssertEqual(window.accessibilityActionsForTesting, ["탐색 끝내기"])
            XCTAssertEqual(coordinator.activeBannerCount, 1)
            switch teardown {
            case "resign": coordinator.endBannerNavigation()
            case "lock": coordinator.setScreenLocked(true)
            case "stop": coordinator.stop()
            default: coordinator.apply([.dismissAllBanners])
            }
            XCTAssertFalse(window.isVisible)
            XCTAssertFalse(target.accessibilityPerformPress())
            XCTAssertEqual(coordinator.activeBannerCount, teardown == "resign" ? 1 : 0)
            if teardown == "resign" {
                XCTAssertTrue(try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first).isVisible)
            }
        }
    }

    func testVoiceOverHitsBannerButtonInsteadOfItsSymbol() throws {
        let panel = BannerPanel(notification: DoorayNotification(
            title: "Example", subtitle: nil, body: "Message",
            sender: nil, cleanBody: "Message", deliveredDate: Date(), isTest: true
        ))
        defer { panel.close() }
        panel.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        panel.showWithoutActivating()
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        card.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }
            .first { $0.leadingSymbolNameForTesting == "xmark" })
        let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
        let point = panel.convertPoint(toScreen: button.convert(center, to: nil))
        let hit = try XCTUnwrap(panel.accessibilityHitTest(point))
        XCTAssertTrue(hit as? PillActionButton === button, "Hit \(type(of: hit)) at \(point), button \(button.frame)")
        XCTAssertEqual(panel.accessibilitySubrole(), .standardWindow)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.canBecomeKey)
        var dismissed = false
        panel.onDismissRequested = { _ in dismissed = true }
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertTrue(dismissed)
    }

    func testBannerPanelNonActivatingAccessibilityAndLightModeLuminance() throws {
        let httpAtt = NotificationAttachment(
            title: "플랫폼개발팀/412: 릴리즈 체크리스트",
            text: "첨부 본문 미리보기",
            titleLink: "https://example.dooray.com/project/tasks/412",
            colorHex: "#ff9f0a"
        )
        var aquaFailure = false
        let aqua = try XCTUnwrap(NSAppearance(named: .aqua))
        aqua.performAsCurrentDrawingAppearance {
            let bannerPanel = BannerPanel(
                notification: DoorayNotification(
                    title: "Dooray! News",
                    subtitle: nil,
                    body: "박리드: 배너 라이트모드 본문 테스트",
                    sender: "박리드",
                    cleanBody: "배너 라이트모드 본문 테스트",
                    deliveredDate: Date(),
                    isTest: true,
                    attachment: httpAtt
                ),
                settings: SettingsSnapshot()
            )
            defer {
                bannerPanel.markClosing()
                bannerPanel.close()
            }

            XCTAssertTrue(bannerPanel.styleMask.contains(.nonactivatingPanel))
            XCTAssertTrue(!bannerPanel.canBecomeKey && !bannerPanel.canBecomeMain)
            XCTAssertEqual(bannerPanel.appearance?.name, .darkAqua)

            if let root = bannerPanel.contentView {
                XCTAssertTrue(root is BannerCardView)
                XCTAssertTrue(root.isAccessibilityElement())
                XCTAssertTrue(root.accessibilityCustomActions()?.contains { $0.name == "닫기" } == true)
                XCTAssertEqual(root.accessibilityRole(), .group)
                XCTAssertTrue((root.accessibilityLabel() ?? "").contains("Dooray! News"))

                for field in collectSubviews(ofType: NSTextField.self, in: root) {
                    let attr = field.attributedStringValue
                    if attr.string.contains("배너 라이트모드 본문 테스트") || attr.string.contains("첨부") || attr.string.contains("릴리즈 체크리스트") {
                        if let fg = attr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor,
                           let lum = relativeLuminance(of: fg),
                           lum < 0.45 {
                            aquaFailure = true
                        }
                    }
                }
            } else {
                XCTFail("BannerPanel contentView should exist")
            }
        }
        XCTAssertFalse(aquaFailure, "BannerPanel body & attachment text must keep luminance >= 0.45 in Light Mode")
    }

    // PARITY_MATRIX §1.7 L505-507: Numeric-only PillActionButton VoiceOver preference
    func testNumericOnlyPillActionButtonPrefersToolTipForVoiceOver() {
        let numBtn = PillActionButton(
            title: "3",
            leadingSymbol: "gearshape.fill",
            toolTip: "필터 · 숨긴 대화방(3) · 표시 방식 설정"
        )
        XCTAssertTrue(numBtn.acceptsFirstMouse(for: nil))
        XCTAssertTrue(numBtn.isAccessibilityElement())
        XCTAssertEqual(numBtn.accessibilityRole(), .button)
        XCTAssertTrue((numBtn.accessibilityLabel() ?? "").contains("숨긴 대화방(3)"))
    }

    // PARITY_MATRIX §1.7 L526-532: BoardCardView & BotTickerBarView accessibility containers
    func testBoardCardViewAndBotTickerBarViewAccessibility() throws {
        let httpAtt = NotificationAttachment(
            title: "빌드 성공",
            text: "main 브랜치 통과",
            titleLink: "https://example.dooray.com/builds/1",
            colorHex: "#30d158"
        )
        let botSample = ChannelCard(
            channelId: "4001",
            title: "GitHub Actions",
            messages: [
                DoorayNotification(
                    title: "GitHub Actions",
                    subtitle: nil,
                    body: "GitHub Bot: build passed",
                    sender: "GitHub Bot",
                    cleanBody: "build passed",
                    priority: .bot,
                    deliveredDate: Date(),
                    isTest: true,
                    channelId: "4001",
                    attachment: httpAtt
                ),
            ]
        )
        var roomActivations: [Bool] = []
        var cardDismissals = 0
        let cardView = BoardCardView(
            frame: NSRect(x: 12, y: 60, width: 420, height: 220),
            card: botSample,
            isHighlighted: true,
            scale: .medium,
            onActivate: { roomActivations.append($0) },
            onDismiss: { cardDismissals += 1 },
            onMute: { _ in },
            onTogglePin: {},
            onSnooze: { _ in },
            onOpenAttachmentLink: { _ in }
        )
        var tickerAnchor: NSView?
        var tickerDismissals = 0
        let tickerView = BotTickerBarView(
            frame: NSRect(x: 12, y: 12, width: 420, height: 38),
            botCards: [botSample],
            onActivate: { tickerAnchor = $0 },
            onDismissAll: { tickerDismissals += 1 }
        )
        let panel = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 460, height: 300))
        defer { panel.close() }
        panel.contentView?.addSubview(cardView)
        panel.contentView?.addSubview(tickerView)
        panel.contentView?.layoutSubtreeIfNeeded()

        XCTAssertTrue(cardView.acceptsFirstMouse(for: nil))
        XCTAssertTrue(tickerView.acceptsFirstMouse(for: nil))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(cardView.acceptsFirstResponder)
        XCTAssertFalse(tickerView.acceptsFirstResponder)

        let nodes = accessibilityDescendants(of: panel)
        let cardControls = cardView.actionButtonsForTesting
        XCTAssertFalse(cardControls.isEmpty)
        for button in cardControls {
            XCTAssertTrue(nodes.contains { $0 === button }, "Missing card control: \(button.toolTip ?? "")")
        }
        let tickerClose = try XCTUnwrap(nodes.first { $0 === tickerView.closeButtonForTesting } as? PillActionButton)
        XCTAssertTrue(tickerClose.accessibilityPerformPress())
        XCTAssertEqual(tickerDismissals, 1)
        XCTAssertNil(tickerAnchor, "Clearing the ticker must not open it")

        let card = nodes.first { $0 === cardView } as? BoardCardView
        let ticker = nodes.first { $0 === tickerView } as? BotTickerBarView
        XCTAssertNotNil(card, "The board card is absent from the window's accessibility tree")
        XCTAssertNotNil(ticker, "The bot ticker is absent from the window's accessibility tree")
        if let card {
            XCTAssertEqual(card.accessibilityRole(), .group)
            XCTAssertTrue((card.accessibilityLabel() ?? "").contains("GitHub Actions"))
            let actions = card.accessibilityCustomActions() ?? []
            let open = try XCTUnwrap(actions.first { $0.name == "대화방 열기" })
            XCTAssertEqual(open.handler?(), true)
            XCTAssertEqual(roomActivations, [false])
            let dismiss = try XCTUnwrap(actions.first { $0.name == "확인 처리" })
            XCTAssertEqual(dismiss.handler?(), true)
            XCTAssertEqual(cardDismissals, 1)
            XCTAssertEqual(roomActivations, [false], "Dismissing the card must not open it")
        }
        if let ticker {
            XCTAssertEqual(ticker.accessibilityRole(), .group)
            XCTAssertTrue(ticker.isAccessibilitySelectorAllowed(#selector(NSView.accessibilityPerformPress)))
            XCTAssertTrue(ticker.accessibilityPerformPress())
            XCTAssertTrue(tickerAnchor === ticker)
            XCTAssertEqual(tickerDismissals, 1, "Opening the ticker must not clear it")
        }
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertFalse(panel.isMainWindow)
    }

    // PARITY_MATRIX §1.7 L554-561: Narrow & Portrait DedicatedBoardPanel header non-overlap & Bot Ticker menu
    func testDedicatedBoardPanelNarrowAndPortraitHeaderAndBotMenu() {
        let httpAtt = NotificationAttachment(
            title: "릴리즈 노트",
            text: nil,
            titleLink: "https://example.dooray.com/releases/1",
            colorHex: nil
        )
        let botSample = ChannelCard(
            channelId: "4001",
            title: "GitHub Actions",
            messages: [
                DoorayNotification(
                    title: "GitHub Actions",
                    subtitle: nil,
                    body: "build passed",
                    priority: .bot,
                    deliveredDate: Date(),
                    isTest: true,
                    channelId: "4001",
                    attachment: httpAtt
                ),
            ]
        )
        let allCards = [
            ChannelCard(
                channelId: "1",
                title: "프로덕션 배포방",
                messages: [
                    DoorayNotification(
                        title: "프로덕션 배포방",
                        subtitle: nil,
                        body: "@김개발 확인 요청",
                        priority: .mention,
                        deliveredDate: Date(),
                        isTest: true,
                        channelId: "1"
                    ),
                ],
                isPinned: true
            ),
            botSample,
        ]
        let settings = SettingsSnapshot(
            filterMode: .dmAndMentionOnly,
            hiddenChannelIds: [uiRoomRuleKey("11"), uiRoomRuleKey("12")],
            isPaused: true
        )
        let snapshot = BoardSnapshot(
            cards: allCards,
            snoozedCards: [SnoozedCard(card: ChannelCard(channelId: "99", title: "기획팀", messages: []), wakeAt: Date().addingTimeInterval(900))],
            dismissedHistory: [ChannelCard(channelId: "88", title: "이디자인", messages: [])],
            connectionStatus: .signedOut
        )

        for size in [NSSize(width: 960, height: 540), NSSize(width: 720, height: 1280)] {
            let board = DedicatedBoardPanel(
                frame: NSRect(origin: NSPoint(x: -5000, y: -5000), size: size),
                settings: settings
            )
            board.update(
                snapshot: snapshot,
                settings: settings,
                highlightedCardId: nil,
                pulseHighPriority: false
            )
            board.contentView?.layoutSubtreeIfNeeded()

            let leftRect = board.headerLeftFrameForTesting
            let rightRect = board.headerRightFrameForTesting
            XCTAssertGreaterThan(leftRect.width, 0)
            XCTAssertGreaterThan(rightRect.width, 0)
            XCTAssertLessThanOrEqual(
                leftRect.maxX,
                rightRect.minX + 0.5,
                "Header stacks overlapped at \(Int(size.width))x\(Int(size.height))"
            )
            XCTAssertTrue(!board.canBecomeKey && !board.canBecomeMain)
            XCTAssertEqual(board.appearance?.name, .darkAqua)
            XCTAssertEqual(board.botTickerFrameForTesting?.origin.y, 16)

            let botMenu = board.botTickerMenuForTesting(for: [botSample])
            let firstItem = botMenu.items.first
            XCTAssertNotNil(firstItem?.action)
            XCTAssertNil(firstItem?.submenu)
            XCTAssertTrue(botMenu.items.contains(where: { $0.title.contains("개별 관리") && $0.submenu != nil }))

            board.close()
        }
    }

    // PARITY_MATRIX §1.6 L458 + §2.2: OverlayCoordinator banner wake, bottomRight upward stacking, screen lock, sharingType
    func testOverlayCoordinatorBannerWakeAndScreenLockAndSharingType() throws {
        let now = Date()
        var bannerSettings = SettingsSnapshot(
            displayMode: .banner,
            bannerPosition: .bottomRight,
            hideFromScreenSharing: true
        )
        let screenDescriptor = DisplayDescriptor(
            displayId: 1,
            name: "TestDisplay",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
            isPrimary: true
        )
        var playedSound = 0
        var executedActions: [ActivationAction] = []

        let coordinator = OverlayCoordinator(
            displaysProvider: { [screenDescriptor] },
            settingsProvider: { bannerSettings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            onActivationAction: {
                executedActions.append($0)
                return true
            },
            onPlayHighPrioritySound: { playedSound += 1 }
        )
        defer { coordinator.stop() }

        let wokenNotif = DoorayNotification(
            title: "기획팀",
            subtitle: nil,
            body: "검토 완료",
            priority: .dm,
            deliveredDate: now,
            isTest: true,
            channelId: "3003"
        )
        let secondNotif = DoorayNotification(
            title: "개발팀",
            subtitle: nil,
            body: "배포 완료",
            priority: .group,
            deliveredDate: now,
            isTest: true,
            channelId: "3004"
        )

        coordinator.apply([.showBanner(wokenNotif), .playHighPrioritySound])
        XCTAssertEqual(coordinator.activeBannerCount, 1)
        XCTAssertEqual(playedSound, 1)
        let firstBanner = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
        XCTAssertEqual(firstBanner.level, BannerPanel.alwaysOnTopLevel)
        XCTAssertGreaterThan(firstBanner.level.rawValue, NSWindow.Level.statusBar.rawValue)
        XCTAssertLessThan(firstBanner.level.rawValue, Int(CGWindowLevelForKey(.statusWindow)) + 2)
        XCTAssertFalse(firstBanner.canHide)
        XCTAssertFalse(firstBanner.hidesOnDeactivate)
        XCTAssertFalse(firstBanner.canBecomeKey)
        XCTAssertFalse(firstBanner.canBecomeMain)
        XCTAssertTrue(firstBanner.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(firstBanner.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertEqual(firstBanner.sharingType, NSWindow.SharingType.none)

        coordinator.apply([.showBanner(secondNotif)])
        XCTAssertEqual(coordinator.activeBannerCount, 2)
        let panels = coordinator.activeBannerPanelsForTesting
        // Newest banner (index 1) is anchored near bottom edge of visibleFrame; older banner (index 0) sits above it
        XCTAssertGreaterThan(panels[0].frame.minY, panels[1].frame.maxY)
        XCTAssertEqual(panels[1].frame.minY, CGFloat(screenDescriptor.visibleFrame.y) + 16, accuracy: 0.5)

        coordinator.setScreenLocked(true)
        XCTAssertEqual(coordinator.activeBannerCount, 0)

        // DedicatedBoard mode renders when unlocked and hides when locked
        bannerSettings.displayMode = .dedicatedBoard
        let card = ChannelCard(channelId: "3003", title: "기획팀", messages: [wokenNotif])
        let boardSnapshot = BoardSnapshot(cards: [card], displayMode: .dedicatedBoard)
        coordinator.apply([.renderBoard(boardSnapshot)])
        XCTAssertNil(coordinator.boardPanelForTesting)

        coordinator.setScreenLocked(false)
        XCTAssertNotNil(coordinator.boardPanelForTesting)
        XCTAssertEqual(coordinator.boardPanelForTesting?.frame, NSRect(x: -5000, y: -5000, width: 1280, height: 800))
        XCTAssertEqual(coordinator.boardPanelForTesting?.sharingType, NSWindow.SharingType.none)
        XCTAssertEqual(coordinator.boardPanelForTesting?.level, NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1))

        coordinator.apply([.executeActivation(.activateMessenger)])
        XCTAssertEqual(executedActions, [.activateMessenger])
    }

    func testOverlayCoordinatorBringBannersToFrontIfNeededRestoresLevelAndSkipsWhenLockedOrEmpty() throws {
        let now = Date()
        let bannerSettings = SettingsSnapshot(displayMode: .banner, bannerPosition: .topRight)
        let screenDescriptor = DisplayDescriptor(
            displayId: 1,
            name: "TestDisplay",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
            isPrimary: true
        )
        let coordinator = OverlayCoordinator(
            displaysProvider: { [screenDescriptor] },
            settingsProvider: { bannerSettings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { coordinator.stop() }

        // No-op when there are no active banners
        coordinator.bringBannersToFrontIfNeeded()
        XCTAssertEqual(coordinator.bannerReassertCountForTesting, 0)

        let notif = DoorayNotification(
            title: "기획팀",
            subtitle: nil,
            body: "항상 위 확인",
            priority: .dm,
            deliveredDate: now,
            isTest: true,
            channelId: "3051"
        )
        coordinator.apply([.showBanner(notif)])
        let banner = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
        banner.level = .normal
        XCTAssertEqual(banner.level, .normal)

        coordinator.bringBannersToFrontIfNeeded()
        XCTAssertEqual(coordinator.bannerReassertCountForTesting, 1)
        XCTAssertEqual(banner.level, BannerPanel.alwaysOnTopLevel)

        // Screen lock clears banners and suppresses bringBannersToFrontIfNeeded
        coordinator.setScreenLocked(true)
        coordinator.bringBannersToFrontIfNeeded()
        XCTAssertEqual(coordinator.bannerReassertCountForTesting, 1)
    }

    func testBoardCardDragInsideBodyDoesNotOpenRoom() throws {
        let card = ChannelCard(
            channelId: "501", title: "플랫폼팀",
            messages: [DoorayNotification(
                title: "플랫폼팀", subtitle: nil, body: "배포 확인 요청", sender: "김개발",
                cleanBody: "배포 확인 요청", priority: .mention, deliveredDate: Date(),
                isTest: true, channelId: "501"
            )]
        )
        let panel = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 520, height: 300))
        defer { panel.close() }
        var activations: [Bool] = []
        let view = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 300), card: card, isHighlighted: true, scale: .large,
            onActivate: { activations.append($0) }, onDismiss: {}, onMute: { _ in }, onTogglePin: {},
            onSnooze: { _ in }, onOpenAttachmentLink: { _ in }
        )
        panel.contentView = view
        view.layoutSubtreeIfNeeded()
        let start = NSPoint(x: 40, y: 150)
        let end = NSPoint(x: 120, y: 150)
        try performClick(on: view, in: panel, at: start)
        try performClick(on: view, in: panel, at: end, optionPressed: true)
        XCTAssertEqual(activations, [false, true], "both endpoints are ordinary room click targets")

        for release in [end, start] {
            activations.removeAll()
            view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: panel, at: start, from: view))
            view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: panel, at: end, from: view))
            view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: panel, at: release, from: view))
            XCTAssertEqual(activations, [], "A drag must not activate, even if it returns to the start")
        }
        activations.removeAll()
        let nearby = NSPoint(x: start.x + 2, y: start.y + 2)
        view.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: panel, at: start, from: view))
        view.mouseDragged(with: try makeMouseEvent(type: .leftMouseDragged, in: panel, at: nearby, from: view))
        view.mouseUp(with: try makeMouseEvent(type: .leftMouseUp, in: panel, at: nearby, from: view))
        XCTAssertEqual(activations, [false], "Small pointer jitter still counts as a click")
    }

    // §2.2: BoardCardView action button bounds guard before onActivate + snooze options provider + attachment click
    func testBoardCardViewActionButtonsBlockOnActivateAndSnoozeProviderWorks() throws {
        var activatedOption: Bool?
        var dismissed = false
        var muted: RoomRuleTarget?
        var toggledPin = false
        var openedURL: URL?

        let link = try XCTUnwrap(URL(string: "https://example.dooray.com/issues/99"))
        let card = ChannelCard(
            channelId: "501",
            title: "플랫폼팀",
            messages: [
                DoorayNotification(
                    title: "플랫폼팀",
                    subtitle: nil,
                    body: "배포 확인 요청",
                    sender: "김개발",
                    cleanBody: "배포 확인 요청",
                    priority: .mention,
                    deliveredDate: Date(),
                    isTest: false,
                    channelId: "501",
                    attachment: NotificationAttachment(title: "이슈 #99", text: "상세 내용", titleLink: link.absoluteString, colorHex: "#0a84ff")
                ).withUIRoomRuleAccount(),
            ]
        )

        let panel = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 520, height: 300))
        defer { panel.close() }

        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 300),
            card: card,
            isHighlighted: true,
            scale: .large,
            snoozeOptionsProvider: { [("오늘 오후 2시 (14:00)", Date(timeIntervalSince1970: 3600))] },
            onActivate: { activatedOption = $0 },
            onDismiss: { dismissed = true },
            onMute: { muted = $0 },
            onTogglePin: { toggledPin = true },
            onSnooze: { _ in },
            onOpenAttachmentLink: { openedURL = $0 }
        )
        panel.contentView = cardView
        cardView.layoutSubtreeIfNeeded()

        for btn in cardView.actionButtonsForTesting {
            let centerInCard = cardView.convert(NSPoint(x: btn.bounds.midX, y: btn.bounds.midY), from: btn)
            let event = try makeMouseUpEvent(in: panel, at: centerInCard, from: cardView)
            cardView.mouseUp(with: event)
            XCTAssertNil(activatedOption, "Clicking inside action button must NOT trigger onActivate")
        }

        // Click on card body triggers onActivate(optionPressed)
        try performClick(on: cardView, in: panel, at: NSPoint(x: 40, y: 150), optionPressed: true)
        XCTAssertEqual(activatedOption, true)

        // Contextual snooze menu includes injected option
        let snoozeMenu = cardView.buildSnoozeMenuForTesting()
        XCTAssertTrue(snoozeMenu.items.contains(where: { $0.title == "오늘 오후 2시 (14:00)" }))

        // Attachment box acceptsFirstMouse and fires onOpenAttachmentLink
        let attBox = try XCTUnwrap(collectSubviews(ofType: ClickableAttachmentBox.self, in: cardView).first)
        XCTAssertTrue(attBox.acceptsFirstMouse(for: nil))
        try performClick(on: attBox, in: panel, at: NSPoint(x: attBox.bounds.midX, y: attBox.bounds.midY))
        XCTAssertEqual(openedURL, link)

        // Individual button taps work (skip snoozeButton which runs modal NSMenu.popUp)
        let copied = try MessageCopyMenuTests.copiedText {
            for btn in cardView.actionButtonsForTesting where btn.toolTip != "나중에 다시 보기 (카드 임시 보류)" {
                try performClick(on: btn, in: panel, at: NSPoint(x: btn.bounds.midX, y: btn.bounds.midY))
            }
        }
        XCTAssertEqual(copied, link.absoluteString)
        XCTAssertTrue(dismissed)
        XCTAssertEqual(muted, uiRoomRuleTarget("501"))
        XCTAssertTrue(toggledPin)
    }

    // §2.2: Clock timer suspension on display sleep and cleanup on close
    func testDedicatedBoardPanelClockReschedulesEachMinuteAndAfterDisplayWake() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let ten = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 10)))
        var now = ten
        let board = DedicatedBoardPanel(
            frame: NSRect(x: screen.visibleFrame.minX, y: screen.visibleFrame.minY, width: 900, height: 540),
            nowProvider: { now },
            calendar: calendar
        )
        defer { board.close() }
        board.setOcclusionVisible(true)
        let standby = try XCTUnwrap(board.standbyViewForTesting)
        func displayedTimes() -> [String] {
            [standby.clockViewForTesting.accessibilityValue() as? String].compactMap { $0 }
        }

        XCTAssertTrue(displayedTimes().contains("10:00"))
        XCTAssertTrue(board.isClockTimerRunningForTesting)
        now = ten.addingTimeInterval(60)
        board.fireClockTimerForTesting()
        XCTAssertTrue(displayedTimes().contains("10:01"))
        XCTAssertTrue(board.isClockTimerRunningForTesting)
        now = ten.addingTimeInterval(120)
        board.fireClockTimerForTesting()
        XCTAssertTrue(displayedTimes().contains("10:02"))

        board.setDisplaySleeping(true)
        XCTAssertFalse(board.isClockTimerRunningForTesting)
        now = ten.addingTimeInterval(180)
        board.fireClockTimerForTesting()
        XCTAssertTrue(displayedTimes().contains("10:02"))
        board.setDisplaySleeping(false)
        XCTAssertTrue(displayedTimes().contains("10:03"))
        XCTAssertTrue(board.isClockTimerRunningForTesting)
        board.setOcclusionVisible(false)
        XCTAssertFalse(board.isClockTimerRunningForTesting)
    }

    func testOpenThreadUndoToastMasksOnEveryPrivacyUpdateAndKeepsOriginalTarget() {
        let thread = ThreadIdentity(channelId: "874", parentRoom: "개발팀", topic: "운영 안건")
        let title = "\(thread.parentRoom) | \(thread.topic)"
        let note = DoorayNotification(title: title, subtitle: nil, body: "메시지",
                                      deliveredDate: Date(timeIntervalSince1970: 1_800_000_000), isTest: false,
                                      channelId: thread.channelId, thread: thread, channelSeq: 1).withUIRoomRuleAccount()
        let card = ChannelCard(channelId: "874", title: title, messages: [note])
        let snapshot = BoardSnapshot(cards: [card])
        let open = SettingsSnapshot()
        let masked = SettingsSnapshot(privacyModeEnabled: true)
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1000, height: 600),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { board.close() }
        var restored: [RoomRuleTarget] = []
        board.onChannelUnmute = { restored.append($0) }
        let applySettings: [(SettingsSnapshot) -> Void] = [
            { board.update(snapshot: snapshot, settings: $0) },
            { board.refreshAppearance(settings: $0) },
            { board.refreshPauseState(settings: $0) },
        ]
        for apply in applySettings {
            board.update(snapshot: snapshot, settings: open)
            board.triggerCardActionForTesting(.mute, cardId: card.id)
            XCTAssertTrue(board.undoToastMessageForTesting.contains(title))
            board.setUndoToastHoveredForTesting(true)
            apply(masked)
            XCTAssertEqual(board.undoToastMessageForTesting, "'개발팀' 숨김 처리했습니다")
            XCTAssertFalse(board.hasScheduledUndoDismissForTesting)
            apply(open)
            XCTAssertEqual(board.undoToastMessageForTesting, "'개발팀' 숨김 처리했습니다")
            board.triggerUndoToastTapForTesting()
            XCTAssertEqual(board.undoToastMessageForTesting, "")
        }
        XCTAssertEqual(restored, Array(repeating: uiRoomRuleTarget("874"), count: 3))

        board.update(snapshot: snapshot, settings: masked)
        board.triggerCardActionForTesting(.mute, cardId: card.id)
        XCTAssertEqual(board.undoToastMessageForTesting, "'개발팀' 숨김 처리했습니다")
    }

    func testHeldHeaderRecoveryUsesTargetIdentityAcrossTransitionsAndRepaints() throws {
        let first = DoorayNotification(title: "Same room", subtitle: nil, body: "First",
                                       deliveredDate: Date(timeIntervalSince1970: 1_800_000_000), isTest: true)
        let second = DoorayNotification(title: first.title, subtitle: nil, body: "Second",
                                        deliveredDate: first.deliveredDate.addingTimeInterval(1), isTest: true)
        let firstCard = ChannelCard(id: first.id, channelId: nil, title: first.title, messages: [first])
        let secondCard = ChannelCard(id: second.id, channelId: nil, title: second.title, messages: [second])
        let undoFirst = BoardSnapshot(dismissedHistory: [firstCard], recentNotifications: [second])
        let undoSecond = BoardSnapshot(dismissedHistory: [secondCard], recentNotifications: [first])
        let recallFirst = BoardSnapshot(recentNotifications: [first])
        let recallSecond = BoardSnapshot(recentNotifications: [second])
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        @MainActor final class Appearance {
            var reduceTransparency = false
        }
        let appearance = Appearance()
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1000, height: 600), settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true, reduceTransparency: appearance.reduceTransparency) }
        )
        defer { board.close() }
        board.showWithoutActivating()
        var actions: [String] = []
        board.onUndoDismissed = { actions.append("undo") }
        board.onRecallNotification = { id in actions.append(id == first.id ? "recall first" : "recall second") }

        func button() throws -> PillActionButton {
            board.contentView?.layoutSubtreeIfNeeded()
            let result = try XCTUnwrap(collectSubviews(ofType: PillActionButton.self, in: board.headerViewForTesting).first {
                !$0.isHiddenOrHasHiddenAncestor && ($0.toolTip?.hasSuffix("되돌리기") == true
                    || $0.toolTip?.hasPrefix("사라진 최근 알림 다시 보기:") == true)
            })
            XCTAssertTrue(result.window === board)
            XCTAssertFalse(result.bounds.isEmpty)
            return result
        }

        func center(_ view: NSView) -> NSPoint {
            NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        }

        for (start, end, expected, label) in [
            (undoFirst, undoSecond, "undo", "dismissed → different dismissed, same title"),
            (undoFirst, recallFirst, "recall first", "dismissed → recent, same UUID"),
            (recallFirst, undoFirst, "undo", "recent → dismissed, same UUID"),
            (recallFirst, recallSecond, "recall second", "recent → different recent, same title"),
            (undoFirst, undoFirst, "undo", "dismissed → detached → same dismissed"),
            (recallFirst, recallFirst, "recall first", "recent → detached → same recent"),
        ] {
            board.update(snapshot: start, settings: settings)
            let held = try button()
            held.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: board, at: center(held), from: held))
            if start == end {
                board.update(snapshot: BoardSnapshot(), settings: settings)
                board.contentView?.layoutSubtreeIfNeeded()
                XCTAssertTrue(held.isHiddenOrHasHiddenAncestor || held.window == nil)
            }
            board.update(snapshot: end, settings: settings)
            let current = try button()
            held.mouseUp(with: try makeMouseUpEvent(in: board, at: center(current), from: current))
            XCTAssertEqual(actions, [], label)
            actions.removeAll()
            try performClick(on: current, in: board, at: center(current))
            XCTAssertEqual(actions, [expected], label)
            actions.removeAll()
        }

        for (snapshot, expected) in [(undoFirst, "undo"), (recallFirst, "recall first")] {
            board.update(snapshot: snapshot, settings: settings)
            let held = try button()
            let down = try makeMouseEvent(type: .leftMouseDown, in: board, at: center(held), from: held)
            let up = try makeMouseUpEvent(in: board, at: center(held), from: held)
            held.mouseDown(with: down)
            board.update(snapshot: BoardSnapshot(), settings: settings)
            board.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(held.isHiddenOrHasHiddenAncestor || held.window == nil)
            held.mouseUp(with: up)
            XCTAssertEqual(actions, [], "A release sent to the detached control must do nothing")
            actions.removeAll()

            board.update(snapshot: snapshot, settings: settings)
            let repaintedTarget = try button()
            repaintedTarget.mouseDown(with: try makeMouseEvent(
                type: .leftMouseDown, in: board, at: center(repaintedTarget), from: repaintedTarget
            ))
            appearance.reduceTransparency.toggle()
            board.refreshAppearance(settings: SettingsSnapshot(displayMode: .dedicatedBoard, privacyModeEnabled: true))
            let repainted = try button()
            XCTAssertTrue(repaintedTarget === repainted)
            repaintedTarget.mouseUp(with: try makeMouseUpEvent(in: board, at: center(repainted), from: repainted))
            XCTAssertEqual(actions, [expected], "Repainting the same target must not cancel its press")
            actions.removeAll()
        }
    }

    func testHeldUndoToastPressDoesNotActivateCatchUpReplacement() throws {
        let title = "Review room"
        let note = DoorayNotification(title: title, subtitle: nil, body: "Review requested",
                                      deliveredDate: Date(timeIntervalSince1970: 1_800_000_000), isTest: false, channelId: "875").withUIRoomRuleAccount()
        let card = ChannelCard(channelId: "875", title: title, messages: [note])
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1000, height: 600), settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { board.close() }
        board.showWithoutActivating()
        board.update(snapshot: BoardSnapshot(cards: [card]), settings: settings)
        let content = try XCTUnwrap(board.contentView)
        var actions: [String] = []
        board.onChannelUnmute = { actions.append("undo \($0.key)") }

        func showUndo() {
            board.triggerCardActionForTesting(.mute, cardId: card.id)
        }

        func showCatchUp() {
            board.showCatchUpToast(count: 2) { actions.append("catch up") }
        }

        func button(_ label: String) throws -> PillActionButton {
            content.layoutSubtreeIfNeeded()
            let result = try XCTUnwrap(collectSubviews(ofType: PillActionButton.self, in: content).first {
                !$0.isHiddenOrHasHiddenAncestor && $0.accessibilityLabel() == label
            })
            XCTAssertFalse(result.bounds.isEmpty)
            return result
        }

        func center(_ view: NSView) -> NSPoint {
            NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        }

        showUndo()
        let undo = try button("실행 취소")
        try performClick(on: undo, in: board, at: center(undo))
        showCatchUp()
        let catchUp = try button("보기")
        try performClick(on: catchUp, in: board, at: center(catchUp))
        XCTAssertEqual(actions, ["undo \(uiRoomRuleKey("875"))", "catch up"])
        actions.removeAll()

        showUndo()
        let pressed = try button("실행 취소")
        pressed.mouseDown(with: try makeMouseEvent(type: .leftMouseDown, in: board, at: center(pressed), from: pressed))
        showCatchUp()
        let replacement = try button("보기")
        pressed.mouseUp(with: try makeMouseUpEvent(in: board, at: center(replacement), from: replacement))

        XCTAssertEqual(actions, [], "Releasing an interrupted Undo press must not invoke either toast's action.")
    }

    // §2.2: BannerPanel bottomRight upward anchor on update & DedicatedBoardPanel standby pixel shift + scrollable grid
    func testBannerBottomRightUpdateAndBoardStandbyAndScrollableGrid() {
        let bottomSettings = SettingsSnapshot(bannerPosition: .bottomRight)
        let shortNotif = DoorayNotification(title: "채널A", subtitle: nil, body: "짧은 본문", deliveredDate: Date(), isTest: true)
        let banner = BannerPanel(notification: shortNotif, settings: bottomSettings)
        defer {
            banner.markClosing()
            banner.close()
        }
        banner.setFrame(NSRect(x: -5000, y: -4984, width: BannerPanel.cardWidth, height: banner.cardSize.height), display: false)
        let initialMinY = banner.frame.minY

        let tallAtt = NotificationAttachment(title: "긴 첨부 제목", text: "여러 줄 첨부 본문\n두 번째 줄", titleLink: "https://example.dooray.com/1", colorHex: "#ff9f0a")
        let tallNotif = DoorayNotification(id: shortNotif.id, title: "채널A", subtitle: "부제", body: "첫 줄\n둘째 줄\n셋째 줄", deliveredDate: Date(), isTest: true, attachment: tallAtt)
        banner.update(with: tallNotif, settings: bottomSettings)
        XCTAssertEqual(banner.frame.minY, initialMinY, accuracy: 0.5)
        XCTAssertGreaterThan(banner.frame.height, shortNotif.cleanBody.isEmpty ? 0 : 78)

        let dimSettings = SettingsSnapshot(dimStandbyMode: true)
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let dimBoard = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1200, height: 800),
            settings: dimSettings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: false) },
            nowProvider: { now }
        )
        defer { dimBoard.close() }
        dimBoard.update(snapshot: BoardSnapshot(cards: [], dailyHandledCount: 3, lastHandledAt: now), settings: dimSettings)
        let shift = dimBoard.standbyViewForTesting?.currentPixelShiftOffset
        XCTAssertNotNil(shift)
        if let shift {
            XCTAssertLessThanOrEqual(abs(shift.x), 12.0)
            XCTAssertLessThanOrEqual(abs(shift.y), 12.0)
        }

        let reducedBoard = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1200, height: 800),
            settings: dimSettings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { now }
        )
        defer { reducedBoard.close() }
        reducedBoard.update(snapshot: BoardSnapshot(cards: []), settings: dimSettings)
        XCTAssertEqual(reducedBoard.standbyViewForTesting?.currentPixelShiftOffset, NSPoint(x: 0, y: -6))

        let manyCards = (1...8).map { idx in
            ChannelCard(
                channelId: "\(idx)",
                title: "대화방 \(idx)",
                messages: [DoorayNotification(title: "대화방 \(idx)", subtitle: nil, body: "메시지 \(idx)", deliveredDate: now, isTest: true, channelId: "\(idx)")]
            )
        }
        dimBoard.update(snapshot: BoardSnapshot(cards: manyCards), settings: SettingsSnapshot())
        XCTAssertEqual(dimBoard.cardViewsForTesting.count, 8)
    }

    func testBoardCardViewMultiMessageShowsTimeCueOnLatestMessage() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        let oldDate = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 15, minute: 34)))
        let latestDate = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 15, minute: 35)))
        let oldTime = BoardFormatters.formatTime(oldDate)
        let latestTime = BoardFormatters.formatTime(latestDate)

        let multiCard = ChannelCard(
            channelId: "100",
            title: "그룹방",
            messages: [
                DoorayNotification(
                    title: "그룹방",
                    subtitle: nil,
                    body: "김개발: 최신 메시지",
                    sender: "김개발",
                    cleanBody: "최신 메시지",
                    priority: .group,
                    deliveredDate: latestDate,
                    isTest: false,
                    channelId: "100", channelSeq: 2
                ),
                DoorayNotification(
                    title: "그룹방",
                    subtitle: nil,
                    body: "박리드: 이전 메시지",
                    sender: "박리드",
                    cleanBody: "이전 메시지",
                    priority: .group,
                    deliveredDate: oldDate,
                    isTest: false,
                    channelId: "100", channelSeq: 1
                ),
            ]
        )

        let multiView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 320),
            card: multiCard,
            isHighlighted: true,
            scale: .hero,
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onSnooze: { _ in },
            onOpenAttachmentLink: { _ in }
        )
        multiView.layoutSubtreeIfNeeded()
        let multiFields = collectSubviews(ofType: NSTextField.self, in: multiView)
        let oldField = try XCTUnwrap(multiFields.first(where: { $0.attributedStringValue.string.contains("이전 메시지") }))
        let latestField = try XCTUnwrap(multiFields.first(where: { $0.attributedStringValue.string.contains("최신 메시지") }))
        XCTAssertTrue(oldField.attributedStringValue.string.hasPrefix("\(oldTime)  "))
        XCTAssertTrue(latestField.attributedStringValue.string.hasPrefix("\(latestTime)  "))

        let singleCard = ChannelCard(
            channelId: "101",
            title: "단일방",
            messages: [
                DoorayNotification(
                    title: "단일방",
                    subtitle: nil,
                    body: "김개발: 단일 메시지",
                    sender: "김개발",
                    cleanBody: "단일 메시지",
                    priority: .group,
                    deliveredDate: latestDate,
                    isTest: false,
                    channelId: "101", channelSeq: 3
                ),
            ]
        )
        let singleView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 280),
            card: singleCard,
            isHighlighted: true,
            scale: .hero,
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onSnooze: { _ in },
            onOpenAttachmentLink: { _ in }
        )
        singleView.layoutSubtreeIfNeeded()
        let singleFields = collectSubviews(ofType: NSTextField.self, in: singleView)
        let singleField = try XCTUnwrap(singleFields.first(where: { $0.attributedStringValue.string.contains("단일 메시지") }))
        XCTAssertFalse(singleField.attributedStringValue.string.hasPrefix("\(latestTime)  "))

        // DedicatedBoardPanel injected nowProvider/calendar must drive initial card relative time regardless of host clock
        let fixedNow = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10, minute: 13)))
        let panel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1200, height: 800),
            settings: SettingsSnapshot(),
            nowProvider: { fixedNow },
            calendar: cal
        )
        defer { panel.close() }
        let oneMinCard = ChannelCard(
            channelId: "201",
            title: "최근방",
            messages: [
                DoorayNotification(title: "최근방", subtitle: nil, body: "박리드: 1분 전", sender: "박리드", cleanBody: "1분 전", priority: .group, deliveredDate: fixedNow.addingTimeInterval(-90), isTest: false, channelId: "201", channelSeq: 10),
            ]
        )
        let oneHourCard = ChannelCard(
            channelId: "202",
            title: "이전방",
            messages: [
                DoorayNotification(title: "이전방", subtitle: nil, body: "박리드: 1시간 전", sender: "박리드", cleanBody: "1시간 전", priority: .group, deliveredDate: fixedNow.addingTimeInterval(-4200), isTest: false, channelId: "202", channelSeq: 11),
            ]
        )
        panel.update(snapshot: BoardSnapshot(cards: [oneMinCard, oneHourCard]), settings: SettingsSnapshot())
        XCTAssertEqual(panel.cardViewsForTesting.count, 2)
        XCTAssertEqual(panel.cardViewsForTesting[0].timeLabel.stringValue, "10:11 · 1분 전")
        XCTAssertEqual(panel.cardViewsForTesting[1].timeLabel.stringValue, "09:03 · 1시간 전")
    }

    func testBotTickerAndBannerCloseButtonsStayCompactInWideContainers() throws {
        let now = Date()
        let shortBotCard = ChannelCard(
            channelId: "4001",
            title: "Dooray! News",
            messages: [
                DoorayNotification(
                    title: "Dooray! News",
                    subtitle: nil,
                    body: "짧은 봇 알림",
                    priority: .bot,
                    deliveredDate: now,
                    isTest: true,
                    channelId: "4001"
                ),
            ]
        )

        let tickerHost = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 1600, height: 38))
        defer { tickerHost.close() }
        let tickerView = BotTickerBarView(
            frame: NSRect(x: 0, y: 0, width: 1600, height: 38),
            botCards: [shortBotCard],
            onActivate: { _ in },
            onDismissAll: {}
        )
        tickerHost.contentView = tickerView
        tickerView.layoutSubtreeIfNeeded()

        let tickerCloseBtn = try XCTUnwrap(collectSubviews(ofType: PillActionButton.self, in: tickerView).first)
        XCTAssertGreaterThan(tickerCloseBtn.frame.width, 16)
        XCTAssertLessThanOrEqual(tickerCloseBtn.frame.width, 36, "BotTicker closeButton must stay compact, got \(tickerCloseBtn.frame.width)")
        let closeRectInTicker = tickerView.convert(tickerCloseBtn.bounds, from: tickerCloseBtn)
        XCTAssertGreaterThanOrEqual(closeRectInTicker.maxX, 1580)

        let summaryField = try XCTUnwrap(
            collectSubviews(ofType: NSTextField.self, in: tickerView).first(where: { $0.stringValue.contains("짧은 봇 알림") })
        )
        XCTAssertGreaterThan(summaryField.frame.width, 500)

        let shortBanner = BannerPanel(
            notification: DoorayNotification(
                title: "김",
                subtitle: nil,
                body: "확인",
                priority: .dm,
                deliveredDate: now,
                isTest: true,
                channelId: "4002"
            ),
            settings: SettingsSnapshot()
        )
        defer {
            shortBanner.markClosing()
            shortBanner.close()
        }
        let bannerRoot = try XCTUnwrap(shortBanner.contentView)
        bannerRoot.layoutSubtreeIfNeeded()
        let bannerButtons = collectSubviews(ofType: PillActionButton.self, in: bannerRoot)
        XCTAssertEqual(bannerButtons.count, 2)
        for btn in bannerButtons {
            XCTAssertLessThanOrEqual(btn.frame.width, 34, "Banner button must stay compact, got \(btn.frame.width)")
        }

        let longDisplay = DisplayDescriptor(
            displayId: 99,
            name: String(repeating: "매우긴외부모니터이름테스트", count: 4),
            frame: DisplayRect(x: -5000, y: -5000, width: 960, height: 540),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 960, height: 515),
            isPrimary: true
        )
        let headerSettings = SettingsSnapshot(targetDisplayName: longDisplay.name, targetDisplayId: longDisplay.displayId)
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 960, height: 540),
            settings: headerSettings,
            displaysProvider: { [longDisplay] }
        )
        defer { board.close() }
        board.update(snapshot: BoardSnapshot(cards: [shortBotCard]), settings: headerSettings)
        board.contentView?.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(board.headerLeftFrameForTesting.maxX, board.headerRightFrameForTesting.minX + 0.5)
    }

    func testAllPillActionButtonsAcrossBoardCardsAndStandbyStayCompact() throws {
        let now = Date()
        let sampleCard = ChannelCard(
            channelId: "5001",
            title: "플랫폼 개발방",
            messages: [
                DoorayNotification(
                    title: "플랫폼 개발방",
                    subtitle: nil,
                    body: "박리드: 배포 확인",
                    sender: "박리드",
                    cleanBody: "배포 확인",
                    priority: .group,
                    deliveredDate: now,
                    isTest: true,
                    channelId: "5001"
                ),
            ]
        )

        let scaleConfigs: [(CardScale, NSSize)] = [
            (.hero, NSSize(width: 1200, height: 360)),
            (.large, NSSize(width: 1200, height: 360)),
            (.medium, NSSize(width: 600, height: 240)),
            (.compact, NSSize(width: 600, height: 240)),
        ]

        for (scale, size) in scaleConfigs {
            let host = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: size.width, height: size.height))
            defer { host.close() }
            let cardView = BoardCardView(
                frame: NSRect(origin: .zero, size: size),
                card: sampleCard,
                isHighlighted: true,
                scale: scale,
                onActivate: { _ in },
                onDismiss: {},
                onMute: { _ in },
                onTogglePin: {},
                onSnooze: { _ in },
                onOpenAttachmentLink: { _ in }
            )
            host.contentView = cardView
            cardView.layoutSubtreeIfNeeded()

            let buttons = cardView.actionButtonsForTesting
            XCTAssertEqual(buttons.count, 5)
            for (idx, btn) in buttons.enumerated() {
                XCTAssertGreaterThan(btn.frame.width, 16, "Button \(idx) at \(scale) too narrow")
                XCTAssertLessThanOrEqual(btn.frame.width, 110, "Button \(idx) at \(scale) stretched to \(btn.frame.width)")
                if idx < 3 || (scale == .compact && idx == 4) {
                    XCTAssertLessThanOrEqual(btn.frame.width, 40, "Icon-only button \(idx) at \(scale) stretched to \(btn.frame.width)")
                }
            }
        }

        let standbyHost = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 1200, height: 700))
        defer { standbyHost.close() }
        let standbyContainer = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 700))
        var openedMessenger = 0
        let standby = BoardStandbyView(
            connectionStatus: .signedOut,
            snoozedCards: [],
            settings: SettingsSnapshot(),
            dailySummary: nil,
            isDimStandby: false,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(),
            now: now,
            onOpenMessenger: { openedMessenger += 1 }
        )
        standbyContainer.addSubview(standby)
        NSLayoutConstraint.activate([
            standby.leadingAnchor.constraint(equalTo: standbyContainer.leadingAnchor),
            standby.trailingAnchor.constraint(equalTo: standbyContainer.trailingAnchor),
            standby.topAnchor.constraint(equalTo: standbyContainer.topAnchor),
            standby.bottomAnchor.constraint(equalTo: standbyContainer.bottomAnchor),
        ])
        standbyHost.contentView = standbyContainer
        standbyContainer.layoutSubtreeIfNeeded()

        let ctaBtn = try XCTUnwrap(collectSubviews(ofType: PillActionButton.self, in: standby).first)
        XCTAssertGreaterThan(ctaBtn.frame.width, 100)
        XCTAssertLessThanOrEqual(ctaBtn.frame.width, 320, "Standby CTA button stretched to \(ctaBtn.frame.width)")
        let ctaRect = standbyContainer.convert(ctaBtn.bounds, from: ctaBtn)
        XCTAssertEqual(ctaRect.midX, 600, accuracy: 1.0)
        XCTAssertEqual(ctaBtn.title, "두레이 메신저 열기")
        XCTAssertTrue(ctaBtn.accessibilityPerformPress())
        XCTAssertEqual(openedMessenger, 1)
    }

    // Step 2 audit: banner mode lock->unlock, relayoutIfNeeded must not open board, and .dismissBanner removes single banner
    func testOverlayCoordinatorBannerLockUnlockRelayoutAndSingleDismiss() {
        let now = Date()
        let screenDescriptor = DisplayDescriptor(
            displayId: 2,
            name: "Offscreen Board",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
            isPrimary: true
        )
        let settings = SettingsSnapshot(
            displayMode: .banner,
            targetDisplayName: "Offscreen Board",
            targetDisplayId: 2,
            bannerPosition: .bottomRight
        )
        let coordinator = OverlayCoordinator(
            displaysProvider: { [screenDescriptor] },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] },
            nowProvider: { now }
        )
        defer { coordinator.stop() }

        let n1 = DoorayNotification(
            title: "김개발",
            subtitle: nil,
            body: "잠금 전 배너",
            sender: nil,
            cleanBody: "잠금 전 배너",
            priority: .dm,
            deliveredDate: now,
            isTest: true,
            channelId: "101"
        )
        let n2 = DoorayNotification(
            title: "이디자인",
            subtitle: nil,
            body: "잠금 해제 후 배너",
            sender: nil,
            cleanBody: "잠금 해제 후 배너",
            priority: .dm,
            deliveredDate: now.addingTimeInterval(1),
            isTest: true,
            channelId: "102"
        )

        coordinator.apply([.showBanner(n1)])
        XCTAssertEqual(coordinator.activeBannerCount, 1)

        // relayoutIfNeeded in banner mode must NOT open DedicatedBoardPanel or wipe banners
        coordinator.relayoutIfNeeded()
        XCTAssertNil(coordinator.boardPanelForTesting)
        XCTAssertEqual(coordinator.activeBannerCount, 1)

        // Simulate engine setScreenLocked(true) emitting .renderBoard with isScreenLocked = true
        coordinator.setScreenLocked(true)
        coordinator.apply([.dismissAllBanners, .notifyActiveCountChanged(0), .renderBoard(BoardSnapshot(displayMode: .banner, isScreenLocked: true))])
        XCTAssertEqual(coordinator.activeBannerCount, 0)

        // Unlocking in banner mode must clear snapshot lock state so subsequent banners render
        coordinator.setScreenLocked(false)
        coordinator.apply([.showBanner(n1), .showBanner(n2)])
        XCTAssertEqual(coordinator.activeBannerCount, 2)
        XCTAssertNil(coordinator.boardPanelForTesting)

        // .dismissBanner dismisses only matching banner
        coordinator.apply([.dismissBanner(n1.id)])
        XCTAssertEqual(coordinator.activeBannerCount, 1)
        XCTAssertEqual(coordinator.activeBannerPanelsForTesting.first?.notification.id, n2.id)
    }

    // Step 3 audit: BannerPanel width constraint, ignoresMouseEvents on closing, dim standby Increase Contrast, and BoardCardView attachment guard
    func testBannerPanelWidthStaysWithin360MarkClosingDisablesMouseEventsAndStandbyIncreaseContrast() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let longSub = String(repeating: "매우긴부제목텍스트", count: 16)
        let longAttTitle = String(repeating: "매우긴첨부파일제목", count: 16)
        let notif = DoorayNotification(
            title: "플랫폼 개발방",
            subtitle: longSub,
            body: "박리드: 확인 부탁합니다",
            sender: "박리드",
            cleanBody: "확인 부탁합니다",
            priority: .group,
            deliveredDate: now,
            isTest: true,
            channelId: "801",
            attachment: NotificationAttachment(
                title: longAttTitle,
                text: "상세 설명",
                titleLink: "https://example.dooray.com/task/801",
                colorHex: "#6a7dd0"
            )
        )
        let banner = BannerPanel(
            notification: notif,
            settings: SettingsSnapshot(displayMode: .banner),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { banner.close() }
        banner.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        banner.contentView?.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(banner.frame.width, BannerPanel.cardWidth + 0.5)

        // Hovering while Copy feedback is pending must not cancel copyFeedbackWorkItem
        XCTAssertEqual(try MessageCopyMenuTests.copiedText { banner.triggerCopyForTesting() },
                       "https://example.dooray.com/task/801")
        XCTAssertTrue(banner.isCopyFeedbackPendingForTesting)
        banner.setHoveredForTesting(true)
        XCTAssertTrue(banner.isCopyFeedbackPendingForTesting)

        banner.markClosing()
        XCTAssertTrue(banner.ignoresMouseEvents)

        // Dim standby respects increaseContrast
        let standbyHost = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 1200, height: 700))
        defer { standbyHost.close() }
        let standby = BoardStandbyView(
            connectionStatus: .connected,
            snoozedCards: [],
            settings: SettingsSnapshot(dimStandbyMode: true),
            dailySummary: nil,
            isDimStandby: true,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(reduceMotion: true, increaseContrast: true),
            now: now
        )
        standbyHost.contentView = standby
        let clockLbl = try XCTUnwrap(standby.clockViewForTesting as? NSTextField)
        XCTAssertGreaterThanOrEqual(clockLbl.textColor?.alphaComponent ?? 0, 0.72)

        // Clicking inside ClickableAttachmentBox in BoardCardView must not trigger onActivate
        var cardActivated = false
        var attOpened = false
        let card = ChannelCard(channelId: "802", title: "이디자인", messages: [notif])
        let cardHost = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 520, height: 300))
        defer { cardHost.close() }
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 520, height: 300),
            card: card,
            isHighlighted: true,
            scale: .large,
            onActivate: { _ in cardActivated = true },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in attOpened = true }
        )
        cardHost.contentView = cardView
        cardView.layoutSubtreeIfNeeded()
        let attBox = try XCTUnwrap(collectSubviews(ofType: ClickableAttachmentBox.self, in: cardView).first)
        let attCenter = cardView.convert(NSPoint(x: attBox.bounds.midX, y: attBox.bounds.midY), from: attBox)
        try performClick(on: cardView, in: cardHost, at: attCenter)
        XCTAssertFalse(cardActivated)
        try performClick(on: attBox, in: cardHost, at: NSPoint(x: attBox.bounds.midX, y: attBox.bounds.midY))
        XCTAssertTrue(attOpened)
    }

    func testBannerPanelUpdateSettingsReschedulesDismissTimerAndOverlayRefreshRelayouts() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let screenDescriptor = DisplayDescriptor(
            displayId: 3,
            name: "Offscreen Screen",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
            isPrimary: true
        )
        var settings = SettingsSnapshot(
            displayMode: .banner,
            targetDisplayName: "Offscreen Screen",
            targetDisplayId: 3,
            toastDuration: 4.0,
            bannerPosition: .bottomRight
        )
        let coordinator = OverlayCoordinator(
            displaysProvider: { [screenDescriptor] },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] },
            nowProvider: { now }
        )
        defer { coordinator.stop() }

        let notif = DoorayNotification(
            title: "김개발",
            subtitle: nil,
            body: "배너 설정 동기화 테스트",
            sender: nil,
            cleanBody: "배너 설정 동기화 테스트",
            priority: .dm,
            deliveredDate: now,
            isTest: true,
            channelId: "901"
        )
        coordinator.apply([.showBanner(notif)])
        let panel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
        XCTAssertTrue(panel.hasDismissTimerForTesting)
        XCTAssertEqual(panel.frame.minY, CGFloat(screenDescriptor.visibleFrame.y) + 16, accuracy: 0.5)

        // Switching toastDuration to 0.0 and position to .topLeft updates active banner timer + frame
        settings.toastDuration = 0.0
        settings.bannerPosition = .topLeft
        coordinator.refreshAppearance()
        XCTAssertFalse(panel.hasDismissTimerForTesting)
        XCTAssertGreaterThan(panel.frame.minY, CGFloat(screenDescriptor.visibleFrame.y) + 400)

        // Switching back to 4.0 reschedules dismissTimer
        settings.toastDuration = 4.0
        coordinator.refreshAppearance()
        XCTAssertTrue(panel.hasDismissTimerForTesting)

        // Dedicated board unlock with renderIfEligible: false clears lock without premature stale render
        settings.displayMode = .dedicatedBoard
        let staleCard = ChannelCard(channelId: "902", title: "박리드", messages: [notif])
        coordinator.apply([.renderBoard(BoardSnapshot(cards: [staleCard], displayMode: .dedicatedBoard))])
        XCTAssertNotNil(coordinator.boardPanelForTesting)

        coordinator.setScreenLocked(true)
        XCTAssertNil(coordinator.boardPanelForTesting)

        coordinator.setScreenLocked(false, renderIfEligible: false)
        XCTAssertNil(coordinator.boardPanelForTesting)

        coordinator.apply([.renderBoard(BoardSnapshot(cards: [], displayMode: .dedicatedBoard))])
        let renderedBoard = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertTrue(renderedBoard.cardViewsForTesting.isEmpty)
    }

    func testGlassSurfaceFactoryAndSymbolAnimationsRespectAccessibility() {
        let rect = NSRect(x: 0, y: 0, width: 320, height: 80)

        let reducedSurface = GlassSurfaceFactory.makeSurface(
            frame: rect,
            cornerRadius: 12,
            tintColor: .systemBlue,
            reduceTransparency: true
        )
        XCTAssertTrue(reducedSurface.container is NSVisualEffectView)
        XCTAssertTrue(reducedSurface.container === reducedSurface.contentHost)

        let normalSurface = GlassSurfaceFactory.makeSurface(
            frame: rect,
            cornerRadius: 12,
            tintColor: .systemBlue,
            reduceTransparency: false
        )
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            XCTAssertTrue(normalSurface.container is NSGlassEffectView)
            XCTAssertFalse(normalSurface.container === normalSurface.contentHost)
        } else {
            XCTAssertTrue(normalSurface.container is NSVisualEffectView)
        }
        #else
        XCTAssertTrue(normalSurface.container is NSVisualEffectView)
        #endif

        let button = PillActionButton(title: "복사", leadingSymbol: "doc.on.doc")
        button.setLeadingSymbol("checkmark", animated: true)
        button.setLeadingSymbol("doc.on.doc", animated: false)
        button.triggerSymbolBounce(reduceMotion: false)
        button.triggerSymbolBounce(reduceMotion: true)
        XCTAssertEqual(button.accessibilityLabel(), "복사")
    }

    func testBoardCardQuickPeekExpandAndSwipeTriage() throws {
        let now = Date()
        let messages = (Int64(1)...5).reversed().map { idx -> DoorayNotification in
            let date = now.addingTimeInterval(TimeInterval(idx * 60))
            return DoorayNotification(
                title: "플랫폼 개발방",
                subtitle: nil,
                body: "김개발: 메시지 #\(idx)",
                sender: "김개발",
                cleanBody: "메시지 #\(idx)",
                priority: .group,
                deliveredDate: date,
                isTest: true,
                channelId: "5100"
            )
        }
        let card = ChannelCard(channelId: "5100", title: "플랫폼 개발방", messages: messages)

        let host = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: 460, height: 340))
        defer { host.close() }

        var activatedCount = 0
        var dismissedCount = 0
        var snoozedSchedule: SnoozeSchedule?

        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 340),
            card: card,
            isHighlighted: true,
            scale: .medium,
            onActivate: { _ in activatedCount += 1 },
            onDismiss: { dismissedCount += 1 },
            onMute: { _ in },
            onTogglePin: {},
            onSnooze: { snoozedSchedule = $0 },
            onOpenAttachmentLink: { _ in }
        )
        host.contentView = cardView
        cardView.layoutSubtreeIfNeeded()

        // Initially .medium shows 2 messages + expandButton ("이전 메시지 3건 펼치기")
        let expandBtn = try XCTUnwrap(cardView.expandButtonForTesting)
        XCTAssertFalse(cardView.isExpandedForTesting)
        XCTAssertLessThanOrEqual(expandBtn.frame.width, 190)

        // Clicking expandButton bounds must NOT trigger card activation
        let expandCenter = cardView.convert(NSPoint(x: expandBtn.bounds.midX, y: expandBtn.bounds.midY), from: expandBtn)
        let upEvt = try makeMouseUpEvent(in: host, at: expandCenter, from: cardView)
        cardView.mouseUp(with: upEvt)
        XCTAssertEqual(activatedCount, 0)

        // Expand shows all 5 messages inside card
        cardView.toggleExpandForTesting()
        XCTAssertTrue(cardView.isExpandedForTesting)
        let allTexts = collectSubviews(ofType: NSTextField.self, in: cardView).map { $0.attributedStringValue.string }
        XCTAssertTrue(allTexts.contains(where: { $0.contains("메시지 #1") }))
        XCTAssertTrue(allTexts.contains(where: { $0.contains("메시지 #5") }))

        // Collapse returns cleanly
        cardView.toggleExpandForTesting()
        XCTAssertFalse(cardView.isExpandedForTesting)

        // Trackpad swipe triage
        cardView.simulateSwipeForTesting(deltaX: 15, deltaY: 120) // vertical scroll ignored
        XCTAssertEqual(dismissedCount, 0)
        XCTAssertNil(snoozedSchedule)

        cardView.simulateSwipeForTesting(deltaX: -95, deltaY: 8)
        XCTAssertEqual(snoozedSchedule, .after(30 * 60))

        cardView.simulateSwipeForTesting(deltaX: 95, deltaY: 5)
        XCTAssertEqual(dismissedCount, 1)
    }

    func testBoardSwipeTracksInitialAndFinalMotionAndRejectsOrphans() throws {
        let frame = NSRect(x: 0, y: 0, width: 460, height: 340)

        let message = DoorayNotification(
            title: "Swipe test", subtitle: nil, body: "Message",
            sender: "Sender", cleanBody: "Message", priority: .group,
            deliveredDate: Date(), isTest: true, channelId: "swipe-test"
        )
        let card = ChannelCard(channelId: "swipe-test", title: message.title, messages: [message])
        var dismissals = 0
        let view = BoardCardView(
            frame: frame, card: card, isHighlighted: false, scale: .medium,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            onActivate: { _ in XCTFail("A trackpad swipe must not activate the card") },
            onDismiss: { dismissals += 1 },
            onMute: { _ in }, onTogglePin: {},
            onSnooze: { _ in XCTFail("A rightward swipe must not snooze the card") },
            onOpenAttachmentLink: { _ in }
        )
        func scroll(_ phase: CGScrollPhase, expecting expected: NSEvent.Phase, dx: Int32 = 0) throws -> NSEvent {
            let raw = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: dx, wheel3: 0
            ))
            raw.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            let event = try XCTUnwrap(NSEvent(cgEvent: raw))
            XCTAssertEqual(event.phase, expected)
            XCTAssertEqual(event.scrollingDeltaX, CGFloat(dx))
            return event
        }
        try MessageCopyMenuTests.withSilentHaptics {
            let deltas: [(Int32, Int32, Int32)] = [(0, 72, 0), (24, 48, 0), (0, 48, 24), (0, 0, 72)]
            for (start, middle, end) in deltas {
                let before = dismissals
                view.scrollWheel(with: try scroll(.began, expecting: .began, dx: start))
                if middle != 0 { view.scrollWheel(with: try scroll(.changed, expecting: .changed, dx: middle)) }
                view.scrollWheel(with: try scroll(.ended, expecting: .ended, dx: end))
                XCTAssertEqual(dismissals - before, 1, "Deltas in all phases count: \(start), \(middle), \(end)")
            }
            let before = dismissals
            view.scrollWheel(with: try scroll(.changed, expecting: .changed, dx: 72))
            view.scrollWheel(with: try scroll(.ended, expecting: .ended, dx: 72))
            XCTAssertEqual(dismissals, before, "Phases without a matching begin do not dismiss")
        }
    }

    func testBoardCardCancelledSwipeDoesNotHideNextSwipeHint() async throws {
        let frame = NSRect(x: 0, y: 0, width: 460, height: 340)
        let host = NonActivatingOverlayPanel(contentRect: NSRect(x: -7000, y: -7000, width: 920, height: 340))
        defer { host.close() }

        let message = DoorayNotification(
            title: "Swipe test", subtitle: nil, body: "Message",
            sender: "Sender", cleanBody: "Message", priority: .group,
            deliveredDate: Date(), isTest: true, channelId: "swipe-test"
        )
        let card = ChannelCard(channelId: "swipe-test", title: message.title, messages: [message])
        var reduceMotion = false
        func makeCard(x: CGFloat) -> BoardCardView {
            BoardCardView(
                frame: frame.offsetBy(dx: x, dy: 0), card: card, isHighlighted: false, scale: .medium,
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: reduceMotion) },
                onActivate: { _ in XCTFail("A cancelled swipe must not activate the card") },
                onDismiss: { XCTFail("A cancelled swipe must not dismiss the card") },
                onMute: { _ in }, onTogglePin: {},
                onSnooze: { _ in XCTFail("A cancelled swipe must not snooze the card") },
                onOpenAttachmentLink: { _ in }
            )
        }
        let active = makeCard(x: 0)
        let control = makeCard(x: frame.width)
        let content = try XCTUnwrap(host.contentView)
        content.addSubview(active)
        content.addSubview(control)
        host.showWithoutActivating()
        host.setFrameOrigin(NSPoint(x: -7000, y: -7000))
        XCTAssertTrue(host.isVisible, "AppKit must take the animated cancellation path")
        XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(host.frame) })
        content.layoutSubtreeIfNeeded()

        func hint(_ text: String, in view: BoardCardView) throws -> NSTextField {
            try XCTUnwrap(collectSubviews(ofType: NSTextField.self, in: view).first { $0.stringValue == text })
        }
        let activeDismissHint = try hint("✓ 확인 처리", in: active)
        let activeSnoozeHint = try hint("30분 뒤 알림", in: active)
        let controlDismissHint = try hint("✓ 확인 처리", in: control)

        func scroll(_ phase: CGScrollPhase, expecting expected: NSEvent.Phase, dx: Int32 = 0) throws -> NSEvent {
            let raw = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: dx, wheel3: 0
            ))
            raw.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            let event = try XCTUnwrap(NSEvent(cgEvent: raw))
            XCTAssertEqual(event.phase, expected)
            XCTAssertEqual(event.scrollingDeltaX, CGFloat(dx))
            return event
        }
        let began = try scroll(.began, expecting: .began)
        let right = try scroll(.changed, expecting: .changed, dx: 24)
        let left = try scroll(.changed, expecting: .changed, dx: -24)
        let cancelled = try scroll(.cancelled, expecting: .cancelled)

        active.scrollWheel(with: began)
        active.scrollWheel(with: right)
        XCTAssertFalse(activeDismissHint.isHiddenOrHasHiddenAncestor)
        active.scrollWheel(with: cancelled)
        active.scrollWheel(with: began)
        active.scrollWheel(with: left)
        XCTAssertFalse(activeSnoozeHint.isHiddenOrHasHiddenAncestor)
        XCTAssertGreaterThan(activeSnoozeHint.alphaValue, 0)

        // Start a separate, unrelated snap-back after the overlapping gestures.
        // Its completion bounds the first cancellation without relying on a fixed delay.
        control.scrollWheel(with: began)
        control.scrollWheel(with: right)
        XCTAssertFalse(controlDismissHint.isHiddenOrHasHiddenAncestor)
        control.scrollWheel(with: cancelled)
        XCTAssertFalse(controlDismissHint.isHiddenOrHasHiddenAncestor)
        let deadline = ContinuousClock.now + .seconds(30)
        while !controlDismissHint.isHiddenOrHasHiddenAncestor && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(controlDismissHint.isHiddenOrHasHiddenAncestor, "A lone animated cancellation should hide its hint")
        XCTAssertFalse(activeSnoozeHint.isHiddenOrHasHiddenAncestor, "The first cancellation must not hide the active second swipe's hint")
        XCTAssertGreaterThan(activeSnoozeHint.alphaValue, 0)

        reduceMotion = true
        active.scrollWheel(with: cancelled)
        active.scrollWheel(with: began)
        active.scrollWheel(with: right)
        active.scrollWheel(with: cancelled)
        XCTAssertTrue(activeDismissHint.isHiddenOrHasHiddenAncestor, "Reduce Motion cancels immediately")
        active.scrollWheel(with: began)
        active.scrollWheel(with: left)
        XCTAssertFalse(activeSnoozeHint.isHiddenOrHasHiddenAncestor)
        active.scrollWheel(with: cancelled)
    }

    func testAmbientP1PresenceAndStandbySnoozeCountdown() throws {
        final class MotionFlagBox: @unchecked Sendable {
            var reduceMotion = false
        }
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let motionBox = MotionFlagBox()
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1000, height: 600),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: motionBox.reduceMotion) },
            nowProvider: { now }
        )
        defer { board.close() }

        let groupCard = ChannelCard(
            channelId: "1",
            title: "일반방",
            messages: [
                DoorayNotification(title: "일반방", subtitle: nil, body: "김개발: 안녕하세요", sender: "김개발", cleanBody: "안녕하세요", priority: .group, deliveredDate: now, isTest: true, channelId: "1"),
            ]
        )
        board.update(snapshot: BoardSnapshot(cards: [groupCard]), settings: SettingsSnapshot())
        XCTAssertFalse(board.isAmbientP1EdgeVisibleForTesting)

        let dmCard = ChannelCard(
            channelId: "2",
            title: "이디자인",
            messages: [
                DoorayNotification(title: "이디자인", subtitle: nil, body: "DM", priority: .dm, deliveredDate: now, isTest: true, channelId: "2"),
            ]
        )
        board.update(snapshot: BoardSnapshot(cards: [dmCard]), settings: SettingsSnapshot())
        XCTAssertTrue(board.isAmbientP1EdgeVisibleForTesting)
        let blueEdge = try XCTUnwrap(board.ambientP1EdgeColorForTesting?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(blueEdge.blueComponent, blueEdge.redComponent)

        let mentionCard = ChannelCard(
            channelId: "3",
            title: "배포방",
            messages: [
                DoorayNotification(title: "배포방", subtitle: nil, body: "@김개발 확인", priority: .mention, deliveredDate: now, isTest: true, channelId: "3"),
            ]
        )
        board.update(snapshot: BoardSnapshot(cards: [dmCard, mentionCard]), settings: SettingsSnapshot())
        XCTAssertTrue(board.isAmbientP1EdgeVisibleForTesting)
        let orangeEdge = try XCTUnwrap(board.ambientP1EdgeColorForTesting?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(orangeEdge.redComponent, orangeEdge.blueComponent)

        // Display sleep or Reduce Motion disables breathing animation
        board.setDisplaySleeping(true)
        XCTAssertFalse(board.isAmbientP1BreathingForTesting)
        board.setDisplaySleeping(false)
        motionBox.reduceMotion = true
        board.refreshAppearance()
        XCTAssertFalse(board.isAmbientP1BreathingForTesting)

        // Standby snooze countdown shows remaining minutes when <= 180m
        let snoozed = SnoozedCard(card: groupCard, wakeAt: now.addingTimeInterval(25 * 60))
        board.update(snapshot: BoardSnapshot(cards: [], snoozedCards: [snoozed], connectionStatus: .connected),
                     settings: SettingsSnapshot())
        let standby = try XCTUnwrap(board.standbyViewForTesting)
        let standbyTexts = collectSubviews(ofType: NSTextField.self, in: standby).map(\.stringValue)
        XCTAssertTrue(standbyTexts.contains(where: { $0.contains("약 25분 뒤") }))

        // Header undo/recall button stays visible for disappeared recentNotifications even when dismissedHistory is empty
        let disappeared = DoorayNotification(
            title: "사라진 방",
            subtitle: nil,
            body: "김개발: 놓친 알림",
            sender: "김개발",
            cleanBody: "놓친 알림",
            priority: .group,
            deliveredDate: now,
            isTest: true,
            channelId: "55"
        )
        for size in [NSSize(width: 960, height: 540), NSSize(width: 720, height: 1280)] {
            let recallBoard = DedicatedBoardPanel(
                frame: NSRect(origin: NSPoint(x: -5000, y: -5000), size: size),
                settings: SettingsSnapshot()
            )
            defer { recallBoard.close() }
            recallBoard.update(
                snapshot: BoardSnapshot(cards: [], recentNotifications: [disappeared]),
                settings: SettingsSnapshot()
            )
            recallBoard.contentView?.layoutSubtreeIfNeeded()
            let leftRect = recallBoard.headerLeftFrameForTesting
            let rightRect = recallBoard.headerRightFrameForTesting
            XCTAssertLessThanOrEqual(leftRect.maxX, rightRect.minX + 0.5)
            let recallButton = collectSubviews(ofType: PillActionButton.self, in: recallBoard.contentView!).first {
                ($0.toolTip ?? "").contains("사라진 최근 알림 다시 보기")
            }
            let btn = try XCTUnwrap(recallButton)
            XCTAssertFalse(btn.isHidden)
        }

        // AI summary strip lays out cleanly across .medium and .compact scales and respects increaseContrast
        let summarizedCard = ChannelCard(
            channelId: "sum-ui",
            title: "플랫폼 배포방",
            messages: [
                DoorayNotification(title: "플랫폼 배포방", subtitle: nil, body: "김개발: 빌드 확인", sender: "김개발", cleanBody: "빌드 확인", priority: .group, deliveredDate: now, isTest: false, channelId: "sum-ui", channelSeq: 70),
                DoorayNotification(title: "플랫폼 배포방", subtitle: nil, body: "박리드: 승인 요청", sender: "박리드", cleanBody: "승인 요청", priority: .group, deliveredDate: now.addingTimeInterval(1), isTest: false, channelId: "sum-ui", channelSeq: 71),
            ],
            summaryText: "배포 전 통합 테스트가 통과되어 최종 승인 및 머지 진행이 필요합니다."
        )
        for (scale, size, highContrast) in [
            (CardScale.medium, NSSize(width: 520, height: 260), false),
            (CardScale.compact, NSSize(width: 440, height: 220), true),
        ] {
            let host = NonActivatingOverlayPanel(contentRect: NSRect(x: -5000, y: -5000, width: size.width, height: size.height))
            defer { host.close() }
            let cardView = BoardCardView(
                frame: NSRect(origin: .zero, size: size),
                card: summarizedCard,
                isHighlighted: false,
                scale: scale,
                motionInputProvider: { AccessibilityMotionInput(increaseContrast: highContrast) },
                onActivate: { _ in },
                onDismiss: {},
                onMute: { _ in },
                onTogglePin: {},
                onOpenAttachmentLink: { _ in }
            )
            host.contentView = cardView
            cardView.layoutSubtreeIfNeeded()
            XCTAssertEqual(cardView.summaryBadgeTextForTesting, "AI 요약")
            XCTAssertEqual(cardView.summaryLabelMaxLinesForTesting, 2)
            for btn in cardView.actionButtonsForTesting {
                XCTAssertGreaterThan(btn.frame.width, 16)
                XCTAssertLessThanOrEqual(btn.frame.width, 110)
            }
        }
    }

    func testStep3CardDiffingReuseUltrawide4ColPowerGlassUndoToastAndAccessibilityActions() throws {
        let now = Date()
        func makeCard(idx: Int, overflow: Int = 0) -> ChannelCard {
            let msg1 = DoorayNotification(
                title: "방 \(idx)",
                subtitle: nil,
                body: "김개발: 메시지 \(idx)-1",
                sender: "김개발",
                cleanBody: "메시지 \(idx)-1",
                priority: idx == 0 ? .mention : .group,
                deliveredDate: now.addingTimeInterval(Double(idx)),
                isTest: false,
                channelId: "\(900 + idx)", channelSeq: Int64(idx * 10 + 1)
            ).withUIRoomRuleAccount()
            let msg2 = DoorayNotification(
                title: "방 \(idx)",
                subtitle: nil,
                body: "박리드: 메시지 \(idx)-2",
                sender: "박리드",
                cleanBody: "메시지 \(idx)-2",
                priority: .group,
                deliveredDate: now.addingTimeInterval(Double(idx) + 0.5),
                isTest: false,
                channelId: "\(900 + idx)", channelSeq: Int64(idx * 10 + 2)
            ).withUIRoomRuleAccount()
            let older = (0..<overflow).map { offset -> DoorayNotification in
                let recordID = Int64(idx * 10 + 3 + offset)
                let deliveredDate = now.addingTimeInterval(Double(-offset - 1))
                return DoorayNotification(
                    title: msg1.title, subtitle: nil,
                    body: "Older update \(offset)", deliveredDate: deliveredDate,
                    isTest: false, channelId: msg1.channelId, channelSeq: recordID
                ).withUIRoomRuleAccount()
            }
            var card = ChannelCard(channelId: msg1.channelId, title: msg1.title, messages: [msg2, msg1] + older)
            card.messageDisplayLimit = 2
            return card
        }

        final class MotionStateBox: @unchecked Sendable {
            var value = AccessibilityMotionInput()
        }
        let motionBox = MotionStateBox()
        let cards = (0..<8).map { makeCard(idx: $0, overflow: $0 == 0 ? 3 : 0) }
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 2560, height: 1080),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, backdropOpacity: .normal, dimStandbyMode: true),
            motionInputProvider: { motionBox.value }
        )
        defer { board.close() }

        // 1. Dim standby sets backdropEffectView.state == .inactive
        board.update(snapshot: BoardSnapshot(cards: []), settings: SettingsSnapshot(displayMode: .dedicatedBoard, dimStandbyMode: true))
        XCTAssertEqual(board.backdropEffectStateForTesting, .inactive)

        // 2. Active translucent cards on ultrawide (width=2560) use .active glass & 4-column grid + overflow message count (2 + 3 = 5건)
        board.update(snapshot: BoardSnapshot(cards: cards), settings: SettingsSnapshot(displayMode: .dedicatedBoard, backdropOpacity: .normal))
        board.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(board.backdropEffectStateForTesting, .active)

        let firstViews = board.cardViewsForTesting
        XCTAssertEqual(firstViews.count, 8)
        let rowY0 = firstViews.prefix(4).map { $0.frame.minY }
        XCTAssertEqual(Set(rowY0).count, 1, "Expected 4 cards in first ultrawide row at width=2560")

        let firstCardLabels = collectSubviews(ofType: NSTextField.self, in: firstViews[0]).map(\.stringValue)
        XCTAssertTrue(firstCardLabels.contains("5건"), "Expected totalMessageCount badge '5건'")

        // 3. In-place card view diffing reuses existing BoardCardView object identity when cards update
        let droppedLastCards = Array(cards.dropLast())
        board.update(
            frame: NSRect(x: -5000, y: -5000, width: 2560, height: 1080),
            snapshot: BoardSnapshot(cards: droppedLastCards),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, backdropOpacity: .normal)
        )
        let updatedViews = board.cardViewsForTesting
        XCTAssertEqual(updatedViews.count, 7)
        for idx in 0..<7 {
            XCTAssertTrue(updatedViews[idx] === firstViews[idx], "Card \(idx) view should be reused in place")
        }

        // 4. Solid backdrop & Reduce Transparency both set backdropEffectView.state == .inactive
        board.update(snapshot: BoardSnapshot(cards: droppedLastCards), settings: SettingsSnapshot(displayMode: .dedicatedBoard, backdropOpacity: .solid))
        XCTAssertEqual(board.backdropEffectStateForTesting, .inactive)
        motionBox.value = AccessibilityMotionInput(reduceTransparency: true)
        board.refreshAppearance(settings: SettingsSnapshot(displayMode: .dedicatedBoard, backdropOpacity: .translucent))
        XCTAssertEqual(board.backdropEffectStateForTesting, .inactive)

        // 5. Ephemeral Undo toast bar visibility & tap callback
        var undoCalled = false
        board.onUndoDismissed = { undoCalled = true }
        XCTAssertFalse(board.isUndoToastVisibleForTesting)
        board.showUndoToastForTesting(message: "카드를 확인 처리했습니다")
        XCTAssertTrue(board.isUndoToastVisibleForTesting)
        board.triggerUndoToastTapForTesting()
        XCTAssertFalse(board.isUndoToastVisibleForTesting)
        XCTAssertTrue(undoCalled)

        // 6. VoiceOver custom actions + right-click context menu + disabled PillActionButton state
        let cardView = updatedViews[0]
        XCTAssertTrue(accessibilityDescendants(of: board).contains { $0 === cardView })
        XCTAssertEqual(cardView.accessibilityRole(), .group)
        XCTAssertEqual(cardView.actionButtonsForTesting.count, 5)
        let customActionNames = (cardView.accessibilityCustomActions() ?? []).map(\.name)
        XCTAssertTrue(customActionNames.contains("대화방 열기"))
        XCTAssertTrue(customActionNames.contains("확인 처리"))

        let menuTitles = cardView.contextMenuForTesting().items.map(\.title)
        XCTAssertTrue(menuTitles.contains("이 대화방 숨기기"))
        XCTAssertTrue(menuTitles.contains("확인 처리 (닫기)"))

        let btn = PillActionButton(title: "비활성")
        XCTAssertTrue(btn.isAccessibilityEnabled())
        btn.isEnabled = false
        XCTAssertFalse(btn.isAccessibilityEnabled())
    }

    func testStep4BannerScaleProgressBarSnoozeSurfaceReuseAndHeaderStandbyClock() throws {
        let now = Date()
        let notif = DoorayNotification(
            title: "김개발",
            subtitle: nil,
            body: "확인 부탁드립니다",
            priority: .dm,
            deliveredDate: now,
            isTest: true,
            channelId: "ch-banner"
        )
        var snoozed = false
        let banner = BannerPanel(
            notification: notif,
            settings: SettingsSnapshot(displayMode: .banner, toastDuration: 6.0, fontScalePercent: 115),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            onSnoozeRequested: { _ in snoozed = true }
        )
        defer {
            banner.markClosing()
            banner.close()
        }

        let initialSurfaceId = banner.glassSurfaceIdentifierForTesting
        XCTAssertNotNil(initialSurfaceId)
        banner.scheduleDismiss(after: 6.0)
        XCTAssertTrue(banner.isProgressBarVisibleForTesting)

        let buttons = collectSubviews(ofType: PillActionButton.self, in: banner.contentView!)
        XCTAssertEqual(buttons.count, 3)
        let snoozeBtn = try XCTUnwrap(buttons.first { ($0.toolTip ?? "").contains("다시 알림") })
        _ = snoozeBtn.accessibilityPerformPress()
        XCTAssertTrue(snoozed)

        // Updating banner preserves glass surface instance and hides progress bar when duration == 0
        banner.update(with: notif, settings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, fontScalePercent: 115))
        banner.scheduleDismiss(after: 0)
        XCTAssertEqual(banner.glassSurfaceIdentifierForTesting, initialSurfaceId)
        XCTAssertFalse(banner.isProgressBarVisibleForTesting)

        // Header hides redundant clock in standby (cards.isEmpty) and shows it when cards exist
        let header = BoardHeaderView(boardWidth: 1280, targetDisplayTitle: "Main")
        header.update(
            cards: [],
            snoozedCards: [],
            connectionStatus: .connected,
            undoTitle: nil,
            settings: SettingsSnapshot(),
            targetDisplayTitle: "Main",
            boardWidth: 1280,
            now: now
        )
        XCTAssertTrue(header.isHeaderClockHiddenForTesting)

        let activeCard = ChannelCard(channelId: "c1", title: "김개발", messages: [notif])
        header.update(
            cards: [activeCard],
            snoozedCards: [],
            connectionStatus: .connected,
            undoTitle: nil,
            settings: SettingsSnapshot(),
            targetDisplayTitle: "Main",
            boardWidth: 1280,
            now: now
        )
        XCTAssertFalse(header.isHeaderClockHiddenForTesting)
    }

    func testMilestone3GPURenderingCachingInPlaceReuseAndEnergyTimers() throws {
        // 1. BoardFormatters caches doorayAppIcon per size and formats cleanly across calendar configs
        let iconA = BoardFormatters.doorayAppIcon(size: NSSize(width: 24, height: 24))
        let iconB = BoardFormatters.doorayAppIcon(size: NSSize(width: 24, height: 24))
        let iconC = BoardFormatters.doorayAppIcon(size: NSSize(width: 38, height: 38))
        XCTAssertTrue(iconA === iconB)
        XCTAssertFalse(iconA === iconC)
        _ = BoardFormatters.formatFullDateTime(Date(timeIntervalSince1970: 1_800_000_000), calendar: Calendar(identifier: .gregorian))

        // 2. Ambient P1 breathing animation uses finite 3 cycles (not .infinity), BotTickerBarView reuses instance & shows +N개 더,
        //    BoardCardView highlight fast-path avoids rebuild, clockTimer aligns to minute boundaries
        let now = Date(timeIntervalSince1970: 1_800_000_015) // :15 past minute
        let dmMsg = DoorayNotification(
            title: "김개발",
            subtitle: nil,
            body: "확인 부탁",
            priority: .dm,
            deliveredDate: now,
            isTest: false,
            channelId: "ch-dm", channelSeq: 1001
        )
        let dmCard = ChannelCard(channelId: "ch-dm", title: "김개발", messages: [dmMsg])
        let botCards = (1...6).map { idx in
            let msg = DoorayNotification(
                title: "봇방 \(idx)",
                subtitle: nil,
                body: "알림 \(idx)",
                priority: .bot,
                deliveredDate: now,
                isTest: false,
                channelId: "bot-\(idx)", channelSeq: Int64(2000 + idx)
            )
            return ChannelCard(channelId: "bot-\(idx)", title: "봇방 \(idx)", messages: [msg])
        }

        @MainActor final class LocalMotionBox { var value = AccessibilityMotionInput() }
        let motionBox = LocalMotionBox()
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            motionInputProvider: { motionBox.value },
            nowProvider: { now },
            calendar: Calendar(identifier: .gregorian)
        )
        defer { board.close() }

        board.showWithoutActivating()
        board.update(snapshot: BoardSnapshot(cards: [dmCard] + botCards), settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        if let repeatCount = board.ambientP1RepeatCountForTesting {
            XCTAssertEqual(repeatCount, 3, accuracy: 0.01)
            XCTAssertNotEqual(repeatCount, Float.infinity)
        }
        if let fireInterval = board.clockTimerFireIntervalForTesting {
            XCTAssertGreaterThan(fireInterval, 30.0)
            XCTAssertLessThanOrEqual(fireInterval, 61.0)
        }

        let firstTicker = try XCTUnwrap(board.botTickerViewForTesting)
        let firstCardView = try XCTUnwrap(board.cardViewsForTesting.first)
        let initialRebuildCount = firstCardView.contentRebuildCountForTesting

        let tickerTexts = collectSubviews(ofType: NSTextField.self, in: firstTicker).map(\.stringValue)
        XCTAssertTrue(tickerTexts.contains(where: { $0.contains("+2개 더") }))

        // Highlight-only update preserves card view AND avoids full rebuildContent()
        board.update(
            snapshot: BoardSnapshot(cards: [dmCard] + Array(botCards.prefix(5)), highlightedCardId: dmCard.id),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard)
        )
        let secondTicker = try XCTUnwrap(board.botTickerViewForTesting)
        XCTAssertTrue(firstTicker === secondTicker)
        XCTAssertEqual(firstCardView.contentRebuildCountForTesting, initialRebuildCount)

        // 3. BannerPanel GPU progress transform.scale.x + hover pause remaining fraction + runtime Reduce Transparency switch
        let bannerMotion = LocalMotionBox()
        let banner = BannerPanel(
            notification: dmMsg,
            settings: SettingsSnapshot(displayMode: .banner, toastDuration: 6.0),
            motionInputProvider: { bannerMotion.value }
        )
        defer {
            banner.markClosing()
            banner.close()
        }

        let glassIdBefore = try XCTUnwrap(banner.glassSurfaceIdentifierForTesting)
        banner.scheduleDismiss(after: 6.0)
        XCTAssertTrue(banner.hasGPUProgressAnimationForTesting)

        banner.setHoveredForTesting(true)
        XCTAssertFalse(banner.hasDismissTimerForTesting)
        XCTAssertGreaterThan(banner.progressRemainingFractionForTesting, 0.0)
        XCTAssertLessThanOrEqual(banner.progressRemainingFractionForTesting, 1.0)
        banner.setHoveredForTesting(false)
        XCTAssertTrue(banner.hasDismissTimerForTesting)

        bannerMotion.value = AccessibilityMotionInput(reduceTransparency: true)
        banner.updateSettings(SettingsSnapshot(displayMode: .banner, toastDuration: 6.0))
        let glassIdAfter = try XCTUnwrap(banner.glassSurfaceIdentifierForTesting)
        XCTAssertNotEqual(glassIdBefore, glassIdAfter)
    }

    func testMilestone4InteractionsSwipeTriageDynamicUndoToastStandbyAndHeaderControls() throws {
        // 1. CardScale message limits & SwipeTriagePolicy default maxOffset preservation
        XCTAssertEqual(CardScale.hero.maxMessagesToShow(), 6)
        XCTAssertEqual(CardScale.large.maxMessagesToShow(), 4)
        XCTAssertEqual(SwipeTriagePolicy.clampedVisualOffset(for: 200), 24.0)

        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        let dmNotif = DoorayNotification(
            title: "김개발",
            subtitle: nil,
            body: "김개발: PR 리뷰 부탁드려요",
            sender: "김개발",
            cleanBody: "PR 리뷰 부탁드려요",
            priority: .dm,
            deliveredDate: baseNow,
            isTest: true,
            channelId: "ch-501"
        )
        let extraMessages = (1...7).map { idx in
            DoorayNotification(
                title: "김개발",
                subtitle: nil,
                body: "메시지 \(idx)",
                sender: "김개발",
                cleanBody: "메시지 \(idx)",
                priority: .group,
                deliveredDate: baseNow.addingTimeInterval(TimeInterval(-idx)),
                isTest: true,
                channelId: "ch-501"
            )
        }
        let multiCard = ChannelCard(channelId: "ch-501", title: "김개발", messages: [dmNotif] + extraMessages)

        // 2. mouseUp wasPressed guard + context menu copy/expand + full-card foreground container
        var activated = 0
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 260),
            card: multiCard,
            isHighlighted: true,
            scale: .medium,
            onActivate: { _ in activated += 1 },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onSnooze: { _ in },
            onOpenAttachmentLink: { _ in },
            onToggleExpand: {}
        )
        let dummyWindow = NonActivatingOverlayPanel(
            contentRect: NSRect(x: -5000, y: -5000, width: 440, height: 280)
        )
        defer { dummyWindow.close() }
        dummyWindow.contentView?.addSubview(cardView)
        if let syntheticUp = try? makeMouseUpEvent(in: dummyWindow, at: NSPoint(x: 20, y: 20), from: cardView) {
            cardView.mouseUp(with: syntheticUp)
        }
        XCTAssertEqual(activated, 0, "mouseUp without prior mouseDown must not fire onActivate")

        let menuTitles = cardView.contextMenuForTesting().items.map(\.title)
        XCTAssertTrue(menuTitles.contains("메시지 복사"))
        XCTAssertTrue(menuTitles.contains(where: { $0.contains("펼치기") }))
        XCTAssertNotNil(cardView.foregroundContainerForTesting)

        // BannerCardView wasPressed guard + horizontal swipe-to-dismiss
        let bannerCard = BannerCardView(frame: NSRect(x: 0, y: 0, width: 360, height: 100))
        var bannerActivated = 0
        var bannerDismissed = 0
        bannerCard.onActivate = { _ in bannerActivated += 1 }
        bannerCard.onDismiss = { bannerDismissed += 1 }
        dummyWindow.contentView?.addSubview(bannerCard)
        if let syntheticBannerUp = try? makeMouseUpEvent(in: dummyWindow, at: NSPoint(x: 20, y: 20), from: bannerCard) {
            bannerCard.mouseUp(with: syntheticBannerUp)
        }
        XCTAssertEqual(bannerActivated, 0)
        bannerCard.trackSwipe(phase: .began, dx: 45, dy: 4)
        bannerCard.trackSwipe(phase: .ended, dx: 45, dy: 0)
        XCTAssertEqual(bannerDismissed, 1)

        // VoiceOver help + SegmentedPillControl radioGroup role
        let pill = ClickablePillView()
        pill.toolTip = "도움말 테스트"
        XCTAssertEqual(pill.accessibilityHelp(), "도움말 테스트")
        let seg = SegmentedPillControl(segments: [
            SegmentedPillControl.Segment(title: "A", isSelected: true, onSelect: {}),
            SegmentedPillControl.Segment(title: "B", isSelected: false, onSelect: {}),
        ])
        XCTAssertFalse(seg.isAccessibilityElement())
        XCTAssertEqual(seg.accessibilityRole(), .radioGroup)

        // 3. StandbyView updateClock refreshes snooze countdown dynamically
        let snoozedEntry = SnoozedCard(card: multiCard, wakeAt: baseNow.addingTimeInterval(25 * 60))
        let standby = BoardStandbyView(
            connectionStatus: .connected,
            snoozedCards: [snoozedEntry],
            settings: SettingsSnapshot(),
            dailySummary: nil,
            isDimStandby: false,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(),
            now: baseNow,
            calendar: Calendar(identifier: .gregorian)
        )
        let beforeTexts = collectSubviews(ofType: NSTextField.self, in: standby).map(\.stringValue)
        XCTAssertTrue(beforeTexts.contains(where: { $0.contains("약 25분 뒤") }))
        standby.updateClock(
            now: baseNow.addingTimeInterval(10 * 60),
            calendar: Calendar(identifier: .gregorian),
            dailySummary: nil,
            isDimStandby: false,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput()
        )
        let afterTexts = collectSubviews(ofType: NSTextField.self, in: standby).map(\.stringValue)
        XCTAssertTrue(afterTexts.contains(where: { $0.contains("약 15분 뒤") }))

        // 4. DedicatedBoardPanel undoToastBar dynamically clears BotTickerBarView + Header Pause/Filter pills across widths
        let botMsg = DoorayNotification(title: "CI 봇", subtitle: nil, body: "성공", priority: .bot, deliveredDate: baseNow, isTest: true, channelId: "bot-601")
        let botCard = ChannelCard(channelId: "bot-601", title: "CI 봇", messages: [botMsg])
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly),
            nowProvider: { baseNow }
        )
        defer { board.close() }
        board.update(snapshot: BoardSnapshot(cards: [multiCard]), settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
        let offsetWithoutTicker = board.undoToastBottomOffsetForTesting
        board.update(snapshot: BoardSnapshot(cards: [multiCard, botCard]), settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
        let offsetWithTicker = board.undoToastBottomOffsetForTesting
        XCTAssertGreaterThan(abs(offsetWithTicker), abs(offsetWithoutTicker) + 10)

        for width in [960.0, 720.0] {
            let narrowBoard = DedicatedBoardPanel(
                frame: NSRect(x: -5000, y: -5000, width: width, height: width < 800 ? 1280 : 540),
                settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly),
                nowProvider: { baseNow }
            )
            defer { narrowBoard.close() }
            narrowBoard.update(snapshot: BoardSnapshot(cards: [multiCard]), settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
            narrowBoard.contentView?.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(narrowBoard.headerLeftFrameForTesting.maxX, narrowBoard.headerRightFrameForTesting.minX + 0.5)
        }
    }

    func testMilestone9BoardCardExpandedFillForegroundAndAnimationsPause() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var msgs: [DoorayNotification] = []
        for i in 1...6 {
            msgs.append(NotificationClassifier.makeNotification(
                title: "스펙방",
                subtitle: nil,
                body: "메시지 라인 \(i) 상세 내용입니다",
                deliveredDate: now.addingTimeInterval(Double(i)),
                isTest: false,
                channelId: "ch-m9",
                rule: MentionRule(), explicitSender: "김개발", channelSeq: Int64(700 + i)
            ))
        }
        var card = ChannelCard(channelId: "ch-m9", title: "스펙방", messages: Array(msgs.reversed()))
        card.isSummarizing = true
        let motionBox = LockedBool(false)

        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 340, height: 300),
            card: card,
            isHighlighted: true,
            scale: .medium,
            isDense: false,
            isExpanded: true,
            fontMultiplier: 1.0,
            useDeepLinkOnCardClick: true,
            mentionMatcher: DefaultMentionRangeMatcher(),
            mentionRule: MentionRule(),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: motionBox.value) },
            nowProvider: { now },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
        cardView.layoutSubtreeIfNeeded()

        let scrollViews = collectSubviews(ofType: NSScrollView.self, in: cardView)
        let expandedScroll = try XCTUnwrap(scrollViews.first)
        XCTAssertGreaterThan(expandedScroll.frame.height, 140)

        let foreground = try XCTUnwrap(cardView.foregroundContainerForTesting)
        let fgAlpha = foreground.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } ?? 0
        XCTAssertGreaterThanOrEqual(fgAlpha, 0.75)

        // setAnimationsPaused stops active pulse / shimmer animations
        cardView.triggerBorderPulse()
        cardView.setAnimationsPaused(true)
        XCTAssertNil(cardView.layer?.animation(forKey: "priorityPulse"))
        XCTAssertFalse(cardView.hasActiveShimmerAnimationForTesting)

        // viewDidHide resets swipe/hover state cleanly
        cardView.applySwipeOffsetForTesting(70)
        cardView.viewDidHide()
        XCTAssertEqual(foreground.layer?.affineTransform().tx ?? -1, 0, accuracy: 0.1)
    }

    func testMilestone9DedicatedBoardUndoToastBannerProgressAndHeaderStandby() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        @MainActor final class Flag {
            var reduceTransparency = false
            var reduceMotion = false
        }
        let flags = Flag()
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 920, height: 640),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: flags.reduceMotion, reduceTransparency: flags.reduceTransparency) },
            nowProvider: { now }
        )
        defer { board.close() }

        var manyCards: [ChannelCard] = []
        for i in 1...8 {
            let msg = NotificationClassifier.makeNotification(
                title: "방\(i)",
                subtitle: nil,
                body: i == 1 ? "@김개발 멘션 확인" : "일반 알림 \(i)",
                deliveredDate: now.addingTimeInterval(Double(i)),
                isTest: false,
                channelId: "ch-\(i)",
                rule: MentionRule(keywords: ["@김개발"]), explicitSender: "박리드", channelSeq: Int64(800 + i)
            )
            manyCards.append(ChannelCard(channelId: "ch-\(i)", title: "방\(i)", messages: [msg]))
        }
        let multiMsgsCard = ChannelCard(
            channelId: "ch-1",
            title: "방1",
            messages: manyCards[0].messages + [
                NotificationClassifier.makeNotification(
                    title: "방1", subtitle: nil, body: "두번째",
                    deliveredDate: now.addingTimeInterval(20), isTest: false, channelId: "ch-1",
                    rule: MentionRule(), explicitSender: "김개발", channelSeq: 899
                ),
            ]
        )

        board.update(snapshot: BoardSnapshot(cards: manyCards), settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
        XCTAssertEqual(board.ambientEdgeRemovedOnCompletionForTesting, true)
        XCTAssertGreaterThan(board.scrollObserverCountForTesting, 0)

        // Switching to flat grid (<7 cards) clears scroll observers and live scrolling flag
        board.update(snapshot: BoardSnapshot(cards: [multiMsgsCard]), settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
        XCTAssertEqual(board.scrollObserverCountForTesting, 0)

        // Runtime reduceTransparency toggle rebuilds undoToastSurface
        let beforeGlass = board.isUndoToastOpaqueSurfaceForTesting
        flags.reduceTransparency = true
        board.refreshAppearance(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
        XCTAssertNotEqual(beforeGlass, board.isUndoToastOpaqueSurfaceForTesting)

        // Narrow header retains natural Korean counter ("대화방 N개 · M건")
        XCTAssertTrue(board.headerStatusTextForTesting.contains("대화방 1개"))
        XCTAssertTrue(board.filterCycleButtonHasActiveTintForTesting)

        // BannerCardView custom actions & live horizontal drag snap
        let bannerCard = BannerCardView(frame: NSRect(x: 0, y: 0, width: 340, height: 100))
        XCTAssertEqual(bannerCard.accessibilityCustomActions()?.map(\.name), [])
        bannerCard.applyDragVisualForTesting(deltaX: 70)
        XCTAssertLessThan(bannerCard.alphaValue, 1.0)
        bannerCard.resetDragVisualForTesting()
        XCTAssertEqual(bannerCard.alphaValue, 1.0, accuracy: 0.01)

        // BannerPanel.updateSettings preserves remaining timer progress when toastDuration is unchanged & dims fill on hover
        let bannerPanel = BannerPanel(
            notification: manyCards[0].messages[0],
            settings: SettingsSnapshot(displayMode: .banner, toastDuration: 10.0),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { bannerPanel.close() }
        bannerPanel.setHoveredForTesting(true)
        bannerPanel.updateSettings(SettingsSnapshot(displayMode: .banner, toastDuration: 10.0, fontScalePercent: 115))
        XCTAssertLessThan(bannerPanel.progressFillAlphaForTesting, 0.9)

        // BoardStandbyView dims CTA and subtitle during dimStandby
        let pausedSettings = SettingsSnapshot(isPaused: true, dimStandbyMode: true)
        let standby = BoardStandbyView(
            connectionStatus: .connected,
            snoozedCards: [],
            settings: pausedSettings,
            dailySummary: nil,
            isDimStandby: true,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(),
            now: now,
            calendar: Calendar(identifier: .gregorian)
        )
        let resumeBtn = try XCTUnwrap(collectSubviews(ofType: PillActionButton.self, in: standby).first)
        XCTAssertLessThan(resumeBtn.alphaValue, 0.8)

        // BotTickerBarView updates closeButton height across fontScale changes cleanly
        let botMsg = DoorayNotification(title: "CI", subtitle: nil, body: "완료", priority: .bot, deliveredDate: now, isTest: true, channelId: "b-1")
        let ticker = BotTickerBarView(
            frame: NSRect(x: 0, y: 0, width: 500, height: 38),
            botCards: [ChannelCard(channelId: "b-1", title: "CI", messages: [botMsg])],
            fontMultiplier: 1.0,
            onActivate: { _ in },
            onDismissAll: {}
        )
        let h1 = ticker.closeButtonForTesting.fittingSize.height
        ticker.configure(
            frame: NSRect(x: 0, y: 0, width: 500, height: 48),
            botCards: [ChannelCard(channelId: "b-1", title: "CI", messages: [botMsg])],
            fontMultiplier: 1.25,
            motionInput: AccessibilityMotionInput(),
            onActivate: { _ in },
            onDismissAll: {}
        )
        let h2 = ticker.closeButtonForTesting.fittingSize.height
        XCTAssertGreaterThan(h2, h1)
    }

    func testBannerPanelContextMenuParityAndTimerPause() throws {
        let now = Date()
        let link = try XCTUnwrap(URL(string: "https://example.dooray.com/issues/77"))
        let threadNotif = DoorayNotification(
            title: "플랫폼개발팀 | 배포 스레드",
            subtitle: nil,
            body: "김개발: 배너 컨텍스트 메뉴 확인",
            priority: .dm,
            deliveredDate: now,
            isTest: false,
            channelId: "77",
            attachment: NotificationAttachment(
                title: "이슈 #77",
                text: "상세",
                titleLink: link.absoluteString,
                colorHex: "#0a84ff"
            ),
            thread: ThreadIdentity(channelId: "77", parentRoom: "플랫폼개발팀", topic: "배포 스레드")
        ).withUIRoomRuleAccount()
        let wakeAt = now.addingTimeInterval(7200)
        let banner = BannerPanel(
            notification: threadNotif,
            settings: SettingsSnapshot(displayMode: .banner, toastDuration: 6.0, useDeepLinkOnCardClick: true),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [("오늘 오후 4시 (16:00)", wakeAt)] },
            nowProvider: { now }
        )
        defer {
            banner.markClosing()
            banner.close()
        }

        var activatedOptions: [Bool] = []
        var snoozedSchedules: [SnoozeSchedule] = []
        var mutedCount = 0
        var tempMutedDurations: [TimeInterval] = []
        var toggledVIPCount = 0
        var dismissedCount = 0

        banner.onActivateRequested = { _, opt in activatedOptions.append(opt) }
        banner.onSnoozeScheduleRequested = { _, schedule in snoozedSchedules.append(schedule) }
        banner.onMuteChannelRequested = { _, _ in mutedCount += 1 }
        banner.onMuteChannelTemporarilyRequested = { _, _, dur in tempMutedDurations.append(dur) }
        banner.onToggleVIPRequested = { _, _ in toggledVIPCount += 1 }
        banner.onDismissRequested = { _ in dismissedCount += 1 }

        let menu = banner.contextMenuForTesting()
        let titles = menu.items.map(\.title)
        XCTAssertTrue(titles.contains("대화방 열기"))
        XCTAssertTrue(titles.contains("메시지 복사"))
        XCTAssertTrue(titles.contains("첨부 링크 복사"))
        XCTAssertTrue(titles.contains("VIP 지정"))
        XCTAssertTrue(titles.contains("나중에 다시 보기"))
        XCTAssertTrue(titles.contains("이 글타래 숨기기"))
        XCTAssertTrue(titles.contains("이 글타래 일시 알림 끄기"))
        XCTAssertTrue(titles.contains("배너 닫기"))

        // Perform top-level actions
        if let openIdx = menu.items.firstIndex(where: { $0.title == "대화방 열기" }) {
            menu.dispatchEnabledItem(at: openIdx)
        }
        XCTAssertEqual(activatedOptions, [false])

        if let vipIdx = menu.items.firstIndex(where: { $0.title == "VIP 지정" }) {
            menu.dispatchEnabledItem(at: vipIdx)
        }
        XCTAssertEqual(toggledVIPCount, 1)

        if let snoozeMenu = menu.items.first(where: { $0.title == "나중에 다시 보기" })?.submenu,
           let optIdx = snoozeMenu.items.firstIndex(where: { $0.title == "오늘 오후 4시 (16:00)" }) {
            snoozeMenu.dispatchEnabledItem(at: optIdx)
        }
        XCTAssertEqual(snoozedSchedules, [.at(wakeAt)])

        if let muteIdx = menu.items.firstIndex(where: { $0.title == "이 글타래 숨기기" }) {
            menu.dispatchEnabledItem(at: muteIdx)
        }
        XCTAssertEqual(mutedCount, 1)

        if let tempMenu = menu.items.first(where: { $0.title == "이 글타래 일시 알림 끄기" })?.submenu,
           let oneHourIdx = tempMenu.items.firstIndex(where: { $0.title == "1시간 동안 알림 끄기" }) {
            tempMenu.dispatchEnabledItem(at: oneHourIdx)
        }
        XCTAssertEqual(tempMutedDurations, [3600])

        if let closeIdx = menu.items.firstIndex(where: { $0.title == "배너 닫기" }) {
            menu.dispatchEnabledItem(at: closeIdx)
        }
        XCTAssertEqual(dismissedCount, 1)

        // VIP status toggles menu label & non-thread notification uses "이 대화방 ..."
        let roomNotif = DoorayNotification(
            title: "일반방",
            subtitle: nil,
            body: "메시지",
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "78"
        ).withUIRoomRuleAccount()
        banner.update(with: roomNotif, settings: SettingsSnapshot(displayMode: .banner, vipChannelIds: [uiRoomRuleKey("78")]))
        let roomTitles = banner.contextMenuForTesting().items.map(\.title)
        XCTAssertTrue(roomTitles.contains("VIP 해제"))
        XCTAssertTrue(roomTitles.contains("이 대화방 숨기기"))
        XCTAssertTrue(roomTitles.contains("이 대화방 일시 알림 끄기"))
        XCTAssertFalse(roomTitles.contains("첨부 링크 복사"))

        // Context menu pauses countdown timer while open and resumes on close
        banner.scheduleDismiss(after: 6.0)
        XCTAssertTrue(banner.hasDismissTimerForTesting)
        banner.setContextMenuOpenForTesting(true)
        XCTAssertTrue(banner.isContextMenuOpenForTesting)
        XCTAssertFalse(banner.hasDismissTimerForTesting)
        banner.setContextMenuOpenForTesting(false)
        XCTAssertFalse(banner.isContextMenuOpenForTesting)
        XCTAssertTrue(banner.hasDismissTimerForTesting)
    }

    private final class LockedBool: @unchecked Sendable {
        var value: Bool
        init(_ value: Bool) { self.value = value }
    }

    // MARK: - Banner stacking & coalescing

    /// Dooray thread titles embed the multi-line root message after " | ".
    private static let multiLineThread = ThreadIdentity(
        channelId: "ch-thread",
        parentRoom: "질문방",
        topic: "★공지★ 첫 줄 안내 문구가 길게 이어집니다\n☞즉시 참여☜ 알림에 지친 분들을 위한 ♬안내♬\n※혜택※ 쾌적한 업무 환경◈피드백 환영◈\n☞ https://example.com/very/long/path"
    )
    private static let multiLineThreadTitle = "\(multiLineThread.parentRoom) | \(multiLineThread.topic)"

    private func makeBannerCoordinator(
        settings: SettingsSnapshot,
        reduceMotion: Bool = true
    ) -> OverlayCoordinator {
        let display = DisplayDescriptor(
            displayId: 1,
            name: "TestDisplay",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 900),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 875),
            isPrimary: true
        )
        return OverlayCoordinator(
            displaysProvider: { [display] },
            settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: reduceMotion) }
        )
    }

    private func assertStackedWithoutOverlap(_ panels: [BannerPanel], file: StaticString = #filePath, line: UInt = #line) {
        for panel in panels {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.layoutIfNeeded()
            XCTAssertEqual(panel.frame.height, panel.cardSize.height, accuracy: 0.5, "window grew past its measured card", file: file, line: line)
            XCTAssertEqual(panel.compressedLabelsForTesting, [], "content clipped", file: file, line: line)
            XCTAssertGreaterThanOrEqual(panel.contentBottomInsetForTesting ?? -1, 12, "text runs into the bottom edge", file: file, line: line)
        }
        let frames = panels.map(\.frame).sorted { $0.minY < $1.minY }
        for (lower, upper) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(upper.minY - lower.maxY, 10, accuracy: 0.5, "banners overlap or drift apart", file: file, line: line)
        }
    }

    func testStackedBannersFitTheirContentAndNeverOverlap() {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let link = NotificationAttachment(title: "배포 결과 문서 제목이 아주 길게 이어지는 경우", text: "첫 줄 설명\n둘째 줄 설명\n셋째 줄은 잘려야 함", titleLink: "https://example.dooray.com/1", colorHex: "#ff9f0a")
        let shapes: [DoorayNotification] = [
            DoorayNotification(title: Self.multiLineThreadTitle, subtitle: nil, body: "이원경: 좋습니당", sender: "이원경", cleanBody: "좋습니당", deliveredDate: now, isTest: false, channelId: Self.multiLineThread.channelId, thread: Self.multiLineThread, channelSeq: 1),
            DoorayNotification(title: "[IaaS] 패키지 배달 알림", subtitle: nil, body: "", sender: "문 앞에 두고 갑니다", cleanBody: "✅ 빌드 완료 `service-api`\n패키지(1):\n  `service-api_1.2.3_all.deb`\n넷째 줄", deliveredDate: now, isTest: false, channelId: "2797", channelSeq: 2),
            DoorayNotification(title: "개발팀", subtitle: "긴 부제\n두 번째 줄", body: "", sender: "김개발", cleanBody: String(repeating: "아주 긴 본문 텍스트 내용입니다. ", count: 8), priority: .mention, deliveredDate: now, isTest: false, channelId: "2798", attachment: link, channelSeq: 3),
            DoorayNotification(title: "짧은방", subtitle: nil, body: "안녕", deliveredDate: now, isTest: false, channelId: "2799", channelSeq: 4),
        ]
        for percent in [FontScale.minPercent, FontScale.defaultPercent, FontScale.maxPercent] {
            for position in [BannerPosition.topRight, .bottomRight] {
                let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 0, bannerPosition: position, fontScalePercent: percent)
                let coordinator = makeBannerCoordinator(settings: settings)
                coordinator.apply(shapes.map { .showBanner($0) })
                XCTAssertEqual(coordinator.activeBannerCount, 4)
                assertStackedWithoutOverlap(coordinator.activeBannerPanelsForTesting)

                // Same-id content growth re-measures and restacks siblings.
                var grown = shapes[3]
                grown.cleanBody = String(repeating: "내용이 늘어났습니다. ", count: 10)
                coordinator.apply([.showBanner(grown)])
                assertStackedWithoutOverlap(coordinator.activeBannerPanelsForTesting)
                coordinator.stop()
            }
        }

        let threadBanner = BannerPanel(notification: shapes[0])
        defer { threadBanner.close() }
        XCTAssertEqual(threadBanner.subtitleTextForTesting, "글타래 · ★공지★ 첫 줄 안내 문구가 길게 이어집니다 ☞즉시 참여☜ 알림에 지친 분들을 위한 ♬안내♬ ※혜택※ 쾌적한 업무 환경◈피드백 환영◈ ☞ https://example.com/very/long/path")
        XCTAssertEqual(threadBanner.bodyTextForTesting, "이원경: 좋습니당")
    }

    func testPartialReadBetweenPressAndReleaseDoesNotOpenBanner() throws {
        try assertInterruptedBannerPress(partialRead: true)
    }

    func testNewDeliveryBetweenPressAndReleaseDoesNotExpandBanner() throws {
        try assertInterruptedBannerPress(partialRead: false)
    }

    private func assertInterruptedBannerPress(partialRead: Bool) throws {
        // Bottom anchoring keeps the window-local pointer position steady as the card changes height.
        let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 0, bannerPosition: .bottomRight)
        let overlay = makeBannerCoordinator(settings: settings)
        defer { overlay.stop() }
        let notes = (1...2).map { i in
            DoorayNotification(title: "Room", subtitle: nil, body: "Text \(i)",
                               deliveredDate: Date(timeIntervalSince1970: Double(i)), isTest: false, channelId: "42", channelSeq: Int64(i))
        }
        var opened: [UUID] = []
        overlay.onBannerActivated = { note, _ in opened.append(note.id) }
        overlay.apply(partialRead ? notes.map { .showBanner($0) } : [.showBanner(notes[0])])
        let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        card.layoutSubtreeIfNeeded()
        let point = NSPoint(x: card.bounds.midX, y: 22)
        let down = try makeMouseEvent(type: .leftMouseDown, in: panel, at: point, from: card)
        let screenPoint = panel.convertPoint(toScreen: down.locationInWindow)
        XCTAssertTrue(card.hitTest(card.convert(point, to: card.superview)) === card)
        panel.sendEvent(down)

        overlay.apply([partialRead ? .dismissBanner(notes[0].id) : .showBanner(notes[1])])
        XCTAssertTrue(overlay.activeBannerPanelsForTesting.first === panel)
        XCTAssertTrue(panel.contentView === card)
        card.layoutSubtreeIfNeeded()
        let releasePoint = card.convert(panel.convertPoint(fromScreen: screenPoint), from: nil)
        XCTAssertTrue(card.hitTest(card.convert(releasePoint, to: card.superview)) === card)
        panel.sendEvent(try makeMouseUpEvent(in: panel, at: releasePoint, from: card))

        XCTAssertEqual(opened, [], "A press that started as expand must not open Messenger")
        XCTAssertFalse(panel.isExpanded, "A press that started as open must not expand the group")

        panel.sendEvent(try makeMouseEvent(type: .leftMouseDown, in: panel, at: releasePoint, from: card))
        panel.sendEvent(try makeMouseUpEvent(in: panel, at: releasePoint, from: card))
        XCTAssertEqual(opened, partialRead ? [notes[1].id] : [], "A fresh click uses the updated action")
        XCTAssertEqual(panel.isExpanded, !partialRead)
    }

    func testBannerExpansionKeepsFocusAndDoesNotOpenUntilExplicitAction() throws {
        let overlay = makeBannerCoordinator(settings: SettingsSnapshot(displayMode: .banner, toastDuration: 8))
        defer { overlay.stop() }
        var opened: [Bool] = []
        var dismissed = 0
        overlay.onBannerActivated = { _, option in opened.append(option) }
        overlay.onBannerDismissed = { _ in dismissed += 1 }
        let notes = (1...3).map { i in
            DoorayNotification(title: "Room", subtitle: nil, body: "Text \(i)",
                               deliveredDate: Date(timeIntervalSince1970: Double(i)), isTest: false, channelId: "42", channelSeq: Int64(i))
        }
        overlay.apply([.showBanner(notes[1]), .showBanner(notes[0])])
        let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        card.layoutSubtreeIfNeeded()
        try performClick(on: card, in: panel, at: NSPoint(x: 95, y: 22))
        card.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.isExpanded)
        XCTAssertFalse(panel.canBecomeKey || panel.canBecomeMain || panel.hasDismissTimerForTesting)
        XCTAssertEqual(card.messageList?.rowIDs, Array(notes.prefix(2)).map(\.id))
        let header = try XCTUnwrap(card.expansionHeader)
        let headerPoint = header.convert(NSPoint(x: 10, y: 10), to: card)
        try performClick(on: card, in: panel, at: headerPoint)
        XCTAssertFalse(panel.isExpanded)
        XCTAssertTrue(panel.hasDismissTimerForTesting)
        card.layoutSubtreeIfNeeded()
        let count = try XCTUnwrap(collectSubviews(ofType: NSTextField.self, in: card).first { $0.stringValue == "2건" })
        try performClick(on: card, in: panel, at: count.convert(NSPoint(x: 2, y: 2), to: card))
        overlay.apply([.showBanner(notes[2]), .dismissBanner(notes[0].id)])
        XCTAssertTrue(panel.isExpanded)
        XCTAssertEqual(opened, [])
        XCTAssertEqual(dismissed, 0)
        let open = try XCTUnwrap(card.actionButtons.first { $0.toolTip == "대화방 열기" })
        card.layoutSubtreeIfNeeded()
        let point = NSPoint(x: open.bounds.midX, y: open.bounds.midY)
        for optionPressed in [false, true] {
            panel.sendEvent(try makeMouseEvent(type: .leftMouseDown, in: panel, at: point, from: open,
                                              optionPressed: optionPressed))
            panel.sendEvent(try makeMouseUpEvent(in: panel, at: point, from: open, optionPressed: optionPressed))
        }
        XCTAssertEqual(opened, [false, true], "The footer Open button honors Option on pointer clicks")
        XCTAssertTrue(open.accessibilityPerformPress())
        XCTAssertEqual(opened, [false, true, false], "Assistive activation uses the configured default")
    }

    func testOutOfOrderAttachmentsUseDisplayedLinkInBothStates() throws {
        let latest = try XCTUnwrap(URL(string: "https://example.com/latest"))
        func message(_ id: Int64, url: String?) -> DoorayNotification {
            DoorayNotification(title: "Room", subtitle: nil, body: "Text \(id)",
                               deliveredDate: Date(timeIntervalSince1970: Double(id)), isTest: false, channelId: "42",
                               attachment: NotificationAttachment(title: "File \(id)", text: nil, titleLink: url, colorHex: nil), channelSeq: id)
        }
        for earlierURL: String? in [nil, "https://example.com/earlier"] {
            let displayed = message(2, url: latest.absoluteString)
            let panel = BannerPanel(notification: displayed)
            defer { panel.close() }
            panel.coalesce(message(1, url: earlierURL))
            var links: [URL] = []
            panel.onOpenAttachmentLinkRequested = { source, url in
                XCTAssertEqual(source.notification.id, displayed.id)
                links.append(url)
            }
            let card = try XCTUnwrap(panel.contentView as? BannerCardView)
            XCTAssertTrue(try XCTUnwrap(card.attachmentBoxes.first).accessibilityPerformPress())
            XCTAssertEqual(try MessageCopyMenuTests.copiedText { panel.triggerCopyForTesting() }, latest.absoluteString)
            panel.setExpanded(true, maxHeight: 480)
            let link = try XCTUnwrap(card.actionButtons.first { $0.toolTip == "첨부 링크 열기" })
            XCTAssertTrue(link.accessibilityPerformPress())
            XCTAssertEqual(links, [latest, latest])
            XCTAssertEqual(panel.notification.id, displayed.id)
            XCTAssertEqual(panel.groupedNotifications.map(\.channelSeq), [2, 1])
            XCTAssertEqual(panel.displayMessages.map(\.channelSeq), [1, 2])
        }
    }

    func testExpandedContentOpensExactlyOnce() throws {
        let first = DoorayNotification(title: "Room", subtitle: nil, body: "First",
                                       deliveredDate: Date(timeIntervalSince1970: 1), isTest: false, channelId: "294", channelSeq: 1)
        let photo = DoorayNotification(title: "Room", subtitle: nil, body: "[사진]",
                                       deliveredDate: Date(timeIntervalSince1970: 2), isTest: false, channelId: "294",
                                       attachment: NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil,
                                                                          previewData: Data(base64Encoded: BannerMediaTests.photo)),
                                       channelSeq: 2, mediaKind: .photo)
        let panel = BannerPanel(notification: first)
        defer { panel.close() }
        panel.coalesce(photo)
        panel.displaySummary(CardSummaryResult(text: "사진 공유"))
        var opened: [Bool] = []
        panel.onActivateRequested = { _, option in opened.append(option) }
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        try performClick(on: card, in: panel, at: NSPoint(x: 95, y: 22))
        XCTAssertTrue(panel.isExpanded)
        XCTAssertTrue(opened.isEmpty)
        card.layoutSubtreeIfNeeded()
        let doc = try XCTUnwrap(card.messageList?.documentView)
        let body = try XCTUnwrap(collectSubviews(ofType: NSTextField.self, in: doc).first { $0.stringValue == "First" })
        let preview = try XCTUnwrap(collectSubviews(ofType: BannerMediaPreviewView.self, in: doc).first)
        let summary = try XCTUnwrap(collectSubviews(ofType: BannerSummaryView.self, in: doc).first)
        for view: NSView in [body, preview, summary] {
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: card)
            XCTAssertTrue(card.hitTest(point) === card)
            try performClick(on: card, in: panel, at: point)
            XCTAssertEqual(opened, [false])
            opened.removeAll()
        }
    }

    func testExpandedControlsKeepIndependentTargets() throws {
        let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 0)
        let overlay = makeBannerCoordinator(settings: settings)
        defer { overlay.stop() }
        let url = try XCTUnwrap(URL(string: "https://example.com/document"))
        let notes = (1...2).map { id in
            DoorayNotification(title: "Room", subtitle: nil, body: "Text \(id)",
                               deliveredDate: Date(timeIntervalSince1970: Double(id)), isTest: false, channelId: "42",
                               attachment: NotificationAttachment(title: "문서", text: nil, titleLink: url.absoluteString, colorHex: nil), channelSeq: Int64(id))
        }
        var events: [String] = []
        overlay.onCardSnooze = { [weak overlay] id, schedule in
            XCTAssertEqual(id, notes[1].id)
            XCTAssertEqual(schedule, .after(1800))
            events.append("snooze")
            overlay?.apply(notes.map { .dismissBanner($0.id) })
        }
        overlay.onActivationAction = { action in
            XCTAssertEqual(action, .openExternalURL(url))
            events.append("link")
            return true
        }
        overlay.onBannerActivationSucceeded = { [weak overlay] id in
            XCTAssertEqual(id, notes[1].id)
            overlay?.apply(notes.map { .dismissBanner($0.id) })
        }
        overlay.onBannerDismissed = { _ in events.append("close") }
        overlay.onBannerActivated = { [weak overlay] _, option in
            events.append(option ? "option" : "open")
            overlay?.apply(notes.map { .dismissBanner($0.id) })
        }
        for (tip, expected) in [("첨부 링크 열기", "link"), ("30분 뒤 다시 알림", "snooze"),
                                ("배너 닫기 · 좌우로 쓸거나 드래그", "close"), ("", "option")] {
            overlay.apply(notes.map(BoardEffect.showBanner))
            let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
            let card = try XCTUnwrap(panel.contentView as? BannerCardView)
            card.onToggleExpansion?()
            card.layoutSubtreeIfNeeded()
            XCTAssertTrue(panel.isExpanded)
            if tip.isEmpty {
                try performClick(on: card, in: panel, at: NSPoint(x: 30, y: 50), optionPressed: true)
            } else {
                let button = try XCTUnwrap(card.actionButtons.first { $0.toolTip == tip })
                try performClick(on: button, in: panel, at: NSPoint(x: button.bounds.midX, y: button.bounds.midY))
            }
            XCTAssertEqual(events, [expected])
            events.removeAll()
        }
    }

    func testExpansionPausesRemainingTimeThroughMenuAndPrivacy() throws {
        var now = Date(timeIntervalSince1970: 12345)
        var settings = SettingsSnapshot(displayMode: .banner, toastDuration: 10)
        func note(_ id: Int64) -> DoorayNotification {
            DoorayNotification(title: "Room", subtitle: nil, body: "private \(id)",
                               deliveredDate: now, isTest: false, channelId: "303", channelSeq: id)
        }
        let panel = BannerPanel(notification: note(1), settings: settings, nowProvider: { now },
                                uptimeProvider: { now.timeIntervalSince1970 })
        defer { panel.close() }
        panel.setFrameOrigin(NSPoint(x: -5000, y: -5000))
        panel.coalesce(note(2))
        panel.scheduleDismiss(after: 10)
        now.addTimeInterval(4)
        panel.setExpanded(true, maxHeight: 480)
        XCTAssertEqual(panel.progressRemainingFractionForTesting, 0.6, accuracy: 0.01)
        panel.setContextMenuOpenForTesting(true)
        now.addTimeInterval(15)
        panel.setExpanded(false, maxHeight: 480)
        XCTAssertFalse(panel.hasDismissTimerForTesting)
        panel.setContextMenuOpenForTesting(false)
        XCTAssertTrue(panel.hasDismissTimerForTesting)
        XCTAssertEqual(panel.progressRemainingFractionForTesting, 0.6, accuracy: 0.01)
        panel.setExpanded(true, maxHeight: 480)
        settings.privacyModeEnabled = true
        panel.updateSettings(settings)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        XCTAssertFalse(panel.isExpanded)
        XCTAssertNil(card.onToggleExpansion)
        XCTAssertNil(card.messageList)
        XCTAssertEqual(panel.bodyTextForTesting, "새 알림")
        XCTAssertFalse(card.accessibilitySummary.contains("private"))
        panel.scheduleDismiss(after: 0)
        panel.setHoveredForTesting(false)
        XCTAssertFalse(panel.hasDismissTimerForTesting)
    }

    func testSameConversationBannersCoalesceWithCountAndClearTogether() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 6)
        let coordinator = makeBannerCoordinator(settings: settings, reduceMotion: false)
        defer { coordinator.stop() }
        var dismissedIds: [UUID] = []
        coordinator.onBannerDismissed = { dismissedIds.append($0.id) }

        let replyTexts = ["조금만 더 찾아볼게요", "지금 껐는데 아직 안되네요", "좋습니당"]
        let replies = replyTexts.indices.map { (idx: Int) -> DoorayNotification in
            let text = replyTexts[idx]
            return DoorayNotification(title: Self.multiLineThreadTitle, subtitle: nil, body: "이원경: \(text)", sender: "이원경", cleanBody: text, priority: idx == 0 ? .mention : .group, deliveredDate: now.addingTimeInterval(Double(idx)), isTest: false, channelId: Self.multiLineThread.channelId, thread: Self.multiLineThread, channelSeq: Int64(10 + idx))
        }
        let parentRoom = DoorayNotification(title: "질문방", subtitle: nil, body: "신우영: 기안", deliveredDate: now, isTest: false, channelId: "ch-room", channelSeq: 20)
        let otherRoom = DoorayNotification(title: "다른방", subtitle: nil, body: "김: 안녕", deliveredDate: now, isTest: false, channelId: "ch-other", channelSeq: 21)

        coordinator.apply([.showBanner(replies[0]), .showBanner(replies[1]), .showBanner(parentRoom), .showBanner(otherRoom)])
        coordinator.apply([.showBanner(replies[2])])
        XCTAssertEqual(coordinator.activeBannerCount, 3, "a thread, its parent room and another room stay separate")

        let threadPanel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first { $0.containsNotification(id: replies[0].id) })
        XCTAssertEqual(threadPanel.coalescedMessageCount, 3)
        XCTAssertEqual(threadPanel.countBadgeTextForTesting, "3건")
        XCTAssertEqual(threadPanel.bodyTextForTesting, "이원경: 좋습니당")
        XCTAssertEqual(threadPanel.notification.id, replies[2].id)
        XCTAssertEqual(threadPanel.notification.priority, .mention, "the group keeps its highest priority")
        XCTAssertTrue(threadPanel.accessibilitySummaryForTesting?.hasSuffix("새 메시지 3건") == true)
        XCTAssertTrue(threadPanel.hasDismissTimerForTesting)
        XCTAssertEqual(threadPanel.coalesceAnimationCountForTesting, 2)
        assertStackedWithoutOverlap(coordinator.activeBannerPanelsForTesting)

        // An identical re-delivery under a new id is tracked but does not inflate the count.
        let latest = replies[2]
        let duplicate = DoorayNotification(title: latest.title, subtitle: nil, body: latest.body, sender: latest.sender, cleanBody: latest.cleanBody, deliveredDate: latest.deliveredDate, isTest: false, channelId: latest.channelId, thread: latest.thread, channelSeq: latest.channelSeq)
        coordinator.apply([.showBanner(duplicate)])
        XCTAssertEqual(threadPanel.coalescedMessageCount, 3)
        XCTAssertTrue(threadPanel.containsNotification(id: duplicate.id))
        XCTAssertEqual(threadPanel.coalesceAnimationCountForTesting, 2)

        // Core dismissing merged ids one by one (e.g. read-sync) shrinks the count, then closes the banner.
        coordinator.apply([.dismissBanner(replies[2].id), .dismissBanner(duplicate.id)])
        XCTAssertEqual(threadPanel.countBadgeTextForTesting, "2건")
        XCTAssertEqual(threadPanel.bodyTextForTesting, "이원경: 지금 껐는데 아직 안되네요")
        coordinator.apply([.dismissBanner(replies[0].id), .dismissBanner(replies[1].id)])
        XCTAssertEqual(coordinator.activeBannerCount, 2)

        // Closing a coalesced banner reports the displayed notification once; Core clears its whole group.
        let otherPanel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first { $0.containsNotification(id: otherRoom.id) })
        coordinator.apply([.showBanner(DoorayNotification(title: "다른방", subtitle: nil, body: "김: 또", deliveredDate: now, isTest: false, channelId: "ch-other", channelSeq: 22))])
        XCTAssertEqual(otherPanel.countBadgeTextForTesting, "2건")
        otherPanel.onDismissRequested?(otherPanel)
        XCTAssertEqual(dismissedIds, [otherPanel.notification.id])
        XCTAssertEqual(coordinator.activeBannerCount, 1)
    }

    func testCoalescedBannerUpdateHonorsReduceMotion() {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 6)
        let coordinator = makeBannerCoordinator(settings: settings, reduceMotion: true)
        defer { coordinator.stop() }
        let first = DoorayNotification(title: "개발팀", subtitle: nil, body: "김: 하나", deliveredDate: now, isTest: false, channelId: "ch-1", channelSeq: 1)
        let second = DoorayNotification(title: "개발팀", subtitle: nil, body: "김: 둘", deliveredDate: now, isTest: false, channelId: "ch-1", channelSeq: 2)
        coordinator.apply([.showBanner(first), .showBanner(second)])
        let panel = coordinator.activeBannerPanelsForTesting.first
        XCTAssertEqual(coordinator.activeBannerCount, 1)
        XCTAssertEqual(panel?.countBadgeTextForTesting, "2건")
        XCTAssertEqual(panel?.coalesceAnimationCountForTesting, 0)
    }

    func testMultiLineThreadTopicRendersOnOneLineOutsideBanner() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let parent = "개발팀 공지방"
        let rootText = "★☆긴급 점검 안내☆★ 배포 비용 절감 관련\n☞오늘 18시 이후☜ 서버 재시작 예정입니다\n※주의※ 작업 중 배포 금지\n☞ https://example.com/notice ☜"
        let multiLineTitle = "\(parent) | \(rootText)"
        let thread = ThreadIdentity(channelId: "300300", parentRoom: parent, topic: rootText)
        func makeCard(_ title: String, topic: String? = nil, priority: PriorityTier = .mention) -> ChannelCard {
            let identity = topic.map { ThreadIdentity(channelId: thread.channelId, parentRoom: parent, topic: $0) } ?? thread
            let msg = DoorayNotification(title: title, subtitle: nil, body: "김개발: 확인했습니다", sender: "김개발", cleanBody: "확인했습니다", priority: priority, deliveredDate: now, isTest: false, channelId: thread.channelId, thread: identity, channelSeq: 1).withUIRoomRuleAccount()
            return ChannelCard(channelId: "300300", title: title, messages: [msg])
        }
        func makeCardView(_ card: ChannelCard) -> BoardCardView {
            BoardCardView(
                frame: NSRect(x: 0, y: 0, width: 420, height: 220),
                card: card,
                isHighlighted: false,
                scale: .medium,
                nowProvider: { now },
                onActivate: { _ in },
                onDismiss: {},
                onMute: { _ in },
                onTogglePin: {},
                onOpenAttachmentLink: { _ in }
            )
        }
        let card = makeCard(multiLineTitle)

        // Board card: the `↳ topic` row is one line high and no stacked row overlaps another.
        let multiLineView = makeCardView(card)
        let singleLineView = makeCardView(makeCard("\(parent) | ★☆긴급 점검 안내☆★", topic: "★☆긴급 점검 안내☆★"))
        let topic = try XCTUnwrap(multiLineView.threadTopicTextForTesting)
        XCTAssertFalse(topic.contains("\n"))
        XCTAssertTrue(topic.hasPrefix("★☆긴급 점검 안내☆★ 배포 비용 절감 관련 ☞오늘 18시 이후☜"))
        let multiLineRow = try XCTUnwrap(multiLineView.threadTopicRowFrameForTesting)
        let singleLineRow = try XCTUnwrap(singleLineView.threadTopicRowFrameForTesting)
        XCTAssertEqual(multiLineRow.height, singleLineRow.height, accuracy: 0.5)
        let rows = multiLineView.mainStackRowFramesForTesting
        XCTAssertGreaterThanOrEqual(rows.count, 3)
        for (idx, row) in rows.enumerated() {
            for other in rows.dropFirst(idx + 1) {
                XCTAssertFalse(row.insetBy(dx: 0, dy: 0.5).intersects(other), "\(row) overlaps \(other)")
            }
        }

        // VoiceOver summaries
        for privacy in [false, true] {
            XCTAssertFalse(DefaultBoardPresenter.cardAccessibilitySummary(for: card, privacyModeEnabled: privacy).contains("\n"))
            XCTAssertFalse(DefaultBannerPresenter.accessibilitySummary(for: card.messages[0], privacyModeEnabled: privacy).contains("\n"))
        }

        // Header snoozed menu, bot ticker
        let header = BoardHeaderView(boardWidth: 1180, targetDisplayTitle: "Offscreen Display")
        header.update(
            cards: [],
            snoozedCards: [SnoozedCard(card: card, wakeAt: now.addingTimeInterval(1800))],
            connectionStatus: .connected,
            undoTitle: multiLineTitle,
            settings: SettingsSnapshot(),
            targetDisplayTitle: "Offscreen Display",
            boardWidth: 1180,
            now: now
        )
        XCTAssertFalse(try XCTUnwrap(header.undoToolTipForTesting).contains("\n"))
        let snoozedTitles = header.buildSnoozedMenuForTesting().items.map(\.title)
        XCTAssertTrue(snoozedTitles.contains { $0.hasPrefix("\(parent) | ★☆긴급 점검 안내☆★") })
        XCTAssertFalse(snoozedTitles.contains { $0.contains("\n") })
        let botCard = makeCard(multiLineTitle, priority: .bot)
        let ticker = BotTickerBarView(frame: NSRect(x: 0, y: 0, width: 640, height: 38), botCards: [botCard], onActivate: { _ in }, onDismissAll: {})
        XCTAssertFalse(ticker.summaryTextForTesting.contains("\n"))

        // Board panel: bot ticker menu and mute toast show one line; mute uses the thread ID.
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: DisplayRect(x: 0, y: 0, width: 1280, height: 800), visibleFrame: DisplayRect(x: 0, y: 0, width: 1280, height: 775), isPrimary: true)
        let boardPanel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: SettingsSnapshot(),
            motionInputProvider: { AccessibilityMotionInput() },
            snoozeOptionsProvider: { [] },
            displaysProvider: { [display] },
            nowProvider: { now }
        )
        var muted: [RoomRuleTarget] = []
        boardPanel.onChannelMute = { muted.append($0) }
        boardPanel.update(
            snapshot: BoardSnapshot(cards: [card], snoozedCards: [], dismissedHistory: [], connectionStatus: .connected, displayMode: .dedicatedBoard),
            settings: SettingsSnapshot()
        )
        XCTAssertFalse(boardPanel.botTickerMenuForTesting(for: [botCard]).items.contains { $0.title.contains("\n") })
        boardPanel.triggerCardActionForTesting(.mute, cardId: card.id)
        XCTAssertFalse(boardPanel.undoToastMessageForTesting.contains("\n"))
        XCTAssertEqual(muted, [uiRoomRuleTarget("300300")])

        // Quick Control high-priority and recent rows
        let quickState = QuickControlState(
            settings: SettingsSnapshot(),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: nil,
            targetDisplayName: display.name,
            highPriorityItems: [HighPriorityMenuItem(id: card.id, title: multiLineTitle, priority: .mention, snippet: "확인했습니다")],
            recentItems: [RecentNotificationMenuItem(id: card.messages[0].id, title: multiLineTitle, sender: "김개발", snippet: "확인했습니다", priority: .mention, deliveredDate: now, isCurrentlyVisible: true)],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 1,
            pausedArrivalCount: 0,
            pausedCatchUpSummary: nil,
            hasPinnedCards: false,
            hasUnpinnedCards: true,
            isSummarizerAvailable: false,
            summarizerAvailability: .unsupportedOS,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.12.0",
            now: now,
            calendar: Calendar(identifier: .gregorian)
        )
        let quickPanel = QuickControlPanel(callbacks: QuickControlCallbacks())
        defer { quickPanel.dismiss() }
        quickPanel.show(
            anchoredTo: NSRect(x: 800, y: 760, width: 28, height: 22),
            state: quickState,
            visibleFrameOverride: NSRect(x: 0, y: 0, width: 1280, height: 775)
        )
        quickPanel.simulateRecentDrawerToggleForTesting()
        let quickRows = quickPanel.highPriorityRowLabelsListForTesting + quickPanel.recentDrawerRowLabelsListForTesting
        XCTAssertEqual(quickRows.count, 2)
        XCTAssertFalse(quickRows.contains { $0.contains("\n") })
        XCTAssertTrue(quickRows.allSatisfy { $0.hasPrefix("\(parent) | ") })
        var confirmedState = quickState
        confirmedState.highPriorityItems = [
            HighPriorityMenuItem(id: card.id, title: multiLineTitle, priority: .mention, snippet: "확인했습니다", thread: thread),
        ]
        confirmedState.recentItems = [
            RecentNotificationMenuItem(id: card.messages[0].id, title: multiLineTitle, sender: "김개발", snippet: "확인했습니다", priority: .mention, deliveredDate: now, isCurrentlyVisible: true, thread: thread),
        ]
        quickPanel.update(state: confirmedState)
        let confirmedRows = quickPanel.highPriorityRowLabelsListForTesting + quickPanel.recentDrawerRowLabelsListForTesting
        XCTAssertEqual(confirmedRows.count, 2)
        XCTAssertTrue(confirmedRows.allSatisfy { $0.hasPrefix("\(parent) · ") && !$0.contains("\n") })

        var maskedState = quickState
        maskedState.settings.privacyModeEnabled = true
        quickPanel.update(state: maskedState)
        let literalTitle = multiLineTitle.split(whereSeparator: \.isNewline).joined(separator: " ")
        XCTAssertEqual(quickPanel.highPriorityRowLabelsListForTesting, [literalTitle])
        XCTAssertEqual(quickPanel.recentDrawerRowLabelsListForTesting, [literalTitle])

        var maskedThreadState = confirmedState
        maskedThreadState.settings.privacyModeEnabled = true
        quickPanel.update(state: maskedThreadState)
        XCTAssertEqual(quickPanel.highPriorityRowLabelsListForTesting, [parent])
        XCTAssertEqual(quickPanel.recentDrawerRowLabelsListForTesting, [parent])
    }

    func testRetainedBannerRoomActionsAcceptRenameButRejectDifferentRoomWithSameName() throws {
        let id = UUID()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let settings = SettingsSnapshot(displayMode: .banner)
        func note(title: String, room: String) -> DoorayNotification {
            DoorayNotification(
                id: id, title: title, subtitle: nil, body: "Review requested", deliveredDate: date,
                isTest: false, channelId: room, channelSeq: 1
            ).withUIRoomRuleAccount()
        }
        let panel = BannerPanel(notification: note(title: "Shared room", room: "2201"), settings: settings)
        defer { panel.close() }
        var muted: [RoomRuleTarget] = []
        var promoted: [RoomRuleTarget] = []
        panel.onMuteChannelRequested = { _, target in muted.append(target) }
        panel.onToggleVIPRequested = { _, target in promoted.append(target) }
        let menu = panel.contextMenuForTesting()
        let hide = try XCTUnwrap(menu.items.firstIndex { $0.title == "이 대화방 숨기기" })
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        let vip = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "VIP 지정" })

        panel.update(with: note(title: "Renamed room", room: "2201"), settings: settings)
        menu.dispatchEnabledItem(at: hide)
        XCTAssertTrue(vip.handler?() == true)
        XCTAssertEqual(muted, [uiRoomRuleTarget("2201")])
        XCTAssertEqual(promoted, [uiRoomRuleTarget("2201")])

        panel.update(with: note(title: "Shared room", room: "2202"), settings: settings)
        menu.dispatchEnabledItem(at: hide)
        XCTAssertFalse(vip.handler?() == true)
        XCTAssertEqual(muted, [uiRoomRuleTarget("2201")])
        XCTAssertEqual(promoted, [uiRoomRuleTarget("2201")])
    }

    func testCoalescedBannerContextMenuCopiesAllMergedMessages() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let first = DoorayNotification(
            title: "플랫폼개발팀",
            subtitle: nil,
            body: "김개발: 배포 준비 완료",
            sender: "김개발",
            cleanBody: "배포 준비 완료",
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "8801", channelSeq: 501
        )
        let duplicate = DoorayNotification(
            title: "플랫폼개발팀",
            subtitle: nil,
            body: "김개발: 배포 준비 완료",
            sender: "김개발",
            cleanBody: "배포 준비 완료",
            priority: .group,
            deliveredDate: now.addingTimeInterval(3),
            isTest: false,
            channelId: "8801", channelSeq: first.channelSeq
        )
        let second = DoorayNotification(
            title: "플랫폼개발팀",
            subtitle: nil,
            body: "박리드: @김개발 지금 배포하세요",
            sender: "박리드",
            cleanBody: "@김개발 지금 배포하세요",
            priority: .mention,
            deliveredDate: now.addingTimeInterval(65),
            isTest: false,
            channelId: "8801", channelSeq: 503
        )

        let banner = BannerPanel(
            notification: first,
            settings: SettingsSnapshot(displayMode: .banner),
            calendar: cal
        )
        defer { banner.close() }

        let singleMenu = banner.contextMenuForTesting()
        XCTAssertFalse(singleMenu.items.contains(where: { $0.title.contains("묶인 메시지 모두 복사") }))

        banner.coalesce(duplicate)
        banner.coalesce(second)
        XCTAssertEqual(banner.coalescedMessageCount, 2)

        let mergedMenu = banner.contextMenuForTesting()
        let copyAllIdx = try XCTUnwrap(mergedMenu.items.firstIndex(where: { $0.title == "묶인 메시지 모두 복사 (2건)" }))
        let copied = try XCTUnwrap(MessageCopyMenuTests.copiedText { mergedMenu.dispatchEnabledItem(at: copyAllIdx) })
        let t1 = BoardFormatters.formatTime(first.deliveredDate, calendar: cal)
        let t2 = BoardFormatters.formatTime(second.deliveredDate, calendar: cal)
        XCTAssertEqual(copied, "[플랫폼개발팀]\n(\(t1)) 김개발: 배포 준비 완료\n(\(t2)) 박리드: @김개발 지금 배포하세요")

        XCTAssertTrue(banner.removeNotification(id: second.id))
        let repeated = DoorayNotification(title: first.title, subtitle: nil, body: first.body,
                                          sender: first.sender, cleanBody: first.cleanBody, deliveredDate: now,
                                          isTest: false, channelId: first.channelId, channelSeq: 502)
        banner.coalesce(repeated)
        XCTAssertEqual(banner.displayMessages.map(\.id), [first.id, repeated.id])
        let menu = banner.contextMenuForTesting()
        let repeatedText = try MessageCopyMenuTests.copiedText {
            menu.dispatchEnabledItem(at: try XCTUnwrap(menu.items.firstIndex { $0.title.contains("모두 복사 (2건)") }))
        }
        XCTAssertEqual(repeatedText?.components(separatedBy: first.cleanBody).count, 3)
    }
}
