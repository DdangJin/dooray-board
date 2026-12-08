import AppKit
import DoorayBoardCore
import DoorayBoardUI
import XCTest

@MainActor
final class QuickControlAndSettingsUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testQuickControlLayoutPanelFramePlacementAndClamping() {
        let panelSize = NSSize(width: 352, height: 420)
        let mainVisible = NSRect(x: 0, y: 0, width: 1440, height: 875)

        // 1. Anchored below status bar item near top-right -> drops below anchor and clamps within 8pt margin
        let topRightAnchor = NSRect(x: 1360, y: 875, width: 48, height: 24)
        let placed = QuickControlLayout.panelFrame(
            anchorRect: topRightAnchor,
            panelSize: panelSize,
            visibleFrame: mainVisible
        )
        XCTAssertEqual(placed.size, panelSize)
        XCTAssertEqual(placed.maxY, topRightAnchor.minY - 6, accuracy: 0.5)
        XCTAssertLessThanOrEqual(placed.maxX, mainVisible.maxX - 8 + 0.5)
        XCTAssertGreaterThanOrEqual(placed.minX, mainVisible.minX + 8 - 0.5)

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
        callbacks.onActivateHighPriority = { id, _ in activatedIds.append(id) }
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
            watcherStatus: .watching(appId: 59, lastRecId: 100),
            displays: [display],
            resolvedDisplay: display,
            targetDisplayName: display.name,
            highPriorityItems: [
                HighPriorityMenuItem(id: p1Id, title: "이디자인", priority: .dm, snippet: "확인 부탁"),
            ],
            recentItems: [recent1, recent2],
            dismissedHistory: [],
            snoozedCards: [],
            recentTitles: ["방 A", "방 B"],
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

        // 2x2 grid titles
        XCTAssertEqual(panel.toggleTileTitlesForTesting, ["일시정지", "보드 표시 중", "DM·멘션 집중", "AI 요약"])
        // Dedicated board shows displayMode + fontScale (no banner duration)
        XCTAssertEqual(panel.segmentedRowLabelsForTesting, ["표시 방식", "글자 크기"])

        // Accessibility & acceptsFirstMouse on QuickControlTile and SegmentedPillControl
        let contentView = try XCTUnwrap(panel.contentView)
        let tiles = collectSubviews(ofType: QuickControlTile.self, in: contentView)
        XCTAssertEqual(tiles.count, 4)
        for tile in tiles {
            XCTAssertTrue(tile.acceptsFirstMouse(for: nil))
            XCTAssertTrue(tile.isAccessibilityElement())
            XCTAssertFalse((tile.accessibilityLabel() ?? "").isEmpty)
        }
        let segControls = collectSubviews(ofType: SegmentedPillControl.self, in: contentView)
        XCTAssertEqual(segControls.count, 2)
        for seg in segControls {
            XCTAssertTrue(seg.acceptsFirstMouse(for: nil))
        }

        // Clicking toggles and recall keeps panel OPEN
        panel.simulateTileTapForTesting(index: 0)
        XCTAssertEqual(toggledPause, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        panel.simulateTileTapForTesting(index: 1)
        XCTAssertEqual(toggledHide, 1)
        XCTAssertTrue(panel.isPanelVisibleForTesting)

        panel.simulateTileTapForTesting(index: 2)
        XCTAssertEqual(selectedFilters, [.dmAndMentionOnly])
        XCTAssertTrue(panel.isPanelVisibleForTesting)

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
        let expandedContent = try XCTUnwrap(panel.contentView)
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

        // Adaptive banner mode switches segmented rows to "표시 방식" + "표시 시간"
        var bannerState = boardState
        bannerState.settings.displayMode = .banner
        panel.update(state: bannerState)
        XCTAssertEqual(panel.segmentedRowLabelsForTesting, ["표시 방식", "표시 시간"])
        XCTAssertEqual(panel.toggleTileTitlesForTesting, ["일시정지", "배너 모드", "DM·멘션 집중", "AI 요약"])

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
