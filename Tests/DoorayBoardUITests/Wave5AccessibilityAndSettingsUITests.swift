import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class Wave5AccessibilityAndSettingsUITests: XCTestCase {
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

    func testBoardCardViewLiveAccessibilityRefreshOverduePrefixAndExtendedActions() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // Old DM (> 30m ago -> overdue)
        let dm = DoorayNotification(
            title: "홍길동",
            subtitle: nil,
            body: "확인 부탁드립니다",
            cleanBody: "확인 부탁드립니다",
            priority: .dm,
            deliveredDate: now.addingTimeInterval(-3600),
            isTest: false,
            channelId: "180", channelSeq: 10
        )
        let dm2 = DoorayNotification(
            title: "홍길동",
            subtitle: nil,
            body: "두 번째 메시지",
            cleanBody: "두 번째 메시지",
            priority: .dm,
            deliveredDate: now.addingTimeInterval(-1900),
            isTest: false,
            channelId: "180", channelSeq: 11
        ).withUIRoomRuleAccount()
        let card = ChannelCard(channelId: "180", title: "홍길동", messages: [dm.withUIRoomRuleAccount(), dm2], isVIP: false)

        @MainActor
        final class MotionBox {
            var value = AccessibilityMotionInput(
                reduceMotion: false,
                lowPowerMode: false,
                increaseContrast: false,
                reduceTransparency: false,
                differentiateWithoutColor: false
            )
        }
        let motionBox = MotionBox()

        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 460, height: 260),
            card: card,
            isHighlighted: false,
            scale: .medium,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule(),
            motionInputProvider: { motionBox.value },
            nowProvider: { now },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onToggleVIP: { _ in },
            onSnooze: { _ in },
            onOpenAttachmentLink: { _ in }
        )

        let initialTimeTexts = collectSubviews(ofType: NSTextField.self, in: cardView).map(\.stringValue)
        XCTAssertFalse(initialTimeTexts.contains { $0.contains("지연 · ") })
        let initialAlpha = cardView.secondaryLabelAlphaForTesting

        // Toggle Increase Contrast, Reduce Transparency, and Differentiate Without Color LIVE without structural card change
        motionBox.value = AccessibilityMotionInput(
            reduceMotion: true,
            lowPowerMode: false,
            increaseContrast: true,
            reduceTransparency: true,
            differentiateWithoutColor: true
        )
        cardView.configure(
            frame: NSRect(x: 0, y: 0, width: 460, height: 260),
            card: card,
            isHighlighted: false,
            scale: .medium,
            isDense: false,
            isExpanded: false,
            fontMultiplier: 1.0,
            useDeepLinkOnCardClick: true,
            privacyModeEnabled: false,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule()
        )
        cardView.updateRelativeTime(now: now)

        XCTAssertGreaterThan(cardView.secondaryLabelAlphaForTesting, initialAlpha)
        let updatedTexts = collectSubviews(ofType: NSTextField.self, in: cardView).map(\.stringValue)
        XCTAssertTrue(updatedTexts.contains { $0.contains("지연 · ") }, "Overdue card should display '지연 · ' text prefix under differentiateWithoutColor")

        let actionNames = (cardView.accessibilityCustomActions() ?? []).map(\.name)
        XCTAssertTrue(actionNames.contains("대화방 열기"))
        XCTAssertTrue(actionNames.contains("상단 고정"))
        XCTAssertTrue(actionNames.contains("메시지 복사"))
        XCTAssertTrue(actionNames.contains { $0.contains("VIP") })
        XCTAssertTrue(actionNames.contains("이 대화방 숨기기"))
        XCTAssertTrue(actionNames.contains("확인 처리"))
    }

    func testStatusIconPresenterDifferentiateWithoutColorDistinguishesMentionAndDM() {
        let now = Date()
        let defaultMention = StatusIconPresenter.build(
            settings: SettingsSnapshot(),
            connectionStatus: .connected,
            visibleCount: 2,
            visibleHighPriorityCount: 2,
            now: now,
            calendar: .autoupdatingCurrent,
            highestPriority: .mention,
            differentiateWithoutColor: false
        )
        let shapeMention = StatusIconPresenter.build(
            settings: SettingsSnapshot(),
            connectionStatus: .connected,
            visibleCount: 2,
            visibleHighPriorityCount: 2,
            now: now,
            calendar: .autoupdatingCurrent,
            highestPriority: .mention,
            differentiateWithoutColor: true
        )
        let shapeDM = StatusIconPresenter.build(
            settings: SettingsSnapshot(),
            connectionStatus: .connected,
            visibleCount: 2,
            visibleHighPriorityCount: 1,
            now: now,
            calendar: .autoupdatingCurrent,
            highestPriority: .dm,
            differentiateWithoutColor: true
        )
        XCTAssertEqual(defaultMention.symbolName, "bell.badge.fill")
        XCTAssertEqual(shapeMention.symbolName, "exclamationmark.bubble.fill")
        XCTAssertEqual(shapeDM.symbolName, "bell.badge.fill")
        XCTAssertNotEqual(shapeMention.symbolName, shapeDM.symbolName)
    }

    func testBoardHeaderMotionProviderStripsEmojisAndShowsMentionDMCount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let m1 = DoorayNotification(title: "멘션방", subtitle: nil, body: "@개발자", cleanBody: "@개발자", priority: .mention, deliveredDate: now, isTest: false, channelId: "m-1", channelSeq: 1)
        let m2 = DoorayNotification(title: "김디엠", subtitle: nil, body: "안녕", cleanBody: "안녕", priority: .dm, deliveredDate: now, isTest: false, channelId: "d-1", channelSeq: 2)
        let c1 = ChannelCard(channelId: "m-1", title: "멘션방", messages: [m1])
        let c2 = ChannelCard(channelId: "d-1", title: "김디엠", messages: [m2])

        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.isPaused = true

        let header = BoardHeaderView(
            boardWidth: 1280,
            targetDisplayTitle: "Main",
            motionInputProvider: { AccessibilityMotionInput(increaseContrast: true, differentiateWithoutColor: true) }
        )
        header.frame = NSRect(x: 0, y: 0, width: 1280, height: 48)
        header.update(
            cards: [c1, c2],
            snoozedCards: [],
            connectionStatus: .connected,
            undoTitle: nil,
            settings: settings,
            targetDisplayTitle: "Main",
            boardWidth: 1280,
            now: now
        )

        let pills = collectSubviews(ofType: ClickablePillView.self, in: header).filter { !$0.isHidden }
        for pill in pills {
            if let vo = pill.accessibilityLabel() {
                XCTAssertFalse(vo.contains("⏸"))
                XCTAssertFalse(vo.contains("🌙"))
                XCTAssertFalse(vo.contains("●"))
            }
        }
        let labels = collectSubviews(ofType: NSTextField.self, in: header).map(\.stringValue)
        XCTAssertTrue(labels.contains { $0.contains("@멘션") && $0.contains("DM") })
    }

    func testBannerStandbyAndQuickControlAccessibilityEnhancements() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let msg = DoorayNotification(title: "공지방", subtitle: nil, body: "테스트", cleanBody: "테스트", priority: .group, deliveredDate: now, isTest: false, channelId: "197", channelSeq: 1)

        // BannerPanel high contrast border
        let banner = BannerPanel(
            notification: msg,
            settings: SettingsSnapshot(displayMode: .banner),
            motionInputProvider: { AccessibilityMotionInput(increaseContrast: true, reduceTransparency: false) }
        )
        defer { banner.close() }
        let root = try XCTUnwrap(banner.contentView)
        let bordered = collectSubviews(ofType: NSView.self, in: root).contains { ($0.layer?.borderWidth ?? 0) >= 1.0 }
        XCTAssertTrue(bordered, "High contrast banners should retain an explicit border even on native glass")

        // BoardStandbyView hides decorative icon from VoiceOver
        let standby = BoardStandbyView(
            connectionStatus: .connected,
            snoozedCards: [],
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            dailySummary: nil,
            isDimStandby: false,
            pixelShiftOffset: DisplayPoint(x: 0, y: 0),
            motionInput: AccessibilityMotionInput(),
            now: now,
            calendar: .autoupdatingCurrent
        )
        let imageViews = collectSubviews(ofType: NSImageView.self, in: standby)
        XCTAssertFalse(imageViews.isEmpty)
        for iv in imageViews {
            XCTAssertFalse(iv.isAccessibilityElement(), "Decorative standby icon should be excluded from VoiceOver tree")
        }

        // QuickControlPanel: tile role == .button, segmented titleUIElement wired, active dot in VO label
        let recent = RecentNotificationMenuItem(
            id: UUID(),
            title: "현재활성방",
            sender: nil,
            snippet: "새 글",
            priority: .group,
            deliveredDate: now,
            isCurrentlyVisible: true
        )
        let qcState = QuickControlState(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            connectionStatus: .connected,
            displays: [],
            resolvedDisplay: nil,
            targetDisplayName: "Main",
            highPriorityItems: [],
            recentItems: [recent],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 1,
            hasPinnedCards: false,
            hasUnpinnedCards: true,
            isSummarizerAvailable: false,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: .autoupdatingCurrent
        )
        let panel = QuickControlPanel(
            callbacks: QuickControlCallbacks(),
            motionInputProvider: { AccessibilityMotionInput(increaseContrast: true, reduceTransparency: true) }
        )
        panel.show(anchoredTo: NSRect(x: -4000, y: -4000, width: 32, height: 24), state: qcState)
        panel.simulateRecentDrawerToggleForTesting()
        defer { panel.dismiss() }

        let panelRoot = try XCTUnwrap(panel.contentView)
        let tiles = collectSubviews(ofType: QuickControlTile.self, in: panelRoot)
        XCTAssertFalse(tiles.isEmpty)
        for tile in tiles {
            XCTAssertEqual(tile.accessibilityRole(), .button)
        }
        let segs = collectSubviews(ofType: SegmentedPillControl.self, in: panelRoot)
        XCTAssertFalse(segs.isEmpty)
        for seg in segs {
            XCTAssertNotNil(seg.accessibilityTitleUIElement())
        }
        let voLabels = collectSubviews(ofType: NSView.self, in: panelRoot).compactMap { $0.accessibilityLabel() }
        XCTAssertTrue(voLabels.contains { $0.contains("현재활성방") && $0.contains("표시 중") })
    }

    func testSettingsWindowWave5ControlsAndAccurateFDAStatus() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var savedMutedKeywords: [[String]] = []
        var selectedSounds: [String] = []
        var updatedCustomQuiet: [(Int, Int, Bool)] = []
        var addedVIP: [String] = []

        var callbacks = SettingsWindowCallbacks()
        callbacks.onUpdateMutedKeywords = { savedMutedKeywords.append($0) }
        callbacks.onSelectAlertSound = { selectedSounds.append($0) }
        callbacks.onUpdateCustomQuietHours = { updatedCustomQuiet.append(($0, $1, $2)) }
        callbacks.onAddVIPRoom = { addedVIP.append($0.key) }

        let state = QuickControlState(
            settings: SettingsSnapshot(
                quietHoursOption: .custom,
                mutedKeywords: ["[ci]", "테스트"],
                alertSoundName: "Ping",
                customQuietStartMinute: 21 * 60,
                customQuietEndMinute: 8 * 60 + 30,
                customQuietWeekdaysOnly: true
            ),
            connectionStatus: .connecting,
            displays: [],
            resolvedDisplay: nil,
            targetDisplayName: "Main",
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [.init(key: uiRoomRuleKey("19"), title: "최근일반방")],
            visibleCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: false,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: .autoupdatingCurrent
        )

        let controller = SettingsWindowController(state: state, callbacks: callbacks)
        defer { controller.close() }

        // Full Disk Access is reported beside Focus sync, and only while Focus sync needs it
        let tab3 = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 3).view)
        let tab3Texts = collectSubviews(ofType: NSTextField.self, in: tab3).map(\.stringValue)
            + collectSubviews(ofType: NSButton.self, in: tab3).map(\.title)
        XCTAssertFalse(tab3Texts.contains { $0.contains("전체 디스크 접근 권한") })

        let tab0 = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 0).view)
        let fdaButton = try XCTUnwrap(collectSubviews(ofType: NSButton.self, in: tab0).first {
            $0.title == "전체 디스크 접근 권한 열기"
        })
        func focusAccessLabel() -> NSTextField? {
            collectSubviews(ofType: NSTextField.self, in: tab0).first {
                $0.stringValue.contains("집중 모드 상태") && !$0.isHiddenOrHasHiddenAncestor
            }
        }
        XCTAssertNil(focusAccessLabel())
        XCTAssertTrue(fdaButton.isHiddenOrHasHiddenAncestor)

        var syncing = state
        syncing.settings.syncWithMacOSFocus = true
        controller.refresh(state: syncing)
        XCTAssertEqual(focusAccessLabel()?.stringValue, "집중 모드 상태를 읽고 있습니다")
        XCTAssertTrue(fdaButton.isHiddenOrHasHiddenAncestor)

        syncing.isFocusAccessDenied = true
        controller.refresh(state: syncing)
        XCTAssertEqual(focusAccessLabel()?.stringValue, "집중 모드 상태를 읽으려면 전체 디스크 접근 권한이 필요합니다")
        XCTAssertEqual(focusAccessLabel()?.textColor, .systemOrange)
        XCTAssertFalse(fdaButton.isHiddenOrHasHiddenAncestor)
        controller.refresh(state: state)
        XCTAssertNil(focusAccessLabel())

        // Tab 0: accessibilityTitleUIElement + mutedKeywords + alertSound + custom quiet hours
        let popups = collectSubviews(ofType: NSPopUpButton.self, in: tab0)
        for popup in popups {
            XCTAssertNotNil(popup.accessibilityTitleUIElement())
        }

        controller.setMutedKeywordsTextAndSaveForTesting("[deploy], QA")
        XCTAssertEqual(savedMutedKeywords, [["[deploy]", "QA"]])

        controller.selectAlertSoundForTesting("Pop")
        XCTAssertEqual(selectedSounds, ["Pop"])

        controller.setCustomQuietHoursForTesting(startMinute: 22 * 60, endMinute: 7 * 60, weekdaysOnly: false)
        XCTAssertEqual(updatedCustomQuiet.last?.0, 22 * 60)
        XCTAssertEqual(updatedCustomQuiet.last?.1, 7 * 60)
        XCTAssertEqual(updatedCustomQuiet.last?.2, false)

        // Tab 2: Recent room VIP button
        let tab2 = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 2).view)
        let tab2Buttons = collectSubviews(ofType: NSButton.self, in: tab2)
        let vipBtn = try XCTUnwrap(tab2Buttons.first(where: { $0.title == "VIP 지정" }))
        vipBtn.performClick(nil)
        XCTAssertEqual(addedVIP, [uiRoomRuleKey("19")])
    }

    func testThreadCardAndBannerRenderThreadBadgeParentRoomTopicSenderAndVoiceOver() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let thread = ThreadIdentity(channelId: "7001001", parentRoom: "[팀] 서비스 배포 | 검증", topic: "repo 서버 반영 확인")
        let threadMsg = NotificationClassifier.makeNotification(
            title: "\(thread.parentRoom) | \(thread.topic)",
            subtitle: nil,
            body: "굿",
            deliveredDate: now,
            isTest: false,
            channelId: "7001001",
            rule: MentionRule(),
            explicitSender: "박리드",
            thread: thread, channelSeq: 1
        )
        let threadCard = ChannelCard(channelId: "7001001", title: threadMsg.title, messages: [threadMsg])
        let normalMsg = NotificationClassifier.makeNotification(
            title: "개발팀 | 운영",
            subtitle: nil,
            body: "안녕하세요",
            deliveredDate: now,
            isTest: false,
            channelId: "5001001",
            rule: MentionRule(), explicitSender: "김개발", channelSeq: 1
        )
        let normalCard = ChannelCard(channelId: "5001001", title: normalMsg.title, messages: [normalMsg])

        let threadCardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 220),
            card: threadCard,
            isHighlighted: false,
            scale: .medium,
            privacyModeEnabled: false,
            nowProvider: { now },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
        XCTAssertTrue(threadCardView.isThreadBadgeVisibleForTesting)
        XCTAssertEqual(threadCardView.displayedTitleTextForTesting, thread.parentRoom)
        XCTAssertEqual(threadCardView.threadTopicTextForTesting, "repo 서버 반영 확인")

        let cardSummary = DefaultBoardPresenter.cardAccessibilitySummary(for: threadCard)
        XCTAssertTrue(cardSummary.contains("글타래"))
        XCTAssertTrue(cardSummary.contains("[팀] 서비스 배포"))
        XCTAssertTrue(cardSummary.contains("repo 서버 반영 확인"))
        XCTAssertTrue(cardSummary.contains("박리드: 굿"))

        // Privacy mode masks threadTopicRow on card
        threadCardView.configure(
            frame: NSRect(x: 0, y: 0, width: 420, height: 220),
            card: threadCard,
            isHighlighted: false,
            scale: .medium,
            isDense: false,
            isExpanded: false,
            fontMultiplier: 1.0,
            useDeepLinkOnCardClick: true,
            privacyModeEnabled: true,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule()
        )
        XCTAssertTrue(threadCardView.isThreadBadgeVisibleForTesting)
        XCTAssertNil(threadCardView.threadTopicTextForTesting)

        let normalCardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 420, height: 220),
            card: normalCard,
            isHighlighted: false,
            scale: .medium,
            nowProvider: { now },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
        XCTAssertFalse(normalCardView.isThreadBadgeVisibleForTesting)
        XCTAssertEqual(normalCardView.displayedTitleTextForTesting, "개발팀 | 운영")
        XCTAssertNil(normalCardView.threadTopicTextForTesting)
        let unmaskedRoomVO = DefaultBoardPresenter.cardAccessibilitySummary(for: normalCard)
        XCTAssertTrue(unmaskedRoomVO.contains("개발팀 | 운영"))
        XCTAssertFalse(unmaskedRoomVO.contains("글타래"))
        let maskedRoomVO = DefaultBoardPresenter.cardAccessibilitySummary(for: normalCard, privacyModeEnabled: true)
        XCTAssertTrue(maskedRoomVO.contains("개발팀 | 운영"))
        XCTAssertFalse(maskedRoomVO.contains("글타래"))

        var confirmedMsg = normalMsg
        confirmedMsg.thread = ThreadIdentity(channelId: "5001001", parentRoom: "개발팀", topic: "운영")
        var confirmedCard = normalCard
        confirmedCard.messages = [confirmedMsg]
        normalCardView.configure(
            frame: normalCardView.frame,
            card: confirmedCard,
            isHighlighted: false,
            scale: .medium,
            isDense: false,
            isExpanded: false,
            fontMultiplier: 1,
            useDeepLinkOnCardClick: true,
            mentionMatcher: MentionHighlighter(),
            mentionRule: MentionRule()
        )
        XCTAssertTrue(normalCardView.isThreadBadgeVisibleForTesting)
        XCTAssertEqual(normalCardView.displayedTitleTextForTesting, "개발팀")
        XCTAssertEqual(normalCardView.threadTopicTextForTesting, "운영")

        // BannerPanel renders parentRoom as title and "글타래 · <topic>" as subtitle, allocating subtitle height
        let bannerSettings = SettingsSnapshot(displayMode: .banner)
        let bannerPanel = BannerPanel(notification: threadMsg, settings: bannerSettings)
        XCTAssertEqual(bannerPanel.titleTextForTesting, thread.parentRoom)
        XCTAssertEqual(bannerPanel.subtitleTextForTesting, "글타래 · repo 서버 반영 확인")
        let normalBannerPanel = BannerPanel(notification: normalMsg, settings: bannerSettings)
        defer {
            normalBannerPanel.close()
            bannerPanel.close()
        }
        XCTAssertGreaterThanOrEqual(bannerPanel.cardSize.height, normalBannerPanel.cardSize.height)
        XCTAssertFalse(normalBannerPanel.isThreadBadgeVisibleForTesting)
        XCTAssertEqual(normalBannerPanel.titleTextForTesting, "개발팀 | 운영")
        XCTAssertTrue(normalBannerPanel.accessibilitySummaryForTesting?.contains("개발팀 | 운영") == true)
        normalBannerPanel.updateSettings(SettingsSnapshot(displayMode: .banner, privacyModeEnabled: true))
        XCTAssertFalse(normalBannerPanel.isThreadBadgeVisibleForTesting)
        XCTAssertEqual(normalBannerPanel.titleTextForTesting, "개발팀 | 운영")
        XCTAssertTrue(normalBannerPanel.accessibilitySummaryForTesting?.contains("개발팀 | 운영") == true)
        normalBannerPanel.update(with: confirmedMsg, settings: bannerSettings)
        XCTAssertTrue(normalBannerPanel.isThreadBadgeVisibleForTesting)
        XCTAssertEqual(normalBannerPanel.subtitleTextForTesting, "글타래 · 운영")

        let bannerSummary = DefaultBannerPresenter.accessibilitySummary(for: threadMsg)
        XCTAssertTrue(bannerSummary.contains("글타래"))
        XCTAssertTrue(bannerSummary.contains("박리드: 굿"))

        bannerPanel.updateSettings(SettingsSnapshot(displayMode: .banner, privacyModeEnabled: true))
        XCTAssertEqual(bannerPanel.titleTextForTesting, thread.parentRoom)
        XCTAssertFalse(bannerPanel.subtitleTextForTesting?.contains(thread.topic) ?? false)
        XCTAssertFalse(bannerPanel.accessibilitySummaryForTesting?.contains(thread.topic) ?? true)
        XCTAssertFalse(DefaultBoardPresenter.cardAccessibilitySummary(
            for: threadCard, privacyModeEnabled: true
        ).contains(thread.topic))
    }

    func testSettingsKeywordSaveButtonsHaveDistinctVoiceOverLabels() {
        let display = DisplayDescriptor(
            displayId: 1,
            name: "Offscreen Display",
            frame: DisplayRect(x: 0, y: 0, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1280, height: 775),
            isPrimary: true
        )
        let state = QuickControlState(
            settings: SettingsSnapshot(),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.15.0",
            now: Date(timeIntervalSince1970: 1_800_000_000),
            calendar: Calendar(identifier: .gregorian)
        )
        let controller = SettingsWindowController(state: state, callbacks: SettingsWindowCallbacks())
        defer { controller.close() }

        XCTAssertEqual(controller.mentionKeywordsSaveButtonForTesting.title, "저장")
        XCTAssertEqual(controller.mutedKeywordsSaveButtonForTesting.title, "저장")
        XCTAssertEqual(controller.mentionKeywordsSaveButtonForTesting.accessibilityLabel(), "멘션 키워드 저장")
        XCTAssertEqual(controller.mutedKeywordsSaveButtonForTesting.accessibilityLabel(), "제외 키워드 저장")
    }
}
