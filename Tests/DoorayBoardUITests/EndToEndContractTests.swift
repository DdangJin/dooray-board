import AppKit
@testable import DoorayBoard
import DoorayBoardAdapters
import DoorayBoardCore
import DoorayBoardUI
import XCTest

@MainActor
final class EndToEndContractTests: XCTestCase {
    @MainActor
    private final class DisplayList {
        var connected: [DisplayDescriptor]
        var reads = 0

        init(_ connected: [DisplayDescriptor]) { self.connected = connected }
        func read() -> [DisplayDescriptor] {
            reads += 1
            return connected
        }
    }

    private func monitor(_ id: UInt32, _ uuid: String?, _ x: Double, _ y: Double,
                         _ width: Double, _ height: Double) -> DisplayDescriptor {
        let frame = DisplayRect(x: x - 8000, y: y - 8000, width: width, height: height)
        return DisplayDescriptor(displayId: id, name: "Display \(id)", frame: frame, visibleFrame: frame,
                                 isPrimary: x == 0 && y == 0, uuid: uuid)
    }

    func testFullScreenProfileSwitchLeavesOnlyCurrentBoardInteractive() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.ProfileInput.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        let a = monitor(1, "A", 679, -1169, 1800, 1169)
        let b = monitor(5, "B", 0, 0, 1920, 1080)
        let c = monitor(4, "C", 2479, -540, 960, 540)
        let d = monitor(130, "D", -1200, -240, 1200, 1920)
        let displays = DisplayList([a, b])
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(), displaysProvider: { displays.read() },
            workspace: FakeWorkspace(), loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        let session = delegate.sessionCoordinator
        let overlay = delegate.overlayCoordinator
        session.wire()
        defer { overlay.stop() }
        var sounds = 0
        overlay.onPlayHighPrioritySound = { sounds += 1 }
        session.handleDisplayConfigurationChange()
        settings.update { $0.toastDuration = 0; $0.playSoundOnHighPriority = true }
        let alert = DoorayNotification(title: "Test", subtitle: nil, body: "Alert", priority: .mention,
                                       deliveredDate: delegate.clock.now(), isTest: false, channelId: "123", channelSeq: 1)
        session.applyEffects(delegate.engine.showBatch([alert], bypassFilter: false))
        let original = try XCTUnwrap(overlay.boardPanelForTesting)
        displays.connected = [a]
        session.handleDisplayConfigurationChange()
        XCTAssertFalse(original.isVisible)
        XCTAssertTrue(original.ignoresMouseEvents)
        var owned = [original]
        func interactive() -> [NSWindow] {
            NSApp.windows.filter { window in
                owned.contains { $0 === window } && window.isVisible && !window.ignoresMouseEvents
            }
        }
        for _ in 0..<3 {
            var first: DedicatedBoardPanel?
            var number: Int?
            for list in [[a, b], [b, c, a], [b, a, c, d]] {
                displays.connected = list
                session.handleDisplayConfigurationChange()
                let panel = try XCTUnwrap(overlay.boardPanelForTesting)
                owned.append(panel)
                if first == nil { first = panel; number = panel.windowNumber }
                XCTAssertTrue(panel === first)
                XCTAssertEqual(panel.windowNumber, number)
                XCTAssertEqual(DisplayRect(nsRect: panel.frame), list[1].frame)
                XCTAssertEqual(interactive(), [panel])
                XCTAssertEqual(settings.load().targetDisplayUUID, list[1].uuid)
                XCTAssertEqual(settings.load().boardPlacement, .fullScreen)
                XCTAssertFalse(settings.load().isBoardHidden)
                XCTAssertEqual(delegate.engine.snapshot.cards.flatMap(\.messages).map(\.id), [alert.id])
            }
            displays.connected = [a]
            session.handleDisplayConfigurationChange()
            XCTAssertEqual(settings.load().displayMode, .banner)
            XCTAssertNil(overlay.boardPanelForTesting)
            XCTAssertTrue(interactive().isEmpty)
            XCTAssertTrue(owned.allSatisfy { !$0.isVisible && $0.ignoresMouseEvents })
        }
        XCTAssertEqual(sounds, 1)
    }

    func testDisplayObservationUsesLatestProfileAfterReentry() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.ProfileReentry.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        let a = monitor(1, "A", 679, -1169, 1800, 1169)
        let b = monitor(5, "B", 0, 0, 1920, 1080)
        let c = monitor(4, "C", 2479, -540, 960, 540)
        let d = monitor(130, "D", -1200, -240, 1200, 1920)
        let displays = DisplayList([a, b])
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(), displaysProvider: { displays.read() },
            workspace: FakeWorkspace(), loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        let session = delegate.sessionCoordinator
        let overlay = delegate.overlayCoordinator
        session.wire()
        defer { overlay.stop() }
        session.initializeScreenPresentation(isScreenLocked: false)
        let panel = try XCTUnwrap(overlay.boardPanelForTesting)
        displays.connected = [b, c, a]
        displays.reads = 0
        session.onStatusIconNeedsUpdate = {
            session.onStatusIconNeedsUpdate = nil
            displays.connected = [b, a, c, d]
            session.handleDisplayConfigurationChange()
            XCTAssertTrue(panel.ignoresMouseEvents)
        }
        session.handleDisplayConfigurationChange()
        XCTAssertEqual(displays.reads, 2)
        XCTAssertTrue(overlay.boardPanelForTesting === panel)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), a.frame)
        XCTAssertFalse(panel.ignoresMouseEvents)
        let moved = monitor(1, "A", 0, 0, 1440, 900)
        let assigned = monitor(21, "A", 0, 0, 1440, 900)
        for target in [moved, assigned] {
            displays.connected = [target, d, c, b]
            session.handleDisplayConfigurationChange()
            XCTAssertEqual(settings.load().targetDisplayId, target.displayId)
            XCTAssertEqual(DisplayRect(nsRect: panel.frame), target.frame)
            XCTAssertFalse(panel.ignoresMouseEvents)
        }
        session.handleScreenUnlocked()
        XCTAssertFalse(panel.ignoresMouseEvents)
        let replacement = monitor(21, "E", 0, 0, 1440, 900)
        let incomplete = monitor(9, nil, -1200, 0, 1200, 900)
        for list in [[replacement, incomplete, c, b], [], [incomplete, b]] {
            displays.connected = list
            session.handleDisplayConfigurationChange()
            XCTAssertNil(overlay.boardPanelForTesting)
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertEqual(settings.load().targetDisplayUUID, "A")
        }
        displays.connected = [replacement, d, c, b]
        session.handleDisplayConfigurationChange()
        XCTAssertEqual(settings.load().targetDisplayUUID, "D")
        displays.connected = [assigned, d, c, b]
        session.handleDisplayConfigurationChange()
        XCTAssertEqual(settings.load().targetDisplayUUID, "A")
        let restored = try XCTUnwrap(overlay.boardPanelForTesting)
        XCTAssertEqual(DisplayRect(nsRect: restored.frame), assigned.frame)
        XCTAssertFalse(restored.ignoresMouseEvents)
    }

    func testSingleDisplayStartsInBannerMode() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.DisplayStartupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(
            displayId: 1, name: "Offscreen Display", frame: frame, visibleFrame: frame, isPrimary: true, uuid: "A"
        )
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(), displaysProvider: { [display] },
            workspace: FakeWorkspace(), loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        defer { delegate.overlayCoordinator.stop() }
        delegate.sessionCoordinator.initializeScreenPresentation(isScreenLocked: false)
        XCTAssertEqual(settings.load().displayMode, .banner)
        XCTAssertEqual(delegate.engine.snapshot.displayMode, .banner)
        XCTAssertNil(delegate.overlayCoordinator.boardPanelForTesting)
    }

    func testDisplayProfilesRestoreDistinctPlacementsOnTheSameMonitorAndCancelAnOldDrag() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.DisplayPlacementTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        func display(_ id: UInt32, _ uuid: String, x: Double) -> DisplayDescriptor {
            let frame = DisplayRect(x: x, y: -5000, width: 1280, height: 800)
            return DisplayDescriptor(displayId: id, name: "Display \(uuid)", frame: frame,
                                     visibleFrame: frame, isPrimary: uuid == "A", uuid: uuid)
        }
        let a = display(1, "A", x: -5000)
        let b = display(2, "B", x: -3720)
        let c = display(3, "C", x: -2440)
        let displays = DisplayList([a, b])
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(),
            displaysProvider: { displays.read() },
            workspace: FakeWorkspace(), loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        let session = delegate.sessionCoordinator
        let overlay = delegate.overlayCoordinator
        session.wire()
        defer { overlay.stop() }
        session.handleDisplayConfigurationChange()
        XCTAssertEqual(displays.reads, 1)
        session.selectBoardPlacement(.window)
        let first = try XCTUnwrap(overlay.boardPanelForTesting)
        let oldResize = try XCTUnwrap(first.accessibilityCustomActions()?.first { $0.name == "창 크게" })
        first.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 55, y: 25))
        first.simulateWindowInteractionForTesting(resizeEdges: [.right], mouseFrom: .zero, to: NSPoint(x: 50, y: 0))
        let firstFrame = DisplayRect(nsRect: first.frame)
        XCTAssertEqual(settings.load().boardWindowFrame, firstFrame)
        first.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: 1200, y: 0), finish: false)
        XCTAssertTrue(first.isWindowInteractionActive)

        displays.connected = [a, b, c]
        session.handleDisplayConfigurationChange()
        XCTAssertFalse(first.isVisible)
        XCTAssertFalse(first.isWindowInteractionActive)
        XCTAssertEqual(DisplayRect(nsRect: first.frame), firstFrame)
        first.finishWindowInteractionForTesting()
        XCTAssertEqual(settings.load().targetDisplayUUID, "B")
        XCTAssertNil(settings.load().boardWindowFrame)
        session.selectBoardPlacement(.window)
        let second = try XCTUnwrap(overlay.boardPanelForTesting)
        second.simulateWindowInteractionForTesting(mouseFrom: .zero, to: NSPoint(x: -60, y: -40))
        let secondFrame = DisplayRect(nsRect: second.frame)
        XCTAssertNotEqual(secondFrame, firstFrame)
        XCTAssertEqual(settings.load().boardWindowFrame, secondFrame)
        _ = oldResize.handler?()
        XCTAssertEqual(DisplayRect(nsRect: second.frame), secondFrame)
        XCTAssertEqual(settings.load().boardWindowFrame, secondFrame)

        for (connected, expectedFrame) in [([display(9, "B", x: -3720), a], firstFrame), ([c, b, a], secondFrame)] {
            displays.connected = connected
            displays.reads = 0
            session.handleDisplayConfigurationChange()
            XCTAssertEqual(displays.reads, 1)
            let panel = try XCTUnwrap(overlay.boardPanelForTesting)
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            XCTAssertFalse(panel.isKeyWindow)
            XCTAssertFalse(panel.isMainWindow)
            XCTAssertEqual(DisplayRect(nsRect: panel.frame), expectedFrame)
            XCTAssertEqual(settings.load().boardWindowFrame, expectedFrame)
            let controls = delegate.buildQuickControlState()
            XCTAssertEqual(controls.resolvedDisplay, connected.first { $0.uuid == "B" })
            XCTAssertEqual(controls.settings.boardWindowFrame, expectedFrame)
        }
        let panel = try XCTUnwrap(overlay.boardPanelForTesting)
        displays.connected.reverse()
        session.handleDisplayConfigurationChange()
        XCTAssertTrue(overlay.boardPanelForTesting === panel)
    }

    func testDisplayProfileDoesNotPersistOrKeepTemporaryRecenteringWhenAListIsIncomplete() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.DisplayFitTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        func display(_ id: UInt32, _ uuid: String?, x: Double) -> DisplayDescriptor {
            let frame = DisplayRect(x: x, y: -5000, width: 1280, height: 800)
            return DisplayDescriptor(displayId: id, name: id == 1 ? "Built-in" : "External",
                                     frame: frame, visibleFrame: frame, isPrimary: id == 1, uuid: uuid)
        }
        let a = display(1, "A", x: -5000)
        let b = display(2, "B", x: -3720)
        let displays = DisplayList([a, b])
        let frame = DisplayRect(x: -3620, y: -4900, width: 900, height: 560)
        _ = settings.activateDisplayProfile(for: displays.connected)
        settings.update {
            $0.boardPlacement = .window
            $0.boardWindowFrame = frame
        }
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(), displaysProvider: { displays.read() },
            workspace: FakeWorkspace(), loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        let overlay = delegate.overlayCoordinator
        let session = delegate.sessionCoordinator
        session.wire()
        defer { overlay.stop() }

        let shifted = display(2, "B", x: -2440)
        displays.connected = [display(1, nil, x: -3720), shifted]
        session.applyEffects([.renderBoard(delegate.engine.snapshot)])
        let panel = try XCTUnwrap(overlay.boardPanelForTesting)
        XCTAssertTrue(NSRect(displayRect: shifted.visibleFrame).contains(panel.frame))
        XCTAssertEqual(settings.load().boardWindowFrame, frame)
        session.handleDisplayConfigurationChange()

        displays.connected = [a, display(9, "B", x: -3720)]
        session.handleDisplayConfigurationChange()
        XCTAssertTrue(overlay.boardPanelForTesting === panel)
        XCTAssertEqual(DisplayRect(nsRect: panel.frame), frame)
        XCTAssertEqual(settings.load().targetDisplayId, 9)
        XCTAssertEqual(settings.load().boardWindowFrame, frame)
    }

    func testDisplayProfileTransitionsWhileLockedAndSleepingDoNotReplayAlerts() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.DisplayResumeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let a = DisplayDescriptor(displayId: 1, name: "A", frame: frame, visibleFrame: frame, isPrimary: true, uuid: "A")
        let external = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let b = DisplayDescriptor(displayId: 2, name: "B", frame: external, visibleFrame: external, isPrimary: false, uuid: "B")
        let displays = DisplayList([a, b])
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(), displaysProvider: { displays.read() },
            workspace: FakeWorkspace(), loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        let session = delegate.sessionCoordinator
        let overlay = delegate.overlayCoordinator
        let engine = delegate.engine
        var sounds = 0
        overlay.onPlayHighPrioritySound = { sounds += 1 }
        session.wire()
        defer { overlay.stop() }
        session.initializeScreenPresentation(isScreenLocked: true)
        XCTAssertEqual(settings.load().targetDisplayUUID, "B")
        XCTAssertNil(overlay.boardPanelForTesting)
        displays.connected = [a]
        session.handleScreenUnlocked()
        XCTAssertEqual(engine.snapshot.displayMode, .banner)
        XCTAssertNil(overlay.boardPanelForTesting)

        settings.update {
            $0.toastDuration = 0
            $0.playSoundOnHighPriority = true
        }
        let message = DoorayNotification(
            title: "Example", subtitle: nil, body: "Priority alert", priority: .mention,
            deliveredDate: delegate.clock.now(), isTest: false, channelId: "123", channelSeq: 1
        )
        session.applyEffects(engine.showBatch([message], bypassFilter: false))
        XCTAssertEqual(overlay.activeBannerPanelsForTesting.map(\.notification.id), [message.id])
        XCTAssertEqual(sounds, 1)

        session.handleDisplaySleeping()
        displays.connected = [a, b]
        session.handleDisplayConfigurationChange()
        XCTAssertEqual(settings.load().displayMode, .banner, "Sleep defers display changes")
        XCTAssertNil(overlay.boardPanelForTesting)

        session.handleDisplayOrSystemWake()
        let board = try XCTUnwrap(overlay.boardPanelForTesting)
        XCTAssertEqual(engine.snapshot.displayMode, .dedicatedBoard)
        XCTAssertEqual(engine.snapshot.cards.flatMap(\.messages).map(\.id), [message.id])
        XCTAssertEqual(engine.snapshot.recentNotifications.map(\.id), [message.id])
        XCTAssertEqual(overlay.activeBannerCount, 0)
        session.handleDisplayOrSystemWake()
        XCTAssertTrue(overlay.boardPanelForTesting === board)
        XCTAssertEqual(sounds, 1)

        let card = try XCTUnwrap(engine.snapshot.cards.first)
        session.applyEffects(engine.togglePin(cardId: card.id))
        session.toggleHideBoard()
        session.handleScreenLocked()
        displays.connected = [a]
        session.handleScreenUnlocked()
        XCTAssertEqual(engine.snapshot.displayMode, .banner)
        XCTAssertTrue(engine.snapshot.isBoardHidden && settings.load().isBoardHidden)
        XCTAssertTrue(engine.snapshot.cards.first?.isPinned == true)
        displays.connected = [a, b]
        session.handleDisplayConfigurationChange()
        XCTAssertEqual(engine.snapshot.displayMode, .dedicatedBoard)
        XCTAssertNil(overlay.boardPanelForTesting)
        XCTAssertTrue(engine.snapshot.cards.first?.isPinned == true)
        XCTAssertEqual(sounds, 1)
    }

    func testSurfaceProbeOpenTopPriorityPrefersOlderMentionOverNewerDM() {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, doorayMemberId: "123456", toastDuration: 0
        ))
        defer { h.overlay.stop() }
        let mention = DoorayNotification(
            title: "Engineering", subtitle: nil, body: "@Example review",
            priority: .mention, deliveredDate: h.clock.now(), isTest: false, channelId: "110", channelSeq: 1
        )
        let dm = DoorayNotification(
            title: "Example", subtitle: nil, body: "Question",
            priority: .dm, deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false, channelId: "220", channelSeq: 2
        )
        h.roomFeed.deliver([mention, dm])
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.priority), [.mention, .dm])

        h.coordinator.handleHotKeyAction(.openTopPriorityRoom)
        XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/110"])
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.channelSeq), [2])
    }

    func testTickerSecondaryClickKeepsBotCardsAndCloseButtonClearsThem() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let h = makeHarness()
        defer { h.overlay.stop() }
        let now = h.clock.now()
        let human = DoorayNotification(
            title: "Example Room", subtitle: nil, body: "Human message",
            priority: .group, deliveredDate: now, isTest: false, channelId: "101", channelSeq: 1
        )
        let bots = (202...217).map { room in
            DoorayNotification(
                title: "Example Alerts \(room)", subtitle: nil,
                body: "Status changed", sender: "Example Bot", priority: .bot,
                deliveredDate: now, isTest: false, channelId: String(room), channelSeq: Int64(room)
            )
        }
        h.roomFeed.deliver([human] + bots)
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let ticker = try XCTUnwrap(panel.botTickerViewForTesting)
        panel.contentView?.layoutSubtreeIfNeeded()
        let close = ticker.closeButtonForTesting
        let bodyPoint = ticker.convert(NSPoint(x: 4, y: ticker.bounds.midY), to: nil)
        let closePoint = close.convert(NSPoint(x: close.bounds.midX, y: close.bounds.midY), to: nil)

        func click(at point: NSPoint, down: NSEvent.EventType, up: NSEvent.EventType) throws {
            for type in [down, up] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                    clickCount: 1, pressure: 1
                ))
                panel.sendEvent(event)
            }
        }

        let originalIDs = Set(h.engine.snapshot.cards.map(\.id))
        XCTAssertEqual(originalIDs.count, 17)
        for point in [bodyPoint, closePoint] {
            try click(at: point, down: .rightMouseDown, up: .rightMouseUp)
            let snapshot = h.engine.snapshot
            guard Set(snapshot.cards.map(\.id)) == originalIDs, snapshot.dismissedHistory.isEmpty else {
                return XCTFail("Secondary click left \(snapshot.cards.count) of 17 visible cards and \(snapshot.dismissedHistory.count) in undo history")
            }
        }

        try click(at: closePoint, down: .leftMouseDown, up: .leftMouseUp)
        XCTAssertEqual(h.engine.snapshot.cards.map(\.channelId), ["101"])
        XCTAssertFalse(h.engine.snapshot.dismissedHistory.isEmpty)
    }

    func testDedicatedBoardAggregatesIncludeOverflowWithoutExpandingBotRepeats() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let settings = h.settings.load()
        let now = h.clock.now()
        let panel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] },
            displaysProvider: { [h.display] },
            nowProvider: { now }
        )
        defer { panel.close() }

        func showBot(_ receipt: Int, alert: Int) {
            h.engine.show(DoorayNotification(
                title: "Example Alerts", subtitle: nil,
                body: "Status changed \(alert)", sender: "Example Bot", priority: .bot,
                deliveredDate: now.addingTimeInterval(Double(receipt * 10)),
                isTest: false, channelId: "202",
                attachment: NotificationAttachment(title: "Status", text: "Example alert", titleLink: nil, colorHex: nil),
                channelSeq: Int64(receipt), botSenderID: "777"
            ))
        }

        func assertCounts(header: String, badge: String, file: StaticString = #filePath, line: UInt = #line) throws {
            panel.update(snapshot: h.engine.snapshot, settings: settings)
            XCTAssertEqual(panel.headerStatusTextForTesting, header, file: file, line: line)
            let ticker = try XCTUnwrap(panel.botTickerViewForTesting, file: file, line: line)
            let badgeLabel = try XCTUnwrap(allSubviews(in: ticker).compactMap { $0 as? NSTextField }
                .first { $0.stringValue.hasPrefix("BOT ") }, file: file, line: line)
            XCTAssertEqual(badgeLabel.stringValue, badge, file: file, line: line)
        }

        h.engine.show(DoorayNotification(
            title: "Example Room", subtitle: nil, body: "Human message",
            deliveredDate: now, isTest: false, channelId: "101", channelSeq: 1
        ))
        for receipt in 2...9 {
            showBot(receipt, alert: receipt)
        }
        try assertCounts(header: "대화방 2개 · 9건", badge: "BOT 8건")

        // An alert folded into ×2 is still one logical item, not a new row.
        showBot(10, alert: 9)
        let folded = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == "202" })
        XCTAssertEqual(folded.messages.first?.repeatCount, 2)
        try assertCounts(header: "대화방 2개 · 9건", badge: "BOT 8건")

        // A distinct ninth alert still contributes even after the oldest row is hidden.
        showBot(11, alert: 11)
        let overflowing = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == "202" })
        XCTAssertEqual(overflowing.totalMessageCount, 9)
        try assertCounts(header: "대화방 2개 · 10건", badge: "BOT 9건")
        let ticker = try XCTUnwrap(panel.botTickerViewForTesting)
        XCTAssertEqual(ticker.accessibilityLabel(), "봇 및 뉴스 알림 1개 대화방, 총 9건")
        for privacyModeEnabled in [false, true] {
            XCTAssertTrue(DefaultBoardPresenter.cardAccessibilitySummary(
                for: overflowing, privacyModeEnabled: privacyModeEnabled
            ).contains("알림 9건"))
        }
    }

    func testBoardHeaderCountsOlderMentionAndDMRows() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let settings = h.settings.load()
        let now = h.clock.now()
        let panel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: settings,
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true, differentiateWithoutColor: true) },
            snoozeOptionsProvider: { [] }, displaysProvider: { [h.display] }, nowProvider: { now }
        )
        defer { panel.close() }
        let messages = (0..<10).map { index in
            let priority: PriorityTier = index == 0 ? .mention : (index == 1 ? .dm : .group)
            return DoorayNotification(
                title: "Example Room", subtitle: nil, body: "Update \(index)",
                priority: priority,
                deliveredDate: now.addingTimeInterval(Double(index)), isTest: false, channelId: "101", channelSeq: Int64(index + 1)
            )
        }
        h.engine.showBatch(messages)
        let snapshot = h.engine.snapshot
        XCTAssertEqual(snapshot.cards.first?.messages.count, 8)
        XCTAssertEqual(h.engine.visibleHighPriorityCount, 2)
        let controls = h.coordinator.buildQuickControlState(displays: [h.display])
        XCTAssertEqual(controls.highPriorityItems.map(\.priority), [.mention])
        panel.update(snapshot: snapshot, settings: settings)
        let labels = allSubviews(in: panel.headerViewForTesting).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("@멘션 1 · DM 1"), "\(labels)")
    }

    func testBoardCardTracksPriorityOfNinthRetainedMessage() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard,
            hideFromScreenSharing: false, privacyModeEnabled: false
        ))
        defer { h.overlay.stop() }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true, differentiateWithoutColor: true)
        let now = h.clock.now()
        let messages = (1...9).map { index in
            DoorayNotification(
                title: "Example Room", subtitle: nil, body: "Synthetic update \(index)\(index == 1 ? " for @Example" : "")",
                sender: "Example Sender", priority: .group,
                deliveredDate: now.addingTimeInterval(Double(index)), isTest: false, channelId: "101", channelSeq: Int64(index)
            )
        }
        h.roomFeed.deliver(messages)

        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let cardView = try XCTUnwrap(panel.cardViewsForTesting.first)
        let visibleMessages = try XCTUnwrap(h.engine.snapshot.cards.first?.messages)
        XCTAssertEqual(visibleMessages.map(\.id), messages.dropFirst().reversed().map(\.id))
        XCTAssertEqual(h.engine.snapshot.cards.first?.totalMessageCount, 9)

        func visibleLabels() -> [NSTextField] {
            allSubviews(in: cardView).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
        }

        func assertState(_ priority: PriorityTier, masked: Bool, file: StaticString = #filePath, line: UInt = #line) {
            let card = h.engine.snapshot.cards.first
            XCTAssertEqual(card?.highestPriority, priority, file: file, line: line)
            XCTAssertEqual(card?.messages, visibleMessages, file: file, line: line)
            XCTAssertEqual(card?.totalMessageCount, 9, file: file, line: line)
            XCTAssertTrue(panel.cardViewsForTesting.first === cardView, file: file, line: line)
            panel.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(cardView.layoutIssuesForTesting, [], file: file, line: line)
            let labels = visibleLabels().map(\.stringValue)
            XCTAssertEqual(labels.filter { $0 == "@멘션" }.count, priority == .mention ? 1 : 0, file: file, line: line)
            XCTAssertTrue(labels.contains("9건"), file: file, line: line)
            let spoken = cardView.accessibilityLabel() ?? ""
            XCTAssertTrue(spoken.contains("\(priority.badgeText ?? "일반") 알림 9건"), file: file, line: line)
            XCTAssertEqual(spoken.contains("Example Sender"), !masked, file: file, line: line)
            XCTAssertEqual(spoken.contains("Synthetic update 9"), !masked, file: file, line: line)
            XCTAssertEqual(labels.contains { $0.contains("Synthetic update 9") }, !masked, file: file, line: line)
            XCTAssertEqual(labels.contains("새 메시지 9건"), masked, file: file, line: line)
        }

        // The oldest message is kept but not shown. Only it names the keyword.
        func watchKeyword(_ watched: Bool) {
            h.coordinator.updateMentionKeywords(watched ? ["@Example"] : [])
        }

        assertState(.group, masked: false)
        let border = cardView.layer?.borderColor
        let body = try XCTUnwrap(visibleLabels().first { $0.stringValue.contains("Synthetic update 9") })
        watchKeyword(true)
        assertState(.mention, masked: false)
        XCTAssertNotEqual(cardView.layer?.borderColor, border)
        XCTAssertTrue(visibleLabels().contains { $0 === body })
        let layer = try XCTUnwrap(body.layer)
        layer.display()
        let contents: CFTypeRef? = layer.contents.map { $0 as CFTypeRef }
        XCTAssertEqual(contents.map(CFGetTypeID), CGImage.typeID)

        watchKeyword(false)
        assertState(.group, masked: false)
        XCTAssertTrue(visibleLabels().contains { $0 === body })

        h.coordinator.setPrivacyMode(true)
        watchKeyword(true)
        assertState(.mention, masked: true)
        watchKeyword(false)
        assertState(.group, masked: true)
        h.coordinator.toggleHideFromScreenSharing()
        h.coordinator.setPrivacyMode(false)
        watchKeyword(true)
        assertState(.mention, masked: true)
        h.coordinator.toggleHideFromScreenSharing()
        assertState(.mention, masked: false)
        watchKeyword(false)
        assertState(.group, masked: false)
    }

    private final class FixedClock: @unchecked Sendable, ClockPort {
        var current: Date
        init(_ date: Date) { self.current = date }
        func now() -> Date { current }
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

    private final class FakeConnectionStatus: @unchecked Sendable, ConnectionStatusPort {
        var currentStatus: ServerConnectionStatus = .connected
        var onStatusChanged: (@Sendable (ServerConnectionStatus) -> Void)?

        func report(_ status: ServerConnectionStatus) {
            currentStatus = status
            onStatusChanged?(status)
        }
    }

    private final class FakeRoomFeed: @unchecked Sendable, RoomFeedPort {
        var recentNotifications: [DoorayNotification] = []
        var onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
        var onMessageChange: (@Sendable (MessageChange, String?, UInt64?) -> Void)?

        func deliver(_ items: [DoorayNotification], file: StaticString = #filePath, line: UInt = #line) {
            // The server names the room and the sequence of every message.
            XCTAssertTrue(items.allSatisfy { $0.isTest || ($0.channelId != nil && ($0.channelSeq ?? 0) > 0) }, file: file, line: line)
            onNotifications?(items)
        }
    }

    private final class FakeRoomDirectory: @unchecked Sendable, RoomDirectoryPort {
        var ruleRooms: [RoomRuleOption] = []
        var routingAccountGeneration: UInt64?
        func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
            accountGeneration == routingAccountGeneration
        }
        var onRoomsRead: (@Sendable ([RoomReadReceipt], String?, UInt64, Bool) -> Void)?
        func simulateRead() -> SimulatedChannelRead? { nil }
    }

    private final class FakeFocusWatcher: @unchecked Sendable, FocusModeWatcherPort {
        var focusObservation = FocusModeObservation(isActive: false, deactivationCount: 0)
        var onFocusStateChanged: (@Sendable (Bool) -> Void)?
        var syncEnabledCalls: [Bool] = []
        func start() {}
        func stop() {}
        func refreshFocusState() -> Bool { isFocusActive }
        func checkNow() {}
        func setSyncEnabled(_ enabled: Bool) { syncEnabledCalls.append(enabled) }
    }

    private final class FakeAttachmentEnricher: @unchecked Sendable, AttachmentEnricherPort {
        func shouldEnrich(_ notification: DoorayNotification) -> Bool {
            NotificationClassifier.shouldEnrich(notification)
        }

        func enrich(
            notification: DoorayNotification,
            channelId: String,
            completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
        ) {
            _ = channelId
            completion(notification.id, nil)
        }

        func probeLatestAttachment(channelId: String) -> (summary: String, attachment: NotificationAttachment)? {
            _ = channelId
            return nil
        }

        func purgeCachesOnMemoryPressure(critical: Bool) { _ = critical }
    }

    private final class FakeThreadReplyWatcher: @unchecked Sendable, ThreadReplyWatcherPort {
        var recentNotifications: [DoorayNotification] = []
        var onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
        var onThreadReadThrough: (@Sendable (String, Int64, String?, UInt64?) -> Void)?
        var onThreadsConfirmed: (@Sendable ([ThreadIdentity], String?, UInt64?) -> Void)?
        func start() {}
        func stop() {}
        func setDisplaySleeping(_ sleeping: Bool) { _ = sleeping }
        func recordSimulatedRead(channelId: String, _ read: SimulatedChannelRead) { _ = (channelId, read) }
        func recordSimulatedReadOfAll(at observedAt: Date) { _ = observedAt }
        func purgeCachesOnMemoryPressure(critical: Bool) { _ = critical }
    }
    private final class FakeMessageSummarizer: @unchecked Sendable, MessageSummarizerPort {
        var isAvailable: Bool = true
        var isThrottled: Bool = false
        var calls: [(cardId: UUID, fingerprint: String)] = []

        func prewarm() {}
        func summarize(
            card: ChannelCard,
            fingerprint: String,
            completion: @escaping @Sendable (_ cardId: UUID, _ fingerprint: String, _ summary: String?) -> Void
        ) {
            calls.append((card.id, fingerprint))
            completion(card.id, fingerprint, "요약")
        }
        func purgeCachesOnMemoryPressure(critical: Bool) { _ = critical }
    }

    private final class FakeLoginItemManager: @unchecked Sendable, LoginItemPort {
        var status: LoginItemStatus = .notRegistered
        var locationState: LoginItemLocationState = .eligible
        let launchAgentConfigured = false
        func register() throws { status = .enabled }
        func unregister() throws { status = .notRegistered }
        func openSystemSettingsLoginItems() {}
    }

    private final class FakeAppUpdater: @unchecked Sendable, AppUpdaterPort {
        var currentVersion: String = "1.11.0"
        let inPlaceInstallRefusal: AppUpdateError? = nil
        func checkLatestRelease(completion: @escaping @Sendable (Result<AppReleaseInfo?, AppUpdateError>) -> Void) {
            completion(.success(nil))
        }
        func installUpdate(release: AppReleaseInfo, completion: @escaping @Sendable (Result<AppUpdateInstallResult, AppUpdateError>) -> Void) {
            _ = release
            completion(.success(AppUpdateInstallResult(
                installedVersion: "1.11.0", bundlePath: "/Applications/DoorayBoard.app",
                bundleFileIdentity: "1:2:3", executableEvidence: "fixture-executable"
            )))
        }
    }

    private final class FakeHotKeyManager: @unchecked Sendable, HotKeyPort {
        var onAction: (@Sendable (HotKeyAction) -> Void)?
        func registerAll() {}
        func unregisterAll() {}
    }

    private final class FakeWorkspace: @unchecked Sendable, WorkspacePort {
        var motionInput = AccessibilityMotionInput()
        var openedURLs: [URL] = []
        var activateCount = 0
        var doorayRunning = true
        func isDoorayMessengerRunning() -> Bool { doorayRunning }
        func activateDoorayMessenger() -> Bool {
            activateCount += 1
            doorayRunning = true
            return true
        }
        func openURL(_ url: URL) -> Bool {
            openedURLs.append(url)
            return true
        }
        func accessibilityMotionInput() -> AccessibilityMotionInput { motionInput }
        func playHighPrioritySound() {}
    }

    private struct FakeDeepLinkResolver: DeepLinkResolverPort {
        var apiHost: String? { "example.dooray.com" }
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
            guard let channelId else { return nil }
            return URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/\(channelId)?memberId=\(memberId ?? "1")")
        }
    }

    private struct Harness {
        let clock: FixedClock
        let calendar: FixedCalendar
        let settings: MemorySettings
        let connection: FakeConnectionStatus
        let roomFeed: FakeRoomFeed
        let roomDirectory: FakeRoomDirectory
        let focusWatcher: FakeFocusWatcher
        let threadReplyWatcher: FakeThreadReplyWatcher
        let summarizer: FakeMessageSummarizer
        let workspace: FakeWorkspace
        let engine: BoardEngine
        let overlay: OverlayCoordinator
        let coordinator: AppSessionCoordinator
        let display: DisplayDescriptor
    }

    private func makeHarness(
        now: Date = Date(timeIntervalSince1970: 1_796_173_200),
        initialSettings: SettingsSnapshot? = nil,
        loginItem: FakeLoginItemManager = FakeLoginItemManager()
    ) -> Harness {
        let clock = FixedClock(now)
        let cal = FixedCalendar()
        let screenRect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(
            displayId: 1,
            name: "Offscreen Display",
            frame: screenRect,
            visibleFrame: screenRect,
            isPrimary: true
        )
        let settings = MemorySettings(initialSettings ?? SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .priorityAll,
            mentionKeywords: ["@김개발"],
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            toastDuration: 6.0
        ))
        let connection = FakeConnectionStatus()
        let roomFeed = FakeRoomFeed()
        let roomDirectory = FakeRoomDirectory()
        let focus = FakeFocusWatcher()
        let enricher = FakeAttachmentEnricher()
        let threadReplyWatcher = FakeThreadReplyWatcher()
        let summarizer = FakeMessageSummarizer()
        let updater = FakeAppUpdater()
        let hotKeys = FakeHotKeyManager()
        let workspace = FakeWorkspace()
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: settings,
            scheduler: InlineScheduler(),
            deepLinkResolver: FakeDeepLinkResolver(),
            workspace: workspace,
            roomDirectory: roomDirectory
        )
        let overlay = OverlayCoordinator(
            displaysProvider: { [display] },
            settingsProvider: { settings.load() },
            motionInputProvider: { workspace.accessibilityMotionInput() },
            mentionMatcher: MentionHighlighter(),
            snoozeOptionsProvider: { ContextualSnoozeHelper.options(now: clock.now(), calendar: cal.calendar) },
            nowProvider: { clock.now() },
            calendar: cal.calendar,
            onPlayHighPrioritySound: {}
        )
        let coordinator = AppSessionCoordinator(
            settingsStore: settings,
            clock: clock,
            calendar: cal,
            logger: nil,
            workspace: workspace,
            connectionStatus: connection,
            roomDirectory: roomDirectory,
            focusWatcher: focus,
            attachmentEnricher: enricher,
            threadReplyWatcher: threadReplyWatcher,
            roomFeed: roomFeed,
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
            connection: connection,
            roomFeed: roomFeed,
            roomDirectory: roomDirectory,
            focusWatcher: focus,
            threadReplyWatcher: threadReplyWatcher,
            summarizer: summarizer,
            workspace: workspace,
            engine: engine,
            overlay: overlay,
            coordinator: coordinator,
            display: display
        )
    }

    func testSettingsRefreshReflectsSystemLoginItemApproval() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let loginItem = FakeLoginItemManager()
        loginItem.status = .requiresApproval
        let h = makeHarness(loginItem: loginItem)
        let controller = SettingsWindowController(
            state: h.coordinator.buildQuickControlState(displays: [h.display]),
            callbacks: h.coordinator.buildSettingsWindowCallbacks()
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 3)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        let checkbox = try XCTUnwrap(allSubviews(in: page).compactMap { $0 as? NSButton }.first {
            $0.title.hasPrefix("로그인 시 자동 시작")
        })
        XCTAssertEqual(checkbox.state, .mixed)

        loginItem.status = .enabled
        controller.refresh(state: h.coordinator.buildQuickControlState(displays: [h.display]))

        XCTAssertEqual(checkbox.state, .on)
        XCTAssertFalse(checkbox.allowsMixedState)
        XCTAssertEqual(checkbox.title, "로그인 시 자동 시작")
    }

    private func allSubviews(in root: NSView) -> [NSView] {
        var result: [NSView] = []
        for sub in root.subviews {
            result.append(sub)
            result.append(contentsOf: allSubviews(in: sub))
        }
        return result
    }

    // 1. Canonical icons and UI copy contract across header, quick control, settings, and ticker menu
    func testCanonicalIconAndCopyContractsAcrossAllSurfaces() {
        let h = makeHarness()
        let settings = h.settings.load()

        let header = BoardHeaderView(boardWidth: 1180, targetDisplayTitle: h.display.name)
        header.update(
            cards: [],
            snoozedCards: [],
            connectionStatus: .connected,
            undoTitle: "인프라방 | 배포 안건",
            recallTitle: nil,
            settings: settings,
            targetDisplayTitle: h.display.name,
            boardWidth: 1180,
            now: h.clock.now(),
            calendar: h.calendar.calendar
        )
        XCTAssertEqual(header.hideBoardButtonForTesting.leadingSymbolNameForTesting, "eye.slash")
        XCTAssertEqual(header.privacyButtonForTesting.leadingSymbolNameForTesting, "lock.open")
        XCTAssertEqual(header.filterCycleButtonForTesting.leadingSymbolNameForTesting, "line.3.horizontal.decrease.circle")
        XCTAssertFalse(header.undoToolTipForTesting?.contains("↩ ") ?? false)

        var filteredSettings = settings
        filteredSettings.filterMode = .dmAndMentionOnly
        filteredSettings.privacyModeEnabled = true
        filteredSettings.isBoardHidden = true
        header.update(
            cards: [],
            snoozedCards: [],
            connectionStatus: .connected,
            undoTitle: nil,
            recallTitle: nil,
            settings: filteredSettings,
            targetDisplayTitle: h.display.name,
            boardWidth: 1180,
            now: h.clock.now(),
            calendar: h.calendar.calendar
        )
        XCTAssertEqual(header.privacyButtonForTesting.leadingSymbolNameForTesting, "lock.fill")
        XCTAssertEqual(header.filterCycleButtonForTesting.leadingSymbolNameForTesting, "line.3.horizontal.decrease.circle.fill")

        let unpinnedCard = ChannelCard(
            channelId: "c2",
            title: "일반방",
            messages: [DoorayNotification(title: "일반방", subtitle: nil, body: "msg", priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "c2", channelSeq: 2)],
            isPinned: false
        )
        let qcState = QuickControlState(
            settings: filteredSettings,
            connectionStatus: .connected,
            displays: [h.display],
            resolvedDisplay: h.display,
            targetDisplayName: h.display.name,
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [unpinnedCard],
            snoozedCards: [],
            visibleCount: 2,
            pausedArrivalCount: 0,
            hasPinnedCards: true,
            hasUnpinnedCards: true,
            isSummarizerAvailable: false,
            summarizerAvailability: .appleIntelligenceNotEnabled,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: h.clock.now(),
            calendar: h.calendar.calendar
        )
        let panel = QuickControlPanel(callbacks: QuickControlCallbacks())
        panel.show(anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24), state: qcState)
        defer { panel.dismiss() }

        XCTAssertEqual(panel.toggleTileSymbolNamesForTesting[1], "eye.slash")
        XCTAssertEqual(panel.toggleTileSymbolNamesForTesting[2], "line.3.horizontal.decrease.circle.fill")
        XCTAssertEqual(panel.toggleTileSubtitlesForTesting[2], "켜짐 · DM·멘션만")
        XCTAssertEqual(panel.toggleTileAccentColorsForTesting[2], .systemPurple)
        XCTAssertEqual(panel.clearButtonForTesting?.title, "고정 제외")
        XCTAssertEqual(panel.clearButtonForTesting?.leadingSymbolNameForTesting, "checkmark.circle")
        XCTAssertEqual(panel.undoRecoveryButtonForTesting?.leadingSymbolNameForTesting, "arrow.uturn.backward")
        XCTAssertFalse(panel.undoRecoveryButtonForTesting?.title.contains("↩ ") ?? false)

        let settingsVC = SettingsWindowController(state: qcState, callbacks: SettingsWindowCallbacks())
        let roomsIconData = settingsVC.toolbarTabImagesForTesting["rooms"]?.tiffRepresentation
        XCTAssertNotNil(roomsIconData)
        XCTAssertEqual(
            roomsIconData,
            NSImage(systemSymbolName: "bell.slash.fill", accessibilityDescription: "숨긴 대화방")?.tiffRepresentation
        )
        XCTAssertNotEqual(
            roomsIconData,
            NSImage(systemSymbolName: "eye.slash", accessibilityDescription: "숨긴 대화방")?.tiffRepresentation
        )

        let boardPanel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: settings,
            mentionMatcher: MentionHighlighter(),
            motionInputProvider: { AccessibilityMotionInput() },
            snoozeOptionsProvider: { [] },
            displaysProvider: { [h.display] },
            nowProvider: { h.clock.now() },
            calendar: h.calendar.calendar
        )
        let botCard = ChannelCard(
            channelId: "b1",
            title: "CI Bot",
            messages: [DoorayNotification(title: "CI Bot", subtitle: nil, body: "빌드 성공", priority: .bot, deliveredDate: h.clock.now(), isTest: false, channelId: "b1", channelSeq: 3)]
        )
        let botMenu = boardPanel.botTickerMenuForTesting(for: [botCard])
        let clearAllItem = botMenu.items.last
        XCTAssertEqual(clearAllItem?.title, "봇/뉴스 알림 모두 비우기")
        XCTAssertFalse(clearAllItem?.title.contains("✕ ") ?? true)
        XCTAssertEqual(
            clearAllItem?.image?.tiffRepresentation,
            NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?.tiffRepresentation
        )
    }

    func testThreadConfirmationConvertsOnlyItsOwnChannelAmongSameTitleRooms() throws {
        let title = "개발팀 | 운영"
        let thread = ThreadIdentity(channelId: "804", parentChannelId: "805", parentRoom: "개발팀", topic: "운영")
        do {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                mentionKeywords: ["@테스트"],
                targetDisplayName: "Offscreen Display",
                targetDisplayId: 1,
                vipChannelIds: [uiRoomRuleKey("805")]
            ))
            defer { h.overlay.stop() }
            let message = NotificationClassifier.makeNotification(
                title: title,
                subtitle: nil,
                body: "@테스트 배포 확인",
                deliveredDate: h.clock.now(),
                isTest: false,
                channelId: thread.channelId,
                rule: h.settings.load().mentionRule, explicitSender: "개발자", channelSeq: 801
            ).withUIRoomRuleAccount()
            h.roomFeed.deliver([message])
            let original = try XCTUnwrap(h.engine.snapshot.cards.first)
            XCTAssertFalse(original.isThread)
            XCTAssertFalse(original.isVIP)
            XCTAssertEqual(original.title, title)

            h.threadReplyWatcher.onThreadsConfirmed?([thread], nil, nil)
            let confirmed = try XCTUnwrap(h.engine.snapshot.cards.first)
            XCTAssertEqual(h.engine.snapshot.cards.count, 1)
            XCTAssertEqual(confirmed.id, original.id)
            XCTAssertEqual(confirmed.messages.map(\.id), [message.id])
            XCTAssertTrue(confirmed.isThread)
            XCTAssertTrue(confirmed.isVIP)

            let other = NotificationClassifier.makeNotification(
                title: title,
                subtitle: nil,
                body: "@테스트 배포 확인",
                deliveredDate: message.deliveredDate.addingTimeInterval(1),
                isTest: false,
                channelId: "806",
                rule: h.settings.load().mentionRule, explicitSender: "개발자", channelSeq: 802
            ).withUIRoomRuleAccount()
            h.roomFeed.deliver([other])
            let distinct = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == other.channelId })
            XCTAssertEqual(h.engine.snapshot.cards.count, 2)
            XCTAssertFalse(distinct.isThread)
            XCTAssertFalse(distinct.isVIP)

            let state = h.coordinator.buildQuickControlState(displays: [h.display])
            XCTAssertEqual(state.highPriorityItems.first { $0.id == confirmed.id }?.thread, thread)
            XCTAssertNil(try XCTUnwrap(state.highPriorityItems.first { $0.id == distinct.id }).thread)
            XCTAssertEqual(state.recentItems.first { $0.id == message.id }?.thread, thread)
            XCTAssertNil(try XCTUnwrap(state.recentItems.first { $0.id == other.id }).thread)
        }
    }

    func testSurfaceProbeCapacityAfterPartialThreadRead() {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }
        func message(_ id: Int64, room: String, sequence: Int64 = 1) -> DoorayNotification {
            let thread = ThreadIdentity(channelId: room, parentRoom: "Parent", topic: "Topic \(room)")
            return DoorayNotification(
                title: "Parent | Topic \(room)", subtitle: nil, body: "Message \(id)",
                deliveredDate: h.clock.now().addingTimeInterval(Double(id)), isTest: false,
                channelId: room, thread: thread, channelSeq: sequence
            )
        }
        func displayedRooms() -> [String] {
            h.overlay.activeBannerPanelsForTesting.compactMap(\.notification.channelId)
        }

        h.threadReplyWatcher.onNotifications?([
            message(1, room: "1"), message(2, room: "2"), message(3, room: "3"),
            message(4, room: "4"), message(5, room: "1", sequence: 2)
        ])
        h.threadReplyWatcher.onThreadReadThrough?("1", 1, nil, nil)
        XCTAssertEqual(displayedRooms(), ["1", "2", "3", "4"])
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.first?.groupedNotifications.map(\.channelSeq), [2])

        h.threadReplyWatcher.onNotifications?([message(6, room: "5")])
        XCTAssertEqual(displayedRooms(), ["2", "3", "4", "5"])

        h.threadReplyWatcher.onThreadReadThrough?("2", 1, nil, nil)
        XCTAssertEqual(displayedRooms(), ["3", "4", "5"], "A retained banner must still accept read sync")
        XCTAssertEqual(h.engine.visibleCount, 3)
    }

    func testDisconnectedDisplayRecoverySavesMonitorHostingQuickControl() {
        let target = DisplayDescriptor(
            displayId: 3,
            name: "Disconnected Target",
            frame: DisplayRect(x: -2440, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -2440, y: -5000, width: 1280, height: 776),
            isPrimary: false
        )
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, targetDisplayName: target.name, targetDisplayId: target.displayId
        ))
        defer { h.overlay.stop() }
        let secondary = DisplayDescriptor(
            displayId: 2,
            name: "Secondary Display",
            frame: DisplayRect(x: -3720, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -3720, y: -5000, width: 1280, height: 776),
            isPrimary: false
        )
        let displays = [h.display, secondary]
        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }
        panel.show(
            // The menu bar anchor is in the screen frame, above its visible frame.
            anchoredTo: NSRect(x: -3600, y: -4224, width: 32, height: 24),
            state: h.coordinator.buildQuickControlState(displays: displays + [target]),
            visibleFrameOverride: NSRect(displayRect: secondary.visibleFrame)
        )
        XCTAssertFalse(panel.hasDisconnectedDisplayNoticeForTesting)

        panel.update(state: h.coordinator.buildQuickControlState(displays: displays))
        XCTAssertTrue(panel.hasDisconnectedDisplayNoticeForTesting)
        XCTAssertEqual(h.settings.load().targetDisplayId, target.displayId, "Disconnect alone must not change the target")
        panel.triggerSwitchToCurrentDisplayForTesting()

        let saved = h.settings.load()
        XCTAssertEqual(saved.targetDisplayId, secondary.displayId)
        XCTAssertEqual(saved.targetDisplayName, secondary.name)
    }

    func testDisconnectedDisplayRecoveryDefaultsToPrimaryWithoutAnAnchorDisplay() {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner, targetDisplayName: "Disconnected Target", targetDisplayId: 3
        ))
        defer { h.overlay.stop() }
        let secondary = DisplayDescriptor(
            displayId: 2,
            name: "Secondary Display",
            frame: DisplayRect(x: -3720, y: -5000, width: 1280, height: 800),
            visibleFrame: DisplayRect(x: -3720, y: -5000, width: 1280, height: 776),
            isPrimary: false
        )
        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }
        panel.show(
            anchoredTo: NSRect(x: -2400, y: -4224, width: 32, height: 24),
            state: h.coordinator.buildQuickControlState(displays: [h.display, secondary]),
            visibleFrameOverride: NSRect(displayRect: h.display.visibleFrame)
        )
        XCTAssertTrue(panel.hasDisconnectedDisplayNoticeForTesting)
        panel.triggerSwitchToCurrentDisplayForTesting()

        XCTAssertEqual(h.settings.load().targetDisplayId, h.display.displayId)
        XCTAssertEqual(h.settings.load().targetDisplayName, h.display.name)
    }

    func testGroupedBannerCountsMessagesButPriorityJumpCountsDestinations() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }
        h.connection.report(.connected)
        let messageCount = 3
        let highPriorityCount = 2
        let now = h.clock.now()
        h.roomFeed.deliver([
            DoorayNotification(
                title: "지수", subtitle: nil, body: "첫 번째",
                priority: .dm, deliveredDate: now, isTest: false, channelId: "11", channelSeq: 1
            ),
            DoorayNotification(
                title: "지수", subtitle: nil, body: "두 번째",
                priority: .dm, deliveredDate: now.addingTimeInterval(1), isTest: false, channelId: "11", channelSeq: 2
            ),
            DoorayNotification(
                title: "개발팀", subtitle: nil, body: "동현: 확인",
                priority: .group, deliveredDate: now.addingTimeInterval(2), isTest: false, channelId: "22", channelSeq: 3
            )
        ])
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map { $0.groupedNotifications.count }.sorted(), [1, 2])

        let state = h.coordinator.buildQuickControlState(displays: [h.display])
        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }
        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: state,
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        let root = try XCTUnwrap(panel.contentView)
        let labels = allSubviews(in: root).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("배너 모드 · 미확인 \(messageCount)건"))
        XCTAssertTrue(labels.contains { $0.hasPrefix("중요 알림 바로 이동 · 대화방 1개") })

        let status = StatusIconPresenter.build(
            settings: state.settings, connectionStatus: state.connectionStatus,
            visibleCount: state.visibleCount, visibleHighPriorityCount: h.engine.visibleHighPriorityCount,
            pausedArrivalCount: 0, now: now, calendar: h.calendar.calendar
        )
        XCTAssertEqual(status.countTitle, " \(messageCount)")
        XCTAssertEqual(status.tooltip, "DoorayBoard (미확인 \(messageCount)건 · 중요 \(highPriorityCount)건)")
    }

    func testRetainedQuickControlOpeningDoesNotChangeDestination() throws {
        for recent in [false, true] {
            // Messenger quits after the row is drawn, so the gesture that only brought it forward needs the room link.
            for (preferDeepLink, option, changesDestination) in [
                (true, true, true), (false, false, true), (true, false, false)
            ] {
                let h = makeHarness(initialSettings: SettingsSnapshot(
                    displayMode: .dedicatedBoard, toastDuration: 0, useDeepLinkOnCardClick: preferDeepLink
                ))
                defer { h.overlay.stop() }
                h.roomDirectory.routingAccountGeneration = 1
                var notification = DoorayNotification(
                    title: "Shortcut Room", subtitle: nil, body: "Review", priority: .dm,
                    deliveredDate: h.clock.now(), isTest: false, channelId: "42", channelSeq: 1
                )
                notification.tenantHost = "example.dooray.com"
                notification.roomReadAccountGeneration = 1
                h.roomFeed.deliver([notification])
                let panel = showShortcutPanel(h, recent: recent)
                defer { panel.dismiss() }
                let retained = try shortcutRow(in: panel, recent: recent)
                h.workspace.doorayRunning = false
                let context = "recent: \(recent), Option: \(option), changed: \(changesDestination)"
                if option {
                    try optionClickShortcut(retained, in: panel)
                } else {
                    XCTAssertEqual(retained.accessibilityPerformPress(), !changesDestination, context)
                }
                XCTAssertEqual(h.workspace.openedURLs.map(\.path), changesDestination ? [] : ["/messenger/channel/42"], context)
                XCTAssertEqual(h.workspace.activateCount, 0, context)
                guard changesDestination else { continue }

                XCTAssertTrue(panel.isPanelVisibleForTesting, context)
                h.coordinator.onOpeningDestinationsNeedUpdate = { [weak panel] in
                    panel?.refreshShortcutOpenings()
                }
                h.coordinator.handleExternalWindowActivationOrSpaceChange()
                let fresh = try shortcutRow(in: panel, recent: recent)
                XCTAssertFalse(fresh === retained)
                if option {
                    try optionClickShortcut(fresh, in: panel)
                } else {
                    XCTAssertTrue(fresh.accessibilityPerformPress(), context)
                }
                XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"], context)
                XCTAssertEqual(h.workspace.activateCount, 0, context)
            }
        }
    }

    func testRetainedQuickControlRowsRespectVisibilityAndKeepIntentionalReplay() throws {
        for recent in [false, true] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, toastDuration: 0, useDeepLinkOnCardClick: true
            ))
            defer { h.overlay.stop() }
            h.roomDirectory.routingAccountGeneration = 1
            var notification = DoorayNotification(
                title: "Shortcut Room", subtitle: nil, body: "Review", priority: .dm,
                deliveredDate: h.clock.now(), isTest: false, channelId: "42", channelSeq: 1
            )
            notification.roomReadAccountGeneration = 1
            h.roomFeed.deliver([notification])
            let panel = showShortcutPanel(h, recent: recent)
            defer { panel.dismiss() }
            let retained = try shortcutRow(in: panel, recent: recent)
            h.settings.update { $0.enableGlobalHotKeys.toggle() }
            panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
            XCTAssertFalse(retained === (try shortcutRow(in: panel, recent: recent)))
            XCTAssertTrue(retained.accessibilityPerformPress(), "unchanged destination survives repaint")
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"])

            panel.show(anchoredTo: panel.frame, state: h.coordinator.buildQuickControlState(displays: [h.display]))
            let current = try shortcutRow(in: panel, recent: recent)
            panel.dismiss()
            XCTAssertFalse(current.accessibilityPerformPress(), "retained control from a hidden panel")
            panel.show(anchoredTo: panel.frame, state: h.coordinator.buildQuickControlState(displays: [h.display]))
            let onScreen = try shortcutRow(in: panel, recent: recent)
            XCTAssertFalse(current.accessibilityPerformPress(), "old action from a prior panel session")
            if recent {
                panel.simulateRecentDrawerToggleForTesting()
                XCTAssertFalse(onScreen.accessibilityPerformPress(), "closed drawer")
                panel.simulateRecentDrawerToggleForTesting()
                let visible = try shortcutRow(in: panel, recent: true)
                h.coordinator.setBoardHidden(true)
                XCTAssertFalse(visible.accessibilityPerformPress(), "no longer presented even before the panel repaints")
                XCTAssertTrue(h.settings.load().isBoardHidden)
                panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
                let replay = try XCTUnwrap(allSubviews(in: try XCTUnwrap(panel.contentView)).first {
                    $0.accessibilityHelp() == "클릭하여 보드에 다시 표시"
                })
                XCTAssertTrue(replay.accessibilityPerformPress())
                XCTAssertFalse(h.settings.load().isBoardHidden)
                XCTAssertEqual(h.coordinator.recentNotificationMenuItems().first?.isCurrentlyVisible, true)
            } else {
                h.coordinator.applyEffects(h.engine.markRoomsRead(
                    [RoomReadReceipt(channelId: "42", through: 1)], tenantHost: nil, accountGeneration: 1
                ))
                XCTAssertFalse(onScreen.accessibilityPerformPress(), "removed important shortcut before repaint")
                panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
                XCTAssertTrue(panel.highPriorityRowLabelsListForTesting.isEmpty)
                XCTAssertFalse(onScreen.accessibilityPerformPress(), "removed important shortcut after repaint")
            }
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/42"])
            XCTAssertEqual(h.workspace.activateCount, 0)
        }
    }

    private func showShortcutPanel(_ h: Harness, recent: Bool) -> QuickControlPanel {
        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: h.coordinator.buildQuickControlState(displays: [h.display]),
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        if recent { panel.simulateRecentDrawerToggleForTesting() }
        return panel
    }

    private func shortcutRow(in panel: QuickControlPanel, recent: Bool) throws -> NSView {
        let help = recent ? "표시 중 — 클릭하여 두레이 메신저에서 열기" : "클릭하여 두레이 메신저에서 열기"
        return try XCTUnwrap(allSubviews(in: try XCTUnwrap(panel.contentView)).first {
            $0.accessibilityRole() == .button && $0.accessibilityHelp() == help
        })
    }

    private func optionClickShortcut(_ row: NSView, in panel: QuickControlPanel) throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        let location = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [.option], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { row.mouseDown(with: event) } else { row.mouseUp(with: event) }
        }
    }

    func testImportantShortcutRowsKeepSameRoomIDSeparateAcrossAccountGenerations() throws {
        for sameGeneration in [true, false] {
            let h = makeHarness(initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard, toastDuration: 0, enableGlobalHotKeys: false
            ))
            defer { h.overlay.stop() }
            var retained = DoorayNotification(
                title: "Example Room", subtitle: nil, body: "Earlier message",
                priority: .dm, deliveredDate: h.clock.now(), isTest: false, channelId: "110", channelSeq: 1
            )
            retained.tenantHost = "example.dooray.com"
            retained.roomReadAccountGeneration = 1
            h.roomFeed.deliver([retained])
            XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [retained.id])

            h.coordinator.selectDisplayMode(.banner)
            let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
            defer { panel.dismiss() }
            panel.show(
                anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
                state: h.coordinator.buildQuickControlState(displays: [h.display]),
                visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
            )
            func headings() throws -> [String] {
                allSubviews(in: try XCTUnwrap(panel.contentView)).compactMap { ($0 as? NSTextField)?.stringValue }
                    .filter { $0.hasPrefix("중요 알림 바로 이동 · 대화방 ") }
            }
            XCTAssertEqual(try headings(), ["중요 알림 바로 이동 · 대화방 1개"])
            XCTAssertEqual(panel.highPriorityRowLabelsListForTesting, ["Example Room — Earlier message"])

            var banner = DoorayNotification(
                title: retained.title, subtitle: nil, body: "Later message",
                priority: .dm, deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false, channelId: "110", channelSeq: 2
            )
            banner.tenantHost = retained.tenantHost
            banner.roomReadAccountGeneration = sameGeneration ? 1 : 2
            h.roomFeed.deliver([banner])
            XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [retained.id])
            XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [banner.id])

            panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
            let expected = sameGeneration ? ["Example Room — Later message"]
                : ["Example Room — Later message", "Example Room — Earlier message"]
            XCTAssertEqual(try headings(), ["중요 알림 바로 이동 · 대화방 \(expected.count)개"])
            XCTAssertEqual(panel.highPriorityRowLabelsListForTesting, expected)
            if !sameGeneration {
                panel.simulateHighPriorityTapForTesting(index: 1)
                XCTAssertEqual(h.workspace.activateCount, 1)
                XCTAssertTrue(h.workspace.openedURLs.isEmpty)
                XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [banner.id])
            }
        }
    }

    func testImportantShortcutRowsKeepSameTitleRoomsSeparate() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, toastDuration: 0, enableGlobalHotKeys: false, useDeepLinkOnCardClick: true
        ))
        defer { h.overlay.stop() }
        let retained = DoorayNotification(
            title: "Example Room", subtitle: nil, body: "Retained message",
            priority: .dm, deliveredDate: h.clock.now().addingTimeInterval(-1), isTest: false, channelId: "303", channelSeq: 3
        )
        h.roomFeed.deliver([retained])
        XCTAssertEqual(h.engine.snapshot.cards.flatMap(\.messages).map(\.id), [retained.id])
        h.coordinator.selectDisplayMode(.banner)

        let first = DoorayNotification(
            title: "Example Room", subtitle: nil, body: "Earlier message",
            priority: .dm, deliveredDate: h.clock.now(), isTest: false, channelId: "301", channelSeq: 1
        )
        let second = DoorayNotification(
            title: first.title, subtitle: nil, body: "Later message",
            priority: .dm, deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false, channelId: "302", channelSeq: 2
        )
        h.roomFeed.deliver([first, second])
        XCTAssertEqual(h.overlay.activeBannerPanelsForTesting.map(\.notification.id), [first.id, second.id])

        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }
        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: h.coordinator.buildQuickControlState(displays: [h.display]),
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        let root = try XCTUnwrap(panel.contentView)
        let labels = allSubviews(in: root).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("중요 알림 바로 이동 · 대화방 3개"))
        XCTAssertEqual(panel.highPriorityRowLabelsListForTesting, [
            "Example Room — Later message", "Example Room — Earlier message", "Example Room — Retained message",
        ])
        panel.simulateHighPriorityTapForTesting(index: 1)
        XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/301"])
        XCTAssertEqual(h.workspace.activateCount, 0)
    }

    func testClearHotKeyRefreshesOpenImportantShortcutsWithOnlyPinnedCards() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, doorayMemberId: "123456",
            toastDuration: 0, enableGlobalHotKeys: false
        ))
        defer { h.overlay.stop() }
        let residents = (101...130).map { room in
            DoorayNotification(
                title: "Room \(room)", subtitle: nil, body: "Routine update",
                priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "\(room)", channelSeq: Int64(room)
            )
        }
        h.roomFeed.deliver(residents)
        let residentIDs = Set(h.engine.snapshot.cards.map(\.id))
        XCTAssertEqual(residentIDs.count, residents.count)
        for id in residentIDs { h.engine.togglePin(cardId: id) }

        h.coordinator.selectDisplayMode(.banner)
        let waiting = DoorayNotification(
            title: "Waiting", subtitle: nil, body: "New DM",
            priority: .dm, deliveredDate: h.clock.now(), isTest: false, channelId: "41", channelSeq: 131
        )
        h.roomFeed.deliver([waiting])
        h.coordinator.selectDisplayMode(.dedicatedBoard)

        let coordinator = h.coordinator
        let displays = [h.display]
        let panel = QuickControlPanel(callbacks: coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }
        let initial = coordinator.buildQuickControlState(displays: displays)
        XCTAssertEqual(initial.visibleCount, residents.count)
        XCTAssertEqual(initial.highPriorityItems.map(\.id), [waiting.id])
        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: initial,
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.highPriorityRowLabelsListForTesting, ["Waiting — New DM"])

        var refreshCount = 0
        coordinator.onStatusIconNeedsUpdate = { [weak coordinator, weak panel] in
            guard let coordinator, let panel, panel.isVisible else { return }
            refreshCount += 1
            panel.update(state: coordinator.buildQuickControlState(displays: displays))
        }
        let fireHotKey = try XCTUnwrap(coordinator.hotKeyManager.onAction)
        fireHotKey(.clearBoard)
        XCTAssertEqual(h.engine.totalHighPriorityRoomCount, 0)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.highPriorityRowLabelsListForTesting, [])
        XCTAssertEqual(refreshCount, 1)
        XCTAssertEqual(h.engine.visibleStatusCount, residents.count)
        XCTAssertEqual(Set(h.engine.snapshot.cards.filter(\.isPinned).map(\.id)), residentIDs)
        XCTAssertTrue(h.engine.snapshot.dismissedHistory.isEmpty)

        let rebuildCount = panel.rebuildCountForTesting
        let refreshCountAfterClear = refreshCount
        fireHotKey(.clearBoard)
        XCTAssertEqual(refreshCount, refreshCountAfterClear)
        XCTAssertEqual(panel.rebuildCountForTesting, rebuildCount)
        XCTAssertEqual(Set(h.engine.snapshot.cards.filter(\.isPinned).map(\.id)), residentIDs)
    }

    func testImportantShortcutsOpenWaitingRoomsOnFullBoard() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: ["@Example"], doorayMemberId: "123456",
            toastDuration: 0, enableGlobalHotKeys: false, useDeepLinkOnCardClick: true
        ))
        defer { h.overlay.stop() }
        h.roomDirectory.routingAccountGeneration = 1

        func add(_ receipt: Int, room: Int, title: String, body: String,
                 priority: PriorityTier = .dm, offset: Int, owner: UInt64? = nil) -> DoorayNotification {
            var item = DoorayNotification(
                title: title, subtitle: nil, body: body, priority: priority,
                deliveredDate: h.clock.now().addingTimeInterval(Double(offset)), isTest: false, channelId: "\(room)", channelSeq: Int64(receipt)
            ).withUIRoomRuleAccount()
            item.roomReadAccountGeneration = owner
            h.roomFeed.deliver([item])
            return item
        }

        // Preload the full board in one watcher delivery; only the later arrivals need separate updates.
        let residents = (101...130).map { room in
            DoorayNotification(
                title: "Room \(room)", subtitle: nil, body: "Routine update",
                priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "\(room)", channelSeq: Int64(room)
            ).withUIRoomRuleAccount()
        }
        h.roomFeed.deliver(residents)
        let residentCards = h.engine.snapshot.cards
        XCTAssertEqual(Set(residentCards.flatMap(\.messages).map(\.id)), Set(residents.map(\.id)))
        XCTAssertEqual(h.engine.visibleHighPriorityCount, 0)
        for card in residentCards { h.engine.togglePin(cardId: card.id) }
        h.coordinator.selectDisplayMode(.banner)
        let matching = add(131, room: 101, title: "Room 101", body: "@Example merged update", priority: .mention, offset: 1)
        let newest = add(132, room: 41, title: "Waiting", body: "Latest DM", offset: 5)
        _ = add(133, room: 41, title: "Waiting", body: "Older DM delivered late", offset: 2)
        let read = add(134, room: 42, title: "Read", body: "Read this", offset: 3, owner: 1)
        let hidden = add(135, room: 43, title: "Hidden", body: "Hide this", offset: 4)

        h.coordinator.selectDisplayMode(.dedicatedBoard)
        XCTAssertEqual(Set(h.engine.snapshot.cards.map(\.id)), Set(residentCards.map(\.id)))
        XCTAssertEqual(h.engine.visibleStatusCount, 30)
        XCTAssertEqual(h.engine.visibleHighPriorityCount, 1)
        let merged = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == "101" })
        XCTAssertEqual(merged.messages.first?.id, matching.id)
        func state() -> QuickControlState { h.coordinator.buildQuickControlState(displays: [h.display]) }
        let initial = state()
        XCTAssertEqual(h.engine.totalHighPriorityRoomCount, 4)
        XCTAssertEqual(Set(initial.highPriorityItems.map(\.id)), [merged.id, newest.id, read.id, hidden.id])

        h.engine.markRoomsRead([RoomReadReceipt(channelId: "42", through: 134)], tenantHost: nil, accountGeneration: 1)
        h.engine.muteRoom(uiRoomRuleTarget("43"))
        let afterRemoval = state()
        XCTAssertEqual(h.engine.totalHighPriorityRoomCount, 2)
        XCTAssertEqual(Set(afterRemoval.highPriorityItems.map(\.id)), [merged.id, newest.id])

        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }
        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: afterRemoval,
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        let labels = allSubviews(in: try XCTUnwrap(panel.contentView)).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("중요 알림 바로 이동 · 대화방 2개"))
        if let index = afterRemoval.highPriorityItems.firstIndex(where: { $0.id == newest.id }) {
            XCTAssertEqual(panel.highPriorityRowLabelsListForTesting[index], "Waiting — Latest DM")
            panel.simulateHighPriorityTapForTesting(index: index)
        }
        XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/41"])
        XCTAssertEqual(state().highPriorityItems.map(\.id), [merged.id])

        h.coordinator.selectDisplayMode(.banner)
        _ = add(136, room: 44, title: "Next", body: "@Example waiting update", priority: .mention, offset: 6)
        let lowerPriority = add(137, room: 45, title: "DM", body: "Later DM", offset: 7)
        h.coordinator.selectDisplayMode(.dedicatedBoard)
        h.coordinator.handleHotKeyAction(.openTopPriorityRoom)
        XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/41", "/messenger/channel/44"])
        XCTAssertEqual(Set(state().highPriorityItems.map(\.id)), [merged.id, lowerPriority.id])
    }

    func testImportantRoomCountIsNotLimitedToJumpCandidates() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, enableGlobalHotKeys: false
        ))
        defer { h.overlay.stop() }
        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }

        func message(_ receipt: Int, room: Int) -> DoorayNotification {
            DoorayNotification(
                title: "Room \(room)", subtitle: nil,
                body: "Message \(receipt)", priority: .dm,
                deliveredDate: h.clock.now().addingTimeInterval(Double(receipt)),
                isTest: false, channelId: "\(room)", channelSeq: Int64(receipt)
            )
        }

        func addMessage(_ receipt: Int, room: Int) {
            h.roomFeed.deliver([message(receipt, room: room)])
        }

        func checkRoomLabels(total: Int, file: StaticString = #filePath, line: UInt = #line) throws {
            panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
            let root = try XCTUnwrap(panel.contentView, file: file, line: line)
            let labels = allSubviews(in: root).compactMap { ($0 as? NSTextField)?.stringValue }
            XCTAssertEqual(labels.first { $0.hasPrefix("중요 알림 바로 이동 · 대화방 ") },
                           "중요 알림 바로 이동 · 대화방 \(total)개", file: file, line: line)
            XCTAssertEqual(labels.first { $0.hasPrefix("대화방 ") && $0.hasSuffix("개 더") },
                           "대화방 \(total - 3)개 더", file: file, line: line)
            XCTAssertEqual(panel.highPriorityRowLabelsListForTesting.count, 3, file: file, line: line)
        }

        h.connection.report(.connected)
        h.roomFeed.deliver((1...8).map { message($0, room: $0) })
        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: h.coordinator.buildQuickControlState(displays: [h.display]),
            visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        )
        try checkRoomLabels(total: 8)

        addMessage(9, room: 8)
        try checkRoomLabels(total: 8)

        addMessage(10, room: 9)
        XCTAssertEqual(h.engine.totalHighPriorityRoomCount, 9)
        try checkRoomLabels(total: 9)

        h.coordinator.selectDisplayMode(.banner)
        try checkRoomLabels(total: 9)

        addMessage(11, room: 9)
        try checkRoomLabels(total: 9)

        addMessage(12, room: 10)
        try checkRoomLabels(total: 10)
        XCTAssertEqual(h.engine.activeHighPriorityItems.count, 8)
    }

    func testPausedCatchUpNoticeDescribesEitherMaskWithoutRevealingTheSummary() {
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.settings.update {
            $0.privacyModeEnabled = false
            $0.hideFromScreenSharing = false
        }
        h.coordinator.togglePause()
        let room = "Example catch-up room"
        let item = DoorayNotification(
            title: room, subtitle: nil, body: "Example message",
            deliveredDate: h.clock.now(), isTest: false, channelId: "51", channelSeq: 11
        )
        h.roomFeed.deliver([item])
        let panel = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
        defer { panel.dismiss() }
        func labels(in view: NSView?) -> [String] {
            guard let view else { return [] }
            return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { labels(in: $0) }
        }
        func checkNotice(masked: Bool, file: StaticString = #filePath, line: UInt = #line) {
            let text = labels(in: panel.contentView)
            XCTAssertTrue(text.contains("일시정지 중 도착한 알림 1건"), file: file, line: line)
            XCTAssertEqual(text.contains("내용 가림"), masked, file: file, line: line)
            XCTAssertFalse(text.contains("프라이버시 모드 켜짐 — 내용 가림"), file: file, line: line)
            XCTAssertEqual(text.contains { $0.contains("주요: \(room)") }, !masked, file: file, line: line)
            if masked {
                XCTAssertFalse(text.contains { $0.contains(room) }, file: file, line: line)
            }
        }

        panel.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: h.coordinator.buildQuickControlState(displays: [h.display]),
            visibleFrameOverride: NSRect(displayRect: h.display.visibleFrame)
        )
        checkNotice(masked: false)

        h.coordinator.toggleHideFromScreenSharing()
        XCTAssertFalse(h.settings.load().privacyModeEnabled)
        panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
        checkNotice(masked: true)

        h.coordinator.togglePrivacyMode()
        h.coordinator.toggleHideFromScreenSharing()
        XCTAssertFalse(h.settings.load().hideFromScreenSharing)
        panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
        checkNotice(masked: true)

        h.coordinator.togglePrivacyMode()
        panel.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
        checkNotice(masked: false)
    }

    func testSharingProtectionMasksAlreadyVisibleContentWithoutChangingPrivacyPreference() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        defer { h.overlay.stop() }
        let item = DoorayNotification(title: "Room", subtitle: nil, body: "Private text",
                                      deliveredDate: h.clock.now(), isTest: false, channelId: "51", channelSeq: 11)
        h.roomFeed.deliver([item])
        let panel = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(panel.bodyTextForTesting, item.cleanBody)
        h.coordinator.toggleHideFromScreenSharing()
        XCTAssertFalse(h.settings.load().privacyModeEnabled)
        XCTAssertEqual(panel.sharingType, .none)
        XCTAssertFalse(panel.bodyTextForTesting?.contains(item.cleanBody) == true)
        h.coordinator.toggleHideFromScreenSharing()
        XCTAssertEqual(panel.bodyTextForTesting, item.cleanBody)
        h.coordinator.togglePrivacyMode()
        h.coordinator.toggleHideFromScreenSharing()
        h.coordinator.toggleHideFromScreenSharing()
        XCTAssertFalse(panel.bodyTextForTesting?.contains(item.cleanBody) == true)
    }

    func testConfirmingThreadUpdatesOpenBannerWithoutDeliveringItAgain() throws {
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1
        ))
        defer { h.overlay.stop() }
        let thread = ThreadIdentity(channelId: "th-operations", parentRoom: "개발팀", topic: "운영")
        let title = "개발팀 | 운영"
        let message = NotificationClassifier.makeNotification(
            title: title,
            subtitle: nil,
            body: "배포 확인",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: thread.channelId,
            rule: MentionRule(), explicitSender: "개발자", channelSeq: 810
        )
        h.roomFeed.deliver([message])
        let banner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(banner.titleTextForTesting, title)
        XCTAssertFalse(banner.isThreadBadgeVisibleForTesting)

        h.threadReplyWatcher.onThreadsConfirmed?([thread], nil, nil)
        XCTAssertEqual(h.overlay.activeBannerCount, 1)
        XCTAssertTrue(h.overlay.activeBannerPanelsForTesting.first === banner)
        XCTAssertEqual(banner.notification.id, message.id)
        XCTAssertTrue(banner.isThreadBadgeVisibleForTesting)
        XCTAssertEqual(banner.titleTextForTesting, thread.parentRoom)
        XCTAssertTrue(banner.subtitleTextForTesting?.contains(thread.topic) ?? false)
        let recent = h.coordinator.recentNotificationMenuItems()
        XCTAssertEqual(recent.map(\.id), [message.id])
        XCTAssertEqual(recent.first?.thread, thread)
    }

    func testPipeTitleStaysLiteralUntilConfirmedThreadClosesOnParentMute() throws {
        let thread = ThreadIdentity(channelId: "811", parentChannelId: "810", parentRoom: "개발팀", topic: "운영")
        let title = "개발팀 | 운영"
        let h = makeHarness(initialSettings: SettingsSnapshot(
            displayMode: .banner,
            hiddenChannelIds: [uiRoomRuleKey("810")],
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1
        ))
        defer { h.overlay.stop() }
        let message = NotificationClassifier.makeNotification(
            title: title,
            subtitle: nil,
            body: "배포 확인",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: thread.channelId,
            rule: MentionRule(), explicitSender: "개발자", channelSeq: 811
        ).withUIRoomRuleAccount()
        h.roomFeed.deliver([message])
        let banner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(banner.titleTextForTesting, title)
        XCTAssertFalse(banner.isThreadBadgeVisibleForTesting)

        h.coordinator.togglePrivacyMode()
        let protectedBanner = try XCTUnwrap(h.overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(protectedBanner.titleTextForTesting, title)
        XCTAssertFalse(protectedBanner.isThreadBadgeVisibleForTesting)
        XCTAssertTrue(DefaultBannerPresenter.accessibilitySummary(for: message, privacyModeEnabled: true).contains(title))

        h.threadReplyWatcher.onThreadsConfirmed?([thread], nil, nil)
        XCTAssertEqual(h.overlay.activeBannerCount, 0)
        XCTAssertFalse(h.coordinator.recentNotificationMenuItems().contains { $0.id == message.id })
    }

    func testTrackedBotTickerActionsRejectReplacedLinksAndRemovedRows() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let h = makeHarness()
        defer { h.overlay.stop() }
        h.settings.update { $0.useDeepLinkOnCardClick = true }
        h.workspace.motionInput = AccessibilityMotionInput(reduceMotion: true)
        let oldURL = try XCTUnwrap(URL(string: "https://example.invalid/old"))
        let newURL = try XCTUnwrap(URL(string: "https://example.invalid/new"))
        let human = DoorayNotification(
            title: "Example Room", subtitle: nil, body: "Example message",
            priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "101", channelSeq: 1
        )
        var bot = DoorayNotification(
            title: "Example Alerts", subtitle: nil, body: "Status changed",
            sender: "Example Bot", priority: .bot, deliveredDate: h.clock.now(), isTest: false, channelId: "102",
            attachment: NotificationAttachment(title: "Report", text: nil, titleLink: oldURL.absoluteString, colorHex: nil), channelSeq: 2
        )
        bot.roomReadAccountGeneration = 1
        h.roomDirectory.routingAccountGeneration = 1
        h.roomFeed.deliver([human, bot])
        let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
        let ticker = try XCTUnwrap(panel.botTickerViewForTesting)

        @MainActor func rowActions(in menu: NSMenu) throws -> NSMenu {
            let manage = try XCTUnwrap(menu.items.first { $0.title.hasPrefix("개별 관리") }?.submenu)
            return try XCTUnwrap(manage.items.first?.submenu)
        }

        @MainActor func send(_ item: NSMenuItem) throws {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }

        let exercise: @MainActor (NSMenu) throws -> Void = { menu in
            let openRoom = try XCTUnwrap(menu.items.first)
            let row = try rowActions(in: menu)
            let link = try XCTUnwrap(row.item(withTitle: "첨부 링크 열기"))
            let copiedLink = try XCTUnwrap(link.copy() as? NSMenuItem)
            let dismiss = try XCTUnwrap(row.item(withTitle: "이 알림 닫기"))
            let pin = try XCTUnwrap(row.item(withTitle: "상단 고정"))

            try send(openRoom)
            XCTAssertEqual(h.workspace.openedURLs.map(\.path), ["/messenger/channel/102"])
            try send(link)
            try send(copiedLink)
            XCTAssertEqual(h.workspace.openedURLs.suffix(2), [oldURL, oldURL])
            XCTAssertEqual(h.workspace.openedURLs.count, 3)

            let replacement = h.engine.applyAttachment(
                notificationId: bot.id, channelId: bot.channelId,
                attachment: NotificationAttachment(title: "Report", text: nil, titleLink: newURL.absoluteString, colorHex: nil)
            )
            XCTAssertTrue(replacement.applied)
            h.coordinator.applyEffects(replacement.effects)
            let liveCard = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == bot.channelId })
            let freshRow = try rowActions(in: panel.botTickerMenuForTesting(for: [liveCard]))
            let freshLink = try XCTUnwrap(freshRow.item(withTitle: "첨부 링크 열기"))

            try send(link)
            try send(copiedLink)
            XCTAssertEqual(h.workspace.openedURLs.count, 3, "A retained or copied item must not open the replaced URL")
            let beforeFresh = h.workspace.openedURLs.count
            try send(freshLink)
            XCTAssertEqual(h.workspace.openedURLs.count, beforeFresh + 1)
            XCTAssertEqual(h.workspace.openedURLs.last, newURL)

            h.roomDirectory.onRoomsRead?([RoomReadReceipt(channelId: "102", through: 2)], nil, 1, false)
            XCTAssertEqual(h.engine.snapshot.cards.map(\.channelId), ["101"])
            let beforeRemoved = h.workspace.openedURLs.count
            try send(freshLink)
            try send(openRoom)
            try send(dismiss)
            XCTAssertEqual(h.workspace.openedURLs.count, beforeRemoved, "No link or room opens for a removed row")
            XCTAssertEqual(h.workspace.activateCount, 0)
            XCTAssertFalse(panel.isUndoToastVisibleForTesting, "The removed row was not dismissed again")

            let nextBot = DoorayNotification(
                title: bot.title, subtitle: nil, body: "New status",
                sender: bot.sender, priority: .bot, deliveredDate: h.clock.now(), isTest: false, channelId: "103", channelSeq: 3
            )
            h.roomFeed.deliver([nextBot])
            let nextCard = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == nextBot.channelId })
            XCTAssertNotEqual(nextCard.id, liveCard.id)
            try send(pin)
            XCTAssertEqual(h.engine.snapshot.cards.first { $0.id == nextCard.id }?.isPinned, false)
            let nextRow = try rowActions(in: panel.botTickerMenuForTesting(for: [nextCard]))
            try send(XCTUnwrap(nextRow.item(withTitle: "상단 고정")))
            XCTAssertEqual(h.engine.snapshot.cards.first { $0.id == nextCard.id }?.isPinned, true)
        }

        @MainActor final class Tracking {
            var ran = false
            var menu: NSMenu?
            var timer: Timer?
            let exercise: @MainActor (NSMenu) throws -> Void

            init(exercise: @escaping @MainActor (NSMenu) throws -> Void) {
                self.exercise = exercise
            }
        }
        let tracking = Tracking(exercise: exercise)
        let observer = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
        ) { note in
            nonisolated(unsafe) let tracked = note.object as? NSMenu
            MainActor.assumeIsolated {
                guard let menu = tracked, tracking.timer == nil else { return }
                tracking.menu = menu
                let timer = Timer(timeInterval: 0, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let menu = tracking.menu else { return }
                        defer { menu.cancelTrackingWithoutAnimation() }
                        XCTAssertEqual(RunLoop.current.currentMode, .eventTracking)
                        tracking.ran = true
                        do { try tracking.exercise(menu) } catch { XCTFail("Ticker action fixture failed: \(error)") }
                    }
                }
                tracking.timer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        defer {
            tracking.timer?.invalidate()
            NotificationCenter.default.removeObserver(observer)
        }
        XCTAssertTrue(ticker.accessibilityPerformPress())
        XCTAssertTrue(tracking.ran)
    }

    func testPrivacyCommandClosesTrackedBoardContentMenus() throws {
        try assertMaskClosesTrackedBoardContentMenus(sharing: false)
    }

    func testSharingProtectionClosesTrackedBoardContentMenus() throws {
        try assertMaskClosesTrackedBoardContentMenus(sharing: true)
    }

    private func assertMaskClosesTrackedBoardContentMenus(sharing: Bool) throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for surface in ["board snoozed", "bot ticker", "quick control snoozed"] {
            let isTicker = surface == "bot ticker"
            let h = makeHarness()
            defer { h.overlay.stop() }
            let thread = ThreadIdentity(channelId: "102", parentRoom: "Example Parent", topic: "Example Private Topic")
            let human = DoorayNotification(
                title: "Example Room", subtitle: nil, body: "Example message",
                priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "101", channelSeq: 101
            )
            let message = DoorayNotification(
                title: "Example Parent | Example Private Topic", subtitle: nil, body: "Example private snippet",
                priority: isTicker ? .bot : .group, deliveredDate: h.clock.now(), isTest: false,
                channelId: "102", thread: thread, channelSeq: 102
            )
            h.roomFeed.deliver([human, message])
            if !isTicker {
                let card = try XCTUnwrap(h.engine.snapshot.cards.first { $0.channelId == "102" })
                h.coordinator.applyEffects(h.engine.snoozeCard(cardId: card.id, duration: 1800))
            }
            let panel = try XCTUnwrap(h.overlay.boardPanelForTesting)
            panel.contentView?.layoutSubtreeIfNeeded()
            let quick: QuickControlPanel?
            let press: () throws -> Bool
            if surface == "quick control snoozed" {
                let control = QuickControlPanel(callbacks: h.coordinator.buildQuickControlCallbacks())
                quick = control
                let state = h.coordinator.buildQuickControlState(displays: [h.display])
                control.show(
                    anchoredTo: NSRect(x: -4500, y: -4500, width: 32, height: 24), state: state,
                    visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
                )
                press = {
                    let content = try XCTUnwrap(control.contentView)
                    content.layoutSubtreeIfNeeded()
                    let button = try XCTUnwrap(self.allSubviews(in: content).compactMap { $0 as? PillActionButton }
                        .first { $0.toolTip == "보류 중인 카드 목록 열기" })
                    return button.accessibilityPerformPress()
                }
            } else if !isTicker {
                quick = nil
                let pill = try XCTUnwrap(allSubviews(in: panel.headerViewForTesting)
                    .compactMap { $0 as? ClickablePillView }
                    .first { $0.accessibilityLabel()?.contains("보류") == true && !$0.isHidden })
                press = { pill.accessibilityPerformPress() }
            } else {
                quick = nil
                let ticker = try XCTUnwrap(panel.botTickerViewForTesting)
                press = { ticker.accessibilityPerformPress() }
            }
            defer { quick?.dismiss() }
            if let quick {
                // Match AppDelegate's status refresh → visible control update boundary.
                h.coordinator.onStatusIconNeedsUpdate = { [weak quick] in
                    guard quick?.isVisible == true else { return }
                    quick?.update(state: h.coordinator.buildQuickControlState(displays: [h.display]))
                }
            }
            defer { h.coordinator.onStatusIconNeedsUpdate = nil }

            let center = NotificationCenter()
            let command = Notification.Name("SyntheticContentMaskCommand")
            let commandObserver = center.addObserver(forName: command, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    if sharing {
                        h.coordinator.toggleHideFromScreenSharing()
                    } else {
                        h.coordinator.handleRemoteCommand("privacy:on")
                    }
                }
            }
            defer { center.removeObserver(commandObserver) }
            @MainActor final class Tracking {
                var menu: NSMenu?
                var childMenus: [NSMenu] = []
                var deliveryTimer: Timer?
                var requiredCleanup = false
                var delivered = false
                var reopening = false
                var ended = false
            }
            let tracking = Tracking()
            let end = NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main
            ) { note in
                nonisolated(unsafe) let tracked = note.object as? NSMenu
                MainActor.assumeIsolated {
                    if let tracked, tracked === tracking.menu {
                        tracking.ended = true
                    }
                }
            }
            defer { NotificationCenter.default.removeObserver(end) }
            let begin = NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main
            ) { note in
                // The observer is delivered on the main queue; the menu is only used there.
                nonisolated(unsafe) let tracked = note.object as? NSMenu
                MainActor.assumeIsolated {
                    guard let menu = tracked, tracking.menu == nil else { return }
                    tracking.menu = menu
                    tracking.childMenus = menu.items.compactMap(\.submenu)
                    let titles = menu.items.flatMap { [$0.title] + ($0.submenu?.items.map(\.title) ?? []) }
                    XCTAssertEqual(titles.contains { $0.contains(thread.topic) }, !tracking.reopening, surface)
                    if isTicker {
                        XCTAssertEqual(titles.contains { $0.contains("Example private snippet") }, !tracking.reopening)
                    }
                    let delivery = Timer(timeInterval: 0, repeats: false) { _ in
                        MainActor.assumeIsolated {
                            XCTAssertEqual(RunLoop.current.currentMode, .eventTracking)
                            if tracking.reopening {
                                tracking.menu?.cancelTracking()
                                return
                            }
                            center.post(name: command, object: nil)
                            let settings = h.settings.load()
                            tracking.delivered = settings.privacyModeEnabled == !sharing && settings.hideFromScreenSharing == sharing
                            let remainingCount = tracking.menu?.numberOfItems
                            XCTAssertEqual(remainingCount, 0, "\(surface) must withdraw the tracked content synchronously")
                            XCTAssertTrue(
                                tracking.childMenus.allSatisfy { $0.numberOfItems == 0 },
                                "\(surface) must withdraw submenu content too"
                            )
                            if remainingCount != 0 {
                                // Rescue only a failed withdrawal, not AppKit's deferred
                                // tracking end after a successful cancellation request.
                                tracking.requiredCleanup = true
                                tracking.menu?.cancelTracking()
                            }
                        }
                    }
                    tracking.deliveryTimer = delivery
                    RunLoop.main.add(delivery, forMode: .common)
                }
            }
            defer {
                tracking.deliveryTimer?.invalidate()
                NotificationCenter.default.removeObserver(begin)
            }
            XCTAssertTrue(try press(), surface)
            XCTAssertNotNil(tracking.menu, surface)
            XCTAssertTrue(tracking.delivered, "Mask command did not reach the coordinator during \(surface) menu tracking")
            XCTAssertFalse(tracking.requiredCleanup, "\(surface) menu kept tracking after notification content was masked")
            XCTAssertTrue(tracking.ended, "\(surface) tracking must end after withdrawal")

            tracking.reopening = true
            tracking.ended = false
            tracking.menu = nil
            XCTAssertTrue(try press(), surface)
            let maskedMenu = try XCTUnwrap(tracking.menu)
            XCTAssertTrue(tracking.ended, "\(surface) reopened menu stopped tracking")
            maskedMenu.performActionForItem(at: 0)
            if isTicker {
                XCTAssertEqual(h.workspace.activateCount + h.workspace.openedURLs.count, 1)
            } else {
                XCTAssertTrue(h.engine.snapshot.snoozedCards.isEmpty)
                XCTAssertTrue(h.engine.snapshot.cards.contains { $0.channelId == "102" })
            }
        }
    }

    func testStatusMenuPrivacySelectionHonorsItsLabelAfterRemoteChange() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.StatusMenuTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        settings.save(SettingsSnapshot(privacyModeEnabled: false))
        // Do not start the application, its observers or its watchers.
        let delegate = AppDelegate(settingsStore: settings)
        let menu = NSMenu()
        delegate.menuWillOpen(menu)
        let enable = try XCTUnwrap(menu.items.first { $0.title == "프라이버시 모드 켜기" })
        delegate.sessionCoordinator.handleRemoteCommand("privacy:on")
        XCTAssertTrue(settings.load().privacyModeEnabled)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(enable.action), to: enable.target, from: enable))
        XCTAssertTrue(settings.load().privacyModeEnabled, "A still-open Turn On item must not turn privacy off")

        delegate.menuWillOpen(menu)
        let disable = try XCTUnwrap(menu.items.first { $0.title == "프라이버시 모드 끄기" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(disable.action), to: disable.target, from: disable))
        XCTAssertFalse(settings.load().privacyModeEnabled)
        delegate.menuWillOpen(menu)
        let freshEnable = try XCTUnwrap(menu.items.first { $0.title == "프라이버시 모드 켜기" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(freshEnable.action), to: freshEnable.target, from: freshEnable))
        XCTAssertTrue(settings.load().privacyModeEnabled)
    }

    func testStatusMenuResumeDoesNotPauseAfterTimerExpires() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let deadline = now.addingTimeInterval(60)
        let clock = FixedClock(now)
        try withIsolatedStatusMenu(settings: SettingsSnapshot(pausedUntil: deadline), clock: clock) { delegate, menu in
            let resume = try statusMenuItem("일시정지 해제", in: menu)
            clock.current = deadline
            XCTAssertFalse(delegate.settingsStore.load().isEffectivelyPaused(at: clock.now(), calendar: delegate.calendar.calendar))
            try sendStatusMenuAction(resume)
            XCTAssertFalse(delegate.settingsStore.load().isPaused, "An expired Resume item must not start a manual pause")
            XCTAssertNil(delegate.settingsStore.load().pausedUntil)

            delegate.sessionCoordinator.pause(minutes: 1)
            delegate.menuWillOpen(menu)
            try sendStatusMenuAction(statusMenuItem("일시정지 해제", in: menu))
            XCTAssertNil(delegate.settingsStore.load().pausedUntil, "Resume must still clear a live timer")
            XCTAssertFalse(delegate.settingsStore.load().isPaused)

            delegate.menuWillOpen(menu)
            let pause = try statusMenuItem("알림 일시정지", in: menu)
            delegate.sessionCoordinator.handleRemoteCommand("pause")
            try sendStatusMenuAction(pause)
            XCTAssertTrue(delegate.settingsStore.load().isPaused, "A retained Pause item must not resume notifications")

            delegate.sessionCoordinator.handleRemoteCommand("pause")
            delegate.sessionCoordinator.handleHotKeyAction(.togglePause)
            XCTAssertFalse(delegate.settingsStore.load().isPaused)
            delegate.sessionCoordinator.handleHotKeyAction(.togglePause)
            XCTAssertTrue(delegate.settingsStore.load().isPaused)
        }
    }

    func testStatusMenuHideAndShowKeepTheirDirectionAfterRemoteChange() throws {
        try withIsolatedStatusMenu(settings: SettingsSnapshot(displayMode: .dedicatedBoard)) { delegate, menu in
            let hide = try statusMenuItem("보드 숨기기", in: menu)
            delegate.sessionCoordinator.handleRemoteCommand("hide")
            XCTAssertTrue(delegate.engine.snapshot.isBoardHidden)
            try sendStatusMenuAction(hide)
            XCTAssertTrue(delegate.engine.snapshot.isBoardHidden, "A retained Hide item must not reveal the board")

            delegate.sessionCoordinator.handleRemoteCommand("hide")
            delegate.menuWillOpen(menu)
            let show = try statusMenuItem("보드 다시 보기", in: menu)
            delegate.sessionCoordinator.handleRemoteCommand("show")
            XCTAssertFalse(delegate.engine.snapshot.isBoardHidden)
            try sendStatusMenuAction(show)
            XCTAssertFalse(delegate.engine.snapshot.isBoardHidden, "A retained Show item must not hide the board")

            delegate.sessionCoordinator.handleRemoteCommand("show")
            delegate.menuWillOpen(menu)
            try sendStatusMenuAction(statusMenuItem("보드 숨기기", in: menu))
            XCTAssertTrue(delegate.settingsStore.load().isBoardHidden)
            XCTAssertTrue(delegate.engine.snapshot.isBoardHidden)
            delegate.menuWillOpen(menu)
            try sendStatusMenuAction(statusMenuItem("보드 다시 보기", in: menu))
            XCTAssertFalse(delegate.settingsStore.load().isBoardHidden)
            XCTAssertFalse(delegate.engine.snapshot.isBoardHidden)

            delegate.sessionCoordinator.handleHotKeyAction(.toggleHideBoard)
            XCTAssertTrue(delegate.engine.snapshot.isBoardHidden)
            delegate.sessionCoordinator.handleHotKeyAction(.toggleHideBoard)
            XCTAssertFalse(delegate.engine.snapshot.isBoardHidden)
        }
    }

    func testReplayLatestControlsTrackBannerTargetsWithoutDisablingExplicitReplay() throws {
        let frame = NSRect(x: -5000, y: -5000, width: 1280, height: 800)
        let rect = DisplayRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen", frame: rect, visibleFrame: rect, isPrimary: true)
        let initial = SettingsSnapshot(displayMode: .banner, toastDuration: 0, enableOnDeviceSummary: false)
        try withIsolatedStatusMenu(settings: initial, displays: [display]) { delegate, menu in
            defer { delegate.overlayCoordinator.stop() }
            let coordinator = delegate.sessionCoordinator
            let panel = QuickControlPanel(
                callbacks: coordinator.buildQuickControlCallbacks(),
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
            )
            defer { panel.dismiss() }
            @MainActor func state() -> QuickControlState { replayControlState(for: delegate, display: display) }
            panel.show(
                anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24),
                state: state(), visibleFrameOverride: frame
            )
            @MainActor func checkControls(enabled: Bool, _ phase: String) throws -> (NSMenuItem, PillActionButton) {
                delegate.menuWillOpen(menu)
                panel.update(state: state())
                let item = try statusMenuItem("최근 알림 다시 보기", in: menu)
                let content = try XCTUnwrap(panel.contentView)
                let button = try XCTUnwrap(allSubviews(in: content).compactMap { $0 as? PillActionButton }.first {
                    $0.accessibilityLabel()?.hasPrefix("다시 보기") == true
                })
                XCTAssertEqual(item.isEnabled, enabled, "Status menu: \(phase)")
                XCTAssertEqual(button.isAccessibilityEnabled(), enabled, "Quick Control: \(phase)")
                return (item, button)
            }

            _ = try checkControls(enabled: false, "empty history")
            coordinator.sendTestToast()
            let id = try XCTUnwrap(delegate.engine.snapshot.recentNotifications.first?.id)
            XCTAssertEqual(delegate.overlayCoordinator.activeBannerPanelsForTesting.map(\.notification.id), [id])
            _ = try checkControls(enabled: false, "presented banner")

            coordinator.setBannerStackHidden(true)
            XCTAssertTrue(delegate.engine.snapshot.isBannerStackHidden)
            XCTAssertEqual(delegate.overlayCoordinator.activeBannerCount, 0)
            let (_, hiddenButton) = try checkControls(enabled: false, "hidden resident banner")
            XCTAssertFalse(hiddenButton.accessibilityPerformPress())
            panel.simulateRecentDrawerToggleForTesting()
            XCTAssertTrue(panel.isRecentDrawerExpandedForTesting)
            panel.simulateRecentRowTapForTesting(index: 0)
            XCTAssertFalse(delegate.engine.snapshot.isBannerStackHidden)
            XCTAssertEqual(delegate.overlayCoordinator.activeBannerPanelsForTesting.map(\.notification.id), [id])
            _ = try checkControls(enabled: false, "explicitly replayed banner")
            panel.simulateRecentDrawerToggleForTesting()

            coordinator.dismissVisible()
            XCTAssertEqual(delegate.overlayCoordinator.activeBannerCount, 0)
            let (_, dismissedButton) = try checkControls(enabled: true, "dismissed banner")
            XCTAssertTrue(dismissedButton.accessibilityPerformPress())
            XCTAssertEqual(delegate.overlayCoordinator.activeBannerPanelsForTesting.map(\.notification.id), [id])
            _ = try checkControls(enabled: false, "replayed from Quick Control")

            coordinator.dismissVisible()
            let (dismissedItem, _) = try checkControls(enabled: true, "dismissed again")
            try sendStatusMenuAction(dismissedItem)
            XCTAssertEqual(delegate.overlayCoordinator.activeBannerPanelsForTesting.map(\.notification.id), [id])
            _ = try checkControls(enabled: false, "replayed from status menu")

            coordinator.dismissVisible()
            coordinator.handleScreenLocked()
            XCTAssertEqual(delegate.engine.snapshot.recentNotifications.map(\.id), [id])
            _ = try checkControls(enabled: false, "dismissed banner while locked")
        }
    }

    func testBoardReplayLatestControlsKeepHistoryFallback() throws {
        let rect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen", frame: rect, visibleFrame: rect, isPrimary: true)
        let initial = SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: false)
        try withIsolatedStatusMenu(settings: initial, displays: [display]) { delegate, menu in
            defer { delegate.overlayCoordinator.stop() }
            let coordinator = delegate.sessionCoordinator
            coordinator.sendTestToast()
            let state = replayControlState(for: delegate, display: display)
            XCTAssertEqual(state.recentItems.map(\.isCurrentlyVisible), [true])
            XCTAssertEqual(delegate.engine.visibleCount, 1)
            delegate.menuWillOpen(menu)
            XCTAssertTrue(try statusMenuItem("최근 알림 다시 보기", in: menu).isEnabled)
            let panel = QuickControlPanel(callbacks: coordinator.buildQuickControlCallbacks())
            defer { panel.dismiss() }
            panel.show(
                anchoredTo: NSRect(x: -4000, y: -4240, width: 48, height: 24), state: state,
                visibleFrameOverride: NSRect(x: -5000, y: -5000, width: 1280, height: 800)
            )
            let content = try XCTUnwrap(panel.contentView)
            let button = try XCTUnwrap(allSubviews(in: content).compactMap { $0 as? PillActionButton }.first {
                $0.accessibilityLabel()?.hasPrefix("다시 보기") == true
            })
            XCTAssertTrue(button.isAccessibilityEnabled())
        }
    }

    private func replayControlState(for delegate: AppDelegate, display: DisplayDescriptor) -> QuickControlState {
        // Use the real receipt projection without querying system login-item state.
        QuickControlState(
            settings: delegate.settingsStore.load(), connectionStatus: delegate.engine.snapshot.connectionStatus,
            displays: [display], resolvedDisplay: display, targetDisplayName: display.name,
            highPriorityItems: [], recentItems: delegate.sessionCoordinator.recentNotificationMenuItems(),
            dismissedHistory: [], snoozedCards: [], roomRuleOptions: [], visibleCount: delegate.engine.visibleCount,
            hasPinnedCards: false, hasUnpinnedCards: false, isSummarizerAvailable: false,
            updateStatus: .idle, loginItemState: nil, appVersion: AppConstants.appVersion,
            now: delegate.clock.now(), calendar: delegate.calendar.calendar
        )
    }

    private func withIsolatedStatusMenu(
        settings initialSettings: SettingsSnapshot,
        clock: any ClockPort = SystemClock(),
        displays: [DisplayDescriptor] = [],
        check: (AppDelegate, NSMenu) throws -> Void
    ) throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.StatusMenuTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        settings.save(initialSettings)
        // Build the real menu without launching watchers or opening any board windows.
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(),
            clock: clock, displaysProvider: { displays }
        )
        let menu = NSMenu()
        menu.autoenablesItems = false
        delegate.menuWillOpen(menu)
        try check(delegate, menu)
    }

    private func statusMenuItem(_ title: String, in menu: NSMenu) throws -> NSMenuItem {
        try XCTUnwrap(menu.items.first { $0.title == title })
    }

    private func sendStatusMenuAction(_ item: NSMenuItem) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    // 2. Full-surface Privacy Mode & QuickControlPanel screen-sharing hiding contract
    func testFullSurfacePrivacyModeAndScreenSharingContract() {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let h = makeHarness(now: now)
        let parent = "개발팀 | 운영"
        let topic = "재시작 일정"
        let threadTitle = "\(parent) | \(topic)"
        let thread = ThreadIdentity(channelId: "42", parentRoom: parent, topic: topic)
        let secretSender = "김대외비"
        let secretBody = "비밀본문토큰_XYZ"
        let msg = DoorayNotification(
            title: threadTitle,
            subtitle: nil,
            body: secretBody,
            sender: secretSender,
            priority: .mention,
            deliveredDate: now,
            isTest: false,
            channelId: thread.channelId,
            attachment: NotificationAttachment(title: "비밀첨부제목", text: "비밀첨부본문", titleLink: nil, colorHex: nil),
            thread: thread, channelSeq: 101
        ).withUIRoomRuleAccount()
        let card = ChannelCard(channelId: thread.channelId, title: threadTitle, messages: [msg], isPinned: false)

        let cardVO = DefaultBoardPresenter.cardAccessibilitySummary(for: card, privacyModeEnabled: true)
        XCTAssertFalse(cardVO.contains(secretBody))
        XCTAssertFalse(cardVO.contains(secretSender))
        XCTAssertFalse(cardVO.contains(topic))
        XCTAssertTrue(cardVO.contains(parent))

        let bannerVO = DefaultBannerPresenter.accessibilitySummary(for: msg, privacyModeEnabled: true)
        XCTAssertFalse(bannerVO.contains(secretBody))
        XCTAssertFalse(bannerVO.contains(secretSender))
        XCTAssertFalse(bannerVO.contains(topic))
        XCTAssertTrue(bannerVO.contains(parent))

        var privSettings = h.settings.load()
        privSettings.privacyModeEnabled = true
        privSettings.hideFromScreenSharing = true

        let iconState = StatusIconPresenter.build(
            settings: privSettings,
            connectionStatus: .connected,
            visibleCount: 1,
            visibleHighPriorityCount: 1,
            pausedArrivalCount: 0,
            now: now,
            calendar: h.calendar.calendar,
            topUnreadTitles: [threadTitle]
        )
        XCTAssertFalse(iconState.tooltip.contains(topic))
        XCTAssertTrue(iconState.tooltip.contains("내용 가림"))

        let botTicker = BotTickerBarView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 38),
            botCards: [card],
            privacyModeEnabled: true,
            onActivate: { _ in },
            onDismissAll: {}
        )
        XCTAssertFalse(botTicker.summaryTextForTesting.contains(secretBody))
        XCTAssertFalse(botTicker.summaryTextForTesting.contains("비밀첨부제목"))
        XCTAssertFalse(botTicker.summaryTextForTesting.contains(topic))
        XCTAssertTrue(botTicker.summaryTextForTesting.contains(parent))
        XCTAssertTrue(botTicker.summaryTextForTesting.contains("내용 가림"))

        let header = BoardHeaderView(boardWidth: 1180, targetDisplayTitle: h.display.name)
        header.update(
            cards: [card],
            snoozedCards: [SnoozedCard(card: card, wakeAt: now.addingTimeInterval(1800))],
            connectionStatus: .connected,
            undoTitle: threadTitle,
            recallTitle: nil,
            settings: privSettings,
            targetDisplayTitle: h.display.name,
            boardWidth: 1180,
            now: now,
            calendar: h.calendar.calendar,
            undoThread: thread
        )
        XCTAssertEqual(header.undoToolTipForTesting, "'\(parent)' 되돌리기")
        let snoozeTitles = header.buildSnoozedMenuForTesting().items.map(\.title)
        XCTAssertEqual(snoozeTitles, ["\(parent) (10:30 복귀 · 지금 보기)"])

        let boardPanel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: privSettings,
            mentionMatcher: MentionHighlighter(),
            motionInputProvider: { AccessibilityMotionInput() },
            snoozeOptionsProvider: { [] },
            displaysProvider: { [h.display] },
            nowProvider: { now },
            calendar: h.calendar.calendar
        )
        boardPanel.update(
            snapshot: BoardSnapshot(
                cards: [card],
                snoozedCards: [],
                dismissedHistory: [card],
                connectionStatus: .connected,
                displayMode: .dedicatedBoard
            ),
            settings: privSettings
        )
        boardPanel.triggerCardActionForTesting(.mute, cardId: card.id)
        XCTAssertEqual(boardPanel.undoToastMessageForTesting, "'\(parent)' 숨김 처리했습니다")
        XCTAssertFalse(boardPanel.undoToastMessageForTesting.contains(topic))
        let botMenuText = boardPanel.botTickerMenuForTesting(for: [card]).items.map(\.title).joined(separator: "\n")
        XCTAssertFalse(botMenuText.contains(secretBody))
        XCTAssertFalse(botMenuText.contains(topic))
        XCTAssertTrue(botMenuText.contains(parent))

        let qcState = QuickControlState(
            settings: privSettings,
            connectionStatus: .connected,
            displays: [h.display],
            resolvedDisplay: h.display,
            targetDisplayName: h.display.name,
            highPriorityItems: [HighPriorityMenuItem(id: card.id, title: threadTitle, priority: .mention, snippet: secretBody, thread: thread)],
            recentItems: [RecentNotificationMenuItem(id: msg.id, title: threadTitle, sender: secretSender, snippet: secretBody, priority: .mention, deliveredDate: now, isCurrentlyVisible: true, thread: thread)],
            dismissedHistory: [card],
            snoozedCards: [],
            visibleCount: 1,
            pausedArrivalCount: 2,
            pausedCatchUpSummary: "비밀 요약 문구",
            hasPinnedCards: false,
            hasUnpinnedCards: true,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: h.calendar.calendar
        )
        let qc = QuickControlPanel(callbacks: QuickControlCallbacks())
        qc.show(anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24), state: qcState)
        XCTAssertEqual(qc.sharingType, .none)
        qc.simulateRecentDrawerToggleForTesting()
        XCTAssertFalse(qc.highPriorityRowLabelsListForTesting.joined(separator: "\n").contains(secretBody))
        XCTAssertFalse(qc.highPriorityRowLabelsListForTesting.joined(separator: "\n").contains(topic))
        XCTAssertFalse(qc.recentDrawerRowLabelsListForTesting.joined(separator: "\n").contains(secretBody))
        XCTAssertFalse(qc.recentDrawerRowLabelsListForTesting.joined(separator: "\n").contains(topic))
        XCTAssertEqual(qc.undoRecoveryButtonForTesting?.title, parent)

        privSettings.hideFromScreenSharing = false
        qc.update(state: QuickControlState(
            settings: privSettings,
            connectionStatus: .connected,
            displays: [h.display],
            resolvedDisplay: h.display,
            targetDisplayName: h.display.name,
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 0,
            pausedArrivalCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: h.calendar.calendar
        ))
        XCTAssertEqual(qc.sharingType, .readOnly)
        qc.dismiss()
    }

    func testQuickControlWithdrawsOnDisplayChangeAndSleep() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let domain = "DoorayBoard.QuickInput.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let display = monitor(1, "A", 0, 0, 1440, 900)
        let delegate = AppDelegate(
            settingsStore: UserDefaultsSettingsStore(defaults: defaults), logger: ConsoleLogger(),
            updater: FakeAppUpdater(), displaysProvider: { [display] }, workspace: FakeWorkspace(),
            loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        let session = delegate.sessionCoordinator
        session.wire()
        session.initializeScreenPresentation(isScreenLocked: false)
        var escape: (@MainActor () -> Void)?
        let panel = QuickControlPanel(callbacks: QuickControlCallbacks(), registerEscapeDismiss: { handler in
            escape = handler
            return { escape = nil }
        })
        delegate.quickControlPanel = panel
        defer { panel.dismiss(); delegate.overlayCoordinator.stop() }
        func open() {
            panel.show(anchoredTo: NSRect(x: -7800, y: -7200, width: 30, height: 30),
                       state: delegate.buildQuickControlState(), visibleFrameOverride: NSRect(displayRect: display.frame))
            XCTAssertTrue(panel.isVisible)
            XCTAssertFalse(panel.ignoresMouseEvents)
            XCTAssertNotNil(escape)
        }
        open()
        delegate.handleScreenParametersChanged()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertNil(escape)
        open()
        delegate.handleScreensSleeping()
        delegate.handleScreensSleeping()
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertNil(escape)
        delegate.openBoardSettingsMenu(from: NSView())
        XCTAssertFalse(panel.isVisible)
        delegate.handleScreensWaking()
        XCTAssertFalse(panel.isVisible)
        open()
        delegate.handleScreensWaking()
        XCTAssertFalse(panel.isVisible)
        XCTAssertNil(escape)
        open()
        try XCTUnwrap(escape)()
        XCTAssertFalse(panel.isVisible)
    }

    func testProductionQuickControlPanelLoopDrawerCapAndTileMouseUpGuard() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        var statusUpdateCount = 0
        let h = makeHarness(now: now)
        let coordinator = h.coordinator
        coordinator.onStatusIconNeedsUpdate = { statusUpdateCount += 1 }

        let qc = QuickControlPanel(
            callbacks: coordinator.buildQuickControlCallbacks(
                performAction: { [weak coordinator] action in
                    action()
                    _ = coordinator
                }
            )
        )
        qc.show(
            anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24),
            state: coordinator.buildQuickControlState(displays: [h.display])
        )
        defer { qc.dismiss() }

        qc.simulateTileTapForTesting(index: 0) // Pause
        XCTAssertTrue(h.settings.load().isPaused)
        qc.simulateTileTapForTesting(index: 1) // Visible board -> Hidden board
        XCTAssertTrue(h.settings.load().isBoardHidden)
        XCTAssertEqual(h.settings.load().displayMode, .dedicatedBoard)
        XCTAssertFalse(h.overlay.boardPanelForTesting?.isVisible ?? false)

        qc.update(state: coordinator.buildQuickControlState(displays: [h.display]))
        XCTAssertEqual(qc.toggleTileTitlesForTesting[1], "보드 숨김")
        XCTAssertEqual(qc.toggleTileSubtitlesForTesting[1], "다음: 배너 모드")
        qc.simulateTileTapForTesting(index: 1) // Hidden board -> Banner mode
        XCTAssertEqual(h.settings.load().displayMode, .banner)
        XCTAssertFalse(h.settings.load().isBoardHidden)

        qc.update(state: coordinator.buildQuickControlState(displays: [h.display]))
        XCTAssertEqual(qc.toggleTileTitlesForTesting[1], "배너 모드")
        XCTAssertEqual(qc.toggleTileSubtitlesForTesting[1], "다음: 보드 표시")
        qc.simulateTileTapForTesting(index: 1) // Banner mode -> Visible board
        XCTAssertEqual(h.settings.load().displayMode, .dedicatedBoard)
        XCTAssertFalse(h.settings.load().isBoardHidden)
        XCTAssertTrue(h.overlay.boardPanelForTesting?.isVisible ?? false)

        qc.simulateTileTapForTesting(index: 2) // Cycle filter -> humanOnly
        XCTAssertEqual(h.settings.load().filterMode, .humanOnly)
        XCTAssertGreaterThan(statusUpdateCount, 0)

        // Tile mouseUp without prior mouseDown must NOT fire onTap
        let pausedBeforeStrayUp = h.settings.load().isPaused
        if let tile = allSubviews(in: qc.contentView ?? NSView()).compactMap({ $0 as? QuickControlTile }).first,
           let win = tile.window {
            let winPt = tile.convert(NSPoint(x: 10, y: 10), to: nil)
            if let strayUp = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: winPt,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: win.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1
            ) {
                tile.mouseUp(with: strayUp)
                XCTAssertEqual(h.settings.load().isPaused, pausedBeforeStrayUp)
            }
        }

        // Recent drawer supports up to 20 items & splits thread title across priorities
        let recentItems: [RecentNotificationMenuItem] = (0..<25).map { idx in
            let title = idx == 0 ? "백엔드 | PR #99" : "일반방 \(idx)"
            return RecentNotificationMenuItem(
                id: UUID(),
                title: title,
                sender: "개발자\(idx)",
                snippet: "내용 \(idx)",
                priority: idx == 0 ? .mention : .group,
                deliveredDate: now.addingTimeInterval(-Double(idx * 30)),
                isCurrentlyVisible: true,
                thread: idx == 0 ? ThreadIdentity(channelId: "th-99", parentRoom: "백엔드", topic: "PR #99") : nil
            )
        }
        let state25 = QuickControlState(
            settings: h.settings.load(),
            connectionStatus: .connected,
            displays: [h.display],
            resolvedDisplay: h.display,
            targetDisplayName: h.display.name,
            highPriorityItems: [],
            recentItems: recentItems,
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 25,
            pausedArrivalCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: true,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: h.calendar.calendar
        )
        qc.update(state: state25)
        qc.simulateRecentDrawerToggleForTesting()
        XCTAssertEqual(qc.recentDrawerRowLabelsListForTesting.count, 20)
        XCTAssertTrue(qc.recentDrawerRowLabelsListForTesting.first?.contains("백엔드 · PR #99") ?? false)

        // Open the visible recent notification through the production-wired accessibility control.
        coordinator.resumePause()
        let activeMsg = NotificationClassifier.makeNotification(
            title: "활성대화방",
            subtitle: nil,
            body: "열어주세요",
            deliveredDate: now,
            isTest: false,
            channelId: "5501",
            rule: h.settings.load().mentionRule, channelSeq: 501
        )
        h.settings.update { $0.doorayMemberId = "123456"; $0.useDeepLinkOnCardClick = true }
        h.roomFeed.deliver([activeMsg])
        let openedBefore = h.workspace.openedURLs.count
        qc.update(state: coordinator.buildQuickControlState(displays: [h.display]))
        let visibleRow = try shortcutRow(in: qc, recent: true)
        XCTAssertTrue(visibleRow.accessibilityLabel()?.contains(activeMsg.title) == true)
        XCTAssertTrue(visibleRow.accessibilityPerformPress())
        XCTAssertEqual(h.workspace.openedURLs.count, openedBefore + 1)
        XCTAssertTrue(h.workspace.openedURLs.last?.absoluteString.contains("5501") ?? false)
    }

    func testSettingsMaskDuringModalControlAction() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)

        final class OffscreenStatusItem: NSStatusItem {
            private let offscreenButton: NSStatusBarButton
            override var button: NSStatusBarButton? { offscreenButton }

            @MainActor init(offscreenButton: NSStatusBarButton) {
                self.offscreenButton = offscreenButton
                super.init()
            }
        }

        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: frame, visibleFrame: frame, isPrimary: true)
        let domain = "DoorayBoard.ModalMaskTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = UserDefaultsSettingsStore(defaults: defaults)
        settings.save(SettingsSnapshot(displayMode: .dedicatedBoard, isBoardHidden: true))
        let delegate = AppDelegate(
            settingsStore: settings, logger: ConsoleLogger(), updater: FakeAppUpdater(), displaysProvider: { [display] },
            workspace: FakeWorkspace(), loginItemManager: FakeLoginItemManager(), summarizer: FakeMessageSummarizer()
        )
        let topic = "Example Modal Topic"
        let thread = ThreadIdentity(channelId: "42", parentRoom: "Example Parent", topic: topic)
        _ = delegate.engine.showBatch([DoorayNotification(
            title: "\(thread.parentRoom) | \(topic)", subtitle: nil, body: "Example reply",
            deliveredDate: delegate.clock.now(), isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 1
        ).withUIRoomRuleAccount()])
        delegate.statusItem = OffscreenStatusItem(offscreenButton: NSStatusBarButton(frame: .zero))
        delegate.sessionCoordinator.onStatusIconNeedsUpdate = { [weak delegate] in delegate?.updateStatusIcon() }
        let controller = SettingsWindowController(state: delegate.buildQuickControlState(), callbacks: SettingsWindowCallbacks())
        delegate.settingsWindowController = controller
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        let window = try XCTUnwrap(controller.window)
        window.setFrameOrigin(NSPoint(x: frame.x, y: frame.y))
        window.orderFrontRegardless()
        let containsTopic: @MainActor @Sendable () -> Bool = {
            self.allSubviews(in: page).contains { view in
                [view.toolTip, view.accessibilityLabel(), view.accessibilityHelp(),
                 view.accessibilityValue() as? String, (view as? NSTextField)?.stringValue]
                    .contains { $0?.contains(topic) == true }
            }
        }

        let prompt = NSPanel(
            contentRect: NSRect(x: frame.x + 600, y: frame.y, width: 160, height: 80),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        defer { prompt.orderOut(nil) }
        let center = NotificationCenter()
        let command = Notification.Name("SyntheticModalMaskCommand")
        @MainActor final class Delivery {
            var observedInModal = false
        }
        for sharing in [false, true] {
            XCTAssertTrue(containsTopic())
            let observation = center.addObserver(forName: command, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    if sharing {
                        delegate.sessionCoordinator.toggleHideFromScreenSharing()
                    } else {
                        delegate.sessionCoordinator.handleRemoteCommand("privacy:on")
                    }
                }
            }
            defer { center.removeObserver(observation) }
            let delivery = Delivery()
            let callbacks = delegate.buildQuickControlCallbacks(hostActions: ControlSurfaceHostActions(onPromptCustomDisplay: {
                let timer = Timer(timeInterval: 0, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        defer { NSApp.stopModal() }
                        XCTAssertTrue(NSApp.modalWindow === prompt)
                        center.post(name: command, object: nil)
                        delivery.observedInModal = true
                        XCTAssertEqual(settings.load().privacyModeEnabled, !sharing)
                        XCTAssertEqual(settings.load().hideFromScreenSharing, sharing)
                        XCTAssertFalse(containsTopic(), "Settings must mask before the modal returns (sharing: \(sharing))")
                    }
                }
                RunLoop.main.add(timer, forMode: .modalPanel)
                NSApp.runModal(for: prompt)
                timer.invalidate()
                prompt.orderOut(nil)
            }))
            callbacks.onPromptCustomDisplay()
            XCTAssertTrue(delivery.observedInModal)
            XCTAssertFalse(containsTopic(), "Settings must remain masked after the modal")
            if sharing {
                delegate.sessionCoordinator.toggleHideFromScreenSharing()
            } else {
                delegate.sessionCoordinator.handleRemoteCommand("privacy:off")
            }
        }
    }

    func testSettingsRecentRoomsMaskConfirmedThreadTopicInPrivacyMode() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let h = makeHarness()
        defer { h.overlay.stop() }
        let parent = "Room | Operations"
        let topic = "private topic"
        let title = "\(parent) | \(topic)"
        let thread = ThreadIdentity(channelId: "42", parentRoom: parent, topic: topic)
        let notification = DoorayNotification(
            title: title, subtitle: nil, body: "Example reply",
            deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 1
        ).withUIRoomRuleAccount()
        let secondTitle = "\(parent) | second topic"
        let secondThread = ThreadIdentity(channelId: "43", parentRoom: parent, topic: "second topic")
        let secondNotification = DoorayNotification(
            title: secondTitle, subtitle: nil, body: "Another reply",
            deliveredDate: h.clock.now(), isTest: false, channelId: secondThread.channelId, thread: secondThread, channelSeq: 2
        ).withUIRoomRuleAccount()
        h.roomFeed.deliver([notification, secondNotification])
        let refreshState = { h.coordinator.buildQuickControlState(displays: [h.display]) }
        let controller = SettingsWindowController(
            state: refreshState(), callbacks: h.coordinator.buildSettingsWindowCallbacks()
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)

        func visibleLabels() -> [String] {
            allSubviews(in: page).compactMap { ($0 as? NSTextField)?.stringValue }
        }
        func buttons(_ title: String) -> [NSButton] {
            allSubviews(in: page).compactMap { $0 as? NSButton }.filter { $0.title == title }
        }
        func assertTopicsAreNotExposed() {
            let exposed = allSubviews(in: page).filter { $0 !== controller.roomsSearchFieldForTesting }.flatMap { view in
                [view.toolTip, view.accessibilityLabel(), view.accessibilityHelp(),
                 view.accessibilityValue() as? String, (view as? NSTextField)?.stringValue]
                    .compactMap { $0 }
            }
            XCTAssertFalse(exposed.contains { $0.contains(topic) || $0.contains(secondThread.topic) })
        }

        XCTAssertTrue(visibleLabels().contains("\(title) (ID 42)"), "The recent thread row is present before masking")
        controller.setRoomsSearchQueryForTesting(topic)
        h.settings.update { $0.privacyModeEnabled = true }
        controller.refresh(state: refreshState())
        XCTAssertTrue(controller.roomsSearchFieldForTesting.stringValue.isEmpty)

        XCTAssertFalse(DefaultBannerPresenter.accessibilitySummary(
            for: notification, privacyModeEnabled: true
        ).contains(topic), "The banner masks the same confirmed thread topic")
        assertTopicsAreNotExposed()

        controller.setRoomsSearchQueryForTesting(topic)
        XCTAssertTrue(buttons("숨기기").isEmpty, "A private topic must not match a room row")
        controller.setRoomsSearchQueryForTesting("ID 42")
        try XCTUnwrap(buttons("VIP 지정").first).performClick(nil)
        XCTAssertEqual(h.settings.load().vipChannelIds, [uiRoomRuleKey("42")])
        controller.setRoomsSearchQueryForTesting("ID 43")
        try XCTUnwrap(buttons("숨기기").first).performClick(nil)
        XCTAssertEqual(h.settings.load().hiddenChannelIds, [uiRoomRuleKey("43")])
    }

    func testSettingsMasksStoredRulesAndRemovesAnUnlistedRoomByKey() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let expiry = now.addingTimeInterval(600)
        let h = makeHarness(now: now)
        defer { h.overlay.stop() }
        let title = "Room | private topic"
        let thread = ThreadIdentity(channelId: "100", parentRoom: "Room", topic: "private topic")
        h.roomFeed.deliver([DoorayNotification(
            title: title, subtitle: nil, body: "Example reply", deliveredDate: now,
            isTest: false, channelId: "100", thread: thread, channelSeq: 1
        ).withUIRoomRuleAccount()])
        let rules: Set<String> = [uiRoomRuleKey("100"), uiRoomRuleKey("101")]
        h.settings.update {
            $0.hiddenChannelIds = rules
            $0.mutedUntilByChannelId = [uiRoomRuleKey("100"): expiry, uiRoomRuleKey("101"): expiry]
            $0.vipChannelIds = rules
        }
        let refreshState = { h.coordinator.buildQuickControlState(displays: [h.display]) }
        let controller = SettingsWindowController(
            state: refreshState(), callbacks: h.coordinator.buildSettingsWindowCallbacks()
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        func buttons(_ title: String) -> [NSButton] {
            allSubviews(in: page).compactMap { $0 as? NSButton }.filter { $0.title == title }
        }

        XCTAssertTrue(controller.hiddenRoomRowTitlesForTesting.contains("\(title) (ID 100)"))
        h.settings.update { $0.privacyModeEnabled = true }
        controller.refresh(state: refreshState())
        let exposed = allSubviews(in: page).flatMap { view in
            [view.toolTip, view.accessibilityLabel(), view.accessibilityHelp(),
             view.accessibilityValue() as? String, (view as? NSTextField)?.stringValue].compactMap { $0 }
        }
        XCTAssertFalse(exposed.contains { $0.contains(thread.topic) })

        controller.setRoomsSearchQueryForTesting(thread.topic)
        for action in ["VIP 해제", "해제", "일시 해제"] {
            XCTAssertTrue(buttons(action).isEmpty, "Private topic matched action \(action)")
        }

        controller.setRoomsSearchQueryForTesting("ID 101")
        for action in ["VIP 해제", "해제", "일시 해제"] {
            XCTAssertEqual(buttons(action).count, 1)
            try XCTUnwrap(buttons(action).first).performClick(nil)
            controller.refresh(state: refreshState())
            XCTAssertTrue(buttons(action).isEmpty)
        }
        XCTAssertEqual(h.settings.load().vipChannelIds, [uiRoomRuleKey("100")])
        XCTAssertEqual(h.settings.load().hiddenChannelIds, [uiRoomRuleKey("100")])
        XCTAssertEqual(h.settings.load().mutedUntilByChannelId, [uiRoomRuleKey("100"): expiry])
    }

    // 4. Production-wired SettingsWindowController 4-tab E2E loop
    func testProductionSettingsWindowFourTabE2ELoop() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let h = makeHarness(
            now: now,
            initialSettings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                filterMode: .priorityAll,
                vipChannelIds: [uiRoomRuleKey("40")],
                privacyModeEnabled: false
            )
        )
        defer { h.overlay.stop() }
        for id in ["40", "41"] {
            h.roomFeed.deliver([DoorayNotification(
                title: "인프라팀", subtitle: nil, body: "Status changed", deliveredDate: now,
                isTest: false, channelId: id, channelSeq: 1
            ).withUIRoomRuleAccount()])
        }
        let settingsWC = SettingsWindowController(
            state: h.coordinator.buildQuickControlState(displays: [h.display]),
            callbacks: h.coordinator.buildSettingsWindowCallbacks()
        )
        defer { settingsWC.close() }
        XCTAssertEqual(settingsWC.tabViewForTesting.tabViewItems.count, 4)
        XCTAssertEqual(
            settingsWC.toolbarTabImagesForTesting["rooms"]?.tiffRepresentation,
            NSImage(systemSymbolName: "bell.slash.fill", accessibilityDescription: "숨긴 대화방")?.tiffRepresentation
        )

        settingsWC.selectTabForTesting(index: 1)
        settingsWC.privacyModeCheckboxForTesting.performClick(nil)
        XCTAssertTrue(h.settings.load().privacyModeEnabled)

        settingsWC.selectTabForTesting(index: 2)
        settingsWC.refresh(state: h.coordinator.buildQuickControlState(displays: [h.display]))
        settingsWC.setRoomsSearchQueryForTesting("ID 41")
        let roomsPage = try XCTUnwrap(settingsWC.tabViewForTesting.selectedTabViewItem?.view)
        let addVIP = try XCTUnwrap(allSubviews(in: roomsPage).compactMap { $0 as? NSButton }
            .first { $0.title == "VIP 지정" })
        addVIP.performClick(nil)
        XCTAssertEqual(h.settings.load().vipChannelIds, [uiRoomRuleKey("40"), uiRoomRuleKey("41")])

        settingsWC.selectTabForTesting(index: 0)
        settingsWC.setMutedKeywordsTextAndSaveForTesting("  QA봇 , , 테스트 ")
        XCTAssertEqual(h.settings.load().mutedKeywords, ["QA봇", "테스트"])
    }

    func testSettingsRevalidatesDirectoryOnlySelectionAndRefreshesWithoutACard() throws {
        let h = makeHarness()
        defer { h.overlay.stop() }
        let first = RoomRuleOption(
            key: RoomRuleTarget.accountKey("202", accountDiscriminator: String(repeating: "a", count: 64)),
            title: "Example room"
        )
        let second = RoomRuleOption(
            key: RoomRuleTarget.accountKey("202", accountDiscriminator: String(repeating: "b", count: 64)),
            title: first.title
        )
        h.roomDirectory.ruleRooms = [first]
        let controller = SettingsWindowController(
            state: h.coordinator.buildQuickControlState(displays: [h.display]),
            callbacks: h.coordinator.buildSettingsWindowCallbacks()
        )
        defer { controller.close() }
        controller.selectTabForTesting(index: 2)
        let page = try XCTUnwrap(controller.tabViewForTesting.selectedTabViewItem?.view)
        func vipButton(_ title: String) -> NSButton? {
            allSubviews(in: page).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        let staleButton = try XCTUnwrap(vipButton("VIP 지정"))
        h.roomDirectory.ruleRooms = [second]
        staleButton.performClick(nil)
        XCTAssertTrue(h.settings.load().vipChannelIds.isEmpty, "A stale selection cannot configure either account")

        h.coordinator.onStatusIconNeedsUpdate = {
            controller.refresh(state: h.coordinator.buildQuickControlState(displays: [h.display]))
        }
        defer { h.coordinator.onStatusIconNeedsUpdate = nil }
        controller.refresh(state: h.coordinator.buildQuickControlState(displays: [h.display]))
        try XCTUnwrap(vipButton("VIP 지정")).performClick(nil)
        XCTAssertEqual(h.settings.load().vipChannelIds, [second.key])
        XCTAssertNotNil(vipButton("VIP 해제"), "The settings list updates immediately even with no notification")
    }

    // 5. Card reuse dynamic title, cache key invalidation, banner thread badge, and accessibility contract
    func testCardReuseCacheInvalidationBannerThreadBadgeAndAccessibility() {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll)
        let cardId = UUID()
        let msgId = UUID()
        let oldMsg = DoorayNotification(
            id: msgId,
            title: "기존대화방",
            subtitle: nil,
            body: "초기 메시지",
            sender: "홍길동",
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "50", channelSeq: 50
        ).withUIRoomRuleAccount()
        let panel = DedicatedBoardPanel(
            frame: NSRect(x: -5000, y: -5000, width: 1280, height: 800),
            settings: settings,
            mentionMatcher: MentionHighlighter(),
            motionInputProvider: { AccessibilityMotionInput() },
            snoozeOptionsProvider: { [] },
            displaysProvider: { [] },
            nowProvider: { now },
            calendar: FixedCalendar().calendar
        )
        var muted: [RoomRuleTarget] = []
        panel.onChannelMute = { muted.append($0) }

        panel.update(
            snapshot: BoardSnapshot(
                cards: [ChannelCard(id: cardId, channelId: "50", title: "기존대화방", messages: [oldMsg])],
                connectionStatus: .connected,
                displayMode: .dedicatedBoard
            ),
            settings: settings
        )
        let updatedMsg = DoorayNotification(
            id: msgId,
            title: "변경된대화방",
            subtitle: nil,
            body: "긴급 수정본",
            sender: "김멘션",
            priority: .mention,
            deliveredDate: now,
            isTest: false,
            channelId: "50", channelSeq: 50
        ).withUIRoomRuleAccount()
        panel.update(
            snapshot: BoardSnapshot(
                cards: [ChannelCard(id: cardId, channelId: "50", title: "변경된대화방", messages: [updatedMsg])],
                connectionStatus: .connected,
                displayMode: .dedicatedBoard
            ),
            settings: settings
        )
        // Reused BoardCardView must reflect updated sender/body and keep the room ID in action closures.
        guard let reusedCard = panel.cardViewsForTesting.first else {
            return XCTFail("Expected rendered BoardCardView")
        }
        let cardTexts = allSubviews(in: reusedCard).compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: "\n")
        XCTAssertTrue(cardTexts.contains("김멘션"))
        XCTAssertTrue(cardTexts.contains("긴급 수정본"))
        panel.triggerCardActionForTesting(.mute, cardId: cardId)
        XCTAssertEqual(muted, [uiRoomRuleTarget("50")])

        // Decorative NSImageViews in BoardHeaderView and BoardCardView must stay hidden from VoiceOver
        let header = panel.headerViewForTesting
        let headerDecorativeImages = allSubviews(in: header).compactMap { $0 as? NSImageView }.filter { $0.image != nil }
        XCTAssertFalse(headerDecorativeImages.isEmpty)
        XCTAssertTrue(headerDecorativeImages.allSatisfy { !$0.isAccessibilityElement() })

        // Banner thread badge stays visible even when notification.subtitle != nil
        let threadBannerNote = DoorayNotification(
            title: "기획방 | 릴리즈 일정",
            subtitle: "외부 부제",
            body: "확인 부탁드립니다",
            sender: "박기획",
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "th-51",
            thread: ThreadIdentity(channelId: "th-51", parentRoom: "기획방", topic: "릴리즈 일정"), channelSeq: 51
        )
        let banner = BannerPanel(
            notification: threadBannerNote,
            settings: SettingsSnapshot(displayMode: .banner),
            nowProvider: { now },
            calendar: FixedCalendar().calendar
        )
        XCTAssertTrue(banner.isThreadBadgeVisibleForTesting)
        XCTAssertTrue(banner.subtitleTextForTesting?.contains("릴리즈 일정") ?? false)
        banner.orderOut(nil)

        // SegmentItemView exposes accessibilityHelp matching toolTip
        let qc = QuickControlPanel(callbacks: QuickControlCallbacks())
        let state = QuickControlState(
            settings: settings,
            connectionStatus: .connected,
            displays: [],
            resolvedDisplay: nil,
            targetDisplayName: "Main",
            highPriorityItems: [],
            recentItems: [],
            dismissedHistory: [],
            snoozedCards: [],
            roomRuleOptions: [],
            visibleCount: 0,
            pausedArrivalCount: 0,
            hasPinnedCards: false,
            hasUnpinnedCards: false,
            isSummarizerAvailable: true,
            updateStatus: .idle,
            loginItemState: nil,
            appVersion: "1.11.0",
            now: now,
            calendar: FixedCalendar().calendar
        )
        qc.show(anchoredTo: NSRect(x: -4900, y: -4300, width: 32, height: 24), state: state)
        let radioHelpValues = allSubviews(in: qc.contentView ?? NSView())
            .filter { $0.accessibilityRole() == .radioButton }
            .compactMap { $0.accessibilityHelp() }
        XCTAssertFalse(radioHelpValues.isEmpty)
        qc.dismiss()
    }

    // 6. Startup Focus Mode immediate pause sync & throttled summarizer anti-flicker contract
    func testStartupFocusModeAndThrottledSummarizerContract() {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        var statusUpdateCalls = 0
        let clock = FixedClock(now)
        let cal = FixedCalendar()
        let screenRect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: screenRect, visibleFrame: screenRect, isPrimary: true)
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .priorityAll,
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            syncWithMacOSFocus: true,
            enableOnDeviceSummary: true
        ))
        let focus = FakeFocusWatcher()
        let feed = FakeRoomFeed()
        focus.focusObservation = FocusModeObservation(isActive: true, deactivationCount: 0)
        let summarizer = FakeMessageSummarizer()
        summarizer.isThrottled = true
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: settings,
            scheduler: InlineScheduler(),
            deepLinkResolver: FakeDeepLinkResolver(),
            workspace: FakeWorkspace(),
            roomDirectory: FakeRoomDirectory()
        )
        let overlay = OverlayCoordinator(
            displaysProvider: { [display] },
            settingsProvider: { settings.load() },
            motionInputProvider: { AccessibilityMotionInput() },
            mentionMatcher: MentionHighlighter(),
            snoozeOptionsProvider: { [] },
            nowProvider: { now },
            calendar: cal.calendar,
            onPlayHighPrioritySound: {}
        )
        let coordinator = AppSessionCoordinator(
            settingsStore: settings,
            clock: clock,
            calendar: cal,
            logger: nil,
            workspace: FakeWorkspace(),
            connectionStatus: FakeConnectionStatus(),
            roomDirectory: FakeRoomDirectory(),
            focusWatcher: focus,
            attachmentEnricher: FakeAttachmentEnricher(),
            threadReplyWatcher: FakeThreadReplyWatcher(),
            roomFeed: feed,
            summarizer: summarizer,
            loginItemManager: FakeLoginItemManager(),
            updater: FakeAppUpdater(),
            hotKeyManager: FakeHotKeyManager(),
            engine: engine,
            overlayCoordinator: overlay
        )
        coordinator.onStatusIconNeedsUpdate = { statusUpdateCalls += 1 }
        coordinator.wire()

        coordinator.initializeFocusState()
        XCTAssertEqual(focus.syncEnabledCalls, [true])
        XCTAssertTrue(settings.load().isEffectivelyPaused(at: now, calendar: cal.calendar))
        XCTAssertGreaterThan(statusUpdateCalls, 0)

        // Reset focus pause and deliver 3 messages under throttled summarizer
        coordinator.resumePause()
        for i in 1...3 {
            feed.deliver([
                DoorayNotification(
                    title: "일반개발방",
                    subtitle: nil,
                    body: "충분히 긴 메시지 내용입니다 \(i)",
                    sender: "동료\(i)",
                    priority: .group,
                    deliveredDate: now.addingTimeInterval(Double(i)),
                    isTest: false,
                    channelId: "ch-throttle", channelSeq: Int64(i)
                )
            ])
        }
        XCTAssertTrue(summarizer.calls.isEmpty)
        XCTAssertFalse(engine.snapshot.cards.first?.isSummarizing ?? true)
        XCTAssertFalse(overlay.boardPanelForTesting?.cardViewsForTesting.first?.hasActiveShimmerAnimationForTesting ?? true)
    }
}
