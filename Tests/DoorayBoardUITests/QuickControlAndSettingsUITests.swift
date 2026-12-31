import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class QuickControlAndSettingsUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testQuickControlLayoutPanelFramePlacementAndClamping() {
        let panelSize = NSSize(width: 352, height: 420)
        let mainVisible = NSRect(x: 0, y: 0, width: 1440, height: 875)

        // 1. A status item flush with the screen's top edge leaves the full 8pt screen margin.
        let topRightAnchor = NSRect(x: 1360, y: 875, width: 48, height: 24)
        let placed = QuickControlLayout.panelFrame(
            anchorRect: topRightAnchor,
            panelSize: panelSize,
            visibleFrame: mainVisible
        )
        XCTAssertEqual(placed.size, panelSize)
        XCTAssertEqual(placed.maxY, mainVisible.maxY - 8, accuracy: 0.5)
        XCTAssertLessThanOrEqual(placed.maxX, mainVisible.maxX - 8 + 0.5)
        XCTAssertGreaterThanOrEqual(placed.minX, mainVisible.minX + 8 - 0.5)

        let insetAnchor = topRightAnchor.offsetBy(dx: 0, dy: -10)
        let placedBelow = QuickControlLayout.panelFrame(
            anchorRect: insetAnchor,
            panelSize: panelSize,
            visibleFrame: mainVisible
        )
        XCTAssertEqual(placedBelow.maxY, insetAnchor.minY - 6, accuracy: 0.5)

        // 2. Anchored near bottom of a portrait/secondary display with negative origin -> flips above anchor & clamps
        let portraitVisible = NSRect(x: -1200, y: -400, width: 720, height: 1255)
        let lowAnchor = NSRect(x: -1195, y: -380, width: 40, height: 24)
        let flipped = QuickControlLayout.panelFrame(
            anchorRect: lowAnchor,
            panelSize: panelSize,
            visibleFrame: portraitVisible
        )
        XCTAssertEqual(flipped.minX, portraitVisible.minX + 8, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(flipped.minY, portraitVisible.minY + 8 - 0.5)
        XCTAssertEqual(flipped.minY, lowAnchor.maxY + 6, accuracy: 0.5)
    }

    func testQuickControlLayoutClampsDetachedAnchorsOnAllSides() {
        let visible = NSRect(x: -1000, y: -500, width: 800, height: 600)
        let safe = visible.insetBy(dx: 8, dy: 8)
        let size = NSSize(width: 352, height: 420)
        let centerX = visible.midX
        let centerY = visible.midY

        let left = NSRect(x: visible.minX - 40, y: centerY, width: 32, height: 24)
        let right = NSRect(x: visible.maxX + 40, y: centerY, width: 32, height: 24)
        let above = NSRect(x: centerX, y: visible.maxY + 700, width: 32, height: 24)
        let below = NSRect(x: centerX, y: visible.minY - 700, width: 32, height: 24)

        let leftFrame = QuickControlLayout.panelFrame(anchorRect: left, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(leftFrame.minX, safe.minX)
        XCTAssertTrue(safe.contains(leftFrame))
        let rightFrame = QuickControlLayout.panelFrame(anchorRect: right, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(rightFrame.maxX, safe.maxX)
        XCTAssertTrue(safe.contains(rightFrame))
        let upperFrame = QuickControlLayout.panelFrame(anchorRect: above, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(upperFrame.maxY, safe.maxY)
        let lowerFrame = QuickControlLayout.panelFrame(anchorRect: below, panelSize: size, visibleFrame: visible)
        XCTAssertEqual(lowerFrame.minY, safe.minY)
    }

    func testQuickControlLayoutPinsOversizedFrameToSafeOriginWithoutResizing() {
        let visible = NSRect(x: -1000, y: -500, width: 300, height: 220)
        let size = NSSize(width: 352, height: 260)
        let anchor = NSRect(x: -600, y: 400, width: 32, height: 24)

        let frame = QuickControlLayout.panelFrame(anchorRect: anchor, panelSize: size, visibleFrame: visible)

        XCTAssertEqual(frame.origin, visible.insetBy(dx: 8, dy: 8).origin)
        XCTAssertEqual(frame.size, size)
    }

    func testQuickControlPanelMovesToRemainingDisplayWithStaleAnchor() {
        let panel = QuickControlPanel(
            callbacks: QuickControlCallbacks(),
            motionInputProvider: { AccessibilityMotionInput() }
        )
        defer { panel.dismiss() }
        let remaining = NSRect(x: -5000, y: -5000, width: 1280, height: 775)
        let upper = remaining.offsetBy(dx: 0, dy: 800)
        let anchor = NSRect(x: -4000, y: upper.maxY - 2, width: 48, height: 24)
        let state = makeFontScaleState(percent: 100)
        panel.show(anchoredTo: anchor, state: state, visibleFrameOverride: upper)
        let initialFrame = panel.frame
        XCTAssertTrue(upper.insetBy(dx: 8, dy: 8).contains(initialFrame))

        // Replace only the resolved visible frame, as a screen refresh does when the anchor's screen is gone.
        panel.show(anchoredTo: anchor, state: state, visibleFrameOverride: remaining)

        XCTAssertLessThan(panel.frame.minY, initialFrame.minY)
        XCTAssertEqual(panel.frame.maxY, remaining.maxY - 8, accuracy: 0.5)
        XCTAssertTrue(remaining.insetBy(dx: 8, dy: 8).contains(panel.frame))
    }

    func testQuickControlPanelNonActivatingAdaptiveModesAndStayOpenActions() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 11,
            name: "Offscreen Display",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
            isPrimary: true
        )

        var toggledPause = 0
        var toggledHide = 0
        var selectedFilters: [FilterMode] = []
        var toggledSummary = 0
        var recallCount = 0
        var replayAllCount = 0
        var activatedIds: [UUID] = []
        var openedSettingsCount = 0
        var selectedModes: [DisplayMode] = []

        var callbacks = QuickControlCallbacks()
        callbacks.onTogglePause = { toggledPause += 1 }
        callbacks.onToggleHideBoard = { toggledHide += 1 }
        callbacks.onSelectFilterMode = { selectedFilters.append($0) }
        callbacks.onToggleOnDeviceSummary = { toggledSummary += 1 }
        callbacks.onReplayLatest = { recallCount += 1 }
        callbacks.onReplayAllDisappeared = { replayAllCount += 1 }
        callbacks.openingForShortcut = { _ in CardRoomOpening(click: false, optionClick: false) }
        callbacks.onOpenShortcut = { shortcut, _, _ in
            guard case .important(let id) = shortcut else { return false }
            activatedIds.append(id)
            return true
        }
        callbacks.onOpenSettingsWindow = { openedSettingsCount += 1 }
        callbacks.onSelectDisplayMode = { selectedModes.append($0) }

        let p1Id = UUID()
        let recent1 = RecentNotificationMenuItem(
            id: UUID(),
            title: "방 A",
            sender: "김개발",
            snippet: "첫 번째 최근 알림",
            priority: .group,
            deliveredDate: now,
            isCurrentlyVisible: false
        )
        let recent2 = RecentNotificationMenuItem(
            id: UUID(),
            title: "방 B",
            sender: "박리드",
            snippet: "두 번째 최근 알림",
            priority: .dm,
            deliveredDate: now.addingTimeInterval(-60),
            isCurrentlyVisible: false
        )

        let boardState = QuickControlState(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll, enableOnDeviceSummary: true),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: [
                HighPriorityMenuItem(id: p1Id, title: "이디자인", priority: .dm, snippet: "확인 부탁"),
            ],
            recentItems: [recent1, recent2],
            dismissedHistory: [],
            snoozedCards: [],
            visibleCount: 1,
            hasPinnedCards: false,
            hasUnpinnedCards: true,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        let panel = QuickControlPanel(
            callbacks: callbacks,
            motionInputProvider: { AccessibilityMotionInput() }
        )
        defer { panel.dismiss() }

        let anchor = NSRect(x: -4000, y: -4240, width: 48, height: 24)
        let visibleFrame = NSRect(x: -5000, y: -5000, width: 1280, height: 775)
        panel.show(anchoredTo: anchor, state: boardState, visibleFrameOverride: visibleFrame)

        XCTAssertTrue(panel.isPanelVisibleForTesting)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertEqual(panel.appearance?.name, .darkAqua)
        XCTAssertEqual(panel.level, NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2))

        // 2x2 grid titles & 3-way board tile initial state
        XCTAssertEqual(panel.toggleTileTitlesForTesting, ["일시정지", "보드 표시 중", "알림 필터", "AI 요약"])
        XCTAssertEqual(panel.toggleTileSubtitlesForTesting[1], "다음: 보드 숨김")
        XCTAssertEqual(panel.toggleTileSymbolNamesForTesting[1], "macwindow")
        XCTAssertEqual(panel.toggleTileAccentColorsForTesting[1], .systemBlue)
        // Dedicated board shows displayMode + placement + font size (no banner duration)
        XCTAssertEqual(panel.segmentedRowLabelsForTesting, ["표시 방식", "보드 배치", "글자 크기"])

        // Accessibility, acceptsFirstMouse & layout geometry on surface, tiles, and SegmentedPillControl
        panel.layoutIfNeeded()
        let contentView = try XCTUnwrap(panel.contentView)
        XCTAssertEqual(contentView.bounds.width, panel.frame.width, accuracy: 1.0)
        XCTAssertEqual(contentView.bounds.height, panel.frame.height, accuracy: 1.0)
        for surface in contentView.subviews {
            XCTAssertEqual(surface.frame.size.width, contentView.bounds.width, accuracy: 1.0)
            XCTAssertEqual(surface.frame.size.height, contentView.bounds.height, accuracy: 1.0)
        }
        let tiles = collectSubviews(ofType: QuickControlTile.self, in: contentView)
        XCTAssertEqual(tiles.count, 4)
        for tile in tiles {
            XCTAssertTrue(tile.acceptsFirstMouse(for: nil))
            XCTAssertTrue(tile.isAccessibilityElement())
            XCTAssertFalse((tile.accessibilityLabel() ?? "").isEmpty)
            let rectInContent = tile.convert(tile.bounds, to: contentView)
            XCTAssertGreaterThanOrEqual(rectInContent.minY, -0.5)
            XCTAssertLessThanOrEqual(rectInContent.maxY, contentView.bounds.height + 0.5)
            XCTAssertGreaterThanOrEqual(rectInContent.minX, -0.5)
            XCTAssertLessThanOrEqual(rectInContent.maxX, contentView.bounds.width + 0.5)
            XCTAssertGreaterThanOrEqual(rectInContent.height, 50)
            XCTAssertGreaterThanOrEqual(rectInContent.width, 140)
        }
        let segControls: [NSView] = collectSubviews(ofType: SegmentedPillControl.self, in: contentView)
            + collectSubviews(ofType: FontScaleStepperControl.self, in: contentView)
        XCTAssertEqual(segControls.count, 3)
        for seg in segControls {
            XCTAssertTrue(seg.acceptsFirstMouse(for: nil))
            let segInContent = seg.convert(seg.bounds, to: contentView)
            XCTAssertGreaterThanOrEqual(segInContent.width, 200)
            XCTAssertEqual(segInContent.maxX, contentView.bounds.width - 14, accuracy: 2.0)
        }

        // Clicking toggles and recall keeps panel OPEN
        panel.simulateTileTapForTesting(index: 0)
        XCTAssertEqual(toggledPause, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        panel.simulateTileTapForTesting(index: 1)
        XCTAssertEqual(toggledHide, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        var hiddenBoardState = boardState
        hiddenBoardState.settings.isBoardHidden = true
        panel.update(state: hiddenBoardState)
        XCTAssertEqual(panel.toggleTileTitlesForTesting, ["일시정지", "보드 숨김", "알림 필터", "AI 요약"])
        XCTAssertEqual(panel.toggleTileSubtitlesForTesting[1], "다음: 배너 모드")
        XCTAssertEqual(panel.toggleTileSymbolNamesForTesting[1], "eye.slash")
        panel.simulateTileTapForTesting(index: 1)
        XCTAssertEqual(toggledHide, 1)
        XCTAssertEqual(selectedModes, [.banner])
        XCTAssertTrue(panel.isPanelVisibleForTesting)
        panel.update(state: boardState)

        panel.simulateTileTapForTesting(index: 2)
        XCTAssertEqual(selectedFilters, [.humanOnly])
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        var humanState = boardState
        humanState.settings.filterMode = .humanOnly
        panel.update(state: humanState)
        XCTAssertEqual(panel.toggleTileTitlesForTesting, ["일시정지", "보드 표시 중", "사람 대화만", "AI 요약"])
        panel.simulateTileTapForTesting(index: 2)
        XCTAssertEqual(selectedFilters, [.humanOnly, .dmAndMentionOnly])

        var dmOnlyState = boardState
        dmOnlyState.settings.filterMode = .dmAndMentionOnly
        panel.update(state: dmOnlyState)
        XCTAssertEqual(panel.toggleTileTitlesForTesting, ["일시정지", "보드 표시 중", "DM·멘션 집중", "AI 요약"])
        panel.simulateTileTapForTesting(index: 2)
        XCTAssertEqual(selectedFilters, [.humanOnly, .dmAndMentionOnly, .priorityAll])
        panel.update(state: boardState)

        panel.simulateTileTapForTesting(index: 3)
        XCTAssertEqual(toggledSummary, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        panel.simulateRecallTapForTesting()
        XCTAssertEqual(recallCount, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        // Toggle inline recent drawer open/closed without closing panel
        XCTAssertFalse(panel.isRecentDrawerExpandedForTesting)
        panel.simulateRecentDrawerToggleForTesting()
        XCTAssertTrue(panel.isRecentDrawerExpandedForTesting)
        XCTAssertTrue(panel.isPanelVisibleForTesting)
        panel.layoutIfNeeded()
        let expandedContent = try XCTUnwrap(panel.contentView)
        if let expandedSurface = expandedContent.subviews.first {
            XCTAssertEqual(expandedSurface.frame.size.width, expandedContent.bounds.width, accuracy: 1.0)
            XCTAssertEqual(expandedSurface.frame.size.height, expandedContent.bounds.height, accuracy: 1.0)
        }
        for tile in collectSubviews(ofType: QuickControlTile.self, in: expandedContent) {
            let rectInExpanded = tile.convert(tile.bounds, to: expandedContent)
            XCTAssertGreaterThanOrEqual(rectInExpanded.minY, -0.5)
            XCTAssertLessThanOrEqual(rectInExpanded.maxY, expandedContent.bounds.height + 0.5)
        }
        let drawerTexts = collectSubviews(ofType: NSTextField.self, in: expandedContent).map(\.stringValue)
        XCTAssertTrue(drawerTexts.contains(where: { $0.contains("방 A") }))
        let drawerButtons = collectSubviews(ofType: PillActionButton.self, in: expandedContent)
        let firstRecallAll: PillActionButton? = drawerButtons.first { ($0.accessibilityLabel() ?? "").contains("사라진 최근 알림 모두 다시 보기") }
        let recallAllBtn = try XCTUnwrap(firstRecallAll)
        _ = recallAllBtn.accessibilityPerformPress()
        XCTAssertEqual(replayAllCount, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        panel.simulateRecentDrawerToggleForTesting()
        XCTAssertFalse(panel.isRecentDrawerExpandedForTesting)

        // Adaptive banner mode switches segmented rows to include duration, font scale, and banner position
        var bannerState = boardState
        bannerState.settings.displayMode = .banner
        bannerState.pausedArrivalCount = 2
        panel.update(state: bannerState)
        XCTAssertEqual(panel.segmentedRowLabelsForTesting, ["표시 방식", "표시 시간", "글자 크기", "표시 위치"])
        XCTAssertEqual(panel.toggleTileTitlesForTesting, ["일시정지", "배너 모드", "알림 필터", "AI 요약"])
        XCTAssertEqual(panel.toggleTileSubtitlesForTesting[1], "다음: 보드 표시")
        XCTAssertEqual(panel.toggleTileSymbolNamesForTesting[1], "rectangle.topthird.inset.filled")
        XCTAssertEqual(panel.toggleTileAccentColorsForTesting[1], .systemTeal)
        panel.simulateTileTapForTesting(index: 1)
        XCTAssertEqual(selectedModes, [.banner, .dedicatedBoard])
        let bannerShowBtn = collectSubviews(ofType: PillActionButton.self, in: panel.contentView!)
            .first(where: { ($0.toolTip ?? "").contains("배너") })
        XCTAssertNotNil(bannerShowBtn)

        // P1 quick jump dismisses panel
        panel.simulateHighPriorityTapForTesting(index: 0)
        XCTAssertEqual(activatedIds, [p1Id])
        XCTAssertFalse(panel.isPanelVisibleForTesting)

        // Re-open and click "세부 설정…" -> opens settings and dismisses panel
        panel.show(anchoredTo: anchor, state: boardState, visibleFrameOverride: visibleFrame)
        XCTAssertTrue(panel.isPanelVisibleForTesting)
        panel.simulateOpenSettingsTapForTesting()
        XCTAssertEqual(openedSettingsCount, 1)
        XCTAssertFalse(panel.isPanelVisibleForTesting)
        _ = selectedModes
    }

    func testSettingsWindowControllerFourTabsInlineKeywordsAndLiveCallbacks() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main Display",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )

        var savedKeywords: [[String]] = []
        var muted: [String] = []
        var unmuted: [String] = []
        var toggledHotkeys = 0
        var toggledDeepLink = 0
        var sentTestToast = 0
        var checkedUpdates = 0
        var toggledSummary = 0
        var toggledSound = 0

        var callbacks = SettingsWindowCallbacks()
        callbacks.onUpdateMentionKeywords = { savedKeywords.append($0) }
        callbacks.onMuteRoom = { muted.append($0.key) }
        callbacks.onUnmuteConversation = { key, temporary in
            XCTAssertFalse(temporary)
            unmuted.append(key)
        }
        callbacks.onToggleGlobalHotKeys = { toggledHotkeys += 1 }
        callbacks.onToggleDeepLinkOnCardClick = { toggledDeepLink += 1 }
        callbacks.onSendTestToast = { sentTestToast += 1 }
        callbacks.onCheckForUpdates = { checkedUpdates += 1 }
        callbacks.onToggleOnDeviceSummary = { toggledSummary += 1 }
        callbacks.onTogglePlaySound = { toggledSound += 1 }

        let state = QuickControlState(
            settings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                mentionKeywords: ["@김개발"],
                hiddenChannelIds: [uiRoomRuleKey("2")],
                enableOnDeviceSummary: true
            ),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [.init(key: uiRoomRuleKey("1"), title: "최근방"), .init(key: uiRoomRuleKey("2"), title: "숨겨진방")],
            visibleCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: LoginItemMenuState(
                title: "로그인 시 자동 시작",
                isChecked: false,
                isMixed: false,
                isEnabled: true,
                toolTip: ""
            ),
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        let controller = SettingsWindowController(state: state, callbacks: callbacks)
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        XCTAssertFalse(window.isReleasedWhenClosed)
        XCTAssertEqual(controller.tabTitlesForTesting, ["알림 · 필터", "화면 · 보드", "숨긴 대화방", "동작 · 시스템"])

        // Tab 0: Inline mention keywords edit & save + summary/sound toggles
        controller.setMentionKeywordsTextAndSaveForTesting(" @김개발 , 긴급 , @이디자인 ")
        XCTAssertEqual(savedKeywords, [["@김개발", "긴급", "@이디자인"]])

        let tab0Root = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 0).view)
        let tab0Buttons = collectSubviews(ofType: NSButton.self, in: tab0Root)
        let soundBtn = try XCTUnwrap(tab0Buttons.first(where: { $0.title.contains("중요 알림") }))
        soundBtn.performClick(nil)
        XCTAssertEqual(toggledSound, 1)
        let summaryBtn = try XCTUnwrap(tab0Buttons.first(where: { $0.title.contains("AI 요약") }))
        summaryBtn.performClick(nil)
        XCTAssertEqual(toggledSummary, 1)

        // Tab 2: Hidden rooms unmute & recent room mute
        let tab2Root = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 2).view)
        let tab2Buttons = collectSubviews(ofType: NSButton.self, in: tab2Root)
        let unmuteBtn = try XCTUnwrap(tab2Buttons.first(where: { $0.title == "해제" }))
        unmuteBtn.performClick(nil)
        XCTAssertEqual(unmuted, [uiRoomRuleKey("2")])
        let muteBtn = try XCTUnwrap(tab2Buttons.first(where: { $0.title == "숨기기" }))
        muteBtn.performClick(nil)
        XCTAssertEqual(muted, [uiRoomRuleKey("1")])

        // Tab 3: Hotkeys, DeepLink, Update check, Test toast
        let tab3Root = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 3).view)
        let tab3Buttons = collectSubviews(ofType: NSButton.self, in: tab3Root)
        try XCTUnwrap(tab3Buttons.first(where: { $0.title.contains("글로벌 단축키") })).performClick(nil)
        try XCTUnwrap(tab3Buttons.first(where: { $0.title.contains("딥링크") })).performClick(nil)
        try XCTUnwrap(tab3Buttons.first(where: { $0.title.contains("업데이트 확인") })).performClick(nil)
        try XCTUnwrap(tab3Buttons.first(where: { $0.title.contains("테스트 알림") })).performClick(nil)
        XCTAssertEqual(toggledHotkeys, 1)
        XCTAssertEqual(toggledDeepLink, 1)
        XCTAssertEqual(checkedUpdates, 1)
        XCTAssertEqual(sentTestToast, 1)

        // Live refresh updates state cleanly
        var updated = state
        updated.settings.mentionKeywords = ["@새키워드"]
        controller.refresh(state: updated)
        XCTAssertEqual(controller.mentionKeywordsFieldValueForTesting, "@새키워드")
    }

    func testStep4QuickControlCloseClampLiquidGlassAndSettingsRefinements() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main Display",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true,
            uuid: "monitor-22"
        )

        var selectedDisplays: [(String, UInt32?, String?)] = []
        var callbacks = QuickControlCallbacks()
        callbacks.onSelectDisplay = { selectedDisplays.append(($0, $1, $2)) }

        let shortVisibleFrame = NSRect(x: -5000, y: -5000, width: 1280, height: 340)
        let anchor = NSRect(x: -4000, y: -4700, width: 48, height: 24)

        let disconnectedBannerState = QuickControlState(
            settings: SettingsSnapshot(displayMode: .banner, targetDisplayName: "Missing 4K", toastDuration: 6.0),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: nil,
            targetDisplayName: "Missing 4K",
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 3,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: false,
            summarizerAvailability: .appleIntelligenceNotEnabled,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        let panel = QuickControlPanel(
            callbacks: callbacks,
            motionInputProvider: { AccessibilityMotionInput() }
        )
        defer { panel.dismiss() }
        panel.show(anchoredTo: anchor, state: disconnectedBannerState, visibleFrameOverride: shortVisibleFrame)

        XCTAssertEqual(panel.closeButtonForTesting?.accessibilityLabel(), "닫기")
        XCTAssertLessThanOrEqual(panel.frame.height, shortVisibleFrame.height - 24 + 0.5)
        XCTAssertTrue(panel.isUsingScrollFallbackForTesting)
        XCTAssertTrue(panel.hasDisconnectedDisplayNoticeForTesting)
        let labels = collectSubviews(ofType: NSTextField.self, in: panel.contentView!).map(\.stringValue)
        XCTAssertTrue(labels.contains(where: { $0.contains("미확인 3건") }))

        panel.triggerSwitchToCurrentDisplayForTesting()
        XCTAssertEqual(selectedDisplays.first?.0, "Main Display")
        XCTAssertEqual(selectedDisplays.first?.1, 22)
        XCTAssertEqual(selectedDisplays.first?.2, "monitor-22")

        _ = panel.closeButtonForTesting?.accessibilityPerformPress()
        XCTAssertFalse(panel.isPanelVisibleForTesting)

        // Settings enhancements: unified durations, disabled unavailable AI summary & banner backdropOpacity,
        // sorted + searchable hidden rooms, keyword saved badge
        var bannerHiddenState = disconnectedBannerState
        bannerHiddenState.settings.hiddenChannelIds = [uiRoomRuleKey("1"), uiRoomRuleKey("2")]
        bannerHiddenState.roomRuleOptions = [.init(key: uiRoomRuleKey("1"), title: "나방"), .init(key: uiRoomRuleKey("2"), title: "가방")]

        let controller = SettingsWindowController(state: bannerHiddenState, callbacks: SettingsWindowCallbacks())
        defer { controller.close() }

        XCTAssertEqual(controller.isDurationValuesForTesting, [4.0, 6.0, 10.0, 0.0])
        XCTAssertFalse(controller.isAISummaryCheckboxEnabledForTesting)
        // Mode-specific display options remain enabled for pre-configuration regardless of active mode
        XCTAssertTrue(controller.isBackdropOpacityEnabledForTesting)
        XCTAssertTrue(controller.isDurationPopupEnabledForTesting)
        XCTAssertTrue(controller.isBannerPositionPopupEnabledForTesting)
        XCTAssertEqual(controller.hiddenRoomRowTitlesForTesting, ["가방 (ID 2)", "나방 (ID 1)"])

        let tab0Texts = collectSubviews(ofType: NSTextField.self, in: controller.tabViewForTesting.tabViewItem(at: 0).view!).map(\.stringValue)
        let tab0Buttons = collectSubviews(ofType: NSButton.self, in: controller.tabViewForTesting.tabViewItem(at: 0).view!).map(\.title)
        XCTAssertTrue(tab0Buttons.contains("macOS 집중 모드 연동 (방해 금지 시 알림 일시 중지)"))
        _ = tab0Texts

        let tab1View = controller.tabViewForTesting.tabViewItem(at: 1).view!
        let tab1Texts = collectSubviews(ofType: NSTextField.self, in: tab1View).map(\.stringValue)
        let tab1Buttons = collectSubviews(ofType: NSButton.self, in: tab1View).map(\.title)
        XCTAssertTrue(tab1Texts.contains("글자 크기"))
        XCTAssertTrue(tab1Buttons.contains("화면 공유 보호 (내 화면에서도 알림 내용 가리기)"))

        controller.setRoomsSearchQueryForTesting("나")
        XCTAssertEqual(controller.hiddenRoomRowTitlesForTesting, ["나방 (ID 1)"])

        controller.setMentionKeywordsTextAndSaveForTesting("@테스트")
        XCTAssertTrue(controller.isMentionSavedBadgeVisibleForTesting)
    }

    func testMilestone3QuickControlPersistentSurfaceAcrossUpdates() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main Display",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        @MainActor final class FlagBox { var reduceTransparency = false }
        let motionFlag = FlagBox()
        let state = QuickControlState(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 2,
            hasPinnedCards: false,
            hasUnpinnedCards: true,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        let panel = QuickControlPanel(
            callbacks: QuickControlCallbacks(),
            motionInputProvider: { AccessibilityMotionInput(reduceTransparency: motionFlag.reduceTransparency) }
        )
        defer { panel.dismiss() }

        let anchor = NSRect(x: -4000, y: -4240, width: 48, height: 24)
        let visibleFrame = NSRect(x: -5000, y: -5000, width: 1280, height: 775)
        panel.show(anchoredTo: anchor, state: state, visibleFrameOverride: visibleFrame)
        let initialSurfaceId = try XCTUnwrap(panel.surfaceIdentifierForTesting)

        var updated = state
        updated.visibleCount = 5
        panel.update(state: updated)
        XCTAssertEqual(panel.surfaceIdentifierForTesting, initialSurfaceId)

        motionFlag.reduceTransparency = true
        panel.update(state: updated)
        XCTAssertNotEqual(panel.surfaceIdentifierForTesting, initialSurfaceId)
    }

    func testMilestone4QuickControlDisabledStatesRecoveryGapBannerControlsAndAccessibility() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main Display",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        let highItems = (1...5).map { idx in
            HighPriorityMenuItem(id: UUID(), title: "중요방 \(idx)", priority: idx == 1 ? .mention : .dm, snippet: "메시지 \(idx)")
        }
        let dummyCard = ChannelCard(
            channelId: "d1",
            title: "닫은방",
            messages: [DoorayNotification(title: "닫은방", subtitle: nil, body: "본문", priority: .group, deliveredDate: now, isTest: true, channelId: "d1")]
        )
        let state = QuickControlState(
            settings: SettingsSnapshot(displayMode: .banner),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: highItems,
            recentItems: [],
            dismissedHistory: [dummyCard],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        var selectedPositions: [BannerPosition] = []
        var callbacks = QuickControlCallbacks()
        callbacks.onSelectBannerPosition = { selectedPositions.append($0) }

        let panel = QuickControlPanel(
            callbacks: callbacks,
            motionInputProvider: { AccessibilityMotionInput() }
        )
        defer { panel.dismiss() }
        panel.show(anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state, visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 775))

        let content = try XCTUnwrap(panel.contentView)
        let buttons = collectSubviews(ofType: PillActionButton.self, in: content)
        let recallBtn = try XCTUnwrap(buttons.first { ($0.accessibilityLabel() ?? "").contains("다시 보기") })
        let clearBtn = try XCTUnwrap(buttons.first { ($0.accessibilityLabel() ?? "").contains("비우기") })
        XCTAssertFalse(recallBtn.isEnabled)
        XCTAssertFalse(recallBtn.isAccessibilityEnabled())
        XCTAssertFalse(clearBtn.isEnabled)

        let texts = collectSubviews(ofType: NSTextField.self, in: content).map(\.stringValue)
        XCTAssertTrue(texts.contains("대화방 2개 더"))
        XCTAssertEqual(panel.segmentedRowLabelsForTesting, ["표시 방식", "표시 시간", "글자 크기", "표시 위치"])

        let allViews = collectSubviews(ofType: NSView.self, in: content)
        let firstRow = try XCTUnwrap(allViews.first {
            $0.isAccessibilityElement()
                && $0.accessibilityRole() == .button
                && ($0.accessibilityLabel() ?? "").contains("중요방 1")
        })
        let rowA11y = try XCTUnwrap(firstRow.accessibilityLabel())
        XCTAssertTrue(rowA11y.contains("@멘션"))
        XCTAssertTrue(rowA11y.contains("중요방 1"))
        _ = selectedPositions
    }

    func testMilestone5PreferenceToolbarNormalLevelRoomsDirectAddTempMutesAndDiagnostics() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main Display",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )

        var muted: [String] = []
        var unmutedTemp: [String] = []
        var unmutedAll = 0
        var savedKeywords: [[String]] = []
        var openedFDA = 0
        var openedLog = 0

        var callbacks = SettingsWindowCallbacks()
        callbacks.onMuteRoom = { muted.append($0.key) }
        callbacks.onUnmuteConversation = { key, temporary in
            XCTAssertTrue(temporary)
            unmutedTemp.append(key)
        }
        callbacks.currentRoomRuleAccount = { uiRoomRuleAccount }
        callbacks.onUnmuteAllRooms = { account in
            XCTAssertEqual(account, uiRoomRuleAccount)
            unmutedAll += 1
        }
        callbacks.onUpdateMentionKeywords = { savedKeywords.append($0) }
        callbacks.onOpenFullDiskAccess = { openedFDA += 1 }
        callbacks.onOpenLogFile = { openedLog += 1 }

        // The last of these options is only displayed after narrowing the search.
        let rooms = (1...35).map { RoomRuleOption(key: uiRoomRuleKey(String($0)), title: "최근대화방 \(String(format: "%02d", $0))") }
        var state = QuickControlState(
            settings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                mentionKeywords: ["@김개발"],
                hiddenChannelIds: [uiRoomRuleKey("100")],
                mutedUntilByChannelId: [uiRoomRuleKey("101"): now.addingTimeInterval(3600)],
                syncWithMacOSFocus: true
            ),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: rooms,
            visibleCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )
        state.isFocusAccessDenied = true
        state.currentRoomRuleAccount = uiRoomRuleAccount

        let controller = SettingsWindowController(state: state, callbacks: callbacks)
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        XCTAssertEqual(window.level, .normal)
        XCTAssertEqual(window.toolbarStyle, .preference)
        let toolbar = try XCTUnwrap(window.toolbar)
        XCTAssertEqual(toolbar.items.count, 4)
        XCTAssertEqual(controller.tabViewForTesting.tabViewType, .noTabsNoBorder)
        XCTAssertEqual(controller.tabTitlesForTesting, ["알림 · 필터", "화면 · 보드", "숨긴 대화방", "동작 · 시스템"])

        // Selecting tab via toolbar syncs tabView and selectedItemIdentifier
        controller.selectTabForTesting(index: 2)
        XCTAssertEqual(controller.tabViewForTesting.selectedTabViewItem?.identifier as? String, "rooms")
        XCTAssertEqual(toolbar.selectedItemIdentifier?.rawValue, "rooms")

        // Diff-guarded controlTextDidEndEditing does NOT re-invoke callback when unchanged
        let field = try XCTUnwrap(collectSubviews(ofType: NSTextField.self, in: controller.tabViewForTesting.tabViewItem(at: 0).view!).first {
            ($0.placeholderString ?? "").contains("쉼표 구분")
        })
        controller.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        XCTAssertEqual(savedKeywords.count, 0)

        // Tab 2: Unmute all, remove an unlisted temporary mute, and find a room beyond the initial results.
        let tab2Root = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 2).view)
        let tab2Buttons = collectSubviews(ofType: NSButton.self, in: tab2Root)
        try XCTUnwrap(tab2Buttons.first(where: { $0.title == "모두 해제" })).performClick(nil)
        XCTAssertEqual(unmutedAll, 1)

        try XCTUnwrap(tab2Buttons.first(where: { $0.title == "일시 해제" })).performClick(nil)
        XCTAssertEqual(unmutedTemp, [uiRoomRuleKey("101")])

        controller.setRoomsSearchQueryForTesting("35")
        let filteredButtons = collectSubviews(ofType: NSButton.self, in: tab2Root)
        try XCTUnwrap(filteredButtons.first { $0.title == "숨기기" }).performClick(nil)
        XCTAssertEqual(muted, [uiRoomRuleKey("35")])

        // Tab 0: Open FDA beside Focus sync, the only feature that needs it. Tab 3: Open Log
        let tab0Root = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 0).view)
        let fdaButton = try XCTUnwrap(collectSubviews(ofType: NSButton.self, in: tab0Root).first {
            $0.title.contains("전체 디스크 접근 권한")
        })
        XCTAssertFalse(fdaButton.isHiddenOrHasHiddenAncestor)
        fdaButton.performClick(nil)
        let tab3Root = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 3).view)
        let tab3Buttons = collectSubviews(ofType: NSButton.self, in: tab3Root)
        XCTAssertFalse(tab3Buttons.contains { $0.title.contains("전체 디스크 접근 권한") })
        try XCTUnwrap(tab3Buttons.first(where: { $0.title.contains("로그 파일 열기") })).performClick(nil)
        XCTAssertEqual(openedFDA, 1)
        XCTAssertEqual(openedLog, 1)
    }

    func testSettingsStableFrameTitleSyncAndTempMuteHeader() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main Display",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )
        let state = QuickControlState(
            settings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                mutedUntilByChannelId: [
                    "1": now.addingTimeInterval(3600),
                    "2": now.addingTimeInterval(7200),
                ]
            ),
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
            appVersion: "1.11.0",
            now: now,
            calendar: cal
        )

        let controller = SettingsWindowController(state: state, callbacks: SettingsWindowCallbacks())
        defer { controller.close() }

        let window = try XCTUnwrap(controller.window)
        let initialMaxY = window.frame.maxY
        let tab0Height = window.frame.height
        XCTAssertEqual(window.title, "DoorayBoard 설정 — 알림 · 필터")

        controller.selectTabForTesting(index: 1)
        XCTAssertEqual(window.title, "DoorayBoard 설정 — 화면 · 보드")
        XCTAssertEqual(window.frame.maxY, initialMaxY, accuracy: 1.0)
        let tab1Height = window.frame.height
        XCTAssertEqual(tab1Height, tab0Height, accuracy: 1.0)

        controller.selectTabForTesting(index: 2)
        XCTAssertEqual(window.title, "DoorayBoard 설정 — 숨긴 대화방")
        XCTAssertEqual(window.frame.maxY, initialMaxY, accuracy: 1.0)
        let tab2Height = window.frame.height
        XCTAssertEqual(tab2Height, tab1Height, accuracy: 1.0)

        // Filtered query still shows total active temporary mute count (2개) in section header
        controller.setRoomsSearchQueryForTesting("ID 1")
        let tab2Root = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 2).view)
        let tab2Texts = collectSubviews(ofType: NSTextField.self, in: tab2Root).map(\.stringValue)
        XCTAssertTrue(tab2Texts.contains("일시 알림 끄기 (2개)"))

        controller.selectTabForTesting(index: 3)
        XCTAssertEqual(window.title, "DoorayBoard 설정 — 동작 · 시스템")
        XCTAssertEqual(window.frame.maxY, initialMaxY, accuracy: 1.0)
    }

    func testQuickControlEscapeDismissHookAndRecentRowVisibleOpenVsDisappearedReplay() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar(identifier: .gregorian)
        let display = DisplayDescriptor(
            displayId: 22,
            name: "Main Display",
            frame: DisplayRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: DisplayRect(x: 0, y: 0, width: 1440, height: 875),
            isPrimary: true
        )

        let visibleId = UUID()
        let disappearedId = UUID()
        var activatedRecent: [(UUID, Bool)] = []
        var replayedIds: [UUID] = []

        var callbacks = QuickControlCallbacks()
        callbacks.openingForShortcut = { _ in CardRoomOpening(click: false, optionClick: false) }
        callbacks.onOpenShortcut = { shortcut, _, opt in
            guard case .recent(let id) = shortcut else { return false }
            activatedRecent.append((id, opt))
            return true
        }
        callbacks.onReplayNotification = { id in replayedIds.append(id) }

        let state = QuickControlState(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            connectionStatus: .connected,
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: [],
            recentItems: [
                RecentNotificationMenuItem(
                    id: visibleId,
                    title: "표시중인방",
                    sender: "김개발",
                    snippet: "열어주세요",
                    priority: .dm,
                    deliveredDate: now,
                    isCurrentlyVisible: true
                ),
                RecentNotificationMenuItem(
                    id: disappearedId,
                    title: "사라진방",
                    sender: "박리드",
                    snippet: "다시 띄워주세요",
                    priority: .group,
                    deliveredDate: now.addingTimeInterval(-30),
                    isCurrentlyVisible: false
                ),
            ],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 1,
            hasPinnedCards: false,
            hasUnpinnedCards: true,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.12.0",
            now: now,
            calendar: cal
        )

        var registerCalls = 0
        var cancelCalls = 0
        var capturedEscapeHandler: (@MainActor () -> Void)?

        let panel = QuickControlPanel(
            callbacks: callbacks,
            motionInputProvider: { AccessibilityMotionInput() },
            registerEscapeDismiss: { handler in
                registerCalls += 1
                capturedEscapeHandler = handler
                return {
                    cancelCalls += 1
                }
            }
        )
        defer { panel.dismiss() }

        let anchor = NSRect(x: -4000, y: -4240, width: 48, height: 24)
        let visibleFrame = NSRect(x: -5000, y: -5000, width: 1280, height: 775)
        panel.show(anchoredTo: anchor, state: state, visibleFrameOverride: visibleFrame)
        XCTAssertEqual(registerCalls, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        // Triggering registered Escape handler dismisses panel and cleans up transient hotkey
        capturedEscapeHandler?()
        XCTAssertFalse(panel.isPanelVisibleForTesting)
        XCTAssertEqual(cancelCalls, 1)

        // Re-open, expand recent drawer, check tooltips and tap disappeared vs visible rows
        panel.show(anchoredTo: anchor, state: state, visibleFrameOverride: visibleFrame)
        XCTAssertEqual(registerCalls, 2)
        panel.simulateRecentDrawerToggleForTesting()
        XCTAssertEqual(panel.recentRowToolTipsForTesting.count, 2)
        XCTAssertTrue(panel.recentRowToolTipsForTesting[0]?.contains("두레이 메신저에서 열기") ?? false)
        XCTAssertTrue(panel.recentRowToolTipsForTesting[1]?.contains("다시 표시") ?? false)

        // Disappeared row replays and keeps panel open
        panel.simulateRecentRowTapForTesting(index: 1)
        XCTAssertEqual(replayedIds, [disappearedId])
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        // Visible row opens in Dooray and dismisses panel (also cancelling escape registration)
        panel.simulateRecentRowTapForTesting(index: 0)
        XCTAssertEqual(activatedRecent.count, 1)
        XCTAssertEqual(activatedRecent.first?.0, visibleId)
        XCTAssertFalse(panel.isPanelVisibleForTesting)
        XCTAssertEqual(cancelCalls, 2)
    }

    func testReturningDisplayMenuCannotReplaceReopenedEscape() throws {
        @MainActor final class Tracking {
            var registrations = 0
            weak var panel: QuickControlPanel?
            var escape: (@MainActor () -> Void)?
            var menu: NSMenu?
            var reopened = false
        }
        let tracking = Tracking()
        let panel = QuickControlPanel(callbacks: QuickControlCallbacks(), registerEscapeDismiss: { handler in
            tracking.registrations += 1
            tracking.escape = handler
            return { tracking.escape = nil }
        })
        defer { panel.dismiss() }
        let state = makeFontScaleState(percent: 100)
        let show: @MainActor @Sendable () -> Void = {
            tracking.panel?.show(
                anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state,
                visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 775)
            )
        }
        tracking.panel = panel
        show()
        let button = try XCTUnwrap(collectSubviews(ofType: PillActionButton.self, in: XCTUnwrap(panel.contentView))
            .first { $0.toolTip?.hasPrefix("알림을 표시할 모니터 변경") == true })
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { notification in
            nonisolated(unsafe) let candidate = notification.object as? NSMenu
            MainActor.assumeIsolated {
                guard let menu = candidate, menu.items.first?.target === tracking.panel, tracking.menu == nil else { return }
                tracking.menu = menu
                let timer = Timer(timeInterval: 0, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let panel = tracking.panel else { return }
                        XCTAssertNil(tracking.escape)
                        panel.dismiss()
                        XCTAssertTrue(panel.ignoresMouseEvents)
                        show()
                        tracking.reopened = true
                        tracking.menu?.cancelTrackingWithoutAnimation()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertTrue(tracking.reopened)
        XCTAssertEqual(tracking.registrations, 2)
        try XCTUnwrap(tracking.escape)()
        XCTAssertFalse(panel.isVisible)
    }

    func testQueuedEscapeCannotDismissAReopenedQuickControlPanel() async throws {
        var registeredEscape: (@MainActor () -> Void)?
        let panel = QuickControlPanel(
            callbacks: QuickControlCallbacks(),
            motionInputProvider: { AccessibilityMotionInput() },
            registerEscapeDismiss: { handler in
                registeredEscape = handler
                return { registeredEscape = nil }
            }
        )
        defer { panel.dismiss() }

        let state = makeFontScaleState(percent: 100)
        let anchor = NSRect(x: -4000, y: -4240, width: 48, height: 24)
        let visibleFrame = NSRect(x: -5000, y: -5000, width: 1280, height: 775)
        func showPanel() {
            panel.show(anchoredTo: anchor, state: state, visibleFrameOverride: visibleFrame)
        }

        showPanel()
        XCTAssertTrue(panel.isPanelVisibleForTesting)
        let currentEscape = try XCTUnwrap(registeredEscape)
        currentEscape()
        XCTAssertFalse(panel.isPanelVisibleForTesting, "The active Escape callback must dismiss its panel")

        showPanel()
        let acceptedEscape = try XCTUnwrap(registeredEscape)
        await withCheckedContinuation { (delivered: CheckedContinuation<Void, Never>) in
            // Match the app's main-queue handoff after the hotkey has already been accepted.
            DispatchQueue.main.async {
                acceptedEscape()
                delivered.resume()
            }
            panel.dismiss()
            showPanel()
            XCTAssertTrue(panel.isPanelVisibleForTesting, "Reopening must succeed before queued Escape delivery")
        }

        XCTAssertTrue(panel.isPanelVisibleForTesting, "An Escape accepted for the previous presentation must not dismiss its replacement")
    }

    private func makeFontScaleState(percent: Int, displayMode: DisplayMode = .dedicatedBoard) -> QuickControlState {
        let display = DisplayDescriptor(
            displayId: 31,
            name: "Offscreen Display",
            frame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -5000, y: -5000, width: 1280, height: 775),
            isPrimary: true
        )
        return QuickControlState(
            settings: SettingsSnapshot(displayMode: displayMode, fontScalePercent: percent),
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
            appVersion: "1.12.0",
            now: Date(timeIntervalSince1970: 1_800_000_000),
            calendar: Calendar(identifier: .gregorian)
        )
    }

    func testQuickControlFontScaleStepperStepsResetsAndIsAdjustableForVoiceOver() throws {
        var selected: [Int] = []
        var callbacks = QuickControlCallbacks()
        callbacks.onSelectFontScalePercent = { selected.append($0) }
        let panel = QuickControlPanel(callbacks: callbacks, motionInputProvider: { AccessibilityMotionInput() })
        defer { panel.dismiss() }
        let anchor = NSRect(x: -4000, y: -4240, width: 48, height: 24)
        let visibleFrame = NSRect(x: -5000, y: -5000, width: 1280, height: 775)

        for displayMode in [DisplayMode.dedicatedBoard, .banner] {
            panel.show(anchoredTo: anchor, state: makeFontScaleState(percent: 100, displayMode: displayMode), visibleFrameOverride: visibleFrame)
            let stepper = try XCTUnwrap(panel.fontScaleStepperForTesting)
            XCTAssertEqual(stepper.percentTextForTesting, "100%")
            panel.layoutIfNeeded()
            let decrement = stepper.partFrameForTesting(.decrement)
            let reset = stepper.partFrameForTesting(.reset)
            let increment = stepper.partFrameForTesting(.increment)
            XCTAssertLessThanOrEqual(decrement.maxX, reset.minX + 0.5)
            XCTAssertLessThanOrEqual(reset.maxX, increment.minX + 0.5)
            XCTAssertTrue(stepper.bounds.contains(decrement) && stepper.bounds.contains(increment))
            XCTAssertGreaterThanOrEqual(reset.width, 40)
        }

        let stepper = try XCTUnwrap(panel.fontScaleStepperForTesting)
        stepper.simulateTapForTesting(.decrement)
        stepper.simulateTapForTesting(.increment)
        stepper.simulateTapForTesting(.reset)
        XCTAssertEqual(selected, [95, 105], "reset at the default is a no-op")
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        XCTAssertTrue(stepper.isAccessibilityElement())
        XCTAssertEqual(stepper.accessibilityRole(), .slider)
        XCTAssertEqual(stepper.accessibilityLabel(), "글자 크기")
        XCTAssertEqual(stepper.accessibilityValueDescription(), "글자 크기 100%")
        XCTAssertTrue(stepper.accessibilityPerformIncrement())
        XCTAssertTrue(stepper.accessibilityPerformDecrement())
        XCTAssertEqual(selected, [95, 105, 105, 95])

        panel.update(state: makeFontScaleState(percent: 70))
        let smallest = try XCTUnwrap(panel.fontScaleStepperForTesting)
        XCTAssertEqual(smallest.percentTextForTesting, "70%")
        XCTAssertEqual(smallest.accessibilityValueDescription(), "글자 크기 70%")
        smallest.simulateTapForTesting(.decrement)
        _ = smallest.accessibilityPerformDecrement()
        XCTAssertEqual(selected, [95, 105, 105, 95], "cannot go below 70%")
        let resetAction = try XCTUnwrap(smallest.accessibilityCustomActions()?.first { $0.name == "글자 크기 100%로 되돌리기" })
        XCTAssertTrue(resetAction.handler?() ?? false)
        XCTAssertEqual(selected.last, 100)

        panel.update(state: makeFontScaleState(percent: 160))
        let largest = try XCTUnwrap(panel.fontScaleStepperForTesting)
        largest.simulateTapForTesting(.increment)
        XCTAssertEqual(selected.last, 100, "cannot go above 160%")
        largest.simulateTapForTesting(.decrement)
        XCTAssertEqual(selected.last, 155)
    }

    func testSettingsFontScaleSliderDebouncesDragsAndAlwaysCommitsFinalValue() throws {
        var selected: [Int] = []
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectFontScalePercent = { selected.append($0) }
        let controller = SettingsWindowController(state: makeFontScaleState(percent: 100), callbacks: callbacks)
        defer { controller.close() }

        var scheduled: [DispatchWorkItem] = []
        controller.scheduleFontScaleCommit = { scheduled.append($0) }
        let slider = controller.fontScaleSliderForTesting
        let stepper = controller.fontScaleStepperForTesting
        XCTAssertEqual(slider.minValue, 70)
        XCTAssertEqual(slider.maxValue, 160)
        XCTAssertEqual(slider.numberOfTickMarks, 7, "ticks land on 70/85/100/115/130/145/160")
        XCTAssertEqual(stepper.increment, 5)
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "100%")
        XCTAssertEqual(slider.accessibilityValueDescription(), "글자 크기 100%")
        XCTAssertEqual(slider.accessibilityLabel(), "글자 크기")

        controller.dragFontScaleSliderForTesting(to: 123)
        controller.dragFontScaleSliderForTesting(to: 141.2)
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "140%", "label follows the drag live")
        XCTAssertEqual(slider.accessibilityValueDescription(), "글자 크기 140%")
        XCTAssertEqual(selected, [], "drags are debounced")
        XCTAssertTrue(controller.isFontScaleCommitPendingForTesting)

        var refreshedMidDrag = makeFontScaleState(percent: 100)
        refreshedMidDrag.settings.mentionKeywords = ["@새키워드"]
        controller.refresh(state: refreshedMidDrag)
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "140%", "an unrelated refresh keeps the dragged value")

        controller.endFontScaleSliderDragForTesting(at: 152)
        XCTAssertEqual(selected, [150], "mouse-up commits the final value at once")
        XCTAssertFalse(controller.isFontScaleCommitPendingForTesting)
        XCTAssertEqual(slider.doubleValue, 150)
        XCTAssertEqual(scheduled.count, 2)
        XCTAssertTrue(scheduled.allSatisfy(\.isCancelled))
        for item in scheduled { item.perform() }
        XCTAssertEqual(selected, [150], "the cancelled debounce never fires a stale value")

        controller.dragFontScaleSliderForTesting(to: 88)
        let pausedDrag = try XCTUnwrap(scheduled.last)
        XCTAssertFalse(pausedDrag.isCancelled)
        pausedDrag.perform()
        XCTAssertEqual(selected, [150, 90], "a paused drag applies live")

        controller.clickFontScaleStepperForTesting(to: 95)
        XCTAssertEqual(selected, [150, 90, 95])
        XCTAssertEqual(stepper.accessibilityValueDescription(), "글자 크기 95%")
        XCTAssertEqual(slider.doubleValue, 95)

        controller.dragFontScaleSliderForTesting(to: 114)
        let superseded = try XCTUnwrap(scheduled.last)
        controller.refresh(state: makeFontScaleState(percent: 130))
        XCTAssertTrue(superseded.isCancelled)
        superseded.perform()
        XCTAssertEqual(selected, [150, 90, 95], "a newer external scale supersedes the drag")
        XCTAssertEqual(controller.fontScaleValueTextForTesting, "130%")
        XCTAssertEqual(slider.doubleValue, 130)
        XCTAssertEqual(stepper.doubleValue, 130)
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
}
