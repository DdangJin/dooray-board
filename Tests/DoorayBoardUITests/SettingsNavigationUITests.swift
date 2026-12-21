import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class SettingsNavigationUITests: XCTestCase {
    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testCategoryShortcutKeepsSizeAndRoomSearch() throws {
        let controller = makeController()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let initialSize = window.frame.size

        XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("3", in: window)))
        XCTAssertEqual(window.toolbar?.selectedItemIdentifier?.rawValue, "rooms")
        XCTAssertEqual(controller.tabViewForTesting.selectedTabViewItem?.identifier as? String, "rooms")
        controller.setRoomsSearchQueryForTesting("주간")

        XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("1", in: window)))
        XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("3", in: window)))
        XCTAssertEqual(window.frame.size, initialSize)
        XCTAssertEqual(controller.hiddenRoomRowTitlesForTesting, ["주간 회의"])
    }

    func testDisplayPopupSelectsEachMonitorWithTheSameLabelAndKeepsCustomInput() throws {
        func display(_ id: UInt32, name: String, primary: Bool = false) -> DisplayDescriptor {
            let frame = DisplayRect(x: Double(id) * 1920, y: 0, width: 1920, height: 1080)
            return DisplayDescriptor(displayId: id, name: name, frame: frame, visibleFrame: frame, isPrimary: primary)
        }
        var state = makeState(settings: SettingsSnapshot(targetDisplayName: "DELL", targetDisplayId: 3))
        state.displays = [display(1, name: "Built-in", primary: true), display(2, name: "DELL"), display(3, name: "DELL")]
        state.resolvedDisplay = state.displays[2]
        state.targetDisplayName = "DELL"

        var selections: [(String, UInt32?)] = []
        var customPrompts = 0
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectDisplay = { selections.append(($0, $1)) }
        callbacks.onPromptCustomDisplay = { customPrompts += 1 }
        let controller = SettingsWindowController(state: state, callbacks: callbacks)
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(window.performKeyEquivalent(with: try commandKey("2", in: window)))
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        let customTitle = "모니터 이름 직접 입력…"
        let popup = try XCTUnwrap(descendants(of: NSPopUpButton.self, in: page).first { $0.itemTitles.contains(customTitle) })

        let menu = try XCTUnwrap(popup.menu)
        let secondaryIndices = popup.itemTitles.indices.filter { popup.itemTitles[$0].hasPrefix("DELL") }
        XCTAssertEqual(secondaryIndices.count, 2)
        XCTAssertEqual(popup.indexOfSelectedItem, secondaryIndices.last, "The saved display ID selects the second DELL monitor.")
        for index in secondaryIndices {
            menu.performActionForItem(at: index)
        }
        XCTAssertEqual(selections.map(\.0), ["DELL", "DELL"])
        XCTAssertEqual(selections.map(\.1), [2, 3])

        let customIndex = try XCTUnwrap(popup.itemTitles.firstIndex(of: customTitle))
        menu.performActionForItem(at: customIndex)
        XCTAssertEqual(customPrompts, 1)
        XCTAssertEqual(selections.count, 2, "Custom entry must not select a monitor.")
    }

    func testRoomSearchRefreshUpdatesSectionTotalsForNonmatchingRooms() throws {
        let expiry = Date(timeIntervalSince1970: 1_800_003_600)
        var settings = SettingsSnapshot(
            hiddenChannelTitles: ["주간 회의", "일일 회의"],
            mutedUntilByTitle: ["주간 업무": expiry],
            vipChannelTitles: ["주간 알림"]
        )
        let controller = makeController(state: makeState(settings: settings))
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        controller.setRoomsSearchQueryForTesting("주간")
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)

        settings.hiddenChannelTitles.insert("월간 회의")
        settings.vipChannelTitles.insert("월간 알림")
        settings.mutedUntilByTitle["월간 업무"] = expiry
        controller.refresh(state: makeState(settings: settings))

        XCTAssertEqual(controller.roomsSearchFieldForTesting.stringValue, "주간")
        XCTAssertEqual(controller.hiddenRoomRowTitlesForTesting, ["주간 회의"])
        let labels = descendants(of: NSTextField.self, in: page).map(\.stringValue)
        XCTAssertTrue(labels.contains("숨긴 대화방 (3개)"), "\(labels)")
        XCTAssertTrue(labels.contains("VIP 대화방 (2개)"), "\(labels)")
        XCTAssertTrue(labels.contains("일시 알림 끄기 (2개)"), "\(labels)")
    }

    func testTemporaryMuteRefreshUpdatesRelativeTimeAcrossMidnight() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2)))
        let before = midnight.addingTimeInterval(-60)
        let after = midnight.addingTimeInterval(60)
        let expiry = midnight.addingTimeInterval(3_600)
        let title = "주간 업무"
        let settings = SettingsSnapshot(mutedUntilByTitle: [title: expiry])
        let controller = makeController(state: makeState(settings: settings, now: before, calendar: calendar))
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)

        func label(relativeTo now: Date) -> String {
            "\(title) (\(BoardFormatters.formatWakeTime(expiry, relativeTo: now, calendar: calendar))까지)"
        }

        let originalLabel = try XCTUnwrap(descendants(of: NSTextField.self, in: page).first { $0.stringValue == label(relativeTo: before) })
        let stillBeforeMidnight = before.addingTimeInterval(30)
        controller.refresh(state: makeState(settings: settings, now: stillBeforeMidnight, calendar: calendar))
        XCTAssertTrue(descendants(of: NSTextField.self, in: page).contains { $0 === originalLabel })

        controller.refresh(state: makeState(settings: settings, now: after, calendar: calendar))
        let labels = descendants(of: NSTextField.self, in: page).map(\.stringValue)
        XCTAssertTrue(labels.contains(label(relativeTo: after)), "\(labels)")
        XCTAssertFalse(labels.contains(label(relativeTo: before)), "\(labels)")
    }

    func testRoomSearchRefreshUpdatesRecentVIPActionForMatchingRoom() throws {
        var settings = SettingsSnapshot(vipChannelTitles: ["일일 회의"])
        let recentTitles = ["[TEST] 주간 회의"]
        let controller = makeController(state: makeState(settings: settings, recentTitles: recentTitles))
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        controller.setRoomsSearchQueryForTesting("TEST")
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        XCTAssertTrue(descendants(of: NSButton.self, in: page).contains { $0.title == "VIP 지정" })

        settings.vipChannelTitles = ["주간 회의"]
        controller.refresh(state: makeState(settings: settings, recentTitles: recentTitles))

        let buttons = descendants(of: NSButton.self, in: page)
        XCTAssertTrue(buttons.contains { $0.title == "숨기기" })
        XCTAssertFalse(buttons.contains { $0.title == "VIP 지정" })
    }

    func testRecentRoomCannotBeHiddenAgainWhileItsAliasIsMuted() throws {
        let title = "주간 회의"
        let alias = "[TEST] \(title)"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = makeController(state: makeState(settings: SettingsSnapshot(), recentTitles: [alias], now: now))
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)

        func hideButtonCount() -> Int {
            descendants(of: NSButton.self, in: page).filter { $0.title == "숨기기" }.count
        }

        XCTAssertEqual(hideButtonCount(), 1, "unmuted alias")
        let cases: [(String, SettingsSnapshot, String, Int)] = [
            ("literal hidden", SettingsSnapshot(hiddenChannelTitles: [title]), title, 0),
            ("literal muted", SettingsSnapshot(mutedUntilByTitle: [title: now.addingTimeInterval(60)]), title, 0),
            ("alias hidden", SettingsSnapshot(hiddenChannelTitles: [title]), alias, 0),
            ("alias muted", SettingsSnapshot(mutedUntilByTitle: [title: now.addingTimeInterval(60)]), alias, 0),
            ("expired alias mute", SettingsSnapshot(mutedUntilByTitle: [title: now]), alias, 1),
        ]
        for (name, settings, recentTitle, expected) in cases {
            controller.refresh(state: makeState(settings: settings, recentTitles: [recentTitle], now: now))
            XCTAssertEqual(hideButtonCount(), expected, name)
        }
    }

    func testWeekdaysCheckboxPreservesSavedQuietHoursMinutes() throws {
        var updates: [(start: Int, end: Int, weekdaysOnly: Bool)] = []
        var callbacks = SettingsWindowCallbacks()
        callbacks.onUpdateCustomQuietHours = { updates.append(($0, $1, $2)) }
        var settings = SettingsSnapshot(quietHoursOption: .custom)
        let controller = SettingsWindowController(state: makeState(settings: settings), callbacks: callbacks)
        defer { controller.close() }

        let page = try XCTUnwrap(controller.tabViewForTesting.tabViewItem(at: 0).view)
        let checkbox = try XCTUnwrap(descendants(of: NSButton.self, in: page).first {
            $0.title == "평일(월~금)만 적용"
        })
        let popups = descendants(of: NSPopUpButton.self, in: page)
        let start = try XCTUnwrap(popups.first { $0.accessibilityLabel() == "방해 금지 시작 분" })
        let end = try XCTUnwrap(popups.first { $0.accessibilityLabel() == "방해 금지 종료 분" })

        for (startMinute, endMinute) in [(0, 30), (7, 59), (45, 0)] {
            settings.customQuietStartMinute = 21 * 60 + startMinute
            settings.customQuietEndMinute = 8 * 60 + endMinute
            controller.refresh(state: makeState(settings: settings))
            XCTAssertEqual(start.titleOfSelectedItem, String(format: "%02d분", startMinute))
            XCTAssertEqual(end.titleOfSelectedItem, String(format: "%02d분", endMinute))
            XCTAssertTrue(updates.isEmpty, "refresh must not persist edits")

            checkbox.performClick(nil)

            XCTAssertEqual(updates.count, 1)
            let update = try XCTUnwrap(updates.popLast())
            XCTAssertTrue(update.weekdaysOnly)
            XCTAssertEqual(update.end, settings.customQuietEndMinute)
            XCTAssertEqual(update.start, settings.customQuietStartMinute)

            if startMinute == 7 {
                let menu = try XCTUnwrap(start.menu)
                let quarterHour = try XCTUnwrap(start.itemTitles.firstIndex(of: "15분"))
                menu.performActionForItem(at: quarterHour)
                XCTAssertEqual(updates.count, 1)
                let edited = try XCTUnwrap(updates.popLast())
                XCTAssertEqual(edited.start, 21 * 60 + 15)
                XCTAssertEqual(edited.end, settings.customQuietEndMinute, "editing one endpoint preserves the other's exact minute")
                XCTAssertTrue(edited.weekdaysOnly)
            }
        }
    }

    func testSectionJumpRevealsQuietHoursWhileKeepingNavigationVisible() throws {
        let controller = makeController()
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        window.setContentSize(NSSize(width: window.contentRect(forFrameRect: window.frame).width, height: 340))
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()

        let quietHoursLink = try XCTUnwrap(descendants(of: NSButton.self, in: content).first { $0.title == "방해 금지" })
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        let scroller = try XCTUnwrap(descendants(of: NSScrollView.self, in: page).first)
        let doc = try XCTUnwrap(scroller.documentView)
        let heading = try XCTUnwrap(descendants(of: NSTextField.self, in: doc).first { $0.stringValue == "자동 정리 및 방해 금지" })
        let headingFrame = doc.convert(heading.bounds, from: heading)
        XCTAssertFalse(scroller.documentVisibleRect.contains(headingFrame))

        quietHoursLink.performClick(nil)

        XCTAssertTrue(scroller.documentVisibleRect.contains(headingFrame))
        XCTAssertFalse(quietHoursLink.isDescendant(of: scroller))
    }

    private func commandKey(_ key: String, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
        ))
    }

    private func descendants<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? descendants(of: type, in: child)
        }
    }

    private func makeController(
        state: QuickControlState? = nil
    ) -> SettingsWindowController {
        SettingsWindowController(
            state: state ?? makeState(settings: SettingsSnapshot(hiddenChannelTitles: ["주간 회의", "일일 회의"])),
            callbacks: SettingsWindowCallbacks()
        )
    }

    private func makeState(
        settings: SettingsSnapshot,
        recentTitles: [String] = [],
        now: Date = Date(timeIntervalSince1970: 1_800_000_000),
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> QuickControlState {
        QuickControlState(
            settings: settings,
            watcherStatus: .initializing,
            displays: [], resolvedDisplay: nil, targetDisplayName: "테스트 모니터",
            highPriorityItems: [], recentItems: [], dismissedHistory: [], snoozedCards: [],
            recentTitles: recentTitles, visibleCount: 0, hasPinnedCards: false, hasUnpinnedCards: false,
            isSummarizerAvailable: false, updateStatus: .idle, loginItemState: nil,
            appVersion: "1.0.0", now: now, calendar: calendar
        )
    }
}
