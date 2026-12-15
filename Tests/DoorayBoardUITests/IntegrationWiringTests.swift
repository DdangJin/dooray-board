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
