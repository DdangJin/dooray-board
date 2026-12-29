import AppKit
import DoorayBoardCore
@testable import DoorayBoardUI
import ObjectiveC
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
        XCTAssertEqual(controller.hiddenRoomRowTitlesForTesting, ["주간 회의 (ID 1)"])
    }

    func testDisplayPopupDistinguishesIdenticalMonitorsAndKeepsCustomInput() throws {
        func display(_ id: UInt32, name: String, uuid: String, primary: Bool = false) -> DisplayDescriptor {
            let frame = DisplayRect(x: Double(id) * 1920, y: 0, width: 1920, height: 1080)
            return DisplayDescriptor(displayId: id, name: name, frame: frame, visibleFrame: frame, isPrimary: primary, uuid: uuid)
        }
        var state = makeState(settings: SettingsSnapshot(targetDisplayName: "DELL", targetDisplayId: 3, targetDisplayUUID: "second"))
        state.displays = [
            display(1, name: "Built-in", uuid: "built-in", primary: true),
            display(2, name: "DELL", uuid: "first"),
            display(3, name: "DELL", uuid: "second"),
        ]
        state.resolvedDisplay = ScreenMatcher.resolveTargetDisplay(for: state.settings, in: state.displays)
        state.targetDisplayName = "DELL"

        var selections: [(String, UInt32?, String?)] = []
        var customPrompts = 0
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectDisplay = { selections.append(($0, $1, $2)) }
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
        XCTAssertEqual(Set(secondaryIndices.map { popup.itemTitles[$0] }).count, 2, "Identical monitor choices must have distinct visible labels.")
        XCTAssertEqual(popup.indexOfSelectedItem, secondaryIndices.last, "The saved display ID selects the second DELL monitor.")
        for index in secondaryIndices {
            menu.performActionForItem(at: index)
        }
        XCTAssertEqual(selections.map(\.0), ["DELL", "DELL"])
        XCTAssertEqual(selections.map(\.1), [2, 3])
        XCTAssertEqual(selections.map(\.2), ["first", "second"])

        let customIndex = try XCTUnwrap(popup.itemTitles.firstIndex(of: customTitle))
        menu.performActionForItem(at: customIndex)
        XCTAssertEqual(customPrompts, 1)
        XCTAssertEqual(selections.count, 2, "Custom entry must not select a monitor.")

        state.displays[2] = display(3, name: "DELL", uuid: "replacement")
        state.resolvedDisplay = ScreenMatcher.resolveTargetDisplay(for: state.settings, in: state.displays)
        controller.refresh(state: state)
        XCTAssertEqual(popup.titleOfSelectedItem, "모니터 연결 끊김 (DELL)")
        menu.performActionForItem(at: popup.indexOfSelectedItem)
        XCTAssertEqual(selections.count, 2, "The disconnected row must not downgrade the selection to a name match.")
    }

    func testQuickControlMonitorMenuDistinguishesIdenticalMonitorsAndChecksOnlyResolvedTarget() throws {
        func display(_ id: UInt32, x: Double, uuid: String) -> DisplayDescriptor {
            let frame = DisplayRect(x: x, y: -5000, width: 1920, height: 1080)
            return DisplayDescriptor(displayId: id, name: "DELL", frame: frame, visibleFrame: frame, isPrimary: false, uuid: uuid)
        }
        let first = display(2, x: -6920, uuid: "first")
        let second = display(3, x: -5000, uuid: "second")
        var state = makeState(settings: SettingsSnapshot(targetDisplayName: "DELL", targetDisplayId: 3, targetDisplayUUID: "second"))
        state.displays = [first, second]
        state.targetDisplayName = "DELL"
        state.resolvedDisplay = ScreenMatcher.resolveTargetDisplay(for: state.settings, in: state.displays)

        var selectedIds: [UInt32?] = []
        var selectedUUIDs: [String?] = []
        var customPrompts = 0
        var callbacks = QuickControlCallbacks()
        callbacks.onSelectDisplay = { _, id, uuid in
            selectedIds.append(id)
            selectedUUIDs.append(uuid)
        }
        callbacks.onPromptCustomDisplay = { customPrompts += 1 }
        let panel = QuickControlPanel(callbacks: callbacks, motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
        panel.show(
            anchoredTo: NSRect(x: -4100, y: -4420, width: 40, height: 24), state: state,
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 960, height: 640)
        )
        defer { panel.dismiss() }

        // Exercise the real monitor button without entering AppKit's event-tracking loop.
        let method = try XCTUnwrap(class_getInstanceMethod(NSMenu.self, #selector(NSMenu.popUp(positioning:at:in:))))
        var capturedMenu: NSMenu?
        let capture: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, _ in
            capturedMenu = menu
            return false
        }
        let replacement = imp_implementationWithBlock(capture)
        let original = method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }

        func openMonitorMenu() throws -> NSMenu {
            capturedMenu = nil
            let content = try XCTUnwrap(panel.contentView)
            let button = try XCTUnwrap(descendants(of: PillActionButton.self, in: content).first {
                $0.toolTip?.hasPrefix("알림을 표시할 모니터 변경") == true
            })
            XCTAssertTrue(button.accessibilityPerformPress())
            return try XCTUnwrap(capturedMenu)
        }

        let menu = try openMonitorMenu()
        let displayItems = menu.items.filter { $0.title.hasPrefix("DELL") }
        XCTAssertEqual(displayItems.count, 2)
        XCTAssertEqual(Set(displayItems.map(\.title)).count, 2)
        XCTAssertEqual(displayItems.map(\.state), [.off, .on])
        for item in displayItems {
            menu.dispatchEnabledItem(at: menu.index(of: item))
        }
        XCTAssertEqual(selectedIds, [2, 3])
        XCTAssertEqual(selectedUUIDs, ["first", "second"])

        state.displays = [first, display(3, x: -6920, uuid: "replacement")]
        state.resolvedDisplay = ScreenMatcher.resolveTargetDisplay(for: state.settings, in: state.displays)
        panel.update(state: state)
        XCTAssertNil(state.resolvedDisplay)
        XCTAssertTrue(panel.hasDisconnectedDisplayNoticeForTesting)
        let disconnectedMenu = try openMonitorMenu()
        XCTAssertFalse(disconnectedMenu.items.contains { $0.state == .on })
        XCTAssertEqual(Set(disconnectedMenu.items.filter { $0.title.hasPrefix("DELL") }.map(\.title)).count, 2,
                       "Choices with the same arrangement coordinates also need distinct labels.")

        disconnectedMenu.dispatchEnabledItem(at: disconnectedMenu.indexOfItem(withTitle: "모니터 이름 직접 입력…"))
        XCTAssertEqual(customPrompts, 1)
        XCTAssertEqual(selectedIds, [2, 3], "Custom entry does not select a display.")
    }

    func testRoomSearchRefreshUpdatesSectionTotalsForNonmatchingRooms() throws {
        let expiry = Date(timeIntervalSince1970: 1_800_003_600)
        var settings = SettingsSnapshot(
            hiddenChannelIds: [uiRoomRuleKey("1"), uiRoomRuleKey("2")],
            mutedUntilByChannelId: [uiRoomRuleKey("3"): expiry],
            vipChannelIds: [uiRoomRuleKey("4")]
        )
        let rooms: [RoomRuleOption] = [
            .init(key: uiRoomRuleKey("1"), title: "주간 회의"), .init(key: uiRoomRuleKey("2"), title: "일일 회의"),
            .init(key: uiRoomRuleKey("3"), title: "주간 업무"), .init(key: uiRoomRuleKey("4"), title: "주간 알림"),
            .init(key: uiRoomRuleKey("5"), title: "월간 회의"), .init(key: uiRoomRuleKey("6"), title: "월간 알림"),
            .init(key: uiRoomRuleKey("7"), title: "월간 업무"),
        ]
        let controller = makeController(state: makeState(settings: settings, roomRuleOptions: rooms))
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        controller.setRoomsSearchQueryForTesting("주간")
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)

        settings.hiddenChannelIds.insert(uiRoomRuleKey("5"))
        settings.vipChannelIds.insert(uiRoomRuleKey("6"))
        settings.mutedUntilByChannelId[uiRoomRuleKey("7")] = expiry
        controller.refresh(state: makeState(settings: settings, roomRuleOptions: rooms))

        XCTAssertEqual(controller.roomsSearchFieldForTesting.stringValue, "주간")
        XCTAssertEqual(controller.hiddenRoomRowTitlesForTesting, ["주간 회의 (ID 1)"])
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
        let title = "대화방 (ID 3)"
        let settings = SettingsSnapshot(mutedUntilByChannelId: [uiRoomRuleKey("3"): expiry])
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

    func testSameNamedRoomsOfferSeparateHideActions() throws {
        let first = RoomRuleOption(key: uiRoomRuleKey("11"), title: "공용 회의")
        let second = RoomRuleOption(key: uiRoomRuleKey("12"), title: "공용 회의")
        var muted: [RoomRuleTarget] = []
        var callbacks = SettingsWindowCallbacks()
        callbacks.onMuteRoom = { muted.append($0) }
        let controller = SettingsWindowController(
            state: makeState(settings: SettingsSnapshot(), roomRuleOptions: [first, second]), callbacks: callbacks
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        controller.setRoomsSearchQueryForTesting("공용 회의")
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        let buttons = descendants(of: NSButton.self, in: page).filter { $0.title == "숨기기" }
        XCTAssertEqual(Set(buttons.compactMap { $0.accessibilityLabel() }).count, 2)

        let firstButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel()?.contains("ID 11") == true })
        let secondButton = try XCTUnwrap(buttons.first { $0.accessibilityLabel()?.contains("ID 12") == true })
        firstButton.performClick(nil)
        secondButton.performClick(nil)
        XCTAssertEqual(muted, [uiRoomRuleTarget("11"), uiRoomRuleTarget("12")])

        controller.refresh(state: makeState(settings: SettingsSnapshot(), roomRuleOptions: [second]))
        firstButton.performClick(nil)
        XCTAssertEqual(muted, [uiRoomRuleTarget("11"), uiRoomRuleTarget("12")], "A removed row must not apply another room's rule")
    }

    func testRoomSearchRefreshUpdatesRecentVIPActionForMatchingRoom() throws {
        var settings = SettingsSnapshot(vipChannelIds: [uiRoomRuleKey("1")])
        let rooms = [RoomRuleOption(key: uiRoomRuleKey("2"), title: "주간 회의")]
        let controller = makeController(state: makeState(settings: settings, roomRuleOptions: rooms))
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        controller.setRoomsSearchQueryForTesting("주간")
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        XCTAssertTrue(descendants(of: NSButton.self, in: page).contains { $0.title == "VIP 지정" })

        settings.vipChannelIds = [uiRoomRuleKey("2")]
        controller.refresh(state: makeState(settings: settings, roomRuleOptions: rooms))

        let buttons = descendants(of: NSButton.self, in: page)
        XCTAssertTrue(buttons.contains { $0.title == "숨기기" })
        XCTAssertFalse(buttons.contains { $0.title == "VIP 지정" })
    }

    func testRecentRoomCannotBeHiddenAgainWhileItsIDIsMuted() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rooms = [RoomRuleOption(key: uiRoomRuleKey("8"), title: "이름이 바뀐 회의")]
        let controller = makeController(state: makeState(settings: SettingsSnapshot(), roomRuleOptions: rooms, now: now))
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)

        func hideButtonCount() -> Int {
            descendants(of: NSButton.self, in: page).filter { $0.title == "숨기기" }.count
        }

        XCTAssertEqual(hideButtonCount(), 1)
        let cases: [(SettingsSnapshot, Int)] = [
            (SettingsSnapshot(hiddenChannelIds: [uiRoomRuleKey("8")]), 0),
            (SettingsSnapshot(mutedUntilByChannelId: [uiRoomRuleKey("8"): now.addingTimeInterval(60)]), 0),
            (SettingsSnapshot(mutedUntilByChannelId: [uiRoomRuleKey("8"): now]), 1),
            (SettingsSnapshot(hiddenChannelIds: [uiRoomRuleKey("9")]), 1),
        ]
        for (settings, expected) in cases {
            controller.refresh(state: makeState(settings: settings, roomRuleOptions: rooms, now: now))
            XCTAssertEqual(hideButtonCount(), expected)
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
            state: state ?? makeState(
                settings: SettingsSnapshot(hiddenChannelIds: [uiRoomRuleKey("1"), uiRoomRuleKey("2")]),
                roomRuleOptions: [.init(key: uiRoomRuleKey("1"), title: "주간 회의"), .init(key: uiRoomRuleKey("2"), title: "일일 회의")]
            ),
            callbacks: SettingsWindowCallbacks()
        )
    }

    private func makeState(
        settings: SettingsSnapshot,
        roomRuleOptions: [RoomRuleOption] = [],
        now: Date = Date(timeIntervalSince1970: 1_800_000_000),
        calendar: Calendar = Calendar(identifier: .gregorian)
    ) -> QuickControlState {
        QuickControlState(
            settings: settings,
            connectionStatus: .connecting,
            displays: [], resolvedDisplay: nil, targetDisplayName: "테스트 모니터",
            highPriorityItems: [], recentItems: [], dismissedHistory: [], snoozedCards: [],
            roomRuleOptions: roomRuleOptions, visibleCount: 0, hasPinnedCards: false, hasUnpinnedCards: false,
            isSummarizerAvailable: false, updateStatus: .idle, loginItemState: nil,
            appVersion: "1.0.0", now: now, calendar: calendar
        )
    }
}
