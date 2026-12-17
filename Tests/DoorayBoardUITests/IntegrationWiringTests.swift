import AppKit
import DoorayBoardCore
import DoorayBoardUI
import XCTest

@MainActor
final class IntegrationWiringTests: XCTestCase {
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
            recId: 1,
            title: "이디자인",
            subtitle: nil,
            body: "확인 부탁해요",
            deliveredDate: now,
            isTest: false,
            channelId: "1001",
            rule: rule
        )
        let bot = NotificationClassifier.makeNotification(
            recId: 2,
            title: "Dooray! News",
            subtitle: nil,
            body: "Comment",
            deliveredDate: now.addingTimeInterval(-5),
            isTest: false,
            channelId: "1002",
            rule: rule
        )

        coordinator.apply(engine.showBatch([dm, bot], bypassFilter: false))
        let board = try XCTUnwrap(coordinator.boardPanelForTesting)
        XCTAssertEqual(board.cardViewsForTesting.count, 1) // Dooray! News folded into Bot Ticker

        // Attachment promotion moves Dooray! News out of Bot Ticker to main cards
        let mentionAtt = NotificationAttachment(
            title: "플랫폼개발팀/101",
            text: "@김개발 검토 요청",
            titleLink: "https://example.dooray.com/task/101",
            colorHex: "#6a7dd0"
        )
        let (applied, attEffects) = engine.applyAttachment(notificationId: bot.id, attachment: mentionAtt)
        XCTAssertTrue(applied)
        coordinator.apply(attEffects)
        XCTAssertEqual(board.cardViewsForTesting.count, 2)

        // Snooze Dooray! News, switch to banner mode, wake snoozed card -> banner appears
        let newsCardId = try XCTUnwrap(engine.snapshot.cards.first(where: { $0.channelId == "1002" })?.id)
        coordinator.apply(engine.snoozeCard(cardId: newsCardId, duration: 1800))
        coordinator.apply(engine.setDisplayMode(.banner))
        XCTAssertNil(coordinator.boardPanelForTesting)

        clock.current = now.addingTimeInterval(1801)
        coordinator.apply(engine.wakeDueSnoozedCards())
        XCTAssertGreaterThanOrEqual(coordinator.activeBannerCount, 1)

        // Switch back to board & markChannelRead clears without undo history
        coordinator.apply(engine.setDisplayMode(.dedicatedBoard))
        coordinator.apply(engine.markChannelRead(channelId: "1002", knownTitles: []))
        XCTAssertEqual(engine.snapshot.cards.count, 1)
        XCTAssertTrue(engine.snapshot.dismissedHistory.isEmpty)
    }

    func testWrappedThreadDeliveryMergesWhenOSArrivesFirst() throws {
        try assertWrappedThreadDelivery(osFirst: true)
    }

    func testWrappedThreadDeliveryMergesWhenServerArrivesFirst() throws {
        try assertWrappedThreadDelivery(osFirst: false)
    }

    private func assertWrappedThreadDelivery(osFirst: Bool) throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let calendar = FixedCalendar()
        let text = "검토 완료"
        let settings = MemorySettings(SettingsSnapshot(
            displayMode: .banner, mentionKeywords: [text], toastDuration: 0,
            playSoundOnHighPriority: true, enableOnDeviceSummary: false
        ))
        let engine = BoardEngine(clock: clock, calendar: calendar,
                                 settingsStore: settings, scheduler: InlineScheduler())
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
        let os = NotificationClassifier.makeNotification(
            recId: 42, title: title, subtitle: nil, body: #"예시: {"type":0,"text":"검토 완료"}"#,
            deliveredDate: now.addingTimeInterval(0.3), isTest: false, channelId: thread.channelId, rule: rule
        )
        func reply(seq: Int64, logId: String? = nil, date: Date) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: 0, title: title, subtitle: nil, body: text, deliveredDate: date,
                isTest: false, channelId: thread.channelId, rule: rule, explicitSender: sender,
                thread: thread, channelLogId: logId, channelSeq: seq
            )
        }

        let server = reply(seq: 1, logId: "201", date: now)
        let first = osFirst ? os : server
        let duplicate = osFirst ? server : os
        overlay.apply(engine.show(first))
        let panel = try XCTUnwrap(overlay.activeBannerPanelsForTesting.first)
        XCTAssertEqual(sounds, 1)

        // Move past the sound cooldown so throttling cannot mask a duplicate delivery.
        clock.current = now.addingTimeInterval(3)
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
        XCTAssertEqual(panel.notification.channelLogId, "201")
        XCTAssertEqual(panel.notification.recId, os.recId)
        XCTAssertEqual(engine.snapshot.recentNotifications.map(\.id), [first.id])

        // A different sequence distinguishes this reply even without a second log ID.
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
                let note = DoorayNotification(recId: Int64(id), title: "Room \(id)", subtitle: nil, body: "Text \(id)",
                                              deliveredDate: now, isTest: false, channelId: String(id))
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
            overlay.apply(allRead ? engine.markAllRead() : engine.markChannelRead(channelId: "2", knownTitles: []))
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
            let visible = { overlay.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.recId) }
            XCTAssertEqual(visible(), allRead ? [] : [1])
            XCTAssertTrue(target.accessibilityPerformPress())
            XCTAssertFalse(target.accessibilityPerformPress())
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(actions, 0)
            XCTAssertEqual(visible(), allRead ? [4] : [1, 3, 4])
            XCTAssertEqual(overlay.activeBannerCount, engine.visibleCount)
        }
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
            overlay.onCardSnooze = { [weak overlay] id, duration in
                overlay?.apply(engine.snoozeCard(cardId: id, duration: duration))
            }
            overlay.onBannerActivated = { [weak overlay] note, _ in
                overlay?.apply(engine.activateCard(cardId: note.id, optionPressed: false))
            }
            let notes = (1...2).map { id in
                DoorayNotification(recId: Int64(id), title: "Room \(id)", subtitle: nil, body: "Message",
                                   deliveredDate: now, isTest: false, channelId: String(id))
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
            XCTAssertEqual(overlay.activeBannerPanelsForTesting.filter(\.isVisible).map(\.notification.recId), [2])
        }
    }

    func testSnoozedBannerRestoresItsWholeConversationAndClosesWithoutBoardRemainder() throws {
        let now = Date(timeIntervalSince1970: 1_796_173_200)
        let clock = FixedClock(now)
        let cal = FixedCalendar()
        let screenRect = DisplayRect(x: -5000, y: -5000, width: 1280, height: 800)
        let display = DisplayDescriptor(displayId: 1, name: "Offscreen Display", frame: screenRect, visibleFrame: screenRect, isPrimary: true)

        enum WakeMode: CaseIterable { case manual, all, due, mention }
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
                DoorayNotification(recId: Int64(index + 1), title: "개발팀", subtitle: nil, body: body,
                    cleanBody: body, priority: .group, deliveredDate: now.addingTimeInterval(Double(index - 5)),
                    isTest: false, channelId: "1001")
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
            case .mention:
                let attachment = NotificationAttachment(title: nil, text: "@개발자 확인 요청", titleLink: nil, colorHex: nil)
                settings.update { $0.mentionKeywords = ["@개발자"] }
                coordinator.apply(engine.applyAttachment(notificationId: notes[0].id, attachment: attachment).1)
            }

            XCTAssertEqual(coordinator.activeBannerCount, 1)
            let banner = try XCTUnwrap(coordinator.activeBannerPanelsForTesting.first)
            XCTAssertEqual(banner.coalescedMessageCount, 2)
            XCTAssertTrue(notes.allSatisfy { banner.containsNotification(id: $0.id) })
            XCTAssertEqual(banner.notification.id, notes[wakeMode == .mention ? 0 : 1].id)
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
            calendar: cal.calendar,
            onActivationAction: { action in
                if case .openExternalURL(let url) = action {
                    openedURLs.append(url)
                }
            }
        )
        defer { coordinator.stop() }

        coordinator.onCardOpenLink = { id, url in
            coordinator.apply(engine.openAttachmentLink(cardId: id, url: url))
        }

        let link = try XCTUnwrap(URL(string: "https://example.dooray.com/task/77"))
        let banner = NotificationClassifier.makeNotification(
            recId: 10,
            title: "Dooray! News",
            subtitle: nil,
            body: "Comment",
            deliveredDate: now,
            isTest: false,
            channelId: "1009",
            attachment: NotificationAttachment(title: "태스크 #77", text: "내용", titleLink: link.absoluteString, colorHex: "#6a7dd0"),
            rule: settings.load().mentionRule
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
