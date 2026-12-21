import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import ObjectiveC
import XCTest

@MainActor
final class Wave4RenderAndGlassUITests: XCTestCase {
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

    func testBoardCardViewPatchesSummaryPinVIPInPlaceAndMultipliesDecayPressAlpha() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let msg = DoorayNotification(
            recId: 100,
            title: "플랫폼팀",
            subtitle: nil,
            body: "김개발: \(String(repeating: "긴 업무 논의 내용입니다. ", count: 8))",
            sender: "김개발",
            cleanBody: String(repeating: "긴 업무 논의 내용입니다. ", count: 8),
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "1001"
        )
        var card = ChannelCard(channelId: "1001", title: "플랫폼팀", messages: [msg], isPinned: false, isVIP: false)
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 220),
            card: card,
            isHighlighted: false,
            scale: .medium,
            motionInputProvider: { AccessibilityMotionInput() },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )

        let baselineRebuilds = cardView.contentRebuildCountForTesting

        // 1. Patch isSummarizing: true without full subview teardown
        card.isSummarizing = true
        cardView.configure(
            frame: NSRect(x: 0, y: 0, width: 460, height: 220),
            card: card,
            isHighlighted: false,
            scale: .medium,
            isDense: false,
            isExpanded: false,
            fontMultiplier: 1.0,
            useDeepLinkOnCardClick: true,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule()
        )
        XCTAssertEqual(cardView.contentRebuildCountForTesting, baselineRebuilds)
        XCTAssertEqual(cardView.summaryLabelTextForTesting, "요약 생성 중…")

        // 2. Patch summaryText + actionTag + isPinned + isVIP + highlight without full teardown
        card.isSummarizing = false
        card.summaryText = "API 게이트웨이 배포 완료"
        card.summaryActionTag = "확인"
        card.isPinned = true
        card.isVIP = true
        cardView.configure(
            frame: NSRect(x: 0, y: 0, width: 460, height: 220),
            card: card,
            isHighlighted: true,
            scale: .medium,
            isDense: false,
            isExpanded: false,
            fontMultiplier: 1.0,
            useDeepLinkOnCardClick: true,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule()
        )
        XCTAssertEqual(cardView.contentRebuildCountForTesting, baselineRebuilds)
        XCTAssertEqual(cardView.summaryLabelTextForTesting, "API 게이트웨이 배포 완료")
        XCTAssertEqual(cardView.summaryActionTagTextForTesting, "확인")
        XCTAssertTrue(cardView.isPinBadgeVisibleForTesting)

        // 3. Decay press feedback must multiply current alpha (0.68 * 0.88 <= 0.62) rather than jump to 0.88
        cardView.applyDecay(alpha: 0.68)
        let hostWin = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 500, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
        hostWin.contentView?.addSubview(cardView)
        let downEvent = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 100, y: 100),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: hostWin.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        ))
        cardView.mouseDown(with: downEvent)
        XCTAssertLessThan(cardView.mainContentAlphaForTesting, 0.65)
    }

    func testDedicatedBoardPanelReusesStandbyViewAcrossUpdatesAndPausesUndoToastOnHover() {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)
        var settings = SettingsSnapshot()
        settings.displayMode = .dedicatedBoard
        let display = DisplayDescriptor(
            displayId: 91,
            name: "Standby Display",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
            isPrimary: false
        )
        let panel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            motionInputProvider: { AccessibilityMotionInput() },
            displaysProvider: { [display] },
            nowProvider: { clock },
            calendar: Calendar(identifier: .gregorian)
        )
        panel.update(snapshot: BoardSnapshot(watcherStatus: .initializing), settings: settings, highlightedCardId: nil, pulseHighPriority: false)
        XCTAssertEqual(panel.standbyViewRebuildCountForTesting, 1)

        // Second update in standby (watcher becomes healthy + pause toggled) reuses the same BoardStandbyView
        settings.isPaused = true
        panel.update(
            snapshot: BoardSnapshot(watcherStatus: .watching(appId: 1, lastRecId: 10)),
            settings: settings,
            highlightedCardId: nil,
            pulseHighPriority: false
        )
        XCTAssertEqual(panel.standbyViewRebuildCountForTesting, 1)

        // Snooze undo toast includes wake time HH:mm and pauses auto-hide while hovered
        let card = ChannelCard(
            channelId: "c1",
            title: "백엔드팀",
            messages: [
                DoorayNotification(recId: 1, title: "백엔드팀", subtitle: nil, body: "메시지", priority: .group, deliveredDate: clock, isTest: false, channelId: "c1"),
            ]
        )
        panel.update(snapshot: BoardSnapshot(cards: [card], watcherStatus: .watching(appId: 1, lastRecId: 10)), settings: settings, highlightedCardId: nil, pulseHighPriority: false)
        panel.triggerCardActionForTesting(.snooze(30 * 60), cardId: card.id)
        XCTAssertTrue(panel.isUndoToastVisibleForTesting)
        XCTAssertTrue(panel.undoToastMessageForTesting.contains(":"))

        panel.setUndoToastHoveredForTesting(true)
        XCTAssertFalse(panel.hasScheduledUndoDismissForTesting)
        panel.setUndoToastHoveredForTesting(false)
        XCTAssertTrue(panel.hasScheduledUndoDismissForTesting)
    }

    func testBannerPanelPatchesEnrichedAttachmentInPlaceWithoutRebuildingTitleLabel() {
        let base = DoorayNotification(
            recId: 10,
            title: "Jenkins",
            subtitle: nil,
            body: "build-job",
            cleanBody: "build-job",
            priority: .bot,
            deliveredDate: Date(timeIntervalSince1970: 1_800_000_000),
            isTest: false,
            channelId: "10"
        )
        let panel = BannerPanel(notification: base, settings: SettingsSnapshot(displayMode: .banner))
        let initialBuilds = panel.contentRebuildCountForTesting
        let initialTitleId = panel.titleLabelIdentifierForTesting

        var enriched = base
        enriched.attachment = NotificationAttachment(title: "Release #42", text: "성공", titleLink: "https://example.com/42", colorHex: "#00cc66")
        panel.update(with: enriched, settings: SettingsSnapshot(displayMode: .banner))

        XCTAssertEqual(panel.contentRebuildCountForTesting, initialBuilds)
        XCTAssertEqual(panel.titleLabelIdentifierForTesting, initialTitleId)
        XCTAssertEqual(panel.attachmentTitleForTesting, "Release #42 ↗")
    }

    func testEnablingReduceMotionStopsActiveBoardPriorityPulse() throws {
        @MainActor final class MotionFlag {
            var reduceMotion = false
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let motion = MotionFlag()
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        let board = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 920, height: 640),
            settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: motion.reduceMotion) },
            nowProvider: { now }
        )
        defer { board.close() }

        let card = ChannelCard(channelId: "pulse", title: "배포방", messages: [
            DoorayNotification(
                recId: 1, title: "배포방", subtitle: nil, body: "확인 요청",
                priority: .mention, deliveredDate: now, isTest: true, channelId: "pulse"
            )
        ])
        board.update(snapshot: BoardSnapshot(cards: [card]), settings: settings)
        board.setOcclusionVisible(true)
        let cardView = try XCTUnwrap(board.cardViewsForTesting.first)
        board.jumpToFirstHighPriorityCard()
        XCTAssertNotNil(cardView.layer?.animation(forKey: "priorityPulse"))

        // An ordinary repaint must not interrupt an active pulse.
        board.refreshAppearance()
        XCTAssertNotNil(board.cardViewsForTesting.first?.layer?.animation(forKey: "priorityPulse"))

        motion.reduceMotion = true
        board.refreshAppearance()
        let refreshedView = try XCTUnwrap(board.cardViewsForTesting.first)
        XCTAssertNil(refreshedView.layer?.animation(forKey: "priorityPulse"))

        // Verify separately that the preference already blocks new pulses.
        refreshedView.setAnimationsPaused(true)
        refreshedView.setAnimationsPaused(false)
        board.jumpToFirstHighPriorityCard()
        XCTAssertNil(refreshedView.layer?.animation(forKey: "priorityPulse"))
    }

    func testQuickControlSnoozeMenuUsesCurrentDayWithoutStateUpdate() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 4)))
        let beforeMidnight = calendar.startOfDay(for: now).addingTimeInterval(-60)
        let wakeAt = try XCTUnwrap(calendar.date(bySettingHour: 9, minute: 0, second: 0, of: now))
        let card = ChannelCard(channelId: "review", title: "업무방", messages: [
            DoorayNotification(
                recId: 1, title: "업무방", subtitle: nil, body: "확인 요청",
                priority: .group, deliveredDate: beforeMidnight, isTest: true, channelId: "review"
            )
        ])
        let state = QuickControlState(
            settings: SettingsSnapshot(),
            watcherStatus: .watching(appId: 1, lastRecId: 1),
            displays: [], resolvedDisplay: nil, targetDisplayName: "기본 화면",
            highPriorityItems: [], recentItems: [], dismissedHistory: [],
            snoozedCards: [SnoozedCard(card: card, wakeAt: wakeAt)], recentTitles: [],
            visibleCount: 0, pausedArrivalCount: 0, hasPinnedCards: false, hasUnpinnedCards: false,
            isSummarizerAvailable: false, updateStatus: .idle, loginItemState: nil,
            appVersion: "1.15.0", now: beforeMidnight, calendar: calendar
        )
        var current = beforeMidnight
        let panel = QuickControlPanel(
            callbacks: QuickControlCallbacks(),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { current }
        )
        let visibleFrame = NSRect(x: -5000, y: -5000, width: 960, height: 640)
        panel.show(
            anchoredTo: NSRect(x: -4100, y: -4420, width: 40, height: 24),
            state: state, visibleFrameOverride: visibleFrame
        )
        defer { panel.dismiss() }

        // Capture the real button's menu without starting AppKit tracking or posting events.
        let selector = #selector(NSMenu.popUp(positioning:at:in:))
        let method = try XCTUnwrap(class_getInstanceMethod(NSMenu.self, selector))
        var titles: [String] = []
        let capture: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, _ in
            titles = menu.items.map(\.title)
            return false
        }
        let replacement = imp_implementationWithBlock(capture)
        let original = method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }

        func openSnoozeMenu() throws -> [String] {
            titles = []
            let root = try XCTUnwrap(panel.contentView)
            let button = try XCTUnwrap(collectSubviews(ofType: PillActionButton.self, in: root).first {
                $0.toolTip == "보류 중인 카드 목록 열기"
            })
            XCTAssertTrue(button.accessibilityPerformPress())
            return titles
        }

        XCTAssertEqual(try openSnoozeMenu(), ["업무방 (내일 09:00 복귀 · 지금 보기)"])
        current = now
        XCTAssertEqual(try openSnoozeMenu(), ["업무방 (09:00 복귀 · 지금 보기)"])
    }

    func testQuickControlPanelSkipsNoOpUpdatesAndAvoidsNestedScrollViewOnShortScreen() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let panel = QuickControlPanel(callbacks: QuickControlCallbacks())
        let recents = (0..<10).map { i in
            RecentNotificationMenuItem(
                id: UUID(),
                title: "대화방 \(i)",
                sender: "김개발",
                snippet: "메시지 \(i)",
                priority: .group,
                deliveredDate: now.addingTimeInterval(TimeInterval(-i * 30)),
                isCurrentlyVisible: false
            )
        }
        let state1 = QuickControlState(
            settings: SettingsSnapshot(),
            watcherStatus: .watching(appId: 1, lastRecId: 10),
            displays: [],
            resolvedDisplay: nil,
            targetDisplayName: "기본 화면",
            highPriorityItems: [],
            recentItems: recents,
            dismissedHistory: [],
            snoozedCards: [],
            recentTitles: [],
            visibleCount: 0,
            pausedArrivalCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: false,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        let shortVisible = NSRect(x: -5000, y: -5000, width: 960, height: 500)
        panel.show(anchoredTo: NSRect(x: -4100, y: -4540, width: 40, height: 24), state: state1, visibleFrameOverride: shortVisible)
        let afterShowCount = panel.rebuildCountForTesting

        // Same render state with bumped unused `now` drift should NOT rebuild QuickControlPanel
        let state2 = QuickControlState(
            settings: state1.settings,
            watcherStatus: state1.watcherStatus,
            displays: state1.displays,
            resolvedDisplay: state1.resolvedDisplay,
            targetDisplayName: state1.targetDisplayName,
            highPriorityItems: state1.highPriorityItems,
            recentItems: state1.recentItems,
            dismissedHistory: state1.dismissedHistory,
            snoozedCards: state1.snoozedCards,
            recentTitles: state1.recentTitles,
            visibleCount: state1.visibleCount,
            pausedArrivalCount: state1.pausedArrivalCount,
            hasPinnedCards: state1.hasPinnedCards,
            hasUnpinnedCards: state1.hasUnpinnedCards,
            isSummarizerAvailable: state1.isSummarizerAvailable,
            updateStatus: state1.updateStatus,
            loginItemState: state1.loginItemState,
            appVersion: state1.appVersion,
            now: now.addingTimeInterval(2),
            calendar: cal
        )
        panel.update(state: state2)
        XCTAssertEqual(panel.rebuildCountForTesting, afterShowCount)

        // Expanding recent drawer on 960x500 screen must NOT nest NSScrollView inside panelFallbackScrollView
        panel.simulateRecentDrawerToggleForTesting()
        XCTAssertTrue(panel.isUsingScrollFallbackForTesting)
        if let root = panel.contentView {
            let scrolls = collectSubviews(ofType: NSScrollView.self, in: root)
            XCTAssertEqual(scrolls.count, 1)
        }
        panel.dismiss()
    }

    func testGlassSurfaceCleanlinessAndStatusIconPaletteWithUnreadTitles() {
        let opaque = GlassSurfaceFactory.makeSurface(
            frame: NSRect(x: 0, y: 0, width: 200, height: 80),
            cornerRadius: 12,
            reduceTransparency: true
        )
        XCTAssertEqual(opaque.container.layer?.backgroundColor?.alpha ?? 0, 1.0, accuracy: 0.001)

        if #available(macOS 26.0, *) {
            let glass = GlassSurfaceFactory.makeSurface(
                frame: NSRect(x: 0, y: 0, width: 200, height: 80),
                cornerRadius: 12,
                reduceTransparency: false
            )
            XCTAssertEqual(glass.container.layer?.masksToBounds ?? false, false)
        }

        let state = StatusIconPresenter.build(
            settings: SettingsSnapshot(),
            watcherStatus: .watching(appId: 1, lastRecId: 1),
            visibleCount: 2,
            visibleHighPriorityCount: 1,
            now: Date(),
            calendar: Calendar(identifier: .gregorian),
            highestPriority: .mention,
            topUnreadTitles: ["장애 대응방", "백엔드팀"]
        )
        XCTAssertEqual(state.badgeTint, .mention)
        XCTAssertTrue(state.tooltip.contains("장애 대응방"))
        XCTAssertTrue(state.tooltip.contains("백엔드팀"))
    }
}
