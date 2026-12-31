import AppKit
@testable import DoorayBoardAdapters
import DoorayBoardCore
@testable import DoorayBoardUI
import XCTest

@MainActor
final class IntegrationWiringTests: XCTestCase {
    private final class FixedClock: @unchecked Sendable, ClockPort {
        var current: Date
        var elapsedTime: Duration = .zero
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

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func testBoardEngineAndOverlayCoordinatorEndToEndLifecycle() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let cal = FixedCalendar()
        let screenRect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: screenRect, visibleFrame: screenRect, isPrimary: true)
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .priorityAll,
            mentionKeywords: ["@김개발"],
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            toastDuration: 6.0
        ))

        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: settings,
            scheduler: InlineScheduler()
        )
        let coordinator = OverlayCoordinator(
            displaysProvider: { [display] },
            settingsProvider: { settings.load() },
            mentionMatcher: MentionHighlighter(),
            snoozeOptionsProvider: { ContextualSnoozeHelper.options(now: clock.now(), calendar: cal.calendar) },
            nowProvider: { clock.now() },
            calendar: cal.calendar
        )
        defer { coordinator.stop() }

        let rule = settings.load().mentionRule
        let dm = NotificationClassifier.makeNotification(
            title: "이디자인",
            subtitle: nil,
            body: "확인 부탁해요",
            deliveredDate: now,
            isTest: false,
            channelId: "1001",
            rule: rule, explicitSender: "이디자인", channelSeq: 1, messageKind: .dm
        )
        var bot = NotificationClassifier.makeNotification(
            title: "Dooray! News",
            subtitle: nil,
            body: "Comment",
            deliveredDate: now.addingTimeInterval(-5),
            isTest: false,
            channelId: "1002",
            rule: rule, channelSeq: 2, messageKind: .bot
        )
        bot.roomReadAccountGeneration = 1

        coordinator.apply(engine.showBatch([dm, bot], bypassFilter: false))
        let board = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(board.cardViewsForTesting.count, 1) // Dooray! News folded into Bot Ticker

        // A picture that arrives later, even one that mentions the user, leaves Dooray! News in the Bot Ticker
        let mentionAtt = NotificationAttachment(
            title: "플랫폼개발팀/101",
            text: "@김개발 검토 요청",
            titleLink: "https://example.dooray.com/task/101",
            colorHex: "#6a7dd0"
        )
        let (applied, attEffects) = engine.applyAttachment(notificationId: bot.id, channelId: bot.channelId, attachment: mentionAtt)
        XCTAssertTrue(applied)
        coordinator.apply(attEffects)
        XCTAssertEqual(board.cardViewsForTesting.count, 1)
        XCTAssertEqual(engine.snapshot.cards.first { $0.channelId == "1002" }?.highestPriority, .bot)

        // Snooze Dooray! News, switch to banner mode, wake snoozed card -> banner appears
        let newsCardId = try XCTUnwrap(engine.snapshot.cards.first(where: { $0.channelId == "1002" })?.id)
        coordinator.apply(engine.snoozeCard(cardId: newsCardId, duration: 1800))
        coordinator.apply(engine.setDisplayMode(.banner))
        XCTAssertNil(coordinator.boardPanelForTesting)

        clock.current = now.addingTimeInterval(1801)
        coordinator.apply(engine.wakeDueSnoozedCards())
        XCTAssertGreaterThanOrEqual(coordinator.activeBannerCount, 1)

        // Switch back to board: a room the account read is cleared without undo history
        coordinator.apply(engine.setDisplayMode(.dedicatedBoard))
        coordinator.apply(engine.markRoomsRead([RoomReadReceipt(channelId: "1002", through: 2)], tenantHost: nil, accountGeneration: 1))
        XCTAssertEqual(engine.snapshot.cards.count, 1)
        XCTAssertTrue(engine.snapshot.dismissedHistory.isEmpty)
    }

    func testBoardDeliveryDuringResizeDefersCardReflowUntilMouseUp() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let bounds = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(
            displayId: 1, name: "Offscreen Display", frame: bounds, visibleFrame: bounds, isPrimary: true
        )
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll,
            targetDisplayName: display.name, targetDisplayId: display.displayId, boardPlacement: .window
        ))
        let engine = BoardEngine(
            clock: clock, calendar: FixedCalendar(), settingsStore: settings, scheduler: InlineScheduler()
        )
        let coordinator = OverlayCoordinator(
            displaysProvider: { [display] },
            settingsProvider: { settings.load() },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            snoozeOptionsProvider: { [] }
        )
        var committedFrames: [DisplayRect] = []
        coordinator.onBoardWindowFrameCommitted = { frame, _, _ in committedFrames.append(frame) }
        defer { coordinator.stop() }

        func notification(_ seq: Int64, body: String, channelId: String = "1001") -> DoorayNotification {
            DoorayNotification(
                title: "Room \(channelId)", subtitle: nil, body: body, priority: .group,
                deliveredDate: clock.now(), isTest: false, channelId: channelId, channelSeq: seq
            )
        }

        coordinator.apply(engine.showBatch([notification(1, body: "Initial delivery")]))
        let panel = try XCTUnwrap(coordinator.boardPanelForTesting)
        let initialFrame = panel.frame
        let initialCardWidth = try XCTUnwrap(panel.cardViewsForTesting.first).frame.width
        panel.simulateWindowInteractionForTesting(
            resizeEdges: .right, mouseFrom: .zero, to: NSPoint(x: 300, y: 0), finish: false
        )

        let draggedFrame = NSRect(origin: initialFrame.origin, size: NSSize(
            width: initialFrame.width + 300, height: initialFrame.height
        ))
        XCTAssertTrue(panel.isWindowInteractionActive)
        XCTAssertEqual(panel.frame, draggedFrame)
        XCTAssertEqual(try XCTUnwrap(panel.cardViewsForTesting.first).frame.width, initialCardWidth)

        clock.current = now.addingTimeInterval(1)
        coordinator.apply(engine.showBatch([notification(2, body: "Delivery during resize")]))
        XCTAssertEqual(engine.snapshot.cards.count, 1)
        XCTAssertEqual(engine.snapshot.cards.first?.messages.count, 2)
        XCTAssertTrue(coordinator.boardPanelForTesting === panel)
        XCTAssertTrue(panel.isWindowInteractionActive)
        XCTAssertEqual(panel.frame, draggedFrame, "Delivery must preserve the frame being dragged")
        XCTAssertTrue(committedFrames.isEmpty)
        XCTAssertEqual(
            try XCTUnwrap(panel.cardViewsForTesting.first).frame.width, initialCardWidth,
            "Delivery must not reflow the card canvas before mouse-up"
        )

        clock.current = now.addingTimeInterval(2)
        coordinator.apply(engine.showBatch([notification(3, body: "Another room", channelId: "1002")]))
        XCTAssertEqual(panel.cardViewsForTesting.count, 1)

        panel.finishWindowInteractionForTesting()
        XCTAssertEqual(committedFrames, [DisplayRect(nsRect: draggedFrame)])
        XCTAssertEqual(Set(panel.cardViewsForTesting.compactMap(\.displayedTitleTextForTesting)), ["Room 1001", "Room 1002"])
        let cardFrames = panel.cardViewsForTesting.map(\.frame)
        let canvasWidth = try XCTUnwrap(cardFrames.map(\.maxX).max()) - XCTUnwrap(cardFrames.map(\.minX).min())
        XCTAssertEqual(canvasWidth, initialCardWidth + 300)
    }

    func testHiddenBannerStackRestoresOnlyUnreadBannersOnNewDelivery() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let calendar = FixedCalendar()
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .banner, filterMode: .priorityAll, toastDuration: 60,
            playSoundOnHighPriority: true, enableOnDeviceSummary: false
        ))
        let engine = BoardEngine(clock: clock, calendar: calendar,
                                 settingsStore: settings, scheduler: InlineScheduler(), elapsedTime: { clock.elapsedTime })
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: frame, visibleFrame: frame, isPrimary: true)
        var sounds = 0
        let overlay = OverlayCoordinator(
            displaysProvider: { [display] }, settingsProvider: { settings.load() },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { clock.now() }, calendar: calendar.calendar,
            onPlayHighPrioritySound: { sounds += 1 }
        )
        defer { overlay.stop() }

        var hideEffects: [BoardEffect] = []
        overlay.onHideBannerStack = { [weak overlay] in
            hideEffects = engine.setBannerStackHidden(true)
            overlay?.apply(hideEffects)
        }
        overlay.onBannerDismissed = { [weak overlay] note in
            overlay?.apply(engine.dismissBanner(notificationId: note.id))
        }

        func note(
            _ id: Int64, room: String, _ body: String, priority: PriorityTier = .dm,
            messageKind: MessageKind? = nil, mediaKind: MediaKind? = nil
        ) -> DoorayNotification {
            var note = DoorayNotification(title: "Room \(room)", subtitle: nil, body: body,
                                          cleanBody: body, priority: priority, deliveredDate: clock.now(),
                                          isTest: false, channelId: room, channelSeq: id, messageKind: messageKind, mediaKind: mediaKind)
            note.roomReadAccountGeneration = 1
            return note
        }
        func shown(_ effects: [BoardEffect]) -> [UUID] {
            effects.compactMap { if case .showBanner(let note) = $0 { return note.id }; return nil }
        }
        func enrichmentRequests(_ effects: [BoardEffect]) -> [UUID] {
            effects.compactMap {
                if case .requestAttachmentEnrichment(let note, _) = $0 { return note.id }
                return nil
            }
        }
        func applyWhileHidden(_ effects: [BoardEffect], file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(shown(effects).isEmpty, file: file, line: line)
            overlay.apply(effects)
            XCTAssertTrue(engine.snapshot.isBannerStackHidden, file: file, line: line)
            XCTAssertEqual(overlay.activeBannerCount, 0, file: file, line: line)
            XCTAssertEqual(sounds, 1, file: file, line: line)
        }

        let a = note(1, room: "101", "First message")
        let nextA = note(2, room: "101", "Second message")
        let b = note(3, room: "102", "[사진]", priority: .mention, messageKind: .dm, mediaKind: .photo)
        let initialEffects = engine.showBatch([a, nextA, b])
        XCTAssertEqual(enrichmentRequests(initialEffects), [b.id])
        overlay.apply(initialEffects)
        XCTAssertEqual(overlay.activeBannerCount, 2)
        XCTAssertEqual(sounds, 1)
        let originalA = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first { $0.containsNotification(id: a.id) })
        let originalB = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first { $0.containsNotification(id: b.id) })
        let staleDismiss = try XCTUnwrap(originalB.onDismissRequested)
        XCTAssertTrue(originalB.hasDismissTimerForTesting)
        originalA.onToggleExpansionRequested?(originalA)
        XCTAssertTrue(originalA.isExpanded)
        let navigation = try XCTUnwrap(overlay.beginBannerNavigation())
        let card = try XCTUnwrap(navigation.window?.contentView as? BannerCardView)
        originalA.displaySummary(CardSummaryResult(text: "Two messages"))
        XCTAssertNotNil(originalA.summaryResult)
        let beforeHide = engine.snapshot
        try XCTUnwrap(card.onHideBannerStack)()

        XCTAssertEqual(hideEffects, [.dismissAllBanners])
        XCTAssertTrue(engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(engine.snapshot.recentNotifications, beforeHide.recentNotifications)
        XCTAssertEqual(engine.snapshot.dismissedHistory, beforeHide.dismissedHistory)
        XCTAssertEqual(engine.snapshot.dailyHandledCount, beforeHide.dailyHandledCount)
        XCTAssertEqual(engine.visibleCount, 2)
        XCTAssertEqual(overlay.activeBannerCount, 0)
        for panel in [originalA, originalB] {
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(panel.navigating)
            XCTAssertFalse(panel.hasDismissTimerForTesting)
        }
        XCTAssertFalse(originalA.isExpanded)
        XCTAssertNil(originalA.summaryResult)
        XCTAssertNil(card.onHideBannerStack)

        applyWhileHidden(engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 2)], tenantHost: nil, accountGeneration: 1))
        XCTAssertEqual(engine.visibleCount, 1)
        let afterRead = engine.snapshot
        XCTAssertEqual(afterRead.dailyHandledCount, beforeHide.dailyHandledCount + 2)

        // A now exists only in history; B still exists in the hidden stack.
        clock.current = now.addingTimeInterval(4)
        clock.elapsedTime = .seconds(4)
        var duplicateA = DoorayNotification(
            title: a.title, subtitle: nil, body: a.body, cleanBody: a.cleanBody,
            priority: .dm, deliveredDate: a.deliveredDate, isTest: false, channelId: a.channelId, channelSeq: 1
        )
        duplicateA.roomReadAccountGeneration = a.roomReadAccountGeneration
        let duplicateEffects = engine.showBatch([duplicateA, b])
        XCTAssertTrue(enrichmentRequests(duplicateEffects).isEmpty)
        applyWhileHidden(duplicateEffects)
        XCTAssertEqual(engine.snapshot.recentNotifications.map(\.id), afterRead.recentNotifications.map(\.id))
        XCTAssertEqual(engine.visibleCount, 1)

        let metadata = NotificationAttachment(title: "sample.png", text: nil, titleLink: nil, colorHex: nil)
        let (metadataApplied, metadataEffects) = engine.applyAttachment(notificationId: b.id, channelId: b.channelId, attachment: metadata)
        XCTAssertTrue(metadataApplied)
        applyWhileHidden(metadataEffects)
        let photo = NotificationAttachment(title: "sample.png", text: nil, titleLink: nil, colorHex: nil,
                                           previewData: try XCTUnwrap(Data(base64Encoded: BannerMediaTests.photo)))
        let (photoApplied, photoEffects) = engine.applyAttachment(notificationId: b.id, channelId: b.channelId, attachment: photo)
        XCTAssertTrue(photoApplied)
        applyWhileHidden(photoEffects)

        settings.update { $0.filterMode = .dmAndMentionOnly }
        applyWhileHidden(engine.applyFilterChanges())
        XCTAssertEqual(engine.visibleCount, 1)
        applyWhileHidden(engine.show(note(4, room: "104", "Filtered group message", priority: .group)))
        settings.update { $0.isPaused = true }
        let paused = note(5, room: "105", "Queued while paused")
        applyWhileHidden(engine.show(paused))
        XCTAssertEqual(engine.snapshot.pausedArrivalCount, 1)
        settings.update { $0.isPaused = false }
        overlay.refreshPauseState()
        overlay.refreshAppearance()
        XCTAssertTrue(engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(overlay.activeBannerCount, 0)

        clock.current = now.addingTimeInterval(8)
        clock.elapsedTime = .seconds(8)
        let c = note(6, room: "106", "[스티커]", mediaKind: .sticker)
        let restoreEffects = engine.show(c)
        let restoredIDs = shown(restoreEffects)
        XCTAssertEqual(restoredIDs.count, 2)
        XCTAssertEqual(Set(restoredIDs), [b.id, c.id])
        XCTAssertEqual(enrichmentRequests(restoreEffects), [c.id])
        XCTAssertTrue(restoreEffects.contains(.notifyActiveCountChanged(2)))
        overlay.apply(restoreEffects)

        XCTAssertFalse(engine.snapshot.isBannerStackHidden)
        XCTAssertEqual(overlay.activeBannerCount, 2)
        XCTAssertEqual(Set(overlay.activeBannerPanelsForTesting.map(\.notification.id)), [b.id, c.id])
        let restoredB = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first { $0.notification.id == b.id })
        XCTAssertFalse(restoredB === originalB)
        XCTAssertTrue(restoredB.hasDismissTimerForTesting)
        XCTAssertEqual(restoredB.notification.attachment, photo)
        XCTAssertEqual(sounds, 2)
        let recentIDs = engine.snapshot.recentNotifications.map(\.id)
        XCTAssertEqual(recentIDs.count, 5)
        XCTAssertEqual(Set(recentIDs), [a.id, nextA.id, b.id, paused.id, c.id])
        XCTAssertEqual(engine.snapshot.dismissedHistory, beforeHide.dismissedHistory)
        XCTAssertEqual(engine.snapshot.dailyHandledCount, afterRead.dailyHandledCount)

        staleDismiss(originalB)
        XCTAssertTrue(overlay.activeBannerPanelsForTesting.contains { $0 === restoredB })
        XCTAssertEqual(engine.visibleCount, 2)
        XCTAssertEqual(engine.snapshot.dailyHandledCount, afterRead.dailyHandledCount)
    }

    func testBoardStaysOffSameNamedMonitorWhenTargetDisconnects() throws {
        try assertDisplayOwnership(mode: .dedicatedBoard)
    }

    func testBannerStaysOffSameNamedMonitorWhenTargetDisconnects() throws {
        try assertDisplayOwnership(mode: .banner)
    }

    func testBoardClosesWhenSavedDisplayIDAndNameDisagree() throws {
        try assertDisplayOwnership(mode: .dedicatedBoard, conflictingName: "Studio")
    }

    func testBannerHidesWhenSavedDisplayIDAndNameDisagree() throws {
        try assertDisplayOwnership(mode: .banner, conflictingName: "Studio")
    }

    func testBoardClosesWhenReusedDisplayIDHasOnlyNamePrefixInCommon() throws {
        try assertDisplayOwnership(mode: .dedicatedBoard, conflictingName: "External Pro")
    }

    func testBannerHidesWhenReusedDisplayIDHasOnlyNamePrefixInCommon() throws {
        try assertDisplayOwnership(mode: .banner, conflictingName: "External Pro")
    }

    private func assertDisplayOwnership(mode: DisplayMode, conflictingName: String? = nil) throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let primaryFrame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let targetFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let primary = DisplayDescriptor(
            displayId: 1, name: "External", frame: primaryFrame, visibleFrame: primaryFrame, isPrimary: true
        )
        let target = DisplayDescriptor(
            displayId: 2, name: primary.name, frame: targetFrame, visibleFrame: targetFrame, isPrimary: false
        )
        let reconnected = DisplayDescriptor(
            displayId: target.displayId, name: "\(target.name) (1)",
            frame: targetFrame, visibleFrame: targetFrame, isPrimary: false
        )
        @MainActor final class Connection {
            var displays: [DisplayDescriptor]
            init(_ displays: [DisplayDescriptor]) { self.displays = displays }
        }
        let connection = Connection([primary, target])
        var unresolvedDisplays = [primary]
        if let conflictingName {
            unresolvedDisplays.append(DisplayDescriptor(
                displayId: target.displayId, name: conflictingName,
                frame: targetFrame, visibleFrame: targetFrame, isPrimary: false
            ))
        }
        let settings = SettingsSnapshot(
            displayMode: mode, targetDisplayName: target.name, targetDisplayId: target.displayId,
            toastDuration: 0, enableOnDeviceSummary: false
        )
        let overlay = OverlayCoordinator(
            displaysProvider: { connection.displays }, settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { now }
        )
        defer { overlay.stop() }

        let note = DoorayNotification(
            title: "Room", subtitle: nil, body: "Message",
            cleanBody: "Message", priority: .dm, deliveredDate: now, isTest: false, channelId: "101", channelSeq: 101
        )
        let bounds = NSRect(displayRect: targetFrame)
        switch mode {
        case .dedicatedBoard:
            let card = ChannelCard(channelId: "101", title: note.title, messages: [note])
            overlay.apply([.renderBoard(BoardSnapshot(cards: [card], displayMode: mode))])
            XCTAssertEqual(try XCTUnwrap(overlay.boardPanelForTesting).frame, bounds)

            connection.displays = unresolvedDisplays
            overlay.relayoutIfNeeded()
            XCTAssertNil(overlay.boardPanelForTesting, "The board must close, not move to an unconfirmed display.")

            connection.displays = [primary, reconnected]
            overlay.relayoutIfNeeded()
            let restored = try XCTUnwrap(overlay.boardPanelForTesting)
            XCTAssertEqual(restored.frame, bounds)
            XCTAssertEqual(restored.cardViewsForTesting.count, 1)
        case .banner:
            overlay.apply([.showBanner(note)])
            let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
            XCTAssertTrue(panel.isVisible)
            XCTAssertTrue(bounds.contains(panel.frame))

            connection.displays = unresolvedDisplays
            overlay.relayoutIfNeeded()
            XCTAssertFalse(panel.isVisible, "The banner must hide, not move to an unconfirmed display.")

            connection.displays = [primary, reconnected]
            overlay.relayoutIfNeeded()
            XCTAssertTrue(panel.isVisible)
            XCTAssertTrue(bounds.contains(panel.frame))
        }
    }

    func testBoardReturnsWhenTargetReconnectsWithNewDisplayID() throws {
        let primaryFrame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let targetFrame = DisplayRect(x: -3720, y: -5000, width: 1280, height: 800)
        let primary = DisplayDescriptor(
            displayId: 1, name: "External", frame: primaryFrame, visibleFrame: primaryFrame, isPrimary: true, uuid: "primary"
        )
        func target(id: UInt32) -> DisplayDescriptor {
            DisplayDescriptor(
                displayId: id, name: "External", frame: targetFrame, visibleFrame: targetFrame, isPrimary: false, uuid: "target"
            )
        }
        @MainActor final class Connection {
            var displays: [DisplayDescriptor] = []
        }
        let connection = Connection()
        connection.displays = [primary, target(id: 3)]
        let settings = SettingsSnapshot(
            displayMode: .dedicatedBoard, targetDisplayName: "External", targetDisplayId: 3, targetDisplayUUID: "target",
            enableOnDeviceSummary: false
        )
        let overlay = OverlayCoordinator(
            displaysProvider: { connection.displays }, settingsProvider: { settings },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { overlay.stop() }
        overlay.apply([.renderBoard(BoardSnapshot(cards: [], displayMode: .dedicatedBoard))])
        XCTAssertNotNil(overlay.boardPanelForTesting)

        connection.displays = [primary]
        overlay.relayoutIfNeeded()
        XCTAssertNil(overlay.boardPanelForTesting)

        connection.displays = [primary, target(id: 4)]
        overlay.relayoutIfNeeded()
        XCTAssertEqual(overlay.boardPanelForTesting?.frame, NSRect(displayRect: targetFrame))
    }

    func testHiddenBannerStackRestoresWithFirstDisplayedDeliveryAfterReconnect() {
        @MainActor final class Connection {
            var isConnected = true
        }
        let connection = Connection()
        let clock = FixedClock(Date(timeIntervalSince1970: 1_796_173_200))
        let calendar = FixedCalendar()
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let primary = DisplayDescriptor(displayId: 1, name: "Built-in", frame: frame, visibleFrame: frame, isPrimary: true)
        let external = DisplayDescriptor(displayId: 2, name: "External", frame: frame, visibleFrame: frame, isPrimary: false)
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .banner, filterMode: .priorityAll, targetDisplayName: external.name,
            targetDisplayId: external.displayId, toastDuration: 60, enableOnDeviceSummary: false
        ))
        let engine = BoardEngine(clock: clock, calendar: calendar,
                                 settingsStore: settings, scheduler: InlineScheduler())
        let overlay = OverlayCoordinator(
            displaysProvider: { connection.isConnected ? [primary, external] : [primary] },
            settingsProvider: { settings.load() },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { clock.now() }, calendar: calendar.calendar
        )
        defer { overlay.stop() }

        func note(_ id: Int64) -> DoorayNotification {
            DoorayNotification(title: "Room \(id)", subtitle: nil, body: "Message \(id)",
                               cleanBody: "Message \(id)", priority: .dm, deliveredDate: clock.now(),
                               isTest: false, channelId: "\(id)", channelSeq: id)
        }
        let a = note(101)
        overlay.apply(engine.show(a))
        XCTAssertEqual(overlay.activeBannerPanelsForTesting.map(\.notification.id), [a.id])
        overlay.apply(engine.setBannerStackHidden(true))

        connection.isConnected = false
        overlay.relayoutIfNeeded()
        let b = note(102)
        overlay.apply(engine.show(b))
        XCTAssertEqual(overlay.activeBannerCount, 0)
        XCTAssertEqual(engine.visibleCount, 2)

        connection.isConnected = true
        overlay.relayoutIfNeeded()
        let c = note(103)
        overlay.apply(engine.show(c))
        let panels = overlay.activeBannerPanelsForTesting
        XCTAssertTrue(panels.contains { $0.containsNotification(id: c.id) }, "C displays on the reconnected screen")
        XCTAssertTrue(panels.contains { $0.containsNotification(id: a.id) },
                      "Showing C must restore hidden unread A; displayed rooms: \(panels.compactMap { $0.notification.channelId })")
    }

    private final class EventStream: ThreadEventStreaming, @unchecked Sendable {
        private let lock = NSLock()
        private var receiver: (@Sendable (ThreadSocketEvent) -> Void)?
        func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { lock.withLock { receiver = receive } }
        func stop() { lock.withLock { receiver = nil } }
        func send(_ event: ThreadSocketEvent) { lock.withLock { receiver }?(event) }
    }

    private final class MessengerServer: RoomDirectoryFetching, ChannelLogsFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var rooms: [DoorayRoomSummary] = []
        private var logs: [String: [DoorayChannelLogEntry]] = [:]
        private var threads: [DoorayThreadChannelSummary] = []

        func answer(rooms: [DoorayRoomSummary], logs: [String: [DoorayChannelLogEntry]] = [:], threads: [DoorayThreadChannelSummary]) {
            lock.withLock { (self.rooms, self.logs, self.threads) = (rooms, logs, threads) }
        }

        func fetchRooms(
            channelId: String?, expectedHost: String?, expectedAccountGeneration: UInt64?,
            completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
        ) { completion(lock.withLock { rooms.filter { channelId == nil || $0.channelId == channelId } }) }

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, roomScope: RoomRequestScope, completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) { fetchRecentChannelLogs(channelId: channelId, limit: limit, bypassLogCache: true, completion: completion) }

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, bypassLogCache: Bool, completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) { completion(DoorayChannelLogsPage(entries: lock.withLock { logs[channelId] ?? [] }, hasPrev: false)) }

        func fetchThreadChannels(
            channelIds: [String], expectedHost: String?, completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
        ) { completion(DoorayThreadChannelsSnapshot(threads: lock.withLock { threads.filter { channelIds.contains($0.channelId) } })) }

        func resolveMemberNames(
            memberIds: Set<String>, roomScope: RoomRequestScope, completion: @escaping @Sendable ([String: String]) -> Void
        ) { resolveMemberNames(memberIds: memberIds, completion: completion) }

        func resolveMemberNames(memberIds: Set<String>, completion: @escaping @Sendable ([String: String]) -> Void) {
            completion(["7": "홍길동"].filter { memberIds.contains($0.key) })
        }
    }

    /// Rooms and threads recover from one connection signal, under one rule.
    func testReconnectRecoversRoomsAndThreadsThroughTheSamePath() throws {
        let host = "example.dooray.com"
        let clock = FixedClock(Date(timeIntervalSince1970: 1_796_173_200))
        let settings = MemorySettings(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let engine = BoardEngine(clock: clock, calendar: FixedCalendar(), settingsStore: settings, scheduler: InlineScheduler())
        let stream = EventStream()
        let server = MessengerServer()
        let context = MessengerNotificationContext()
        let threads = DoorayThreadReplyWatcher(
            logsFetcher: server, settingsStore: settings, memberIdProvider: { nil },
            clock: clock, calendar: FixedCalendar(), scheduler: InlineScheduler(), callbackQueue: nil,
            eventStream: stream, apiHostProvider: { host }, accountGenerationProvider: { 1 }, notificationContext: context
        )
        let rooms = RoomReadSynchronizer(
            fetcher: server, clock: clock, scheduler: InlineScheduler(), callbackQueue: nil, notificationContext: context,
            calendar: FixedCalendar(), accountGenerationProvider: { _ in 1 }
        ) { _, _, _, _, _, published in published(true) }
        threads.onRoomSyncSignal = { signal, tenantHost, _ in
            rooms.handle(signal, tenantHost: tenantHost, connectedAccountGeneration: 1)
        }
        threads.onNotifications = { _ = engine.showBatch($0, bypassFilter: false) }
        rooms.onNotifications = { _ = engine.showBatch($0, bypassFilter: false) }
        defer { threads.stop() }
        func settle() {
            for _ in 0..<3 {
                threads.flushForTesting()
                rooms.flushForTesting()
            }
        }
        func room(_ id: String, _ title: String, _ setting: MessengerNotificationRule.Setting, seq: Int64) -> DoorayRoomSummary {
            DoorayRoomSummary(channelId: id, title: title, notification: setting, viewerId: "42", seq: seq, readSeq: 0,
                              unreadCount: seq, updatedAt: clock.now())
        }
        func entry(_ channel: String, _ seq: Int64, _ text: String) -> DoorayChannelLogEntry {
            DoorayChannelLogEntry(id: "\(channel)\(seq)", channelId: channel, seq: seq, type: 0, senderId: "7", senderName: nil,
                                  sentAt: clock.now(), text: text, isBotMessage: false, attachment: nil)
        }
        func thread(_ id: String, parent: String, title: String, _ entries: [DoorayChannelLogEntry]) -> DoorayThreadChannelSummary {
            DoorayThreadChannelSummary(
                isFollowing: true, viewerId: "42", channelId: id, parentChannelId: parent, parentChannelTitle: title,
                parentChannelOpponentId: nil, parentChannelLogId: nil, rootMessageText: nil, title: "주제",
                seq: Int64(entries.count), readSeq: 0, unreadCount: entries.count, updatedAt: clock.now(), recentEntries: entries
            )
        }

        server.answer(rooms: [room("101", "배포 알림", .on, seq: 0), room("102", "잡담", .off, seq: 0)],
                      threads: [thread("201", parent: "101", title: "배포 알림", []), thread("202", parent: "102", title: "잡담", [])])
        threads.start()
        settle()
        threads.seedThreadCandidates(["201", "202"], tenantHost: host)
        stream.send(.connected(memberId: "42"))
        settle()
        XCTAssertTrue(engine.snapshot.recentNotifications.isEmpty)

        stream.send(.disconnected)
        settle()
        clock.current += 60
        server.answer(
            rooms: [room("101", "배포 알림", .on, seq: 2), room("102", "잡담", .off, seq: 1)],
            logs: ["101": [entry("101", 1, "방에 쓴 글"), entry("101", 2, "방에 또 쓴 글")], "102": [entry("102", 1, "조용한 글")]],
            threads: [
                thread("201", parent: "101", title: "배포 알림", [entry("201", 1, "글타래에 쓴 답글"), entry("201", 2, "글타래에 또 쓴 답글")]),
                thread("202", parent: "102", title: "잡담", [entry("202", 1, "조용한 방의 답글")]),
            ]
        )
        stream.send(.connected(memberId: "42"))
        settle()

        func rows() -> [String] {
            engine.snapshot.recentNotifications.map { "\($0.thread?.channelId ?? $0.channelId ?? "-") \($0.channelSeq ?? 0)" }.sorted()
        }
        XCTAssertEqual(rows(), ["101 1", "101 2", "201 1", "201 2"])
        XCTAssertEqual(Set(engine.snapshot.recentNotifications.compactMap(\.sender)), ["홍길동"])
    }

    func testRepeatedThreadReplyKeepsItsFirstCopy() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let calendar = FixedCalendar()
        let text = "검토 완료"
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .banner, mentionKeywords: [text], toastDuration: 0,
            playSoundOnHighPriority: true, enableOnDeviceSummary: false
        ))
        let engine = BoardEngine(clock: clock, calendar: calendar,
                                 settingsStore: settings, scheduler: InlineScheduler(), elapsedTime: { clock.elapsedTime })
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: frame, visibleFrame: frame, isPrimary: true)
        var sounds = 0
        let overlay = OverlayCoordinator(
            displaysProvider: { [display] }, settingsProvider: { settings.load() },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
            nowProvider: { clock.now() }, calendar: calendar.calendar,
            onPlayHighPrioritySound: { sounds += 1 }
        )
        defer { overlay.stop() }

        let thread = ThreadIdentity(channelId: "123", parentRoom: "개발", topic: "공유")
        let title = "개발 | 공유"
        let sender = "예시"
        let rule = settings.load().mentionRule
        func reply(seq: Int64, date: Date) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                title: title, subtitle: nil, body: text, deliveredDate: date,
                isTest: false, channelId: thread.channelId, rule: rule, explicitSender: sender,
                thread: thread, channelSeq: seq
            )
        }

        let first = reply(seq: 1, date: now)
        // A reconnect reads the same reply again, with the time of the second read.
        let duplicate = reply(seq: 1, date: now.addingTimeInterval(0.3))
        overlay.apply(engine.show(first))
        let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(sounds, 1)

        // Move past the sound cooldown so throttling cannot mask a duplicate delivery.
        clock.current = now.addingTimeInterval(3)
        clock.elapsedTime = .seconds(3)
        let duplicateEffects = engine.show(duplicate)
        XCTAssertFalse(duplicateEffects.contains { if case .showBanner = $0 { return true }; return false })
        overlay.apply(duplicateEffects)

        XCTAssertEqual(sounds, 1)
        XCTAssertEqual(overlay.activeBannerCount, 1)
        XCTAssertTrue(overlay.activeBannerPanelsForTesting.first === panel)
        XCTAssertEqual(panel.coalescedMessageCount, 1)
        XCTAssertEqual(panel.bodyTextForTesting, "\(sender): \(text)")
        XCTAssertEqual(panel.notification.id, first.id)
        XCTAssertEqual(panel.notification.deliveredDate, first.deliveredDate)
        XCTAssertEqual(panel.notification.channelSeq, 1)
        XCTAssertEqual(engine.snapshot.recentNotifications.map(\.id), [first.id])

        // A different sequence distinguishes a reply with the same text.
        let next = reply(seq: 2, date: clock.now())
        overlay.apply(engine.show(next))
        XCTAssertEqual(sounds, 2)
        XCTAssertEqual(overlay.activeBannerCount, 1)
        XCTAssertEqual(panel.countBadgeTextForTesting, "2건")
        XCTAssertEqual(Set(engine.snapshot.recentNotifications.compactMap(\.channelSeq)), [1, 2])
        XCTAssertTrue(panel.containsNotification(id: first.id))
        XCTAssertTrue(panel.containsNotification(id: next.id))

        overlay.apply(engine.markThreadRead(channelId: thread.channelId, through: 1))
        XCTAssertEqual(overlay.activeBannerCount, 1)
        XCTAssertEqual(panel.coalescedMessageCount, 1)
        XCTAssertEqual(panel.notification.id, next.id)
        overlay.apply(engine.markThreadRead(channelId: thread.channelId, through: 2))
        XCTAssertEqual(overlay.activeBannerCount, 0)
    }

    func testVoiceOverReadRemovalCannotActOnAnotherConversation() throws {
        for allRead in [false, true] {
            let now = Date(timeIntervalSince1970: 1_796_173_200)
            let settings = MemorySettings(SettingsSnapshot(displayMode: .banner, toastDuration: 10))
            let engine = BoardEngine(clock: FixedClock(now), calendar: FixedCalendar(),
                                     settingsStore: settings, scheduler: InlineScheduler())
            let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
            let display = DisplayDescriptor(displayId: 1, name: "Test", frame: frame, visibleFrame: frame, isPrimary: true)
            let overlay = OverlayCoordinator(displaysProvider: { [display] }, settingsProvider: { settings.load() },
                                             motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
            defer { overlay.stop() }
            var actions = 0
            overlay.onBannerActivated = { _, _ in actions += 1 }
            overlay.onBannerDismissed = { _ in actions += 1 }
            func show(_ id: Int) {
                var note = DoorayNotification(title: "Room \(id)", subtitle: nil, body: "Text \(id)",
                                              deliveredDate: now, isTest: false, channelId: String(id), channelSeq: Int64(id))
                note.roomReadAccountGeneration = 1
                overlay.apply(engine.showBatch([note], bypassFilter: true))
            }
            show(1)
            show(2)
            let target = try XCTUnwrap(overlay.beginBannerNavigation())
            let window = try XCTUnwrap(target.window as? BannerPanel)
            XCTAssertFalse(window.hasDismissTimerForTesting)
            window.contentView?.layoutSubtreeIfNeeded()
            let originalButtonFrame = target.convert(target.bounds, to: nil)
            let originalParent = target.superview
            show(3)
            overlay.apply(allRead ? engine.markAllRead() : engine.markRoomsRead(
                [RoomReadReceipt(channelId: "2", through: 2)], tenantHost: nil, accountGeneration: 1
            ))
            show(4)
            overlay.refreshAppearance()
            overlay.bringBannersToFrontIfNeeded()
            XCTAssertTrue(window.isVisible)
            XCTAssertTrue(window.groupedNotifications.isEmpty)
            XCTAssertTrue(overlay.beginBannerNavigation() === target)
            XCTAssertTrue(target.superview === originalParent)
            XCTAssertEqual(target.convert(target.bounds, to: nil), originalButtonFrame)
            XCTAssertEqual(window.accessibilityActionsForTesting, ["탐색 끝내기"])
            XCTAssertEqual(window.accessibilitySummaryForTesting, "알림이 사라졌습니다")
            XCTAssertEqual(target.accessibilityLabel(), "알림이 사라졌습니다 · 탐색 끝내기")
            let visible = { overlay.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.channelSeq) }
            XCTAssertEqual(visible(), allRead ? [] : [1])
            XCTAssertTrue(target.accessibilityPerformPress())
            XCTAssertFalse(target.accessibilityPerformPress())
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(actions, 0)
            XCTAssertEqual(visible(), allRead ? [4] : [1, 3, 4])
            XCTAssertEqual(overlay.activeBannerCount, engine.visibleCount)
        }
    }

    func testReversedBannerDeliveryTargetsDisplayedMessageAndDismissesGroup() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let settings = MemorySettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        let engine = BoardEngine(clock: FixedClock(now), calendar: FixedCalendar(),
                                 settingsStore: settings, scheduler: InlineScheduler())
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: frame, visibleFrame: frame, isPrimary: true)
        let overlay = OverlayCoordinator(displaysProvider: { [display] }, settingsProvider: { settings.load() },
                                         motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
        defer { overlay.stop() }

        let link = try XCTUnwrap(URL(string: "https://example.com/newer"))
        let newer = DoorayNotification(title: "Review Room", subtitle: nil, body: "Latest draft",
                                      deliveredDate: now, isTest: false, channelId: "1001",
                                      attachment: NotificationAttachment(title: "Latest file", text: nil,
                                                                         titleLink: link.absoluteString, colorHex: nil), channelSeq: 2)
        let older = DoorayNotification(title: newer.title, subtitle: nil, body: "Earlier draft",
                                      deliveredDate: now.addingTimeInterval(-60), isTest: false, channelId: "1001",
                                      attachment: NotificationAttachment(title: "Earlier file", text: nil,
                                                                         titleLink: "https://example.com/older", colorHex: nil), channelSeq: 1)
        let other = DoorayNotification(title: "Another Room", subtitle: nil, body: "Keep this",
                                      deliveredDate: now, isTest: false, channelId: "1002", channelSeq: 3)
        for note in [newer, older, other] { overlay.apply(engine.show(note, bypassFilter: true)) }

        let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first { $0.containsNotification(id: newer.id) })
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        XCTAssertEqual(panel.bodyTextForTesting, "Latest draft")
        XCTAssertEqual(panel.notification.id, newer.id)
        XCTAssertEqual(panel.coalescedMessageCount, 2)

        func performVoiceOver(_ name: String) throws {
            let action = try XCTUnwrap(card.accessibilityCustomActions()?.first { $0.name == name })
            XCTAssertEqual(action.handler?(), true)
        }
        var activatedID: UUID?
        overlay.onBannerActivated = { note, _ in activatedID = note.id }
        try performVoiceOver(try XCTUnwrap(panel.contextMenuForTesting().items.first?.title))
        XCTAssertEqual(activatedID, newer.id)

        var openedURLs: [URL] = []
        var successfulIDs: [UUID] = []
        overlay.onActivationAction = { action in
            guard case let .openExternalURL(url) = action else { return false }
            openedURLs.append(url)
            return true
        }
        overlay.onBannerActivationSucceeded = { successfulIDs.append($0) }
        let box = try XCTUnwrap(card.attachmentBoxes.first)
        XCTAssertTrue(box.accessibilityLabel()?.contains("Latest file") == true)
        XCTAssertTrue(box.accessibilityPerformPress())

        try performVoiceOver("메시지 2건 펼치기")
        XCTAssertTrue(panel.isExpanded)
        let linkButton = try XCTUnwrap(card.actionButtons.compactMap { $0 as? PillActionButton }
            .first { $0.toolTip == "첨부 링크 열기" })
        XCTAssertTrue(linkButton.accessibilityPerformPress())
        XCTAssertEqual(openedURLs, [link, link])
        XCTAssertEqual(successfulIDs, [newer.id, newer.id])

        var dismissedID: UUID?
        overlay.onBannerDismissed = { [weak overlay] note in
            dismissedID = note.id
            overlay?.apply(engine.dismissBanner(notificationId: note.id))
        }
        try performVoiceOver("닫기")
        XCTAssertEqual(dismissedID, newer.id)
        XCTAssertEqual(overlay.activeBannerPanelsForTesting.map(\.notification.id), [other.id])
        XCTAssertTrue(engine.dismissBanner(notificationId: older.id).isEmpty,
                      "Closing the grouped banner also removes the older receipt from Core")
        XCTAssertEqual(engine.visibleCount, 1)
    }

    func testExplicitBannerActionsDoNotLeaveReadNoticeBehind() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: frame, visibleFrame: frame, isPrimary: true)
        for snooze in [false, true] {
            let settings = MemorySettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0))
            let engine = BoardEngine(clock: FixedClock(now), calendar: FixedCalendar(),
                                     settingsStore: settings, scheduler: InlineScheduler())
            let overlay = OverlayCoordinator(displaysProvider: { [display] }, settingsProvider: { settings.load() },
                                             motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) })
            defer { overlay.stop() }
            overlay.onCardSnooze = { [weak overlay] id, schedule in
                overlay?.apply(engine.snoozeCard(cardId: id, schedule: schedule))
            }
            overlay.onBannerActivated = { [weak overlay] note, _ in
                overlay?.apply(engine.activateCard(cardId: note.id, optionPressed: false))
            }
            overlay.onActivationAction = { _ in true }
            overlay.onBannerActivationSucceeded = { [weak overlay] id in
                overlay?.apply(engine.bannerActivationDidSucceed(notificationId: id))
            }
            let notes = (1...2).map { id in
                DoorayNotification(title: "Room \(id)", subtitle: nil, body: "Message",
                                   deliveredDate: now, isTest: false, channelId: String(id), channelSeq: Int64(id))
            }
            overlay.apply(engine.showBatch([notes[0]], bypassFilter: true))
            let button = try XCTUnwrap(overlay.beginBannerNavigation())
            let panel = try XCTUnwrap(button.window as? BannerPanel)
            overlay.apply(engine.showBatch([notes[1]], bypassFilter: true))
            let card = try XCTUnwrap(panel.contentView as? BannerCardView)
            if snooze { try XCTUnwrap(card.onSnooze)() } else { try XCTUnwrap(card.onActivate)(false) }
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(button.isEnabled)
            XCTAssertEqual(engine.snapshot.snoozedCards.count, snooze ? 1 : 0)
            XCTAssertEqual(overlay.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.channelSeq), [2])
        }
    }

    func testDelayedSnoozeMenuSelectionHonorsDisplayedTime() throws {
        let cal = FixedCalendar()
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0) throws -> Date {
            try XCTUnwrap(cal.calendar.date(from: DateComponents(
                year: 2026, month: 12, day: day, hour: hour, minute: minute
            )))
        }
        let weekday = try date(2, 13)
        let friday = try date(4, 18)
        let two = "오늘 오후 2시 (14:00)"
        let six = "오늘 퇴근 전 (18:00)"
        let tomorrow = "내일 오전 9시 (내일 09:00)"
        let monday = "월요일 오전 9시 (12/7 09:00)"
        let relative = ["15분 뒤 다시 알림", "30분 뒤 다시 알림", "1시간 뒤 다시 알림", "3시간 뒤 다시 알림"]
        let weekdayLabels = relative + [two, six, tomorrow]
        let cases: [(opened: Date, delay: TimeInterval, title: String, wake: Date?, labels: [String])] = [
            (weekday, 0, two, try date(2, 14), weekdayLabels),
            (weekday, 120, relative[2], try date(2, 14, 2), weekdayLabels),
            (weekday, 120, two, try date(2, 14), weekdayLabels),
            (weekday, 3_570, two, try date(2, 14), weekdayLabels),
            (weekday, 3_600, two, nil, weekdayLabels),
            (weekday, 120, six, try date(2, 18), weekdayLabels),
            (weekday, 120, tomorrow, try date(3, 9), weekdayLabels),
            (friday, 120, monday, try date(7, 9), relative + [monday]),
        ]

        for mode: DisplayMode in [.dedicatedBoard, .banner] {
            for sample in cases {
                let clock = FixedClock(sample.opened)
                let settings = MemorySettings(SettingsSnapshot(displayMode: mode, toastDuration: 0))
                let engine = BoardEngine(clock: clock, calendar: cal, settingsStore: settings, scheduler: InlineScheduler())
                let note = DoorayNotification(title: "Room", subtitle: nil, body: "Message",
                                              deliveredDate: sample.opened, isTest: false, channelId: "1", channelSeq: 1)
                _ = engine.showBatch([note], bypassFilter: true)

                func select(_ menu: NSMenu) throws {
                    XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), sample.labels)
                    let index = try XCTUnwrap(menu.items.firstIndex { $0.title == sample.title })
                    clock.current = sample.opened.addingTimeInterval(sample.delay)
                    menu.dispatchEnabledItem(at: index)
                }

                if mode == .dedicatedBoard {
                    let card = try XCTUnwrap(engine.snapshot.cards.first)
                    let view = BoardCardView(
                        frame: NSRect(x: 0, y: 0, width: 520, height: 300),
                        card: card, isHighlighted: false, scale: .large,
                        nowProvider: { clock.now() }, calendar: cal.calendar,
                        onActivate: { _ in }, onDismiss: {}, onMute: { _ in }, onTogglePin: {},
                        onSnooze: { engine.snoozeCard(cardId: card.id, schedule: $0) },
                        onOpenAttachmentLink: { _ in }
                    )
                    try withExtendedLifetime(view) { try select(view.buildSnoozeMenuForTesting()) }
                } else {
                    let panel = BannerPanel(notification: note, settings: settings.load(),
                                            nowProvider: { clock.now() }, calendar: cal.calendar)
                    defer { panel.markClosing(); panel.close() }
                    panel.onSnoozeScheduleRequested = { panel, schedule in
                        engine.snoozeCard(cardId: panel.notification.id, schedule: schedule)
                    }
                    let root = panel.contextMenuForTesting()
                    let menu = try XCTUnwrap(root.items.first { $0.title == "나중에 다시 보기" }?.submenu)
                    try select(menu)
                }
                XCTAssertEqual(engine.snapshot.snoozedCards.first?.wakeAt, sample.wake,
                               "\(mode): \(sample.title), delay \(sample.delay)s")
                XCTAssertEqual(engine.visibleCount, sample.wake == nil ? 1 : 0)
            }
        }
    }

    func testSnoozeDeadlineCrossedBetweenBannerAndEngine() throws {
        let calendar = FixedCalendar()
        let opened = try XCTUnwrap(calendar.calendar.date(from: DateComponents(
            year: 2026, month: 12, day: 2, hour: 13
        )))
        let deadline = opened.addingTimeInterval(3600)
        let frame = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: frame, visibleFrame: frame, isPrimary: true)
        let cases: [(label: String, panelOffset: TimeInterval, coreOffset: TimeInterval, dispatches: Int, saved: Bool)] = [
            ("future at both checks", -2, -1, 1, true),
            ("expired at panel check", 0, 1, 0, false),
            ("deadline crossed after panel check", -1, 1, 1, false),
        ]
        for sample in cases {
            let clock = FixedClock(opened)
            let settings = MemorySettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0))
            let engine = BoardEngine(clock: clock, calendar: calendar, settingsStore: settings, scheduler: InlineScheduler())
            let overlay = OverlayCoordinator(
                displaysProvider: { [display] }, settingsProvider: { settings.load() },
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
                nowProvider: { clock.now() }, calendar: calendar.calendar
            )
            defer { overlay.stop() }

            let note = DoorayNotification(title: "Room", subtitle: nil, body: "Message",
                                          deliveredDate: opened, isTest: false, channelId: "1", channelSeq: 1)
            var dispatches = 0
            overlay.onCardSnooze = { [weak overlay] id, schedule in
                dispatches += 1
                XCTAssertEqual(id, note.id)
                XCTAssertEqual(schedule, .at(deadline))
                XCTAssertEqual(clock.now(), deadline.addingTimeInterval(sample.panelOffset))
                // The panel's real menu action has accepted the schedule; Core has not checked it yet.
                clock.current = deadline.addingTimeInterval(sample.coreOffset)
                let effects = engine.snoozeCard(cardId: id, schedule: schedule)
                XCTAssertEqual(effects.isEmpty, !sample.saved, sample.label)
                overlay?.apply(effects)
            }
            overlay.apply(engine.showBatch([note], bypassFilter: true))
            let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
            XCTAssertTrue(panel.isVisible)
            let root = panel.contextMenuForTesting()
            let menu = try XCTUnwrap(root.items.first { $0.title == "나중에 다시 보기" }?.submenu)
            let index = try XCTUnwrap(menu.items.firstIndex { $0.title == "오늘 오후 2시 (14:00)" })

            clock.current = deadline.addingTimeInterval(sample.panelOffset)
            menu.dispatchEnabledItem(at: index)

            XCTAssertEqual(dispatches, sample.dispatches, sample.label)
            XCTAssertEqual(engine.snapshot.snoozedCards.first?.wakeAt, sample.saved ? deadline : nil, sample.label)
            XCTAssertEqual(engine.visibleCount, sample.saved ? 0 : 1, sample.label)
            XCTAssertEqual(overlay.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.id),
                           sample.saved ? [] : [note.id], sample.label)
        }
    }

    func testSnoozedBannerRestoresItsWholeConversationAndClosesWithoutBoardRemainder() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let cal = FixedCalendar()
        let screenRect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: screenRect, visibleFrame: screenRect, isPrimary: true)

        enum WakeMode: CaseIterable { case manual, all, due }
        for wakeMode in WakeMode.allCases {
            let settings = MemorySettings(SettingsSnapshot(displayMode: .dedicatedBoard, toastDuration: 0))
            let engine = BoardEngine(clock: clock, calendar: cal, settingsStore: settings, scheduler: InlineScheduler())
            let coordinator = OverlayCoordinator(
                displaysProvider: { [display] },
                settingsProvider: { settings.load() },
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) },
                nowProvider: { clock.now() },
                calendar: cal.calendar
            )
            defer { coordinator.stop() }
            coordinator.onBannerDismissed = { [weak coordinator] in
                coordinator?.apply(engine.dismissBanner(notificationId: $0.id))
            }

            clock.current = now
            let notes = ["첫 메시지", "다음 메시지"].enumerated().map { index, body in
                DoorayNotification(title: "개발팀", subtitle: nil, body: body,
                    cleanBody: body, priority: .group, deliveredDate: now.addingTimeInterval(Double(index - 5)),
                    isTest: false, channelId: "1001", channelSeq: Int64(index + 1))
            }
            coordinator.apply(engine.showBatch(notes, bypassFilter: false))
            let card = try XCTUnwrap(engine.snapshot.cards.first)
            coordinator.apply(engine.snoozeCard(cardId: card.id, duration: 1800))
            coordinator.apply(engine.setDisplayMode(.banner))

            switch wakeMode {
            case .manual:
                coordinator.apply(engine.wakeSnoozedCard(cardId: card.id))
            case .all:
                coordinator.apply(engine.wakeAllSnoozedCards())
            case .due:
                clock.current = now.addingTimeInterval(1801)
                coordinator.apply(engine.wakeDueSnoozedCards())
            }

            XCTAssertEqual(coordinator.activeBannerCount, 1)
            let banner = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
            XCTAssertEqual(banner.coalescedMessageCount, 2)
            XCTAssertTrue(notes.allSatisfy { banner.containsNotification(id: $0.id) })
            XCTAssertEqual(banner.notification.id, notes[1].id)
            if wakeMode == .all {
                coordinator.apply(engine.dismissVisible())
            } else {
                banner.onDismissRequested?(banner)
            }
            XCTAssertEqual(coordinator.activeBannerCount, 0)

            coordinator.apply(engine.setDisplayMode(.dedicatedBoard))
            XCTAssertTrue(engine.snapshot.cards.isEmpty)
        }
    }

    func testEnablingReduceMotionStopsRunningGroupedBannerFade() throws {
        final class MotionFixture {
            var reduceMotion = false
        }
        // An unpresented layer has no compositor clock. Retain the transition until removed.
        final class OffscreenFadeLayer: CALayer {
            private(set) var fadeType: CATransitionType?
            override func add(_ animation: CAAnimation, forKey key: String?) {
                if key == "coalesceFade" { fadeType = (animation as? CATransition)?.type }
                super.add(animation, forKey: key)
            }
            override func removeAnimation(forKey key: String) {
                if key == "coalesceFade" { fadeType = nil }
                super.removeAnimation(forKey: key)
            }
            override func removeAllAnimations() {
                fadeType = nil
                super.removeAllAnimations()
            }
        }
        let now = Date(timeIntervalSince1970: 1_796_173_260)
        let settings = SettingsSnapshot(displayMode: .banner, toastDuration: 0)
        let motion = MotionFixture()
        func note(_ id: Int64) -> DoorayNotification {
            DoorayNotification(title: "Synthetic Room", subtitle: nil, body: "Message \(id)",
                               deliveredDate: now.addingTimeInterval(Double(id)), isTest: false, channelId: "room", channelSeq: id)
        }
        // Use the fallback surface so the offscreen layer tree does not depend on native glass.
        let panel = BannerPanel(notification: note(1), settings: settings, motionInputProvider: {
            AccessibilityMotionInput(reduceMotion: motion.reduceMotion, reduceTransparency: true)
        })
        defer { panel.close() }
        let surface = try XCTUnwrap(panel.contentView?.subviews.first { $0 is NSVisualEffectView })
        let layer = OffscreenFadeLayer()
        surface.wantsLayer = false
        surface.layer = layer
        surface.wantsLayer = true
        panel.coalesce(note(2), applyFrame: false)
        XCTAssertEqual(layer.fadeType, .fade)

        // Same live settings refresh entry point used by OverlayCoordinator.refreshAppearance().
        motion.reduceMotion = true
        panel.updateSettings(settings, updateFrameImmediately: false)
        XCTAssertNil(layer.fadeType, "A running fade must stop on live Reduce Motion")
        XCTAssertEqual(panel.coalescedMessageCount, 2)
        XCTAssertEqual(panel.bodyTextForTesting, "Message 2")

        // The control distinguishes failing to stop a fade from starting a new one while reduced.
        layer.removeAnimation(forKey: "coalesceFade")
        panel.coalesce(note(3), applyFrame: false)
        XCTAssertNil(layer.fadeType, "Subsequent grouped arrivals must not start a new fade")
        XCTAssertEqual(panel.coalesceAnimationCountForTesting, 1)
        XCTAssertEqual(panel.coalescedMessageCount, 3)
    }

    func testInterruptedBannerTransitionsNeverRestoreStaleInput() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let screen = try XCTUnwrap(NSScreen.screens.max { $0.frame.maxX < $1.frame.maxX })
        let area = DisplayRect(x: screen.frame.maxX - 17, y: screen.frame.midY - 300, width: 1280, height: 600)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: area, visibleFrame: area, isPrimary: true)
        let settings = MemorySettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        settings.update { $0.bannerPosition = .topLeft }
        final class Motion { var reduced = false }
        let motion = Motion()
        for interruption in ["sleep", "profile", "motion"] {
            motion.reduced = false
            let overlay = OverlayCoordinator(
                displaysProvider: { [display] }, settingsProvider: { settings.load() },
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: motion.reduced) }
            )
            defer { overlay.stop() }
            let note = DoorayNotification(title: "Test", subtitle: nil, body: "Body", deliveredDate: Date(),
                                          isTest: false, channelId: "101", channelSeq: 1)
            overlay.apply([.showBanner(note)])
            let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
            XCTAssertTrue(panel.frame.intersects(screen.frame))
            XCTAssertTrue(panel.isArriving)
            XCTAssertTrue(panel.ignoresMouseEvents)
            let old = panel.beginArrival()
            panel.setSpaceHidden(true)
            panel.finishArrival(old)
            XCTAssertTrue(panel.ignoresMouseEvents)
            panel.setSpaceHidden(false)
            let current = panel.beginArrival()
            panel.finishArrival(old)
            XCTAssertTrue(panel.ignoresMouseEvents)
            panel.finishArrival(current)
            XCTAssertFalse(panel.ignoresMouseEvents)
            let profile = panel.beginArrival()
            overlay.prepareForDisplayObservation()
            overlay.prepareForDisplayProfileChange()
            panel.finishArrival(profile)
            XCTAssertTrue(panel.ignoresMouseEvents)
            overlay.relayoutIfNeeded()
            XCTAssertFalse(panel.ignoresMouseEvents)
            let sleeping = panel.beginArrival()
            overlay.setDisplaySleeping(true)
            panel.finishArrival(sleeping)
            panel.ensureAlwaysOnTop()
            XCTAssertFalse(panel.isVisible)
            XCTAssertTrue(panel.ignoresMouseEvents)
            overlay.setDisplaySleeping(false)
            XCTAssertTrue(panel.isVisible)
            XCTAssertFalse(panel.ignoresMouseEvents)
            let closing = panel.beginArrival()
            try XCTUnwrap(panel.onDismissRequested)(panel)
            panel.finishArrival(closing)
            XCTAssertTrue(panel.ignoresMouseEvents)
            XCTAssertTrue(panel.isVisible)
            switch interruption {
            case "sleep": overlay.setDisplaySleeping(true)
            case "profile": overlay.prepareForDisplayProfileChange()
            default:
                motion.reduced = true
                overlay.refreshAppearance()
            }
            XCTAssertFalse(panel.isVisible)
            XCTAssertTrue(panel.ignoresMouseEvents)
        }
    }

    func testPrivacyProtectsBannerDuringAnimatedDismissal() throws {
        let screen = try XCTUnwrap(NSScreen.screens.first, "The dismissal animation needs a connected display")
        let area = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Test", frame: area, visibleFrame: area, isPrimary: true)
        for reduceMotion in [true, false] {
            let settings = MemorySettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0))
            let overlay = OverlayCoordinator(
                displaysProvider: { [display] }, settingsProvider: { settings.load() },
                motionInputProvider: { AccessibilityMotionInput(reduceMotion: reduceMotion) }
            )
            defer { overlay.stop() }
            let note = DoorayNotification(title: "Synthetic Room", subtitle: nil,
                                         body: "Synthetic private text", deliveredDate: Date(), isTest: false, channelId: "1169", channelSeq: 1)
            overlay.apply([.showBanner(note)])
            let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
            defer { if panel.isVisible { panel.orderOut(nil) } }
            panel.setFrameOrigin(NSPoint(x: screen.frame.maxX - 1, y: screen.frame.midY))
            XCTAssertTrue(panel.frame.intersects(screen.frame))
            XCTAssertTrue(panel.isVisible)
            XCTAssertEqual(panel.bodyTextForTesting, note.cleanBody)
            XCTAssertEqual(panel.sharingType, .readOnly)

            try XCTUnwrap(panel.onDismissRequested)(panel)
            XCTAssertEqual(overlay.activeBannerCount, 0)
            XCTAssertEqual(panel.isVisible, !reduceMotion)

            settings.update { $0.hideFromScreenSharing = true }
            overlay.refreshSharingType()
            if !reduceMotion { XCTAssertEqual(panel.sharingType, .none) }

            settings.update { $0.privacyModeEnabled = true }
            overlay.refreshAppearance()
            XCTAssertFalse(panel.isVisible)
        }
    }

    func testCompactedSingleBannerKeepsAttachmentDescriptionAvailableToVoiceOver() throws {
        final class DisplayFixture {
            var height = 800.0
        }
        let display = DisplayFixture()
        let settings = MemorySettings(SettingsSnapshot(displayMode: .banner, toastDuration: 0))
        let overlay = OverlayCoordinator(
            displaysProvider: {
                let area = DisplayRect(x: -5000, y: -5000, width: 1280, height: display.height)
                return [DisplayDescriptor(displayId: 1, name: "Test", frame: area, visibleFrame: area, isPrimary: true)]
            },
            settingsProvider: { settings.load() },
            motionInputProvider: { AccessibilityMotionInput(reduceMotion: true) }
        )
        defer { overlay.stop() }
        let attachment = NotificationAttachment(title: "Synthetic report", text: "Synthetic attachment description",
                                                titleLink: "https://example.invalid/report", colorHex: nil)
        let note = DoorayNotification(title: "Synthetic Room", subtitle: nil, body: "Synthetic transport payload",
                                     cleanBody: "", deliveredDate: Date(), isTest: false, channelId: "1",
                                     attachment: attachment, channelSeq: 1)
        overlay.apply([.showBanner(note)])
        let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
        let card = try XCTUnwrap(panel.contentView as? BannerCardView)
        let normalHeight = panel.cardSize.height
        func spokenLabels() -> [String] {
            [card.accessibilityLabel()].compactMap { $0 }
                + card.attachmentBoxes.filter { !$0.isHiddenOrHasHiddenAncestor }.compactMap { $0.accessibilityLabel() }
        }
        XCTAssertTrue(spokenLabels().joined().contains("Synthetic attachment description"))
        // Both banners still fit after compaction; the attachment description must remain accessible.
        display.height = 205
        let sibling = DoorayNotification(title: "Other Room", subtitle: nil, body: "Other text",
                                        deliveredDate: Date(), isTest: false, channelId: "2", channelSeq: 2)
        overlay.apply([.showBanner(sibling)])
        let panels = overlay.activeBannerPanelsForTesting
        let visibleFrame = NSRect(x: -5000, y: -5000, width: 1280, height: display.height)
        XCTAssertEqual(panels.count, 2)
        for banner in panels {
            XCTAssertTrue(banner.isVisible)
            XCTAssertTrue(visibleFrame.contains(banner.frame), "\(banner.frame) outside \(visibleFrame)")
        }
        XCTAssertEqual(panel.coalescedMessageCount, 1)
        XCTAssertLessThan(panel.cardSize.height, normalHeight)
        let spoken = spokenLabels().joined(separator: " | ")
        XCTAssertTrue(spoken.contains("Synthetic report"), spoken)
        XCTAssertTrue(spoken.contains("Synthetic attachment description"), spoken)
        XCTAssertFalse(spoken.contains(note.body), spoken)

        settings.update { $0.privacyModeEnabled = true }
        overlay.refreshAppearance()
        XCTAssertFalse(spokenLabels().joined().contains("Synthetic attachment description"))
    }

    func testBannerAttachmentLinkRoutesThroughEngineAndUpdatesActiveCount() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let cal = FixedCalendar()
        let screenRect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: screenRect, visibleFrame: screenRect, isPrimary: true)
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .banner,
            filterMode: .priorityAll,
            mentionKeywords: ["@김개발"],
            targetDisplayName: "Offscreen Display",
            targetDisplayId: 1,
            toastDuration: 6.0
        ))
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: settings,
            scheduler: InlineScheduler()
        )
        var openedURLs: [URL] = []
        let coordinator = OverlayCoordinator(
            displaysProvider: { [display] },
            settingsProvider: { settings.load() },
            mentionMatcher: MentionHighlighter(),
            snoozeOptionsProvider: { ContextualSnoozeHelper.options(now: clock.now(), calendar: cal.calendar) },
            nowProvider: { clock.now() },
            calendar: cal.calendar
        )
        defer { coordinator.stop() }

        coordinator.onActivationAction = { action in
            guard case .openExternalURL(let url) = action else { return false }
            openedURLs.append(url)
            return true
        }
        coordinator.onBannerActivationSucceeded = { [weak coordinator] id in
            coordinator?.apply(engine.bannerActivationDidSucceed(notificationId: id))
        }

        let link = try XCTUnwrap(URL(string: "https://example.invalid/task/77"))
        let banner = NotificationClassifier.makeNotification(
            title: "Dooray! News",
            subtitle: nil,
            body: "Comment",
            deliveredDate: now,
            isTest: false,
            channelId: "1009",
            attachment: NotificationAttachment(title: "태스크 #77", text: "내용", titleLink: link.absoluteString, colorHex: "#6a7dd0"),
            rule: settings.load().mentionRule, channelSeq: 10, messageKind: .bot
        )
        coordinator.apply(engine.showBatch([banner], bypassFilter: false))
        XCTAssertEqual(engine.visibleCount, 1)
        XCTAssertEqual(coordinator.activeBannerCount, 1)

        let panel = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
        panel.onOpenAttachmentLinkRequested?(panel, link)
        XCTAssertEqual(openedURLs, [link])
        XCTAssertEqual(engine.visibleCount, 0)
        XCTAssertEqual(engine.snapshot.dailyHandledCount, 1)
    }
}
