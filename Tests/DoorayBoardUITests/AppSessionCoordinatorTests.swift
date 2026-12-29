import AppKit
@testable import DoorayBoard
@testable import DoorayBoardAdapters
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class AppSessionCoordinatorTests: XCTestCase {
    func testActivationLabelsMatchConfiguredOpenDestination() throws {
        for (enabled, running, activeChannel, canResolve, opensRoom) in [
            (true, true, nil as String?, true, true),
            (false, true, nil, true, false),
            (false, false, nil, true, true),
            (true, true, "42", true, false),
            (true, true, nil, false, false)
        ] {
            for surface in ["banner menu", "banner footer", "banner VoiceOver", "board VoiceOver"] {
                let mode: DisplayMode = surface.hasPrefix("banner") ? .banner : .dedicatedBoard
                let h = makeHarness(initialSettings: SettingsSnapshot(
                    displayMode: mode, toastDuration: 0, useDeepLinkOnCardClick: enabled
                ), canResolveDeepLink: canResolve)
                defer { h.overlay.stop() }
                h.workspace.doorayRunning = running
                h.readSyncWatcher.activeChannelId = activeChannel
                h.coordinator.handleWatcherEvent(.notifications([
                    bannerNote(1, "First reply"), bannerNote(2, "Second reply")
                ]))

                if mode == .banner {
                    let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
                    try XCTUnwrap(panel.onToggleExpansionRequested)(panel)
                    XCTAssertTrue(panel.isExpanded)
                    let card = try XCTUnwrap(panel.contentView as? BannerCardView)
                    let menu = panel.contextMenuForTesting()
                    let expected = opensRoom ? "대화방 열기" : "두레이 메신저 열기"
                    XCTAssertEqual(menu.items.first?.title, expected)
                    switch surface {
                    case "banner menu":
                        menu.dispatchEnabledItem(at: 0)
                    case "banner footer":
                        let open = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }
                            .first { $0.title.hasSuffix("열기") })
                        XCTAssertEqual(open.title, expected)
                        XCTAssertEqual(open.toolTip, expected)
                        XCTAssertEqual(open.accessibilityLabel(), expected)
                        XCTAssertTrue(open.accessibilityPerformPress())
                    default:
                        let open = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name.hasSuffix("열기") })
                        XCTAssertEqual(open.name, expected)
                        XCTAssertTrue(open.handler?() == true)
                    }
                } else {
                    let card = try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first)
                    let expected = opensRoom ? "대화방 열기" : "Dooray 메신저 열기"
                    XCTAssertEqual(card.contextMenuForTesting().items.first?.title, expected)
                    let open = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name.hasSuffix("열기") })
                    XCTAssertEqual(open.name, expected)
                    XCTAssertTrue(open.handler?() == true)
                }
                XCTAssertEqual(h.workspace.openedURLs.map(\.path), opensRoom ? ["/messenger/channel/42"] : [], surface)
                XCTAssertEqual(h.workspace.activateCount, opensRoom ? 0 : 1, surface)
            }
        }
    }

    func testBotTickerTooltipMatchesResolvedOpeningWithoutChangingRouting() throws {
        for (activeRoom, generation, preferDeepLink, tooltip, opensRoom) in [
            ("42", 1 as UInt64, true, "클릭하여 Dooray 메신저 열기", false),
            ("99", 1, true, "클릭하여 해당 대화방 열기 (⌥클릭: 재로딩 없이 메신저 열기)", true),
            ("99", 1, false, "클릭하여 Dooray 메신저 열기 (⌥클릭: 대화방 딥링크 이동)", false),
            ("99", 2, true, "클릭하여 Dooray 메신저 열기", false)
        ] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, hideFromScreenSharing: true, useDeepLinkOnCardClick: preferDeepLink
            ))
            defer { h.overlay.stop() }
            h.workspace.doorayRunning = true
            h.readSyncWatcher.activeChannelId = activeRoom
            h.readSyncWatcher.ownsTitleMappingCache = true
            h.readSyncWatcher.routingAccountGeneration = 1

            let snippet = "Example private bot text"
            var human = bannerNote(1, "Example message", room: "51")
            human.tenantHost = "example.dooray.com"
            human.roomReadAccountGeneration = 1
            var bot = DoorayNotification(
                recId: 2, title: "Example Alerts", subtitle: nil, body: snippet,
                sender: "Example Bot", priority: .bot, deliveredDate: h.clock.now(), isTest: false, channelId: "42"
            )
            bot.tenantHost = human.tenantHost
            bot.roomReadAccountGeneration = generation
            h.coordinator.handleWatcherEvent(.notifications([human, bot]))

            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            XCTAssertNotNil(panel.botTickerViewForTesting)
            let card = try XCTUnwrap(h.engine.snapshot.cards.first { $0.highestPriority == .bot })
            let menu = panel.botTickerMenuForTesting(for: [card])
            let row = try XCTUnwrap(menu.items.first)
            XCTAssertEqual(row.toolTip, tooltip, "Room \(activeRoom), generation \(generation)")
            XCTAssertFalse(row.title.contains(snippet))
            XCTAssertFalse(row.toolTip?.contains(snippet) == true)
            menu.dispatchEnabledItem(at: 0)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), opensRoom ? ["/messenger/channel/42"] : [])
            XCTAssertEqual(h.workspace.activateCount, opensRoom ? 0 : 1)
        }
    }

    func testRetainedBotTickerOpeningRechecksSelectedModifierForTheSameRow() throws {
        for (preferDeepLink, optionPressed, startsInRoom, retainedActivates, freshOpensRoom) in [
            (true, false, true, false, true),
            (false, true, true, false, true),
            (true, false, false, false, false),
            (false, true, false, false, false),
            (true, true, true, true, false),
            (false, false, true, true, false)
        ] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, useDeepLinkOnCardClick: preferDeepLink
            ))
            defer { h.overlay.stop() }
            h.workspace.doorayRunning = true
            h.readSyncWatcher.activeChannelId = startsInRoom ? "42" : "99"
            h.readSyncWatcher.routingAccountGeneration = 1

            var human = bannerNote(1, "Example message", room: "51")
            human.tenantHost = "example.dooray.com"
            human.roomReadAccountGeneration = 1
            var bot = DoorayNotification(
                recId: 2, title: "Example Alerts", subtitle: nil, body: "Build finished",
                sender: "Example Bot", priority: .bot, deliveredDate: h.clock.now(), isTest: false, channelId: "42"
            )
            bot.tenantHost = human.tenantHost
            bot.roomReadAccountGeneration = 1
            h.coordinator.handleWatcherEvent(.notifications([human, bot]))

            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            XCTAssertNotNil(panel.botTickerViewForTesting)
            let card = try XCTUnwrap(h.engine.snapshot.cards.first { $0.highestPriority == .bot })
            let menu = panel.botTickerMenuForTesting(for: [card])
            // Select the modifier at invocation, not at menu construction.
            panel.botTickerOptionPressed = { optionPressed }
            h.readSyncWatcher.activeChannelId = startsInRoom ? "99" : "42"
            let current = try XCTUnwrap(h.engine.snapshot.cards.first { $0.id == card.id })
            let context = "prefer: \(preferDeepLink), Option: \(optionPressed), started in room: \(startsInRoom)"
            menu.dispatchEnabledItem(at: 0)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), [], context)
            XCTAssertEqual(h.workspace.activateCount, retainedActivates ? 1 : 0, context)

            let beforeOpen = h.workspace.openedURLs.count
            let beforeActivate = h.workspace.activateCount
            let fresh = panel.botTickerMenuForTesting(for: [current])
            fresh.dispatchEnabledItem(at: 0)
            XCTAssertEqual(h.workspace.openedURLs.dropFirst(beforeOpen).map(\.path),
                           freshOpensRoom ? ["/messenger/channel/42"] : [], context)
            XCTAssertEqual(h.workspace.activateCount - beforeActivate, freshOpensRoom ? 0 : 1, context)
        }
    }

    func testRetainedVoiceOverOpenActionDoesNotSwitchFromMessengerToRoom() throws {
        for mode: DisplayMode in [.banner, .dedicatedBoard] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: mode, toastDuration: 0, useDeepLinkOnCardClick: true
            ))
            defer { h.overlay.stop() }
            h.readSyncWatcher.activeChannelId = "42"
            h.coordinator.handleWatcherEvent(.notifications([bannerNote(1, "Review")]))
            let view: NSView
            if mode == .banner {
                view = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first?.contentView)
            } else {
                view = try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first)
            }
            let retained = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name.hasSuffix("메신저 열기") })
            h.readSyncWatcher.activeChannelId = "99"
            XCTAssertEqual(retained.handler?(), false)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), [])
            XCTAssertEqual(h.workspace.activateCount, 0)

            let current = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "대화방 열기" })
            XCTAssertEqual(current.handler?(), true)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"])
        }
    }

    func testOpenContextMenuKeepsItsOfferedDestination() throws {
        for mode: DisplayMode in [.banner, .dedicatedBoard] {
            for movesMessenger in [false, true] {
                let h = makeHarness(initialSettings: SettingsSnapshot(
                    displayMode: mode, toastDuration: 0, useDeepLinkOnCardClick: true
                ))
                defer { h.overlay.stop() }
                h.readSyncWatcher.activeChannelId = "42"
                h.coordinator.handleWatcherEvent(.notifications([bannerNote(1, "Review")]))

                let makeMenu: () -> NSMenu
                if mode == .banner {
                    makeMenu = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first).contextMenuForTesting
                } else {
                    makeMenu = try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first).contextMenuForTesting
                }
                let offered = makeMenu()
                XCTAssertTrue(try XCTUnwrap(offered.items.first?.title).hasSuffix("메신저 열기"))
                if movesMessenger { h.readSyncWatcher.activeChannelId = "99" }
                offered.dispatchEnabledItem(at: 0)
                XCTAssertEqual(h.workspace.openedURLs.map(\.path), [], "\(mode), moved: \(movesMessenger)")
                XCTAssertEqual(h.workspace.activateCount, movesMessenger ? 0 : 1)

                if movesMessenger, h.workspace.openedURLs.isEmpty {
                    let fresh = makeMenu()
                    XCTAssertEqual(fresh.items.first?.title, "대화방 열기")
                    fresh.dispatchEnabledItem(at: 0)
                    XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"])
                    XCTAssertEqual(h.workspace.activateCount, 0)
                }
            }
        }
    }

    func testHeldExpandedBannerFooterOpenKeepsItsDestination() throws {
        for (verifiedRoom, optionAtRelease) in [("42", false), ("43", false), ("43", true)] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, useDeepLinkOnCardClick: true
            ))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            h.readSyncWatcher.routingAccountGeneration = 0
            var first = bannerNote(1, "First reply")
            first.channelId = nil
            first.roomReadAccountGeneration = 0
            var latest = bannerNote(2, "Second reply")
            latest.channelIdInferredFromTitle = true
            latest.roomReadAccountGeneration = 0
            h.coordinator.handleWatcherEvent(.notifications([first, latest]))
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
            try XCTUnwrap(panel.onToggleExpansionRequested)(panel)
            XCTAssertTrue(panel.isExpanded)
            let view = try XCTUnwrap(panel.contentView as? BannerCardView)
            func openButton() throws -> PillActionButton {
                try XCTUnwrap(view.actionButtons.compactMap { $0 as? PillActionButton }
                    .first { $0.title == "대화방 열기" })
            }

            let open = try openButton()
            view.layoutSubtreeIfNeeded()
            let point = open.convert(NSPoint(x: open.bounds.midX, y: open.bounds.midY), to: nil)
            func mouse(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: flags, timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
            }
            open.mouseDown(with: try mouse(.leftMouseDown))
            var verified = DoorayNotification(
                recId: 0, title: latest.title, subtitle: nil, body: latest.body,
                deliveredDate: latest.deliveredDate, isTest: false, channelId: verifiedRoom
            )
            verified.roomReadAccountGeneration = 0
            verified.channelSeq = 101
            h.coordinator.applyEffects(h.engine.correlateReply(verified, with: latest.id))

            XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === panel)
            XCTAssertTrue(panel.isExpanded)
            XCTAssertEqual(panel.notification.channelId, verifiedRoom)
            XCTAssertFalse(panel.notification.channelIdInferredFromTitle)
            XCTAssertTrue(try openButton() === open)
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue(open.bounds.contains(open.convert(point, from: nil)))
            open.mouseUp(with: try mouse(.leftMouseUp, flags: optionAtRelease ? .option : []))
            let wantedPaths = verifiedRoom == "42" ? ["/messenger/channel/42"] : []
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), wantedPaths, "Room: \(verifiedRoom); Option: \(optionAtRelease)")
            XCTAssertEqual(h.workspace.activateCount, optionAtRelease ? 1 : 0)
            if verifiedRoom == "43", !optionAtRelease, h.workspace.openedURLs.isEmpty {
                open.mouseDown(with: try mouse(.leftMouseDown))
                open.mouseUp(with: try mouse(.leftMouseUp))
                XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/43"])
            }
        }
    }

    func testHeldExpandedBoardBodyDoesNotSwitchFromMessengerToRoom() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, toastDuration: 0, useDeepLinkOnCardClick: true
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        h.readSyncWatcher.activeChannelId = "42"
        h.coordinator.handleWatcherEvent(.notifications((1...7).map { bannerNote($0, "Reply \($0)") }))
        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let view = try XCTUnwrap(board.cardViewsForTesting.first)
        let expand = try XCTUnwrap(view.expandButtonForTesting)
        XCTAssertTrue(expand.accessibilityPerformPress())
        XCTAssertTrue(view.isExpandedForTesting)
        board.contentView?.layoutSubtreeIfNeeded()
        let point = view.convert(NSPoint(x: 2, y: view.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: board.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        view.mouseDown(with: try mouse(.leftMouseDown))
        h.readSyncWatcher.activeChannelId = "99"
        view.mouseUp(with: try mouse(.leftMouseUp))
        XCTAssertTrue(h.workspace.openedURLs.isEmpty)
        XCTAssertEqual(h.workspace.activateCount, 0)

        view.mouseDown(with: try mouse(.leftMouseDown))
        view.mouseUp(with: try mouse(.leftMouseUp))
        XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"])
        XCTAssertEqual(h.workspace.activateCount, 0)
    }

    func testHeldBannerOpenTracksVerifiedRoomAcrossRepaint() throws {
        for changesRoom in [false, true] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, useDeepLinkOnCardClick: true
            ))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            var delivery = bannerNote(1, "Review", room: "42")
            delivery.channelIdInferredFromTitle = true
            delivery.roomReadAccountGeneration = 0
            h.readSyncWatcher.routingAccountGeneration = 0
            h.coordinator.handleWatcherEvent(.notifications([delivery]))
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
            XCTAssertEqual(panel.notification.channelId, "42")
            XCTAssertTrue(panel.notification.channelIdInferredFromTitle)
            let view = try XCTUnwrap(panel.contentView as? BannerCardView)
            view.pointerSource = { _ in nil }
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
            }

            view.mouseDown(with: try mouse(.leftMouseDown))
            let verifiedRoom = changesRoom ? "43" : "42"
            var verified = DoorayNotification(
                recId: 0, title: delivery.title, subtitle: nil, body: delivery.body,
                deliveredDate: delivery.deliveredDate, isTest: false, channelId: verifiedRoom
            )
            verified.roomReadAccountGeneration = delivery.roomReadAccountGeneration
            verified.channelSeq = 101
            h.coordinator.applyEffects(h.engine.correlateReply(verified, with: delivery.id))
            XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === panel)
            XCTAssertTrue(panel.contentView === view)
            XCTAssertEqual(panel.notification.channelId, verifiedRoom)
            XCTAssertFalse(panel.notification.channelIdInferredFromTitle)
            view.mouseUp(with: try mouse(.leftMouseUp))
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), changesRoom ? [] : ["/messenger/channel/42"])
            XCTAssertEqual(h.workspace.activateCount, 0)
            if changesRoom, h.workspace.openedURLs.isEmpty {
                view.mouseDown(with: try mouse(.leftMouseDown))
                view.mouseUp(with: try mouse(.leftMouseUp))
                XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/43"])
            }
        }
    }

    func testRetainedBoardAttachmentLinkCannotOpenAfterReplacement() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard))
        defer { h.overlay.stop() }
        let original = "https://example.invalid/original"
        let replacement = "https://example.invalid/replacement"
        var delivery = bannerNote(1, "Review")
        delivery.attachment = NotificationAttachment(title: "Review", text: nil, titleLink: original, colorHex: nil)
        h.coordinator.handleWatcherEvent(.notifications([delivery]))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let card = try XCTUnwrap(panel.cardViewsForTesting.first)
        func link(in root: NSView) -> ClickableAttachmentBox? {
            if let box = root as? ClickableAttachmentBox, box.isAccessibilityElement() { return box }
            return root.subviews.lazy.compactMap { link(in: $0) }.first
        }
        let retained = try XCTUnwrap(link(in: card))
        XCTAssertTrue(retained.accessibilityPerformPress())
        XCTAssertEqual(h.workspace.openedURLs.map(\.absoluteString), [original])
        h.workspace.openedURLs.removeAll()

        let result = h.engine.applyAttachment(
            notificationId: delivery.id, channelId: delivery.channelId,
            attachment: NotificationAttachment(title: "Review", text: nil, titleLink: replacement, colorHex: nil)
        )
        XCTAssertTrue(result.applied)
        h.coordinator.applyEffects(result.effects)
        XCTAssertTrue(panel.cardViewsForTesting.first === card)
        let current = try XCTUnwrap(link(in: card))
        XCTAssertFalse(current === retained)
        XCTAssertFalse(retained.accessibilityPerformPress())
        XCTAssertEqual(h.workspace.openedURLs.map(\.absoluteString), [])
        XCTAssertTrue(current.accessibilityPerformPress())
        XCTAssertEqual(h.workspace.openedURLs.map(\.absoluteString), [replacement])
    }

    func testExpandedBannerOpenLabelsFollowPreferenceInPlace() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, toastDuration: 0, useDeepLinkOnCardClick: true
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        h.coordinator.handleWatcherEvent(.notifications([
            bannerNote(1, "First reply"), bannerNote(2, "Second reply")
        ]))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        try XCTUnwrap(panel.onToggleExpansionRequested)(panel)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        let button = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }
            .first { $0.title.hasSuffix("열기") })
        let list = try XCTUnwrap(card.messageList)

        func assertLabels(_ title: String, line: UInt = #line) {
            XCTAssertTrue(panel.isExpanded, line: line)
            XCTAssertTrue(card.actionButtons.contains { $0 === button }, line: line)
            XCTAssertEqual(button.title, title, line: line)
            XCTAssertEqual(button.toolTip, title, line: line)
            XCTAssertEqual(button.accessibilityLabel(), title, line: line)
            XCTAssertEqual(list.toolTip, "클릭하여 \(title)", line: line)
            XCTAssertEqual(panel.contextMenuForTesting().items.first?.title, title, line: line)
            XCTAssertEqual(card.accessibilityCustomActions()?.first { $0.name.hasSuffix("열기") }?.name,
                           title, line: line)
        }

        assertLabels("대화방 열기")
        h.coordinator.toggleUseDeepLinkOnCardClick()
        assertLabels("두레이 메신저 열기")
        h.coordinator.toggleUseDeepLinkOnCardClick()
        assertLabels("대화방 열기")
        h.coordinator.toggleUseDeepLinkOnCardClick()
        XCTAssertTrue(h.workspace.openedURLs.isEmpty)
        XCTAssertEqual(h.workspace.activateCount, 0)
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertTrue(h.workspace.openedURLs.isEmpty)
        XCTAssertEqual(h.workspace.activateCount, 1)
    }

    func testBoardFooterMatchesClickDestination() throws {
        func footer(in view: NSView) -> NSTextField? {
            if let label = view as? NSTextField, label.stringValue.hasPrefix("클릭하여 "),
               !label.isHiddenOrHasHiddenAncestor {
                return label
            }
            return view.subviews.lazy.compactMap { footer(in: $0) }.first
        }

        for (room, running, activeChannel, enabled, opensRoom, optionOpensRoom) in [
            (nil as String?, true, nil as String?, true, false, false),
            ("42", true, nil, true, true, false),
            ("42", true, nil, false, false, true),
            ("42", true, "42", true, false, false),
            ("42", true, "42", false, false, false),
            ("42", false, nil, false, true, true)
        ] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, useDeepLinkOnCardClick: enabled
            ))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            h.workspace.doorayRunning = running
            h.readSyncWatcher.activeChannelId = activeChannel
            h.coordinator.handleWatcherEvent(.notifications([
                DoorayNotification(recId: 1, title: "Room 42", subtitle: nil, body: "Review starts after lunch",
                                   deliveredDate: h.clock.now(), isTest: false, channelId: room)
            ]))
            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            panel.contentView?.layoutSubtreeIfNeeded()
            let card = try XCTUnwrap(panel.cardViewsForTesting.first)
            let hint = try XCTUnwrap(footer(in: card))
            let context = "room=\(room ?? "nil"), running=\(running), active=\(activeChannel ?? "nil"), preference=\(enabled)"
            XCTAssertEqual(hint.stringValue, opensRoom ? "클릭하여 대화방 열기" : "클릭하여 메신저 열기", context)
            XCTAssertEqual(hint.toolTip?.contains("⌥클릭"), opensRoom != optionOpensRoom, context)
            XCTAssertEqual(card.contextMenuForTesting().items.first?.title,
                           opensRoom ? "대화방 열기" : "Dooray 메신저 열기", context)
            XCTAssertEqual(card.accessibilityCustomActions()?.first { $0.name.hasSuffix("열기") }?.name,
                           opensRoom ? "대화방 열기" : "Dooray 메신저 열기", context)

            if room != nil, running, activeChannel == nil, enabled {
                h.readSyncWatcher.activeChannelId = room
                h.coordinator.handleReadSyncEvent(.channelTransition(ChannelTransitionRecord(
                    fromChannelId: "99", toChannelId: "42", fromTitle: "Other room", toKnownTitles: []
                )))
                XCTAssertEqual(hint.stringValue, "클릭하여 메신저 열기")
                XCTAssertEqual(hint.toolTip?.contains("⌥클릭"), false)
                h.readSyncWatcher.activeChannelId = "99"
                h.coordinator.handleReadSyncEvent(.channelTransition(ChannelTransitionRecord(
                    fromChannelId: "42", toChannelId: "99", fromTitle: "Room 42", toKnownTitles: []
                )))
                XCTAssertEqual(hint.stringValue, "클릭하여 대화방 열기")
                XCTAssertEqual(hint.toolTip?.contains("⌥클릭"), true)
            }

            let point = hint.convert(NSPoint(x: hint.bounds.midX, y: hint.bounds.midY), to: nil)
            func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
            }
            XCTAssertTrue(h.workspace.openedURLs.isEmpty, context)
            XCTAssertEqual(h.workspace.activateCount, 0, context)
            card.mouseDown(with: try mouse(.leftMouseDown))
            card.mouseUp(with: try mouse(.leftMouseUp))
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), opensRoom ? ["/messenger/channel/42"] : [], context)
            XCTAssertEqual(h.workspace.activateCount, opensRoom ? 0 : 1, context)
        }
    }

    func testTestBannerActionsUseOnlyAnExplicitChannelID() throws {
        for channelID in [nil, "902"] as [String?] {
            for surface in ["menu", "footer", "VoiceOver"] {
                let h = makeHarness(initialSettings: SettingsSnapshot(
                    displayMode: .banner, toastDuration: 0, useDeepLinkOnCardClick: true
                ))
                defer { h.overlay.stop() }
                let title = "Weekly Updates"
                h.readSyncWatcher.titleToChannelId[title] = "901"
                for body in ["First sample", "Second sample"] {
                    h.coordinator.handleTestNotification(title: title, body: body, subtitle: nil,
                                                         channelId: channelID, attachment: nil)
                }
                let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
                try XCTUnwrap(panel.onToggleExpansionRequested)(panel)
                XCTAssertTrue(panel.isExpanded)
                let card = try XCTUnwrap(panel.contentView as? BannerCardView)
                let expected = channelID == nil ? "두레이 메신저 열기" : "대화방 열기"
                switch surface {
                case "menu":
                    let menu = panel.contextMenuForTesting()
                    XCTAssertEqual(menu.items.first?.title, expected)
                    menu.dispatchEnabledItem(at: 0)
                case "footer":
                    let open = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }
                        .first { $0.title.hasSuffix("열기") })
                    XCTAssertEqual(open.title, expected)
                    XCTAssertTrue(open.accessibilityPerformPress())
                default:
                    let open = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name.hasSuffix("열기") })
                    XCTAssertEqual(open.name, expected)
                    XCTAssertTrue(open.handler?() == true)
                }
                XCTAssertEqual(h.workspace.openedURLs.map(\.path), channelID.map { ["/messenger/channel/\($0)"] } ?? [], surface)
                XCTAssertEqual(h.workspace.activateCount, channelID == nil ? 1 : 0, surface)
            }
        }
    }

    func testDefaultTestToastDoesNotOpenARoomWithTheSameTitle() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, toastDuration: 0, useDeepLinkOnCardClick: true
        ))
        defer { h.overlay.stop() }
        h.readSyncWatcher.titleToChannelId["Dooray 테스트 알림"] = "901"
        h.coordinator.sendTestToast()

        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        try XCTUnwrap(panel.onActivateRequested)(panel, false)
        XCTAssertTrue(h.workspace.openedURLs.isEmpty)
        XCTAssertEqual(h.workspace.activateCount, 1)
    }

    func testOpeningWokenBannerDoesNotRestoreItWhenSwitchingToBoard() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner))
        defer { h.overlay.stop() }

        let note = bannerNote(1, "Review starts after lunch", room: "1001")
        h.coordinator.handleWatcherEvent(.notifications([note]))
        h.coordinator.applyEffects(h.engine.snoozeCard(cardId: note.id, duration: 60))
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 1)

        h.clock.current = h.clock.now().addingTimeInterval(61)
        h.coordinator.applyEffects(h.engine.wakeDueSnoozedCards())
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(panel.notification.id, note.id)
        let activate = try XCTUnwrap(panel.onActivateRequested)
        activate(panel, false)
        XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/1001"])
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 1)

        h.coordinator.selectDisplayMode(.dedicatedBoard)
        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(board.cardViewsForTesting.count, 0)
    }

    private func attachmentBannerFixture(messageCount: Int = 2) throws -> (Harness, BannerPanel, URL) {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, filterMode: .priorityAll, toastDuration: 0
        ))
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        let url = try XCTUnwrap(URL(string: "https://example.invalid/tasks/77"))
        let items = ["First reply", "Second reply"].suffix(messageCount).enumerated().map { index, body in
            NotificationClassifier.makeNotification(
                recId: Int64(index + 1), title: "Project", subtitle: nil, body: body,
                deliveredDate: h.clock.now().addingTimeInterval(Double(index - 2)),
                isTest: false, channelId: "77",
                attachment: index == messageCount - 1
                    ? NotificationAttachment(title: "Task #77", text: nil, titleLink: url.absoluteString, colorHex: nil)
                    : nil,
                rule: h.settings.load().mentionRule
            )
        }
        h.coordinator.handleWatcherEvent(.notifications(items))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(panel.coalescedMessageCount, messageCount)
        return (h, panel, try XCTUnwrap(panel.notification.attachment?.validLinkURL))
    }

    func testAttachmentOpenEndsVoiceOverNavigationWithoutAppResign() throws {
        for messageCount in [1, 2] {
            for openAttachment in [true, false] {
                let (h, panel, url) = try attachmentBannerFixture(messageCount: messageCount)
                defer { h.overlay.stop() }
                let target = try XCTUnwrap(h.overlay.beginBannerNavigation())
                XCTAssertTrue(target.window === panel)
                XCTAssertTrue(h.overlay.takeBannerFocusTarget(applicationActive: true) === target)
                let next = bannerNote(3, "Queued message", room: "88")
                h.coordinator.handleWatcherEvent(.notifications([next]))
                let waiting = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == next.id })
                XCTAssertFalse(waiting.isVisible)

                let card = try XCTUnwrap(panel.contentView as? BannerCardView)
                let open: () -> Bool
                if openAttachment {
                    if messageCount > 1 {
                        let expand = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name.hasSuffix("펼치기") })
                        XCTAssertTrue(expand.handler?() == true)
                        let link = try XCTUnwrap(card.actionButtons.first { $0.toolTip == "첨부 링크 열기" })
                        open = link.accessibilityPerformPress
                    } else {
                        let link = try XCTUnwrap(card.attachmentBoxes.first)
                        open = link.accessibilityPerformPress
                    }
                } else {
                    let action = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "대화방 열기" })
                    open = { action.handler?() == true }
                }
                h.workspace.openURLResult = false
                XCTAssertTrue(open())
                XCTAssertTrue(h.overlay.bannerAccessibilityFocus === target)
                XCTAssertTrue(panel.isVisible)
                XCTAssertFalse(waiting.isVisible)
                XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 0)

                h.workspace.openURLResult = true
                XCTAssertTrue(open())
                let context = "messages=\(messageCount), attachment=\(openAttachment)"
                XCTAssertEqual(h.workspace.openedURLs.map(\.path),
                               Array(repeating: openAttachment ? url.path : "/messenger/channel/77", count: 2), context)
                XCTAssertEqual(h.engine.snapshot.dailyHandledCount, messageCount, context)
                XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [next.id], context)
                XCTAssertNil(h.overlay.bannerAccessibilityFocus, context)
                XCTAssertFalse(panel.isVisible, context)
                XCTAssertTrue(waiting.isVisible, context)
            }
        }
    }

    func testBannerDeepLinkRejectionKeepsExpandedGroupAvailable() throws {
        for viaHotKey in [false, true] {
            let (h, panel, _) = try attachmentBannerFixture()
            defer { h.overlay.stop() }
            try XCTUnwrap(panel.onToggleExpansionRequested)(panel)
            XCTAssertTrue(panel.isExpanded)
            let activatePanel = try XCTUnwrap(panel.onActivateRequested)
            let hotKey = try XCTUnwrap(h.hotKeys.onAction)
            let openRoom = {
                if viaHotKey { hotKey(.openTopPriorityRoom) }
                else { activatePanel(panel, false) }
            }

            h.workspace.openURLResult = false
            openRoom()
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/77"])
            XCTAssertEqual(h.workspace.activateCount, 0)
            XCTAssertTrue(panel.isExpanded)
            XCTAssertEqual(h.overlay.activeBannerCount, 1)
            XCTAssertEqual(h.engine.visibleCount, 1)
            XCTAssertEqual(panel.groupedNotifications.map(\.recId), [1, 2])
            XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 0)

            h.workspace.openURLResult = true
            openRoom()
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), Array(repeating: "/messenger/channel/77", count: 2))
            XCTAssertEqual(h.overlay.activeBannerCount, 0)
            XCTAssertEqual(h.engine.visibleCount, 0)
            XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 2)
        }
    }

    func testRejectedMessengerOpenKeepsBannerAvailable() throws {
        for (running, viaHotKey) in [(false, false), (false, true), (true, false), (true, true)] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, filterMode: .priorityAll, toastDuration: 0
            ))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            h.workspace.doorayRunning = running
            let notification = DoorayNotification(
                recId: 1, title: "Project", subtitle: nil, body: "Review starts after lunch",
                deliveredDate: h.clock.now(), isTest: false, channelId: nil
            )
            h.coordinator.handleWatcherEvent(.notifications([notification]))
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
            let open = {
                if viaHotKey {
                    try XCTUnwrap(h.hotKeys.onAction)(.openTopPriorityRoom)
                } else {
                    try XCTUnwrap(panel.onActivateRequested)(panel, false)
                }
            }

            h.workspace.activateResult = false
            try open()
            XCTAssertEqual(h.workspace.activateCount, 1)
            XCTAssertTrue(h.workspace.openedURLs.isEmpty)
            XCTAssertEqual(h.workspace.doorayRunning, running)
            XCTAssertEqual(h.overlay.activeBannerCount, 1, "Preserve the banner if Messenger rejects the request")
            XCTAssertEqual(h.engine.visibleCount, 1, "Keep the unopened notification available")
            XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 0, "Do not count a rejected request as handled")

            guard h.overlay.activeBannerCount == 1 else { continue }
            h.workspace.activateResult = true
            try open()
            XCTAssertEqual(h.workspace.activateCount, 2)
            XCTAssertTrue(h.workspace.openedURLs.isEmpty)
            XCTAssertTrue(h.workspace.doorayRunning)
            XCTAssertEqual(h.overlay.activeBannerCount, 0)
            XCTAssertEqual(h.engine.visibleCount, 0)
            XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 1)
        }
    }

    func testBannerAttachmentLinkFailureKeepsGroupAvailable() throws {
        let (h, panel, url) = try attachmentBannerFixture()
        defer { h.overlay.stop() }
        h.workspace.openURLResult = false

        try XCTUnwrap(panel.onOpenAttachmentLinkRequested)(panel, url)

        XCTAssertEqual(h.workspace.openedURLs, [url])
        XCTAssertEqual(h.overlay.activeBannerCount, 1)
        XCTAssertEqual(h.engine.visibleCount, 1)
        XCTAssertEqual(panel.groupedNotifications.map(\.recId), [1, 2])
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 0)

        h.workspace.openURLResult = true
        try XCTUnwrap(panel.onOpenAttachmentLinkRequested)(panel, url)
        XCTAssertEqual(h.workspace.openedURLs, [url, url])
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 2)
    }

    func testBannerAttachmentLinkSuccessClosesAndHandlesGroup() throws {
        let (h, panel, url) = try attachmentBannerFixture()
        defer { h.overlay.stop() }

        try XCTUnwrap(panel.onOpenAttachmentLinkRequested)(panel, url)

        XCTAssertEqual(h.workspace.openedURLs, [url])
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertEqual(h.engine.visibleCount, 0)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 2)
    }

    private final class FixedClock: @unchecked Sendable, ClockPort {
        private let lock = NSLock()
        private var elapsed: Duration = .zero
        var elapsedTime: Duration {
            get { lock.withLock { elapsed } }
            set { lock.withLock { elapsed = newValue } }
        }
        private var date: Date
        var current: Date {
            get { lock.withLock { date } }
            set { lock.withLock { date = newValue } }
        }
        init(_ date: Date) { self.date = date }
        func now() -> Date { current }
    }

    private final class RecordingLogger: @unchecked Sendable, LoggerPort {
        private var started: [String] = []
        private var ended: [String] = []
        private var rejectNextRelayout: Bool

        init(rejectNextRelayout: Bool = false) {
            self.rejectNextRelayout = rejectNextRelayout
        }
        var measurements: [String] { lock.withLock { started } }
        var finished: [String] { lock.withLock { ended } }

        func beginMemoryMeasurement(_ operation: MemoryOperation) -> (@Sendable () -> Void)? {
            let accepted = lock.withLock {
                if operation == .boardRelayoutFollowUp && rejectNextRelayout {
                    rejectNextRelayout = false
                    return false
                }
                started.append(operation.rawValue)
                return true
            }
            guard accepted else { return nil }
            return { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.ended.append(operation.rawValue) }
            }
        }

        private let lock = NSLock()
        private var entries: [String] = []

        var messages: [String] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }

        func log(_ event: LogEvent) {
            lock.lock()
            defer { lock.unlock() }
            entries.append(event.message)
        }
    }

    private struct FixedCalendar: CalendarPort {
        let calendar: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
            return cal
        }()
    }

    private final class InlineScheduler: @unchecked Sendable, SchedulerPort {
        private final class Token: @unchecked Sendable, SchedulerToken {
            func cancel() {}
        }

        func scheduleOnce(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            _ = (delay, action)
            return Token()
        }

        func scheduleRepeating(interval: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            _ = (interval, action)
            return Token()
        }
    }

    private final class CapturedSnoozeScheduler: @unchecked Sendable, SchedulerPort {
        final class Wake: @unchecked Sendable, SchedulerToken {
            let delay: TimeInterval
            private var action: (@Sendable () -> Void)?

            init(delay: TimeInterval, action: @escaping @Sendable () -> Void) {
                self.delay = delay
                self.action = action
            }

            func cancel() { action = nil }

            func fire() {
                let action = self.action
                cancel()
                action?()
            }
        }

        private(set) var wakes: [Wake] = []

        func scheduleOnce(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            let wake = Wake(delay: delay, action: action)
            wakes.append(wake)
            return wake
        }

        func scheduleRepeating(interval: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            InlineScheduler().scheduleRepeating(interval: interval, action: action)
        }
    }

    private final class MemorySettings: @unchecked Sendable, SettingsStorePort {
        var current: SettingsSnapshot
        init(_ initial: SettingsSnapshot) { self.current = initial }
        func load() -> SettingsSnapshot { current }
        func save(_ snapshot: SettingsSnapshot) { current = snapshot }
        @discardableResult
        func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
            mutate(&current)
            return current
        }
    }

    private final class FakeNotificationWatcher: @unchecked Sendable, NotificationWatcherPort {
        var currentStatus: WatcherStatus = .watching(appId: 59, lastRecId: 1)
        var latestNotification: DoorayNotification?
        var recentNotifications: [DoorayNotification] = []
        var onEvent: (@Sendable (NotificationFeedEvent) -> Void)?
        var isDisplaySleeping = false
        var isLowPowerMode = false
        func start() {}
        func stop() {}
        func setDisplaySleeping(_ sleeping: Bool) { isDisplaySleeping = sleeping }
        func setLowPowerMode(_ enabled: Bool) { isLowPowerMode = enabled }
    }

    private final class FakeReadSyncWatcher: @unchecked Sendable, ReadSyncWatcherPort {
        var activeChannelId: String?
        var onEvent: (@Sendable (ReadSyncEvent) -> Void)?
        var titleToChannelId: [String: String] = [:]
        var recordedSimulatedReads: [String?] = []
        var ownsTitleMappingCache = false
        var ambiguousTitles: Set<String> = []
        var routingAccountGeneration: UInt64?
        var simulatedReadObservation: SimulatedChannelRead?
        var readCutoffs: [String: Date] = [:]
        func start() {}
        func stop() {}
        func setDisplaySleeping(_ sleeping: Bool) { _ = sleeping }
        func setLowPowerMode(_ enabled: Bool) { _ = enabled }
        func lookupChannelId(forTitle title: String) -> String? { titleToChannelId[title] }
        func isTitleMappingAmbiguous(_ title: String) -> Bool { ambiguousTitles.contains(title) }
        func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
            accountGeneration == routingAccountGeneration
        }
        func isAlreadyRead(channelId: String?, title: String, deliveredDate: Date, tenantHost: String?, accountGeneration: UInt64?) -> Bool {
            guard let cutoff = channelId.flatMap({ readCutoffs[$0] }) else { return false }
            return deliveredDate <= cutoff
        }
        func recordSimulatedRead(channelId: String?) -> SimulatedChannelRead? {
            recordedSimulatedReads.append(channelId)
            return channelId == nil ? nil : simulatedReadObservation
        }
        var readClockGeneration: UInt64 = 0
        func captureReadClockGeneration() -> UInt64 { readClockGeneration }
    }

    private final class FakeFocusWatcher: @unchecked Sendable, FocusModeWatcherPort {
        private var deactivationCount: UInt64 = 0
        private var isFocusActive = false {
            didSet {
                if oldValue && !isFocusActive { deactivationCount &+= 1 }
            }
        }
        var focusObservation: FocusModeObservation {
            FocusModeObservation(isActive: isFocusActive, deactivationCount: deactivationCount)
        }
        var onFocusStateChanged: (@Sendable (Bool) -> Void)?
        var checkNowCount = 0
        var focusAtStartup = false
        var focusOnNextCheck: Bool?
        func start() { isFocusActive = focusAtStartup }
        func stop() {}
        func checkNow() { checkNowCount += 1 }
        func refreshFocusState() -> Bool {
            checkNow()
            if let focusOnNextCheck {
                isFocusActive = focusOnNextCheck
                self.focusOnNextCheck = nil
            }
            return isFocusActive
        }

        func publishFocusState(_ active: Bool, notify: Bool = true) {
            isFocusActive = active
            if notify { deliverFocusCallback() }
        }

        func deliverFocusCallback() {
            onFocusStateChanged?(isFocusActive)
        }
    }

    private final class FakeAttachmentEnricher: @unchecked Sendable, AttachmentEnricherPort {
        var nextResult: NotificationAttachment?
        var deferEnrichment = false
        private var pendingEnrichment: [UUID: @Sendable (UUID, NotificationAttachment?) -> Void] = [:]
        var enrichCalls: [(UUID, String)] = []
        var purgeCalls: [Bool] = []

        func shouldEnrich(_ notification: DoorayNotification) -> Bool {
            NotificationClassifier.shouldEnrich(notification)
        }

        func enrich(
            notification: DoorayNotification,
            channelId: String,
            completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
        ) {
            enrichCalls.append((notification.id, channelId))
            if deferEnrichment {
                pendingEnrichment[notification.id] = completion
            } else {
                completion(notification.id, nextResult)
            }
        }

        func complete(_ id: UUID, with attachment: NotificationAttachment?) throws {
            try XCTUnwrap(pendingEnrichment.removeValue(forKey: id))(id, attachment)
        }

        func probeLatestAttachment(channelId: String) -> (summary: String, attachment: NotificationAttachment)? {
            _ = channelId
            return nil
        }

        func purgeCachesOnMemoryPressure(critical: Bool) {
            purgeCalls.append(critical)
        }
    }

    private final class FakeThreadReplyWatcher: @unchecked Sendable, ThreadReplyWatcherPort {
        var recentNotifications: [DoorayNotification] = []
        var onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
        var onThreadRead: (@Sendable (String, Int64, Set<String>, Date, String?, UInt64?) -> Void)?
        var onThreadReadThrough: (@Sendable (String, Int64, String?, UInt64?) -> Void)?
        var onThreadsConfirmed: (@Sendable ([ThreadIdentity], String?, UInt64?) -> Void)?
        var onDeliveryMatched: (@Sendable (DoorayNotification, UUID) -> Void)?
        var transitions: [ChannelTransitionRecord] = []
        var unreadIncreaseCalls = 0
        var overviewUnreadDecreaseCalls = 0
        var deliveredOSNotifications: [DoorayNotification] = []
        var readChannelIds: [String] = []
        var channelReadTimes: [Date] = []
        var channelReadAccounts: [(host: String?, generation: UInt64?, clockGeneration: UInt64?)] = []
        var allReadCutoffs: [Date] = []
        var sleepingStates: [Bool] = []
        var lowPowerStates: [Bool] = []
        var purgeCalls: [Bool] = []

        func start() {}
        func stop() {}
        func setDisplaySleeping(_ sleeping: Bool) { sleepingStates.append(sleeping) }
        func setLowPowerMode(_ enabled: Bool) { lowPowerStates.append(enabled) }
        func seedRecentTransitions(_ transitions: [ChannelTransitionRecord], activeChannelId: String?) {
            _ = (transitions, activeChannelId)
        }
        func recordChannelTransition(_ transition: ChannelTransitionRecord, activeChannelId: String?) {
            _ = activeChannelId
            transitions.append(transition)
        }
        func recordUnreadCountIncreased(activeChannelId: String?) {
            _ = activeChannelId
            unreadIncreaseCalls += 1
        }
        func recordThreadsOverviewUnreadDecreased() {
            overviewUnreadDecreaseCalls += 1
        }
        func recordOSNotificationDelivered(_ notification: DoorayNotification) {
            deliveredOSNotifications.append(notification)
        }
        func recordChannelRead(channelId: String, at observedAt: Date, tenantHost: String?, accountGeneration: UInt64?,
                               originatingClockGeneration: UInt64?) {
            readChannelIds.append(channelId)
            channelReadTimes.append(observedAt)
            channelReadAccounts.append((tenantHost, accountGeneration, originatingClockGeneration))
        }
        func recordAllRead(before cutoff: Date, tenantHost: String?, accountGeneration: UInt64?, originatingClockGeneration: UInt64?) {
            allReadCutoffs.append(cutoff)
        }
        func purgeCachesOnMemoryPressure(critical: Bool) {
            purgeCalls.append(critical)
            if critical { recentNotifications = Array(recentNotifications.prefix(5)) }
        }
    }

    private final class FakeMessageSummarizer: @unchecked Sendable, MessageSummarizerPort {
        var isAvailable: Bool = true
        var isThrottled: Bool = false
        var prewarmCalls = 0
        var nextSummary: String? = "배포 PR 리뷰 및 승인 요청"
        var calls: [(cardId: UUID, fingerprint: String)] = []
        var deferred = false
        var cards: [ChannelCard] = []
        var cancelled: [UUID] = []
        var replies: [@Sendable (CardSummaryOutcome) -> Void] = []

        func cancelSummary(forCardId cardId: UUID) { cancelled.append(cardId) }

        func summarizeWithOutcome(card: ChannelCard, fingerprint: String,
                                  completion: @escaping @Sendable (UUID, String, CardSummaryOutcome) -> Void) {
            cards.append(card)
            if deferred {
                calls.append((card.id, fingerprint))
                replies.append { completion(card.id, fingerprint, $0) }
            } else {
                summarize(card: card, fingerprint: fingerprint) { id, fp, text in
                    completion(id, fp, text.map { .success(CardSummaryResult(text: $0)) } ?? .failed)
                }
            }
        }
        var purgeCalls: [Bool] = []

        func prewarm() {
            prewarmCalls += 1
        }

        func summarize(
            card: ChannelCard,
            fingerprint: String,
            completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ summary: String?) -> Void
        ) {
            calls.append((card.id, fingerprint))
            completion(card.id, fingerprint, nextSummary)
        }

        func purgeCachesOnMemoryPressure(critical: Bool) {
            purgeCalls.append(critical)
        }
    }

    private final class FakeLoginItemManager: @unchecked Sendable, LoginItemPort {
        var status: LoginItemStatus = .notRegistered
        var locationState: LoginItemLocationState = .eligible
        var legacyLaunchAgentPath: String?
        var registerNextStatus: LoginItemStatus = .enabled
        var registerError: Error?
        var registerCount = 0
        var unregisterCount = 0
        var openSettingsCount = 0

        func register() throws {
            registerCount += 1
            if let registerError { throw registerError }
            status = registerNextStatus
        }

        func unregister() throws {
            unregisterCount += 1
            status = .notRegistered
        }

        func openSystemSettingsLoginItems() {
            openSettingsCount += 1
        }
    }

    private final class FakeAppUpdater: @unchecked Sendable, AppUpdaterPort {
        var currentVersion: String = "1.11.0"
        let inPlaceInstallRefusal: AppUpdateError? = nil
        var checkResult: Result<AppReleaseInfo?, AppUpdateError> = .success(nil)
        var installResult: Result<AppUpdateInstallResult, AppUpdateError> = .success(
            AppUpdateInstallResult(installedVersion: "1.12.0", bundlePath: "/Applications/DoorayBoard.app", bundleFileIdentity: "1:2:3", executableEvidence: "fixture-executable")
        )
        var checkCalls = 0
        var installCalls = 0
        var deferCheck = false
        var deferInstall = false
        private var pendingChecks: [@Sendable (Result<AppReleaseInfo?, AppUpdateError>) -> Void] = []
        private var pendingInstalls: [@Sendable (Result<AppUpdateInstallResult, AppUpdateError>) -> Void] = []

        func checkLatestRelease(
            completion: @escaping @Sendable (Result<AppReleaseInfo?, AppUpdateError>) -> Void
        ) {
            checkCalls += 1
            if deferCheck {
                pendingChecks.append(completion)
            } else {
                completion(checkResult)
            }
        }

        func installUpdate(
            release: AppReleaseInfo,
            completion: @escaping @Sendable (Result<AppUpdateInstallResult, AppUpdateError>) -> Void
        ) {
            installCalls += 1
            if deferInstall {
                pendingInstalls.append(completion)
            } else {
                completion(installResult)
            }
        }

        func finishCheck() { pendingChecks.removeFirst()(checkResult) }
        func finishInstall() { pendingInstalls.removeFirst()(installResult) }
    }

    private final class FakeHotKeyManager: @unchecked Sendable, HotKeyPort {
        var onAction: (@Sendable (HotKeyAction) -> Void)?
        var registerCount = 0
        var unregisterCount = 0
        func registerAll() { registerCount += 1 }
        func unregisterAll() { unregisterCount += 1 }
    }

    private final class FakeWorkspace: @unchecked Sendable, WorkspacePort {
        var doorayRunning = true
        var activateResult = true
        var openedURLs: [URL] = []
        var openURLResult = true
        var activateCount = 0
        var soundCount = 0
        var motionInput = AccessibilityMotionInput()

        func isDoorayMessengerRunning() -> Bool { doorayRunning }
        func activateDoorayMessenger() -> Bool {
            activateCount += 1
            if activateResult { doorayRunning = true }
            return activateResult
        }
        func openURL(_ url: URL) -> Bool {
            openedURLs.append(url)
            return openURLResult
        }
        func accessibilityMotionInput() -> AccessibilityMotionInput { motionInput }
        func playHighPrioritySound() { soundCount += 1 }
    }

    private struct FakeDeepLinkResolver: DeepLinkResolverPort {
        var apiHost: String? { "example.dooray.com" }
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
            guard let channelId else { return nil }
            let member = memberId ?? "1"
            return URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/\(channelId)?memberId=\(member)")
        }
    }

    private final class FakeRoomFeed: RoomFeedPort {
        var onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
        var onMessageChange: (@Sendable (MessageChange, String?, UInt64?) -> Void)?
        var onResolved: (@Sendable (DoorayNotification, UUID) -> Void)?
        private(set) var asked: [UUID] = []
        func resolve(_ delivery: DoorayNotification) { asked.append(delivery.id) }
    }

    private final class FakePairing: DeliveryPairingPort, @unchecked Sendable {
        var known: [String: Int64] = [:]
        func identify(_ delivery: DoorayNotification) -> DoorayNotification {
            guard let seq = known[delivery.cleanBody] else { return delivery }
            var delivery = delivery
            delivery.channelId = "401"
            delivery.channelSeq = seq
            return delivery
        }
    }

    private final class SyntheticRoomDirectory: RoomDirectoryFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var rooms: [DoorayRoomSummary] = []

        func replace(with rooms: [DoorayRoomSummary]) {
            lock.withLock { self.rooms = rooms }
        }

        func fetchRooms(
            channelId: String?, expectedHost: String?, expectedAccountGeneration: UInt64?,
            completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
        ) {
            XCTAssertNil(channelId)
            XCTAssertEqual(expectedHost, "example.dooray.com")
            XCTAssertEqual(expectedAccountGeneration, 7)
            completion(lock.withLock { rooms })
        }

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, roomScope: RoomRequestScope,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            XCTFail("The directory need not fetch logs without a new read position")
            completion(nil)
        }

        func resolveMemberNames(memberIds: Set<String>, roomScope: RoomRequestScope,
                                completion: @escaping @Sendable ([String: String]) -> Void) {
            XCTFail("A titled room needs no member lookup")
            completion([:])
        }
    }

    private struct Harness {
        let clock: FixedClock
        let calendar: FixedCalendar
        let settings: MemorySettings
        let watcher: FakeNotificationWatcher
        let readSyncWatcher: FakeReadSyncWatcher
        let focusWatcher: FakeFocusWatcher
        let enricher: FakeAttachmentEnricher
        let threadReplyWatcher: FakeThreadReplyWatcher
        let summarizer: FakeMessageSummarizer
        let loginItem: FakeLoginItemManager
        let updater: FakeAppUpdater
        let hotKeys: FakeHotKeyManager
        let workspace: FakeWorkspace
        let engine: BoardEngine
        let overlay: OverlayCoordinator
        let coordinator: AppSessionCoordinator
    }

    private func makeHarness(
        now: Date = Date(timeIntervalSince1970: 1_796_173_200),
        initialSettings: SettingsSnapshot? = nil,
        primaryVisibleFrame: DisplayRect? = nil,
        extraDisplays: [DisplayDescriptor] = [],
        displaysProvider: (() -> [DisplayDescriptor])? = nil,
        bannerUptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        logger: (any LoggerPort)? = nil,
        bannerCalendar: Calendar? = nil,
        canResolveDeepLink: Bool = true,
        makeFocusWatcher: ((FixedClock) -> any FocusModeWatcherPort)? = nil,
        roomFeed: (any RoomFeedPort)? = nil,
        deliveryPairing: (any DeliveryPairingPort)? = nil,
        makeReadSyncWatcher: ((FixedClock, MemorySettings) -> any ReadSyncWatcherPort)? = nil,
        scheduler: any SchedulerPort = InlineScheduler()
    ) -> Harness {
        let clock = FixedClock(now)
        let cal = FixedCalendar()
        let screenRect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(
            displayId: 1,
            name: "Offscreen Display",
            frame: primaryVisibleFrame ?? screenRect,
            visibleFrame: primaryVisibleFrame ?? screenRect,
            isPrimary: true
        )
        let defaultSettings = initialSettings ?? SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .priorityAll,
            mentionKeywords: ["@김개발"],
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            toastDuration: 6.0
        )
        let settings = MemorySettings(defaultSettings)
        let watcher = FakeNotificationWatcher()
        let readSync = FakeReadSyncWatcher()
        let readSyncWatcher = makeReadSyncWatcher?(clock, settings) ?? readSync
        let focus = FakeFocusWatcher()
        let enricher = FakeAttachmentEnricher()
        let threadReplyWatcher = FakeThreadReplyWatcher()
        let summarizer = FakeMessageSummarizer()
        let loginItem = FakeLoginItemManager()
        let updater = FakeAppUpdater()
        let hotKeys = FakeHotKeyManager()
        let workspace = FakeWorkspace()
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: settings,
            scheduler: scheduler,
            deepLinkResolver: canResolveDeepLink ? FakeDeepLinkResolver() : nil,
            workspace: workspace,
            readSyncWatcher: readSyncWatcher,
            elapsedTime: { clock.elapsedTime }
        )
        let overlay = OverlayCoordinator(
            displaysProvider: { displaysProvider?() ?? [display] + extraDisplays },
            settingsProvider: { settings.load() },
            motionInputProvider: { workspace.accessibilityMotionInput() },
            mentionMatcher: MentionHighlighter(),
            snoozeOptionsProvider: { ContextualSnoozeHelper.options(now: clock.now(), calendar: cal.calendar) },
            nowProvider: { clock.now() },
            bannerUptimeProvider: bannerUptimeProvider,
            calendar: bannerCalendar ?? cal.calendar,
            onPlayHighPrioritySound: {
                workspace.playHighPrioritySound()
            }
        )
        let coordinator = AppSessionCoordinator(
            settingsStore: settings,
            clock: clock,
            calendar: cal,
            logger: logger,
            workspace: workspace,
            watcher: watcher,
            doorayLogWatcher: readSyncWatcher,
            focusWatcher: makeFocusWatcher?(clock) ?? focus,
            attachmentEnricher: enricher,
            threadReplyWatcher: threadReplyWatcher,
            roomFeed: roomFeed,
            deliveryPairing: deliveryPairing,
            summarizer: summarizer,
            loginItemManager: loginItem,
            updater: updater,
            hotKeyManager: hotKeys,
            engine: engine,
            overlayCoordinator: overlay
        )
        coordinator.wire()
        return Harness(
            clock: clock,
            calendar: cal,
            settings: settings,
            watcher: watcher,
            readSyncWatcher: readSync,
            focusWatcher: focus,
            enricher: enricher,
            threadReplyWatcher: threadReplyWatcher,
            summarizer: summarizer,
            loginItem: loginItem,
            updater: updater,
            hotKeys: hotKeys,
            workspace: workspace,
            engine: engine,
            overlay: overlay,
            coordinator: coordinator
        )
    }

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testHotKeyOpensPhysicallyTopmostOrdinaryCoalescedBanner() throws {
        for position in BannerPosition.allCases {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, bannerPosition: position
            ))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            for note in [bannerNote(1, "First", room: "101"),
                         bannerNote(2, "Second", room: "102"),
                         bannerNote(3, "Third", room: "101")] {
                h.coordinator.handleWatcherEvent(.notifications([note]))
            }
            let shown = h.overlay.activeBannerPanelsForTesting.filter(\.isVisible)
            XCTAssertEqual(shown.map(\.notification.recId), [3, 2], "\(position)")
            let top = try XCTUnwrap(shown.max { $0.frame.maxY < $1.frame.maxY })
            XCTAssertEqual(top.notification.channelId, position == .bottomRight ? "101" : "102", "\(position)")
            let expectedRoom = try XCTUnwrap(top.notification.channelId)
            try XCTUnwrap(h.hotKeys.onAction)(.openTopPriorityRoom)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/\(expectedRoom)"], "\(position)")
        }
    }

    func testWeakerBannerDoesNotReplaceFullPriorityStack() {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }
        func note(_ id: Int64, priority: PriorityTier, room: Int64? = nil) -> DoorayNotification {
            DoorayNotification(recId: id, title: "Room \(room ?? id)", subtitle: nil, body: "Message \(id)",
                               priority: priority, deliveredDate: h.clock.now(), isTest: false,
                               channelId: String(room ?? id))
        }
        let mentions = (1...4).map { note(Int64($0), priority: .mention) }
        h.coordinator.handleWatcherEvent(.notifications(mentions))
        h.coordinator.handleWatcherEvent(.notifications([note(5, priority: .bot)]))
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.recId), [1, 2, 3, 4])

        h.coordinator.handleWatcherEvent(.notifications([note(6, priority: .group, room: 2),
                                                          note(7, priority: .mention)]))
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.recId), [6, 3, 4, 7])
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.first?.notification.priority, .mention)
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.first?.coalescedMessageCount, 2)

        h.coordinator.handleReadSyncEvent(.channelRead(channelId: "3", knownTitles: [], observedAt: h.clock.now()))
        h.coordinator.handleWatcherEvent(.notifications([note(8, priority: .bot, room: 5)]))
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.recId), [6, 4, 7, 8])
    }

    func testVoiceOverPreservesSelectedBannerAtCapacityInEveryCorner() throws {
        for position in BannerPosition.allCases {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, bannerPosition: position
            ))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            XCTAssertNil(h.overlay.beginBannerNavigation())
            func show(_ index: Int) {
                h.coordinator.handleWatcherEvent(.notifications([
                    DoorayNotification(recId: Int64(index), title: "Room \(index)", subtitle: nil,
                                       body: "Message \(index)", priority: index == 2 ? .bot : .mention,
                                       deliveredDate: h.clock.now(), isTest: false, channelId: String(index))
                ]))
            }
            show(1)
            show(2)
            let target = try XCTUnwrap(h.overlay.beginBannerNavigation())
            let window = try XCTUnwrap(target.window)
            let initialFrame = window.frame
            for index in 3...6 {
                show(index)
                XCTAssertEqual(window.frame, initialFrame)
                XCTAssertTrue(target.isEnabled)
                XCTAssertFalse(try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.last).isVisible)
            }
            XCTAssertTrue(target.accessibilityPerformPress())
            XCTAssertFalse(target.accessibilityPerformPress())
            XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.recId), [3, 4, 5, 6])
            XCTAssertEqual(h.engine.visibleCount, 4)
            XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 0)
        }
    }

    func testVoiceOverRelayoutDoesNotQueueAnEmptyRetiredSiblingForRestoration() throws {
        enum Retirement: CaseIterable { case none, sibling, owner }
        for retirement in Retirement.allCases {
            func display(height: Double) -> DisplayDescriptor {
                let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: height)
                return DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: frame,
                                         visibleFrame: frame, isPrimary: true)
            }
            var currentDisplay = display(height: 800)
            let h = makeHarness(
                initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0),
                displaysProvider: { [currentDisplay] }
            )
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

            let siblingNote = bannerNote(1, "First room update", room: "101")
            let ownerNote = bannerNote(2, "Second room update", room: "102")
            h.coordinator.handleWatcherEvent(.notifications([siblingNote, ownerNote]))
            let sibling = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
            let owner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.last)
            XCTAssertEqual(sibling.notification.id, siblingNote.id)
            XCTAssertEqual(owner.notification.id, ownerNote.id)
            let button = try XCTUnwrap(h.overlay.beginBannerNavigation())
            XCTAssertTrue(h.overlay.takeBannerFocusTarget(applicationActive: true) === button)
            XCTAssertTrue(h.overlay.bannerAccessibilityFocus === button)
            XCTAssertTrue(button.window === owner)

            if retirement != .none {
                let note = retirement == .owner ? ownerNote : siblingNote
                h.clock.current = ownerNote.deliveredDate
                h.coordinator.handleReadSyncEvent(.channelRead(
                    channelId: try XCTUnwrap(note.channelId), knownTitles: [], observedAt: h.clock.now()
                ))
                XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id),
                               [retirement == .owner ? siblingNote.id : ownerNote.id])
                XCTAssertTrue(h.overlay.bannerAccessibilityFocus === button)
                let retired = retirement == .owner ? owner : sibling
                XCTAssertTrue(retired.groupedNotifications.isEmpty)
                XCTAssertTrue(retired.isVisible)
                XCTAssertEqual(retired.navigationButton?.toolTip, "알림이 사라졌습니다 · 탐색 끝내기")
            }

            currentDisplay = display(height: 60)
            h.overlay.relayoutIfNeeded()
            XCTAssertTrue(owner.isVisible)
            XCTAssertTrue(h.overlay.bannerAccessibilityFocus === button)
            XCTAssertFalse(sibling.isVisible)
            if retirement == .sibling, sibling.navigating {
                // Do not grow into the unsafe empty-group restore path if pruning failed.
                XCTFail("The retired sibling must no longer participate in navigation")
                continue
            }

            currentDisplay = display(height: 800)
            h.overlay.relayoutIfNeeded()
            XCTAssertTrue(h.overlay.bannerAccessibilityFocus === button)
            XCTAssertEqual(sibling.isVisible, retirement != .sibling)
            if retirement == .owner {
                XCTAssertTrue(owner.isVisible)
                XCTAssertEqual(owner.navigationButton?.toolTip, "알림이 사라졌습니다 · 탐색 끝내기")
            }
        }
    }

    func testVoiceOverOverflowPresentsTheLatestFourEqualPriorityRooms() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

        func deliver(_ number: Int) {
            h.coordinator.handleWatcherEvent(.notifications([
                DoorayNotification(recId: Int64(number), title: "Room \(number)", subtitle: nil,
                                   body: "Message \(number)", priority: .group,
                                   deliveredDate: h.clock.now().addingTimeInterval(Double(number) - 6),
                                   isTest: false, channelId: "room-\(number)")
            ]))
        }

        for number in 1...4 { deliver(number) }
        func shown() -> [Int64] {
            h.overlay.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.recId)
        }
        XCTAssertEqual(shown(), [1, 2, 3, 4])
        _ = try XCTUnwrap(h.overlay.beginBannerNavigation())
        deliver(5)
        deliver(6)
        XCTAssertFalse(shown().contains(5))
        XCTAssertFalse(shown().contains(6))

        h.overlay.endBannerNavigation()
        XCTAssertEqual(shown(), [3, 4, 5, 6])
        let markedVisible = h.coordinator.recentNotificationMenuItems()
            .filter(\.isCurrentlyVisible).map(\.title).sorted()
        XCTAssertEqual(markedVisible, ["Room 3", "Room 4", "Room 5", "Room 6"])
    }
    func testRecentRowRecoversBannerWhenSelectedDisplayReconnects() throws {
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let primary = DisplayDescriptor(displayId: 1, name: "Primary", frame: frame, visibleFrame: frame, isPrimary: true)
        let target = DisplayDescriptor(displayId: 2, name: "External", frame: frame, visibleFrame: frame, isPrimary: false)
        var displays = [primary, target]
        let h = makeHarness(
            initialSettings: SettingsSnapshot(displayMode: .banner, targetDisplayName: target.name,
                                              targetDisplayId: target.displayId, toastDuration: 0),
            displaysProvider: { displays }
        )
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

        let note = DoorayNotification(recId: 1, title: "Display Test Room", subtitle: nil, body: "Example",
                                      priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "display-test")
        h.coordinator.handleWatcherEvent(.notifications([note]))
        let initialBanner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertTrue(initialBanner.isVisible)
        displays = [primary]
        h.overlay.relayoutIfNeeded()
        XCTAssertFalse(initialBanner.isVisible)
        XCTAssertEqual(h.coordinator.recentNotificationMenuItems().first?.isCurrentlyVisible, false)
        displays = [primary, target]
        h.overlay.relayoutIfNeeded()

        let wasShown = h.overlay.activeBannerPanelsForTesting.contains { $0.isVisible && $0.notification.id == note.id }
        let quick = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { quick.dismiss() }
        let state = h.coordinator.buildQuickControlState(displays: displays)
        XCTAssertEqual(state.recentItems.map(\.id), [note.id])
        XCTAssertEqual(state.recentItems.first?.isCurrentlyVisible, wasShown)
        quick.show(anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state,
                   visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800))
        quick.simulateRecentDrawerToggleForTesting()
        quick.simulateRecentRowTapForTesting(index: 0)
        let opens = h.workspace.openedURLs.count + h.workspace.activateCount
        XCTAssertEqual(opens, wasShown ? 1 : 0)
        if !wasShown {
            XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.id), [note.id])
        }
    }
    func testGroupedBannerMuteAppliesToBothTitlesOfRenamedRoom() throws {
        for temporarily in [false, true] {
            for renamed in [false, true] {
                let h = makeHarness(initialSettings: SettingsSnapshot(
                    displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: false
                ))
                defer { h.overlay.stop() }
                let oldTitle = "질문방"
                let currentTitle = renamed ? "질문방 새이름" : oldTitle
                let first = DoorayNotification(
                    recId: 911, title: oldTitle, subtitle: nil, body: "첫 번째 질문",
                    deliveredDate: h.clock.now().addingTimeInterval(-2), isTest: false, channelId: "2201"
                )
                let second = DoorayNotification(
                    recId: 912, title: currentTitle, subtitle: nil, body: "두 번째 질문",
                    deliveredDate: h.clock.now().addingTimeInterval(-1), isTest: false, channelId: "2201"
                )
                let unrelated = bannerNote(913, "다른 대화", room: "2202")
                h.coordinator.handleWatcherEvent(.notifications([first, second, unrelated]))
                let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == second.id })
                XCTAssertEqual(panel.groupedNotifications.map(\.recId), [911, 912])
                let menu = panel.contextMenuForTesting()
                if temporarily {
                    let submenu = try XCTUnwrap(menu.items.first { $0.title == "이 대화방 일시 알림 끄기" }?.submenu)
                    let index = try XCTUnwrap(submenu.items.firstIndex { $0.title == "1시간 동안 알림 끄기" })
                    submenu.dispatchEnabledItem(at: index)
                    XCTAssertNotNil(h.settings.load().mutedUntilByTitle[currentTitle])
                } else {
                    let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "이 대화방 숨기기" })
                    menu.dispatchEnabledItem(at: index)
                    XCTAssertTrue(h.settings.load().hiddenChannelTitles.contains(currentTitle))
                }
                let visible = h.overlay.activeBannerPanelsForTesting
                    .flatMap(\.groupedNotifications).map(\.recId).sorted()
                XCTAssertEqual(visible, [913], "renamed=\(renamed), temporary=\(temporarily)")
            }
        }
    }

    func testRoomMenuMuteKeepsVerifiedSameTitleSibling() throws {
        for mode in [DisplayMode.banner, .dedicatedBoard] {
            for temporarily in [false, true] {
                for duplicateTitle in [false, true] {
                    let h = makeHarness(initialSettings: SettingsSnapshot(
                        displayMode: mode, toastDuration: 0, enableOnDeviceSummary: false
                    ))
                    defer { h.overlay.stop() }
                    h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
                    func note(_ index: Int, _ title: String, _ channel: String) -> DoorayNotification {
                        DoorayNotification(
                            recId: Int64(index), title: title, subtitle: nil, body: "Message \(index)",
                            deliveredDate: h.clock.now().addingTimeInterval(Double(index - 10)),
                            isTest: false, channelId: channel
                        )
                    }
                    let notes = [note(1, "Room", "2201"), note(2, "Room", "2201"),
                                 note(3, duplicateTitle ? "Room" : "Other", "2202")]
                    h.coordinator.handleWatcherEvent(.notifications(notes))
                    let board = h.overlay.boardPanelForTesting
                    func visible() -> [Int64] {
                        if mode == .dedicatedBoard {
                            return h.engine.snapshot.cards.flatMap(\.messages).map(\.recId).sorted()
                        }
                        return h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications).map(\.recId).sorted()
                    }
                    XCTAssertEqual(visible(), [1, 2, 3])
                    let menu: NSMenu
                    if mode == .dedicatedBoard {
                        let index = try XCTUnwrap(h.engine.snapshot.cards.firstIndex { $0.channelId == "2201" })
                        menu = try XCTUnwrap(board?.cardViewsForTesting[index]).contextMenuForTesting()
                    } else {
                        let target = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.channelId == "2201" })
                        menu = target.contextMenuForTesting()
                    }
                    let subject = duplicateTitle ? "이 대화방만" : "이 대화방"
                    if temporarily {
                        let item = try XCTUnwrap(menu.items.first { $0.title == "\(subject) 일시 알림 끄기" })
                        let submenu = try XCTUnwrap(item.submenu)
                        let index = try XCTUnwrap(submenu.items.firstIndex { $0.title == "1시간 동안 알림 끄기" })
                        submenu.dispatchEnabledItem(at: index)
                    } else {
                        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "\(subject) 숨기기" })
                        menu.dispatchEnabledItem(at: index)
                    }
                    let context = "mode=\(mode), duplicateTitle=\(duplicateTitle), temporary=\(temporarily)"
                    XCTAssertEqual(visible(), [3], context)
                    h.coordinator.handleWatcherEvent(.notifications([
                        note(4, duplicateTitle ? "Renamed" : "Room", "2201"),
                        note(5, duplicateTitle ? "Room" : "Other", "2202")
                    ]))
                    XCTAssertEqual(visible(), [3, 5], context)
                    if mode == .dedicatedBoard {
                        board?.triggerUndoToastTapForTesting()
                        XCTAssertEqual(visible(), [1, 2, 3, 5], context)
                    }
                }
            }
        }
    }

    func testUnverifiedOriginOmitsContextualRoomMute() throws {
        for surface in [RoomMuteSurface.banner, .board, .botTicker, .boardVoiceOver] {
            let mode: DisplayMode = surface == .banner ? .banner : .dedicatedBoard
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: mode, filterMode: .priorityAll, toastDuration: 0, enableOnDeviceSummary: false
            ))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            let title = "Shared Room"
            h.readSyncWatcher.ownsTitleMappingCache = true
            h.readSyncWatcher.routingAccountGeneration = 2
            h.readSyncWatcher.ambiguousTitles = [title]

            func note(_ record: Int64, _ title: String, room: String? = nil, priority: PriorityTier = .group) -> DoorayNotification {
                var item = DoorayNotification(
                    recId: record, title: title, subtitle: nil, body: "Message \(record)", priority: priority,
                    deliveredDate: h.clock.now().addingTimeInterval(Double(record) - 10),
                    isTest: false, channelId: room
                )
                if room != nil {
                    item.tenantHost = "example.dooray.com"
                    item.roomReadAccountGeneration = 2
                    item.tenantDiscriminator = String(repeating: "a", count: 64)
                }
                return item
            }

            func visible() -> Set<UUID> {
                let notes = mode == .banner
                    ? h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications)
                    : h.engine.snapshot.cards.flatMap(\.messages)
                return Set(notes.map(\.id))
            }

            var unknown = note(1, title, priority: surface == .botTicker ? .bot : .group)
            unknown.hasUnverifiedTenantOrigin = true
            let witness = note(2, "Other", room: "2203")
            h.coordinator.handleWatcherEvent(.notifications([unknown, witness]))
            XCTAssertEqual(visible(), [unknown.id, witness.id])

            let titles: [String]
            let dismissTitle: String
            if surface == .banner {
                let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == unknown.id })
                titles = panel.contextMenuForTesting().items.map(\.title)
                dismissTitle = "배너 닫기"
            } else {
                let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
                let index = try XCTUnwrap(h.engine.snapshot.cards.firstIndex { $0.messages.contains { $0.id == unknown.id } })
                if surface == .botTicker {
                    XCTAssertNotNil(panel.botTickerViewForTesting)
                    let menu = panel.botTickerMenuForTesting(for: [h.engine.snapshot.cards[index]])
                    let manage = try XCTUnwrap(menu.items.first { $0.title.hasPrefix("개별 관리") }?.submenu)
                    titles = try XCTUnwrap(manage.items.first?.submenu).items.map(\.title)
                    dismissTitle = "이 알림 닫기"
                } else {
                    let card = try XCTUnwrap(panel.cardViewsForTesting[index])
                    if surface == .boardVoiceOver {
                        titles = try XCTUnwrap(card.accessibilityCustomActions()).map(\.name)
                        dismissTitle = "확인 처리"
                    } else {
                        titles = card.contextMenuForTesting().items.map(\.title)
                        dismissTitle = "확인 처리 (닫기)"
                    }
                }
            }
            XCTAssertTrue(titles.contains(dismissTitle), "\(surface)")
            XCTAssertFalse(titles.contains { $0.hasSuffix("숨기기") || $0.hasSuffix("일시 알림 끄기") }, "\(surface)")

            let rooms = [note(3, title, room: "2201"), note(4, title, room: "2202")]
            h.coordinator.handleWatcherEvent(.notifications(rooms))
            XCTAssertEqual(visible(), Set(([unknown, witness] + rooms).map(\.id)), "\(surface)")
            h.coordinator.buildSettingsWindowCallbacks().onMuteRoom(title)
            XCTAssertEqual(h.settings.load().hiddenChannelTitles, [title])
            XCTAssertEqual(visible(), [witness.id], "\(surface)")
        }
    }

    func testRecentRoomButtonsPreserveVerifiedTitleAndRejectStaleOrUnknownRows() throws {
        for change in ["unchanged", "title reused", "same-host account switched", "same title received", "unknown tenant"] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, filterMode: .priorityAll, toastDuration: 0, enableOnDeviceSummary: false
            ))
            defer { h.overlay.stop() }
            let title = "Reused Room"
            h.readSyncWatcher.ownsTitleMappingCache = true
            h.readSyncWatcher.routingAccountGeneration = 1
            h.readSyncWatcher.titleToChannelId[title] = "106"

            var note = DoorayNotification(
                recId: 1, title: title, subtitle: nil, body: "Original message", priority: .group,
                deliveredDate: h.clock.now(), isTest: false, channelId: "106"
            )
            if change == "unknown tenant" {
                note.channelId = nil
                note.hasUnverifiedTenantOrigin = true
            } else {
                note.tenantHost = "example.dooray.com"
                note.roomReadAccountGeneration = 1
                note.tenantDiscriminator = String(repeating: "a", count: 64)
            }
            h.coordinator.handleWatcherEvent(.notifications([note]))

            func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
            let controller = SettingsWindowController(state: state(), callbacks: h.coordinator.buildSettingsWindowCallbacks())
            defer { controller.close() }
            controller.selectTabForTesting(index: 2)
            let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
            func descendants<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
                view.subviews.flatMap { child in
                    (child as? T).map { [$0] } ?? descendants(type, in: child)
                }
            }
            func recentButtons() -> [NSButton] {
                descendants(NSButton.self, in: page).filter { ["VIP 지정", "숨기기"].contains($0.title) && $0.isEnabled }
            }

            XCTAssertTrue(descendants(NSTextField.self, in: page).contains { $0.stringValue == title }, change)
            let held = recentButtons()
            XCTAssertEqual(Set(held.map(\.title)), change == "unknown tenant" ? [] : ["VIP 지정", "숨기기"], change)
            if change == "title reused" {
                h.readSyncWatcher.titleToChannelId[title] = "206"
            } else if change == "same-host account switched" {
                h.readSyncWatcher.routingAccountGeneration = 2
            } else if change == "same title received" {
                var sibling = DoorayNotification(
                    recId: 2, title: title, subtitle: nil, body: "Different room", priority: .group,
                    deliveredDate: h.clock.now(), isTest: false, channelId: "206"
                )
                sibling.tenantHost = note.tenantHost
                sibling.roomReadAccountGeneration = note.roomReadAccountGeneration
                sibling.tenantDiscriminator = note.tenantDiscriminator
                h.readSyncWatcher.titleToChannelId.removeValue(forKey: title)
                h.coordinator.handleWatcherEvent(.notifications([sibling]))
                XCTAssertEqual(Set(h.engine.snapshot.cards.compactMap(\.channelId)), ["106", "206"])
            }
            for button in held { button.performClick(nil) }
            let unchanged = change == "unchanged"
            XCTAssertEqual(h.settings.load().vipChannelTitles, unchanged ? [title] : [], change)
            XCTAssertEqual(h.settings.load().hiddenChannelTitles, unchanged ? [title] : [], change)
            XCTAssertTrue(h.settings.load().hiddenChannelIds.isEmpty, change)
            controller.refresh(state: state())
            XCTAssertTrue(recentButtons().isEmpty, change)

            if !unchanged {
                for (label, action) in [("VIP 대화방 이름 입력", "VIP 추가"), ("숨길 대화방 이름 입력", "추가")] {
                    let field = try XCTUnwrap(descendants(NSTextField.self, in: page).first { $0.accessibilityLabel() == label })
                    field.stringValue = title
                    try XCTUnwrap(descendants(NSButton.self, in: page).first { $0.title == action }).performClick(nil)
                }
                XCTAssertEqual(h.settings.load().vipChannelTitles, [title], change)
                XCTAssertEqual(h.settings.load().hiddenChannelTitles, [title], change)
            }
        }
    }

    func testBoardHideChildButtonReportsRealAvailabilityAndResult() throws {
        for origin in ["unknown", "current", "previous scoped", "previous unscoped"] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, filterMode: .priorityAll, toastDuration: 0, enableOnDeviceSummary: false
            ))
            defer { h.overlay.stop() }
            let title = "Board Room"
            let scope = String(repeating: "a", count: 64)
            h.readSyncWatcher.ownsTitleMappingCache = true
            h.readSyncWatcher.routingAccountGeneration = 1
            var note = DoorayNotification(
                recId: 1, title: title, subtitle: nil, body: "Message", priority: .group,
                deliveredDate: h.clock.now(), isTest: false, channelId: "106"
            )
            if origin == "unknown" {
                note.channelId = nil
                note.hasUnverifiedTenantOrigin = true
            } else {
                note.tenantHost = "example.dooray.com"
                note.roomReadAccountGeneration = 1
                if origin != "previous unscoped" { note.tenantDiscriminator = scope }
            }
            h.coordinator.handleWatcherEvent(.notifications([note]))
            let card = try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first)
            func pill(in view: NSView) -> PillActionButton? {
                if let button = view as? PillActionButton, button.leadingSymbolNameForTesting == "bell.slash.fill" {
                    return button
                }
                return view.subviews.lazy.compactMap { pill(in: $0) }.first
            }

            let button = try XCTUnwrap(pill(in: card))
            XCTAssertEqual(button.isEnabled, origin != "unknown", origin)
            if origin.hasPrefix("previous") { h.readSyncWatcher.routingAccountGeneration = 2 }
            let canHide = origin == "current" || origin == "previous scoped"
            XCTAssertEqual(button.isAccessibilityEnabled(), canHide, origin)
            XCTAssertEqual(button.accessibilityPerformPress(), canHide, origin)
            XCTAssertEqual(h.settings.load().hiddenChannelTitles, origin == "current" ? [title] : [], origin)
            XCTAssertEqual(h.settings.load().hiddenChannelIds, origin == "previous scoped" ? ["\(scope)/106"] : [], origin)
        }
    }

    func testBannerMuteMenuOpenedBeforeAccountSwitchCannotMuteByTitle() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, filterMode: .priorityAll, toastDuration: 0, enableOnDeviceSummary: false
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        let title = "Shared Room"
        h.readSyncWatcher.ownsTitleMappingCache = true
        h.readSyncWatcher.routingAccountGeneration = 1

        func note(_ record: Int64, generation: UInt64, room: String? = nil) -> DoorayNotification {
            var item = DoorayNotification(
                recId: record, title: title, subtitle: nil, body: "Message \(record)", priority: .group,
                deliveredDate: h.clock.now().addingTimeInterval(Double(record) - 10),
                isTest: false, channelId: room
            )
            item.tenantHost = "example.dooray.com"
            item.roomReadAccountGeneration = generation
            return item
        }
        let old = note(1, generation: 1)
        h.coordinator.handleWatcherEvent(.notifications([old]))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == old.id })
        let menu = panel.contextMenuForTesting()
        let hide = try XCTUnwrap(menu.items.firstIndex { $0.title == "이 대화방 숨기기" })
        let mute = try XCTUnwrap(menu.items.first { $0.title == "이 대화방 일시 알림 끄기" }?.submenu)
        let hour = try XCTUnwrap(mute.items.firstIndex { $0.title == "1시간 동안 알림 끄기" })

        h.readSyncWatcher.routingAccountGeneration = 2
        let current = note(2, generation: 2, room: "902")
        h.coordinator.handleWatcherEvent(.notifications([current]))
        menu.dispatchEnabledItem(at: hide)
        mute.dispatchEnabledItem(at: hour)

        XCTAssertTrue(h.settings.load().hiddenChannelTitles.isEmpty)
        XCTAssertTrue(h.settings.load().mutedUntilByTitle.isEmpty)
        XCTAssertEqual(Set(h.overlay.activeBannerPanelsForTesting.map(\.notification.id)), [old.id, current.id])
    }

    func testBannerMuteMenuKeepsSelectedRoomAfterHistoryPruning() throws {
        for duration in [nil, 3600.0, 8 * 3600.0] {
            try exerciseOpenRoomMuteAction(.banner, duration: duration)
        }
    }

    func testBoardMuteMenuKeepsSelectedRoomAfterHistoryPruning() throws {
        for duration in [nil, 3600.0, 8 * 3600.0] {
            try exerciseOpenRoomMuteAction(.board, duration: duration)
        }
    }

    func testBotTickerMuteMenuKeepsSelectedRoomAfterHistoryPruning() throws {
        try exerciseOpenRoomMuteAction(.botTicker)
    }

    func testBoardVoiceOverMuteActionKeepsSelectedRoomAfterHistoryPruning() throws {
        try exerciseOpenRoomMuteAction(.boardVoiceOver)
    }

    func testBannerMuteMenuRejectsStaleTitleAction() throws {
        for duration in [nil, 3600.0, 8 * 3600.0] {
            try exerciseOpenRoomMuteAction(.banner, duration: duration, discoversSibling: true)
        }
    }

    func testBoardMuteMenuRejectsStaleTitleAction() throws {
        for duration in [nil, 3600.0, 8 * 3600.0] {
            try exerciseOpenRoomMuteAction(.board, duration: duration, discoversSibling: true)
        }
    }

    func testBotTickerMuteMenuRejectsStaleTitleAction() throws {
        try exerciseOpenRoomMuteAction(.botTicker, discoversSibling: true)
    }

    func testBoardVoiceOverMuteActionRejectsStaleTitleAction() throws {
        try exerciseOpenRoomMuteAction(.boardVoiceOver, discoversSibling: true)
    }

    func testMuteMenuRejectsStaleTitleWhenOriginalRoomIsVerifiedAfterOpening() throws {
        for surface in [RoomMuteSurface.banner, .board] {
            try exerciseOpenRoomMuteAction(surface, discoversSibling: true, verifiesOriginalAfterOpening: true)
        }
    }

    func testContextualRulesRecheckSameAccountDirectoryBeforeNewDelivery() async throws {
        let cases: [(RoomMuteSurface, ContextualRule)] = [
            (.board, .hide), (.board, .temporary), (.board, .vip), (.board, .directHide), (.board, .directTemporary),
            (.banner, .hide), (.banner, .temporary), (.banner, .vip), (.bannerVoiceOver, .vip),
            (.boardVoiceOver, .hide), (.boardVoiceOver, .vip), (.botTicker, .hide),
        ]
        for (surface, rule) in cases {
            for remaps in [false, true] {
                try await exerciseDirectoryRule(surface, rule: rule, remaps: remaps)
            }
        }
    }

    private enum ContextualRule {
        case hide, temporary, vip, directHide, directTemporary
    }

    private func exerciseDirectoryRule(_ surface: RoomMuteSurface, rule: ContextualRule, remaps: Bool) async throws {
        let host = "example.dooray.com"
        let owner: UInt64 = 7
        let scope = String(repeating: "a", count: 64)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mode: DisplayMode = surface == .banner || surface == .bannerVoiceOver ? .banner : .dedicatedBoard
        var log: DoorayLogWatcher?
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: mode, filterMode: .priorityAll, toastDuration: 0, enableOnDeviceSummary: false
        ), makeReadSyncWatcher: { clock, settings in
            let watcher = DoorayLogWatcher(
                logDirPath: directory.path, logFilePath: directory.appendingPathComponent("log.log").path,
                clock: clock, scheduler: InlineScheduler(), settingsStore: settings, callbackQueue: .main,
                apiHostProvider: { host },
                accountScopeProvider: { _ in .init(generation: owner, discriminator: scope, session: .confirmed(1)) }
            )
            log = watcher
            return watcher
        })
        defer { h.overlay.stop() }
        let watcher = try XCTUnwrap(log)
        watcher.seedForTesting()
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

        let fetcher = SyntheticRoomDirectory()
        let sync = RoomReadSynchronizer(
            fetcher: fetcher, clock: h.clock, scheduler: InlineScheduler(), callbackQueue: nil,
            directoryWatcher: watcher, accountGenerationProvider: { $0 == host ? owner : nil },
            readClockGeneration: watcher.captureReadClockGeneration
        ) { rooms, update, tenant, generation, clockGeneration, isCurrent, published in
            XCTAssertEqual(update, .complete)
            XCTAssertEqual(tenant, host)
            XCTAssertEqual(generation, owner)
            watcher.recordServerRooms(rooms, tenantHost: tenant, accountGeneration: generation, update: update,
                                      isCurrent: isCurrent, originatingClockGeneration: clockGeneration) { result in
                XCTAssertEqual(result, .accepted)
                published(result)
            }
        }
        let title = "Reused"
        func publish(_ id: String) async {
            fetcher.replace(with: [
                DoorayRoomSummary(channelId: id, title: title, seq: 5, readSeq: 1, unreadCount: 4, updatedAt: h.clock.now())
            ])
            sync.handle(.connected, tenantHost: host, connectedAccountGeneration: owner)
            sync.flushForTesting()
            watcher.syncForTesting()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            sync.flushForTesting()
            XCTAssertEqual(watcher.lookupChannelId(forTitle: title), id)
            XCTAssertFalse(watcher.isTitleMappingAmbiguous(title))
            XCTAssertTrue(watcher.isCurrentRoutingAccount(tenantHost: host, accountGeneration: owner))
        }

        func note(_ record: Int64, _ id: String, _ name: String) -> DoorayNotification {
            var item = DoorayNotification(
                recId: record, title: name, subtitle: nil, body: "Message \(record)",
                priority: surface == .botTicker && name == title ? .bot : .group,
                deliveredDate: h.clock.now().addingTimeInterval(Double(record) - 10),
                isTest: false, channelId: id, channelSeq: 5
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = owner
            item.tenantDiscriminator = scope
            return item
        }

        func action(in menu: NSMenu) throws -> () -> Void {
            if rule == .temporary {
                let submenu = try XCTUnwrap(menu.items.first { $0.title == "이 대화방 일시 알림 끄기" }?.submenu)
                let index = try XCTUnwrap(submenu.items.firstIndex { $0.title == "1시간 동안 알림 끄기" })
                return { submenu.dispatchEnabledItem(at: index) }
            }
            let name = rule == .vip ? "VIP 지정" : "이 대화방 숨기기"
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == name })
            return { menu.dispatchEnabledItem(at: index) }
        }

        await publish("106")
        let original = note(1, "106", title)
        let witness = note(2, "103", "Unchanged")
        h.coordinator.handleWatcherEvent(.notifications([original, witness]))
        XCTAssertEqual(h.engine.roomMuteTarget(for: original), .title(title))

        let activate: () -> Void
        if mode == .banner {
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == original.id })
            if surface == .bannerVoiceOver {
                let card = try XCTUnwrap(panel.contentView as? BannerCardView)
                let accessibility = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "VIP 지정" })
                activate = { XCTAssertEqual(accessibility.handler?(), !remaps) }
            } else {
                activate = try action(in: panel.contextMenuForTesting())
            }
        } else {
            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            let index = try XCTUnwrap(h.engine.snapshot.cards.firstIndex { $0.channelId == "106" })
            if surface == .botTicker {
                let ticker = panel.botTickerMenuForTesting(for: [h.engine.snapshot.cards[index]])
                let manage = try XCTUnwrap(ticker.items.first { $0.title.hasPrefix("개별 관리") }?.submenu)
                activate = try action(in: XCTUnwrap(manage.items.first?.submenu))
            } else {
                let card = try XCTUnwrap(panel.cardViewsForTesting[index])
                switch (surface, rule) {
                case (_, .directHide): activate = card.performMuteForTesting
                case (_, .directTemporary): activate = { card.performMuteTemporarilyForTesting(3600) }
                case (.boardVoiceOver, _):
                    let name = rule == .vip ? "VIP 지정" : "이 대화방 숨기기"
                    let accessibility = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == name })
                    activate = { XCTAssertEqual(accessibility.handler?(), !remaps) }
                default: activate = try action(in: card.contextMenuForTesting())
                }
            }
        }

        await publish(remaps ? "206" : "106")
        XCTAssertFalse(h.engine.snapshot.recentNotifications.contains { $0.channelId == "206" })
        activate()
        let settings = h.settings.load()
        let controls = h.coordinator.buildSettingsWindowCallbacks()
        let direct = rule == .directHide || rule == .directTemporary
        let hides = rule == .hide || rule == .directHide
        let temporary = rule == .temporary || rule == .directTemporary
        let context = "\(surface) \(rule) remaps=\(remaps)"
        XCTAssertEqual(settings.hiddenChannelTitles, !remaps && hides ? [title] : [], context)
        XCTAssertEqual(Set(settings.mutedUntilByTitle.keys), !remaps && temporary ? [title] : [], context)
        XCTAssertEqual(settings.hiddenChannelIds, remaps && direct && hides ? ["\(scope)/106"] : [], context)
        XCTAssertEqual(Set(settings.mutedUntilByChannelId.keys), remaps && direct && temporary ? ["\(scope)/106"] : [], context)
        XCTAssertEqual(settings.vipChannelTitles, !remaps && rule == .vip ? [title] : [], context)

        if remaps {
            if !direct { XCTAssertFalse(h.overlay.boardPanelForTesting?.isUndoToastVisibleForTesting == true, context) }
            let replacement = note(3, "206", title)
            h.coordinator.handleWatcherEvent(.notifications([replacement]))
            func visible() -> Set<UUID> {
                let notes = mode == .banner
                    ? h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications)
                    : h.engine.snapshot.cards.flatMap(\.messages)
                return Set(notes.map(\.id))
            }
            XCTAssertEqual(visible(), direct ? [replacement.id, witness.id] : [original.id, replacement.id, witness.id], context)
            controls.onAddVIPRoom(title)
            XCTAssertEqual(h.settings.load().vipChannelTitles, [title], context)
            controls.onMuteRoom(title)
            XCTAssertEqual(h.settings.load().hiddenChannelTitles, [title], context)
            XCTAssertEqual(visible(), [witness.id], context)
        }
    }

    private enum RoomMuteSurface {
        case banner, bannerVoiceOver, board, botTicker, boardVoiceOver
    }

    private func exerciseOpenRoomMuteAction(
        _ surface: RoomMuteSurface, duration: TimeInterval? = nil, discoversSibling: Bool = false,
        verifiesOriginalAfterOpening: Bool = false
    ) throws {
        let mode: DisplayMode = surface == .banner ? .banner : .dedicatedBoard
        let botTicker = surface == .botTicker
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, toastDuration: 0, enableOnDeviceSummary: false
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        h.readSyncWatcher.routingAccountGeneration = 0

        func note(_ record: Int64, title: String, room: String?, bot: Bool = false) -> DoorayNotification {
            var item = DoorayNotification(
                recId: record, title: title, subtitle: nil, body: "Message \(record)",
                priority: bot ? .bot : .group,
                deliveredDate: h.clock.now().addingTimeInterval(Double(record) - 20),
                isTest: false, channelId: room
            )
            item.roomReadAccountGeneration = 0
            return item
        }

        let title = "Shared Room"
        let sibling = note(discoversSibling ? 9 : 1, title: title, room: "2202", bot: botTicker)
        if !discoversSibling {
            for item in [sibling] + (2...6).map({ note($0, title: "Filler \($0)", room: "23\($0)") }) {
                h.coordinator.handleWatcherEvent(.notifications([item]))
                let card = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == item.channelId })
                h.coordinator.applyEffects(h.engine.dismissCard(cardId: card.id))
            }
            XCTAssertEqual(h.engine.snapshot.dismissedHistory.count, 6)
            XCTAssertEqual(h.engine.snapshot.dismissedHistory.last?.channelId, sibling.channelId)
        }
        h.coordinator.selectDisplayMode(mode)
        let target = note(7, title: title, room: verifiesOriginalAfterOpening ? nil : "2201", bot: botTicker)
        let witness = note(8, title: "Other", room: "2203")
        h.coordinator.handleWatcherEvent(.notifications([target, witness]))
        XCTAssertEqual(h.engine.roomMuteTarget(for: target), discoversSibling ? .title(title) : .conversation("2201"))
        let subject = discoversSibling ? "이 대화방" : "이 대화방만"

        func menuAction(_ menu: NSMenu) throws -> () -> Void {
            let actionMenu: NSMenu
            let actionTitle: String
            if let duration {
                actionMenu = try XCTUnwrap(menu.items.first { $0.title == "\(subject) 일시 알림 끄기" }?.submenu)
                actionTitle = duration == 3600 ? "1시간 동안 알림 끄기" : "오늘 하루 알림 끄기 (8시간)"
            } else {
                actionMenu = menu
                actionTitle = "\(subject) 숨기기"
            }
            let index = try XCTUnwrap(actionMenu.items.firstIndex { $0.title == actionTitle })
            return { actionMenu.dispatchEnabledItem(at: index) }
        }

        let activate: () -> Void
        if surface == .banner {
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == target.id })
            activate = try menuAction(panel.contextMenuForTesting())
        } else {
            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            let index = try XCTUnwrap(h.engine.snapshot.cards.firstIndex { $0.channelId == target.channelId })
            if botTicker {
                let botCard = h.engine.snapshot.cards[index]
                XCTAssertEqual(botCard.highestPriority, .bot)
                XCTAssertNotNil(panel.botTickerViewForTesting)
                let ticker = panel.botTickerMenuForTesting(for: [botCard])
                let manage = try XCTUnwrap(ticker.items.first { $0.title.hasPrefix("개별 관리") }?.submenu)
                activate = try menuAction(XCTUnwrap(manage.items.first?.submenu))
            } else {
                let card = try XCTUnwrap(panel.cardViewsForTesting[index])
                if surface == .boardVoiceOver {
                    let action = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == "\(subject) 숨기기" })
                    activate = { XCTAssertEqual(action.handler?(), !discoversSibling) }
                } else {
                    activate = try menuAction(card.contextMenuForTesting())
                }
            }
        }

        let context = "\(surface), duration=\(String(describing: duration))"
        func visible() -> [Int64] {
            let items = mode == .banner
                ? h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications)
                : h.engine.snapshot.cards.flatMap(\.messages)
            return items.map(\.recId).sorted()
        }

        if discoversSibling {
            if verifiesOriginalAfterOpening {
                var verified = note(0, title: title, room: "2201")
                verified.channelSeq = 101
                h.coordinator.applyEffects(h.engine.correlateReply(verified, with: target.id))
            }
            h.coordinator.handleWatcherEvent(.notifications([sibling]))
            let current = try XCTUnwrap(h.engine.snapshot.recentNotifications.first { $0.id == target.id })
            XCTAssertEqual(current.channelId, "2201")
            XCTAssertEqual(h.engine.roomMuteTarget(for: current), .conversation("2201"))
            XCTAssertEqual(visible(), [7, 8, 9], context)
            activate()

            let settings = h.settings.load()
            XCTAssertEqual(visible(), [7, 8, 9], context)
            XCTAssertTrue(settings.hiddenChannelTitles.isEmpty, context)
            XCTAssertTrue(settings.hiddenChannelIds.isEmpty, context)
            XCTAssertTrue(settings.mutedUntilByTitle.isEmpty, context)
            XCTAssertTrue(settings.mutedUntilByChannelId.isEmpty, context)
            XCTAssertFalse(h.overlay.boardPanelForTesting?.isUndoToastVisibleForTesting == true, context)

            if surface == .board && duration == nil {
                h.coordinator.buildSettingsWindowCallbacks().onMuteRoom(title)
                XCTAssertEqual(h.settings.load().hiddenChannelTitles, [title])
                XCTAssertEqual(visible(), [8], "Settings explicitly applies a rule to the name")
            }
            return
        }

        h.coordinator.handleMemoryPressure(critical: true)
        XCTAssertEqual(h.engine.snapshot.dismissedHistory.count, 5)
        XCTAssertFalse(h.engine.snapshot.recentNotifications.contains { $0.id == sibling.id })
        XCTAssertEqual(h.engine.roomMuteTarget(for: target), .title(title), "A fresh menu would use the current evidence")
        activate()
        let settings = h.settings.load()
        if let duration {
            XCTAssertEqual(settings.mutedUntilByChannelId, ["2201": h.clock.now().addingTimeInterval(duration)], context)
            XCTAssertTrue(settings.mutedUntilByTitle.isEmpty, context)
        } else {
            XCTAssertEqual(settings.hiddenChannelIds, ["2201"], context)
            XCTAssertTrue(settings.hiddenChannelTitles.isEmpty, context)
        }
        h.coordinator.handleWatcherEvent(.notifications([
            note(9, title: title, room: "2201", bot: botTicker),
            note(10, title: title, room: "2202", bot: botTicker)
        ]))
        XCTAssertEqual(visible(), [8, 10], context)
    }

    func testScopedRoomMutesShowRoomLabelsAndUnmuteOnlyTheSelectedScope() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: false
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

        func item(_ record: Int64, host: String, scope: String) -> DoorayNotification {
            var result = DoorayNotification(
                recId: record, title: "Shared Room", subtitle: nil, body: "Message \(record)",
                deliveredDate: h.clock.now().addingTimeInterval(Double(record)),
                isTest: false, channelId: "901"
            )
            result.tenantHost = host
            result.tenantDiscriminator = scope
            return result
        }
        let alphaScope = String(repeating: "a", count: 64)
        let betaScope = String(repeating: "b", count: 64)
        let alpha = item(1, host: "alpha.example", scope: alphaScope)
        let beta = item(2, host: "beta.example", scope: betaScope)
        h.coordinator.handleWatcherEvent(.notifications([alpha, beta]))
        for delivery in [alpha, beta] {
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == delivery.id })
            let menu = panel.contextMenuForTesting()
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "이 대화방만 숨기기" })
            menu.dispatchEnabledItem(at: index)
        }
        XCTAssertEqual(h.settings.load().hiddenChannelIds, ["\(alphaScope)/901", "\(betaScope)/901"])

        let controller = SettingsWindowController(
            state: h.coordinator.buildQuickControlState(displays: []),
            callbacks: h.coordinator.buildSettingsWindowCallbacks()
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        func rows(_ view: NSView) -> [(String, NSButton)] {
            var result: [(String, NSButton)] = []
            if let row = view as? NSStackView,
               let title = row.arrangedSubviews.first as? NSTextField,
               let button = row.arrangedSubviews.last as? NSButton, button.title == "해제" {
                result.append((title.stringValue, button))
            }
            return result + view.subviews.flatMap(rows)
        }
        let roomRows = rows(page)
        XCTAssertEqual(Set(roomRows.map(\.0)), ["Shared Room (개별 대화방 1)", "Shared Room (개별 대화방 2)"])
        try XCTUnwrap(roomRows.first { $0.0 == "Shared Room (개별 대화방 1)" }?.1).performClick(nil)
        XCTAssertEqual(h.settings.load().hiddenChannelIds, ["\(betaScope)/901"])

        let newAlpha = item(3, host: "alpha.example", scope: alphaScope)
        let newBeta = item(4, host: "beta.example", scope: betaScope)
        h.coordinator.handleWatcherEvent(.notifications([newAlpha, newBeta]))
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [newAlpha.id])
    }

    func testSettingsSeparatesSameTitleTemporaryMutesAndKeepsExplicitNameRules() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: false
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

        func deliveries(_ first: Int64) -> [DoorayNotification] {
            ["2201", "2202", "2203"].enumerated().map { offset, channel in
                let index = first + Int64(offset)
                return DoorayNotification(
                    recId: index, title: offset == 2 ? "Other" : "Room", subtitle: nil,
                    body: "Message \(index)", deliveredDate: h.clock.now().addingTimeInterval(Double(index - 20)),
                    isTest: false, channelId: channel
                )
            }
        }
        func mute(_ channel: String, preset: String) throws {
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.channelId == channel })
            let menu = try XCTUnwrap(panel.contextMenuForTesting().items.first {
                $0.title == "이 대화방만 일시 알림 끄기"
            }?.submenu)
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == preset })
            menu.dispatchEnabledItem(at: index)
        }
        func visibleIDs() -> [Int64] {
            h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications).map(\.recId).sorted()
        }
        h.coordinator.handleWatcherEvent(.notifications(deliveries(1)))
        try mute("2201", preset: "1시간 동안 알림 끄기")
        XCTAssertEqual(visibleIDs(), [2, 3])
        // The first room is now gone from the UI. Its verified sibling must still be targeted.
        try mute("2202", preset: "오늘 하루 알림 끄기 (8시간)")
        XCTAssertEqual(visibleIDs(), [3])
        XCTAssertTrue(h.settings.load().mutedUntilByTitle.isEmpty)

        let controller = SettingsWindowController(
            state: h.coordinator.buildQuickControlState(displays: []),
            callbacks: h.coordinator.buildSettingsWindowCallbacks()
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        func rows(_ view: NSView) -> [NSStackView] {
            let current = (view as? NSStackView).map { [$0] } ?? []
            return current + view.subviews.flatMap(rows)
        }
        let firstRow = try XCTUnwrap(rows(page).first {
            ($0.arrangedSubviews.first as? NSTextField)?.stringValue.hasPrefix("Room (개별 대화방 1) (") == true
                && ($0.arrangedSubviews.last as? NSButton)?.title == "일시 해제"
        })
        try XCTUnwrap(firstRow.arrangedSubviews.last as? NSButton).performClick(nil)
        XCTAssertEqual(h.settings.load().mutedUntilByChannelId, ["2202": h.clock.now().addingTimeInterval(8 * 3600)])
        h.coordinator.handleWatcherEvent(.notifications(Array(deliveries(4).prefix(2))))
        XCTAssertEqual(visibleIDs(), [3, 4])

        let remainingRoom = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.channelId == "2201" })
        let hideMenu = remainingRoom.contextMenuForTesting()
        let hideIndex = try XCTUnwrap(hideMenu.items.firstIndex { $0.title == "이 대화방만 숨기기" })
        hideMenu.dispatchEnabledItem(at: hideIndex)
        XCTAssertEqual(visibleIDs(), [3])
        controller.refresh(state: h.coordinator.buildQuickControlState(displays: []))
        let hiddenRow = try XCTUnwrap(rows(page).first {
            ($0.arrangedSubviews.first as? NSTextField)?.stringValue == "Room (개별 대화방 1)"
                && ($0.arrangedSubviews.last as? NSButton)?.title == "해제"
        })
        try XCTUnwrap(hiddenRow.arrangedSubviews.last as? NSButton).performClick(nil)
        XCTAssertTrue(h.settings.load().hiddenChannelIds.isEmpty)
        h.coordinator.handleWatcherEvent(.notifications(Array(deliveries(7).prefix(2))))
        XCTAssertEqual(visibleIDs(), [3, 7])

        controller.addDirectMutedRoomForTesting("Room")
        XCTAssertEqual(visibleIDs(), [3])
        XCTAssertEqual(h.settings.load().hiddenChannelTitles, ["Room"])
        h.coordinator.handleWatcherEvent(.notifications(Array(deliveries(10).prefix(2))))
        XCTAssertEqual(visibleIDs(), [3])
        h.clock.current = h.clock.now().addingTimeInterval(8 * 3600)
        h.coordinator.handleAutoExpireTick()
        XCTAssertTrue(h.settings.load().mutedUntilByChannelId.isEmpty)
        XCTAssertEqual(h.settings.load().hiddenChannelTitles, ["Room"])
    }

    func testRoomMenuMuteInheritsOnlyToVerifiedChildrenOfTheTargetRoom() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: false
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        func room(_ recId: Int64, _ channel: String?) -> DoorayNotification {
            DoorayNotification(recId: recId, title: "Room", subtitle: nil, body: "Room \(recId)",
                               deliveredDate: h.clock.now().addingTimeInterval(Double(recId - 7)),
                               isTest: false, channelId: channel)
        }
        func thread(_ recId: Int64, _ id: String, parent: String?) -> DoorayNotification {
            DoorayNotification(recId: recId, title: "Room | Topic", subtitle: nil, body: "Thread \(recId)",
                               deliveredDate: h.clock.now().addingTimeInterval(Double(recId - 7)),
                               isTest: false, channelId: id,
                               thread: ThreadIdentity(channelId: id, parentChannelId: parent, parentRoom: "Room", topic: "Topic"))
        }
        h.coordinator.handleWatcherEvent(.notifications([
            room(1, "2201"), room(2, "2202"), room(3, nil),
            thread(4, "2301", parent: "2201"), thread(5, "2302", parent: "2202")
        ]))
        let target = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first {
            $0.groupedNotifications.contains { $0.recId == 1 }
        })
        XCTAssertNil(target.notification.channelId)
        let unresolvedActions = target.contextMenuForTesting().items.map(\.title)
        XCTAssertFalse(unresolvedActions.contains { $0.hasPrefix("이 대화방") && ($0.contains("숨기기") || $0.contains("알림 끄기")) })
        h.coordinator.handleWatcherEvent(.notifications([room(6, "2201")]))
        let verified = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.channelId == "2201" })
        let menu = verified.contextMenuForTesting()
        let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "이 대화방만 숨기기" })
        menu.dispatchEnabledItem(at: index)
        h.coordinator.handleWatcherEvent(.notifications([thread(7, "2303", parent: nil), thread(8, "2304", parent: "2201")]))
        let ids = h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications).map(\.recId).sorted()
        XCTAssertEqual(ids, [2, 3, 5, 7])
    }

    func testExplicitTemporaryTitleRuleStillMutesEverySameTitleRoom() {
        for mode in [DisplayMode.banner, .dedicatedBoard] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: mode, toastDuration: 0, enableOnDeviceSummary: false
            ))
            defer { h.overlay.stop() }
            h.settings.update { $0.mutedUntilByTitle["Room"] = h.clock.now().addingTimeInterval(3_600) }
            let notes = ["2201", "2202", "2203"].enumerated().map { offset, channel in
                DoorayNotification(
                    recId: Int64(offset + 1), title: offset == 2 ? "Other" : "Room", subtitle: nil, body: "Message \(offset)",
                    deliveredDate: h.clock.now(), isTest: false, channelId: channel
                )
            }
            h.coordinator.handleWatcherEvent(.notifications(notes))
            if mode == .dedicatedBoard {
                XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.recId), [3])
            } else {
                XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications).map(\.recId), [3])
            }
        }
    }

    func testOperationalLogsDoNotExposeInputStrings() {
        let logger = RecordingLogger()
        let h = makeHarness(logger: logger)
        defer { h.overlay.stop() }

        let title = "ConfidentialRoom"
        let body = "ConfidentialMessage"
        let channelId = "ConfidentialChannel"
        let displayName = "ConfidentialDisplay"
        let soundName = "ConfidentialSound"
        let command = "ConfidentialCommand"
        let path = "/tmp/ConfidentialLaunchAgent.plist"
        let detail = "https://example.invalid/ConfidentialUpdate"

        h.coordinator.handleTestNotification(title: title, body: body, subtitle: nil, channelId: channelId, attachment: nil)
        h.coordinator.handleSimulateRead(all: false, channelId: channelId)
        h.coordinator.toggleVIPRoom(title: title)
        h.coordinator.applyDisplaySelection(displayName, displayId: 1)
        h.coordinator.selectAlertSound(soundName)
        h.coordinator.handleRemoteCommand(command)
        h.coordinator.handleRemoteCommand("privacy:on")
        h.coordinator.selectDuration(7.5)

        h.loginItem.legacyLaunchAgentPath = path
        XCTAssertEqual(h.coordinator.toggleLaunchAtLogin(), .legacyLaunchAgentConfigured(plistPath: path))

        let checked = expectation(description: "update check finishes")
        let error = AppUpdateError.network(detail)
        h.updater.checkResult = .failure(error)
        h.coordinator.checkForUpdates(userInitiated: true) { status in
            XCTAssertEqual(status, .failed(error.userMessage))
            checked.fulfill()
        }
        wait(for: [checked], timeout: 30)

        let messages = logger.messages
        for secret in [title, body, channelId, displayName, soundName, command, path, detail] {
            XCTAssertFalse(messages.contains { $0.contains(secret) })
        }
        XCTAssertTrue(messages.contains { $0.contains("event=testNotificationReceived") && $0.contains("priority=") })
        XCTAssertTrue(messages.contains("[cli] level=info event=simulateReadReceived scope=channel"))
        XCTAssertTrue(messages.contains("[remote] level=warning event=commandIgnored reason=unknownCommand"))
        XCTAssertTrue(messages.contains("[remote] level=info event=privacyModeChanged enabled=true"))
        XCTAssertTrue(messages.contains("[app] level=info event=targetDisplayChanged displayId=1"))
        XCTAssertTrue(messages.contains("[app] level=info event=bannerDurationChanged milliseconds=7500"))
        XCTAssertTrue(messages.contains("[app] level=warning event=launchAtLoginBlocked reason=legacyLaunchAgent"))
        XCTAssertTrue(messages.contains("[updater] level=warning event=checkFailed reason=network"))
    }

    func testPresentationLogsTrackNewlyVisiblePanelsNotRendersOrBlockedBanners() {
        let logger = RecordingLogger()
        let h = makeHarness(logger: logger)
        defer { h.overlay.stop() }

        let item = NotificationClassifier.makeNotification(
            recId: 1, title: "ConfidentialRoom", subtitle: nil, body: "ConfidentialMessage",
            deliveredDate: h.clock.now(), isTest: false, rule: h.settings.load().mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([item]))
        h.coordinator.applyEffects([.renderBoard(h.engine.snapshot)])
        XCTAssertEqual(logger.messages.filter { $0.hasPrefix("[board] level=info event=presented") }.count, 1)

        h.coordinator.selectDisplayMode(.banner)
        var reply = NotificationClassifier.makeNotification(
            recId: 2, title: "ConfidentialThread", subtitle: nil, body: "ConfidentialReply",
            deliveredDate: h.clock.now(), isTest: false, channelId: "1234", rule: h.settings.load().mentionRule
        )
        reply.thread = ThreadIdentity(channelId: "1234", parentRoom: item.title, topic: reply.title)
        reply.channelSeq = 42
        h.coordinator.handleScreenLocked()
        h.coordinator.applyEffects([.showBanner(reply)])
        XCTAssertFalse(logger.messages.contains { $0.hasPrefix("[toast] level=info event=presented") })

        h.coordinator.handleScreenUnlocked()
        h.coordinator.handleWatcherEvent(.notifications([reply]))
        h.coordinator.applyEffects([.showBanner(reply)])
        let presentations = logger.messages.filter { $0.hasPrefix("[toast] level=info event=presented") }
        XCTAssertEqual(presentations.count, 1)
        XCTAssertTrue(presentations.first?.contains("seq=42 threadId=1234") == true)
        XCTAssertFalse(logger.messages.contains { $0.contains(item.title) || $0.contains(reply.title) || $0.contains(reply.body) })
    }

    func testStatusIconReportsWatcherReadFailureInsteadOfHealthyIdle() {
        let now = Date(timeIntervalSince1970: 0)
        let calendar = Calendar(identifier: .gregorian)
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        func icon(_ status: WatcherStatus) -> StatusIconViewState {
            StatusIconPresenter.build(
                settings: settings, watcherStatus: status, visibleCount: 0,
                visibleHighPriorityCount: 0, now: now, calendar: calendar
            )
        }

        let watching = icon(.watching(appId: 59, lastRecId: 10))
        XCTAssertEqual(watching.tooltip, "DoorayBoard (감시 중)")
        XCTAssertEqual(watching.symbolName, "bell")
        let denied = icon(.permissionDenied(rc: 14))
        XCTAssertEqual(denied.tooltip, "DoorayBoard (전체 디스크 접근 권한 필요)")
        XCTAssertEqual(denied.badgeTint, .warning)

        let failed = icon(.error("SQLite rc=11: synthetic read failure"))
        XCTAssertTrue(failed.tooltip.contains("감시 오류"), "Actual tooltip: \(failed.tooltip)")
        XCTAssertFalse(failed.tooltip.contains("synthetic read failure"))
        XCTAssertEqual(failed.badgeTint, .warning)
    }

    func testStatusIconPermissionWarningRetainsPauseContext() {
        let now = Date(timeIntervalSince1970: 0)
        let calendar = FixedCalendar().calendar
        let manual = SettingsSnapshot(displayMode: .dedicatedBoard, isPaused: true)
        let focus = SettingsSnapshot(displayMode: .banner, syncWithMacOSFocus: true, isMacOSFocusActive: true)

        for (settings, visibleCount, pauseText) in [
            (manual, 2, "⏸ 일시정지됨 · 대화방 2개 · 도착 3건"),
            (focus, 0, "🌙 macOS 집중 모드 · 도착 3건"),
        ] {
            let icon = StatusIconPresenter.build(
                settings: settings, watcherStatus: .permissionDenied(rc: 14), visibleCount: visibleCount,
                visibleHighPriorityCount: 0, pausedArrivalCount: 3, now: now, calendar: calendar,
                availableUpdateVersion: "2.0.0"
            )
            XCTAssertEqual(icon.symbolName, "exclamationmark.triangle")
            XCTAssertEqual(icon.badgeTint, .warning)
            XCTAssertEqual(icon.tooltip, "DoorayBoard (전체 디스크 접근 권한 필요 · \(pauseText))\n새 버전 v2.0.0 사용 가능")
        }
    }

    func testStatusIconPresenterMatrix() {
        let cal = FixedCalendar().calendar
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10, minute: 0))!

        // 1. Active idle -> "bell"
        let idle = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 0,
            visibleHighPriorityCount: 0,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(idle.symbolName, "bell")
        XCTAssertEqual(idle.countTitle, "")
        XCTAssertEqual(idle.tooltip, "DoorayBoard (감시 중)")

        // 2. Active rooms + P1 -> "bell.badge.fill" vs non-P1 -> "bell.badge"
        let boardActive = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 3,
            visibleHighPriorityCount: 1,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(boardActive.symbolName, "bell.badge.fill")
        XCTAssertEqual(boardActive.countTitle, " 3")
        XCTAssertEqual(boardActive.tooltip, "DoorayBoard (대화방 3개 · 중요 1건)")

        let bannerActive = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .banner),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 2,
            visibleHighPriorityCount: 0,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(bannerActive.symbolName, "bell.badge")
        XCTAssertEqual(bannerActive.tooltip, "DoorayBoard (미확인 2건)")

        // 3. Hidden board with and without rooms
        let hiddenEmpty = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, isBoardHidden: true),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 0,
            visibleHighPriorityCount: 0,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(hiddenEmpty.symbolName, "eye.slash")
        XCTAssertEqual(hiddenEmpty.countTitle, "")
        XCTAssertEqual(hiddenEmpty.tooltip, "DoorayBoard (보드 숨김)")

        let hiddenWithRooms = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, isBoardHidden: true),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 2,
            visibleHighPriorityCount: 1,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(hiddenWithRooms.symbolName, "eye.slash")
        XCTAssertEqual(hiddenWithRooms.countTitle, " 2")
        XCTAssertEqual(hiddenWithRooms.tooltip, "DoorayBoard (보드 숨김 · 대기 중 대화방 2개)")

        // 4. Permission denied
        let denied = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            watcherStatus: .permissionDenied(rc: 14),
            visibleCount: 0,
            visibleHighPriorityCount: 0,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(denied.symbolName, "exclamationmark.triangle")
        XCTAssertEqual(denied.tooltip, "DoorayBoard (전체 디스크 접근 권한 필요)")

        // 5. Manual pause -> bell.slash
        let manualPause = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, isPaused: true),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 1,
            visibleHighPriorityCount: 0,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(manualPause.symbolName, "bell.slash")
        XCTAssertEqual(manualPause.countTitle, " 1")
        XCTAssertTrue(manualPause.tooltip.contains("대화방 1개"))

        // 6. Focus sync / quiet hours -> moon.zzz
        let focusPause = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, syncWithMacOSFocus: true, isMacOSFocusActive: true),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 0,
            visibleHighPriorityCount: 0,
            now: now,
            calendar: cal
        )
        XCTAssertEqual(focusPause.symbolName, "moon.zzz")

        // 7. Paused catch-up count is surfaced in status tooltip
        let pausedWithArrivals = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, isPaused: true),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 0,
            visibleHighPriorityCount: 0,
            pausedArrivalCount: 3,
            now: now,
            calendar: cal
        )
        XCTAssertTrue(pausedWithArrivals.tooltip.contains("도착 3건"))

        // 8. Update availability tooltip badge
        let withUpdate = StatusIconPresenter.build(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            watcherStatus: .watching(appId: 59, lastRecId: 10),
            visibleCount: 0,
            visibleHighPriorityCount: 0,
            now: now,
            calendar: cal,
            availableUpdateVersion: "1.12.0"
        )
        XCTAssertTrue(withUpdate.tooltip.contains("새 버전 v1.12.0 사용 가능"))
    }

    func testSelectFontScalePercentNormalizesPersistsAndSkipsRedundantRebuilds() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let dm = NotificationClassifier.makeNotification(
            recId: 1,
            title: "이디자인",
            subtitle: nil,
            body: "확인 부탁해요",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "1001",
            rule: h.settings.load().mentionRule
        )
        h.coordinator.applyEffects(h.engine.showBatch([dm], bypassFilter: false))
        let card = try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first)
        let rebuildsBefore = card.contentRebuildCountForTesting

        h.coordinator.selectFontScalePercent(147)
        XCTAssertEqual(h.settings.load().fontScalePercent, 145)
        XCTAssertEqual(card.contentRebuildCountForTesting, rebuildsBefore + 1, "the board re-renders at the new size")

        h.coordinator.selectFontScalePercent(146)
        XCTAssertEqual(card.contentRebuildCountForTesting, rebuildsBefore + 1, "a value that snaps to the current percent changes nothing")

        h.coordinator.selectFontScalePercent(10)
        XCTAssertEqual(h.settings.load().fontScalePercent, FontScale.minPercent)
    }

    func testLateChannelMappingRegroupsExistingBannerPanels() throws {
        for mappedID in ["6001", "6002"] {
            let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner))
            defer { h.overlay.stop() }

            let older = DoorayNotification(
                recId: 1, title: "Old room name", subtitle: nil, body: "Review starts after lunch",
                deliveredDate: h.clock.now(), isTest: false
            )
            let newer = DoorayNotification(
                recId: 2, title: "New room name", subtitle: nil, body: "Bring the latest draft",
                deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false, channelId: "6001"
            )
            h.coordinator.handleWatcherEvent(.notifications([older]))
            h.coordinator.handleWatcherEvent(.notifications([newer]))
            XCTAssertEqual(h.engine.visibleCount, 2)
            XCTAssertEqual(h.overlay.activeBannerCount, 2)

            h.coordinator.handleReadSyncEvent(.channelMappingDiscovered(title: older.title, channelId: mappedID))
            let sameRoom = mappedID == newer.channelId
            XCTAssertEqual(h.engine.visibleCount, sameRoom ? 1 : 2)
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == newer.id })
            XCTAssertEqual(panel.groupedNotifications.map(\.recId), sameRoom ? [1, 2] : [2])
            XCTAssertEqual(h.overlay.activeBannerCount, sameRoom ? 1 : 2)

            let dismiss = try XCTUnwrap(panel.onDismissRequested)
            dismiss(panel)
            XCTAssertEqual(h.overlay.activeBannerCount, sameRoom ? 0 : 1)
        }
    }

    func testDisplayReconnectAppliesDurationToSplitBanner() throws {
        for (split, manual) in [(true, false), (false, true), (true, true)] {
            let rect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
            let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: rect,
                                            visibleFrame: rect, isPrimary: true)
            var connected = true
            var uptime: TimeInterval = 0
            let resolver = FakeRoomFeed()
            let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 6),
                                displaysProvider: { connected ? [display] : [] },
                                bannerUptimeProvider: { uptime }, roomFeed: resolver)
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            h.readSyncWatcher.ownsTitleMappingCache = true
            h.readSyncWatcher.routingAccountGeneration = 7

            let title = "Weekly Updates | Schedule"
            func note(_ id: Int64, _ body: String) -> DoorayNotification {
                var item = NotificationClassifier.makeNotification(
                    recId: id, title: title, subtitle: nil, body: body, deliveredDate: h.clock.now(),
                    isTest: false, rule: h.settings.load().mentionRule
                )
                item.tenantHost = "example.dooray.com"
                item.roomReadAccountGeneration = 7
                return item
            }
            let first = note(1, "Alex: Schedule posted")
            let second = note(2, "Blair: Notes published")
            h.readSyncWatcher.titleToChannelId[title] = "101"
            h.coordinator.handleWatcherEvent(.notifications([first, second]))
            XCTAssertEqual(resolver.asked, [first.id, second.id])
            let unverified = h.overlay.activeBannerPanelsForTesting
            XCTAssertEqual(Set(unverified.map { $0.groupedNotifications.map(\.id) }), Set([[first.id], [second.id]]))
            XCTAssertTrue(unverified.allSatisfy { $0.notification.channelId == nil })

            func serverCopy(_ receipt: DoorayNotification, room: String, seq: Int64,
                            thread: ThreadIdentity? = nil) -> DoorayNotification {
                var result = NotificationClassifier.makeNotification(
                    recId: 0, title: title, subtitle: nil, body: receipt.cleanBody, deliveredDate: receipt.deliveredDate,
                    isTest: false, channelId: room, rule: h.settings.load().mentionRule,
                    explicitSender: receipt.sender, inferSenderFromBody: false, thread: thread, channelSeq: seq
                )
                result.tenantHost = receipt.tenantHost
                result.roomReadAccountGeneration = receipt.roomReadAccountGeneration
                return result
            }
            for (index, receipt) in [first, second].enumerated() {
                let reply = serverCopy(receipt, room: "101", seq: Int64(index + 1))
                XCTAssertTrue(receipt.matchesDelivery(of: reply))
                resolver.onResolved?(reply, receipt.id)
            }
            XCTAssertEqual(h.overlay.activeBannerCount, 1)
            let original = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
            XCTAssertEqual(Set(original.groupedNotifications.map(\.id)), [first.id, second.id])
            XCTAssertEqual(original.groupedNotifications.map(\.channelId), ["101", "101"])
            XCTAssertFalse(original.groupedNotifications.contains(where: \.channelIdInferredFromTitle))
            XCTAssertTrue(original.isVisible)
            XCTAssertTrue(original.hasDismissTimerForTesting)

            uptime += 2
            connected = false
            h.overlay.relayoutIfNeeded()
            XCTAssertFalse(original.isVisible)
            XCTAssertFalse(original.hasDismissTimerForTesting)
            XCTAssertEqual(original.progressRemainingFractionForTesting, 2.0 / 3, accuracy: 0.001)

            // Another same-title room doesn't undo a verified group.
            h.readSyncWatcher.titleToChannelId.removeValue(forKey: title)
            h.readSyncWatcher.ambiguousTitles.insert(title)
            h.coordinator.handleReadSyncEvent(.channelMappingDiscovered(
                title: title, channelId: "303", tenantHost: first.tenantHost,
                accountGeneration: first.roomReadAccountGeneration
            ))
            XCTAssertEqual(h.engine.visibleCount, 1)
            XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === original)

            if split {
                // The thread watcher still holds the original OS samples, independent of room correlation.
                let thread = ThreadIdentity(channelId: "202", parentRoom: "Weekly Updates", topic: "Schedule")
                let reply = serverCopy(second, room: "202", seq: 10, thread: thread)
                let samples = [first, second]
                let match = try XCTUnwrap(reply.matchingDeliveryIndex(in: samples, batch: [reply]))
                XCTAssertEqual(samples[match].id, second.id)
                h.threadReplyWatcher.onDeliveryMatched?(reply, samples[match].id)
            }
            let panels = h.overlay.activeBannerPanelsForTesting
            XCTAssertEqual(h.engine.visibleCount, split ? 2 : 1)
            XCTAssertEqual(Set(panels.flatMap(\.groupedNotifications).map(\.id)), [first.id, second.id])
            let inherited = split ? try XCTUnwrap(panels.first { $0 !== original }) : nil
            if let inherited {
                XCTAssertTrue(inherited.awaitingPresentation)
                XCTAssertEqual(inherited.groupedNotifications.map(\.id), [first.id])
                XCTAssertEqual(original.notification.thread?.channelId, "202")
                XCTAssertEqual(inherited.progressRemainingFractionForTesting, 2.0 / 3, accuracy: 0.001)
            }
            XCTAssertTrue(panels.allSatisfy { !$0.isVisible && !$0.hasDismissTimerForTesting })

            if manual { h.coordinator.selectDuration(0) }
            uptime += 60
            connected = true
            h.overlay.relayoutIfNeeded()
            for panel in panels {
                let context = "split: \(split), manual: \(manual), record: \(panel.notification.recId)"
                XCTAssertFalse(panel.awaitingPresentation, context)
                XCTAssertTrue(panel.isVisible, context)
                XCTAssertEqual(panel.hasDismissTimerForTesting, !manual, context)
                XCTAssertEqual(panel.isProgressBarVisibleForTesting, !manual, context)
                if !manual {
                    XCTAssertEqual(panel.progressRemainingFractionForTesting, 2.0 / 3, accuracy: 0.001, context)
                }
            }
        }
    }

    func testStartupFocusProtectsDeliveryBeforeCallback() {
        for syncEnabled in [true, false] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: syncEnabled
            ))
            defer { h.overlay.stop() }
            h.focusWatcher.focusAtStartup = true
            h.coordinator.initializeFocusState()

            // The first delivery need not wait for the observer's asynchronous callback.
            h.coordinator.handleWatcherEvent(.notifications([bannerNote(1, "Fresh", room: "101")]))
            XCTAssertEqual(h.overlay.activeBannerCount, syncEnabled ? 0 : 1)
            XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, syncEnabled ? 1 : 0)
        }
    }

    func testEnablingFocusSyncQueuesDeliveryAheadOfWatcherCallback() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assertions = directory.appendingPathComponent("Assertions.json")
        try Data(#"{"data":[{"storeAssertionRecords":[{}]}]}"#.utf8).write(to: assertions)

        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0),
                            makeFocusWatcher: { clock in
            FocusModeWatcher(dndDirPath: directory.path, assertionsPath: assertions.path,
                             clock: clock, scheduler: InlineScheduler())
        })
        defer {
            h.coordinator.focusWatcher.stop()
            h.overlay.stop()
        }
        h.coordinator.initializeFocusState()
        let deliver = try XCTUnwrap(h.watcher.onEvent)
        let reportFocus = try XCTUnwrap(h.coordinator.focusWatcher.onFocusStateChanged)
        let toggleFocusSync = h.coordinator.buildSettingsWindowCallbacks().onToggleFocusSync
        let queued = bannerNote(1, "Queued before enabling sync", room: "101")
        let optedOut = bannerNote(2, "Delivered after disabling sync", room: "102")

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                // An older inactive observation may precede the fresh active callback.
                reportFocus(false)
                deliver(.notifications([queued]))
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
                XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)

                toggleFocusSync()
                // A late active notification cannot re-enable an opted-out pause.
                reportFocus(true)
                deliver(.notifications([optedOut]))
                XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [optedOut.id])
                XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)
                continuation.resume()
            }
            toggleFocusSync()
        }
    }

    func testFocusReactivationWhileMainIsBlockedExpiresOnlyThePreviousOverride() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assertions = directory.appendingPathComponent("Assertions.json")
        let active = Data(#"{"data":[{"storeAssertionRecords":[{}]}]}"#.utf8)
        let inactive = Data(#"{"data":[]}"#.utf8)

        for resumesAgain in [false, true] {
            try active.write(to: assertions)
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: true
            ), makeFocusWatcher: { clock in
                FocusModeWatcher(dndDirPath: directory.path, assertionsPath: assertions.path,
                                 clock: clock, scheduler: InlineScheduler())
            })
            defer {
                h.coordinator.focusWatcher.stop()
                h.overlay.stop()
            }
            h.coordinator.initializeFocusState()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            h.coordinator.resumePause()
            let previousOverride = try XCTUnwrap(h.settings.load().focusSyncOverrideUntil)
            XCTAssertFalse(h.coordinator.lastEffectivePauseState)

            let deliver = try XCTUnwrap(h.watcher.onEvent)
            let note = bannerNote(1, "Arrived in the next Focus session", room: "101")
            var publishedFocusStates: [Bool] = []
            h.coordinator.onStatusIconNeedsUpdate = {
                publishedFocusStates.append(h.settings.load().isMacOSFocusActive)
            }

            try inactive.write(to: assertions)
            XCTAssertFalse(h.coordinator.focusWatcher.refreshFocusState())
            // No suspension until both observations have been made, but deliver between their callbacks.
            DispatchQueue.main.async { deliver(.notifications([note])) }
            try active.write(to: assertions)
            XCTAssertTrue(h.coordinator.focusWatcher.refreshFocusState())
            if resumesAgain {
                h.clock.current = h.clock.now().addingTimeInterval(1)
                h.coordinator.resumePause()
            }
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }

            XCTAssertFalse(publishedFocusStates.isEmpty)
            XCTAssertTrue(publishedFocusStates.allSatisfy { $0 }, "Do not present obsolete inactive Focus")
            XCTAssertTrue(h.settings.load().isMacOSFocusActive)
            XCTAssertEqual(h.coordinator.lastEffectivePauseState, !resumesAgain)
            if resumesAgain {
                XCTAssertGreaterThan(try XCTUnwrap(h.settings.load().focusSyncOverrideUntil), previousOverride)
                XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id])
                XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 0)
            } else {
                XCTAssertNil(h.settings.load().focusSyncOverrideUntil)
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
                XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)
            }
        }
    }

    func testClockJumpPastTimedFocusExpiryResumesBannerDelivery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let assertions = directory.appendingPathComponent("Assertions.json")
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let end = start.addingTimeInterval(10)
        let endRef = end.timeIntervalSinceReferenceDate
        try Data(#"{"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\#(endRef)}}]}]}"#.utf8)
            .write(to: assertions)

        let h = makeHarness(now: start, initialSettings: SettingsSnapshot(
            displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: true
        ), makeFocusWatcher: { clock in
            // Only the wall clock changes; the original expiry callback has not fired.
            FocusModeWatcher(dndDirPath: directory.path, assertionsPath: assertions.path,
                             clock: clock, scheduler: InlineScheduler())
        })
        defer {
            h.coordinator.focusWatcher.stop()
            h.overlay.stop()
        }
        h.coordinator.initializeFocusState()
        XCTAssertTrue(h.settings.load().isMacOSFocusActive)

        h.clock.current = end.addingTimeInterval(-1)
        h.coordinator.handleClockChanged()
        XCTAssertTrue(h.settings.load().isMacOSFocusActive, "Focus is still active before its end date")

        // No file changes, wake events, expiry callbacks, or event-loop yields.
        h.clock.current = end.addingTimeInterval(1)
        h.coordinator.handleClockChanged()
        XCTAssertFalse(h.settings.load().isMacOSFocusActive, "The clock change crossed the Focus end date")
        let note = bannerNote(1, "Arrived after timed Focus", room: "101")
        h.coordinator.handleWatcherEvent(.notifications([note]))
        XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id])
    }

    func testWakeKeepsDueSnoozeQueuedWhenFocusChangesDuringSleep() {
        for (startsFocused, focusActive, reportBeforeWake, syncEnabled) in [
            (false, false, false, true), (true, false, false, true), (false, true, true, true),
            (false, true, false, false), (false, true, false, true)
        ] {
            let scenario = "initial focus=\(startsFocused), wake focus=\(focusActive), reported before wake=\(reportBeforeWake), sync=\(syncEnabled)"
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: syncEnabled
            ))
            defer { h.overlay.stop() }
            h.coordinator.initializeFocusState()
            let checksBeforeWake = h.focusWatcher.checkNowCount
            let note = bannerNote(1, "Review after sleep", room: "101")
            h.coordinator.handleWatcherEvent(.notifications([note]))
            h.coordinator.applyEffects(h.engine.snoozeCard(cardId: note.id, duration: 60))
            if startsFocused { h.focusWatcher.publishFocusState(true) }
            h.coordinator.handleDisplaySleeping()
            h.clock.current = h.clock.now().addingTimeInterval(61)
            XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 1, scenario)
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, scenario)

            if reportBeforeWake {
                h.focusWatcher.publishFocusState(focusActive)
            } else {
                h.focusWatcher.focusOnNextCheck = focusActive
            }
            h.coordinator.handleDisplayOrSystemWake()
            XCTAssertEqual(h.focusWatcher.checkNowCount - checksBeforeWake, syncEnabled ? 1 : 0, scenario)

            let paused = focusActive && syncEnabled
            XCTAssertEqual(h.engine.snapshot.snoozedCards.count, paused ? 1 : 0, scenario)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), paused ? [] : [note.id], scenario)
            if paused {
                // A callback from an older snapshot must not undo the wake check.
                h.focusWatcher.onFocusStateChanged?(false)
                XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 1, scenario)
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, scenario)
            }
            if !reportBeforeWake { h.focusWatcher.publishFocusState(focusActive) }
            if paused { h.focusWatcher.publishFocusState(false) }
            XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty, scenario)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id], scenario)
        }
    }

    func testScheduledSnoozeWaitsForFocusEvenWhenCallbackIsHeld() throws {
        for (active, syncEnabled, focusOverride) in [
            (true, true, false), (false, true, false), (true, false, false), (true, true, true)
        ] {
            let context = "focus=\(active), sync=\(syncEnabled), override=\(focusOverride)"
            let scheduler = CapturedSnoozeScheduler()
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: syncEnabled
            ), scheduler: scheduler)
            defer { h.overlay.stop() }
            h.coordinator.initializeFocusState()
            let note = bannerNote(1, "Scheduled review", room: "101")
            h.coordinator.handleWatcherEvent(.notifications([note]))
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id], context)
            h.coordinator.applyEffects(h.engine.snoozeCard(cardId: note.id, duration: 60))
            let wake = try XCTUnwrap(scheduler.wakes.last)
            let deferred = h.engine.snapshot.snoozedCards
            XCTAssertEqual(deferred.count, 1, context)
            XCTAssertEqual(wake.delay, 60, context)
            h.clock.current = h.clock.now().addingTimeInterval(wake.delay)
            let overrideUntil = h.clock.now().addingTimeInterval(300)
            h.settings.update {
                $0.quietHoursOverrideUntil = overrideUntil
                if focusOverride { $0.focusSyncOverrideUntil = overrideUntil }
            }
            h.focusWatcher.publishFocusState(active, notify: false)
            XCTAssertFalse(h.settings.load().isMacOSFocusActive, context)
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, context)

            wake.fire()

            let paused = active && syncEnabled && !focusOverride
            XCTAssertEqual(h.settings.load().isMacOSFocusActive, active && syncEnabled, context)
            XCTAssertEqual(h.engine.snapshot.snoozedCards.map(\.id), paused ? deferred.map(\.id) : [], context)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), paused ? [] : [note.id], context)
            XCTAssertEqual(h.settings.load().quietHoursOverrideUntil, overrideUntil, context)
            XCTAssertEqual(h.settings.load().focusSyncOverrideUntil, focusOverride ? overrideUntil : nil, context)
            h.focusWatcher.deliverFocusCallback()
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), paused ? [] : [note.id], context)
            let alreadyPresented = h.overlay.activeBannerPanelsForTesting.first
            h.focusWatcher.publishFocusState(false)
            XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty, context)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id], context)
            if !paused { XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === alreadyPresented, context) }
            XCTAssertEqual(scheduler.wakes.count, 1, context)
            XCTAssertEqual(h.settings.load().quietHoursOverrideUntil, overrideUntil, context)
        }
    }

    func testMaintenanceAndPauseExpiryWaitForPendingFocusBeforeWakingSnoozes() {
        for maintenance in [true, false] {
            let context = maintenance ? "maintenance" : "pause timer"
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: true
            ))
            defer { h.overlay.stop() }
            h.coordinator.initializeFocusState()
            let note = bannerNote(1, "Review after pause", room: "101")
            h.coordinator.handleWatcherEvent(.notifications([note]))
            h.coordinator.applyEffects(h.engine.snoozeCard(cardId: note.id, duration: 60))
            h.coordinator.pause(minutes: 1)
            h.clock.current = h.clock.now().addingTimeInterval(61)
            h.focusWatcher.publishFocusState(true, notify: false)

            if maintenance { h.coordinator.handleAutoExpireTick() }
            else { h.coordinator.handlePauseStateTransition() }

            XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 1, context)
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, context)
            h.focusWatcher.deliverFocusCallback()
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, context)
            h.focusWatcher.publishFocusState(false)
            XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty, context)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id], context)
        }
    }

    func testCapacityRecoveryWaitsForObservedFocusBeforeCallback() throws {
        enum Trigger: CaseIterable {
            case remoteClear, visibleClear, bannerDismissal, bannerActivation, keywordFilter, roomRead
        }

        for trigger in Trigger.allCases {
            for (sync, override) in [(true, false), (false, false), (true, true)] {
                let context = "\(trigger), sync=\(sync), override=\(override)"
                let scheduler = CapturedSnoozeScheduler()
                let h = makeHarness(initialSettings: SettingsSnapshot(
                    displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: sync
                ), scheduler: scheduler)
                defer { h.overlay.stop() }
                h.coordinator.initializeFocusState()
                let due = NotificationClassifier.makeNotification(
                    recId: 1, title: "Grafana Alerts", subtitle: nil, body: "Grafana: [FIRING:1] Alert",
                    deliveredDate: h.clock.now(), isTest: false, channelId: "101", rule: MentionRule()
                )
                XCTAssertEqual(due.priority, .bot, context)
                h.coordinator.handleWatcherEvent(.notifications([due]))
                h.overlay.onCardSnooze?(due.id, .after(60))
                let pending = h.engine.snapshot.snoozedCards
                XCTAssertEqual(pending.count, 1, context)

                let blockers = (2...5).map { bannerNote(Int64($0), "Capacity blocker \($0)", room: "\($0)") }
                h.coordinator.handleWatcherEvent(.notifications(blockers))
                h.clock.current = h.clock.now().addingTimeInterval(61)
                try XCTUnwrap(scheduler.wakes.last).fire()
                XCTAssertEqual(h.engine.snapshot.snoozedCards, pending, context)
                XCTAssertEqual(h.overlay.presentedBannerDeliveries.count, 4, context)

                let until = h.clock.now().addingTimeInterval(300)
                h.settings.update {
                    $0.quietHoursOverrideUntil = until
                    if override { $0.focusSyncOverrideUntil = until }
                }
                h.focusWatcher.publishFocusState(true, notify: false)
                XCTAssertFalse(h.settings.load().isMacOSFocusActive, context)
                let removed = blockers[0]
                switch trigger {
                case .remoteClear: h.coordinator.handleClearCommand()
                case .visibleClear: h.coordinator.dismissVisible()
                case .bannerDismissal:
                    let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == removed.id })
                    try XCTUnwrap(panel.onDismissRequested)(panel)
                case .bannerActivation:
                    try XCTUnwrap(h.overlay.onBannerActivationSucceeded)(removed.id)
                case .keywordFilter: h.coordinator.updateMutedKeywords([removed.body])
                case .roomRead:
                    h.coordinator.handleReadSyncEvent(.channelRead(
                        channelId: "2", knownTitles: [removed.title], observedAt: h.clock.now()
                    ))
                }

                let blocked = sync && !override
                let presented = h.overlay.presentedBannerDeliveries.map(\.id)
                XCTAssertFalse(presented.contains(removed.id), context)
                XCTAssertEqual(presented.filter { $0 == due.id }.count, blocked ? 0 : 1, context)
                XCTAssertEqual(h.engine.snapshot.snoozedCards, blocked ? pending : [], context)
                XCTAssertEqual(h.settings.load().quietHoursOverrideUntil, until, context)
                XCTAssertEqual(h.settings.load().focusSyncOverrideUntil, override ? until : nil, context)
                h.focusWatcher.deliverFocusCallback()
                XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), presented, context)
                h.focusWatcher.publishFocusState(false)
                XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty, context)
                XCTAssertEqual(h.overlay.presentedBannerDeliveries.filter { $0.id == due.id }.count, 1, context)
            }
        }
    }

    func testExpirySettingWaitsForObservedFocusButExplicitWakeStillWorks() throws {
        let scheduler = CapturedSnoozeScheduler()
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, syncWithMacOSFocus: true, autoExpireOption: .off
        ), scheduler: scheduler)
        defer { h.overlay.stop() }
        h.coordinator.initializeFocusState()
        let due = NotificationClassifier.makeNotification(
            recId: 1, title: "Grafana Alerts", subtitle: nil, body: "Grafana: [FIRING:1] Alert",
            deliveredDate: h.clock.now(), isTest: false, channelId: "101", rule: MentionRule()
        )
        h.coordinator.handleWatcherEvent(.notifications([due]))
        let dueCard = try XCTUnwrap(h.engine.snapshot.cards.first)
        try XCTUnwrap(h.overlay.onCardSnooze)(dueCard.id, .after(60))
        let blockers = (2...31).map { bannerNote(Int64($0), "Capacity blocker \($0)", room: "\($0)") }
        h.coordinator.handleWatcherEvent(.notifications(blockers))
        XCTAssertEqual(h.engine.snapshot.cards.count, 30)
        h.clock.current = h.clock.now().addingTimeInterval(AutoExpireOption.minutes30.seconds + 60)
        try XCTUnwrap(scheduler.wakes.last).fire()
        let pending = h.engine.snapshot.snoozedCards
        XCTAssertEqual(pending.count, 1)
        h.focusWatcher.publishFocusState(true, notify: false)

        h.coordinator.selectAutoExpire(.minutes30)

        XCTAssertEqual(h.engine.snapshot.snoozedCards, pending)
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        h.coordinator.wakeSnoozed(cardId: try XCTUnwrap(pending.first?.id))
        XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty)
        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [due.id])
    }

    func testUnlockKeepsDueSnoozeQueuedWhenFocusActivationIsPending() {
        for (focusActive, syncEnabled) in [(true, true), (false, true), (true, false)] {
            let scenario = "unlock focus=\(focusActive), sync=\(syncEnabled)"
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, syncWithMacOSFocus: syncEnabled
            ))
            defer { h.overlay.stop() }
            h.coordinator.initializeFocusState()
            let checksBeforeUnlock = h.focusWatcher.checkNowCount
            let note = bannerNote(1, "Review after unlocking", room: "101")
            h.coordinator.handleWatcherEvent(.notifications([note]))
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id], scenario)
            h.coordinator.applyEffects(h.engine.snoozeCard(cardId: note.id, duration: 60))
            h.coordinator.handleScreenLocked()
            h.clock.current = h.clock.now().addingTimeInterval(61)
            XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 1, scenario)
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, scenario)
            h.focusWatcher.focusOnNextCheck = focusActive

            h.coordinator.handleScreenUnlocked()

            let paused = focusActive && syncEnabled
            XCTAssertFalse(h.engine.snapshot.isScreenLocked, scenario)
            XCTAssertEqual(h.focusWatcher.checkNowCount - checksBeforeUnlock, syncEnabled ? 1 : 0, scenario)
            XCTAssertEqual(h.engine.snapshot.snoozedCards.count, paused ? 1 : 0, scenario)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), paused ? [] : [note.id], scenario)
            if paused {
                h.focusWatcher.publishFocusState(true)
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, scenario)
            }
            h.focusWatcher.publishFocusState(false)
            XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty, scenario)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id], scenario)
        }
    }

    func testServerMentionCorrelatesWithBannerReceiptReceivedAfterLock() throws {
        for allReadBeforeCorrelation in [false, true] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, filterMode: .dmAndMentionOnly, mentionKeywords: ["@담당"],
                toastDuration: 0, playSoundOnHighPriority: true
            ))
            defer { h.overlay.stop() }
            let rule = h.settings.load().mentionRule
            let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
            let first = NotificationClassifier.makeNotification(
                recId: 1, title: "Example | Topic", subtitle: nil, body: "@담당 이전 답글",
                deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
                rule: rule, explicitSender: "Sender", inferSenderFromBody: false, thread: thread
            )
            h.watcher.onEvent?(.notifications([first]))
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [first.id])
            h.coordinator.applyEffects(h.engine.snoozeCard(cardId: first.id, duration: 60))
            let original = try XCTUnwrap(h.engine.snapshot.snoozedCards.first)
            let soundCount = h.workspace.soundCount
            h.coordinator.handleScreenLocked()

            h.clock.current = h.clock.now().addingTimeInterval(5)
            h.clock.elapsedTime += .seconds(5)
            let os = NotificationClassifier.makeNotification(
                recId: 2, title: first.title, subtitle: nil, body: "Sender: 사진을 보냈습니다.",
                deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId, rule: rule
            )
            let attachment = NotificationAttachment(title: "검토.png", text: "@담당 확인", titleLink: nil, colorHex: nil)
            let reply = NotificationClassifier.makeNotification(
                recId: 0, title: os.title, subtitle: nil, body: "[사진] 검토.png",
                deliveredDate: os.deliveredDate.addingTimeInterval(-0.2), isTest: false, channelId: thread.channelId,
                attachment: attachment, rule: rule, explicitSender: "Sender", inferSenderFromBody: false,
                thread: thread, channelLogId: "900", channelSeq: 3
            )
            XCTAssertEqual(os.priority, .group)
            XCTAssertEqual(reply.priority, .mention)
            h.watcher.onEvent?(.notifications([os]))
            XCTAssertEqual(h.threadReplyWatcher.deliveredOSNotifications.last?.id, os.id)
            XCTAssertEqual(h.engine.snapshot.snoozedCards, [original])
            if allReadBeforeCorrelation {
                h.readSyncWatcher.onEvent?(.allRead)
                XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty)
            }

            h.threadReplyWatcher.onDeliveryMatched?(reply, os.id)
            h.threadReplyWatcher.onDeliveryMatched?(reply, os.id)
            XCTAssertEqual(h.engine.visibleCount, 0)
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
            XCTAssertEqual(h.workspace.soundCount, soundCount)
            if allReadBeforeCorrelation {
                XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty)
            } else {
                let retained = try XCTUnwrap(h.engine.snapshot.snoozedCards.first)
                XCTAssertEqual(retained.id, original.id)
                XCTAssertEqual(retained.wakeAt, original.wakeAt)
                XCTAssertEqual(retained.card.messages.map(\.id), [os.id, first.id])
                XCTAssertEqual(retained.card.messages.first?.attachment, attachment)
            }

            h.coordinator.handleScreenUnlocked()
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
            h.clock.current = original.wakeAt
            h.coordinator.applyEffects(h.engine.wakeDueSnoozedCards())
            XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty)
            let expected: Set<UUID> = allReadBeforeCorrelation ? [] : [first.id, os.id]
            XCTAssertEqual(Set(h.overlay.presentedBannerDeliveries.map(\.id)), expected)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.count, expected.count)
            h.threadReplyWatcher.onDeliveryMatched?(reply, os.id)
            XCTAssertTrue(h.engine.wakeDueSnoozedCards().isEmpty)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.count, expected.count)
            XCTAssertEqual(h.workspace.soundCount, soundCount)
        }
    }

    func testInitiallyLockedBoardStaysHiddenUntilUnlock() {
        let h = makeHarness()
        defer { h.overlay.stop() }

        // No lock event is delivered to this instance: the session was already locked.
        h.coordinator.initializeScreenPresentation(isScreenLocked: true)
        XCTAssertNil(h.overlay.boardPanelForTesting)
        XCTAssertTrue(h.engine.snapshot.isScreenLocked)

        h.coordinator.handleScreenUnlocked()
        XCTAssertNotNil(h.overlay.boardPanelForTesting)
        XCTAssertFalse(h.engine.snapshot.isScreenLocked)
    }

    func testScreenLockAndUnlockSinglePassAndBannerModeGuard() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }

        let dm = NotificationClassifier.makeNotification(
            recId: 1,
            title: "이디자인",
            subtitle: nil,
            body: "확인 부탁해요",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "1001",
            rule: h.settings.load().mentionRule
        )
        h.coordinator.applyEffects(h.engine.showBatch([dm], bypassFilter: false))
        XCTAssertNotNil(h.overlay.boardPanelForTesting)
        XCTAssertEqual(try XCTUnwrap(h.overlay.boardPanelForTesting).cardViewsForTesting.count, 1)

        // Snooze card before lock, advance clock past wakeAt, then unlock
        let cardId = try XCTUnwrap(h.engine.snapshot.cards.first?.id)
        h.coordinator.applyEffects(h.engine.snoozeCard(cardId: cardId, duration: 120))
        XCTAssertEqual(try XCTUnwrap(h.overlay.boardPanelForTesting).cardViewsForTesting.count, 0)

        h.coordinator.handleScreenLocked()
        XCTAssertNil(h.overlay.boardPanelForTesting)
        XCTAssertTrue(h.engine.snapshot.isScreenLocked)

        h.clock.current = h.clock.now().addingTimeInterval(300)
        h.coordinator.handleScreenUnlocked()

        // Unlock wakes due snooze + renders once with woken card present
        XCTAssertFalse(h.engine.snapshot.isScreenLocked)
        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(board.cardViewsForTesting.count, 1)

        // Switching to banner mode, locking, and unlocking must NOT create a board panel
        h.coordinator.selectDisplayMode(.banner)
        XCTAssertNil(h.overlay.boardPanelForTesting)
        h.coordinator.handleScreenLocked()
        h.coordinator.handleScreenUnlocked()
        XCTAssertNil(h.overlay.boardPanelForTesting)
    }

    func testNilEnrichmentCleansUpPendingFilteredEntry() {
        let settings = SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .dmAndMentionOnly,
            mentionKeywords: ["@김개발"],
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1
        )
        let h = makeHarness(initialSettings: settings)
        defer { h.overlay.stop() }

        h.enricher.nextResult = nil
        let bot = NotificationClassifier.makeNotification(
            recId: 10,
            title: "Dooray! News",
            subtitle: nil,
            body: "Comment",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "2002",
            rule: settings.mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([bot]))
        XCTAssertEqual(h.enricher.enrichCalls.count, 1)

        // Flush DispatchQueue.main.async from enrich completion
        let flushExp = expectation(description: "main async enrich completion")
        DispatchQueue.main.async { flushExp.fulfill() }
        wait(for: [flushExp], timeout: 30)

        XCTAssertEqual(h.engine.visibleCount, 0)
        // Because nil completion routed an empty attachment to engine.applyAttachment,
        // pendingFilteredForEnrichment was cleaned up so a subsequent call does not promote it.
        let (appliedLater, _) = h.engine.applyAttachment(
            notificationId: bot.id,
            channelId: bot.channelId,
            attachment: NotificationAttachment(
                title: "늦은 첨부",
                text: "@김개발 멘션",
                titleLink: nil,
                colorHex: nil
            )
        )
        XCTAssertFalse(appliedLater)
        XCTAssertEqual(h.engine.visibleCount, 0)
    }

    func testRoomDismissalUndoAfterHotKeyClearRestoresNamedRoom() throws {
        try checkRoomDismissalUndoAfterHotKeyClear(useRoomToast: true, expectedRoom: "Room A")
    }

    func testRoomDismissalUndoAfterHotKeyClearViaGenericHotKeyRestoresLatestRoom() throws {
        try checkRoomDismissalUndoAfterHotKeyClear(useRoomToast: false, expectedRoom: "Room B")
    }

    private func checkRoomDismissalUndoAfterHotKeyClear(
        useRoomToast: Bool,
        expectedRoom: String
    ) throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        let rooms = [(1, "Room A"), (2, "Room B")].map { recId, title in
            NotificationClassifier.makeNotification(
                recId: Int64(recId),
                title: title,
                subtitle: nil,
                body: "\(title) discussion",
                deliveredDate: h.clock.now().addingTimeInterval(Double(recId)),
                isTest: false,
                channelId: "100\(recId)",
                rule: h.settings.load().mentionRule
            )
        }
        h.coordinator.handleWatcherEvent(.notifications(rooms))
        XCTAssertEqual(Set(h.engine.snapshot.cards.map(\.title)), ["Room A", "Room B"])

        func visibleUndoButton(in view: NSView) -> PillActionButton? {
            guard !view.isHidden else { return nil }
            if let button = view as? PillActionButton, button.title == "실행 취소",
               button.toolTip == "방금 확인 처리한 카드 복원" {
                return button
            }
            for subview in view.subviews {
                if let button = visibleUndoButton(in: subview) { return button }
            }
            return nil
        }

        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let cardA = try XCTUnwrap(panel.cardViewsForTesting.first { $0.displayedTitleTextForTesting == "Room A" })
        let close = try XCTUnwrap(cardA.actionButtonsForTesting.first {
            $0.toolTip == "두레이를 열지 않고 카드만 닫기"
        })
        XCTAssertTrue(close.accessibilityPerformPress())
        XCTAssertEqual(h.engine.snapshot.cards.map(\.title), ["Room B"])
        XCTAssertEqual(panel.undoToastMessageForTesting, "'Room A' 확인 처리했습니다")

        let hotKey = try XCTUnwrap(h.hotKeys.onAction)
        hotKey(.clearBoard)
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)

        if useRoomToast {
            XCTAssertEqual(panel.undoToastMessageForTesting, "'Room A' 확인 처리했습니다")
            let content = try XCTUnwrap(panel.contentView)
            let undo = try XCTUnwrap(visibleUndoButton(in: content))
            XCTAssertTrue(undo.accessibilityPerformPress())
        } else {
            hotKey(.undoDismissed)
        }
        XCTAssertEqual(h.engine.snapshot.cards.map(\.title), [expectedRoom])
    }

    func testQuickControlUndoRejectsRetainedTargetAfterAnotherClear() throws {
        for repaint in [false, true] {
            for pointer in [false, true] {
                let h = makeHarness()
                defer { h.overlay.stop() }
                let a = bannerNote(1, "First room", room: "41")
                let b = bannerNote(2, "Second room", room: "42")
                h.coordinator.handleWatcherEvent(.notifications([a]))
                let hotKey = try XCTUnwrap(h.hotKeys.onAction)
                hotKey(.clearBoard)
                let panel = QuickControlPanel(
                    callbacks: h.coordinator.buildQuickControlCallbacks(),
                    motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
                )
                func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
                panel.show(
                    anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state(),
                    visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
                )
                defer { panel.dismiss() }
                let old = try XCTUnwrap(panel.undoRecoveryButtonForTesting)
                XCTAssertEqual(old.accessibilityLabel(), a.title)
                func event(_ type: NSEvent.EventType, for button: PillActionButton) throws -> NSEvent {
                    try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil),
                        modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                    ))
                }
                if pointer {
                    panel.contentView?.layoutSubtreeIfNeeded()
                    XCTAssertFalse(old.bounds.isEmpty)
                    old.mouseDown(with: try event(.leftMouseDown, for: old))
                }
                h.coordinator.handleWatcherEvent(.notifications([b]))
                hotKey(.clearBoard)
                if repaint { panel.update(state: state()) }
                let before = h.engine.snapshot
                XCTAssertEqual(before.dismissedHistory.map(\.title), [b.title, a.title])
                if pointer {
                    old.mouseUp(with: try event(.leftMouseUp, for: old))
                } else {
                    XCTAssertFalse(old.accessibilityPerformPress())
                }
                XCTAssertEqual(h.engine.snapshot.cards, before.cards)
                XCTAssertEqual(h.engine.snapshot.dismissedHistory, before.dismissedHistory)
                panel.update(state: state())
                let fresh = try XCTUnwrap(panel.undoRecoveryButtonForTesting)
                XCTAssertEqual(fresh.accessibilityLabel(), b.title)
                if pointer {
                    panel.contentView?.layoutSubtreeIfNeeded()
                    XCTAssertFalse(fresh.bounds.isEmpty)
                    fresh.mouseDown(with: try event(.leftMouseDown, for: fresh))
                    fresh.mouseUp(with: try event(.leftMouseUp, for: fresh))
                } else {
                    XCTAssertTrue(fresh.accessibilityPerformPress())
                }
                XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [b.id])
                XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.title), [a.title])
            }
        }
    }

    func testQuickControlUndoSurvivesRepaintButNotPanelDismissal() throws {
        for closePanel in [false, true] {
            let h = makeHarness()
            defer { h.overlay.stop() }
            let a = bannerNote(1, "First room", room: "41")
            h.coordinator.handleWatcherEvent(.notifications([a]))
            try XCTUnwrap(h.hotKeys.onAction)(.clearBoard)
            let panel = QuickControlPanel(
                callbacks: h.coordinator.buildQuickControlCallbacks(),
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
            )
            func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
            let anchor = NSRect(x: -4000, y: -4240, width: 48, height: 24)
            let screen = NSRect(x: -5000, y: -5000, width: 1280, height: 800)
            panel.show(anchoredTo: anchor, state: state(), visibleFrameOverride: screen)
            defer { panel.dismiss() }
            let old = try XCTUnwrap(panel.undoRecoveryButtonForTesting)
            if closePanel {
                panel.dismiss()
                XCTAssertFalse(old.accessibilityPerformPress())
                XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
                panel.show(anchoredTo: anchor, state: state(), visibleFrameOverride: screen)
                XCTAssertFalse(old.accessibilityPerformPress(), "Reopening does not revive the old action")
                XCTAssertTrue(try XCTUnwrap(panel.undoRecoveryButtonForTesting).accessibilityPerformPress())
            } else {
                panel.simulateRecentDrawerToggleForTesting()
                XCTAssertFalse(old === panel.undoRecoveryButtonForTesting)
                XCTAssertTrue(old.accessibilityPerformPress())
            }
            XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [a.id])
        }
    }

    func testBoardBulkDismissUndoRestoresFromItsOwnClear() throws {
        enum Clear { case header, tickerButton, tickerMenu }
        func button(in view: NSView, matching predicate: (PillActionButton) -> Bool) -> PillActionButton? {
            guard !view.isHidden else { return nil }
            if let candidate = view as? PillActionButton, predicate(candidate) { return candidate }
            for child in view.subviews {
                if let match = button(in: child, matching: predicate) { return match }
            }
            return nil
        }

        for clear in [Clear.header, .tickerButton, .tickerMenu] {
            let h = makeHarness()
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            let human = bannerNote(1, "First room", room: "41")
            let bot = DoorayNotification(
                recId: 2, title: "Example Alerts", subtitle: nil, body: "Build finished", sender: "Example Bot",
                priority: .bot, deliveredDate: h.clock.now(), isTest: false, channelId: "42"
            )
            let target = clear == .header ? human : bot
            h.coordinator.handleWatcherEvent(.notifications(clear == .header ? [human] : [human, bot]))
            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            switch clear {
            case .header:
                let clearButton = try XCTUnwrap(button(in: panel.headerViewForTesting) { $0.title == "모두 지우기" })
                XCTAssertTrue(clearButton.accessibilityPerformPress())
            case .tickerButton:
                let ticker = try XCTUnwrap(panel.botTickerViewForTesting)
                let clearButton = try XCTUnwrap(button(in: ticker) { $0.toolTip == "봇/뉴스 알림 모두 비우기" })
                XCTAssertTrue(clearButton.accessibilityPerformPress())
            case .tickerMenu:
                let card = try XCTUnwrap(h.engine.snapshot.cards.first { $0.highestPriority == .bot })
                let menu = panel.botTickerMenuForTesting(for: [card])
                let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "봇/뉴스 알림 모두 비우기" })
                menu.dispatchEnabledItem(at: index)
            }

            XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.title), [target.title])
            let undo = try XCTUnwrap(button(in: try XCTUnwrap(panel.contentView)) { $0.title == "실행 취소" })
            let replacement = bannerNote(3, "Different room", room: "43")
            if clear == .header { h.coordinator.handleWatcherEvent(.notifications([replacement])) }
            try XCTUnwrap(h.hotKeys.onAction)(.clearBoard)
            let later = clear == .header ? replacement : human
            XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.title), [later.title, target.title])
            XCTAssertTrue(undo.accessibilityPerformPress())
            XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [target.id])
            XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.title), [later.title])
        }
    }

    func testHeldHeaderUndoDoesNotRestoreTheCardClearedDuringThePress() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        let a = bannerNote(1, "First room", room: "41")
        let b = bannerNote(2, "Second room", room: "42")
        h.coordinator.handleWatcherEvent(.notifications([a, b]))
        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let first = try XCTUnwrap(board.cardViewsForTesting.first { $0.displayedTitleTextForTesting == a.title })
        let close = try XCTUnwrap(first.actionButtonsForTesting.first {
            $0.toolTip == "두레이를 열지 않고 카드만 닫기"
        })
        XCTAssertTrue(close.accessibilityPerformPress())

        func undoButton(in view: NSView) -> PillActionButton? {
            if let button = view as? PillActionButton, button.toolTip?.hasSuffix("되돌리기") == true {
                return button
            }
            return view.subviews.lazy.compactMap(undoButton(in:)).first
        }
        let undo = try XCTUnwrap(undoButton(in: board.headerViewForTesting))
        XCTAssertEqual(undo.toolTip, "'\(a.title)' 되돌리기")
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            board.contentView?.layoutSubtreeIfNeeded()
            XCTAssertTrue(undo.window === board)
            XCTAssertFalse(undo.bounds.isEmpty)
            let center = undo.convert(NSPoint(x: undo.bounds.midX, y: undo.bounds.midY), to: nil)
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: center, modifierFlags: [], timestamp: 0, windowNumber: board.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        undo.mouseDown(with: try event(.leftMouseDown))
        try XCTUnwrap(h.hotKeys.onAction)(.clearBoard)
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.title), [b.title, a.title])
        XCTAssertEqual(undo.toolTip, "'\(b.title)' 되돌리기")
        undo.mouseUp(with: try event(.leftMouseUp))

        XCTAssertTrue(h.engine.snapshot.cards.isEmpty, "The release must not restore a replacement target")
        XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.title), [b.title, a.title])

        undo.mouseDown(with: try event(.leftMouseDown))
        undo.mouseUp(with: try event(.leftMouseUp))
        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [b.id])
        XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.title), [a.title])
    }

    func testHotKeyGatingAcrossScreenLockAndDisplayModes() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }

        let dm = NotificationClassifier.makeNotification(
            recId: 1,
            title: "이디자인",
            subtitle: nil,
            body: "DM 메시지",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "1001",
            rule: h.settings.load().mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([dm]))
        XCTAssertEqual(h.engine.visibleCount, 1)

        // While screen-locked, all hotkeys are ignored
        h.coordinator.handleScreenLocked()
        h.coordinator.handleHotKeyAction(.togglePause)
        XCTAssertFalse(h.settings.load().isPaused)
        h.coordinator.handleHotKeyAction(.openTopPriorityRoom)
        XCTAssertTrue(h.workspace.openedURLs.isEmpty)

        h.coordinator.handleScreenUnlocked()

        // In dedicatedBoard mode: toggleHideBoard and undoDismissed work
        h.coordinator.handleHotKeyAction(.toggleHideBoard)
        XCTAssertTrue(h.settings.load().isBoardHidden)
        h.coordinator.handleHotKeyAction(.toggleHideBoard)
        XCTAssertFalse(h.settings.load().isBoardHidden)

        let cardId = try XCTUnwrap(h.engine.snapshot.cards.first?.id)
        h.coordinator.applyEffects(h.engine.dismissCard(cardId: cardId))
        XCTAssertEqual(h.engine.visibleCount, 0)
        h.coordinator.handleHotKeyAction(.undoDismissed)
        XCTAssertEqual(h.engine.visibleCount, 1)

        // togglePause and openTopPriorityRoom work
        h.coordinator.handleHotKeyAction(.togglePause)
        XCTAssertTrue(h.settings.load().isPaused)
        h.coordinator.handleHotKeyAction(.togglePause)
        XCTAssertFalse(h.settings.load().isPaused)

        h.coordinator.handleHotKeyAction(.openTopPriorityRoom)
        XCTAssertEqual(h.workspace.openedURLs.count, 1)

        // In banner mode: toggleHideBoard switches back to dedicatedBoard; undoDismissed recalls a banner even if board dismissedHistory is non-empty
        h.coordinator.applyEffects(h.engine.dismissCard(cardId: cardId))
        XCTAssertFalse(h.engine.snapshot.dismissedHistory.isEmpty)

        h.coordinator.selectDisplayMode(.banner)
        XCTAssertEqual(h.settings.load().displayMode, .banner)

        // Pressing Ctrl+Opt+Cmd+B in banner mode switches to dedicatedBoard
        h.coordinator.handleHotKeyAction(.toggleHideBoard)
        XCTAssertEqual(h.settings.load().displayMode, .dedicatedBoard)
        XCTAssertFalse(h.settings.load().isBoardHidden)

        // Switch back to banner mode and verify undoDismissed recalls a banner (not dead board restore)
        h.coordinator.selectDisplayMode(.banner)
        let bannerItem = NotificationClassifier.makeNotification(
            recId: 2,
            title: "박리드",
            subtitle: nil,
            body: "@김개발 확인",
            deliveredDate: h.clock.now().addingTimeInterval(1),
            isTest: false,
            channelId: "1002",
            rule: h.settings.load().mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([bannerItem]))
        XCTAssertEqual(h.engine.visibleCount, 1)

        h.coordinator.handleHotKeyAction(.clearBoard)
        XCTAssertEqual(h.engine.visibleCount, 0)
        h.coordinator.handleHotKeyAction(.undoDismissed)
        XCTAssertEqual(h.engine.visibleCount, 1)
        XCTAssertEqual(h.overlay.activeBannerCount, 1)

        h.coordinator.handleHotKeyAction(.togglePause)
        XCTAssertTrue(h.settings.load().isPaused)
        h.coordinator.handleHotKeyAction(.togglePause)

        h.coordinator.handleHotKeyAction(.openTopPriorityRoom)
        XCTAssertEqual(h.workspace.openedURLs.count, 2)
    }

    private func showOnlyPinnedCard(in h: Harness) throws -> UUID {
        let notification = bannerNote(901, "Pinned message", room: "9001")
        h.coordinator.handleWatcherEvent(.notifications([notification]))
        let cardID = try XCTUnwrap(h.engine.snapshot.cards.first?.id)
        h.coordinator.applyEffects(h.engine.togglePin(cardId: cardID))
        XCTAssertEqual(h.engine.snapshot.cards.filter(\.isPinned).map(\.id), [cardID])
        return cardID
    }

    func testCLIClearRemovesActiveCardsAndPreservesDeferredNotifications() throws {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            let h = makeHarness()
            defer { h.overlay.stop() }

            let pinnedID = try showOnlyPinnedCard(in: h)
            let deferred = bannerNote(902, "Remind me later", room: "9002")
            h.coordinator.handleWatcherEvent(.notifications([deferred]))
            let card = try XCTUnwrap(h.engine.snapshot.cards.first { $0.messages.first?.id == deferred.id })
            h.coordinator.applyEffects(h.engine.snoozeCard(cardId: card.id, duration: 60))
            let snooze = try XCTUnwrap(h.engine.snapshot.snoozedCards.first)

            h.coordinator.selectDisplayMode(mode)
            let active = bannerNote(903, "Clear this alert", room: "9003")
            h.coordinator.handleWatcherEvent(.notifications([active]))
            if mode == .banner {
                XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [active.id])
            } else {
                XCTAssertEqual(h.engine.snapshot.cards.count, 2)
            }

            h.coordinator.togglePause()
            let buffered = bannerNote(904, "Arrived while paused", room: "9004")
            h.coordinator.handleWatcherEvent(.notifications([buffered]))
            XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)

            h.coordinator.handleClearCommand()

            XCTAssertTrue(h.engine.snapshot.cards.isEmpty, "\(mode)")
            XCTAssertTrue(h.engine.snapshot.dismissedHistory.contains { $0.id == pinnedID }, "\(mode)")
            XCTAssertEqual(h.overlay.activeBannerCount, 0, "\(mode)")
            XCTAssertEqual(h.engine.snapshot.snoozedCards, [snooze], "\(mode)")
            XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1, "\(mode)")

            h.coordinator.resumePause()
            h.coordinator.showPausedArrivals()
            h.clock.current = snooze.wakeAt
            h.coordinator.applyEffects(h.engine.wakeDueSnoozedCards())
            let delivered = mode == .banner
                ? h.overlay.presentedBannerDeliveries
                : h.engine.snapshot.cards.flatMap(\.messages)
            XCTAssertEqual(Set(delivered.map(\.id)), Set([buffered.id, deferred.id]), "\(mode)")
        }
    }

    func testLearnedBroadcastResumesBotFilteringAfterMentionKeywordRemoval() {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            for filterFirst in [false, true] {
                for learnWhileMentioned in [false, true] {
                    let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: mode, toastDuration: 0))
                    defer { h.overlay.stop() }
                    let context = "\(mode), filter first: \(filterFirst), learn while mentioned: \(learnWhileMentioned)"
                    let keyword = "커스텀"
                    if learnWhileMentioned { h.coordinator.updateMentionKeywords([keyword]) }
                    func deliver(_ recId: Int64, title: String, body: String) -> UUID {
                        let item = NotificationClassifier.makeNotification(
                            recId: recId, title: title, subtitle: nil, body: body, deliveredDate: h.clock.now(),
                            isTest: false, rule: h.settings.load().mentionRule
                        )
                        h.coordinator.handleWatcherEvent(.notifications([item]))
                        return item.id
                    }
                    func visiblePriorities() -> [UUID: PriorityTier] {
                        let items = mode == .banner
                            ? h.overlay.presentedBannerDeliveries
                            : h.engine.snapshot.cards.flatMap(\.messages)
                        return Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.priority) })
                    }

                    let first = deliver(910, title: "Room A", body: "커스텀알람")
                    let second = deliver(911, title: "Room B", body: "커스텀알람")
                    let human = deliver(912, title: "Alex", body: "커스텀 확인할게요.")
                    if !learnWhileMentioned {
                        XCTAssertEqual(visiblePriorities(), [first: .bot, second: .bot, human: .dm], context)
                        h.coordinator.updateMentionKeywords([keyword])
                    }
                    if filterFirst { h.coordinator.selectFilterMode(.humanOnly) }
                    XCTAssertEqual(visiblePriorities(), [first: .mention, second: .mention, human: .mention], context)

                    h.coordinator.updateMentionKeywords([])
                    if !filterFirst {
                        XCTAssertEqual(visiblePriorities(), [first: .bot, second: .bot, human: .dm], context)
                        h.coordinator.selectFilterMode(.humanOnly)
                    }
                    XCTAssertEqual(visiblePriorities(), [human: .dm], context)
                    XCTAssertTrue(h.enricher.enrichCalls.isEmpty, context)
                }
            }
        }
    }

    func testLateAttachmentMentionRespectsPauseWithoutSilencingExplicitReplay() async throws {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            for pauseMinutes in [nil, -1, 15] as [Int?] {
                let context = "\(mode), pause minutes: \(String(describing: pauseMinutes))"
                let settings = SettingsSnapshot(
                    displayMode: mode, filterMode: .priorityAll, mentionKeywords: ["@dev"],
                    toastDuration: 0, playSoundOnHighPriority: true
                )
                let h = makeHarness(initialSettings: settings)
                defer { h.overlay.stop() }

                func mention(_ recId: Int64, channelId: String) -> DoorayNotification {
                    NotificationClassifier.makeNotification(
                        recId: recId, title: "Room \(recId)", subtitle: nil, body: "Sender: @dev review",
                        deliveredDate: h.clock.now(), isTest: false, channelId: channelId,
                        rule: settings.mentionRule
                    )
                }
                func presented() -> [DoorayNotification] {
                    mode == .banner ? h.overlay.presentedBannerDeliveries : h.engine.snapshot.cards.flatMap(\.messages)
                }

                h.coordinator.handleWatcherEvent(.notifications([mention(1, channelId: "9001")]))
                XCTAssertEqual(h.workspace.soundCount, 1, context)
                h.clock.current = h.clock.now().addingTimeInterval(3)
                h.clock.elapsedTime = .seconds(3)

                let webhook = NotificationClassifier.makeNotification(
                    recId: 2, title: "Dooray! News", subtitle: nil, body: "build-job",
                    deliveredDate: h.clock.now(), isTest: false, channelId: "9002",
                    rule: settings.mentionRule
                )
                let attachment = NotificationAttachment(title: "Build", text: "@dev review", titleLink: nil, colorHex: nil)
                h.enricher.nextResult = attachment
                h.coordinator.handleWatcherEvent(.notifications([webhook]))
                XCTAssertEqual(h.enricher.enrichCalls.map(\.0), [webhook.id], context)
                XCTAssertEqual(try XCTUnwrap(presented().first { $0.id == webhook.id }).priority, .bot, context)

                if let pauseMinutes {
                    h.coordinator.pause(minutes: pauseMinutes)
                    XCTAssertTrue(h.settings.load().isEffectivelyPaused(at: h.clock.now(), calendar: h.calendar.calendar))
                }
                // Drain the coordinator's attachment callback, queued before the pause transition.
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }

                let promoted = try XCTUnwrap(presented().first { $0.id == webhook.id })
                XCTAssertEqual(promoted.priority, .mention, context)
                XCTAssertEqual(promoted.attachment, attachment, context)
                let expectedSounds = pauseMinutes == nil ? 2 : 1
                XCTAssertEqual(h.workspace.soundCount, expectedSounds, "Late attachment cue: \(context)")

                if pauseMinutes != nil {
                    let queued = mention(3, channelId: "9003")
                    h.coordinator.handleWatcherEvent(.notifications([queued]))
                    XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1, context)
                    XCTAssertFalse(presented().contains { $0.id == queued.id }, context)
                    let beforeReplay = h.workspace.soundCount

                    h.coordinator.showPausedArrivals()
                    XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 0, context)
                    XCTAssertTrue(presented().contains { $0.id == queued.id }, context)
                    XCTAssertEqual(h.workspace.soundCount, beforeReplay + 1, "Explicit replay cue: \(context)")
                }
            }
        }
    }

    func testLateAttachmentMentionChecksFocusEvenWhenCallbackIsHeld() async throws {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            for (active, syncEnabled, focusOverride) in [
                (true, true, false), (false, true, false), (true, false, false), (true, true, true)
            ] {
                let context = "\(mode), focus=\(active), sync=\(syncEnabled), override=\(focusOverride)"
                let settings = SettingsSnapshot(
                    displayMode: mode, filterMode: .priorityAll, mentionKeywords: ["@dev"],
                    toastDuration: 0, syncWithMacOSFocus: syncEnabled, playSoundOnHighPriority: true
                )
                let h = makeHarness(initialSettings: settings)
                defer { h.overlay.stop() }
                h.coordinator.initializeFocusState()
                h.enricher.deferEnrichment = true
                let webhook = NotificationClassifier.makeNotification(
                    recId: 1, title: "Dooray! News", subtitle: nil, body: "build-job",
                    deliveredDate: h.clock.now(), isTest: false, channelId: "9002",
                    rule: settings.mentionRule
                )
                let attachment = NotificationAttachment(title: "Build", text: "@dev review", titleLink: nil, colorHex: nil)
                func presented() -> [DoorayNotification] {
                    mode == .banner ? h.overlay.presentedBannerDeliveries : h.engine.snapshot.cards.flatMap(\.messages)
                }

                h.coordinator.handleWatcherEvent(.notifications([webhook]))
                XCTAssertEqual(presented().map(\.priority), [.bot], context)
                let panel = h.overlay.activeBannerPanelsForTesting.first
                let overrideUntil = h.clock.now().addingTimeInterval(300)
                h.settings.update {
                    $0.quietHoursOverrideUntil = overrideUntil
                    if focusOverride { $0.focusSyncOverrideUntil = overrideUntil }
                }
                h.focusWatcher.publishFocusState(active, notify: false)
                XCTAssertFalse(h.settings.load().isMacOSFocusActive, context)

                try h.enricher.complete(webhook.id, with: attachment)
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }

                XCTAssertEqual(presented().map(\.id), [webhook.id], context)
                XCTAssertEqual(presented().map(\.priority), [.mention], context)
                XCTAssertEqual(presented().first?.attachment, attachment, context)
                let expectedSounds = active && syncEnabled && !focusOverride ? 0 : 1
                XCTAssertEqual(h.settings.load().isMacOSFocusActive, active && syncEnabled, context)
                XCTAssertEqual(h.workspace.soundCount, expectedSounds, context)
                h.focusWatcher.deliverFocusCallback()
                h.focusWatcher.publishFocusState(false)
                XCTAssertEqual(h.workspace.soundCount, expectedSounds, context)
                XCTAssertEqual(presented().map(\.id), [webhook.id], context)
                if mode == .banner { XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === panel, context) }
                XCTAssertEqual(h.settings.load().quietHoursOverrideUntil, overrideUntil, context)
            }
        }
    }

    func testPausedWebhookAttachmentMentionAppearsInCatchUpBeforeReplay() async throws {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            let settings = SettingsSnapshot(
                displayMode: mode, filterMode: .priorityAll, mentionKeywords: ["@dev"],
                isPaused: true, playSoundOnHighPriority: true
            )
            let h = makeHarness(initialSettings: settings)
            defer { h.overlay.stop() }
            let webhook = NotificationClassifier.makeNotification(
                recId: 906, title: "Dooray! News", subtitle: nil, body: "build-job",
                deliveredDate: h.clock.now(), isTest: false, channelId: "9006",
                rule: settings.mentionRule
            )
            XCTAssertEqual(webhook.priority, .bot)
            let attachment = NotificationAttachment(title: "Build", text: "@dev review", titleLink: nil, colorHex: nil)
            h.enricher.nextResult = attachment

            h.coordinator.handleWatcherEvent(.notifications([webhook]))
            h.coordinator.handleWatcherEvent(.notifications([webhook]))
            XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1, "\(mode)")
            XCTAssertEqual(h.enricher.enrichCalls.map(\.0), [webhook.id], "\(mode)")
            XCTAssertEqual(h.enricher.enrichCalls.map(\.1), ["9006"], "\(mode)")

            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1, "\(mode)")
            XCTAssertTrue(try XCTUnwrap(h.engine.snapshot.pausedCatchUpSummary).contains("중요 1건"), "\(mode)")
            XCTAssertTrue(h.engine.snapshot.cards.isEmpty, "\(mode)")
            XCTAssertEqual(h.overlay.activeBannerCount, 0, "\(mode)")
            XCTAssertEqual(h.workspace.soundCount, 0, "\(mode)")

            h.coordinator.resumePause()
            h.coordinator.showPausedArrivals()
            let presented = mode == .banner
                ? h.overlay.presentedBannerDeliveries
                : h.engine.snapshot.cards.flatMap(\.messages)
            XCTAssertEqual(presented.map(\.id), [webhook.id], "\(mode)")
            XCTAssertEqual(presented.first?.priority, .mention, "\(mode)")
            XCTAssertEqual(presented.first?.attachment, attachment, "\(mode)")
            XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 0, "\(mode)")
            XCTAssertEqual(h.enricher.enrichCalls.map(\.0), [webhook.id], "\(mode)")
        }
    }

    func testCLIClearDoesNotDiscardNotificationAwaitingEnrichment() async {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .dmAndMentionOnly, mentionKeywords: ["@김개발"]
        ))
        defer { h.overlay.stop() }
        h.enricher.nextResult = NotificationAttachment(title: "Review", text: "@김개발 확인", titleLink: nil, colorHex: nil)
        var pending = bannerNote(905, "New task comment", room: "9005")
        pending.priority = .bot
        h.coordinator.handleWatcherEvent(.notifications([pending]))
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        XCTAssertEqual(h.enricher.enrichCalls.map(\.0), [pending.id])

        h.coordinator.handleClearCommand()

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [pending.id])
    }

    func testClearHotKeyPreservesOnlyPinnedCard() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let cardID = try showOnlyPinnedCard(in: h)
        let handledBefore = h.engine.snapshot.dailyHandledCount

        h.coordinator.handleHotKeyAction(.clearBoard)

        XCTAssertEqual(h.engine.snapshot.cards.map(\.id), [cardID])
        XCTAssertTrue(h.engine.snapshot.dismissedHistory.isEmpty)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, handledBefore)
    }

    func testExplicitQuickMenuClearIncludingPinsDismissesOnlyPinnedCard() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let cardID = try showOnlyPinnedCard(in: h)
        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: h.coordinator.buildQuickControlState(displays: [])
        )
        defer { panel.dismiss() }

        let clear = try XCTUnwrap(panel.clearButtonForTesting)
        XCTAssertEqual(clear.title, "고정 포함")
        XCTAssertEqual(clear.toolTip, "남아 있는 고정 카드까지 모두 지웁니다")
        XCTAssertTrue(clear.accessibilityPerformPress())
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.id), [cardID])
    }

    func testExplicitHeaderClearIncludingPinsDismissesOnlyPinnedCard() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let cardID = try showOnlyPinnedCard(in: h)
        let header = try XCTUnwrap(h.overlay.boardPanelForTesting?.headerViewForTesting)

        func findClearIncludingPins(in view: NSView) -> PillActionButton? {
            if let button = view as? PillActionButton, button.toolTip == "남아 있는 고정 카드까지 모두 지웁니다" {
                return button
            }
            for subview in view.subviews {
                if let button = findClearIncludingPins(in: subview) { return button }
            }
            return nil
        }

        let clear = try XCTUnwrap(findClearIncludingPins(in: header))
        XCTAssertTrue(clear.accessibilityPerformPress())

        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.id), [cardID])
    }

    func testHeldHeaderClearDoesNotExpandToIncludePinsAfterReadSync() throws {
        try exerciseHeaderClearAfterReadSync(pressBeforeReadSync: true)
    }

    func testFreshHeaderClearIncludesPinsAfterReadSync() throws {
        try exerciseHeaderClearAfterReadSync(pressBeforeReadSync: false)
    }

    private func exerciseHeaderClearAfterReadSync(pressBeforeReadSync: Bool) throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        let pinnedID = try showOnlyPinnedCard(in: h)
        h.coordinator.handleWatcherEvent(.notifications([bannerNote(902, "Unread message", room: "9002")]))
        XCTAssertEqual(h.engine.snapshot.cards.count, 2)
        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let header = board.headerViewForTesting
        board.contentView?.layoutSubtreeIfNeeded()

        func findButton(in view: NSView, help: String) -> PillActionButton? {
            if let button = view as? PillActionButton, button.accessibilityHelp() == help {
                return button
            }
            for subview in view.subviews {
                if let button = findButton(in: subview, help: help) { return button }
            }
            return nil
        }

        let excluding = try XCTUnwrap(findButton(in: header, help: "고정된 카드는 유지하고 나머지 알림만 지웁니다"))
        XCTAssertFalse(excluding.isHidden)
        XCTAssertTrue(excluding.isEnabled)
        let heldPoint = excluding.convert(NSPoint(x: excluding.bounds.midX, y: excluding.bounds.midY), to: nil)

        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: board.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
        }
        if pressBeforeReadSync {
            excluding.mouseDown(with: try mouse(.leftMouseDown, at: heldPoint))
        }
        h.coordinator.handleReadSyncEvent(.channelRead(
            channelId: "9002", knownTitles: [], observedAt: h.clock.now().addingTimeInterval(903)
        ))
        XCTAssertEqual(h.engine.snapshot.cards.map(\.id), [pinnedID])
        XCTAssertTrue(h.engine.snapshot.dismissedHistory.isEmpty)
        XCTAssertEqual(board.cardViewsForTesting.count, 1)

        board.contentView?.layoutSubtreeIfNeeded()
        let including = try XCTUnwrap(findButton(in: header, help: "남아 있는 고정 카드까지 모두 지웁니다"))
        XCTAssertFalse(including.isHidden)
        XCTAssertTrue(including.isEnabled)
        let releasePoint: NSPoint
        if pressBeforeReadSync {
            releasePoint = heldPoint
            XCTAssertTrue(including.bounds.contains(including.convert(releasePoint, from: nil)),
                          "Release must still be over the clear control")
        } else {
            releasePoint = including.convert(NSPoint(x: including.bounds.midX, y: including.bounds.midY), to: nil)
            including.mouseDown(with: try mouse(.leftMouseDown, at: releasePoint))
        }
        (pressBeforeReadSync ? excluding : including).mouseUp(with: try mouse(.leftMouseUp, at: releasePoint))

        XCTAssertEqual(h.engine.snapshot.cards.map(\.id), pressBeforeReadSync ? [pinnedID] : [])
        XCTAssertEqual(h.engine.snapshot.dismissedHistory.map(\.id), pressBeforeReadSync ? [] : [pinnedID])
        XCTAssertEqual(board.cardViewsForTesting.count, pressBeforeReadSync ? 1 : 0)
    }

    func testReplayLatestFallsBackToWatcherAndUnhidesBoard() throws {
        let initial = SettingsSnapshot(
            displayMode: .dedicatedBoard,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            isBoardHidden: true
        )
        let h = makeHarness(initialSettings: initial)
        defer { h.overlay.stop() }

        let fallback = NotificationClassifier.makeNotification(
            recId: 99,
            title: "박리드",
            subtitle: nil,
            body: "최근 놓친 알림",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "3003",
            rule: initial.mentionRule
        )
        h.watcher.latestNotification = fallback
        XCTAssertFalse(h.engine.hasLatestNotification)

        h.coordinator.replayLatest()
        XCTAssertFalse(h.settings.load().isBoardHidden)
        XCTAssertEqual(h.engine.visibleCount, 1)
        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(board.cardViewsForTesting.count, 1)
    }

    func testBannerDurationAndPositionUpdatesRefreshActiveBanners() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            toastDuration: 6.0,
            bannerPosition: .topRight
        ))
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        defer { h.overlay.stop() }

        let item = NotificationClassifier.makeNotification(
            recId: 5,
            title: "이디자인",
            subtitle: nil,
            body: "배너 위치 테스트",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "4004",
            rule: h.settings.load().mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([item]))
        let banner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let initialFrame = banner.frame

        h.coordinator.selectDuration(10.0)
        h.coordinator.selectPosition(.bottomRight)

        XCTAssertEqual(h.settings.load().toastDuration, 10.0)
        XCTAssertEqual(h.settings.load().bannerPosition, .bottomRight)
        XCTAssertNotEqual(banner.frame.origin.y, initialFrame.origin.y)
    }

    func testAutomaticDisplayFollowsHotpluggedSecondaryWithDuplicateName() throws {
        let firstFrame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let secondFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let primary = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: firstFrame,
                                        visibleFrame: firstFrame, isPrimary: true)
        let secondary = DisplayDescriptor(displayId: 2, name: primary.name, frame: secondFrame,
                                          visibleFrame: secondFrame, isPrimary: false)
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            var displays = [primary]
            let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: mode, toastDuration: 0),
                                displaysProvider: { displays })
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

            func visibleDisplayID() -> UInt32? {
                let panel: NSPanel? = mode == .dedicatedBoard
                    ? h.overlay.boardPanelForTesting
                    : h.overlay.activeBannerPanelsForTesting.first
                guard let panel, panel.isVisible else { return nil }
                return BoardWindowGeometry.holdingDisplay(for: DisplayRect(nsRect: panel.frame), in: displays)?.displayId
            }

            h.coordinator.handleWatcherEvent(.notifications([bannerNote(1, "Display test", room: "101")]))
            XCTAssertEqual(visibleDisplayID(), primary.displayId, "\(mode): sole display")

            displays.append(secondary)
            h.overlay.relayoutIfNeeded()
            XCTAssertEqual(visibleDisplayID(), secondary.displayId, "\(mode): automatic secondary")
            XCTAssertEqual(h.coordinator.buildQuickControlState(displays: displays).resolvedDisplay?.displayId,
                           secondary.displayId, "\(mode): automatic target in controls")
            if mode == .dedicatedBoard {
                let menu = try XCTUnwrap(h.overlay.boardPanelForTesting).displayMenuForTesting()
                let selected = menu.items.filter { $0.state == .on }.compactMap {
                    ($0.representedObject as? DisplayDescriptor)?.displayId
                }
                XCTAssertEqual(selected, [secondary.displayId], "Automatic target in the board display menu")
            }
            XCTAssertNil(h.settings.load().targetDisplayId, "Hotplug must not make an explicit selection")

            h.coordinator.applyDisplaySelection(primary.name, displayId: primary.displayId)
            XCTAssertEqual(visibleDisplayID(), primary.displayId, "\(mode): explicitly selected primary")
            h.coordinator.applyDisplaySelection(secondary.name, displayId: secondary.displayId)
            XCTAssertEqual(visibleDisplayID(), secondary.displayId, "\(mode): explicitly selected secondary")

            displays = [primary]
            h.overlay.relayoutIfNeeded()
            XCTAssertNil(visibleDisplayID(), "\(mode): selected display disconnected")
            XCTAssertNil(h.coordinator.buildQuickControlState(displays: displays).resolvedDisplay,
                         "\(mode): same-name primary must not replace disconnected target")
            displays.append(secondary)
            h.overlay.relayoutIfNeeded()
            XCTAssertEqual(visibleDisplayID(), secondary.displayId, "\(mode): selected display reconnected")
        }
    }

    func testApplyDisplaySelectionClearsCLIOverride() {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            targetDisplayName: "Old Display",
            targetDisplayId: 1,
            cliDisplayOverride: "CLI Override"
        ))
        defer { h.overlay.stop() }

        h.coordinator.applyDisplaySelection("Offscreen Display", displayId: 42)
        let updated = h.settings.load()
        XCTAssertEqual(updated.targetDisplayName, "Offscreen Display")
        XCTAssertEqual(updated.targetDisplayId, 42)
        XCTAssertNil(updated.cliDisplayOverride)
    }

    func testStaleMonitorSelectionDoesNotAdoptIdenticalReplacement() throws {
        let frame = DisplayRect(x: -5000, y: -5000, width: 960, height: 540)
        func monitor(_ id: UInt32, _ uuid: String) -> DisplayDescriptor {
            DisplayDescriptor(displayId: id, name: "DELL", frame: frame, visibleFrame: frame, isPrimary: false, uuid: uuid)
        }
        let selected = monitor(20, "original")
        let replacement = monitor(20, "replacement")
        let reconnected = monitor(30, "original")
        var displays = [selected]
        let h = makeHarness(
            initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, toastDuration: 0),
            displaysProvider: { displays }
        )
        defer { h.overlay.stop() }
        h.coordinator.handleWatcherEvent(.notifications([bannerNote(1, "Display test", room: "101")]))
        let boardPanel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let menu = boardPanel.displayMenuForTesting()
        let monitorIndex = try XCTUnwrap(menu.items.firstIndex { $0.title.hasPrefix("DELL") })

        let quickSelect = h.coordinator.buildQuickControlCallbacks().onSelectDisplay
        let settingsSelect = h.coordinator.buildSettingsWindowCallbacks().onSelectDisplay
        for select in [
            { menu.dispatchEnabledItem(at: monitorIndex) },
            { quickSelect(selected.name, selected.displayId, selected.uuid) },
            { settingsSelect(selected.name, selected.displayId, selected.uuid) },
        ] {
            h.coordinator.applyDisplaySelection("Another monitor")
            displays = [replacement]
            select()
            XCTAssertEqual(h.settings.load().targetDisplayUUID, selected.uuid)
            XCTAssertNil(h.coordinator.buildQuickControlState(displays: displays).resolvedDisplay)
            XCTAssertFalse(boardPanel.isVisible, "A recycled numeric ID must not receive the board.")

            displays = [replacement, reconnected]
            XCTAssertEqual(h.coordinator.buildQuickControlState(displays: displays).resolvedDisplay, reconnected)
            h.coordinator.syncTargetDisplayIdentity(with: displays)
            XCTAssertEqual(h.settings.load().targetDisplayId, 30)
            XCTAssertEqual(h.settings.load().targetDisplayUUID, selected.uuid)
        }
    }

    func testDisplaySelectionRemembersMonitorAcrossReconnect() {
        let frame = DisplayRect(x: -5000, y: -5000, width: 960, height: 540)
        func monitor(id: UInt32, uuid: String?) -> DisplayDescriptor {
            DisplayDescriptor(displayId: id, name: "TYPE-C", frame: frame, visibleFrame: frame, isPrimary: false, uuid: uuid)
        }
        let h = makeHarness(initialSettings: SettingsSnapshot(targetDisplayName: "TYPE-C", targetDisplayId: 3))
        defer { h.overlay.stop() }
        func saved() -> [String?] {
            let settings = h.settings.load()
            return [settings.targetDisplayName, settings.targetDisplayId.map(String.init), settings.targetDisplayUUID]
        }

        h.coordinator.syncTargetDisplayIdentity(with: [monitor(id: 4, uuid: "b")])
        XCTAssertEqual(saved(), ["TYPE-C", "3", nil], "An unverified same-name monitor is not adopted")

        h.coordinator.syncTargetDisplayIdentity(with: [monitor(id: 3, uuid: "a")])
        XCTAssertEqual(saved(), ["TYPE-C", "3", "a"], "Settings saved before UUID support gain one")

        h.coordinator.syncTargetDisplayIdentity(with: [monitor(id: 3, uuid: nil)])
        XCTAssertEqual(saved(), ["TYPE-C", "3", "a"], "A missing UUID must not erase the saved one")

        h.coordinator.syncTargetDisplayIdentity(with: [monitor(id: 3, uuid: "b"), monitor(id: 4, uuid: "a")])
        XCTAssertEqual(saved(), ["TYPE-C", "4", "a"], "The saved ID follows the physical monitor")

        h.coordinator.applyDisplaySelection("TYPE-C", displayId: 3, displayUUID: "b")
        XCTAssertEqual(saved(), ["TYPE-C", "3", "b"])

        h.settings.update { $0.cliDisplayOverride = "TYPE-C" }
        h.coordinator.syncTargetDisplayIdentity(with: [monitor(id: 9, uuid: "b")])
        XCTAssertEqual(saved(), ["TYPE-C", "3", "b"], "A temporary override leaves the saved monitor alone")

        h.coordinator.applyDisplaySelection("type")
        XCTAssertEqual(saved(), ["type", nil, nil], "A typed name stays a name-only selection")
        h.coordinator.syncTargetDisplayIdentity(with: [monitor(id: 3, uuid: "b")])
        XCTAssertEqual(saved(), ["type", nil, nil])
    }

    func testTemporaryDisplayResizingPreservesNormalPosition() throws {
        let secondFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let second = DisplayDescriptor(
            displayId: 2, name: "Offscreen Second", frame: secondFrame, visibleFrame: secondFrame, isPrimary: false
        )
        let original = DisplayRect(x: -4980, y: -4970, width: 900, height: 560)
        let centeredOnSecond = DisplayRect(x: -3530, y: -4880, width: 900, height: 560)
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "Offscreen Display", targetDisplayId: 1,
            boardPlacement: .window, boardWindowFrame: original
        ), extraDisplays: [second])
        defer { h.overlay.stop() }

        h.settings.update { $0.cliDisplayOverride = second.name }
        h.overlay.apply([.renderBoard(h.engine.snapshot)])
        XCTAssertEqual(try XCTUnwrap(h.overlay.boardPanelForTesting).frame, NSRect(displayRect: centeredOnSecond))
        XCTAssertEqual(h.settings.load().targetDisplayId, 1)

        h.coordinator.stepResizeBoardWindow(grow: true)
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertNotEqual(panel.frame, NSRect(displayRect: centeredOnSecond))
        XCTAssertEqual(h.settings.load().boardWindowFrame, original)

        panel.simulateWindowInteractionForTesting(
            resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 20, y: 0)
        )
        XCTAssertEqual(h.settings.load().boardWindowFrame, original)
        h.overlay.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame.width, 1048)

        // A resize can change the largest overlap without moving the window to a new target.
        panel.simulateWindowInteractionForTesting(
            resizeEdges: .left, mouseFrom: .zero, to: NSPoint(x: -1500, y: 0)
        )
        XCTAssertEqual(h.settings.load().boardWindowFrame, original)
        XCTAssertEqual(h.settings.load().cliDisplayOverride, second.name)

        h.coordinator.applyDisplaySelection("Offscreen Display", displayId: 1)
        XCTAssertEqual(panel.frame, NSRect(displayRect: original))
    }

    func testRecentBoardRowFollowsDisplayPresence() throws {
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let primary = DisplayDescriptor(displayId: 1, name: "Primary", frame: frame, visibleFrame: frame, isPrimary: true)
        let target = DisplayDescriptor(displayId: 2, name: "External", frame: frame, visibleFrame: frame, isPrimary: false)
        var displays = [primary, target]
        let h = makeHarness(
            initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, targetDisplayName: target.name,
                                              targetDisplayId: target.displayId, toastDuration: 0),
            displaysProvider: { displays }
        )
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)

        let note = DoorayNotification(recId: 1, title: "Display Test Room", subtitle: nil, body: "Example",
                                      priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "display-test")
        h.coordinator.handleWatcherEvent(.notifications([note]))
        XCTAssertEqual(h.coordinator.recentNotificationMenuItems().first?.isCurrentlyVisible, true)
        displays = [primary]
        h.overlay.relayoutIfNeeded()
        XCTAssertNil(h.overlay.boardPanelForTesting)
        XCTAssertEqual(h.coordinator.recentNotificationMenuItems().first?.isCurrentlyVisible, false)
        XCTAssertEqual(h.coordinator.recentHistoryForControls().items.first?.isCurrentlyVisible, false)
        displays = [primary, target]
        h.overlay.relayoutIfNeeded()
        XCTAssertEqual(h.coordinator.recentNotificationMenuItems().first?.isCurrentlyVisible, true)
    }

    func testTemporaryDisplayOverridePreservesEffectiveBoardWindowRestoration() throws {
        let secondFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let second = DisplayDescriptor(
            displayId: 2, name: "Offscreen Second", frame: secondFrame, visibleFrame: secondFrame, isPrimary: false
        )
        let original = DisplayRect(x: -4980, y: -4970, width: 900, height: 560)
        let centeredOnSecond = DisplayRect(x: -3530, y: -4880, width: 900, height: 560)
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "Offscreen Display", targetDisplayId: 1,
            boardPlacement: .window, boardWindowFrame: original
        ), extraDisplays: [second])
        defer { h.overlay.stop() }

        h.settings.update { $0.cliDisplayOverride = second.name }
        h.overlay.apply([.renderBoard(h.engine.snapshot)])
        XCTAssertEqual(try XCTUnwrap(h.overlay.boardPanelForTesting).frame, NSRect(displayRect: centeredOnSecond))
        XCTAssertEqual(h.settings.load().targetDisplayId, 1)

        // A fresh launch retains saved settings but has no process-local --display value.
        var persisted = h.settings.load()
        persisted.cliDisplayOverride = nil
        h.overlay.stop()
        let restarted = makeHarness(initialSettings: persisted, extraDisplays: [second])
        defer { restarted.overlay.stop() }
        restarted.overlay.apply([.renderBoard(restarted.engine.snapshot)])
        XCTAssertEqual(
            try XCTUnwrap(restarted.overlay.boardPanelForTesting).frame,
            NSRect(displayRect: original),
            "The temporary visit must not replace the normal launch position."
        )

        // Explicit selection, unlike --display, must still commit the newly centered frame.
        restarted.coordinator.applyDisplaySelection(second.name, displayId: second.displayId)
        XCTAssertEqual(restarted.settings.load().targetDisplayId, 2)
        XCTAssertEqual(restarted.settings.load().boardWindowFrame, centeredOnSecond)
    }

    func testExplicitDisplayChoiceEndsTemporaryOverride() throws {
        let secondFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let second = DisplayDescriptor(
            displayId: 2, name: "Offscreen Second", frame: secondFrame, visibleFrame: secondFrame, isPrimary: false
        )
        let original = DisplayRect(x: -4980, y: -4970, width: 900, height: 560)
        let centeredOnSecond = DisplayRect(x: -3530, y: -4880, width: 900, height: 560)
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "Offscreen Display", targetDisplayId: 1,
            boardPlacement: .window, boardWindowFrame: original
        ), extraDisplays: [second])
        defer { h.overlay.stop() }

        h.settings.update { $0.cliDisplayOverride = second.name }
        h.overlay.apply([.renderBoard(h.engine.snapshot)])
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        h.coordinator.applyDisplaySelection("Offscreen Display", displayId: 1)
        XCTAssertEqual(panel.frame, NSRect(displayRect: original))
        XCTAssertEqual(h.settings.load().boardWindowFrame, original)

        h.settings.update { $0.cliDisplayOverride = second.name }
        h.overlay.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, NSRect(displayRect: centeredOnSecond))
        h.coordinator.applyDisplaySelection(second.name, displayId: second.displayId)
        XCTAssertNil(h.settings.load().cliDisplayOverride)
        XCTAssertEqual(h.settings.load().targetDisplayId, second.displayId)
        XCTAssertEqual(h.settings.load().boardWindowFrame, centeredOnSecond)
    }

    func testColdLaunchAfterDisplayShrinkKeepsBoardUsableAndRestoresCommit() throws {
        func display(height: Double, id: UInt32 = 1) -> DisplayDescriptor {
            let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: height)
            return DisplayDescriptor(
                displayId: id, name: "Offscreen Display", frame: frame, visibleFrame: frame, isPrimary: true, uuid: "board"
            )
        }

        let original = display(height: 1440)
        let initial = DisplayRect(x: -5000, y: -4100, width: 900, height: 500)
        let before = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: original.name, targetDisplayId: original.displayId,
            targetDisplayUUID: original.uuid, boardPlacement: .window, boardWindowFrame: initial
        ), displaysProvider: { [original] })
        defer { before.overlay.stop() }
        before.overlay.apply([.renderBoard(before.engine.snapshot)])
        let originalPanel = try XCTUnwrap(before.overlay.boardPanelForTesting)
        originalPanel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: -100, y: 0))
        let saved = DisplayRect(x: -5100, y: -4100, width: 900, height: 500)
        let persisted = before.settings.load()
        XCTAssertEqual(persisted.boardWindowFrame, saved)
        before.overlay.stop()

        // A different display size alone does not justify clipping deliberate overhang.
        let unchanged = makeHarness(initialSettings: persisted, displaysProvider: { [display(height: 1410, id: 2)] })
        defer { unchanged.overlay.stop() }
        unchanged.overlay.apply([.renderBoard(unchanged.engine.snapshot)])
        XCTAssertEqual(try XCTUnwrap(unchanged.overlay.boardPanelForTesting).frame, NSRect(displayRect: saved))
        unchanged.overlay.stop()

        // A cold launch has no previous panel. Only four points (the bottom resize strip) are left onscreen.
        var current = display(height: 904, id: 2)
        let otherArea = DisplayRect(x: -9000, y: -5000, width: 1280, height: 1440)
        let reusedID = DisplayDescriptor(
            displayId: original.displayId, name: original.name,
            frame: otherArea, visibleFrame: otherArea, isPrimary: false, uuid: "other"
        )
        let restarted = makeHarness(initialSettings: persisted, displaysProvider: { [current, reusedID] })
        defer { restarted.overlay.stop() }
        restarted.overlay.apply([.renderBoard(restarted.engine.snapshot)])
        let panel = try XCTUnwrap(restarted.overlay.boardPanelForTesting)
        let fitted = DisplayRect(x: -5000, y: -4596, width: 900, height: 500)
        XCTAssertEqual(panel.frame, NSRect(displayRect: fitted), "Cold launch must not leave the board header offscreen")
        restarted.overlay.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, NSRect(displayRect: fitted))
        XCTAssertEqual(restarted.settings.load(), persisted, "A temporary fit must not replace the saved placement")

        restarted.coordinator.applyDisplaySelection(original.name) // Same monitor selected by name rather than ID.
        let reselected = restarted.settings.load()
        XCTAssertEqual(reselected.boardWindowFrame, saved)
        let reopened = makeHarness(initialSettings: reselected, displaysProvider: { [current] })
        defer { reopened.overlay.stop() }
        reopened.overlay.apply([.renderBoard(reopened.engine.snapshot)])
        let reopenedPanel = try XCTUnwrap(reopened.overlay.boardPanelForTesting)
        XCTAssertEqual(reopenedPanel.frame, NSRect(displayRect: fitted))
        restarted.overlay.stop()

        current = original
        reopened.overlay.relayoutIfNeeded()
        XCTAssertEqual(reopenedPanel.frame, NSRect(displayRect: saved), "Restore the exact deliberate overhang")
        XCTAssertEqual(reopened.settings.load(), reselected)
    }

    func testTinyBoardWindowClampingAndResetSurviveRefreshAndRecreation() throws {
        let visible = DisplayRect(x: -5000, y: -5000, width: 800, height: 460)
        let original = DisplayRect(x: -9000, y: -9000, width: 900, height: 560)
        let reset = DisplayRect(x: -4960, y: -5000, width: 720, height: 460)
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "Offscreen Display", targetDisplayId: 1,
            boardPlacement: .window, boardWindowFrame: original
        ), primaryVisibleFrame: visible)
        defer { h.overlay.stop() }

        h.overlay.apply([.renderBoard(h.engine.snapshot)])
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(panel.frame, NSRect(displayRect: visible))
        XCTAssertEqual(h.settings.load().boardWindowFrame, original, "Fitting an unavailable frame is not a user commit.")
        h.overlay.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, NSRect(displayRect: visible), "Refresh must not undo the available-height cap.")

        h.coordinator.buildQuickControlCallbacks().onResetBoardWindowFrame()
        XCTAssertEqual(panel.frame, NSRect(displayRect: reset))
        XCTAssertEqual(h.settings.load().boardWindowFrame, reset)
        h.overlay.refreshBoardIfEligible()
        XCTAssertEqual(panel.frame, NSRect(displayRect: reset), "Refresh must not undo the reset.")

        let persisted = h.settings.load()
        h.overlay.stop()
        let restarted = makeHarness(initialSettings: persisted, primaryVisibleFrame: visible)
        defer { restarted.overlay.stop() }
        restarted.overlay.apply([.renderBoard(restarted.engine.snapshot)])
        XCTAssertEqual(try XCTUnwrap(restarted.overlay.boardPanelForTesting).frame, NSRect(displayRect: reset))
    }

    func testReleaseProbeDoesNotKeepClosedPanelOrCardsAlive() async throws {
        let h = makeHarness(logger: RecordingLogger())
        defer { h.overlay.stop() }
        let probe = try autoreleasepool {
            h.coordinator.applyEffects(h.engine.show(DoorayNotification(
                recId: 1, title: "Sample", subtitle: nil, body: "Sample", deliveredDate: h.clock.now(), isTest: true
            ), bypassFilter: true))
            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            let probe = DedicatedBoardPanel.ReleaseProbe(panel)
            XCTAssertTrue(probe.panelAlive)
            XCTAssertEqual(probe.liveCards, 1)
            h.overlay.setScreenLocked(true)
            return probe
        }
        await drainSummaryCallbacks()
        XCTAssertEqual(probe.liveCards, 0)
        XCTAssertFalse(probe.panelAlive)
    }

    func testClosingBoardReleasesCanvasEvenIfPanelIsRetained() throws {
        let logger = RecordingLogger()
        let h = makeHarness(logger: logger)
        defer { h.overlay.stop() }
        h.coordinator.applyEffects(h.engine.show(DoorayNotification(
            recId: 1, title: "Sample", subtitle: nil, body: "Sample", deliveredDate: h.clock.now(), isTest: true
        ), bypassFilter: true))
        for _ in 0..<3 {
            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            XCTAssertEqual(panel.cardViewsForTesting.count, 1)
            h.overlay.setScreenLocked(true)
            XCTAssertNil(h.overlay.boardPanelForTesting)
            XCTAssertTrue(panel.cardViewsForTesting.isEmpty)
            XCTAssertFalse(panel.isClockTimerRunningForTesting)
            h.overlay.setScreenLocked(false)
            XCTAssertFalse(h.overlay.boardPanelForTesting === panel)
        }
        XCTAssertEqual(logger.measurements.filter { $0 == "boardOpenFollowUp" }.count, 4)
        XCTAssertEqual(logger.measurements.filter { $0 == "boardCloseFollowUp" }.count, 3)
    }

    func testRejectedRelayoutRetriesSameGeometryUntilAccepted() throws {
        let logger = RecordingLogger(rejectNextRelayout: true)
        let h = makeHarness(logger: logger)
        defer { h.overlay.stop() }
        h.coordinator.applyEffects(h.engine.show(DoorayNotification(
            recId: 1, title: "Sample", subtitle: nil, body: "Sample", deliveredDate: h.clock.now(), isTest: true
        ), bypassFilter: true))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        func geometryCount() -> Int {
            logger.messages.filter { $0.contains("event=placementGeometry") }.count
        }
        let initial = geometryCount()
        panel.setFrameOrigin(NSPoint(x: -4800, y: -5000))
        h.overlay.relayoutIfNeeded()
        XCTAssertEqual(geometryCount(), initial)
        XCTAssertFalse(logger.measurements.contains("boardRelayoutFollowUp"))

        h.overlay.relayoutIfNeeded()
        h.overlay.relayoutIfNeeded()
        XCTAssertEqual(logger.measurements.filter { $0 == "boardRelayoutFollowUp" }.count, 1)
        XCTAssertEqual(geometryCount(), initial + 1)
        XCTAssertFalse(logger.finished.contains("boardRelayoutFollowUp"))
    }

    func testBoardRelayoutRestartsGraphicsAfterMoveAndResizeOnly() throws {
        let logger = RecordingLogger()
        var rect = DisplayRect(x: -5000, y: -5000, width: 960, height: 540)
        let h = makeHarness(displaysProvider: {
            [DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: rect, visibleFrame: rect, isPrimary: true)]
        }, logger: logger)
        defer { h.overlay.stop() }
        h.coordinator.applyEffects(h.engine.show(DoorayNotification(
            recId: 1, title: "Sample", subtitle: nil, body: "Sample", deliveredDate: h.clock.now(), isTest: true
        ), bypassFilter: true))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let followUp = "boardRelayoutFollowUp"
        rect = DisplayRect(x: -4100, y: -5000, width: 960, height: 540)
        h.overlay.relayoutIfNeeded()
        XCTAssertTrue(logger.finished.contains("boardOpenFollowUp"))
        XCTAssertEqual(Array(logger.measurements.suffix(2)), ["boardRender", followUp])
        for _ in 0..<5 { h.overlay.relayoutIfNeeded() }
        XCTAssertFalse(logger.finished.contains(followUp))
        rect = DisplayRect(x: -4100, y: -5000, width: 1280, height: 800)
        h.overlay.relayoutIfNeeded()
        XCTAssertEqual(panel.frame.width, 1280)
        XCTAssertEqual(logger.measurements.filter { $0 == followUp }.count, 2)
        XCTAssertEqual(logger.finished.filter { $0 == followUp }.count, 1)
        h.overlay.setDisplaySleeping(true)
        XCTAssertEqual(logger.finished.filter { $0 == followUp }.count, 2)
        rect = DisplayRect(x: -5000, y: -5000, width: 960, height: 540)
        h.overlay.relayoutIfNeeded()
        XCTAssertEqual(logger.measurements.filter { $0 == followUp }.count, 2)
    }

    func testBoardWindowRelayoutSamplesCommittedGeometryOnce() throws {
        let logger = RecordingLogger()
        let h = makeHarness(logger: logger)
        defer { h.overlay.stop() }
        h.coordinator.applyEffects(h.engine.show(DoorayNotification(
            recId: 1, title: "Sample", subtitle: nil, body: "Sample", deliveredDate: h.clock.now(), isTest: true
        ), bypassFilter: true))
        h.coordinator.selectBoardPlacement(.window)
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let followUp = "boardRelayoutFollowUp"
        h.overlay.stepResizeBoardWindow(grow: false)
        h.overlay.relayoutIfNeeded()
        XCTAssertEqual(logger.measurements.filter { $0 == followUp }.count, 1)
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 20, y: 0))
        h.overlay.relayoutIfNeeded()
        XCTAssertEqual(logger.measurements.filter { $0 == followUp }.count, 2)
        h.overlay.setScreenLocked(true)
        XCTAssertEqual(logger.finished.filter { $0 == followUp }.count, 2)
        XCTAssertEqual(logger.measurements.last, "boardCloseFollowUp")
    }

    func testPlacementSamplesOnlyRealTransitionsAfterSynchronousRender() throws {
        let logger = RecordingLogger()
        let h = makeHarness(logger: logger)
        defer { h.overlay.stop() }
        h.coordinator.applyEffects(h.engine.show(DoorayNotification(
            recId: 1, title: "Sample", subtitle: nil, body: "Sample", deliveredDate: h.clock.now(), isTest: true
        ), bypassFilter: true))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(panel.placement, .fullScreen)
        h.coordinator.selectBoardPlacement(.window)
        h.overlay.relayoutIfNeeded()
        h.coordinator.selectBoardPlacement(.fullScreen)
        h.coordinator.selectBoardPlacement(.fullScreen)
        XCTAssertEqual(panel.placement, .fullScreen)
        let events = logger.measurements
        XCTAssertEqual(events.filter { $0.hasSuffix("Settle") }, ["boardWindowSettle", "boardFullScreenSettle"])
        for i in events.indices where events[i].hasSuffix("Settle") {
            XCTAssertEqual(events.prefix(i).last, "boardRender")
        }
    }

    func testBoardWindowPlacementToggleDisplaySelectionAndDragFollowTarget() throws {
        let second = DisplayDescriptor(
            displayId: 2,
            name: "Offscreen Second",
            frame: DisplayRect(x: -3720, y: -5000, width: 1920, height: 1080),
            visibleFrame: DisplayRect(x: -3720, y: -5000, width: 1920, height: 1055),
            isPrimary: false
        )
        let h = makeHarness(extraDisplays: [second])
        defer { h.overlay.stop() }
        h.coordinator.applyEffects(h.engine.show(DoorayNotification(
            recId: 9001,
            title: "창 모드방",
            subtitle: nil,
            body: "창 모드 테스트",
            priority: .group,
            deliveredDate: h.clock.now(),
            isTest: true,
            channelId: "9001"
        ), bypassFilter: true))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(panel.placement, .fullScreen)

        let callbacks = h.coordinator.buildSettingsWindowCallbacks()
        callbacks.onSelectBoardPlacement(.window)
        XCTAssertEqual(h.settings.load().boardPlacement, .window)
        XCTAssertEqual(panel.placement, .window)
        XCTAssertEqual(panel.level, .normal)
        XCTAssertNil(h.settings.load().boardWindowFrame)

        callbacks.onToggleBoardWindowAlwaysOnTop()
        XCTAssertTrue(h.settings.load().boardWindowAlwaysOnTop)
        XCTAssertEqual(panel.level, .floating)

        // Header display menu → applyDisplaySelection moves the window and saves its new frame.
        h.coordinator.applyDisplaySelection(second.name, displayId: second.displayId)
        let holder = BoardWindowGeometry.holdingDisplay(for: DisplayRect(nsRect: panel.frame), in: [second])
        XCTAssertEqual(holder?.displayId, second.displayId)
        XCTAssertEqual(h.settings.load().boardWindowFrame, DisplayRect(nsRect: panel.frame))

        // Dragging back onto the first display retargets banners/menus to it.
        panel.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: -1500, y: 0))
        let after = h.settings.load()
        XCTAssertEqual(after.targetDisplayName, "Offscreen Display")
        XCTAssertEqual(after.targetDisplayId, 1)
        XCTAssertEqual(after.boardWindowFrame, DisplayRect(nsRect: panel.frame))
        XCTAssertLessThan(panel.frame.midX, -3720, "window now sits mostly on the first display")

        h.coordinator.buildQuickControlCallbacks().onSelectBoardPlacement(.fullScreen)
        XCTAssertEqual(h.settings.load().boardPlacement, .fullScreen)
        XCTAssertEqual(panel.frame, NSRect(x: -5000, y: -5000, width: 1280, height: 800))
        XCTAssertEqual(panel.level, NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1))
    }

    func testEdgeResizeDoesNotRetargetBoardOrBanners() throws {
        let firstFrame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let secondFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let first = DisplayDescriptor(
            displayId: 1, name: "Offscreen Display", frame: firstFrame, visibleFrame: firstFrame, isPrimary: true
        )
        let second = DisplayDescriptor(
            displayId: 2, name: "Offscreen Second", frame: secondFrame, visibleFrame: secondFrame, isPrimary: false
        )
        let displays = [first, second]
        let start = DisplayRect(x: -4680, y: -4970, width: 900, height: 560)
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: first.name, targetDisplayId: first.displayId,
            toastDuration: 0, boardPlacement: .window, boardWindowFrame: start
        ), displaysProvider: { displays })
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        h.overlay.apply([.renderBoard(h.engine.snapshot)])
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), start)

        panel.simulateWindowInteractionForTesting(resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 20, y: 0))
        XCTAssertEqual(h.settings.load().boardWindowFrame, DisplayRect(x: start.x, y: start.y, width: 920, height: 560))

        panel.simulateWindowInteractionForTesting(
            resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 1100, y: 0), finish: false
        )
        XCTAssertEqual(
            BoardWindowGeometry.holdingDisplay(for: DisplayRect(nsRect: panel.frame), in: displays)?.displayId,
            second.displayId, "The real AppKit panel must be able to reach the adjacent display during resize."
        )
        panel.finishWindowInteractionForTesting()

        let resized = try XCTUnwrap(h.settings.load().boardWindowFrame)
        XCTAssertEqual(h.settings.load().targetDisplayId, first.displayId)
        XCTAssertEqual(h.settings.load().targetDisplayName, first.name)
        XCTAssertGreaterThan(resized.width, 920, "The resize must still be saved, not discarded.")
        XCTAssertEqual(BoardWindowGeometry.holdingDisplay(for: resized, in: displays)?.displayId, first.displayId)
        h.overlay.refreshBoardIfEligible()
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), resized, "Refresh must preserve the committed resize.")

        h.coordinator.selectDisplayMode(.banner)
        h.coordinator.handleWatcherEvent(.notifications([bannerNote(1, "Display test", room: "101")]))
        let banner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(
            BoardWindowGeometry.holdingDisplay(for: DisplayRect(nsRect: banner.frame), in: displays)?.displayId,
            first.displayId
        )
    }

    func testBoardWindowResetRequiresConnectedEffectiveDisplayInBothControls() throws {
        let primaryFrame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let targetFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let primary = DisplayDescriptor(
            displayId: 1, name: "Primary", frame: primaryFrame, visibleFrame: primaryFrame, isPrimary: true
        )
        let target = DisplayDescriptor(
            displayId: 2, name: "External", frame: targetFrame, visibleFrame: targetFrame, isPrimary: false
        )
        for usesOverride in [false, true] {
            let savedTarget = usesOverride ? primary : target
            let saved = DisplayRect(x: savedTarget.visibleFrame.x + 20, y: -4970, width: 900, height: 560)
            var settings = SettingsSnapshot(
                displayMode: .dedicatedBoard, targetDisplayName: savedTarget.name, targetDisplayId: savedTarget.displayId,
                boardPlacement: .window, boardWindowFrame: saved
            )
            if usesOverride { settings.cliDisplayOverride = target.name }
            var displays = [primary, target]
            let h = makeHarness(initialSettings: settings, displaysProvider: { displays })
            defer { h.overlay.stop() }
            let motion = AccessibilityMotionInput(reduceMotion: true)
            h.workspace.motionInput = motion
            h.coordinator.applyEffects([.renderBoard(h.engine.snapshot)])
            let beforeDisconnect = try XCTUnwrap(h.overlay.boardPanelForTesting).frame

            let quick = QuickControlPanel(
                callbacks: h.coordinator.buildQuickControlCallbacks(), motionInputProvider: { motion }
            )
            defer { quick.dismiss() }
            let state = h.coordinator.buildQuickControlState(displays: displays)
            let controller = SettingsWindowController(state: state, callbacks: h.coordinator.buildSettingsWindowCallbacks())
            defer { controller.close() }
            let reset = controller.boardWindowResetButtonForTesting
            quick.show(
                anchoredTo: NSRect(x: -4900, y: -4224, width: 32, height: 24),
                state: state, visibleFrameOverride: NSRect(displayRect: primaryFrame)
            )
            func refreshControls() {
                let state = h.coordinator.buildQuickControlState(displays: displays)
                quick.update(state: state)
                controller.refresh(state: state)
            }

            XCTAssertTrue(try XCTUnwrap(quick.boardWindowResetButtonForTesting).isAccessibilityEnabled())
            XCTAssertTrue(reset.isEnabled)

            displays = [primary]
            h.overlay.relayoutIfNeeded()
            refreshControls()
            XCTAssertNil(h.overlay.boardPanelForTesting)
            let disconnectedReset = try XCTUnwrap(quick.boardWindowResetButtonForTesting)
            XCTAssertFalse(disconnectedReset.isAccessibilityEnabled(), "Override: \(usesOverride)")
            XCTAssertFalse(disconnectedReset.accessibilityPerformPress(), "Override: \(usesOverride)")
            XCTAssertFalse(reset.isEnabled, "Override: \(usesOverride)")
            reset.performClick(nil)
            XCTAssertEqual(h.settings.load().boardWindowFrame, saved)
            XCTAssertEqual(h.settings.load().targetDisplayId, savedTarget.displayId)

            displays = [primary, target]
            h.overlay.relayoutIfNeeded()
            refreshControls()
            let restored = try XCTUnwrap(h.overlay.boardPanelForTesting)
            XCTAssertEqual(restored.frame, beforeDisconnect)
            XCTAssertTrue(reset.isEnabled)

            let expected = BoardWindowGeometry.defaultFrame(in: targetFrame)
            XCTAssertTrue(try XCTUnwrap(quick.boardWindowResetButtonForTesting).accessibilityPerformPress())
            XCTAssertEqual(restored.frame, NSRect(displayRect: expected))
            h.coordinator.stepResizeBoardWindow(grow: true)
            XCTAssertNotEqual(restored.frame, NSRect(displayRect: expected))
            reset.performClick(nil)
            XCTAssertEqual(restored.frame, NSRect(displayRect: expected))
            XCTAssertEqual(h.settings.load().boardWindowFrame, usesOverride ? saved : expected)

            h.coordinator.selectBoardPlacement(.fullScreen)
            refreshControls()
            XCTAssertNil(quick.boardWindowResetButtonForTesting)
            XCTAssertFalse(reset.isEnabled)
            XCTAssertEqual(restored.frame, NSRect(displayRect: targetFrame))
            XCTAssertEqual(h.settings.load().boardWindowFrame, usesOverride ? saved : expected)
        }
    }

    func testBoardWindowResetAndStepResizeRouteThroughCoordinatorAndPersist() throws {
        var initial = SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .priorityAll,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            boardPlacement: .window,
            boardWindowFrame: DisplayRect(x: -4980, y: -4970, width: 900, height: 560)
        )
        initial.toastDuration = 6.0
        let h = makeHarness(initialSettings: initial)
        defer { h.overlay.stop() }
        h.coordinator.applyEffects(h.engine.show(DoorayNotification(
            recId: 9101,
            title: "창 초기화방",
            subtitle: nil,
            body: "창 초기화 테스트",
            priority: .group,
            deliveredDate: h.clock.now(),
            isTest: true,
            channelId: "9101"
        ), bypassFilter: true))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(panel.frame, NSRect(x: -4980, y: -4970, width: 900, height: 560))
        let visible = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)

        // VoiceOver custom action on the board window → overlay → coordinator → settings.
        let grow = try XCTUnwrap(panel.accessibilityCustomActions()?.first { $0.name == "창 크게" })
        XCTAssertEqual(grow.handler?(), true)
        let grown = BoardWindowGeometry.stepResized(
            DisplayRect(x: -4980, y: -4970, width: 900, height: 560),
            grow: true,
            in: visible
        )
        XCTAssertEqual(panel.frame, NSRect(displayRect: grown))
        XCTAssertEqual(h.settings.load().boardWindowFrame, grown)

        h.coordinator.stepResizeBoardWindow(grow: false)
        XCTAssertEqual(h.settings.load().boardWindowFrame, DisplayRect(nsRect: panel.frame))
        XCTAssertEqual(panel.frame.width, 900, accuracy: 0.5)

        let expectedDefault = BoardWindowGeometry.defaultFrame(in: visible)
        h.coordinator.buildQuickControlCallbacks().onResetBoardWindowFrame()
        XCTAssertEqual(panel.frame, NSRect(displayRect: expectedDefault))
        XCTAssertEqual(h.settings.load().boardWindowFrame, expectedDefault)
        XCTAssertEqual(h.settings.load().targetDisplayId, 1)

        h.coordinator.stepResizeBoardWindow(grow: true)
        h.coordinator.buildSettingsWindowCallbacks().onResetBoardWindowFrame()
        XCTAssertEqual(h.settings.load().boardWindowFrame, expectedDefault)

        // Full-screen mode leaves the saved window frame alone.
        h.coordinator.selectBoardPlacement(.fullScreen)
        h.coordinator.stepResizeBoardWindow(grow: true)
        h.coordinator.resetBoardWindowFrame()
        XCTAssertEqual(h.settings.load().boardWindowFrame, expectedDefault)
        XCTAssertEqual(panel.frame, NSRect(displayRect: visible))
    }

    func testFocusStateAndPauseStateTransitionClearsOverridesAndNotifiesHooks() {
        let baseNow = Date(timeIntervalSince1970: 1_796_173_200)
        let h = makeHarness(
            now: baseNow,
            initialSettings: SettingsSnapshot(
                pausedUntil: baseNow.addingTimeInterval(-10),
                quietHoursOverrideUntil: baseNow.addingTimeInterval(-5),
                focusSyncOverrideUntil: baseNow.addingTimeInterval(300),
                syncWithMacOSFocus: true,
                isMacOSFocusActive: true
            )
        )
        defer { h.overlay.stop() }

        var statusUpdateCount = 0
        var rescheduleCount = 0
        h.coordinator.onStatusIconNeedsUpdate = { statusUpdateCount += 1 }
        h.coordinator.onRescheduleSnoozeTimer = { rescheduleCount += 1 }

        // Focus turning off clears focusSyncOverrideUntil, and expired timers are cleared
        h.focusWatcher.publishFocusState(false)
        let updated = h.settings.load()
        XCTAssertFalse(updated.isMacOSFocusActive)
        XCTAssertNil(updated.pausedUntil)
        XCTAssertNil(updated.quietHoursOverrideUntil)
        XCTAssertNil(updated.focusSyncOverrideUntil)
        XCTAssertFalse(h.coordinator.lastEffectivePauseState)
        XCTAssertGreaterThanOrEqual(statusUpdateCount, 1)
        XCTAssertGreaterThanOrEqual(rescheduleCount, 1)
    }

    private func bannerNote(_ id: Int64, _ text: String, room: String = "42", test: Bool = false) -> DoorayNotification {
        DoorayNotification(recId: id, title: "Room \(room)", subtitle: nil, body: text,
                           deliveredDate: Date(timeIntervalSince1970: 1_796_173_200 + Double(id)),
                           isTest: test, channelId: room)
    }

    private func drainSummaryCallbacks() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testGeneratedTagsOnlyDecorateSuccessfulBannerSummaries() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        let ai = h.summarizer
        ai.deferred = true
        h.overlay.apply([.showBanner(bannerNote(1, "공유 자료")), .showBanner(bannerNote(2, "회의 장소"))])
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let accepted = ["답장 필요", "확인 요청", "승인 요청", "장애 대응", "일정 변경", "완료"]
        for (i, tag) in (accepted + ["참고", "일정 공유", "임의", ""]).enumerated() {
            h.overlay.apply([.showBanner(bannerNote(Int64(i + 3), "업데이트 \(i)"))])
            XCTAssertNil(panel.visibleActionTag)
            let reply = try XCTUnwrap(ai.replies.last)
            reply(.success(CardSummaryResult(text: "회의 안내", actionTag: tag)))
            await drainSummaryCallbacks()
            XCTAssertEqual(panel.visibleActionTag, accepted.contains(tag) ? tag : nil)
            XCTAssertEqual(panel.notification.priority, .group)
            XCTAssertFalse(panel.hasDismissTimerForTesting)
        }
        XCTAssertEqual(h.workspace.soundCount, 0)
        h.overlay.apply([.showBanner(bannerNote(20, "긴 내용"))])
        ai.replies.last?(.success(CardSummaryResult(text: String(repeating: "일정이 변경되었습니다. ", count: 7), actionTag: "일정 변경")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.visibleActionTag, "일정 변경")
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        card.onToggleExpansion?()
        XCTAssertTrue(card.messageList?.documentView?.subviews.contains { $0.accessibilityLabel()?.contains("일정 변경") == true } == true)
        h.overlay.apply([.showBanner(bannerNote(21, "새 내용"))])
        ai.replies.last?(.success(CardSummaryResult(text: "  ", actionTag: "완료")))
        await drainSummaryCallbacks()
        XCTAssertNil(panel.summaryResult)
    }

    func testImmediateBannerSummaryUsesOnlyTextAndLeavesPriorityAndSoundAlone() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        var first = bannerNote(1, "[사진]")
        first.attachment = NotificationAttachment(title: "점검 안내", text: String(repeating: "상세 공지 ", count: 26),
                                                  titleLink: "https://example.com", colorHex: "#fff",
                                                  extraSearchableText: "excluded", previewData: Data([0]))
        h.overlay.apply([.showBanner(first), .showBanner(bannerNote(2, "네"))])
        await drainSummaryCallbacks()
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let input = try XCTUnwrap(h.summarizer.cards.first?.messages.first)
        XCTAssertEqual(input.cleanBody, "")
        XCTAssertEqual(input.attachment?.title, "점검 안내")
        XCTAssertNil(input.attachment?.titleLink)
        XCTAssertNil(input.attachment?.extraSearchableText)
        XCTAssertNil(input.attachment?.previewData)
        XCTAssertEqual(panel.summaryResult?.text, h.summarizer.nextSummary)
        XCTAssertEqual(panel.notification.priority, .group)
        XCTAssertEqual(h.workspace.soundCount, 0)
    }

    func testBannerSummaryPromptPreservesExplicitPhotoCaption() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        h.summarizer.deferred = true
        let captionText = "[사진] " + String(repeating: "배포 전 오류 화면을 확인해 주세요. ", count: 7)
        let placeholder = bannerNote(1, "[사진] capture.png")
        var caption = bannerNote(2, captionText)
        caption.isCaptionedPhoto = true
        h.overlay.apply([.showBanner(placeholder)])
        XCTAssertTrue(h.summarizer.cards.isEmpty)
        h.overlay.apply([.showBanner(caption)])

        let input = try XCTUnwrap(h.summarizer.cards.last)
        for compact in [false, true] {
            let prompt = AppleIntelligenceSummarizer.buildPrompt(for: input, compact: compact)
            XCTAssertTrue(prompt.contains("[사진] 배포 전 오류 화면을 확인해 주세요."))
            XCTAssertFalse(prompt.contains("capture.png"))
        }
    }

    func testBannerSummaryKeepsURLsWithProseAndRejectsObsoleteURLResult() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        let ai = h.summarizer
        ai.deferred = true
        let link = "https://example.invalid/a"
        let replacement = "https://example.invalid/b"
        let detail = String(repeating: " Check the figures.", count: 6)

        let title = "Drafts \(link)"
        let date = h.clock.now()
        var note = DoorayNotification(
            recId: 1, title: title, subtitle: nil,
            body: "Review the draft \(link).\(detail) ![image](https://example.invalid/image.png)",
            sender: "Editor \(link)", deliveredDate: date, isTest: false, channelId: "42"
        )
        note.attachment = NotificationAttachment(
            title: "Draft \(link)", text: "Read \(link)", titleLink: nil, colorHex: nil
        )
        let linkOnly = DoorayNotification(
            recId: 2, title: title, subtitle: nil, body: "  HTTPS://example.invalid/only  ",
            deliveredDate: date.addingTimeInterval(-1), isTest: false, channelId: "42"
        )
        h.overlay.apply([.showBanner(linkOnly)])
        XCTAssertTrue(ai.calls.isEmpty)
        h.overlay.apply([.showBanner(note)])

        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let input = try XCTUnwrap(ai.cards.last)
        XCTAssertEqual(panel.coalescedMessageCount, 2)
        XCTAssertEqual(input.messages.map(\.id), [note.id])
        for compact in [false, true] {
            let prompt = AppleIntelligenceSummarizer.buildPrompt(for: input, compact: compact)
            XCTAssertTrue(prompt.contains("대화방: Drafts \(link)"))
            XCTAssertTrue(prompt.contains("- Editor \(link): Review the draft \(link)."))
            XCTAssertTrue(prompt.contains("[첨부: Draft \(link) / Read \(link)]"))
            XCTAssertFalse(prompt.contains("image.png"))
        }

        let obsolete = try XCTUnwrap(ai.replies.last)
        note.cleanBody = "Review the draft \(replacement).\(detail)"
        h.overlay.apply([.updateBanner(note)])
        XCTAssertEqual(ai.calls.count, 2)
        XCTAssertEqual(ai.cancelled, [panel.summaryCardID])
        let current = try XCTUnwrap(ai.replies.last)
        obsolete(.success(CardSummaryResult(text: "Obsolete draft")))
        await drainSummaryCallbacks()
        XCTAssertNil(panel.summaryResult)
        current(.success(CardSummaryResult(text: "Updated draft")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.summaryResult?.text, "Updated draft")
    }

    func testBoardSummaryPromptAndRequestSurvivePausedReplay() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, isPaused: true, enableOnDeviceSummary: true
        ))
        defer { h.overlay.stop() }
        h.summarizer.deferred = true
        func note(_ id: Int64) -> DoorayNotification {
            let time = (32...34).contains(id) ? 32 : id == 37 ? 36 : id
            var message = DoorayNotification(
                recId: id, title: "Release", subtitle: nil, body: "Review deployment stage \(id)",
                sender: "Alex", deliveredDate: h.clock.now().addingTimeInterval(Double(time)),
                isTest: false, channelId: "42"
            )
            if id == 34 { message.channelSeq = id }
            return message
        }

        h.coordinator.handleWatcherEvent(.notifications((1...3).map(note)))
        h.coordinator.resumePause()
        h.coordinator.handleWatcherEvent(.notifications((31...38).map(note)))

        let sent = try XCTUnwrap(h.summarizer.cards.last)
        func promptRows(_ card: ChannelCard, compact: Bool) -> [Substring] {
            AppleIntelligenceSummarizer.buildPrompt(for: card, compact: compact)
                .split(separator: "\n").filter { $0.hasPrefix("- ") }
        }
        XCTAssertEqual(promptRows(sent, compact: false).map(String.init),
                       [32, 34, 35, 37, 36, 38].map { "- Alex: Review deployment stage \($0)" })
        XCTAssertEqual(promptRows(sent, compact: true).map(String.init),
                       [37, 36, 38].map { "- Alex: Review deployment stage \($0)" })
        let requestCount = h.summarizer.cards.count

        h.coordinator.showPausedArrivals()
        let replayed = try XCTUnwrap(h.engine.snapshot.cards.first)
        XCTAssertEqual(replayed.messages.map(\.recId), [38, 36, 37, 35, 34, 3, 2, 1])
        for compact in [false, true] {
            XCTAssertEqual(promptRows(replayed, compact: compact), promptRows(sent, compact: compact))
        }
        XCTAssertEqual(h.summarizer.cards.count, requestCount)
        XCTAssertTrue(h.summarizer.cancelled.isEmpty)
    }

    func testBannerSummaryUsesActualInputAndRejectsOutOfOrderReplies() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 10, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        let ai = h.summarizer
        ai.deferred = true
        let first = bannerNote(1, String(repeating: "가", count: 30))
        var second = bannerNote(2, String(repeating: "나", count: 29))
        h.overlay.apply([.showBanner(first), .showBanner(second)])
        XCTAssertTrue(ai.cards.isEmpty)
        second.cleanBody += "나"
        h.overlay.apply([.updateBanner(second)])
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let id = panel.summaryCardID
        XCTAssertEqual(ai.cards.map(\.id), [id])
        second.attachment = NotificationAttachment(title: nil, text: nil, titleLink: "https://example.com", colorHex: nil,
                                                   extraSearchableText: "excluded", previewData: Data([0]))
        h.overlay.apply([.updateBanner(second)])
        XCTAssertEqual(ai.cards.count, 1)
        second.cleanBody = String(repeating: "다", count: 30)
        h.overlay.apply([.updateBanner(second)])
        XCTAssertEqual(ai.cancelled, [id])
        XCTAssertEqual(ai.cards.count, 2)
        XCTAssertNil(ai.cards.last?.messages.first?.attachment)
        XCTAssertNotEqual(ai.calls[0].fingerprint, ai.calls[1].fingerprint)
        let other = (3...5).map { bannerNote(Int64($0), "자료 수정 \($0)", room: "43") }
        h.overlay.apply(other.map(BoardEffect.showBanner))
        XCTAssertEqual(ai.cards.count, 3)
        XCTAssertEqual(ai.cards[2].messages.map(\.id), other.reversed().map(\.id))
        XCTAssertNotEqual(ai.cards[2].id, id)
        ai.replies[2](.failed)
        ai.replies[1](.success(CardSummaryResult(text: "요약: 새 결과")))
        ai.replies[0](.success(CardSummaryResult(text: "오래된 결과")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.summaryResult?.text, "새 결과")
        XCTAssertTrue(panel.hasDismissTimerForTesting)
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        h.overlay.refreshBannerSummaries()
        XCTAssertEqual(ai.cards.count, 3)
        h.overlay.apply([.showBanner(bannerNote(6, "네"))])
        XCTAssertNil(panel.summaryResult)
        XCTAssertEqual(ai.cards.count, 4)
        h.coordinator.toggleEnableOnDeviceSummary()
        XCTAssertEqual(ai.cancelled.last, id)
        ai.replies[3](.success(CardSummaryResult(text: "늦은 결과")))
        await Task.yield()
        XCTAssertNil(panel.summaryResult)
        h.coordinator.toggleEnableOnDeviceSummary()
        XCTAssertEqual(ai.cards.count, 6)
        h.coordinator.handleScreenLocked()
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        ai.replies[4](.success(CardSummaryResult(text: "잠금 이후")))
        await Task.yield()
        XCTAssertNil(panel.summaryResult)
    }

    func testBannerKeepsLastSummaryOnlyWhileReplacementIsSafe() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        let ai = h.summarizer
        ai.deferred = true
        let first = bannerNote(1, String(repeating: "자료 검토 ", count: 15))
        var latest = bannerNote(2, String(repeating: "배포 안내 ", count: 15))
        func attachment(_ text: String, preview: Data? = nil) -> NotificationAttachment {
            NotificationAttachment(title: "배포", text: text, titleLink: nil, colorHex: nil, previewData: preview)
        }
        latest.attachment = attachment("승인 요청")
        h.overlay.apply([.showBanner(first), .showBanner(latest)])
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        try XCTUnwrap(ai.replies.last)(.success(CardSummaryResult(text: "배포 승인 요청", actionTag: "승인 요청")))
        await drainSummaryCallbacks()
        let previousSummary = try XCTUnwrap(panel.summaryResult)
        XCTAssertEqual(panel.visibleActionTag, "승인 요청")

        latest.attachment = attachment("승인 요청", preview: Data([0]))
        h.overlay.apply([.updateBanner(latest)])
        XCTAssertEqual(ai.calls.count, 1)
        XCTAssertEqual(panel.summaryResult, previousSummary)

        latest.attachment = attachment("보류 요청", preview: Data([0]))
        h.overlay.apply([.updateBanner(latest)])
        XCTAssertEqual(ai.calls.count, 2)
        XCTAssertEqual(panel.summaryResult, previousSummary)
        XCTAssertEqual(panel.visibleActionTag, "승인 요청")
        let superseded = try XCTUnwrap(ai.replies.last)
        latest.attachment = attachment("취소 요청", preview: Data([0]))
        h.overlay.apply([.updateBanner(latest)])
        XCTAssertEqual(ai.calls.count, 3)
        XCTAssertEqual(ai.cancelled, [panel.summaryCardID])
        XCTAssertEqual(panel.summaryResult, previousSummary)
        let current = try XCTUnwrap(ai.replies.last)
        superseded(.success(CardSummaryResult(text: "보류 요청")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.summaryResult, previousSummary)
        current(.success(CardSummaryResult(text: "배포 취소 요청", actionTag: "확인 요청")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.summaryResult?.text, "배포 취소 요청")
        XCTAssertEqual(panel.visibleActionTag, "확인 요청")

        // The body is still eligible, but keeping the summary would expose the removed attachment.
        latest.attachment = nil
        h.overlay.apply([.updateBanner(latest)])
        XCTAssertEqual(ai.calls.count, 4)
        XCTAssertNil(panel.summaryResult)
        XCTAssertNil(panel.visibleActionTag)
        try XCTUnwrap(ai.replies.last)(.success(CardSummaryResult(text: "배포 안내", actionTag: "확인 요청")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.summaryResult?.text, "배포 안내")

        latest.cleanBody = String(repeating: "배포 완료 ", count: 15)
        h.overlay.apply([.updateBanner(latest)])
        XCTAssertEqual(ai.calls.count, 5)
        XCTAssertEqual(panel.summaryResult?.text, "배포 안내")
        h.settings.update { $0.privacyModeEnabled = true }
        h.overlay.refreshAppearance()
        XCTAssertNil(panel.summaryResult)
        XCTAssertNil(panel.visibleActionTag)
        try XCTUnwrap(ai.replies.last)(.success(CardSummaryResult(text: "가리기 전 내용")))
        await drainSummaryCallbacks()
        XCTAssertNil(panel.summaryResult)
    }

    func testBannerClearsSummaryWhenConversationScopeOrSourceRowsChange() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        let ai = h.summarizer
        ai.deferred = true
        var notes = (1...3).map { bannerNote(Int64($0), String(repeating: "자료 \($0) 검토 ", count: 12)) }
        h.overlay.apply(notes.map(BoardEffect.showBanner))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        try XCTUnwrap(ai.replies.last)(.success(CardSummaryResult(text: "이전 대화 자료")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.summaryResult?.text, "이전 대화 자료")

        notes[2].cleanBody = String(repeating: "자료 3 승인 ", count: 12)
        h.overlay.apply([.updateBanner(notes[2])])
        let oldReply = try XCTUnwrap(ai.replies.last)
        // The same displayed text and delivery IDs can be reclassified under a different scope.
        for i in notes.indices { notes[i].tenantHost = "example.invalid" }
        h.overlay.apply(notes.map(BoardEffect.updateBanner))
        XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === panel)
        XCTAssertEqual(ai.calls.count, 3)
        XCTAssertEqual(ai.cancelled, [panel.summaryCardID])
        XCTAssertNil(panel.summaryResult)
        oldReply(.success(CardSummaryResult(text: "이전 범위 결과")))
        await drainSummaryCallbacks()
        XCTAssertNil(panel.summaryResult)
        try XCTUnwrap(ai.replies.last)(.success(CardSummaryResult(text: "자료 1, 2, 3")))
        await drainSummaryCallbacks()
        XCTAssertEqual(panel.summaryResult?.text, "자료 1, 2, 3")

        h.overlay.apply([.dismissBanner(notes[0].id)])
        XCTAssertEqual(ai.calls.count, 4)
        XCTAssertEqual(panel.coalescedMessageCount, 2)
        XCTAssertNil(panel.summaryResult)
    }

    func testBoardSummaryTimeoutReachesTheEngineAsRetryable() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        h.summarizer.deferred = true
        for (index, outcome) in [CardSummaryOutcome.timedOut, .failed].enumerated() {
            h.coordinator.applyEffects(h.engine.show(bannerNote(Int64(index + 1), String(repeating: "가", count: 200 + index))))
            let call = try XCTUnwrap(h.summarizer.calls.last)
            XCTAssertEqual(h.summarizer.calls.count, index + 1)
            h.summarizer.replies[index](outcome)
            await drainSummaryCallbacks()
            XCTAssertEqual(h.engine.isAwaitingSummaryRetry(fingerprint: call.fingerprint), outcome == .timedOut)
        }
    }

    func testBannerSummaryExcludesAcknowledgmentWithVariationSelector() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        h.summarizer.deferred = true
        let first = bannerNote(1, "Review the draft")
        let second = bannerNote(2, "Update the chart")
        let bareHeart = bannerNote(3, "❤")
        let emojiHeart = bannerNote(4, "❤️")
        h.overlay.apply([first, second, bareHeart].map(BoardEffect.showBanner))
        XCTAssertTrue(h.summarizer.cards.isEmpty)
        h.overlay.apply([.showBanner(emojiHeart)])
        XCTAssertEqual(h.summarizer.cards.count, 0)

        h.overlay.apply([.showBanner(bannerNote(5, "👍 👍"))])
        XCTAssertTrue(h.summarizer.cards.isEmpty)

        let third = bannerNote(6, "Share the result")
        h.overlay.apply([.showBanner(third)])
        XCTAssertEqual(h.summarizer.cards.count, 1)
        XCTAssertEqual(h.summarizer.cards.last?.messages.map(\.recId), [third.recId, second.recId, first.recId])
    }

    func testBannerSummaryFiltersAndEligibilityTransitions() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        let ai = h.summarizer
        ai.deferred = true
        h.overlay.apply(["네", "감사합니다", "[사진]", "[스티커]"].enumerated().map {
            .showBanner(bannerNote(Int64($0.offset + 1), $0.element))
        })
        h.overlay.apply((5...7).map { .showBanner(bannerNote(Int64($0), "테스트용 대화", room: "99", test: true)) })
        XCTAssertTrue(ai.cards.isEmpty)
        ai.isAvailable = false
        h.overlay.apply((8...15).map { .showBanner(bannerNote(Int64($0), "내용 \($0)")) })
        XCTAssertTrue(ai.calls.isEmpty)
        ai.isAvailable = true
        h.overlay.refreshBannerSummaries()
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(ai.cards.first?.messages.map(\.recId), [15, 14, 13, 12, 11, 10])
        ai.isThrottled = true
        h.coordinator.handleLowPowerModeChanged(true)
        XCTAssertNil(panel.summaryInput)
        ai.isThrottled = false
        h.coordinator.handleLowPowerModeChanged(false)
        XCTAssertEqual(ai.calls.count, 2)
        h.overlay.setDisplaySleeping(true)
        XCTAssertNil(panel.summaryInput)
        h.overlay.setDisplaySleeping(false)
        XCTAssertEqual(ai.calls.count, 3)
        h.settings.update { $0.isPaused = true }
        h.coordinator.handlePauseStateTransition()
        XCTAssertNil(panel.summaryInput)
        h.settings.update { $0.isPaused = false }
        h.coordinator.handlePauseStateTransition()
        XCTAssertEqual(ai.calls.count, 4)
        h.coordinator.handleMemoryPressure(critical: true)
        XCTAssertNil(panel.summaryInput)
        h.overlay.refreshBannerSummaries()
        ai.replies[4](.transientSkip)
        await Task.yield()
        h.overlay.refreshBannerSummaries()
        XCTAssertEqual(ai.calls.count, 5)
        h.settings.update { $0.privacyModeEnabled = true }
        h.overlay.refreshAppearance()
        XCTAssertNil(panel.summaryInput)
        h.settings.update { $0.privacyModeEnabled = false }
        h.overlay.refreshAppearance()
        XCTAssertEqual(ai.calls.count, 6)
        h.settings.update { $0.displayMode = .dedicatedBoard }
        h.overlay.refreshBannerSummaries()
        XCTAssertNil(panel.summaryInput)
        h.settings.update { $0.displayMode = .banner }
        h.overlay.refreshBannerSummaries()
        panel.onDismissRequested?(panel)
        ai.replies.last?(.success(CardSummaryResult(text: "닫힌 뒤")))
        await Task.yield()
        XCTAssertNil(panel.summaryResult)
        XCTAssertFalse(panel.hasDismissTimerForTesting)
        XCTAssertFalse(h.overlay.activeBannerPanelsForTesting.contains { $0 === panel })
    }

    func testReactionOnlyRepliesDoNotStartBoardSummaryOrShowLoading() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "Offscreen Display", targetDisplayId: 1,
            enableOnDeviceSummary: true
        ))
        defer { h.overlay.stop() }
        h.summarizer.deferred = true

        let cases: [(room: String, replies: [String], shouldSummarize: Bool)] = [
            ("41", ["👍", "👍", "👍"], false),
            ("42", ["👍 👍", "👍 👍", "👍 👍"], false),
            ("43", ["👍🏽 👩‍💻", "❤️\t👍", "❤\u{FE0E} 👩‍💻"], false),
            ("44", ["👍 점검 요청", "👍 배포 중단", "👍 로그 확인"], true),
        ]
        for (index, scenario) in cases.enumerated() {
            let notes = scenario.replies.enumerated().map { offset, body in
                bannerNote(Int64(index * 10 + offset + 1), body, room: scenario.room)
            }
            h.coordinator.handleWatcherEvent(.notifications(notes))
            let card = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == scenario.room })
            let expectedIDs = scenario.shouldSummarize ? notes.reversed().map(\.id) : []
            let requests = h.summarizer.cards.filter { $0.channelId == scenario.room }
            XCTAssertEqual(requests.flatMap { $0.messages.map(\.id) }, expectedIDs, scenario.room)
            let isLoading = h.overlay.boardPanelForTesting?.cardViewsForTesting.contains {
                $0.summaryLabelTextForTesting == "요약 생성 중…"
            }
            XCTAssertEqual(isLoading, scenario.shouldSummarize, scenario.room)
            XCTAssertEqual(card.isSummarizing, scenario.shouldSummarize, scenario.room)
        }

        let reply = try XCTUnwrap(h.summarizer.replies.last)
        reply(.success(CardSummaryResult(text: "배포 중단 및 로그 확인")))
        await drainSummaryCallbacks()
        let mixed = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == "44" })
        XCTAssertEqual(mixed.summaryText, "배포 중단 및 로그 확인")
        XCTAssertFalse(mixed.isSummarizing)
    }

    func testRevertedBoardSummaryIgnoresCancelledAttemptWithSameInput() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        defer { h.overlay.stop() }
        h.summarizer.deferred = true
        let approval = NotificationAttachment(title: nil, text: "승인 요청", titleLink: nil, colorHex: nil)
        let cancellation = NotificationAttachment(title: nil, text: "취소 요청", titleLink: nil, colorHex: nil)
        let notification = DoorayNotification(
            recId: 301, title: "개발팀", subtitle: nil, body: String(repeating: "배포 여부를 검토합니다. ", count: 10),
            sender: "참여자 A", priority: .group, deliveredDate: h.clock.now(), isTest: false,
            channelId: "50", attachment: approval
        )
        h.coordinator.handleWatcherEvent(.notifications([notification]))
        for attachment in [cancellation, approval] {
            h.coordinator.applyEffects(h.engine.applyAttachment(notificationId: notification.id, channelId: notification.channelId, attachment: attachment).effects)
        }

        let original = try XCTUnwrap(h.summarizer.replies.first)
        let revised = try XCTUnwrap(h.summarizer.replies.dropFirst().first)
        let reverted = try XCTUnwrap(h.summarizer.replies.dropFirst(2).first)
        let id = try XCTUnwrap(h.engine.snapshot.cards.first?.id)
        XCTAssertEqual(h.summarizer.calls.map(\.cardId), [id, id, id])
        XCTAssertEqual(h.summarizer.cancelled, [id, id])
        XCTAssertEqual(h.summarizer.calls.first?.fingerprint, h.summarizer.calls.last?.fingerprint)

        original(.transientSkip)
        revised(.success(CardSummaryResult(text: "취소 요청")))
        await drainSummaryCallbacks()
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, true)
        XCTAssertNil(h.engine.snapshot.cards.first?.summaryText)

        h.coordinator.applyEffects(h.engine.refreshSummariesForSettingsChange())
        XCTAssertEqual(h.summarizer.calls.count, 3)
        reverted(.success(CardSummaryResult(text: "승인 요청")))
        await drainSummaryCallbacks()
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)
        XCTAssertEqual(h.engine.snapshot.cards.first?.summaryText, "승인 요청")
    }

    func testSavingMentionKeywordsPreservesSummaryOnlyForRetainedBoardMessages() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "Offscreen Display", targetDisplayId: 1,
            enableOnDeviceSummary: true
        ))
        defer { h.overlay.stop() }
        let ai = h.summarizer
        ai.deferred = true

        func note(_ id: Int64, keyword: String) -> DoorayNotification {
            DoorayNotification(recId: id, title: "Release", subtitle: nil,
                               body: "\(keyword) " + String(repeating: "Review the release plan before deployment. ", count: 4),
                               sender: "Participant", priority: .group,
                               deliveredDate: h.clock.now().addingTimeInterval(Double(id)), isTest: false, channelId: "50")
        }
        func view() throws -> BoardCardView {
            try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first)
        }
        func expectSummary(_ text: String, _ tag: String) throws {
            XCTAssertEqual(try view().summaryLabelTextForTesting, text)
            XCTAssertEqual(try view().summaryActionTagTextForTesting, tag)
        }

        let owner = note(301, keyword: "@owner")
        let team = note(302, keyword: "@team")
        h.coordinator.handleWatcherEvent(.notifications([owner]))
        try XCTUnwrap(ai.replies.first)(.success(CardSummaryResult(text: "Review deployment", actionTag: "확인 요청")))
        await drainSummaryCallbacks()
        try expectSummary("Review deployment", "확인 요청")

        h.coordinator.handleWatcherEvent(.notifications([team]))
        let superseded = try XCTUnwrap(ai.replies.dropFirst().first)
        let cardID = try XCTUnwrap(h.engine.snapshot.cards.first?.id)
        h.coordinator.updateMentionKeywords(["@owner", "@team"])

        XCTAssertEqual(h.engine.snapshot.cards.first?.messages.map(\.id), [team.id, owner.id])
        XCTAssertEqual(h.engine.snapshot.cards.first?.messages.map(\.priority), [.mention, .mention])
        XCTAssertEqual(ai.calls.count, 3)
        XCTAssertEqual(ai.cancelled, [cardID])
        XCTAssertNotEqual(ai.calls.dropFirst().first?.fingerprint, ai.calls.last?.fingerprint)
        let replacement = try XCTUnwrap(ai.replies.dropFirst(2).first)
        try expectSummary("Review deployment", "확인 요청")

        superseded(.success(CardSummaryResult(text: "Obsolete result", actionTag: "승인 요청")))
        await drainSummaryCallbacks()
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, true)
        try expectSummary("Review deployment", "확인 요청")

        h.coordinator.setPrivacyMode(true)
        XCTAssertNil(try view().summaryActionTagTextForTesting)
        XCTAssertTrue((try view().summaryLabelTextForTesting ?? "").isEmpty)
        replacement(.success(CardSummaryResult(text: "Review both deployment requests", actionTag: "답장 필요")))
        await drainSummaryCallbacks()
        XCTAssertNil(try view().summaryActionTagTextForTesting)
        XCTAssertTrue((try view().summaryLabelTextForTesting ?? "").isEmpty)
        h.coordinator.setPrivacyMode(false)
        try expectSummary("Review both deployment requests", "답장 필요")

        h.coordinator.selectFilterMode(.dmAndMentionOnly)
        h.coordinator.updateMentionKeywords(["@owner"])
        XCTAssertEqual(h.engine.snapshot.cards.first?.messages.map(\.id), [owner.id])
        XCTAssertNil(h.engine.snapshot.cards.first?.summaryText)
        XCTAssertNil(try view().summaryActionTagTextForTesting)
        XCTAssertNotEqual(try view().summaryLabelTextForTesting, "Review both deployment requests")
        XCTAssertEqual(ai.calls.count, 4)
        try XCTUnwrap(ai.replies.dropFirst(3).first)(.success(CardSummaryResult(text: "Review the owner request", actionTag: "완료")))
        await drainSummaryCallbacks()
        try expectSummary("Review the owner request", "완료")
    }

    func testMemoryPressureDiscardsOnlyPreCriticalAttachmentResults() async throws {
        for critical in [false, true] {
            for alreadyPosted in [false, true] {
                let settings = SettingsSnapshot(
                    displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: ["@dev"],
                    playSoundOnHighPriority: true
                )
                let h = makeHarness(initialSettings: settings)
                defer { h.overlay.stop() }

                func webhook(_ id: Int64) -> DoorayNotification {
                    NotificationClassifier.makeNotification(
                        recId: id, title: "Dooray! News", subtitle: nil, body: "build-\(id)",
                        deliveredDate: h.clock.now(), isTest: false, channelId: "\(id)", rule: settings.mentionRule
                    )
                }
                func drain() async {
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                }
                func visible(_ id: UUID) throws -> DoorayNotification {
                    try XCTUnwrap(h.engine.snapshot.cards.flatMap(\.messages).first { $0.id == id })
                }

                let original = webhook(301)
                let attachment = NotificationAttachment(title: "Build", text: "@dev review", titleLink: nil, colorHex: nil)
                h.enricher.deferEnrichment = !alreadyPosted
                h.enricher.nextResult = attachment
                h.coordinator.handleWatcherEvent(.notifications([original]))
                XCTAssertEqual(h.enricher.enrichCalls.map(\.0), [original.id])
                XCTAssertEqual(try visible(original.id).priority, .bot)
                XCTAssertNil(try visible(original.id).attachment)
                XCTAssertEqual(h.workspace.soundCount, 0)

                h.coordinator.handleMemoryPressure(critical: critical)
                if !alreadyPosted { try h.enricher.complete(original.id, with: attachment) }
                await drain()

                XCTAssertEqual(try visible(original.id).priority, critical ? .bot : .mention)
                XCTAssertEqual(try visible(original.id).attachment, critical ? nil : attachment)
                XCTAssertEqual(h.workspace.soundCount, critical ? 0 : 1)

                if critical {
                    let fresh = webhook(302)
                    h.enricher.deferEnrichment = false
                    h.coordinator.handleWatcherEvent(.notifications([fresh]))
                    await drain()
                    XCTAssertEqual(try visible(fresh.id).attachment, attachment)
                    XCTAssertEqual(try visible(fresh.id).priority, .mention)
                    XCTAssertEqual(h.workspace.soundCount, 1)
                    XCTAssertNil(try visible(original.id).attachment)
                }
            }
        }
    }

    func testCriticalMemoryPressureStopsBoardSummaryAndIgnoresLateResult() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "Offscreen Display", targetDisplayId: 1,
            enableOnDeviceSummary: true
        ))
        defer { h.overlay.stop() }
        h.summarizer.deferred = true
        let note = DoorayNotification(
            recId: 301, title: "Release", subtitle: nil, body: String(repeating: "Review the deployment plan. ", count: 8),
            sender: "Participant", priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "50"
        )
        h.coordinator.handleWatcherEvent(.notifications([note]))
        let first = try XCTUnwrap(h.summarizer.replies.first)
        func label() -> String? {
            h.overlay.boardPanelForTesting?.cardViewsForTesting.first?.summaryLabelTextForTesting
        }
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, true)
        XCTAssertEqual(label(), "요약 생성 중…")

        h.coordinator.handleMemoryPressure(critical: false)
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, true)
        first(.transientSkip)
        await drainSummaryCallbacks()
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)

        h.coordinator.applyEffects(h.engine.refreshSummariesForSettingsChange())
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, true)
        let cancelled = try XCTUnwrap(h.summarizer.replies.last)
        XCTAssertEqual(h.summarizer.calls.count, 2)
        h.coordinator.handleMemoryPressure(critical: true)
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)
        XCTAssertNotEqual(label(), "요약 생성 중…")
        XCTAssertEqual(h.summarizer.purgeCalls, [false, true])
        XCTAssertEqual(h.summarizer.calls.count, 2)

        // A successful result may already be queued when the adapter is purged.
        cancelled(.success(CardSummaryResult(text: "Obsolete result")))
        await drainSummaryCallbacks()
        XCTAssertNil(h.engine.snapshot.cards.first?.summaryText)
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)

        h.coordinator.applyEffects(h.engine.refreshSummariesForSettingsChange())
        XCTAssertEqual(h.summarizer.calls.count, 3)
        XCTAssertEqual(h.summarizer.calls.first?.fingerprint, h.summarizer.calls.last?.fingerprint)
        try XCTUnwrap(h.summarizer.replies.last)(.success(CardSummaryResult(text: "Review deployment")))
        await drainSummaryCallbacks()
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)
        XCTAssertEqual(label(), "Review deployment")
    }

    func testOnDeviceSummaryCoordinatorAndCardStripWiring() throws {
        let baseNow = Date(timeIntervalSince1970: 1_796_173_200)
        let h = makeHarness(
            now: baseNow,
            initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                filterMode: .priorityAll,
                targetDisplayName: "Offscreen Display",
                targetDisplayId: 1,
                enableOnDeviceSummary: true
            )
        )
        defer { h.overlay.stop() }

        let rule = h.settings.load().mentionRule
        let msgs = [
            NotificationClassifier.makeNotification(recId: 301, title: "배포 채널", subtitle: nil, body: "김개발: 빌드 시작", deliveredDate: baseNow, isTest: false, channelId: "c-sum", rule: rule),
            NotificationClassifier.makeNotification(recId: 302, title: "배포 채널", subtitle: nil, body: "박리드: 테스트 통과", deliveredDate: baseNow.addingTimeInterval(2), isTest: false, channelId: "c-sum", rule: rule),
            NotificationClassifier.makeNotification(recId: 303, title: "배포 채널", subtitle: nil, body: "이운영: 승인 부탁합니다", deliveredDate: baseNow.addingTimeInterval(4), isTest: false, channelId: "c-sum", rule: rule),
        ]
        h.coordinator.handleWatcherEvent(.notifications(msgs))
        XCTAssertEqual(h.summarizer.calls.count, 1)
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, true)

        let loadingCard = try XCTUnwrap(h.engine.snapshot.cards.first)
        let loadingCardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 220),
            card: loadingCard,
            isHighlighted: false,
            scale: .medium,
            motionInputProvider: { AccessibilityMotionInput() },
            onActivate: { _ in },
            onDismiss: {},
            onMute: { _ in },
            onTogglePin: {},
            onOpenAttachmentLink: { _ in }
        )
        XCTAssertEqual(loadingCardView.summaryBadgeTextForTesting, "AI 요약")
        XCTAssertEqual(loadingCardView.summaryLabelTextForTesting, "요약 생성 중…")

        let exp = expectation(description: "DispatchQueue.main applies card summary")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 30)

        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)
        XCTAssertEqual(h.engine.snapshot.cards.first?.summaryText, "배포 PR 리뷰 및 승인 요청")

        let card = h.engine.snapshot.cards.first!
        let cardView = BoardCardView(
            frame: NSRect(x: 0, y: 0, width: 480, height: 220),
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
        XCTAssertEqual(cardView.summaryBadgeTextForTesting, "AI 요약")
        XCTAssertEqual(cardView.summaryLabelTextForTesting, "배포 PR 리뷰 및 승인 요청")
        XCTAssertEqual(cardView.summaryLabelMaxLinesForTesting, 2)

        h.coordinator.toggleEnableOnDeviceSummary()
        XCTAssertFalse(h.settings.load().enableOnDeviceSummary)
        XCTAssertNil(h.engine.snapshot.cards.first?.summaryText)
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)

        // When summarizer is unavailable, toggling on must NOT leave card stuck in loading state
        h.summarizer.isAvailable = false
        h.coordinator.toggleEnableOnDeviceSummary()
        XCTAssertTrue(h.settings.load().enableOnDeviceSummary)
        XCTAssertEqual(h.engine.snapshot.cards.first?.isSummarizing, false)

        h.coordinator.handleMemoryPressure(critical: true)
        XCTAssertEqual(h.summarizer.purgeCalls, [true])
    }

    func testLaunchAtLoginCoordinatorToggleAndGuards() {
        let h = makeHarness()
        defer { h.overlay.stop() }

        // 1. Eligible -> register -> .enabled -> toggle again -> .notRegistered
        XCTAssertEqual(h.coordinator.loginItemMenuState()?.isChecked, false)
        XCTAssertEqual(h.coordinator.toggleLaunchAtLogin(), .updated(.enabled))
        XCTAssertEqual(h.loginItem.registerCount, 1)
        XCTAssertEqual(h.coordinator.loginItemMenuState()?.isChecked, true)
        XCTAssertEqual(h.coordinator.toggleLaunchAtLogin(), .updated(.notRegistered))
        XCTAssertEqual(h.loginItem.unregisterCount, 1)

        // 2. Requires approval on register -> opens System Settings Login Items
        h.loginItem.registerNextStatus = .requiresApproval
        XCTAssertEqual(h.coordinator.toggleLaunchAtLogin(), .requiresApproval)
        XCTAssertEqual(h.loginItem.openSettingsCount, 1)
        XCTAssertEqual(h.coordinator.loginItemMenuState()?.isMixed, true)
        XCTAssertEqual(h.coordinator.toggleLaunchAtLogin(), .requiresApproval)
        XCTAssertEqual(h.loginItem.openSettingsCount, 2)

        // 3. DMG mounted volume blocks register before calling SMAppService
        h.loginItem.status = .notRegistered
        h.loginItem.locationState = .mountedVolume
        XCTAssertEqual(h.coordinator.toggleLaunchAtLogin(), .blockedByLocation(.mountedVolume))
        XCTAssertEqual(h.loginItem.registerCount, 2)

        // 4. A configured legacy plist blocks new registration without assuming a running job.
        h.loginItem.locationState = .eligible
        let legacyPath = "/Users/tester/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist"
        h.loginItem.legacyLaunchAgentPath = legacyPath
        XCTAssertEqual(h.coordinator.loginItemMenuState()?.isChecked, true)
        XCTAssertEqual(h.coordinator.toggleLaunchAtLogin(), .legacyLaunchAgentConfigured(plistPath: legacyPath))
        XCTAssertEqual(h.loginItem.status, .notRegistered)
        XCTAssertEqual(h.loginItem.registerCount, 2)
        XCTAssertEqual(h.loginItem.unregisterCount, 1)
    }

    func testAppUpdaterHybridModeAAndModeBWiring() {
        let h = makeHarness()
        defer { h.overlay.stop() }

        let release = AppReleaseInfo(
            tagName: "v1.12.0",
            version: "1.12.0",
            releasePageURL: URL(string: "https://github.com/DdangJin/dooray-board/releases/tag/v1.12.0")!,
            dmgDownloadURL: URL(string: "https://github.com/DdangJin/dooray-board/releases/download/v1.12.0/DoorayBoard-1.12.0-universal.dmg")!,
            dmgFilename: "DoorayBoard-1.12.0-universal.dmg",
            sha256SumsURL: URL(string: "https://github.com/DdangJin/dooray-board/releases/download/v1.12.0/SHA256SUMS.txt")!
        )
        h.updater.checkResult = .success(release)

        let checkExp = expectation(description: "update check finishes")
        h.coordinator.checkForUpdates(userInitiated: true) { _ in
            checkExp.fulfill()
        }
        wait(for: [checkExp], timeout: 30)

        XCTAssertEqual(h.updater.checkCalls, 1)
        XCTAssertEqual(h.coordinator.updateStatus, .updateAvailable(release))

        // Mode A: open release page
        XCTAssertTrue(h.coordinator.openReleasePage(for: release))
        XCTAssertEqual(h.workspace.openedURLs, [release.releasePageURL])

        // Mode B failure restores .updateAvailable so Mode A fallback remains available
        h.updater.installResult = .failure(.checksumMismatch)
        let failExp = expectation(description: "mode B fails safely")
        var failResult: Result<AppUpdateInstallResult, AppUpdateError>?
        h.coordinator.installUpdateInApp(release) { res in
            failResult = res
            failExp.fulfill()
        }
        wait(for: [failExp], timeout: 30)
        XCTAssertEqual(failResult, .failure(.checksumMismatch))
        XCTAssertEqual(h.coordinator.updateStatus, .updateAvailable(release))

        // Mode B success leaves a restart pending for the replaced bundle.
        let installed = AppUpdateInstallResult(installedVersion: "1.12.0", bundlePath: "/Applications/DoorayBoard.app", bundleFileIdentity: "1:2:3", executableEvidence: "fixture-executable")
        h.updater.installResult = .success(installed)
        let okExp = expectation(description: "mode B succeeds")
        var okResult: Result<AppUpdateInstallResult, AppUpdateError>?
        h.coordinator.installUpdateInApp(release) { res in
            okResult = res
            okExp.fulfill()
        }
        wait(for: [okExp], timeout: 30)
        XCTAssertEqual(okResult, .success(installed))
        XCTAssertEqual(h.coordinator.updateStatus, .restartRequired(installed))
        XCTAssertEqual(h.updater.installCalls, 2)
    }

    func testSettingsUpdateButtonRunsManualCheckWithOrWithoutAutomaticCheck() throws {
        for automaticFirst in [false, true] {
            let h = makeHarness()
            defer { h.overlay.stop() }
            h.updater.deferCheck = true

            var manualResults: [AppUpdateStatus] = []
            let callbacks = h.coordinator.buildSettingsWindowCallbacks(
                hostActions: ControlSurfaceHostActions(onCheckForUpdates: { [weak coordinator = h.coordinator] in
                    coordinator?.checkForUpdates(userInitiated: true) { manualResults.append($0) }
                })
            )
            let controller = SettingsWindowController(
                state: h.coordinator.buildQuickControlState(displays: []),
                callbacks: callbacks
            )
            defer { controller.close() }
            controller.selectTabForTesting(index: 3)
            let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
            func findUpdateButton(in view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.title.contains("업데이트 확인") {
                    return button
                }
                return view.subviews.lazy.compactMap { findUpdateButton(in: $0) }.first
            }
            let button = try XCTUnwrap(findUpdateButton(in: page))
            h.coordinator.onUpdateStatusChanged = { [weak coordinator = h.coordinator] _ in
                guard let coordinator else { return }
                controller.refresh(state: coordinator.buildQuickControlState(displays: []))
            }

            if automaticFirst {
                h.coordinator.checkForUpdates(userInitiated: false)
                XCTAssertEqual(h.coordinator.updateStatus, .checking)
            }
            let mode = automaticFirst ? "automatic check in progress" : "no check in progress"
            XCTAssertTrue(button.isEnabled, "Manual check should be reachable with \(mode)")
            button.performClick(nil)
            XCTAssertEqual(h.updater.checkCalls, 1, mode)
            XCTAssertTrue(manualResults.isEmpty, mode)

            guard h.updater.checkCalls == 1 else { continue }
            h.updater.finishCheck()
            drainUpdateCallbacks()
            XCTAssertEqual(manualResults, [.upToDate(checkedVersion: h.updater.currentVersion)], mode)
        }
    }

    func testManualUpdateCheckJoinsAutomaticCheck() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.updater.deferCheck = true

        var automaticResults: [AppUpdateStatus] = []
        var manualResults: [AppUpdateStatus] = []
        h.coordinator.checkForUpdates { automaticResults.append($0) }
        h.coordinator.checkForUpdates(userInitiated: true) { manualResults.append($0) }

        XCTAssertEqual(h.updater.checkCalls, 1)
        XCTAssertTrue(manualResults.isEmpty)
        h.updater.finishCheck()
        drainUpdateCallbacks()

        let current = AppUpdateStatus.upToDate(checkedVersion: h.updater.currentVersion)
        XCTAssertEqual(automaticResults, [current])
        XCTAssertEqual(manualResults, [current])
        XCTAssertEqual(h.coordinator.updateStatus, current)
    }

    func testInstallSupersedesPendingUpdateCheckAndRejectsDuplicateInstall() {
        let release = AppReleaseInfo(
            tagName: "v1.12.0",
            version: "1.12.0",
            releasePageURL: URL(string: "https://github.com/DdangJin/dooray-board/releases/tag/v1.12.0")!,
            dmgDownloadURL: nil,
            dmgFilename: nil,
            sha256SumsURL: nil
        )
        let installing = AppUpdateStatus.installing(version: release.version)

        for checkFinishesBeforeInstall in [true, false] {
            let h = makeHarness()
            h.updater.deferCheck = true
            h.updater.deferInstall = true
            let installed = AppUpdateInstallResult(installedVersion: release.version, bundlePath: "/Applications/DoorayBoard.app", bundleFileIdentity: "1:2:3", executableEvidence: "fixture-executable")
            h.updater.installResult = .success(installed)

            var checkResults: [AppUpdateStatus] = []
            var installResults: [Result<AppUpdateInstallResult, AppUpdateError>] = []
            var duplicateResults: [Result<AppUpdateInstallResult, AppUpdateError>] = []
            h.coordinator.checkForUpdates { checkResults.append($0) }
            h.coordinator.installUpdateInApp(release) { installResults.append($0) }
            h.coordinator.installUpdateInApp(release) { duplicateResults.append($0) }
            XCTAssertEqual(checkResults, [installing])
            XCTAssertEqual(duplicateResults, [.failure(.installFailed("이미 업데이트가 진행 중입니다."))])
            XCTAssertEqual(h.updater.installCalls, 1)
            XCTAssertEqual(h.coordinator.updateStatus, installing)

            if checkFinishesBeforeInstall {
                h.updater.finishCheck()
                drainUpdateCallbacks()
                XCTAssertEqual(h.coordinator.updateStatus, installing)
            }
            h.updater.finishInstall()
            drainUpdateCallbacks()
            if !checkFinishesBeforeInstall {
                h.updater.finishCheck()
                drainUpdateCallbacks()
            }

            XCTAssertEqual(h.coordinator.updateStatus, .restartRequired(installed))
            XCTAssertEqual(checkResults, [installing])
            XCTAssertEqual(installResults, [h.updater.installResult])
            h.overlay.stop()
        }
    }

    func testRecheckDoesNotReofferInstalledUpdateWhileOlderVersionIsRunning() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let baseURL = try XCTUnwrap(URL(string: "https://example.invalid/releases/v1.12.0"))
        let dmgFilename = "DoorayBoard-1.12.0-universal.dmg"
        let release = AppReleaseInfo(
            tagName: "v1.12.0",
            version: "1.12.0",
            releasePageURL: baseURL,
            dmgDownloadURL: baseURL.appendingPathComponent(dmgFilename),
            dmgFilename: dmgFilename,
            sha256SumsURL: baseURL.appendingPathComponent("SHA256SUMS.txt")
        )
        let installed = AppUpdateInstallResult(
            installedVersion: release.version,
            bundlePath: "/Applications/DoorayBoard.app",
            bundleFileIdentity: "1:2:3", executableEvidence: "fixture-executable",
            requiresRelaunch: true
        )
        h.updater.currentVersion = "1.11.0"
        // The release check compares against the running binary, not the replaced bundle.
        h.updater.checkResult = .success(release)
        h.updater.installResult = .success(installed)

        h.coordinator.checkForUpdates(userInitiated: true)
        drainUpdateCallbacks()
        XCTAssertEqual(h.coordinator.updateStatus, .updateAvailable(release))

        var installResult: Result<AppUpdateInstallResult, AppUpdateError>?
        h.coordinator.installUpdateInApp(release) { installResult = $0 }
        drainUpdateCallbacks()
        XCTAssertEqual(installResult, .success(installed))
        XCTAssertEqual(h.updater.currentVersion, "1.11.0")

        var results: [AppUpdateStatus] = []
        h.coordinator.checkForUpdates(userInitiated: true) { results.append($0) }
        drainUpdateCallbacks()
        XCTAssertEqual(results, [.restartRequired(installed)])
        XCTAssertEqual(h.coordinator.updateStatus, .restartRequired(installed))
        h.coordinator.installUpdateInApp(release) { installResult = $0 }
        XCTAssertEqual(installResult, .success(installed))
        XCTAssertEqual(h.updater.installCalls, 1, "A stale offer must not reinstall the same bundle")

        h.updater.checkResult = .failure(.invalidResponse)
        h.coordinator.checkForUpdates(userInitiated: true) { results.append($0) }
        drainUpdateCallbacks()
        XCTAssertEqual(results, [.restartRequired(installed), .restartRequired(installed)])
    }

    func testSettingsKeepsRestartAndRetryReachableWhenNewerInstallFails() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }

        func release(_ version: String) throws -> AppReleaseInfo {
            let page = try XCTUnwrap(URL(string: "https://example.invalid/releases/v\(version)"))
            let dmgFilename = "DoorayBoard-\(version)-universal.dmg"
            return AppReleaseInfo(
                tagName: "v\(version)", version: version, releasePageURL: page,
                dmgDownloadURL: page.appendingPathComponent(dmgFilename), dmgFilename: dmgFilename,
                sha256SumsURL: page.appendingPathComponent("SHA256SUMS.txt")
            )
        }
        let first = try release("1.12.0")
        let newer = try release("1.13.0")
        let installed = AppUpdateInstallResult(
            installedVersion: first.version, bundlePath: "/Applications/DoorayBoard.app", bundleFileIdentity: "1:2:3", executableEvidence: "fixture-executable"
        )

        var manualResults: [AppUpdateStatus] = []
        var restartRequests: [AppUpdateInstallResult] = []
        let callbacks = h.coordinator.buildSettingsWindowCallbacks(
            hostActions: ControlSurfaceHostActions(
                onCheckForUpdates: { [weak coordinator = h.coordinator] in
                    coordinator?.checkForUpdates(userInitiated: true) { manualResults.append($0) }
                },
                onRestartUpdatedApp: { restartRequests.append($0) }
            )
        )
        let controller = SettingsWindowController(
            state: h.coordinator.buildQuickControlState(displays: []), callbacks: callbacks
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 3)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        func findButton(in view: NSView, withTitleContaining text: String) -> NSButton? {
            if let button = view as? NSButton, button.title.contains(text), !button.isHidden {
                return button
            }
            return view.subviews.lazy.compactMap { findButton(in: $0, withTitleContaining: text) }.first
        }
        h.coordinator.onUpdateStatusChanged = { [weak coordinator = h.coordinator] _ in
            guard let coordinator else { return }
            controller.refresh(state: coordinator.buildQuickControlState(displays: []))
        }

        let checkButton = try XCTUnwrap(findButton(in: page, withTitleContaining: "업데이트 확인"))
        h.updater.checkResult = .success(first)
        checkButton.performClick(nil)
        drainUpdateCallbacks()
        XCTAssertEqual(manualResults, [.updateAvailable(first)])
        h.updater.installResult = .success(installed)
        var installResults: [Result<AppUpdateInstallResult, AppUpdateError>] = []
        h.coordinator.installUpdateInApp(first) { installResults.append($0) }
        drainUpdateCallbacks()
        XCTAssertEqual(h.coordinator.updateStatus, .restartRequired(installed))

        h.updater.checkResult = .success(newer)
        checkButton.performClick(nil)
        drainUpdateCallbacks()
        XCTAssertEqual(manualResults, [.updateAvailable(first), .updateAvailable(newer)])
        h.updater.deferInstall = true
        h.updater.installResult = .failure(.checksumMismatch)
        h.coordinator.installUpdateInApp(newer) { installResults.append($0) }
        XCTAssertFalse(checkButton.isEnabled)
        XCTAssertNil(findButton(in: page, withTitleContaining: "v1.12.0 재시작"))
        h.updater.finishInstall()
        drainUpdateCallbacks()
        XCTAssertEqual(installResults, [.success(installed), .failure(.checksumMismatch)])

        // A persistent B offer means rechecking just reports B again, not A.
        checkButton.performClick(nil)
        drainUpdateCallbacks()
        XCTAssertEqual(manualResults, [.updateAvailable(first), .updateAvailable(newer), .updateAvailable(newer)])
        XCTAssertTrue(checkButton.isEnabled)
        XCTAssertTrue(checkButton.title.contains("v1.13.0"))
        XCTAssertEqual(h.updater.installCalls, 2, "Rechecking must not retry the install")
        let restartButton = try XCTUnwrap(findButton(in: page, withTitleContaining: "v1.12.0 재시작"),
                                          "The already installed version must have a reachable restart action alongside the retry")
        XCTAssertTrue(restartButton.isEnabled)
        restartButton.performClick(nil)
        XCTAssertEqual(restartRequests, [installed])
        XCTAssertEqual(h.updater.checkCalls, 3, "Restart must not depend on another release check")
        XCTAssertEqual(h.updater.installCalls, 2)
    }

    private func drainUpdateCallbacks() {
        let drained = expectation(description: "queued update callbacks drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 30)
    }

    func testRepeatedReplayHistoryMenuAndUndoFallbackInCoordinator() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1
        ))
        defer { h.overlay.stop() }

        let t0 = h.clock.now()
        let n1 = NotificationClassifier.makeNotification(
            recId: 101,
            title: "방 1",
            subtitle: nil,
            body: "김개발: 첫 번째",
            deliveredDate: t0,
            isTest: false,
            channelId: "ch1",
            rule: h.settings.load().mentionRule
        )
        let n2 = NotificationClassifier.makeNotification(
            recId: 102,
            title: "방 2",
            subtitle: nil,
            body: "박리드: 두 번째",
            deliveredDate: t0.addingTimeInterval(1),
            isTest: false,
            channelId: "ch2",
            rule: h.settings.load().mentionRule
        )
        let n3 = NotificationClassifier.makeNotification(
            recId: 103,
            title: "방 3",
            subtitle: nil,
            body: "이디자인",
            deliveredDate: t0.addingTimeInterval(2),
            isTest: false,
            channelId: "ch3",
            rule: h.settings.load().mentionRule
        )

        // 1. Cold-start fallback stepping
        h.watcher.recentNotifications = [n3, n2]
        h.watcher.latestNotification = n3
        h.coordinator.replayLatest()
        XCTAssertEqual(h.engine.snapshot.cards.map(\.channelId), ["ch3"])
        h.coordinator.replayLatest()
        XCTAssertEqual(Set(h.engine.snapshot.cards.compactMap(\.channelId)), ["ch3", "ch2"])

        // 2. Runtime read-synced notifications -> menu items & repeated replay + undo fallback
        h.coordinator.handleWatcherEvent(.notifications([n1]))
        h.coordinator.handleReadSyncEvent(.allRead)
        XCTAssertEqual(h.engine.visibleCount, 0)

        let menuItems = h.coordinator.recentNotificationMenuItems()
        XCTAssertEqual(menuItems.count, 3)
        XCTAssertTrue(menuItems.allSatisfy { !$0.isCurrentlyVisible })

        // Undo hotkey when dismissedHistory is empty recalls the latest disappeared alert in board mode
        h.coordinator.handleHotKeyAction(.undoDismissed)
        XCTAssertEqual(h.engine.visibleCount, 1)

        // Replay remaining disappeared alerts one by one, then selective replayNotification and replayAllDisappeared
        h.coordinator.replayLatest()
        XCTAssertEqual(h.engine.visibleCount, 2)
        h.coordinator.replayAllDisappeared()
        XCTAssertEqual(h.engine.visibleCount, 3)

        h.coordinator.handleReadSyncEvent(.allRead)
        XCTAssertEqual(h.engine.visibleCount, 0)
        h.coordinator.replayNotification(id: n2.id)
        XCTAssertEqual(h.engine.snapshot.cards.map(\.channelId), ["ch2"])

        // Banner mode also recalls the latest disappeared alert via undoDismissed hotkey
        h.coordinator.selectDisplayMode(.banner)
        h.coordinator.handleReadSyncEvent(.allRead)
        h.coordinator.handleHotKeyAction(.undoDismissed)
        XCTAssertEqual(h.engine.visibleCount, 1)
    }

    private func boardRecallButton(in view: NSView) -> PillActionButton? {
        if let button = view as? PillActionButton,
           button.toolTip?.hasPrefix("사라진 최근 알림 다시 보기:") == true {
            return button
        }
        return view.subviews.lazy.compactMap(boardRecallButton(in:)).first
    }

    func testBoardHeaderRecallsTheRoomNamedAfterAlreadyReadArrival() throws {
        for (incomingID, paused, importFallback) in [
            (nil as Int64?, false, false), (1, false, false), (3, false, false), (3, true, false),
            (nil, false, true)
        ] {
            let h = makeHarness()
            defer { h.overlay.stop() }
            let first = bannerNote(2, "First disappeared alert", room: "42")
            h.coordinator.handleWatcherEvent(.notifications([first]))
            h.coordinator.handleReadSyncEvent(.allRead)
            if paused { h.coordinator.toggleManualPause() }
            let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
            let content = try XCTUnwrap(board.contentView)
            let button = try XCTUnwrap(boardRecallButton(in: content))
            XCTAssertTrue(button.toolTip?.contains("'Room 42'") == true)

            func pointerEvent(_ type: NSEvent.EventType) throws -> NSEvent {
                content.layoutSubtreeIfNeeded()
                XCTAssertFalse(button.bounds.isEmpty)
                let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
                return try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: center, modifierFlags: [], timestamp: 0, windowNumber: board.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 0
                ))
            }
            let holdPress = incomingID != nil && !paused
            if holdPress { button.mouseDown(with: try pointerEvent(.leftMouseDown)) }

            var expected = first
            if let incomingID {
                let arriving = bannerNote(incomingID, "Already read before arrival", room: "43")
                h.readSyncWatcher.readCutoffs["43"] = arriving.deliveredDate
                h.coordinator.handleWatcherEvent(.notifications([arriving]))
                XCTAssertTrue(h.engine.snapshot.recentNotifications.contains { $0.id == arriving.id })
                if arriving.deliveredDate > first.deliveredDate { expected = arriving }
            }
            XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
            XCTAssertTrue(h.engine.snapshot.dismissedHistory.isEmpty)
            XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 0)
            XCTAssertTrue(button.toolTip?.contains("'\(expected.title)'") == true, button.toolTip ?? "")
            if holdPress {
                button.mouseUp(with: try pointerEvent(.leftMouseUp))
                if expected.id == first.id {
                    XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [first.id])
                    continue
                }
                XCTAssertTrue(h.engine.snapshot.cards.isEmpty, "A held press must not recall a replacement target")
            }
            if importFallback {
                let newer = bannerNote(4, "Newer alert found while reading history", room: "44")
                h.watcher.recentNotifications = [newer]
                XCTAssertEqual(h.coordinator.recentNotificationMenuItems().first?.id, newer.id)
                XCTAssertTrue(button.toolTip?.contains("'Room 42'") == true)
                XCTAssertTrue(button.accessibilityPerformPress())
                XCTAssertTrue(h.engine.snapshot.cards.isEmpty, "A stale control must not restore either room")
                XCTAssertTrue(button.toolTip?.contains("'Room 44'") == true)
                expected = newer
            }
            XCTAssertTrue(button.accessibilityPerformPress())
            XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [expected.id])
        }
    }

    func testBoardHeaderSkipsLateAttachmentExclusion() async throws {
        for readBeforeCompletion in [false, true] {
            let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, mutedKeywords: ["[ad]"]))
            defer { h.overlay.stop() }
            h.enricher.deferEnrichment = true
            let eligible = bannerNote(1, "Review", room: "41")
            let excluded = bannerNote(2, "[사진]", room: "42")
            h.watcher.recentNotifications = [excluded, eligible]
            h.coordinator.handleWatcherEvent(.notifications([eligible]))
            h.coordinator.handleReadSyncEvent(.allRead)
            let board = try XCTUnwrap(h.overlay.boardPanelForTesting)

            let button = try XCTUnwrap(boardRecallButton(in: XCTUnwrap(board.contentView)))
            XCTAssertTrue(button.toolTip?.contains(eligible.title) == true)

            h.coordinator.handleWatcherEvent(.notifications([excluded]))
            if readBeforeCompletion {
                h.coordinator.handleReadSyncEvent(.allRead)
                XCTAssertTrue(button.toolTip?.contains(excluded.title) == true)
            } else {
                XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [excluded.id])
            }
            try h.enricher.complete(excluded.id, with: NotificationAttachment(
                title: "[ad] Renewal", text: nil, titleLink: nil, colorHex: nil
            ))
            await drainSummaryCallbacks()

            XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
            XCTAssertTrue(h.engine.snapshot.dismissedHistory.isEmpty)
            for _ in 0..<2 {
                XCTAssertEqual(h.coordinator.recentNotificationMenuItems().map(\.id), [eligible.id])
            }
            XCTAssertTrue(button.toolTip?.contains(eligible.title) == true, button.toolTip ?? "")
            XCTAssertTrue(button.accessibilityPerformPress())
            XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [eligible.id])
        }
    }

    func testWatcherFallbackKeepsLateAttachmentExclusionAcrossReplayLookups() async throws {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            for readBeforeCompletion in [true, false] {
                let context = "\(mode), read=\(readBeforeCompletion)"
                let eligible = bannerNote(1, "Review", room: "41")
                let vip = bannerNote(2, "[사진]", room: "42")
                let excluded = bannerNote(3, "[사진]", room: "43")
                let hidden = bannerNote(4, "Hidden", room: "44")
                let h = makeHarness(initialSettings: SettingsSnapshot(
                    displayMode: mode, hiddenChannelTitles: [hidden.title], toastDuration: 0,
                    vipChannelTitles: [vip.title], mutedKeywords: ["[ad]"]
                ))
                defer { h.overlay.stop() }
                h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
                h.enricher.deferEnrichment = true
                var raw = excluded
                raw.channelId = nil // The watcher still holds the receipt from before room confirmation.
                if readBeforeCompletion {
                    h.watcher.recentNotifications = [hidden, raw, vip, eligible]
                } else {
                    h.watcher.recentNotifications = [hidden, vip, eligible]
                    h.watcher.latestNotification = raw
                }
                let notes = [eligible, vip, excluded, hidden]

                func visible() -> [DoorayNotification] {
                    mode == .banner ? h.overlay.presentedBannerDeliveries : h.engine.snapshot.cards.flatMap(\.messages)
                }
                h.coordinator.handleWatcherEvent(.notifications(notes))
                XCTAssertEqual(Set(visible().map(\.id)), [eligible.id, vip.id, excluded.id], context)
                if readBeforeCompletion {
                    h.coordinator.handleReadSyncEvent(.allRead)
                } else if mode == .banner {
                    for banner in h.overlay.activeBannerPanelsForTesting {
                        try XCTUnwrap(banner.onDismissRequested)(banner)
                    }
                } else {
                    h.coordinator.dismissVisible()
                }
                XCTAssertTrue(visible().isEmpty, context)

                let panel = QuickControlPanel(
                    callbacks: h.coordinator.buildQuickControlCallbacks(),
                    motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
                )
                defer {
                    h.coordinator.onStatusIconNeedsUpdate = nil
                    panel.dismiss()
                }
                func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
                h.coordinator.onStatusIconNeedsUpdate = { panel.update(state: state()) }
                panel.show(
                    anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state(),
                    visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
                )
                panel.simulateRecentDrawerToggleForTesting()
                XCTAssertEqual(state().recentItems.map(\.id), [excluded.id, vip.id, eligible.id], context)
                let attachment = NotificationAttachment(
                    title: "[ad] Renewal", text: "Example attachment", titleLink: nil, colorHex: nil,
                    previewData: Data(repeating: 1, count: 1024)
                )
                try h.enricher.complete(vip.id, with: attachment)
                try h.enricher.complete(excluded.id, with: attachment)
                await drainSummaryCallbacks()

                XCTAssertTrue(visible().isEmpty, context)
                let expected = [vip.id, eligible.id]
                XCTAssertEqual(state().recentItems.map(\.id), expected, context)
                XCTAssertTrue(panel.recentDrawerRowLabelsListForTesting.allSatisfy { !$0.contains(excluded.title) }, context)
                for _ in 0..<2 {
                    XCTAssertEqual(h.coordinator.recentNotificationMenuItems().map(\.id), expected, context)
                    XCTAssertEqual(state().recentItems.map(\.id), expected, context)
                }
                h.coordinator.handleMemoryPressure(critical: true)
                XCTAssertEqual(h.coordinator.recentNotificationMenuItems().map(\.id), expected, context)
                h.coordinator.replayNotification(id: excluded.id)
                XCTAssertTrue(visible().isEmpty, context)
                XCTAssertTrue(panel.recentDrawerRowLabelsListForTesting.contains("\(eligible.title) — Review"), context)
                h.coordinator.togglePrivacyMode()
                XCTAssertTrue(h.settings.load().privacyModeEnabled, context)
                XCTAssertEqual(state().recentItems.map(\.id), expected, context)
                XCTAssertEqual(panel.recentDrawerRowLabelsListForTesting, [vip.title, eligible.title], context)
                h.coordinator.togglePrivacyMode()
                h.coordinator.toggleHideFromScreenSharing()
                XCTAssertEqual(panel.sharingType, .none)
                XCTAssertEqual(state().recentItems.map(\.id), expected, context)
                XCTAssertEqual(panel.recentDrawerRowLabelsListForTesting, [vip.title, eligible.title], context)
                h.coordinator.toggleHideFromScreenSharing()

                // A row still offered by the real drawer remains deliberately replayable.
                panel.simulateRecentRowTapForTesting(index: 0)
                XCTAssertEqual(visible().map(\.id), [vip.id], context)
                XCTAssertEqual(visible().first?.attachment?.title, attachment.title, context)
                h.coordinator.replayAllDisappeared()
                XCTAssertEqual(Set(visible().map(\.id)), Set(expected), context)
                h.coordinator.handleReadSyncEvent(.allRead)
                if mode == .dedicatedBoard && !readBeforeCompletion {
                    let undoCount = h.engine.snapshot.dismissedHistory.count
                    XCTAssertGreaterThan(undoCount, 0, context)
                    for _ in 0..<undoCount {
                        h.coordinator.handleHotKeyAction(.undoDismissed)
                        XCTAssertFalse(visible().contains { $0.id == excluded.id }, context)
                    }
                    XCTAssertTrue(h.engine.snapshot.dismissedHistory.isEmpty, context)
                    h.coordinator.handleReadSyncEvent(.allRead)
                }
                h.coordinator.handleHotKeyAction(.undoDismissed)
                XCTAssertEqual(visible().map(\.id), [vip.id], context)

                // A settings change reevaluates the enriched input, rather than permanently blocking its ID.
                h.coordinator.updateMutedKeywords([])
                XCTAssertTrue(h.coordinator.recentNotificationMenuItems().contains { $0.id == excluded.id }, context)
                h.coordinator.replayNotification(id: excluded.id)
                let replayed = visible().first { $0.id == excluded.id }
                XCTAssertEqual(replayed?.attachment?.title, attachment.title, context)
                XCTAssertEqual(replayed?.attachment?.text, attachment.text, context)
                XCTAssertNil(replayed?.attachment?.previewData, context)
                h.coordinator.updateMutedKeywords(["[ad]"])
                XCTAssertFalse(h.coordinator.recentNotificationMenuItems().contains { $0.id == excluded.id }, context)
            }
        }
    }

    func testBoardHeaderRejectsRetainedTargetExcludedBeforeRedraw() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, mutedKeywords: ["[ad]"]))
        defer { h.overlay.stop() }
        h.enricher.deferEnrichment = true
        let excluded = bannerNote(2, "[사진]", room: "42")
        h.coordinator.handleWatcherEvent(.notifications([excluded]))
        h.coordinator.handleReadSyncEvent(.allRead)
        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)

        let button = try XCTUnwrap(boardRecallButton(in: XCTUnwrap(board.contentView)))
        XCTAssertTrue(button.toolTip?.contains(excluded.title) == true)

        // Keep the presented button unchanged until the next render.
        _ = h.engine.applyAttachment(notificationId: excluded.id, channelId: excluded.channelId, attachment: NotificationAttachment(
            title: "[ad] Renewal", text: nil, titleLink: nil, colorHex: nil
        ))
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        XCTAssertTrue(button.isHidden)
    }

    func testBoardHeaderRecallMasksThreadTopicForEitherProtectionSetting() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let thread = ThreadIdentity(channelId: "41", parentRoom: "Example room", topic: "Example topic")
        let note = DoorayNotification(
            recId: 1, title: "\(thread.parentRoom) | \(thread.topic)", subtitle: nil, body: "Review",
            deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId, thread: thread
        )
        h.coordinator.handleWatcherEvent(.notifications([note]))
        h.coordinator.handleReadSyncEvent(.allRead)

        let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let button = try XCTUnwrap(boardRecallButton(in: XCTUnwrap(board.contentView)))
        XCTAssertTrue(button.toolTip?.contains(thread.topic) == true)

        h.coordinator.togglePrivacyMode()
        XCTAssertTrue(button.toolTip?.contains(thread.parentRoom) == true)
        XCTAssertFalse(button.toolTip?.contains(thread.topic) == true)
        h.coordinator.togglePrivacyMode()
        XCTAssertTrue(button.toolTip?.contains(thread.topic) == true)

        h.coordinator.toggleHideFromScreenSharing()
        XCTAssertEqual(board.sharingType, .none)
        XCTAssertTrue(button.toolTip?.contains(thread.parentRoom) == true)
        XCTAssertFalse(button.toolTip?.contains(thread.topic) == true)
        XCTAssertTrue(button.accessibilityPerformPress())
        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [note.id])
    }

    func testQueuedMentionDoesNotPulseBoardWhileDisplaySleeps() throws {
        for startsWithCard in [false, true] {
            let h = makeHarness()
            defer { h.overlay.stop() }
            h.coordinator.applyEffects([.renderBoard(h.engine.snapshot)])
            let board = try XCTUnwrap(h.overlay.boardPanelForTesting)
            board.setOcclusionVisible(true)

            func receiveMention(_ recId: Int64) {
                let item = NotificationClassifier.makeNotification(
                    recId: recId, title: "Project room", subtitle: nil, body: "Kim: @김개발 Review \(recId)",
                    deliveredDate: h.clock.now(), isTest: false, channelId: "7001",
                    rule: h.settings.load().mentionRule
                )
                XCTAssertEqual(item.priority, .mention)
                h.coordinator.handleWatcherEvent(.notifications([item]))
            }

            func pulse() throws -> Bool {
                let view = try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first)
                return view.layer?.animation(forKey: "priorityPulse") != nil
            }

            if startsWithCard {
                receiveMention(1)
                XCTAssertTrue(try pulse(), "An awake arrival starts the pulse")
            }

            h.coordinator.handleDisplaySleeping()
            XCTAssertTrue(h.engine.snapshot.isDisplaySleeping)
            if startsWithCard {
                XCTAssertFalse(try pulse(), "Sleep removes the previous pulse")
            }

            receiveMention(2)
            XCTAssertEqual(h.engine.snapshot.cards.first?.messages.count, startsWithCard ? 2 : 1)
            XCTAssertFalse(try pulse(), "A queued mention must not start a pulse while asleep (existing card: \(startsWithCard))")

            h.coordinator.handleDisplayOrSystemWake()
            XCTAssertFalse(h.engine.snapshot.isDisplaySleeping)
            h.overlay.boardPanelForTesting?.setOcclusionVisible(true)
            receiveMention(3)
            XCTAssertTrue(try pulse(), "Fresh arrivals can pulse again after wake")
        }
    }

    func testQuickControlRecentRowOpensPresentedBannerAndReplaysDisappearedBanner() async throws {
        for deliveredWhileSleeping in [false, true] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .banner, toastDuration: 0, useDeepLinkOnCardClick: true
            ))
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            let panel = QuickControlPanel(
                callbacks: h.coordinator.buildQuickControlCallbacks(),
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
            )
            defer {
                panel.dismiss()
                h.overlay.stop()
            }

            func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
            let anchor = NSRect(x: -4000, y: -4240, width: 48, height: 24)
            let frame = NSRect(x: -5000, y: -5000, width: 1280, height: 800)
            h.coordinator.onStatusIconNeedsUpdate = {
                if panel.isVisible { panel.update(state: state()) }
            }
            defer { h.coordinator.onStatusIconNeedsUpdate = nil }
            panel.show(anchoredTo: anchor, state: state(), visibleFrameOverride: frame)

            let note = bannerNote(1, "Review the draft")
            if deliveredWhileSleeping {
                try await deliverQueuedNotificationAfterDisplaySleep(note, in: h)
                panel.simulateRecentDrawerToggleForTesting()
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
                XCTAssertEqual(panel.recentRowToolTipsForTesting, ["클릭하여 배너로 다시 표시"])
                h.coordinator.handleDisplayOrSystemWake()
            } else {
                h.coordinator.handleWatcherEvent(.notifications([note]))
                panel.simulateRecentDrawerToggleForTesting()
            }

            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id])
            panel.simulateRecentRowTapForTesting(index: 0)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"],
                           "A currently presented banner must open its room (slept: \(deliveredWhileSleeping))")
            XCTAssertFalse(panel.isPanelVisibleForTesting)

            h.coordinator.dismissVisible()
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
            panel.show(anchoredTo: anchor, state: state(), visibleFrameOverride: frame)
            if !panel.isRecentDrawerExpandedForTesting { panel.simulateRecentDrawerToggleForTesting() }
            XCTAssertEqual(panel.recentRowToolTipsForTesting, ["클릭하여 배너로 다시 표시"])
            let previousOpens = h.workspace.openedURLs.count
            panel.simulateRecentRowTapForTesting(index: 0)
            XCTAssertEqual(h.workspace.openedURLs.count, previousOpens, "Explicit replay must not open Messenger")
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id])
            XCTAssertTrue(panel.isPanelVisibleForTesting)
        }
    }

    func testQueuedBannerDoesNotExpireBeforeDisplayWake() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, toastDuration: 0.05, playSoundOnHighPriority: true
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        var note = bannerNote(1, "Review the draft")
        note.priority = .mention

        let expiry = expectation(description: "The scheduled countdown dismisses the banner")
        let dismiss = try XCTUnwrap(h.overlay.onBannerDismissed)
        var expiredWhileSleeping = false
        h.overlay.onBannerDismissed = { notification in
            dismiss(notification)
            expiredWhileSleeping = h.engine.snapshot.isDisplaySleeping
            expiry.fulfill()
        }

        try await deliverQueuedNotificationAfterDisplaySleep(note, in: h)
        XCTAssertTrue(h.engine.snapshot.isDisplaySleeping)
        XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
        XCTAssertEqual(h.workspace.soundCount, 1)
        // Drive the real timer if the sleeping arrival incorrectly armed it.
        let armedDuringSleep = h.overlay.activeBannerPanelsForTesting.contains(where: \.hasDismissTimerForTesting)
        if armedDuringSleep || expiredWhileSleeping {
            let result = await XCTWaiter.fulfillment(of: [expiry], timeout: 30)
            XCTAssertEqual(result, .completed)
        }
        XCTAssertFalse(expiredWhileSleeping, "The actual banner timer fired before display wake")
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 0)

        h.coordinator.handleDisplayOrSystemWake()
        XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id])
        XCTAssertEqual(h.workspace.soundCount, 1)
        guard !armedDuringSleep, !expiredWhileSleeping else { return }
        let result = await XCTWaiter.fulfillment(of: [expiry], timeout: 30)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 1)
    }

    func testQueuedBannerCoalescesWithoutExpiringExistingPanelDuringSleep() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 10))
        defer { h.overlay.stop() }
        let first = bannerNote(1, "Review the draft")
        let second = bannerNote(2, "Send the revised version")
        h.coordinator.handleWatcherEvent(.notifications([first]))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertTrue(panel.hasDismissTimerForTesting)

        try await deliverQueuedNotificationAfterDisplaySleep(second, in: h)
        XCTAssertEqual(panel.groupedNotifications.map(\.id), [first.id, second.id])
        XCTAssertFalse(panel.hasDismissTimerForTesting)

        h.coordinator.handleDisplayOrSystemWake()
        XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === panel)
        XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [first.id, second.id])
        XCTAssertTrue(panel.hasDismissTimerForTesting)
    }

    func testDisplayWakeDoesNotReviveClosedOrReadBanners() async throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }
        let first = bannerNote(1, "Review the draft", room: "42")
        let pending = bannerNote(2, "Send the revised version", room: "43")
        h.coordinator.handleWatcherEvent(.notifications([first]))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let close = try XCTUnwrap(panel.onDismissRequested)

        try await deliverQueuedNotificationAfterDisplaySleep(pending, in: h)
        XCTAssertEqual(h.engine.visibleCount, 2)
        close(panel)
        h.coordinator.handleReadSyncEvent(.channelRead(
            channelId: "43", knownTitles: [], observedAt: pending.deliveredDate
        ))
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 2)

        h.coordinator.handleDisplayOrSystemWake()
        let current = bannerNote(3, "Review the next draft", room: "42")
        h.coordinator.handleWatcherEvent(.notifications([current]))
        close(panel)
        XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [current.id])
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 2)
    }

    func testQueuedBannerRespectsLockHiddenStackAndPause() async throws {
        for transition in ["lock", "hide", "pause"] {
            let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
            defer { h.overlay.stop() }
            let note = bannerNote(1, "Review the draft")
            if transition == "pause" { h.coordinator.toggleManualPause() }
            try await deliverQueuedNotificationAfterDisplaySleep(note, in: h)
            if transition == "lock" { h.coordinator.handleScreenLocked() }
            if transition == "hide" { h.coordinator.setBannerStackHidden(true) }

            h.coordinator.handleDisplayOrSystemWake()
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty, transition)
            switch transition {
            case "lock":
                XCTAssertTrue(h.engine.snapshot.isScreenLocked)
                let recent = try XCTUnwrap(h.coordinator.buildQuickControlState(displays: []).recentItems.first)
                XCTAssertEqual(recent.id, note.id)
                XCTAssertFalse(recent.isCurrentlyVisible)
                h.coordinator.buildQuickControlCallbacks().onReplayNotification(recent.id)
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
                XCTAssertTrue(h.workspace.openedURLs.isEmpty)
                h.coordinator.handleScreenUnlocked()
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
            case "hide":
                XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)
                h.coordinator.setBannerStackHidden(false)
                XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [note.id])
            default:
                XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)
                h.coordinator.toggleManualPause()
                XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
            }
        }
    }

    private func deliverQueuedNotificationAfterDisplaySleep(_ note: DoorayNotification, in h: Harness) async throws {
        let callback = try XCTUnwrap(h.watcher.onEvent)
        // Match the main-queue delivery and the synchronous sleep observer transition.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                callback(.notifications([note]))
                continuation.resume()
            }
            h.coordinator.handleDisplaySleeping()
        }
    }

    func testDisplaySleepDoesNotRearmMaintenanceUntilWake() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        var maintenanceArmed = false
        h.coordinator.onMaintenanceScheduleNeedsUpdate = { maintenanceArmed = true }

        h.coordinator.applyEffects([.renderBoard(h.engine.snapshot)])
        XCTAssertTrue(maintenanceArmed, "An awake board change schedules maintenance")

        // The host cancels maintenance before forwarding its display-sleep notification.
        maintenanceArmed = false
        h.coordinator.handleDisplaySleeping()
        XCTAssertTrue(h.engine.snapshot.isDisplaySleeping)
        XCTAssertFalse(maintenanceArmed, "Display sleep must not rearm maintenance")

        h.coordinator.applyEffects([.renderBoard(h.engine.snapshot)])
        h.coordinator.handleClockChanged()
        h.coordinator.handleTimeZoneChanged()
        h.coordinator.selectAutoExpire(.off)
        XCTAssertFalse(maintenanceArmed, "Other inputs must not rearm maintenance while asleep")

        h.coordinator.handleDisplayOrSystemWake()
        XCTAssertFalse(h.engine.snapshot.isDisplaySleeping)
        XCTAssertTrue(maintenanceArmed, "Wake permits board changes to schedule maintenance again")

        maintenanceArmed = false
        h.coordinator.handleDisplayOrSystemWake()
        XCTAssertTrue(maintenanceArmed, "System wake also reschedules when display sleep was not reported")
    }

    func testMaintenanceExpiresCardsDuringContinuousDelivery() throws {
        for continuousDelivery in [false, true] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, filterMode: .priorityAll, autoExpireOption: .minutes30
            ))
            var pending: Timer?
            let timer = MaintenanceTimer { pending = $0 }
            defer {
                h.coordinator.onMaintenanceScheduleNeedsUpdate = nil
                timer.cancel()
                h.overlay.stop()
            }

            func deliver(_ id: Int64, room: String) {
                let note = DoorayNotification(recId: id, title: room, subtitle: nil, body: "Message \(id)",
                                              deliveredDate: h.clock.now(), isTest: false, channelId: "\(id)")
                h.coordinator.handleWatcherEvent(.notifications([note]))
            }
            func reschedule() {
                let now = h.clock.now()
                timer.schedule(now: now, wakeDelay: h.coordinator.nextMaintenanceWakeDelay(now: now)) {
                    h.coordinator.handleAutoExpireTick()
                    reschedule()
                }
            }

            let received = h.clock.now()
            deliver(1, room: "Pinned room")
            let pinned = try XCTUnwrap(h.engine.snapshot.cards.first?.id)
            h.coordinator.applyEffects(h.engine.togglePin(cardId: pinned))
            deliver(2, room: "Expiring room")
            XCTAssertTrue(h.engine.snapshot.cards.contains { $0.title == "Expiring room" })

            let start = received.addingTimeInterval(AutoExpireOption.minutes30.seconds - 4)
            h.clock.current = start
            h.coordinator.onMaintenanceScheduleNeedsUpdate = reschedule
            reschedule()
            let originalFireDate = try XCTUnwrap(pending).fireDate

            for offset in [2.0, 4.0, 6.0, 8.0] {
                h.clock.current = start.addingTimeInterval(offset)
                if continuousDelivery { deliver(Int64(offset) + 10, room: "New room \(offset)") }
                if let next = pending, next.isValid, next.fireDate <= h.clock.now() { next.fire() }
            }

            XCTAssertLessThanOrEqual(originalFireDate, h.clock.now())
            XCTAssertFalse(h.engine.snapshot.cards.contains { $0.title == "Expiring room" },
                           "Expiry must run with continuous delivery = \(continuousDelivery)")
            XCTAssertTrue(h.engine.snapshot.cards.contains { $0.id == pinned && $0.isPinned })
            if continuousDelivery {
                XCTAssertTrue(h.engine.snapshot.cards.contains { $0.title == "New room 8.0" })
            }
        }
    }

    func testMaintenanceAdvancesForEarlierWakeAndCancelsPendingTick() throws {
        var pending: Timer?
        let timer = MaintenanceTimer { pending = $0 }
        defer { timer.cancel() }
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        var ticks = 0
        timer.schedule(now: now, wakeDelay: 3_600) { ticks += 1 }
        let original = try XCTUnwrap(pending)
        timer.schedule(now: now, wakeDelay: 60) { ticks += 1 }
        let earlier = try XCTUnwrap(pending)
        XCTAssertEqual(earlier.fireDate, now.addingTimeInterval(60))
        original.fire()
        XCTAssertEqual(ticks, 0, "A replaced timer must not run maintenance")
        earlier.fire()
        XCTAssertEqual(ticks, 1)

        timer.schedule(now: now, wakeDelay: 60) { ticks += 1 }
        let cancelled = try XCTUnwrap(pending)
        timer.cancel()
        cancelled.fire()
        XCTAssertEqual(ticks, 1, "A cancelled timer must not run maintenance")
    }

    func testMidnightStandbyCountRefreshesOnMaintenanceOrDelivery() throws {
        enum FirstEvent: CaseIterable { case maintenance, filtered, paused, hidden }
        let calendar = FixedCalendar().calendar
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2)))

        func visibleSummary(in view: NSView) -> NSTextField? {
            if let label = view as? NSTextField, !label.isHidden,
               label.stringValue.hasPrefix("오늘 확인한 알림") {
                return label
            }
            return view.subviews.lazy.compactMap { visibleSummary(in: $0) }.first
        }

        for firstEvent in FirstEvent.allCases {
            let context = "\(firstEvent)"
            let logger = RecordingLogger()
            let h = makeHarness(now: midnight.addingTimeInterval(-60), initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, hiddenChannelTitles: ["Room 99"], autoExpireOption: .off
            ), logger: logger)
            defer { h.overlay.stop() }

            func deliver(_ id: Int64, room: String) {
                let note = DoorayNotification(
                    recId: id, title: "Room \(room)", subtitle: nil, body: "Synthetic message \(id)",
                    deliveredDate: h.clock.now(), isTest: false, channelId: room
                )
                h.coordinator.handleWatcherEvent(.notifications([note]))
            }
            func boardRenders() -> Int {
                logger.measurements.filter { $0 == "boardRender" || $0 == "boardOpen" }.count
            }

            deliver(1, room: "42")
            let cardId = try XCTUnwrap(h.engine.snapshot.cards.first?.id)
            h.coordinator.applyEffects(h.engine.dismissCard(cardId: cardId))
            if firstEvent == .paused { h.coordinator.togglePause() }

            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            let standby = try XCTUnwrap(panel.standbyViewForTesting)
            let label = try XCTUnwrap(visibleSummary(in: standby))
            XCTAssertTrue(label.stringValue.hasPrefix("오늘 확인한 알림 1건"), context)

            let beforeSameDay = boardRenders()
            deliver(2, room: "99")
            XCTAssertEqual(boardRenders(), beforeSameDay, context)
            XCTAssertFalse(label.isHidden, context)

            if firstEvent == .hidden {
                h.coordinator.setBoardHidden(true)
                XCTAssertNil(h.overlay.boardPanelForTesting)
            }
            let rebuilds = panel.standbyViewRebuildCountForTesting
            let beforeRollover = boardRenders()
            h.clock.current = midnight.addingTimeInterval(1)
            switch firstEvent {
            case .maintenance: h.coordinator.handleAutoExpireTick()
            case .filtered, .hidden: deliver(3, room: "99")
            case .paused:
                deliver(3, room: "43")
                XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)
            }

            XCTAssertEqual(h.engine.snapshot.dailyHandledCount, 0, context)
            XCTAssertNil(h.engine.snapshot.lastHandledAt, context)
            XCTAssertTrue(h.engine.snapshot.cards.isEmpty, context)
            if firstEvent != .hidden {
                XCTAssertTrue(label.isHidden, "Standby still shows yesterday's count: \(context)")
                XCTAssertTrue(panel.standbyViewForTesting === standby, context)
                XCTAssertEqual(panel.standbyViewRebuildCountForTesting, rebuilds, context)
            }

            let expectedRenders = beforeRollover + (firstEvent == .hidden ? 0 : 1)
            XCTAssertEqual(boardRenders(), expectedRenders, context)
            deliver(4, room: "99")
            h.coordinator.handleAutoExpireTick()
            XCTAssertEqual(boardRenders(), expectedRenders, "Repeated receipt and maintenance: \(context)")
            if firstEvent == .hidden {
                XCTAssertNil(h.overlay.boardPanelForTesting)
                h.coordinator.setBoardHidden(false)
                let reopened = try XCTUnwrap(h.overlay.boardPanelForTesting?.standbyViewForTesting)
                XCTAssertNil(visibleSummary(in: reopened))
            } else {
                XCTAssertTrue(label.isHidden, context)
                XCTAssertEqual(panel.standbyViewRebuildCountForTesting, rebuilds, context)
                h.clock.current = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: h.clock.now()))
                deliver(5, room: "99")
                XCTAssertEqual(boardRenders(), expectedRenders, "Already empty summary: \(context)")
            }
        }
    }

    func testMidnightMaintenanceRefreshesActiveTemporaryMuteInOpenRoomsTab() throws {
        let calendar = FixedCalendar().calendar
        let midnight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2)))
        let before = midnight.addingTimeInterval(-60)
        let expiry = midnight.addingTimeInterval(3_600)
        let title = "Temporary mute rollover room"
        let h = makeHarness(now: before, initialSettings: SettingsSnapshot(
            displayMode: .banner,
            mutedUntilByTitle: [title: expiry],
            autoExpireOption: .off
        ))
        defer { h.overlay.stop() }
        let controller = SettingsWindowController(
            state: h.coordinator.buildQuickControlState(displays: []),
            callbacks: SettingsWindowCallbacks()
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        func muteLabel(in view: NSView) -> String? {
            if let field = view as? NSTextField, field.stringValue.hasPrefix("\(title) (") {
                return field.stringValue
            }
            return view.subviews.lazy.compactMap { muteLabel(in: $0) }.first
        }
        h.coordinator.onStatusIconNeedsUpdate = { [weak coordinator = h.coordinator] in
            guard let coordinator else { return }
            controller.refresh(state: coordinator.buildQuickControlState(displays: []))
        }

        XCTAssertEqual(muteLabel(in: page), "\(title) (내일 01:00까지)")
        let delay = h.coordinator.nextMaintenanceWakeDelay()
        XCTAssertEqual(delay, 61, "Midnight maintenance is due before the mute expires")
        h.clock.current = before.addingTimeInterval(delay)
        h.coordinator.handleAutoExpireTick()

        XCTAssertEqual(h.settings.load().mutedUntilByTitle, [title: expiry])
        XCTAssertEqual(muteLabel(in: page), "\(title) (01:00까지)")

        let expiryDelay = h.coordinator.nextMaintenanceWakeDelay()
        XCTAssertEqual(expiryDelay, 3_599)
        h.clock.current = h.clock.now().addingTimeInterval(expiryDelay)
        h.coordinator.handleAutoExpireTick()

        XCTAssertNil(muteLabel(in: page), "The same maintenance path removes the row at expiry")
    }

    func testMaintenanceTickRemovesExpiredTemporaryMuteFromOpenRoomsTab() throws {
        let calendar = FixedCalendar().calendar
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 12)))
        let title = "Temporary mute regression room"
        let otherTitle = "A later temporary mute"
        let expiry = now.addingTimeInterval(60)
        let laterExpiry = expiry.addingTimeInterval(60)
        let h = makeHarness(now: now, initialSettings: SettingsSnapshot(
            mutedUntilByTitle: [title: expiry, otherTitle: laterExpiry],
            autoExpireOption: .off
        ))
        defer { h.overlay.stop() }
        func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
        let controller = SettingsWindowController(state: state(), callbacks: SettingsWindowCallbacks())
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        func hasMuteRow(_ room: String, in view: NSView) -> Bool {
            if let label = view as? NSTextField, label.stringValue.hasPrefix("\(room) (") { return true }
            return view.subviews.contains { hasMuteRow(room, in: $0) }
        }
        h.coordinator.onStatusIconNeedsUpdate = { [weak coordinator = h.coordinator] in
            guard let coordinator else { return }
            controller.refresh(state: coordinator.buildQuickControlState(displays: []))
        }

        XCTAssertTrue(hasMuteRow(title, in: page))
        XCTAssertTrue(hasMuteRow(otherTitle, in: page))
        XCTAssertEqual(h.coordinator.nextMaintenanceWakeDelay(), 60)
        h.clock.current = expiry
        h.coordinator.handleAutoExpireTick()

        XCTAssertEqual(h.settings.load().mutedUntilByTitle, [otherTitle: laterExpiry])
        XCTAssertFalse(hasMuteRow(title, in: page), "The existing Rooms tab must drop the expired mute without manual refresh")
        XCTAssertTrue(hasMuteRow(otherTitle, in: page))
        XCTAssertEqual(h.coordinator.nextMaintenanceWakeDelay(), 60)

        h.clock.current = laterExpiry
        h.coordinator.handleAutoExpireTick()
        XCTAssertFalse(hasMuteRow(otherTitle, in: page))
    }

    func testIdentifiedDeliveryJoinsItsServerMessageAndOnlyOthersAreFollowedUp() {
        let feed = FakeRoomFeed()
        let pairing = FakePairing()
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll),
                            roomFeed: feed, deliveryPairing: pairing)
        defer { h.overlay.stop() }
        h.coordinator.wire()
        func delivery(_ recId: Int64, _ text: String) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: recId, title: "이전 방 이름", subtitle: nil, body: "홍길동: \(text)", deliveredDate: h.clock.now(), isTest: false,
                rule: MentionRule()
            )
        }
        let shown = NotificationClassifier.makeNotification(
            recId: 0, title: "배포 알림", subtitle: nil, body: "서버 메시지", deliveredDate: h.clock.now(), isTest: false,
            channelId: "401", rule: MentionRule(), explicitSender: "홍길동", inferSenderFromBody: false, channelSeq: 3
        )
        feed.onNotifications?([shown])
        pairing.known = ["서버 메시지": 3]
        let unknown = delivery(2, "모르는 메시지")
        h.coordinator.handleWatcherEvent(.notifications([delivery(1, "서버 메시지"), unknown]))
        let messages = h.engine.snapshot.cards.flatMap(\.messages)
        XCTAssertEqual(Set(messages.map(\.id)), [shown.id, unknown.id])
        XCTAssertEqual(messages.first { $0.id == shown.id }?.recId, 1)
        XCTAssertEqual(feed.asked, [unknown.id])
    }

    func testThreadReplyWatcherWiringForwardsEventsAndIngestsReplies() async {
        let resolver = FakeRoomFeed()
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1
        ), roomFeed: resolver)
        defer { h.overlay.stop() }
        h.coordinator.wire()

        let transition = ChannelTransitionRecord(
            fromChannelId: "32520001",
            toChannelId: "44830001",
            fromTitle: "Monitor Alerts",
            toKnownTitles: []
        )
        h.coordinator.handleReadSyncEvent(.channelTransition(transition))
        h.coordinator.handleReadSyncEvent(.unreadCountIncreased(oldCount: 10, newCount: 11))
        h.coordinator.handleReadSyncEvent(.threadsOverviewUnreadDecreased)
        h.coordinator.handleReadSyncEvent(.channelRead(channelId: "44830001", knownTitles: [], observedAt: h.clock.now()))
        h.coordinator.handleDisplaySleeping()
        h.coordinator.handleDisplayOrSystemWake()
        h.coordinator.handleLowPowerModeChanged(true)
        h.coordinator.handleMemoryPressure(critical: false)

        XCTAssertEqual(h.threadReplyWatcher.transitions, [transition])
        XCTAssertEqual(h.threadReplyWatcher.unreadIncreaseCalls, 1)
        XCTAssertEqual(h.threadReplyWatcher.overviewUnreadDecreaseCalls, 1)
        XCTAssertEqual(h.threadReplyWatcher.readChannelIds, ["44830001"])
        XCTAssertEqual(h.threadReplyWatcher.sleepingStates, [true, false])
        XCTAssertEqual(h.threadReplyWatcher.lowPowerStates, [true])
        XCTAssertEqual(h.threadReplyWatcher.purgeCalls, [false])

        let osNotif = NotificationClassifier.makeNotification(
            recId: 500,
            title: "이디자인",
            subtitle: nil,
            body: "일반 DM",
            deliveredDate: h.clock.now(),
            isTest: false,
            rule: h.settings.load().mentionRule,
            explicitSender: "이디자인"
        )
        h.readSyncWatcher.titleToChannelId[osNotif.title] = "ch-dm"
        h.coordinator.handleWatcherEvent(.notifications([osNotif]))
        let verified = NotificationClassifier.makeNotification(
            recId: 501, title: osNotif.title, subtitle: nil, body: "방을 확인한 메시지",
            deliveredDate: h.clock.now(), isTest: false, channelId: "401", rule: h.settings.load().mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([verified]))
        XCTAssertEqual(h.threadReplyWatcher.deliveredOSNotifications, [osNotif, verified])
        XCTAssertEqual(resolver.asked, [osNotif.id])

        let roomMessage = NotificationClassifier.makeNotification(
            recId: 0, title: "서버에서 받은 방", subtitle: nil, body: "서버 메시지", deliveredDate: h.clock.now(), isTest: false,
            channelId: "402", rule: MentionRule(), explicitSender: "이디자인", inferSenderFromBody: false, channelSeq: 3
        )
        resolver.onNotifications?([roomMessage])
        XCTAssertTrue(h.engine.snapshot.cards.contains { $0.channelId == "402" })

        let thread = ThreadIdentity(channelId: "44830001", parentChannelId: "32520001", parentRoom: "Monitor Alerts", topic: "메모리 오류")
        let title = "Monitor Alerts | 메모리 오류"
        let tenantHost = "fixture.dooray.com"
        func scoped(_ notification: DoorayNotification) -> DoorayNotification {
            var notification = notification
            notification.tenantHost = tenantHost
            return notification
        }
        let reply5 = scoped(NotificationClassifier.makeNotification(
            recId: 0,
            title: title,
            subtitle: nil,
            body: "박리드: RE: 정상 확인되었습니다",
            deliveredDate: h.clock.now().addingTimeInterval(2),
            isTest: false,
            channelId: thread.channelId,
            rule: h.settings.load().mentionRule,
            thread: thread,
            channelLogId: "log-5",
            channelSeq: 5
        ))
        let reply6 = scoped(NotificationClassifier.makeNotification(
            recId: 0,
            title: title,
            subtitle: nil,
            body: "박리드: 추가 조사 중입니다",
            deliveredDate: h.clock.now().addingTimeInterval(3),
            isTest: false,
            channelId: thread.channelId,
            rule: h.settings.load().mentionRule,
            thread: thread,
            channelLogId: "log-6",
            channelSeq: 6
        ))
        let unknownSeq = scoped(NotificationClassifier.makeNotification(
            recId: 501,
            title: title,
            subtitle: nil,
            body: "박리드: 운영 담당자에게도 알렸습니다",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: thread.channelId,
            rule: h.settings.load().mentionRule
        ))
        h.coordinator.handleWatcherEvent(.notifications([unknownSeq]))
        let engine = h.engine
        var confirmedBeforeFirstReply: Bool?
        var partialReadBeforeNewReply: Bool?
        h.coordinator.onMaintenanceScheduleNeedsUpdate = {
            let messages = engine.snapshot.cards.first { $0.channelId == thread.channelId }?.messages ?? []
            if confirmedBeforeFirstReply == nil, messages.contains(where: { $0.id == reply5.id }) {
                confirmedBeforeFirstReply = messages.first { $0.id == unknownSeq.id }?.thread == thread
            }
            if partialReadBeforeNewReply == nil, messages.contains(where: { $0.id == reply6.id }) {
                partialReadBeforeNewReply = !messages.contains { $0.id == reply5.id }
            }
        }
        let watcher = h.threadReplyWatcher
        let drain = expectation(description: "thread confirmation, reads, and replies arrive on main in order")
        // Offscreen AppKit animations can occupy the global worker pool across test cases.
        Thread.detachNewThread {
            watcher.onThreadsConfirmed?([thread], tenantHost, nil)
            watcher.onNotifications?([reply5])
            watcher.onThreadReadThrough?(thread.channelId, 5, tenantHost, nil)
            watcher.onNotifications?([reply6])
            DispatchQueue.main.async { drain.fulfill() }
        }
        let result = await XCTWaiter.fulfillment(of: [drain], timeout: 30)
        XCTAssertEqual(result, .completed)

        XCTAssertEqual(confirmedBeforeFirstReply, true)
        XCTAssertEqual(partialReadBeforeNewReply, true)
        let threadCard = engine.snapshot.cards.first { $0.channelId == thread.channelId }
        XCTAssertEqual(threadCard?.highestPriority, .group)
        XCTAssertEqual(threadCard?.messages.first { $0.id == unknownSeq.id }?.thread, thread)
        XCTAssertEqual(Set(threadCard?.messages.map(\.id) ?? []), [unknownSeq.id, reply6.id])
        XCTAssertTrue(h.readSyncWatcher.recordedSimulatedReads.isEmpty)

        var correlated = unknownSeq
        correlated.channelSeq = 5
        correlated.channelLogId = "matched"
        correlated.thread = thread
        watcher.onDeliveryMatched?(correlated, unknownSeq.id)
        watcher.onThreadReadThrough?(thread.channelId, 5, tenantHost, nil)
        XCTAssertEqual(h.engine.snapshot.cards.first { $0.channelId == thread.channelId }?.messages.map(\.id), [reply6.id])

        watcher.onThreadRead?(thread.channelId, 5, [title], reply6.deliveredDate, tenantHost, nil)
        XCTAssertEqual(h.engine.snapshot.cards.first { $0.channelId == thread.channelId }?.messages.map(\.id), [reply6.id])
        watcher.onThreadRead?(thread.channelId, 6, [title], reply6.deliveredDate, tenantHost, nil)
        XCTAssertFalse(h.engine.snapshot.cards.contains(where: { $0.channelId == thread.channelId }))
        XCTAssertTrue(h.readSyncWatcher.recordedSimulatedReads.isEmpty)
    }

    func testSimulatedChannelReadWithProductionUnprofiledWatcherKeepsRealAlerts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = "simulated-read.example.invalid"
        let channel = "201"
        let config = directory.appendingPathComponent("config.json")
        try #"{"tenantDomains":[{"id":"1","default":true,"domain":"\#(host)"}]}"#
            .write(to: config, atomically: true, encoding: .utf8)
        let resolver = DoorayDeepLinkResolver(configPath: config.path)
        let enricher = DoorayAttachmentEnricher(
            cookieDBPath: directory.appendingPathComponent("Cookies").path, deepLinkResolver: resolver
        )
        let log = directory.appendingPathComponent("log.log")
        try Data().write(to: log)
        var capture: DoorayLogWatcher?
        let h = makeHarness(makeReadSyncWatcher: { clock, settings in
            let watcher = DoorayLogWatcher(
                logDirPath: directory.path, logFilePath: log.path, clock: clock,
                scheduler: InlineScheduler(), settingsStore: settings, callbackQueue: nil,
                apiHostProvider: { resolver.apiHost },
                accountScopeProvider: { enricher.observedLogAccount(forHost: $0) }
            )
            capture = watcher
            return watcher
        })
        defer { h.overlay.stop() }
        let watcher = try XCTUnwrap(capture)
        watcher.seedForTesting()
        let generation = enricher.observedAccountGeneration
        XCTAssertTrue(watcher.isCurrentRoutingAccount(tenantHost: host, accountGeneration: generation))

        func alert(_ id: Int64, owner: UInt64?) -> DoorayNotification {
            var item = DoorayNotification(
                recId: id, title: "Room \(id)", subtitle: nil, body: "Fixture \(id)",
                deliveredDate: h.clock.now(), isTest: false, channelId: channel
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = owner
            return item
        }
        func visible() -> Set<UUID> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
        let current = alert(601, owner: generation)
        let unknown = alert(602, owner: nil)
        h.coordinator.handleWatcherEvent(.notifications([current, unknown]))
        h.coordinator.handleTestNotification(title: "Demo", body: "Fixture", subtitle: nil, channelId: channel, attachment: nil)
        XCTAssertTrue([current.id, unknown.id].allSatisfy(visible().contains))
        XCTAssertTrue(h.engine.snapshot.cards.flatMap(\.messages).contains(where: \.isTest))

        h.coordinator.handleSimulateRead(all: false, channelId: channel)
        XCTAssertEqual(visible(), [current.id, unknown.id])
        XCTAssertTrue(h.threadReplyWatcher.readChannelIds.isEmpty)
        XCTAssertFalse(watcher.isAlreadyReadLocally(channelId: channel, deliveredDate: h.clock.now(),
                                                    tenantHost: host, accountGeneration: generation))
    }

    func testSimulatedChannelReadUsesObservedAccountAndPreservesLocalControls() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let host = "current.example"
        let room = "201"
        let observedAt = h.clock.now()
        h.readSyncWatcher.ownsTitleMappingCache = true
        h.readSyncWatcher.simulatedReadObservation = SimulatedChannelRead(
            tenantHost: host, accountGeneration: 7, observedAt: observedAt, clockGeneration: 3
        )
        h.readSyncWatcher.readClockGeneration = 3

        func delivery(_ id: Int64, room: String = "201", host: String?, generation: UInt64?,
                      offset: TimeInterval = 0) -> DoorayNotification {
            var item = DoorayNotification(
                recId: id, title: "Shared room", subtitle: nil, body: "Message \(id)",
                deliveredDate: observedAt.addingTimeInterval(offset), isTest: false, channelId: room
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            return item
        }
        let current = delivery(601, host: host, generation: 7)
        let previous = delivery(602, host: host, generation: 6)
        let otherHost = delivery(603, host: "previous.example", generation: 7)
        let otherRoom = delivery(604, room: "202", host: host, generation: 7)
        let afterCutoff = delivery(605, host: host, generation: 7, offset: 2)
        let alerts = [current, previous, otherHost, otherRoom, afterCutoff]
        h.clock.current = observedAt.addingTimeInterval(4)
        h.coordinator.handleWatcherEvent(.notifications(alerts))
        h.coordinator.handleTestNotification(title: "Demo", body: "Demo message", subtitle: nil, channelId: room, attachment: nil)

        func visibleIDs() -> Set<UUID> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
        XCTAssertTrue(Set(alerts.map(\.id)).isSubset(of: visibleIDs()))
        XCTAssertTrue(h.engine.snapshot.cards.flatMap(\.messages).contains(where: \.isTest))
        h.coordinator.handleSimulateRead(all: false, channelId: room)
        XCTAssertEqual(visibleIDs(), [previous.id, otherHost.id, otherRoom.id, afterCutoff.id])
        XCTAssertEqual(h.threadReplyWatcher.readChannelIds, [room])
        XCTAssertEqual(h.threadReplyWatcher.channelReadTimes, [observedAt])
        XCTAssertEqual(h.threadReplyWatcher.channelReadAccounts.first?.host, host)
        XCTAssertEqual(h.threadReplyWatcher.channelReadAccounts.first?.generation, 7)
        XCTAssertEqual(h.threadReplyWatcher.channelReadAccounts.first?.clockGeneration, 3)

        h.coordinator.applyEffects(h.engine.markChannelRead(channelId: room, knownTitles: []))
        XCTAssertEqual(visibleIDs(), [otherRoom.id], "Unscoped local control still works across account generations")
    }

    func testSimulatedChannelReadWithoutObservedAccountOnlyClearsTestAlerts() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let room = "201"
        var verified = DoorayNotification(
            recId: 601, title: "Shared room", subtitle: nil, body: "Account message",
            deliveredDate: h.clock.now(), isTest: false, channelId: room
        )
        verified.tenantHost = "previous.example"
        verified.roomReadAccountGeneration = 6
        let local = DoorayNotification(
            recId: 602, title: "Local room", subtitle: nil, body: "Unscoped message",
            deliveredDate: h.clock.now(), isTest: false, channelId: room
        )
        h.coordinator.handleWatcherEvent(.notifications([verified, local]))
        h.coordinator.handleTestNotification(title: "Demo", body: "Demo message", subtitle: nil, channelId: room, attachment: nil)

        h.coordinator.handleSimulateRead(all: false, channelId: room)
        XCTAssertEqual(Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)), [verified.id, local.id])
        XCTAssertTrue(h.threadReplyWatcher.readChannelIds.isEmpty)

        h.readSyncWatcher.simulatedReadObservation = SimulatedChannelRead(
            tenantHost: "previous.example", accountGeneration: 6, observedAt: h.clock.now(), clockGeneration: 0
        )
        h.readSyncWatcher.readClockGeneration = 1
        h.coordinator.handleSimulateRead(all: false, channelId: room)
        XCTAssertEqual(Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)), [verified.id, local.id])
        XCTAssertTrue(h.threadReplyWatcher.readChannelIds.isEmpty)

        h.coordinator.handleTestNotification(title: "Demo", body: "Demo message", subtitle: nil, channelId: room, attachment: nil)
        h.coordinator.handleSimulateRead(all: true, channelId: nil)
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
        XCTAssertEqual(h.threadReplyWatcher.allReadCutoffs, [h.clock.now()])
    }

    func testDelayedChannelReadRetainsNewerReplyAndForwardsObservationTime() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let observedAt = h.clock.now()
        func notification(_ id: Int64, offset: TimeInterval) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: id, title: "개발팀 | 운영", subtitle: nil, body: "김개발: 답글 \(id)",
                deliveredDate: observedAt.addingTimeInterval(offset), isTest: false, channelId: "9101",
                rule: MentionRule()
            )
        }
        let old = notification(601, offset: 0)
        let newer = notification(602, offset: 3)
        h.clock.current = observedAt.addingTimeInterval(4)
        h.coordinator.handleWatcherEvent(.notifications([old, newer]))
        h.readSyncWatcher.readClockGeneration = 1
        h.coordinator.handleReadSyncEvent(.channelRead(channelId: "9101", knownTitles: [], observedAt: observedAt, readClockGeneration: 0))
        XCTAssertEqual(Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)), [old.id, newer.id])
        XCTAssertTrue(h.threadReplyWatcher.channelReadTimes.isEmpty)
        h.coordinator.handleReadSyncEvent(.channelRead(channelId: "9101", knownTitles: [], observedAt: observedAt, readClockGeneration: 1))

        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [newer.id])
        XCTAssertEqual(h.threadReplyWatcher.readChannelIds, ["9101"])
        XCTAssertEqual(h.threadReplyWatcher.channelReadTimes, [observedAt])
    }

    func testDelayedRoomReadDoesNotForwardCutoffForRetainedVerifiedThread() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "Release Room", topic: "Schedule")
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: "Release Room | Schedule", subtitle: nil, body: "Still unread",
            deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId, rule: MentionRule(),
            thread: thread, channelSeq: 5
        )
        h.coordinator.applyEffects(h.engine.show(reply))
        XCTAssertEqual(try XCTUnwrap(h.engine.snapshot.cards.first).messages.map(\.id), [reply.id])

        h.coordinator.handleReadSyncEvent(.channelRead(
            channelId: thread.channelId, knownTitles: [], observedAt: h.clock.now()
        ))

        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [reply.id])
        XCTAssertTrue(h.threadReplyWatcher.channelReadTimes.isEmpty)
    }

    func testGlobalReadForwardsObservationCutoffInsteadOfConfirmationTime() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let observedAt = h.clock.now()
        func notification(_ id: Int64, _ offset: TimeInterval) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: id, title: "개발팀 | 운영", subtitle: nil, body: "김개발: 답글 \(id)",
                deliveredDate: observedAt.addingTimeInterval(offset), isTest: false, channelId: "9101",
                rule: MentionRule()
            )
        }
        let old = notification(601, 0)
        let newer = notification(602, 0.5)
        h.clock.current = observedAt.addingTimeInterval(1.2)
        h.coordinator.handleWatcherEvent(.notifications([old, newer]))
        h.readSyncWatcher.readClockGeneration = 1
        h.coordinator.handleReadSyncEvent(.allReadBefore(observedAt, readClockGeneration: 0))
        XCTAssertEqual(Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)), [old.id, newer.id])
        XCTAssertTrue(h.threadReplyWatcher.allReadCutoffs.isEmpty)
        h.coordinator.handleReadSyncEvent(.allReadBefore(observedAt, readClockGeneration: 1))

        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [newer.id])
        XCTAssertEqual(h.threadReplyWatcher.allReadCutoffs, [observedAt])
    }

    func testRecentHistoryKeepsDistinctSendersAndMessagesButMergesMatchingDeliveries() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let thread = ThreadIdentity(channelId: "thread-1", parentRoom: "개발팀", topic: "운영")
        func os(_ id: Int64, _ sender: String, _ body: String, channelId: String = "thread-1") -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: id,
                title: "개발팀 | 운영",
                subtitle: nil,
                body: body,
                deliveredDate: h.clock.now(),
                isTest: false,
                channelId: channelId,
                rule: MentionRule(),
                explicitSender: sender
            )
        }
        func server(_ seq: Int64, _ sender: String, _ body: String) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: 0,
                title: "개발팀 | 운영",
                subtitle: nil,
                body: body,
                deliveredDate: h.clock.now().addingTimeInterval(1),
                isTest: false,
                channelId: thread.channelId,
                rule: MentionRule(),
                explicitSender: sender,
                thread: thread,
                channelLogId: "log-\(seq)",
                channelSeq: seq
            )
        }
        let check = os(1, "개발자A", "확인")
        let yes = os(2, "개발자A", "네")
        let media = os(3, "개발자A", "사진을 보냈습니다.")
        let otherRoom = os(4, "개발자A", "배포 결과를 다시 확인했습니다", channelId: "regular-room")
        h.watcher.recentNotifications = [check, yes, media, otherRoom]
        h.threadReplyWatcher.recentNotifications = [
            server(1, "개발자A", "확인 부탁드립니다"),
            server(2, "개발자B", "네"),
            server(3, "개발자A", "[사진]"),
            server(4, "개발자A", "배포 결과를 다시 확인했습니다")
        ]

        let recent = h.coordinator.recentNotificationMenuItems()
        XCTAssertEqual(recent.count, 7)
        XCTAssertEqual(Set(recent.filter { $0.snippet == "네" }.compactMap(\.sender)), ["개발자A", "개발자B"])
        XCTAssertEqual(recent.filter { $0.snippet == "배포 결과를 다시 확인했습니다" }.count, 2)
        XCTAssertEqual(recent.first { $0.id == media.id }?.thread, thread)
        XCTAssertEqual(h.coordinator.recentNotificationMenuItems().map(\.id), recent.map(\.id))

        let live = makeHarness()
        defer { live.overlay.stop() }
        live.coordinator.wire()
        live.threadReplyWatcher.onNotifications?([server(8, "개발자A", "네")])
        live.coordinator.handleWatcherEvent(.notifications([yes]))
        XCTAssertEqual(live.threadReplyWatcher.deliveredOSNotifications.last?.channelSeq, 8)
        live.threadReplyWatcher.onNotifications?([server(9, "개발자A", "네")])
        XCTAssertEqual(Set(live.engine.snapshot.recentNotifications.compactMap(\.channelSeq)), [8, 9])
    }

    func testPauseTransitionWakesDueSnoozedCardsImmediately() {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            isPaused: true
        ))
        defer { h.overlay.stop() }
        h.coordinator.wire()

        let notif = NotificationClassifier.makeNotification(
            recId: 700,
            title: "보류 테스트방",
            subtitle: nil,
            body: "김개발: 확인 필요",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "ch-snooze",
            rule: MentionRule()
        )
        _ = h.engine.show(notif, bypassFilter: true)
        let cardId = h.engine.snapshot.cards.first!.id
        _ = h.engine.snoozeCard(cardId: cardId, duration: 300)
        XCTAssertEqual(h.engine.snapshot.cards.count, 0)
        XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 1)

        // Advance past snooze wake time while paused, then unpause -> card wakes immediately
        h.clock.current = h.clock.current.addingTimeInterval(400)
        h.coordinator.togglePause()

        XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 0)
        XCTAssertEqual(h.engine.snapshot.cards.count, 1)
    }

    func testOpenRecentDrawerRefreshesAttachmentPreviewAfterAlertExpires() async throws {
        for mode in [DisplayMode.banner, .dedicatedBoard] {
            let settings = SettingsSnapshot(
                displayMode: mode, filterMode: .priorityAll, toastDuration: 0, autoExpireOption: .minutes30
            )
            let h = makeHarness(initialSettings: settings)
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            h.enricher.deferEnrichment = true

            func note(_ id: Int64, body: String) -> DoorayNotification {
                NotificationClassifier.makeNotification(
                    recId: id, title: "Dooray! Build \(id)", subtitle: nil, body: body, deliveredDate: h.clock.now(),
                    isTest: false, channelId: "42", rule: settings.mentionRule
                )
            }
            let unchanged = note(1, body: "")
            let enriched = note(2, body: "")
            h.coordinator.handleWatcherEvent(.notifications([unchanged, enriched]))
            XCTAssertEqual(h.enricher.enrichCalls.map(\.0), [unchanged.id, enriched.id])
            if mode == .banner {
                let banner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
                try XCTUnwrap(banner.onDismissRequested)(banner)
            } else {
                h.clock.current = h.clock.now().addingTimeInterval(AutoExpireOption.minutes30.seconds + 1)
                h.coordinator.handleAutoExpireTick()
            }
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
            XCTAssertTrue(h.engine.snapshot.cards.isEmpty)

            let panel = QuickControlPanel(
                callbacks: h.coordinator.buildQuickControlCallbacks(),
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
            )
            defer {
                h.coordinator.onStatusIconNeedsUpdate = nil
                panel.dismiss()
            }
            func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
            h.coordinator.onStatusIconNeedsUpdate = { panel.update(state: state()) }
            panel.show(
                anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state(),
                visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
            )
            panel.simulateRecentDrawerToggleForTesting()
            let before = state().recentItems
            let originalLabels = before.map(\.title)
            XCTAssertEqual(Set(before.map(\.id)), [unchanged.id, enriched.id])
            XCTAssertEqual(panel.recentDrawerRowLabelsListForTesting, originalLabels)
            let initialRebuilds = panel.rebuildCountForTesting

            try h.enricher.complete(unchanged.id, with: NotificationAttachment(
                title: nil, text: "Not part of the drawer preview", titleLink: nil, colorHex: nil
            ))
            await drainSummaryCallbacks()
            XCTAssertEqual(panel.recentDrawerRowLabelsListForTesting, originalLabels)
            XCTAssertEqual(panel.rebuildCountForTesting, initialRebuilds)

            let preview = "Deployment finished"
            try h.enricher.complete(enriched.id, with: NotificationAttachment(title: preview, text: nil, titleLink: nil, colorHex: nil))
            await drainSummaryCallbacks()
            XCTAssertEqual(state().recentItems.map(\.id), before.map(\.id))
            XCTAssertEqual(state().recentItems.first { $0.id == enriched.id }?.snippet, preview)
            XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
            XCTAssertTrue(h.engine.snapshot.cards.isEmpty)
            XCTAssertEqual(panel.recentDrawerRowLabelsListForTesting, before.map {
                $0.id == enriched.id ? "\($0.title) — \(preview)" : $0.title
            }, "\(mode)")
            XCTAssertEqual(panel.rebuildCountForTesting, initialRebuilds + 1)
            panel.update(state: state())
            XCTAssertEqual(panel.rebuildCountForTesting, initialRebuilds + 1)

            let index = try XCTUnwrap(before.firstIndex { $0.id == enriched.id })
            panel.simulateRecentRowTapForTesting(index: index)
            let replayed = mode == .banner ? h.overlay.presentedBannerDeliveries : h.engine.snapshot.cards.flatMap(\.messages)
            XCTAssertEqual(replayed.map(\.id), [enriched.id])
            XCTAssertEqual(replayed.first?.attachment?.title, preview)
        }
    }

    func testLateAttachmentExclusionRefreshesOpenQuickControlSnoozes() async throws {
        let rejected = bannerNote(1, "[사진]", room: "41")
        let retained = bannerNote(2, "[사진]", room: "42")
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, filterMode: .priorityAll, toastDuration: 0, mutedKeywords: ["exclude-me"]
        ))
        defer { h.overlay.stop() }
        h.enricher.deferEnrichment = true
        for note in [rejected, retained] {
            h.coordinator.handleWatcherEvent(.notifications([note]))
            h.coordinator.applyEffects(h.engine.snoozeCard(cardId: note.id, duration: 600))
        }
        XCTAssertEqual(h.enricher.enrichCalls.map(\.0), [rejected.id, retained.id])
        XCTAssertEqual(h.engine.snapshot.snoozedCards.count, 2)
        XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)

        func badge(in view: NSView) -> PillActionButton? {
            if let button = view as? PillActionButton, button.title.hasPrefix("보류 ") { return button }
            return view.subviews.lazy.compactMap { badge(in: $0) }.first
        }
        func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
        let originalEntries = state().snoozedCards
        let panel = QuickControlPanel(
            callbacks: h.coordinator.buildQuickControlCallbacks(),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { h.clock.now() }
        )
        defer {
            h.coordinator.onStatusIconNeedsUpdate = nil
            panel.dismiss()
        }
        h.coordinator.onStatusIconNeedsUpdate = { panel.update(state: state()) }
        panel.show(
            anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state(),
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        XCTAssertEqual(badge(in: try XCTUnwrap(panel.contentView))?.title, "보류 2건")
        let initialRebuilds = panel.rebuildCountForTesting

        // Capture the real button's menu without starting AppKit tracking.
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

        func openMenu() throws -> NSMenu {
            capturedMenu = nil
            let button = try XCTUnwrap(badge(in: try XCTUnwrap(panel.contentView)))
            XCTAssertTrue(button.accessibilityPerformPress())
            return try XCTUnwrap(capturedMenu)
        }
        func offeredRooms(_ menu: NSMenu) -> [String] {
            menu.items.compactMap { item in
                guard item.representedObject is String else { return nil }
                return String(item.title.prefix(while: { $0 != "(" })).trimmingCharacters(in: .whitespaces)
            }
        }
        let oldMenu = try openMenu()
        XCTAssertEqual(Set(offeredRooms(oldMenu)), [rejected.title, retained.title])
        let staleRow = try XCTUnwrap(oldMenu.items.firstIndex { $0.title.hasPrefix("\(rejected.title) (") })

        try h.enricher.complete(retained.id, with: NotificationAttachment(title: "Live file", text: nil, titleLink: nil, colorHex: nil))
        await drainSummaryCallbacks()
        XCTAssertEqual(state().snoozedCards.map(\.card.id), originalEntries.map(\.card.id))
        XCTAssertEqual(badge(in: try XCTUnwrap(panel.contentView))?.title, "보류 2건")
        XCTAssertEqual(panel.rebuildCountForTesting, initialRebuilds)
        panel.update(state: state())
        XCTAssertEqual(panel.rebuildCountForTesting, initialRebuilds, "A snooze's attachment is not part of the controls")
        XCTAssertEqual(Set(offeredRooms(try openMenu())), [rejected.title, retained.title])

        try h.enricher.complete(rejected.id, with: NotificationAttachment(title: "exclude-me", text: nil, titleLink: nil, colorHex: nil))
        await drainSummaryCallbacks()
        XCTAssertEqual(state().snoozedCards.flatMap(\.card.messages).map(\.id), [retained.id])
        XCTAssertEqual(badge(in: try XCTUnwrap(panel.contentView))?.title, "보류 1건")
        XCTAssertEqual(panel.rebuildCountForTesting, initialRebuilds + 1)
        let newMenu = try openMenu()
        XCTAssertEqual(offeredRooms(newMenu), [retained.title])
        XCTAssertEqual(newMenu.items.count, 1)

        oldMenu.dispatchEnabledItem(at: staleRow)
        XCTAssertTrue(h.overlay.presentedBannerDeliveries.isEmpty)
        XCTAssertEqual(state().snoozedCards.flatMap(\.card.messages).map(\.id), [retained.id])
        XCTAssertEqual(panel.rebuildCountForTesting, initialRebuilds + 1)

        let retainedRow = try XCTUnwrap(newMenu.items.firstIndex { $0.title.hasPrefix("\(retained.title) (") })
        newMenu.dispatchEnabledItem(at: retainedRow)
        XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), [retained.id])
        XCTAssertEqual(h.overlay.presentedBannerDeliveries.first?.attachment?.title, "Live file")
        XCTAssertTrue(state().snoozedCards.isEmpty)
        XCTAssertNil(badge(in: try XCTUnwrap(panel.contentView)))
    }

    func testCriticalPressureRemovesDiscardedPausedArrivalsFromOpenRecentDrawer() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.coordinator.togglePause()

        let osItem = bannerNote(600, "OS fallback", room: "os")
        h.watcher.recentNotifications = [osItem]
        h.coordinator.handleWatcherEvent(.notifications([osItem]))
        let replies = (601...607).map { i in
            let item = bannerNote(Int64(i), "Server reply \(i)", room: "\(i)")
            return DoorayNotification(
                recId: 0, title: item.title, subtitle: nil, body: item.body,
                deliveredDate: item.deliveredDate, isTest: false, channelId: item.channelId, channelSeq: 1
            )
        }
        h.threadReplyWatcher.recentNotifications = Array(replies.reversed())
        h.threadReplyWatcher.onNotifications?(replies)
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 8)

        let panel = QuickControlPanel(
            callbacks: h.coordinator.buildQuickControlCallbacks(),
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { panel.dismiss() }
        func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
        h.coordinator.onStatusIconNeedsUpdate = { panel.update(state: state()) }
        panel.show(
            anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state(),
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        panel.simulateRecentDrawerToggleForTesting()
        func hasCatchUpBadge(_ count: Int, in view: NSView) -> Bool {
            if let label = view as? NSTextField, label.stringValue == "일시정지 중 도착한 알림 \(count)건" { return true }
            return view.subviews.contains { hasCatchUpBadge(count, in: $0) }
        }
        let originalRows = panel.recentDrawerRowLabelsListForTesting
        XCTAssertEqual(originalRows.count, 8)
        XCTAssertTrue(hasCatchUpBadge(8, in: try XCTUnwrap(panel.contentView)))
        let discardedRow = try XCTUnwrap(originalRows.first { $0.contains("Server reply 601") })

        h.coordinator.handleMemoryPressure(critical: true)
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 5)
        XCTAssertEqual(h.engine.snapshot.recentNotifications.count, 5)
        let remainingRows = panel.recentDrawerRowLabelsListForTesting
        XCTAssertTrue(hasCatchUpBadge(5, in: try XCTUnwrap(panel.contentView)))
        XCTAssertFalse(hasCatchUpBadge(8, in: try XCTUnwrap(panel.contentView)))
        if let staleIndex = remainingRows.firstIndex(of: discardedRow) {
            panel.simulateRecentRowTapForTesting(index: staleIndex)
            XCTFail("Offered a discarded server-only arrival; tapping it left \(h.engine.visibleCount) cards visible")
        }
        XCTAssertEqual(remainingRows, Array(originalRows.prefix(5)) + Array(originalRows.suffix(1)))
        panel.simulateRecentRowTapForTesting(index: 0)
        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [try XCTUnwrap(replies.last).id])
    }

    func testTemporaryMuteAndPausedCatchUpCallbackInCoordinator() {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            isPaused: true
        ))
        defer { h.overlay.stop() }
        h.coordinator.wire()

        var catchUpCounts: [Int] = []
        h.coordinator.onPausedCatchUpAvailable = { count in
            catchUpCounts.append(count)
        }

        let pausedMsg = NotificationClassifier.makeNotification(
            recId: 800,
            title: "정지중방",
            subtitle: nil,
            body: "이디자인: 확인 부탁",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "ch-paused",
            rule: MentionRule()
        )
        h.coordinator.handleWatcherEvent(.notifications([pausedMsg]))
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)

        h.coordinator.togglePause()
        XCTAssertEqual(catchUpCounts, [1])

        // Temporary mute from coordinator removes visible card and records mutedUntilByTitle
        h.coordinator.showPausedArrivals()
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 0)
        XCTAssertEqual(h.engine.snapshot.cards.count, 1)
        h.coordinator.muteRoomTemporarily(title: "정지중방", duration: 3600)
        XCTAssertEqual(h.engine.snapshot.cards.count, 0)
        XCTAssertNotNil(h.settings.load().mutedUntilByTitle["정지중방"])
    }

    func testCatchUpToastPressDuringFadeNeverRestoresUnrelatedHistory() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.coordinator.onPausedCatchUpAvailable = { [weak overlay = h.overlay] count in
            overlay?.showCatchUpToast(count: count)
        }

        let previous = bannerNote(801, "Previously dismissed", room: "801")
        let arrival = bannerNote(802, "Buffered while paused", room: "802")
        h.coordinator.handleWatcherEvent(.notifications([previous]))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let previousCard = try XCTUnwrap(panel.cardViewsForTesting.first)
        let dismiss = try XCTUnwrap(previousCard.actionButtonsForTesting.first {
            $0.toolTip == "두레이를 열지 않고 카드만 닫기"
        })
        XCTAssertTrue(dismiss.accessibilityPerformPress())
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)

        h.coordinator.togglePause()
        h.coordinator.handleWatcherEvent(.notifications([arrival]))
        h.coordinator.resumePause()
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)
        XCTAssertTrue(h.engine.snapshot.cards.isEmpty)

        func catchUpButton(in view: NSView) -> PillActionButton? {
            guard !view.isHidden else { return nil }
            if let button = view as? PillActionButton, button.title == "보기" { return button }
            return view.subviews.lazy.compactMap { catchUpButton(in: $0) }.first
        }

        let button = try XCTUnwrap(catchUpButton(in: try XCTUnwrap(panel.contentView)))
        XCTAssertTrue(panel.isVisible)
        XCTAssertTrue(panel.hasScheduledUndoDismissForTesting)
        // Shorten the real AppKit toast lifetime with its hover path and the fixture clock.
        h.clock.current = h.clock.now().addingTimeInterval(6)
        panel.setUndoToastHoveredForTesting(true)
        panel.setUndoToastHoveredForTesting(false)
        let deadline = Date().addingTimeInterval(30)
        while panel.hasScheduledUndoDismissForTesting && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        XCTAssertFalse(panel.hasScheduledUndoDismissForTesting, "The expiry must run before the press")
        if button.title == "보기", !button.isHiddenOrHasHiddenAncestor {
            _ = button.accessibilityPerformPress()
        }

        let visibleIDs = h.engine.snapshot.cards.flatMap(\.messages).map(\.recId)
        XCTAssertEqual(visibleIDs, h.engine.snapshot.pausedArrivalCount == 0 ? [arrival.recId] : [],
                       "A fading catch-up toast must not activate unrelated history")
    }

    @MainActor
    func testDedicatedBoardPanelSnoozeAndMuteUndoToastsUseSpecificActions() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let msg = NotificationClassifier.makeNotification(
            recId: 901,
            title: "리뷰방",
            subtitle: nil,
            body: "김개발: 확인 요청",
            deliveredDate: now,
            isTest: false,
            channelId: "ch-undo-toast",
            rule: MentionRule()
        )
        let card = ChannelCard(id: UUID(), channelId: "ch-undo-toast", title: "리뷰방", messages: [msg], isPinned: false)
        let snapshot = BoardSnapshot(cards: [card], watcherStatus: .watching(appId: 59, lastRecId: 901), displayMode: .dedicatedBoard)
        let panel = DedicatedBoardPanel(
            frame: NSRect(x: 0, y: 0, width: 340, height: 600),
            settings: SettingsSnapshot(displayMode: .dedicatedBoard),
            nowProvider: { now }
        )
        var wokeIds: [UUID] = []
        var unmutedRooms: [String] = []
        var untempMutedRooms: [String] = []
        var undoDismissCalls = 0
        panel.onWakeSnoozedCard = { wokeIds.append($0) }
        panel.onChannelUnmute = { if case .title(let title) = $0 { unmutedRooms.append(title) } }
        panel.onChannelUnmuteTemporary = { if case .title(let title) = $0 { untempMutedRooms.append(title) } }
        panel.onUndoDismissed = { undoDismissCalls += 1 }
        panel.update(snapshot: snapshot, settings: SettingsSnapshot(displayMode: .dedicatedBoard), highlightedCardId: nil, pulseHighPriority: false)

        // Snooze -> undo invokes onWakeSnoozedCard
        panel.triggerCardActionForTesting(.snooze(3600), cardId: card.id)
        panel.triggerUndoToastTapForTesting()
        XCTAssertEqual(wokeIds, [card.id])
        XCTAssertEqual(undoDismissCalls, 0)

        // Mute -> undo invokes onChannelUnmute
        panel.triggerCardActionForTesting(.mute, cardId: card.id)
        panel.triggerUndoToastTapForTesting()
        XCTAssertEqual(unmutedRooms, ["리뷰방"])
        XCTAssertEqual(undoDismissCalls, 0)

        // Temporary mute -> undo invokes onChannelUnmuteTemporary
        panel.triggerCardActionForTesting(.muteTemporarily(3600), cardId: card.id)
        panel.triggerUndoToastTapForTesting()
        XCTAssertEqual(untempMutedRooms, ["리뷰방"])
        XCTAssertEqual(undoDismissCalls, 0)
    }

    func testMilestone8PrewarmThrottleAndLowPowerExitRefreshesSummaries() {
        let h = makeHarness(
            initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                enableOnDeviceSummary: true
            )
        )
        defer { h.overlay.stop() }

        // Throttled / paused guards skip standby prewarm
        h.summarizer.isThrottled = true
        h.coordinator.prewarmSummarizerIfEligible()
        XCTAssertEqual(h.summarizer.prewarmCalls, 0)

        h.summarizer.isThrottled = false
        _ = h.settings.update { $0.isPaused = true }
        h.coordinator.prewarmSummarizerIfEligible()
        XCTAssertEqual(h.summarizer.prewarmCalls, 0)

        // Exiting Low Power Mode prewarms standby session & refreshes pending card summaries
        _ = h.settings.update { $0.isPaused = false }
        let longBody = "김개발: " + String(repeating: "실시간 배포 이슈 대응 부탁드립니다. ", count: 5)
        let longMsg = NotificationClassifier.makeNotification(
            recId: 910, title: "배포방", subtitle: nil, body: longBody,
            deliveredDate: h.clock.now(), isTest: false, channelId: "ch-lpm", rule: MentionRule()
        )
        h.coordinator.handleWatcherEvent(.notifications([longMsg]))
        h.summarizer.calls.removeAll()

        h.coordinator.handleLowPowerModeChanged(true)
        XCTAssertEqual(h.summarizer.prewarmCalls, 0)

        h.coordinator.handleLowPowerModeChanged(false)
        XCTAssertEqual(h.summarizer.prewarmCalls, 1)
    }

    func testDedicatedBoardShortcutHintsTrackGlobalShortcutSetting() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard,
            enableGlobalHotKeys: true
        ))
        defer { h.overlay.stop() }
        h.overlay.refreshBoardIfEligible()
        let header = try XCTUnwrap(h.overlay.boardPanelForTesting?.headerViewForTesting)
        let pause = header.pauseButtonForTesting
        let hide = header.hideBoardButtonForTesting

        XCTAssertTrue(pause.toolTip?.contains("⌃⌥⌘P") == true)
        XCTAssertTrue(hide.toolTip?.contains("⌃⌥⌘B") == true)

        func assertNoShortcut(_ shortcut: String, on button: PillActionButton, phase: String,
                              file: StaticString = #filePath, line: UInt = #line) {
            guard let toolTip = button.toolTip, let help = button.accessibilityHelp() else {
                XCTFail("\(phase): missing tooltip or accessibility help", file: file, line: line)
                return
            }
            XCTAssertFalse(toolTip.contains(shortcut), "\(phase) tooltip: \(toolTip)", file: file, line: line)
            XCTAssertFalse(help.contains(shortcut), "\(phase) accessibility help: \(help)", file: file, line: line)
        }

        h.coordinator.toggleEnableGlobalHotKeys()
        XCTAssertFalse(h.settings.load().enableGlobalHotKeys)
        XCTAssertEqual(h.hotKeys.unregisterCount, 1)
        XCTAssertTrue(h.overlay.boardPanelForTesting?.headerViewForTesting === header)
        assertNoShortcut("⌃⌥⌘P", on: pause, phase: "After disabling shortcuts")
        assertNoShortcut("⌃⌥⌘B", on: hide, phase: "After disabling shortcuts")
        XCTAssertTrue(hide.toolTip?.contains("메뉴 막대") == true)

        h.coordinator.togglePause()
        XCTAssertTrue(h.settings.load().isPaused)
        assertNoShortcut("⌃⌥⌘P", on: pause, phase: "After rendering the paused board")
        assertNoShortcut("⌃⌥⌘B", on: hide, phase: "After rendering the paused board")

        h.coordinator.toggleEnableGlobalHotKeys()
        XCTAssertEqual(h.hotKeys.registerCount, 1)
        XCTAssertTrue(pause.accessibilityHelp()?.contains("⌃⌥⌘P") == true)
        XCTAssertTrue(hide.accessibilityHelp()?.contains("⌃⌥⌘B") == true)
    }

    func testDedicatedBoardHeaderButtonsUpdateRenderedUIEndToEnd() throws {
        let h = makeHarness(
            initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                hiddenChannelTitles: ["숨긴 테스트방"],
                targetDisplayName: "Offscreen Display",
                targetDisplayId: 1
            )
        )
        defer { h.overlay.stop() }
        h.coordinator.wire()
        h.overlay.refreshBoardIfEligible()

        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let header = panel.headerViewForTesting

        // 1. Icon semantic contract: hide-board uses eye.slash, privacy mode uses lock.open/lock.fill
        XCTAssertEqual(header.hideBoardButtonForTesting.leadingSymbolNameForTesting, "eye.slash")
        XCTAssertEqual(header.privacyButtonForTesting.leadingSymbolNameForTesting, "lock.open")
        XCTAssertFalse(header.isPrivacyPillVisibleForTesting)
        XCTAssertTrue(header.settingsButtonTitleForTesting.contains("숨김 1"))

        // 2. Clicking privacy button in Standby (0 cards) immediately updates rendered header button & privacyPill
        _ = header.privacyButtonForTesting.accessibilityPerformPress()
        XCTAssertTrue(h.settings.load().privacyModeEnabled)
        XCTAssertEqual(header.privacyButtonForTesting.leadingSymbolNameForTesting, "lock.fill")
        XCTAssertTrue(header.privacyButtonForTesting.hasAccentTintForTesting)
        XCTAssertTrue(header.isPrivacyPillVisibleForTesting)

        // 3. Clicking the visible header privacyPill toggles privacy mode back OFF cleanly
        _ = header.privacyPillForTesting.accessibilityPerformPress()
        XCTAssertFalse(h.settings.load().privacyModeEnabled)
        XCTAssertEqual(header.privacyButtonForTesting.leadingSymbolNameForTesting, "lock.open")
        XCTAssertFalse(header.privacyButtonForTesting.hasAccentTintForTesting)
        XCTAssertFalse(header.isPrivacyPillVisibleForTesting)

        // 4. Filter cycle button updates persisted filterMode and header accent tint
        _ = header.filterCycleButtonForTesting.accessibilityPerformPress()
        XCTAssertEqual(h.settings.load().filterMode, .humanOnly)
        XCTAssertTrue(header.filterCycleButtonForTesting.hasAccentTintForTesting)

        // 5. Pause stays in-place on header button (switches to play.fill + accent tint, and tapping resumes)
        XCTAssertFalse(header.pauseButtonForTesting.isHidden)
        XCTAssertEqual(header.pauseButtonForTesting.leadingSymbolNameForTesting, "pause.fill")
        XCTAssertFalse(header.pauseButtonForTesting.hasAccentTintForTesting)
        h.coordinator.togglePause()
        XCTAssertTrue(h.settings.load().isPaused)
        XCTAssertFalse(header.pauseButtonForTesting.isHidden)
        XCTAssertEqual(header.pauseButtonForTesting.leadingSymbolNameForTesting, "play.fill")
        XCTAssertTrue(header.pauseButtonForTesting.hasAccentTintForTesting)
        _ = header.pauseButtonForTesting.accessibilityPerformPress()
        XCTAssertFalse(h.settings.load().isPaused)
        XCTAssertEqual(header.pauseButtonForTesting.leadingSymbolNameForTesting, "pause.fill")
        XCTAssertFalse(header.pauseButtonForTesting.hasAccentTintForTesting)

        // 6. unmuteAllRooms updates rendered header settings badge immediately
        h.coordinator.unmuteAllRooms()
        XCTAssertTrue(h.settings.load().hiddenChannelTitles.isEmpty)
        XCTAssertEqual(header.settingsButtonTitleForTesting, "설정")

        // 7. Clicking eye.slash hide-board button hides the dedicated board panel end-to-end
        _ = header.hideBoardButtonForTesting.accessibilityPerformPress()
        XCTAssertTrue(h.settings.load().isBoardHidden)
        XCTAssertNil(h.overlay.boardPanelForTesting)
    }

    func testReplayHistoryIncludesThreadReplyWatcherRecentNotificationsAndDrawerRendersThreadBadge() throws {
        let h = makeHarness(
            initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                targetDisplayName: "Offscreen Display",
                targetDisplayId: 1
            )
        )
        defer { h.overlay.stop() }
        h.coordinator.wire()

        let base = h.clock.now().addingTimeInterval(-120)
        let osOld = NotificationClassifier.makeNotification(
            recId: 201,
            title: "일반 대화방",
            subtitle: nil,
            body: "김개발: 안녕하세요",
            deliveredDate: base,
            isTest: false,
            channelId: "room-old",
            rule: MentionRule()
        )
        let threadNew = NotificationClassifier.makeNotification(
            recId: 0,
            title: "[팀] 서비스 배포 | repo 서버 반영 확인",
            subtitle: nil,
            body: "굿",
            deliveredDate: base.addingTimeInterval(60),
            isTest: false,
            channelId: "thread-9001",
            rule: MentionRule(),
            explicitSender: "박리드",
            thread: ThreadIdentity(channelId: "thread-9001", parentRoom: "[팀] 서비스 배포", topic: "repo 서버 반영 확인")
        )
        h.watcher.recentNotifications = [osOld]
        h.threadReplyWatcher.recentNotifications = [threadNew]

        let history = h.coordinator.recentNotificationMenuItems()
        XCTAssertEqual(history.count, 2)
        XCTAssertEqual(history.first?.title, "[팀] 서비스 배포 | repo 서버 반영 확인")
        XCTAssertEqual(history.first?.sender, "박리드")
        XCTAssertEqual(h.coordinator.nextReplayableTitle(), "[팀] 서비스 배포 | repo 서버 반영 확인")

        // QuickControlPanel recent drawer displays "글타래" badge and sender in row title
        let quickState = QuickControlState(
            settings: h.settings.load(),
            watcherStatus: .watching(appId: 1, lastRecId: 201),
            displays: [DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: DisplayRect(x: 0, y: 0, width: 1280, height: 800), visibleFrame: DisplayRect(x: 0, y: 0, width: 1280, height: 775), isPrimary: true)],
            resolvedDisplay: nil,
            targetDisplayName: "Offscreen Display",
            highPriorityItems: [],
            recentItems: history,
            dismissedHistory: [],
            snoozedCards: [],
            recentTitles: [],
            visibleCount: 0,
            pausedArrivalCount: 0,
            pausedCatchUpSummary: nil,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: false,
            summarizerAvailability: .unsupportedOS,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: h.clock.now(),
            calendar: h.calendar.calendar
        )
        let quickPanel = QuickControlPanel(callbacks: QuickControlCallbacks())
        defer { quickPanel.dismiss() }
        quickPanel.show(
            anchoredTo: NSRect(x: 800, y: 760, width: 28, height: 22),
            state: quickState,
            visibleFrameOverride: NSRect(x: 0, y: 0, width: 1280, height: 775)
        )
        quickPanel.simulateRecentDrawerToggleForTesting()
        let contentView = try XCTUnwrap(quickPanel.contentView)
        var labels: [String] = []
        func collectTextFields(_ view: NSView) {
            if let tf = view as? NSTextField { labels.append(tf.stringValue) }
            for sub in view.subviews { collectTextFields(sub) }
        }
        collectTextFields(contentView)
        XCTAssertTrue(labels.contains("글타래"))
        XCTAssertTrue(labels.contains(where: { $0.contains("박리드: 굿") }))

        // Replay Latest brings back the thread card onto the board with sender intact
        h.coordinator.replayLatest()
        XCTAssertEqual(h.engine.snapshot.cards.first?.channelId, "thread-9001")
        XCTAssertEqual(h.engine.snapshot.cards.first?.messages.first?.sender, "박리드")
    }

    func testExternalWindowActivationOrSpaceChangeReassertsActiveBannersOnly() throws {
        let settings = SettingsSnapshot(
            displayMode: .banner,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1
        )
        let h = makeHarness(initialSettings: settings)
        defer { h.overlay.stop() }

        // No active banners -> no-op
        h.coordinator.handleExternalWindowActivationOrSpaceChange()
        XCTAssertEqual(h.overlay.bannerReassertCountForTesting, 0)

        let dm = NotificationClassifier.makeNotification(
            recId: 101,
            title: "이디자인",
            subtitle: nil,
            body: "배너 항상 위 테스트",
            deliveredDate: h.clock.now(),
            isTest: true,
            channelId: "1001",
            rule: settings.mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([dm]))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        panel.level = .normal

        h.coordinator.handleExternalWindowActivationOrSpaceChange()
        XCTAssertEqual(h.overlay.bannerReassertCountForTesting, 1)
        XCTAssertEqual(panel.level, BannerPanel.alwaysOnTopLevel)
    }

    func testHidingBannerStackCancelsPresentationAndRestoresOnlyLiveMessagesOnDelivery() async throws {
        let logger = RecordingLogger()
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            toastDuration: 6,
            playSoundOnHighPriority: true,
            enableOnDeviceSummary: true
        ), logger: logger)
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        h.summarizer.deferred = true
        defer { h.overlay.stop() }

        let read = bannerNote(101, "First room update", room: "1001")
        var first = bannerNote(102, "Prepare the review notes", room: "1002")
        first.priority = .mention
        let second = bannerNote(103, "Review starts after lunch", room: "1002")
        let third = bannerNote(104, "Bring the latest draft", room: "1002")
        let photo = bannerNote(105, "[사진]", room: "1002")
        let pendingGroup = [first, second, third, photo]
        h.coordinator.handleWatcherEvent(.notifications([read] + pendingGroup))
        let old = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == photo.id })
        let card = try XCTUnwrap(old.contentView as? BannerCardView)
        let staleDismiss = try XCTUnwrap(old.onDismissRequested)
        let staleActivate = try XCTUnwrap(old.onActivateRequested)
        let staleSummary = try XCTUnwrap(h.summarizer.replies.last)
        let hide = try XCTUnwrap(card.onHideBannerStack)
        let before = h.engine.snapshot
        let recentBefore = h.coordinator.recentNotificationMenuItems()
        let settingsBefore = h.settings.load()
        let soundsBefore = h.workspace.soundCount
        XCTAssertEqual(soundsBefore, 1)
        XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.allSatisfy(\.hasDismissTimerForTesting))

        card.onToggleExpansion?()
        XCTAssertTrue(old.isExpanded)
        XCTAssertNotNil(h.overlay.beginBannerNavigation())
        XCTAssertTrue(old.navigating)
        var iconUpdates = 0
        h.coordinator.onStatusIconNeedsUpdate = { iconUpdates += 1 }
        hide()

        XCTAssertGreaterThan(iconUpdates, 0)
        XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.engine.visibleCount, 2)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertFalse(old.isVisible)
        XCTAssertFalse(old.isExpanded)
        XCTAssertFalse(old.navigating)
        XCTAssertFalse(old.hasDismissTimerForTesting)
        XCTAssertNil(h.overlay.takeBannerFocusTarget(applicationActive: true))
        XCTAssertTrue(h.summarizer.cancelled.contains(old.summaryCardID))
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, before.dailyHandledCount)
        XCTAssertEqual(h.engine.snapshot.dismissedHistory, before.dismissedHistory)
        XCTAssertEqual(h.engine.snapshot.recentNotifications, before.recentNotifications)
        let hiddenRecent = h.coordinator.recentNotificationMenuItems()
        XCTAssertEqual(hiddenRecent.map(\.id), recentBefore.map(\.id))
        XCTAssertEqual(h.engine.recentHistory().map(\.isCurrentlyVisible), recentBefore.map(\.isCurrentlyVisible))
        XCTAssertTrue(hiddenRecent.filter(\.isCurrentlyVisible).isEmpty)
        XCTAssertEqual(h.settings.load(), settingsBefore)

        h.clock.current = photo.deliveredDate
        h.coordinator.handleReadSyncEvent(.channelRead(channelId: "1001", knownTitles: [], observedAt: h.clock.now()))
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, before.dailyHandledCount + 1)
        XCTAssertFalse(try XCTUnwrap(h.coordinator.recentNotificationMenuItems().first { $0.id == read.id }).isCurrentlyVisible)
        h.coordinator.handleWatcherEvent(.notifications([read, second]))
        XCTAssertEqual(h.overlay.activeBannerCount, 0)

        let caption = NotificationAttachment(title: "Review draft", text: nil, titleLink: nil, colorHex: nil)
        let captionUpdate = h.engine.applyAttachment(notificationId: photo.id, channelId: photo.channelId, attachment: caption)
        XCTAssertTrue(captionUpdate.applied)
        h.coordinator.applyEffects(captionUpdate.effects)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        let preview = try XCTUnwrap(Data(base64Encoded: BannerMediaTests.photo))
        let photoUpdate = h.engine.applyAttachment(
            notificationId: photo.id,
            channelId: photo.channelId,
            attachment: NotificationAttachment(title: caption.title, text: nil, titleLink: nil, colorHex: nil, previewData: preview)
        )
        XCTAssertTrue(photoUpdate.applied)
        h.coordinator.applyEffects(photoUpdate.effects)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)

        h.coordinator.selectDuration(10)
        h.coordinator.selectPosition(.bottomRight)
        h.coordinator.handleExternalWindowActivationOrSpaceChange()
        XCTAssertEqual(h.overlay.bannerReassertCountForTesting, 0)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)

        h.coordinator.selectFilterMode(.humanOnly)
        var bot = bannerNote(106, "Scheduled service report", room: "1003")
        bot.priority = .bot
        h.coordinator.handleWatcherEvent(.notifications([bot]))
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)
        XCTAssertFalse(h.engine.snapshot.recentNotifications.contains { $0.id == bot.id })

        h.coordinator.togglePause()
        let paused = bannerNote(107, "Arrived while paused", room: "1004")
        h.coordinator.handleWatcherEvent(.notifications([paused]))
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)
        h.coordinator.resumePause()
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)

        let presentationPrefix = "[toast] level=info event=presented"
        let presentedBefore = logger.messages.filter { $0.hasPrefix(presentationPrefix) }.count
        let enrichmentBefore = h.enricher.enrichCalls.map(\.0)
        h.clock.current = h.clock.current.addingTimeInterval(30)
        let arrival = bannerNote(108, "A new room update", room: "1005")
        h.coordinator.handleWatcherEvent(.notifications([arrival]))

        let restored = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first { $0.notification.id == photo.id })
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [photo.id, arrival.id])
        XCTAssertEqual(logger.messages.filter { $0.hasPrefix(presentationPrefix) }.count - presentedBefore, 2)
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertFalse(restored === old)
        XCTAssertEqual(restored.groupedNotifications.map(\.id), pendingGroup.map(\.id))
        XCTAssertEqual(restored.notification.attachment?.previewData, preview)
        XCTAssertFalse(restored.isExpanded)
        XCTAssertFalse(restored.navigating)
        XCTAssertTrue(restored.hasDismissTimerForTesting)
        XCTAssertEqual(h.workspace.soundCount, soundsBefore)
        XCTAssertEqual(h.enricher.enrichCalls.map(\.0), enrichmentBefore)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, before.dailyHandledCount + 1)
        XCTAssertEqual(h.engine.snapshot.dismissedHistory, before.dismissedHistory)
        let recent = h.coordinator.recentNotificationMenuItems()
        XCTAssertEqual(Set(recent.filter(\.isCurrentlyVisible).map(\.id)), Set(pendingGroup.map(\.id) + [arrival.id]))
        for item in [read] + pendingGroup + [arrival] {
            XCTAssertEqual(recent.filter { $0.id == item.id }.count, 1)
        }

        staleSummary(.success(CardSummaryResult(text: "Obsolete summary")))
        await drainSummaryCallbacks()
        XCTAssertNil(old.summaryResult)
        XCTAssertNil(restored.summaryResult)
        staleDismiss(old)
        staleActivate(old, false)
        hide()
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [photo.id, arrival.id])
        XCTAssertEqual(h.engine.visibleCount, 2)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, before.dailyHandledCount + 1)
        XCTAssertTrue(h.workspace.openedURLs.isEmpty)
        XCTAssertEqual(h.workspace.activateCount, 0)
    }

    func testMenuVoiceOverAndHeaderDragHideWithoutHandling() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }
        h.coordinator.handleWatcherEvent(.notifications([bannerNote(41, "문서", room: "41"), bannerNote(42, "검토", room: "42")]))
        let initial = h.engine.snapshot
        for input in ["menu", "voiceOver", "drag"] {
            let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
            let card = try XCTUnwrap(panel.contentView as? BannerCardView)
            let name = "새 알림까지 모두 가리기"
            let action = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == name })
            switch input {
            case "menu":
                let menu = panel.contextMenuForTesting()
                let index = try XCTUnwrap(menu.items.firstIndex { $0.title == name })
                XCTAssertEqual(menu.items[index + 1].title, "배너 닫기")
                menu.dispatchEnabledItem(at: index)
            case "voiceOver": XCTAssertTrue(action.handler?() == true)
            default:
                card.layoutSubtreeIfNeeded()
                let header = try XCTUnwrap(card.expansionHeader)
                let start = header.convert(NSPoint(x: 8, y: header.bounds.midY), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                    let point = NSPoint(x: start.x, y: start.y + (type == .leftMouseDown ? 0 : 24))
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                                               windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                    if type == .leftMouseDown { card.mouseDown(with: event) }
                    else if type == .leftMouseDragged { card.mouseDragged(with: event) }
                    else { card.mouseUp(with: event) }
                }
            }
            XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)
            XCTAssertEqual(h.overlay.activeBannerCount, 0)
            XCTAssertEqual(h.engine.snapshot.dailyHandledCount, initial.dailyHandledCount)
            XCTAssertEqual(h.engine.snapshot.recentNotifications, initial.recentNotifications)
            h.coordinator.setBannerStackHidden(false)
            XCTAssertFalse(action.handler?() ?? true)
            XCTAssertEqual(h.overlay.activeBannerCount, 2)
        }
    }

    func testManualBannerStackRestoreDoesNotReplayReadHistoryOrStartAnUnlimitedTimer() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 6))
        defer { h.overlay.stop() }

        let read = bannerNote(201, "Read while hidden", room: "2001")
        let unread = bannerNote(202, "Still unread", room: "2002")
        h.coordinator.setBannerStackHidden(true)
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        h.coordinator.handleWatcherEvent(.notifications([read, unread]))
        h.coordinator.setBannerStackHidden(true)
        h.coordinator.handleReadSyncEvent(.channelRead(channelId: "2001", knownTitles: [], observedAt: read.deliveredDate))
        h.coordinator.selectDuration(0)
        let historyBefore = h.engine.snapshot.recentNotifications

        h.coordinator.setBannerStackHidden(false)
        let restored = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [unread.id])
        XCTAssertFalse(restored.hasDismissTimerForTesting)
        XCTAssertEqual(h.engine.snapshot.recentNotifications, historyBefore)
        h.coordinator.setBannerStackHidden(false)
        XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === restored)

        h.coordinator.setBannerStackHidden(true)
        h.coordinator.handleReadSyncEvent(.allRead)
        h.coordinator.setBannerStackHidden(false)
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.engine.visibleCount, 0)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertEqual(h.engine.snapshot.recentNotifications, historyBefore)
    }

    func testBannerStackRestoresForSameRoomDeliveryAndPresentsOnlyFinalCappedGroups() throws {
        let logger = RecordingLogger()
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0), logger: logger)
        defer { h.overlay.stop() }

        let first = bannerNote(301, "Original update", room: "3001")
        h.coordinator.handleWatcherEvent(.notifications([first]))
        h.coordinator.setBannerStackHidden(true)
        let next = bannerNote(302, "Another update to the same room", room: "3001")
        h.coordinator.handleWatcherEvent(.notifications([next]))
        let grouped = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.overlay.activeBannerCount, 1)
        XCTAssertEqual(grouped.groupedNotifications.map(\.id), [first.id, next.id])

        h.coordinator.setBannerStackHidden(true)
        let prefix = "[toast] level=info event=presented"
        let presentedBefore = logger.messages.filter { $0.hasPrefix(prefix) }.count
        let batch = (303...307).map { bannerNote(Int64($0), "Update \($0)", room: "\($0)") }
        h.coordinator.handleWatcherEvent(.notifications(batch))
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), batch.suffix(4).map(\.id))
        XCTAssertEqual(logger.messages.filter { $0.hasPrefix(prefix) }.count - presentedBefore, 4)
        XCTAssertEqual(h.engine.visibleCount, 4)
    }

    func testReplayMakesSpaceHiddenBannerVisible() throws {
        let rect = DisplayRect(x: -5000, y: -5000, width: 640, height: 340)
        let display = DisplayDescriptor(displayId: 1, name: "Example", frame: rect, visibleFrame: rect, isPrimary: true)
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0), displaysProvider: { [display] })
        defer { h.overlay.stop() }
        let notes = (1...4).map { bannerNote(Int64($0), "Update \($0)", room: String($0)) }
        let reply = bannerNote(5, "Another message in the first room", room: "1")
        h.coordinator.handleWatcherEvent(.notifications(notes + [reply]))
        let originalPanels = h.overlay.activeBannerPanelsForTesting
        let target = try XCTUnwrap(originalPanels.first { $0.containsNotification(id: notes[0].id) })
        let history = h.engine.snapshot.recentNotifications
        XCTAssertTrue(target.isSpaceHidden)
        XCTAssertEqual(h.overlay.activeBannerCount, 4)

        h.coordinator.replayNotification(id: notes[0].id)

        XCTAssertTrue(target.isVisible)
        XCTAssertEqual(target.groupedNotifications.map(\.id), [notes[0].id, reply.id])
        XCTAssertEqual(Set(h.overlay.activeBannerPanelsForTesting.map(ObjectIdentifier.init)),
                       Set(originalPanels.map(ObjectIdentifier.init)))
        XCTAssertEqual(Set(h.overlay.activeBannerPanelsForTesting.flatMap(\.groupedNotifications).map(\.id)),
                       Set((notes + [reply]).map(\.id)))
        XCTAssertEqual(h.engine.snapshot.recentNotifications, history)
        XCTAssertEqual(h.engine.visibleCount, 4)
    }

    func testRecentBannerRowReplaysHiddenStackAndOpensVisibleConversation() throws {
        for messageCount in [1, 2] {
            let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
            defer { h.overlay.stop() }
            h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
            let callbacks = h.coordinator.buildQuickControlCallbacks()
            let panel = QuickControlPanel(callbacks: callbacks, motionInputProvider: { h.workspace.motionInput })
            defer { panel.dismiss() }
            func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: []) }
            panel.show(
                anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state(),
                visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
            )
            panel.simulateRecentDrawerToggleForTesting()
            XCTAssertFalse(panel.isRecentDrawerExpandedForTesting)
            panel.simulateRecentRowTapForTesting(index: 0)
            XCTAssertTrue(h.workspace.openedURLs.isEmpty)
            XCTAssertEqual(h.workspace.activateCount, 0)
            XCTAssertEqual(h.overlay.activeBannerCount, 0)

            let notes = (1...messageCount).map { bannerNote(Int64($0), "Message \($0)") }
            h.coordinator.handleWatcherEvent(.notifications(notes))
            XCTAssertEqual(h.overlay.activeBannerCount, 1)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), notes.map(\.id))

            h.coordinator.setBannerStackHidden(true)
            let hidden = state()
            XCTAssertEqual(hidden.recentItems.map(\.id), notes.reversed().map(\.id))
            XCTAssertEqual(hidden.recentItems.filter(\.isCurrentlyVisible).map(\.id), [])
            XCTAssertTrue(hidden.recentItems.filter(\.isReplayLatestCandidate).isEmpty)
            XCTAssertEqual(hidden.bannerReplayAllCount, 0)
            callbacks.onReplayAllDisappeared()
            XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)
            XCTAssertEqual(h.overlay.activeBannerCount, 0)

            panel.update(state: hidden)
            panel.simulateRecentDrawerToggleForTesting()
            XCTAssertTrue(panel.isRecentDrawerExpandedForTesting)
            // In a group, tap the older delivery rather than its panel's anchor.
            panel.simulateRecentRowTapForTesting(index: messageCount - 1)
            XCTAssertTrue(h.workspace.openedURLs.isEmpty)
            XCTAssertEqual(h.workspace.activateCount, 0)
            XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
            XCTAssertEqual(h.overlay.activeBannerCount, 1)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.id), notes.map(\.id))

            let visible = state()
            XCTAssertTrue(visible.recentItems.allSatisfy(\.isCurrentlyVisible))
            panel.update(state: visible)
            panel.simulateRecentRowTapForTesting(index: messageCount - 1)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"])
        }
    }

    func testBannerDrawerShowsHowManyAlertsCanActuallyBeReplayed() throws {
        func buttons(in view: NSView) -> [PillActionButton] {
            (view as? PillActionButton).map { [$0] } ?? view.subviews.flatMap(buttons(in:))
        }
        for (rooms, expectedIDs, expectedGroupCount) in [
            ([1, 2, 3, 0, 1], Array(1...5), 4),
            ([1, 2, 3, 4, 0], Array(2...5), 4),
            (Array(repeating: 1, count: 21), Array(2...21), 1),
            ([1, 1, 5, 2, 2, 3, 4, 1], [1, 2, 4, 5, 6, 7, 8], 4)
        ] {
            let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
            defer { h.overlay.stop() }
            let notes = rooms.enumerated().map { index, room in
                bannerNote(Int64(index + 1), "Update \(index + 1)", room: String(room))
            }
            for note in notes {
                h.coordinator.handleWatcherEvent(.notifications([note]))
                h.overlay.apply(h.engine.dismissBanner(notificationId: note.id) + [.dismissBanner(note.id)])
            }
            let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
            panel.show(
                anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
                state: h.coordinator.buildQuickControlState(displays: [])
            )
            defer { panel.dismiss() }
            panel.simulateRecentDrawerToggleForTesting()

            let recall = try XCTUnwrap(buttons(in: XCTUnwrap(panel.contentView)).first {
                $0.title.contains("사라진 최근 알림") && $0.title.contains("다시 보기")
            })
            XCTAssertTrue(recall.title.contains("(\(expectedIDs.count)건)"), recall.title)
            XCTAssertTrue(recall.accessibilityPerformPress())
            XCTAssertEqual(h.overlay.activeBannerCount, expectedGroupCount)
            XCTAssertEqual(h.overlay.presentedBannerDeliveries.map(\.recId).sorted(), expectedIDs.map(Int64.init))
        }
    }

    func testOnlyAnAcceptedReplayRevealsHiddenBanners() {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }

        let kept = bannerNote(351, "Keep this unread", room: "3501")
        let buffered = bannerNote(352, "Show this from paused arrivals", room: "3502")
        h.coordinator.handleWatcherEvent(.notifications([kept]))
        h.coordinator.setBannerStackHidden(true)
        h.coordinator.replayAllDisappeared()
        h.coordinator.sendTestToast()
        XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        // A test toast is admitted to engine storage, but must not reveal the stack on its own.
        h.coordinator.handleReadSyncEvent(.allRead)
        h.coordinator.togglePause()
        h.coordinator.handleWatcherEvent(.notifications([buffered]))
        h.coordinator.resumePause()
        XCTAssertTrue(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)

        h.coordinator.showPausedArrivals()
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 0)
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.filter { !$0.notification.isTest }.map(\.notification.id), [buffered.id])
        XCTAssertEqual(h.coordinator.recentNotificationMenuItems().filter { $0.id == buffered.id }.count, 1)
    }

    func testClearScreenLockAndDisplayModeResetHiddenBannerStack() {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }

        let cleared = bannerNote(401, "Clear while hidden", room: "4001")
        h.coordinator.handleWatcherEvent(.notifications([cleared]))
        h.coordinator.setBannerStackHidden(true)
        let handled = h.engine.snapshot.dailyHandledCount
        h.coordinator.dismissVisible()
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.engine.visibleCount, 0)
        XCTAssertEqual(h.engine.snapshot.dailyHandledCount, handled + 1)
        h.coordinator.setBannerStackHidden(false)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)

        let locked = bannerNote(402, "Lock while hidden", room: "4002")
        h.coordinator.handleWatcherEvent(.notifications([locked]))
        h.coordinator.setBannerStackHidden(true)
        h.coordinator.handleScreenLocked()
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        h.coordinator.handleScreenUnlocked()
        h.coordinator.setBannerStackHidden(false)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)

        let migrated = bannerNote(403, "Move to the board while hidden", room: "4003")
        h.coordinator.handleWatcherEvent(.notifications([migrated]))
        h.coordinator.setBannerStackHidden(true)
        h.coordinator.selectDisplayMode(.dedicatedBoard)
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [migrated.id])
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        h.coordinator.setBannerStackHidden(true)
        XCTAssertFalse(h.engine.snapshot.isBannerStackHidden)
        XCTAssertFalse(h.engine.snapshot.isBoardHidden)
    }

    func testLiveBoardUpdatesVisibleReceiptTimesAfterTimeZoneChange() throws {
        let originalZone = NSTimeZone.default
        defer { NSTimeZone.default = originalZone }
        NSTimeZone.default = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar.autoupdatingCurrent
        let now = Date(timeIntervalSince1970: 1_577_837_160) // 00:06 UTC
        let h = makeHarness(now: now, bannerCalendar: calendar)
        defer { h.overlay.stop() }

        let first = DoorayNotification(
            recId: 921, title: "질문방", subtitle: nil, body: "첫 번째 질문",
            deliveredDate: now.addingTimeInterval(-60), isTest: false, channelId: "2201"
        )
        let second = DoorayNotification(
            recId: 922, title: "질문방", subtitle: nil, body: "두 번째 질문",
            deliveredDate: now, isTest: false, channelId: "2201"
        )
        h.coordinator.handleWatcherEvent(.notifications([first, second]))
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)

        func visibleText(in view: NSView) -> [String] {
            guard !view.isHidden else { return [] }
            if let field = view as? NSTextField { return [field.stringValue] }
            return view.subviews.flatMap { visibleText(in: $0) }
        }

        func receiptTimes() throws -> [String] {
            let card = try XCTUnwrap(panel.cardViewsForTesting.first)
            return visibleText(in: card).compactMap { text in
                guard text.contains(first.body) || text.contains(second.body) else { return nil }
                return String(text.prefix(5))
            }.sorted()
        }

        XCTAssertTrue(visibleText(in: panel.headerViewForTesting).contains("00:06"))
        XCTAssertEqual(try receiptTimes(), ["00:05", "00:06"])
        NSTimeZone.default = try XCTUnwrap(TimeZone(identifier: "Asia/Seoul"))
        XCTAssertEqual(BoardFormatters.formatTime(first.deliveredDate, calendar: calendar), "09:05")
        h.coordinator.handleTimeZoneChanged()
        XCTAssertTrue(visibleText(in: panel.headerViewForTesting).contains("09:06"))
        XCTAssertEqual(try receiptTimes(), ["09:05", "09:06"])
    }

    func testExpandedBannerUpdatesVisibleReceiptTimesAfterTimeZoneChange() throws {
        let originalZone = NSTimeZone.default
        defer { NSTimeZone.default = originalZone }
        NSTimeZone.default = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let calendar = Calendar.autoupdatingCurrent
        let now = Date(timeIntervalSince1970: 1_577_837_160) // 00:06 UTC
        let h = makeHarness(
            now: now,
            initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: false),
            bannerCalendar: calendar
        )
        defer { h.overlay.stop() }
        let first = DoorayNotification(
            recId: 921, title: "질문방", subtitle: nil, body: "첫 번째 질문",
            deliveredDate: now.addingTimeInterval(-60), isTest: false, channelId: "2201"
        )
        let second = DoorayNotification(
            recId: 922, title: "질문방", subtitle: nil, body: "두 번째 질문",
            deliveredDate: now, isTest: false, channelId: "2201"
        )
        h.coordinator.handleWatcherEvent(.notifications([first, second]))
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        card.onToggleExpansion?()

        func visibleTimes() throws -> [String] {
            let list = try XCTUnwrap(card.messageList?.documentView)
            return list.subviews.flatMap(\.subviews).compactMap {
                guard let field = $0 as? NSTextField, !field.isHidden else { return nil }
                let text = field.stringValue
                return text.count == 5 && text.contains(":") ? text : nil
            }.sorted()
        }

        let list = try XCTUnwrap(card.messageList)
        let document = try XCTUnwrap(list.documentView)
        let rows = document.subviews
        let offset = list.contentView.bounds.origin
        XCTAssertEqual(try visibleTimes(), ["00:05", "00:06"])
        NSTimeZone.default = try XCTUnwrap(TimeZone(secondsFromGMT: 9 * 3600))
        XCTAssertEqual(BoardFormatters.formatTime(first.deliveredDate, calendar: calendar), "09:05")
        h.coordinator.handleTimeZoneChanged()
        XCTAssertEqual(try visibleTimes(), ["09:05", "09:06"])
        XCTAssertEqual(document.subviews, rows)
        XCTAssertEqual(list.contentView.bounds.origin, offset)
        XCTAssertEqual(rows.compactMap { $0.accessibilityLabel() }, ["09:05, 첫 번째 질문", "09:06, 두 번째 질문"])

        card.onToggleExpansion?()
        card.onToggleExpansion?()
        XCTAssertEqual(try visibleTimes(), ["09:05", "09:06"])
    }

    func testInheritedVIPActionsToggleOnlyTheExplicitThreadRule() throws {
        for mode in [DisplayMode.banner, .dedicatedBoard] {
            let parent = "배포 대화방"
            let thread = ThreadIdentity(channelId: "thread-201", parentRoom: parent, topic: "운영")
            let title = "\(parent) | \(thread.topic)"
            let settings = SettingsSnapshot(
                displayMode: mode,
                targetDisplayName: "Offscreen Display",
                targetDisplayId: 1,
                toastDuration: 0,
                vipChannelTitles: [parent]
            )
            let h = makeHarness(initialSettings: settings)
            defer { h.overlay.stop() }

            let reply = NotificationClassifier.makeNotification(
                recId: 201, title: title, subtitle: nil, body: "배포를 확인했습니다",
                deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
                rule: settings.mentionRule, thread: thread
            )
            h.coordinator.handleWatcherEvent(.notifications([reply]))

            func actions() throws -> (NSMenu, [String]) {
                if mode == .banner {
                    let banner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
                    return (banner.contextMenuForTesting(), banner.accessibilityActionsForTesting)
                }
                let card = try XCTUnwrap(h.overlay.boardPanelForTesting?.cardViewsForTesting.first)
                return (card.contextMenuForTesting(), (card.accessibilityCustomActions() ?? []).map(\.name))
            }

            func performVIPAction(_ name: String) throws {
                let (menu, accessibilityActions) = try actions()
                XCTAssertTrue(accessibilityActions.contains(name), "\(mode): missing VoiceOver action \(name)")
                let index = try XCTUnwrap(menu.items.firstIndex { $0.title == name && $0.action != nil }, "\(mode)")
                menu.dispatchEnabledItem(at: index)
            }

            try performVIPAction("글타래 VIP 별도 지정 (부모방 VIP 적용 중)")
            XCTAssertEqual(h.settings.load().vipChannelTitles, [parent, title])
            try performVIPAction("글타래 VIP 해제 (부모방 VIP 유지)")
            XCTAssertEqual(h.settings.load().vipChannelTitles, [parent])
            XCTAssertTrue(h.settings.load().isVIPChannel(title: title, thread: thread))

            h.coordinator.toggleVIPRoom(title: parent)
            XCTAssertFalse(h.settings.load().isVIPChannel(title: title, thread: thread))
        }
    }

    func testBannerContextMenuMuteTempMuteAndVIPWireThroughCoordinator() throws {
        let settings = SettingsSnapshot(
            displayMode: .banner,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1
        )
        let h = makeHarness(initialSettings: settings)
        defer { h.overlay.stop() }

        let notif1 = NotificationClassifier.makeNotification(
            recId: 201,
            title: "시끄러운방",
            subtitle: nil,
            body: "메시지 1",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "2201",
            rule: settings.mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([notif1]))
        let banner1 = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let menu1 = banner1.contextMenuForTesting()
        let vipIdx = try XCTUnwrap(menu1.items.firstIndex(where: { $0.title == "VIP 지정" }))
        menu1.dispatchEnabledItem(at: vipIdx)
        XCTAssertTrue(h.settings.load().isVIPChannel(title: "시끄러운방"))
        let updatedMenu1 = banner1.contextMenuForTesting()
        XCTAssertTrue(updatedMenu1.items.contains(where: { $0.title == "VIP 해제" }))

        let tempMenu = try XCTUnwrap(updatedMenu1.items.first(where: { $0.title == "이 대화방 일시 알림 끄기" })?.submenu)
        let tempIdx = try XCTUnwrap(tempMenu.items.firstIndex(where: { $0.title == "1시간 동안 알림 끄기" }))
        tempMenu.dispatchEnabledItem(at: tempIdx)
        XCTAssertFalse(h.settings.load().activeTemporaryMutes(at: h.clock.now()).isEmpty)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)

        let notif2 = NotificationClassifier.makeNotification(
            recId: 202,
            title: "영구숨김방",
            subtitle: nil,
            body: "메시지 2",
            deliveredDate: h.clock.now().addingTimeInterval(2),
            isTest: false,
            channelId: "2202",
            rule: settings.mentionRule
        )
        h.coordinator.handleWatcherEvent(.notifications([notif2]))
        let banner2 = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        let menu2 = banner2.contextMenuForTesting()
        let muteIdx = try XCTUnwrap(menu2.items.firstIndex(where: { $0.title == "이 대화방 숨기기" }))
        menu2.dispatchEnabledItem(at: muteIdx)
        XCTAssertTrue(h.settings.load().hiddenChannelTitles.contains("영구숨김방"))
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
    }

    func testBoardPlacementAlwaysOnTopResetAndFontScaleSyncSurfacesAndUnhideBoard() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        var surfaceUpdates = 0
        h.coordinator.onStatusIconNeedsUpdate = { surfaceUpdates += 1 }
        h.coordinator.applyEffects([.renderBoard(h.engine.snapshot)])

        // 1. Font scale, placement, always-on-top, and frame reset all notify control surfaces to stay in sync.
        h.coordinator.selectFontScalePercent(115)
        XCTAssertEqual(h.settings.load().fontScalePercent, 115)
        XCTAssertEqual(surfaceUpdates, 1)

        // 2. Selecting board placement while board is hidden unhides it automatically.
        h.coordinator.toggleHideBoard()
        XCTAssertTrue(h.settings.load().isBoardHidden)
        XCTAssertNil(h.overlay.boardPanelForTesting)

        let beforePlacementUpdates = surfaceUpdates
        h.coordinator.selectBoardPlacement(.window)
        XCTAssertEqual(h.settings.load().boardPlacement, .window)
        XCTAssertFalse(h.settings.load().isBoardHidden)
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        XCTAssertEqual(panel.placement, .window)
        XCTAssertGreaterThan(surfaceUpdates, beforePlacementUpdates)

        let beforeOnTopUpdates = surfaceUpdates
        h.coordinator.toggleBoardWindowAlwaysOnTop()
        XCTAssertTrue(h.settings.load().boardWindowAlwaysOnTop)
        XCTAssertTrue(panel.isAlwaysOnTop)
        XCTAssertGreaterThan(surfaceUpdates, beforeOnTopUpdates)

        // 3. Resetting window frame while hidden in window mode also unhides the board and notifies surfaces.
        h.coordinator.toggleHideBoard()
        XCTAssertTrue(h.settings.load().isBoardHidden)
        let beforeResetUpdates = surfaceUpdates
        h.coordinator.resetBoardWindowFrame()
        XCTAssertFalse(h.settings.load().isBoardHidden)
        XCTAssertNotNil(h.overlay.boardPanelForTesting)
        XCTAssertGreaterThan(surfaceUpdates, beforeResetUpdates)

        // 4. Display menu inside DedicatedBoardPanel routes always-on-top & placement back to coordinator.
        let activePanel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let menuInWindow = activePanel.displayMenuForTesting()
        let onTopMenuIdx = try XCTUnwrap(menuInWindow.items.firstIndex(where: { $0.title == "창 모드에서 항상 위에 표시" }))
        menuInWindow.dispatchEnabledItem(at: onTopMenuIdx)
        XCTAssertFalse(h.settings.load().boardWindowAlwaysOnTop)

        let fullMenuIdx = try XCTUnwrap(menuInWindow.items.firstIndex(where: { $0.title == "전체 화면" }))
        menuInWindow.dispatchEnabledItem(at: fullMenuIdx)
        XCTAssertEqual(h.settings.load().boardPlacement, .fullScreen)
        XCTAssertEqual(activePanel.placement, .fullScreen)

        // 5. In banner mode, pre-configuring boardPlacement does NOT show a board panel.
        h.coordinator.selectDisplayMode(.banner)
        XCTAssertNil(h.overlay.boardPanelForTesting)
        h.coordinator.selectBoardPlacement(.window)
        XCTAssertEqual(h.settings.load().boardPlacement, .window)
        XCTAssertNil(h.overlay.boardPanelForTesting)
    }

    func testUnmuteAllRoomsAndEmptyTemporaryUndoRescheduleMaintenanceTimer() {
        let h = makeHarness(
            initialSettings: SettingsSnapshot(
                displayMode: .banner,
                mutedUntilByTitle: ["임시뮤트방": Date(timeIntervalSince1970: 1_796_176_800)]
            )
        )
        defer { h.overlay.stop() }
        h.coordinator.wire()

        var maintenanceUpdates = 0
        h.coordinator.onMaintenanceScheduleNeedsUpdate = { maintenanceUpdates += 1 }

        h.coordinator.unmuteAllRooms()
        XCTAssertTrue(h.settings.load().mutedUntilByTitle.isEmpty)
        XCTAssertEqual(maintenanceUpdates, 1)

        // Empty undo buffer with temporarily: true still reschedules maintenance wake.
        h.overlay.onChannelUnmuteTemporary?(.title("없는방"))
        XCTAssertEqual(maintenanceUpdates, 2)
    }

    func testPausedAttachmentPromotionNotifiesStatusIconNeedsUpdate() throws {
        let h = makeHarness(
            initialSettings: SettingsSnapshot(
                displayMode: .banner,
                filterMode: .dmAndMentionOnly,
                mentionKeywords: ["@김개발"],
                isPaused: false
            )
        )
        defer { h.overlay.stop() }
        h.enricher.deferEnrichment = true
        h.coordinator.wire()

        let botNote = NotificationClassifier.makeNotification(
            recId: 88,
            title: "배포방",
            subtitle: nil,
            body: "Jenkins: [배포] 알림",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "101",
            rule: MentionRule(keywords: ["@김개발"])
        )
        h.coordinator.handleWatcherEvent(.notifications([botNote]))
        XCTAssertEqual(h.enricher.enrichCalls.count, 1)

        h.settings.update { $0.isPaused = true }
        var statusUpdates = 0
        h.coordinator.onStatusIconNeedsUpdate = { statusUpdates += 1 }

        try h.enricher.complete(
            botNote.id,
            with: NotificationAttachment(title: "확인", text: "@김개발 확인 요청", titleLink: nil, colorHex: nil)
        )
        let exp = expectation(description: "main async attachment promotion applied")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 30)

        XCTAssertEqual(h.engine.snapshot.pausedArrivalCount, 1)
        XCTAssertGreaterThanOrEqual(statusUpdates, 1)
    }
}
