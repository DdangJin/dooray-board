import DoorayBoardCore
import Foundation
import Testing

private struct ContractDeepLinkResolver: DeepLinkResolverPort {
    let apiHost: String?
    func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        guard let apiHost, let channelId, DeepLinkValidator.isStrictAsciiDigits(channelId) else { return nil }
        var urlStr = "dooray-messenger-pubo://\(apiHost)/messenger/channel/\(channelId)"
        if let memberId, !memberId.isEmpty {
            urlStr += "?memberId=\(memberId)"
        }
        return URL(string: urlStr)
    }
}

private final class ContractWorkspace: @unchecked Sendable, WorkspacePort {
    var openedURLs: [URL] = []
    func isDoorayMessengerRunning() -> Bool { true }
    func activateDoorayMessenger() -> Bool { true }
    func openURL(_ url: URL) -> Bool {
        openedURLs.append(url)
        return true
    }
    func accessibilityMotionInput() -> AccessibilityMotionInput { AccessibilityMotionInput() }
    func playHighPrioritySound() {}
}

@Suite("Thread & Core Parity Contract Tests")
struct ThreadAndParityContractTests {
    private func makeHarness(
        settings: SettingsSnapshot = SettingsSnapshot(),
        startNow: Date = Date(timeIntervalSince1970: 1_800_000_000),
        workspace: ContractWorkspace = ContractWorkspace(),
        deepLinkResolver: (any DeepLinkResolverPort)? = nil
    ) -> (
        engine: BoardEngine,
        clock: FakeClock,
        cal: FakeCalendar,
        store: InMemorySettingsStore,
        scheduler: FakeScheduler,
        workspace: ContractWorkspace
    ) {
        let clock = FakeClock(initialDate: startNow)
        let cal = FakeCalendar()
        let store = InMemorySettingsStore(initial: settings)
        let scheduler = FakeScheduler(clock: clock)
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: store,
            scheduler: scheduler,
            deepLinkResolver: deepLinkResolver,
            workspace: workspace,
            logger: StubLogger()
        )
        return (engine, clock, cal, store, scheduler, workspace)
    }

    private func makeMsg(
        id: UUID = UUID(),
        title: String,
        subtitle: String? = nil,
        body: String,
        sender: String? = nil,
        cleanBody: String? = nil,
        priority: PriorityTier = .group,
        deliveredDate: Date,
        isTest: Bool = false,
        channelId: String? = nil,
        seq: Int64? = nil,
        confirmed: Bool = false
    ) -> DoorayNotification {
        let parts = confirmed ? ChannelTitleMatcher.splitThreadTitle(title) : nil
        let threadChannel = channelId ?? (title == ThreadTitles.sibling ? "300301" : "300300")
        return DoorayNotification(
            id: id,
            title: title,
            subtitle: subtitle,
            body: body,
            sender: sender,
            cleanBody: cleanBody ?? body,
            priority: priority,
            deliveredDate: deliveredDate,
            isTest: isTest,
            channelId: parts == nil ? channelId : threadChannel,
            thread: parts.map { ThreadIdentity(channelId: threadChannel, parentRoom: $0.parentRoom, topic: $0.threadTopic) },
            channelSeq: isTest ? nil : seq ?? ServerFixture.nextSequence()
        )
    }

    @Test("Only a confirmed thread inherits its parent room's rules, whether or not its reply came first")
    func lateConfirmation() throws {
        let identity = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        for confirmedFirst in [true, false] {
            let h = makeHarness(settings: SettingsSnapshot(vipChannelTitles: ["개발팀"]))
            let msg = makeMsg(title: "개발팀 | 운영", body: "내용", deliveredDate: h.clock.now(), channelId: "101")
            if confirmedFirst { h.engine.confirmThreads([identity]) }
            h.engine.show(msg)
            if !confirmedFirst {
                #expect(h.engine.snapshot.cards.first?.isThread == false)
                #expect(h.engine.snapshot.cards.first?.isVIP == false)
                h.engine.confirmThreads([identity])
            }
            let card = try #require(h.engine.snapshot.cards.first)
            #expect(card.isThread && card.isVIP)
            #expect(card.messages.first?.id == msg.id)
            #expect(h.engine.recentHistory().first?.thread == identity)
            h.engine.show(makeMsg(title: msg.title, body: "내용", deliveredDate: h.clock.now(), channelId: "102"))
            #expect(h.engine.snapshot.cards.count == 2)
            h.engine.hideChannel(title: "개발팀")
            #expect(h.engine.snapshot.cards.map(\.channelId) == ["102"])
        }
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, hiddenChannelTitles: ["개발팀"]))
        let msg = makeMsg(title: "개발팀 | 운영", body: "내용", deliveredDate: h.clock.now(), channelId: "101")
        h.engine.show(msg)
        #expect(h.engine.visibleCount == 1)
        #expect(h.engine.confirmThreads([identity]).contains(.dismissBanner(msg.id)))
        #expect(h.engine.visibleCount == 0)
    }

    @Test("A reply that arrives twice keeps its first identity across banner, pause and snooze",
          arguments: ["banner", "paused", "snoozed", "board"])
    func repeatedDelivery(mode: String) throws {
        let h = makeHarness()
        h.store.update {
            $0.displayMode = mode == "banner" ? .banner : .dedicatedBoard
            $0.isPaused = mode == "paused"
        }
        let first = makeMsg(title: "팀 | 주제", body: "네", sender: "가", deliveredDate: h.clock.now(),
                            channelId: "8", seq: 6, confirmed: true)
        // The server sends it again, for example after a reconnect.
        let again = makeMsg(title: first.title, body: "네", sender: "가", deliveredDate: h.clock.now().addingTimeInterval(3),
                            channelId: "8", seq: 6, confirmed: true)
        h.engine.show(first)
        if mode == "snoozed" {
            let id = try #require(h.engine.snapshot.cards.first?.id)
            h.engine.snoozeCard(cardId: id, duration: 600)
        }
        #expect(h.engine.show(again).isEmpty)
        let snapshot = h.engine.snapshot
        #expect(snapshot.recentNotifications == [first])
        switch mode {
        case "banner": #expect(h.engine.dismissBanner(notificationId: first.id).count == 1)
        case "paused": #expect(snapshot.pausedArrivalCount == 1)
        case "snoozed":
            #expect(snapshot.cards.isEmpty)
            #expect(snapshot.snoozedCards.first?.card.messages == [first])
        default: #expect(snapshot.cards.first?.messages == [first])
        }
    }

    @Test("All snooze wake paths restore the group; closing removes board copies")
    func restoreGroupedBanners() throws {
        for action in ["one", "all", "due", "new"] {
            let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@호출"]))
            let messages = (1...3).map { makeMsg(title: "그룹", body: "글 \($0)", deliveredDate: h.clock.now().addingTimeInterval(Double($0)), channelId: "12") }
            h.engine.showBatch(Array(messages.prefix(2)))
            h.engine.snoozeCard(cardId: messages[0].id, duration: 60)
            let id = try #require(h.engine.snapshot.snoozedCards.first?.id)
            let effects: [BoardEffect]
            switch action {
            case "one": effects = h.engine.wakeSnoozedCard(cardId: id)
            case "all": effects = h.engine.wakeAllSnoozedCards()
            case "due":
                h.clock.advance(by: 61)
                effects = h.engine.wakeDueSnoozedCards()
            default: effects = h.engine.show(messages[2])
            }
            let shown = effects.compactMap { effect -> UUID? in
                if case .showBanner(let msg) = effect { return msg.id }
                return nil
            }
            #expect(shown == Array(messages.prefix(action == "new" ? 3 : 2)).map(\.id))
            if action == "all" { h.engine.dismissVisible() }
            else { h.engine.dismissBanner(notificationId: messages[0].id) }
            #expect(h.engine.snapshot.cards.isEmpty)
            #expect(h.engine.visibleCount == 0)
        }
    }

    @Test("Replay leaves paused arrivals outside selection for catch-up")
    func replayPausedSubset() {
        let h = makeHarness()
        h.store.update { $0.isPaused = true }
        for i in 1...6 {
            h.engine.show(makeMsg(title: "그룹 \(i)", body: "글 \(i)", deliveredDate: h.clock.now(), channelId: String(600 + i)))
        }
        h.engine.replayAllDisappeared()
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        h.engine.openPausedArrivals()
        #expect(h.engine.snapshot.cards.count == 6)
    }

    @Test("Parent-room permanent and temporary mute inherit to child threads and undo restores both")
    func parentRoomMuteAndTempMuteInheritToThreads() {
        let h = makeHarness()
        let now = h.clock.now()
        let parentRoom = "[팀] 백엔드"
        let threadTitle = "[팀] 백엔드 | 배포 이슈"
        let siblingThreadTitle = "[팀] 백엔드 | 장애 대응"
        let unrelatedTitle = "[팀] 프론트"

        let parentMsg = makeMsg(
            title: parentRoom,
            body: "박리드: 배포 확인",
            sender: "박리드",
            cleanBody: "배포 확인",
            priority: .group,
            deliveredDate: now,
            channelId: "100"
        )
        let childThreadMsg = makeMsg(
            title: threadTitle,
            body: "김개발: 패치 완료",
            sender: "김개발",
            cleanBody: "패치 완료",
            priority: .group,
            deliveredDate: now.addingTimeInterval(1),
            channelId: "9001", confirmed: true
        )
        let otherRoomMsg = makeMsg(
            title: unrelatedTitle,
            body: "이디자인: 시안 공유",
            sender: "이디자인",
            cleanBody: "시안 공유",
            priority: .group,
            deliveredDate: now.addingTimeInterval(2),
            channelId: "200"
        )
        _ = h.engine.showBatch([parentMsg, childThreadMsg, otherRoomMsg], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 3)

        // Permanent hide on parent room removes BOTH parent and child thread cards
        _ = h.engine.hideChannel(title: parentRoom)
        #expect(h.engine.snapshot.cards.map(\.title) == [unrelatedTitle])
        #expect(h.store.load().isChannelMuted(threadTitle, at: now, thread: childThreadMsg.thread))

        // New child thread reply arrives from sibling thread under same parent -> blocked
        let blockedSibling = makeMsg(
            title: siblingThreadTitle,
            body: "최테스터: 확인",
            sender: "최테스터",
            cleanBody: "확인",
            priority: .group,
            deliveredDate: now.addingTimeInterval(3),
            channelId: "9002", confirmed: true
        )
        _ = h.engine.showBatch([blockedSibling], bypassFilter: false)
        #expect(h.engine.snapshot.cards.map(\.title) == [unrelatedTitle])

        // Undo mute on parent room restores both parent and child thread cards
        _ = h.engine.undoMuteChannel(title: parentRoom)
        let restoredTitles = Set(h.engine.snapshot.cards.map(\.title))
        #expect(restoredTitles.contains(parentRoom))
        #expect(restoredTitles.contains(threadTitle))

        // Temporary mute on parent room also removes & blocks child thread, then undo restores both
        _ = h.engine.muteChannelTemporarily(title: parentRoom, duration: 3600)
        #expect(h.engine.snapshot.cards.map(\.title) == [unrelatedTitle])
        #expect(h.store.load().isChannelMuted(siblingThreadTitle, at: now.addingTimeInterval(10), thread: blockedSibling.thread))
        _ = h.engine.undoTemporaryMuteChannel(title: parentRoom)
        #expect(Set(h.engine.snapshot.cards.map(\.title)).contains(threadTitle))

        // Muting ONLY a specific thread leaves parent room and sibling thread unmuted
        _ = h.engine.hideChannel(title: threadTitle)
        #expect(h.store.load().isChannelMuted(threadTitle, at: now, thread: childThreadMsg.thread))
        #expect(!h.store.load().isChannelMuted(parentRoom, at: now))
        #expect(!h.store.load().isChannelMuted(siblingThreadTitle, at: now))
    }

    @Test("Parent-room VIP propagates to child thread cards, passes dmAndMentionOnly, and survives auto-expire")
    func parentRoomVIPInheritsToThreads() {
        let h = makeHarness(
            settings: SettingsSnapshot(
                filterMode: .dmAndMentionOnly,
                autoExpireOption: .hour1,
                keepHighPriorityOnAutoExpire: true,
                vipChannelTitles: ["[팀] 백엔드"]
            )
        )
        let now = h.clock.now()
        let threadReply = makeMsg(
            title: "[팀] 백엔드 | 긴급 핫픽스",
            body: "김개발: 롤백 준비",
            sender: "김개발",
            cleanBody: "롤백 준비",
            priority: .group,
            deliveredDate: now,
            channelId: "9100", confirmed: true
        )
        _ = h.engine.showBatch([threadReply], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.isVIP == true)

        // Advance past auto-expire (2 hours): VIP child thread card must survive
        h.clock.advance(by: 7200)
        _ = h.engine.pruneExpiredNotifications()
        #expect(h.engine.snapshot.cards.count == 1)

        // Toggling parent VIP off updates child thread card live and prunes under dmAndMentionOnly
        _ = h.engine.toggleVIPChannel(title: "[팀] 백엔드")
        #expect(h.engine.snapshot.cards.isEmpty)
    }

    @Test("A reply the watcher still lists as recent appears once in recent history")
    func recentCandidatesDoNotRepeatShownReply() {
        let h = makeHarness()
        let now = h.clock.now()
        let threadTitle = "[팀] 플랫폼 | 배포 점검"

        let shown = makeMsg(
            title: threadTitle,
            body: "김개발: 확인했습니다",
            sender: "김개발",
            cleanBody: "확인했습니다",
            priority: .group,
            deliveredDate: now,
            channelId: "9200",
            seq: 4,
            confirmed: true
        )
        _ = h.engine.showBatch([shown], bypassFilter: false)

        // The watcher's own copy has another ID, and an older reply was never shown.
        let listed = makeMsg(
            title: threadTitle,
            body: "김개발: 확인했습니다",
            sender: "김개발",
            cleanBody: "확인했습니다",
            priority: .group,
            deliveredDate: now,
            channelId: "9200",
            seq: 4,
            confirmed: true
        )
        let earlier = makeMsg(
            title: threadTitle, body: "이운영: 점검 시작", sender: "이운영", cleanBody: "점검 시작",
            deliveredDate: now.addingTimeInterval(-60), channelId: "9200", seq: 3, confirmed: true
        )
        let merged = h.engine.recentHistory(fallbackCandidates: [listed, earlier])
        #expect(merged.map(\.id) == [shown.id, earlier.id])
        #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == [shown.id])
    }

    @Test("Custom Quiet Hours with weekdaysOnly daytime window emits Sat 00:00 and Mon 00:00 weekend boundaries")
    func customQuietHoursWeekdaysDaytimeTransitions() {
        let cal = FakeCalendar().calendar
        // Friday 2026-11-27 14:00 KST (weekday 6)
        let fridayAfternoon = cal.date(from: DateComponents(
            timeZone: cal.timeZone, year: 2026, month: 11, day: 27, hour: 14, minute: 0
        ))!
        let nextFromFri = QuietHoursOption.custom.nextTransitionDate(
            after: fridayAfternoon,
            calendar: cal,
            customStartMinute: 12 * 60,
            customEndMinute: 13 * 60,
            customWeekdaysOnly: true
        )
        let satMidnight = cal.date(from: DateComponents(
            timeZone: cal.timeZone, year: 2026, month: 11, day: 28, hour: 0, minute: 0, second: 1
        ))!
        let isFriQuiet = QuietHoursOption.custom.isQuiet(
            at: fridayAfternoon,
            calendar: cal,
            customStartMinute: 12 * 60,
            customEndMinute: 13 * 60,
            customWeekdaysOnly: true
        )
        let isSatQuiet = QuietHoursOption.custom.isQuiet(
            at: satMidnight,
            calendar: cal,
            customStartMinute: 12 * 60,
            customEndMinute: 13 * 60,
            customWeekdaysOnly: true
        )
        #expect(!isFriQuiet)
        #expect(isSatQuiet)
        #expect(nextFromFri == satMidnight)

        // From Saturday 10:00 (isQuiet = true), next transition must be Monday 00:00:01 (isQuiet = false)
        let satMorning = cal.date(from: DateComponents(
            timeZone: cal.timeZone, year: 2026, month: 11, day: 28, hour: 10, minute: 0
        ))!
        let monMidnight = cal.date(from: DateComponents(
            timeZone: cal.timeZone, year: 2026, month: 11, day: 30, hour: 0, minute: 0, second: 1
        ))!
        let nextFromSat = QuietHoursOption.custom.nextTransitionDate(
            after: satMorning,
            calendar: cal,
            customStartMinute: 12 * 60,
            customEndMinute: 13 * 60,
            customWeekdaysOnly: true
        )
        #expect(nextFromSat == monMidnight)
    }

    @Test func customQuietHoursResumeAtFallBack() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let iso = ISO8601DateFormatter()
        let first0145 = try #require(iso.date(from: "2026-11-01T05:45:00Z"))
        let rollback = try #require(iso.date(from: "2026-11-01T06:00:00Z"))
        let second0130 = try #require(iso.date(from: "2026-11-01T06:30:00Z"))
        let option = QuietHoursOption.custom

        func quiet(at date: Date) -> Bool {
            option.isQuiet(at: date, calendar: calendar, customStartMinute: 30, customEndMinute: 90)
        }

        #expect(!quiet(at: first0145))
        #expect(!quiet(at: rollback.addingTimeInterval(-1)))
        #expect(quiet(at: rollback))
        #expect(!quiet(at: second0130))
        let next = try #require(option.nextTransitionDate(
            after: first0145, calendar: calendar, customStartMinute: 30, customEndMinute: 90
        ))
        #expect((rollback...rollback.addingTimeInterval(1)).contains(next))
    }

    @Test("Custom quiet hours schedule both occurrences of a repeated wall-clock interval")
    func customQuietHoursRepeatedHourTransitions() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let formatter = ISO8601DateFormatter()
        func date(_ utc: String) throws -> Date {
            try #require(formatter.date(from: utc))
        }
        func next(_ now: Date) -> Date? {
            QuietHoursOption.custom.nextTransitionDate(
                after: now, calendar: calendar, customStartMinute: 75, customEndMinute: 90
            )
        }
        func isQuiet(_ now: Date) -> Bool {
            QuietHoursOption.custom.isQuiet(
                at: now, calendar: calendar, customStartMinute: 75, customEndMinute: 90
            )
        }

        let firstStart = try date("2026-11-01T05:15:01Z")
        let firstEnd = try date("2026-11-01T05:30:01Z")
        let afterFirstEnd = try date("2026-11-01T05:45:00Z")
        let secondStart = try date("2026-11-01T06:15:01Z")
        let secondEnd = try date("2026-11-01T06:30:01Z")

        #expect(next(firstStart) == firstEnd)
        #expect(!isQuiet(afterFirstEnd))
        #expect(isQuiet(secondStart))
        #expect(!isQuiet(secondEnd))
        #expect(next(afterFirstEnd) == secondStart)
        #expect(next(secondStart) == secondEnd)
    }

    @Test func customQuietHoursRepeatedHalfHourTransitions() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Australia/Lord_Howe"))
        let formatter = ISO8601DateFormatter()
        let firstEnd = try #require(formatter.date(from: "2026-04-04T14:50:01Z"))
        let secondStart = try #require(formatter.date(from: "2026-04-04T15:15:01Z"))
        let secondEnd = try #require(formatter.date(from: "2026-04-04T15:20:01Z"))

        func next(_ now: Date) -> Date? {
            QuietHoursOption.custom.nextTransitionDate(
                after: now, calendar: calendar, customStartMinute: 105, customEndMinute: 110
            )
        }

        #expect(next(firstEnd) == secondStart)
        #expect(next(secondStart) == secondEnd)
    }

    @Test func customQuietHoursSkipMissingSpringBoundaries() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        let formatter = ISO8601DateFormatter()
        let beforeJump = try #require(formatter.date(from: "2026-03-08T06:45:00Z"))
        let jump = try #require(formatter.date(from: "2026-03-08T07:00:00Z"))
        let nextDayStart = try #require(formatter.date(from: "2026-03-09T06:15:01Z"))

        #expect(QuietHoursOption.custom.nextTransitionDate(
            after: beforeJump, calendar: calendar, customStartMinute: 135, customEndMinute: 195
        ) == jump)
        #expect(QuietHoursOption.custom.nextTransitionDate(
            after: beforeJump, calendar: calendar, customStartMinute: 135, customEndMinute: 150
        ) == nextDayStart)
    }

    @Test("Equal custom quiet hours endpoints leave weekend-only transitions")
    func customQuietHoursEqualEndpointsWeekendTransitions() throws {
        let calendar = FakeCalendar().calendar
        let quietHours = QuietHoursOption.custom
        let noon = 12 * 60
        let friday = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 14)))
        let saturday = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, second: 1)))
        let monday = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, second: 1)))

        #expect(!quietHours.isQuiet(at: friday, calendar: calendar, customStartMinute: noon, customEndMinute: noon, customWeekdaysOnly: true))
        #expect(quietHours.isQuiet(at: saturday, calendar: calendar, customStartMinute: noon, customEndMinute: noon, customWeekdaysOnly: true))
        #expect(!quietHours.isQuiet(at: monday, calendar: calendar, customStartMinute: noon, customEndMinute: noon, customWeekdaysOnly: true))
        #expect(quietHours.nextTransitionDate(after: friday, calendar: calendar, customStartMinute: noon, customEndMinute: noon, customWeekdaysOnly: true) == saturday)
        #expect(quietHours.nextTransitionDate(after: saturday, calendar: calendar, customStartMinute: noon, customEndMinute: noon, customWeekdaysOnly: true) == monday)
        #expect(quietHours.nextTransitionDate(after: friday, calendar: calendar, customStartMinute: noon, customEndMinute: noon) == nil)
    }

    @Test("mutedKeywords immediately prunes existing cards in priorityAll, reads a message's attachment, and filters paused catch-up & recent history")
    func mutedKeywordsFullParity() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let now = h.clock.now()

        let noisyMsg = makeMsg(
            title: "[알림] CI 채널",
            body: "빌드봇: [광고] 정기 점검 안내",
            sender: "빌드봇",
            cleanBody: "[광고] 정기 점검 안내",
            priority: .group,
            deliveredDate: now,
            channelId: "300"
        )
        let mentionOverrideMsg = makeMsg(
            title: "[팀] 백엔드",
            body: "박리드: [광고] @김개발 확인 필요",
            sender: "박리드",
            cleanBody: "[광고] @김개발 확인 필요",
            priority: .mention,
            deliveredDate: now.addingTimeInterval(1),
            channelId: "301"
        )
        _ = h.engine.showBatch([noisyMsg, mentionOverrideMsg], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)

        // Updating mutedKeywords in Settings must prune noisyMsg immediately even in .priorityAll, while preserving .mention
        h.store.update { $0.mutedKeywords = ["[광고]"] }
        _ = h.engine.applyFilterChanges()
        #expect(h.engine.snapshot.cards.map(\.channelId) == ["301"])

        // A keyword in the attachment of a new group message keeps it off the board
        var attCandidate = makeMsg(
            title: "[팀] 디자인",
            body: "새 게시물",
            sender: nil,
            cleanBody: "새 게시물",
            priority: .group,
            deliveredDate: now.addingTimeInterval(2),
            channelId: "302"
        )
        attCandidate.attachment = NotificationAttachment(title: "[광고] 프로모션", text: "상세 내용", titleLink: nil, colorHex: nil)
        _ = h.engine.showBatch([attCandidate], bypassFilter: false)
        #expect(!h.engine.snapshot.cards.contains(where: { $0.channelId == "302" }))

        // Recent history excludes muted keyword item once mutedKeywords updated
        let recents = h.engine.recentHistory(fallbackCandidates: [noisyMsg])
        #expect(!recents.contains(where: { $0.title == "[알림] CI 채널" }))

        // Paused arrival recorded BEFORE keyword added, then openPausedArrivals AFTER keyword added must filter it
        h.store.update {
            $0.mutedKeywords = []
            $0.isPaused = true
        }
        let pausedMsg = makeMsg(
            title: "[팀] 공지",
            body: "이디자인: [스팸성] 안내",
            sender: "이디자인",
            cleanBody: "[스팸성] 안내",
            priority: .group,
            deliveredDate: now.addingTimeInterval(3),
            channelId: "303"
        )
        _ = h.engine.showBatch([pausedMsg], bypassFilter: false)
        h.store.update {
            $0.isPaused = false
            $0.mutedKeywords = ["[스팸성]"]
        }
        _ = h.engine.openPausedArrivals()
        #expect(!h.engine.snapshot.cards.contains(where: { $0.channelId == "303" }))
    }

    @Test("Waking snoozed card in banner mode does not leak card into board cards when dismissed")
    func bannerModeSnoozeWakeDoesNotLeakIntoBoardCards() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let now = h.clock.now()
        let msg = makeMsg(
            title: "이디자인",
            body: "확인 부탁",
            sender: nil,
            cleanBody: "확인 부탁",
            priority: .dm,
            deliveredDate: now,
            channelId: "400"
        )
        _ = h.engine.showBatch([msg], bypassFilter: false)
        let snoozeEffects = h.engine.snoozeCard(cardId: msg.id, duration: 1800)
        #expect(snoozeEffects.contains(.dismissBanner(msg.id)))
        #expect(h.engine.snapshot.snoozedCards.count == 1)

        h.clock.advance(by: 1801)
        let wakeEffects = h.engine.wakeDueSnoozedCards()
        #expect(wakeEffects.contains(.showBanner(msg)))
        _ = h.engine.dismissBanner(notificationId: msg.id)
        _ = h.engine.setDisplayMode(.dedicatedBoard)
        #expect(h.engine.snapshot.cards.isEmpty)

        // Manual wakeSnoozedCard in banner mode + dismissBanner also leaves board cards empty
        _ = h.engine.setDisplayMode(.banner)
        let duplicate = h.engine.showBatch([msg], bypassFilter: false)
        #expect(!duplicate.contains(.showBanner(msg)))
        #expect(h.engine.replayNotification(id: msg.id).contains(.showBanner(msg)))
        _ = h.engine.snoozeCard(cardId: msg.id, duration: 600)
        guard let manualWakeId = h.engine.snapshot.snoozedCards.first?.id else {
            Issue.record("Explicit replay must allow a new snooze")
            return
        }
        let manualWakeEffects = h.engine.wakeSnoozedCard(cardId: manualWakeId)
        #expect(manualWakeEffects.contains(.showBanner(msg)))
        _ = h.engine.dismissBanner(notificationId: msg.id)
        _ = h.engine.setDisplayMode(.dedicatedBoard)
        #expect(h.engine.snapshot.cards.isEmpty)
    }

    @Test("Banner-mode broadcast-bot downgrade preserves VIP rooms; a paused arrival is recorded without effects")
    func remainingCoreEdgeCasesParity() {
        // 1. Broadcast-bot downgrade in .banner mode honors VIP
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .banner,
            filterMode: .humanOnly,
            vipChannelTitles: ["장애 알림방"]
        ))
        let now = h.clock.now()
        let first = makeMsg(
            title: "장애 알림방",
            body: "[배포] v1.0 완료",
            sender: nil,
            cleanBody: "[배포] v1.0 완료",
            priority: .dm,
            deliveredDate: now,
            channelId: "500"
        )
        let second = makeMsg(
            title: "장애 알림방",
            body: "[경고] 디스크 90%",
            sender: nil,
            cleanBody: "[경고] 디스크 90%",
            priority: .dm,
            deliveredDate: now.addingTimeInterval(1),
            channelId: "500"
        )
        _ = h.engine.showBatch([first], bypassFilter: false)
        let secondEffects = h.engine.showBatch([second], bypassFilter: false)
        #expect(!secondEffects.contains(.dismissBanner(first.id)))
        #expect(secondEffects.contains(where: { if case .showBanner(let n) = $0 { return n.id == second.id }; return false }))

        // 2. Paused showBatch records pausedArrivalCount & summary cleanly without spurious effects
        let paused = makeHarness(settings: SettingsSnapshot(isPaused: true))
        let pausedEffects = paused.engine.showBatch([
            makeMsg(
                title: "이디자인",
                body: "일시정지 도착",
                sender: "이디자인",
                cleanBody: "일시정지 도착",
                priority: .dm,
                deliveredDate: now.addingTimeInterval(5),
                channelId: "888999"
            )
        ], bypassFilter: false)
        #expect(pausedEffects.isEmpty)
        #expect(paused.engine.snapshot.pausedArrivalCount == 1)
        #expect(paused.engine.snapshot.pausedCatchUpSummary?.contains("1건") == true)
    }

    // MARK: - Thread titles and read sync

    /// One thread under the three forms its title has been stored in: cut at 128 UTF-16 (old macOS banners),
    /// Dooray's `노티 ::` log line (full text, but `$$` logged as `$`), and the thread feed (60-char topic snippet).
    private enum ThreadTitles {
        static let parent = "개발팀 공지방"
        static let rootText = "★☆긴급 점검 안내☆★ 배포 비용 $$절감$$ 관련\n☞오늘 18시 이후☜ 서버 재시작 예정이며 관련 서비스가 잠시 중단됩니다 ♬참고♬ 바랍니다!!\n※주의※ 작업 중 배포 금지 ◈문의는 담당자에게◈\n☞ https://example.com/notice/maintenance-2026 ☜"
        static var osFull: String { "\(parent) | \(rootText)" }
        static var osBanner: String { String(decoding: Array(osFull.utf16.prefix(128)), as: UTF16.self) }
        static var noti: String { osFull.replacingOccurrences(of: "$$", with: "$") }
        static var feedSnippet: String {
            let collapsed = rootText.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
            return "\(parent) | \(collapsed.prefix(ChannelTitleMatcher.threadFeedTopicSnippetLength))\(ChannelTitleMatcher.threadFeedTruncationMarker)"
        }
        static let sibling = "개발팀 공지방 | ★☆긴급 점검 안내☆★ 어제 작업 결과 공유드립니다"
        static let parentChannelId = "100100"
        static let threadChannelId = "300300"
    }

    @Test("ChannelTitleMatcher pairs an OS-truncated thread title with its `$`-collapsed log title and feed snippet, never with parent or sibling")
    func threadTitleSourcesMatchEachOther() {
        #expect(ThreadTitles.osFull.utf16.count > 128)
        #expect(ThreadTitles.osBanner.utf16.count == 128)
        #expect(ChannelTitleMatcher.titlesMatch(ThreadTitles.osBanner, ThreadTitles.noti))

        #expect(ChannelTitleMatcher.threadTitlesMatch(ThreadTitles.osBanner, ThreadTitles.feedSnippet))
        #expect(ChannelTitleMatcher.threadTitlesMatch(ThreadTitles.noti, ThreadTitles.feedSnippet))
        #expect(ChannelTitleMatcher.threadTitlesMatch("[DEMO] \(ThreadTitles.osBanner)", ThreadTitles.feedSnippet))

        #expect(!ChannelTitleMatcher.threadTitlesMatch(ThreadTitles.parent, ThreadTitles.feedSnippet))
        #expect(!ChannelTitleMatcher.threadTitlesMatch(ThreadTitles.sibling, ThreadTitles.feedSnippet))
        #expect(!ChannelTitleMatcher.threadTitlesMatch(ThreadTitles.sibling, ThreadTitles.osBanner))
        #expect(!ChannelTitleMatcher.threadTitlesMatch("다른 방 | \(ThreadTitles.rootText)", ThreadTitles.feedSnippet))
        // A short complete topic is never treated as a truncated prefix of a longer sibling topic.
        #expect(!ChannelTitleMatcher.threadTitlesMatch("개발팀 공지방 | 점검 안내", "개발팀 공지방 | 점검 안내 후속 일정"))
        // A complete 40+ character topic is not a truncation of a longer sibling topic either.
        let completeTopic = "개발팀 공지방 | 2026년 하반기 정기 점검 일정 안내 및 서비스 영향 범위 공유 드립니다 참고 바랍니다"
        #expect(!ChannelTitleMatcher.threadTitlesMatch(completeTopic, "\(completeTopic) 후속 조치 결과"))
        // Nor is a complete topic whose length happens to equal the feed snippet length.
        let sixtyCharTopic = String(repeating: "가", count: ChannelTitleMatcher.threadFeedTopicSnippetLength)
        #expect(!ChannelTitleMatcher.threadTitlesMatch("개발팀 공지방 | \(sixtyCharTopic)", "개발팀 공지방 | \(sixtyCharTopic) 후속"))
        #expect(ChannelTitleMatcher.threadTitlesMatch("개발팀 공지방 | \(sixtyCharTopic)…", "개발팀 공지방 | \(sixtyCharTopic) 후속"))
        // A thread hidden under its pre-marker snippet title keeps matching the marked title.
        let legacySnippet = String(ThreadTitles.feedSnippet.dropLast())
        #expect(ChannelTitleMatcher.threadTitlesMatch(legacySnippet, ThreadTitles.feedSnippet))
        // Room names ending in an ellipsis are different rooms.
        #expect(!ChannelTitleMatcher.titlesMatch("개발팀 공지", "개발팀 공지…"))
    }

    @Test("Hiding a thread with a literal ellipsis does not hide its siblings")
    func hidingLiteralEllipsisThreadKeepsSiblingsVisible() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let now = h.clock.now()
        let hidden = makeMsg(
            title: "개발팀 | 점검…", body: "첫 답글", deliveredDate: now,
            channelId: "300300", confirmed: true
        )
        _ = h.engine.showBatch([hidden], bypassFilter: false)
        #expect(h.engine.visibleCount == 1)
        _ = h.engine.hideChannel(title: hidden.title)
        #expect(h.engine.visibleCount == 0)

        let siblings = ["점검", "점검 결과"].enumerated().map { offset, topic in
            makeMsg(
                title: "개발팀 | \(topic)", body: "다른 글타래 \(offset)",
                deliveredDate: now.addingTimeInterval(Double(offset + 1)), channelId: String(300301 + offset),
                confirmed: true
            )
        }
        _ = h.engine.showBatch(siblings, bypassFilter: false)
        #expect(h.engine.visibleCount == 2)
    }

    @Test("Feed and OS title cuts require evidence of the source's length limit")
    func onlyRecognizesSupportedThreadTitleCuts() {
        let topic = String(repeating: "가", count: 59)
        #expect(ChannelTitleMatcher.threadTitlesMatch("개발팀 | \(topic)…", "개발팀 | \(topic) 후속"))
        #expect(!ChannelTitleMatcher.threadTitlesMatch("개발팀 | \(topic)", "개발팀 | \(topic) 후속"))

        let fullTitle = "개발팀 | " + String(repeating: "가", count: 150)
        let osCut = String(fullTitle.prefix(128))
        #expect(ChannelTitleMatcher.threadTitlesMatch(osCut, fullTitle))
        #expect(ChannelTitleMatcher.threadTitlesMatch("[DEMO] \(osCut)", fullTitle))
        #expect(!ChannelTitleMatcher.threadTitlesMatch(String(fullTitle.prefix(127)), fullTitle))
        #expect(!ChannelTitleMatcher.threadTitlesMatch(String(fullTitle.prefix(129)), fullTitle))
    }

    @Test("The message parser preserves the contents of fenced JSON")
    func parserPreservesFencedJSONContent() {
        let json = #"{"type":0,"text":"[@팀](dooray://123/members/45)"}"#
        let parsed = MessageParser.parse(body: "예시: ```json\n{\n  \"text\": \(json)\n}\n```\n[@팀](dooray://123/members/45)")
        #expect(parsed.sender == "예시")
        #expect(parsed.cleanBody == "{\n  \"text\": \(json)\n}\n@팀")
        #expect(MessageParser.parse(body: "예시: [@팀](dooray://123/members/45)").cleanBody == "@팀")
    }

    @Test("A thread banner opens its thread, and reading the thread dismisses it")
    func threadBannerOpensItsThread() {
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: .banner,
                doorayMemberId: "123456",
                useDeepLinkOnCardClick: true
            ),
            deepLinkResolver: ContractDeepLinkResolver(apiHost: "example.dooray.com")
        )
        let now = h.clock.now()
        let clicked = makeMsg(title: ThreadTitles.feedSnippet, body: "김개발: 확인했습니다", sender: "김개발", cleanBody: "확인했습니다", deliveredDate: now, seq: 1, confirmed: true)
        let grouped = makeMsg(title: ThreadTitles.feedSnippet, body: "박리드: 결과 첨부", sender: "박리드", cleanBody: "결과 첨부", deliveredDate: now, seq: 2, confirmed: true)
        let pending = makeMsg(title: ThreadTitles.feedSnippet, body: "이운영: 저도 확인", sender: "이운영", cleanBody: "저도 확인", deliveredDate: now.addingTimeInterval(1), seq: 3, confirmed: true)
        _ = h.engine.showBatch([clicked, grouped], bypassFilter: false)

        let clickEffects = h.engine.activateCard(cardId: clicked.id, optionPressed: false)
        let threadURL = URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/\(ThreadTitles.threadChannelId)?memberId=123456")!
        #expect(clickEffects.contains(.executeBannerActivation(.openDeepLink(threadURL), notificationId: clicked.id)))
        #expect(h.engine.visibleCount == 1)
        let dismissed = h.engine.bannerActivationDidSucceed(notificationId: clicked.id)
        #expect(dismissed.contains(.dismissBanner(clicked.id)))
        #expect(dismissed.contains(.dismissBanner(grouped.id)))
        #expect(h.engine.visibleCount == 0)

        // Local dismissal is not a read receipt: the original can be explicitly replayed.
        h.engine.replayNotification(id: grouped.id)
        #expect(h.engine.visibleCount == 1)
        _ = h.engine.showBatch([pending], bypassFilter: false)
        let readEffects = h.engine.markThreadRead(channelId: ThreadTitles.threadChannelId, through: 3)
        #expect(readEffects.contains(.dismissBanner(grouped.id)))
        #expect(readEffects.contains(.dismissBanner(pending.id)))
    }

    @Test("A thread read dismisses that thread's banner, card, snoozed card, and paused arrival but keeps parent room and sibling thread")
    func threadReadDismissesOnlyItsThread() {
        let id = ThreadTitles.threadChannelId

        // Banner mode
        let hb = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let now = hb.clock.now()
        let threadBanner = makeMsg(title: ThreadTitles.feedSnippet, body: "김개발: 확인", sender: "김개발", cleanBody: "확인", deliveredDate: now, seq: 1, confirmed: true)
        let siblingBanner = makeMsg(title: ThreadTitles.sibling, body: "이운영: 결과 첨부", sender: "이운영", cleanBody: "결과 첨부", deliveredDate: now, seq: 1, confirmed: true)
        let parentBanner = makeMsg(title: ThreadTitles.parent, body: "박리드: 공지 확인", sender: "박리드", cleanBody: "공지 확인", deliveredDate: now, channelId: ThreadTitles.parentChannelId, seq: 1)
        _ = hb.engine.showBatch([threadBanner], bypassFilter: false)
        _ = hb.engine.showBatch([siblingBanner], bypassFilter: false)
        _ = hb.engine.showBatch([parentBanner], bypassFilter: false)
        let bannerRead = hb.engine.markThreadRead(channelId: id, through: 1)
        #expect(bannerRead.contains(.dismissBanner(threadBanner.id)))
        #expect(!bannerRead.contains(.dismissBanner(siblingBanner.id)))
        #expect(!bannerRead.contains(.dismissBanner(parentBanner.id)))

        // Board mode: snoozed + live cards
        let h = makeHarness()
        let first = makeMsg(title: ThreadTitles.feedSnippet, body: "김개발: 1차", sender: "김개발", cleanBody: "1차", deliveredDate: now, seq: 1, confirmed: true)
        _ = h.engine.showBatch([first], bypassFilter: false)
        let snoozeTarget = h.engine.snapshot.cards[0]
        #expect(snoozeTarget.channelId == id)
        _ = h.engine.snoozeCard(cardId: snoozeTarget.id, duration: 1800)
        #expect(h.engine.snapshot.snoozedCards.count == 1)
        let sibling = makeMsg(title: ThreadTitles.sibling, body: "이운영: 결과", sender: "이운영", cleanBody: "결과", deliveredDate: now.addingTimeInterval(1), seq: 1, confirmed: true)
        var parent = makeMsg(title: ThreadTitles.parent, body: "박리드: 공지", sender: "박리드", cleanBody: "공지", deliveredDate: now.addingTimeInterval(2), channelId: ThreadTitles.parentChannelId, seq: 1)
        parent.roomReadAccountGeneration = 0
        _ = h.engine.showBatch([sibling, parent], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)

        h.engine.markThreadRead(channelId: id, through: 1)
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(Set(h.engine.snapshot.cards.map(\.title)) == [ThreadTitles.sibling, ThreadTitles.parent])

        // The same account reads the parent room past the reply's sequence: the thread keeps its own card
        var second = makeMsg(title: ThreadTitles.feedSnippet, body: "김개발: 2차", sender: "김개발", cleanBody: "2차", deliveredDate: now.addingTimeInterval(3), seq: 2, confirmed: true)
        second.roomReadAccountGeneration = 0
        _ = h.engine.showBatch([second], bypassFilter: false)
        h.engine.markRoomsRead([RoomReadReceipt(channelId: ThreadTitles.parentChannelId, through: 2)], tenantHost: nil, accountGeneration: 0)
        #expect(Set(h.engine.snapshot.cards.map(\.title)) == [ThreadTitles.sibling, ThreadTitles.feedSnippet])

        h.engine.markThreadRead(channelId: id, through: 2, accountGeneration: 0)
        #expect(h.engine.snapshot.cards.map(\.title) == [ThreadTitles.sibling])

        // Paused arrivals
        h.store.update { $0.isPaused = true }
        let pausedThread = makeMsg(title: ThreadTitles.feedSnippet, body: "김개발: 3차", sender: "김개발", cleanBody: "3차", deliveredDate: now.addingTimeInterval(4), seq: 3, confirmed: true)
        let pausedSibling = makeMsg(title: ThreadTitles.sibling, body: "이운영: 추가", sender: "이운영", cleanBody: "추가", deliveredDate: now.addingTimeInterval(5), seq: 2, confirmed: true)
        _ = h.engine.showBatch([pausedThread, pausedSibling], bypassFilter: false)
        #expect(h.engine.snapshot.pausedArrivalCount == 2)
        h.engine.markThreadRead(channelId: id, through: 3)
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
    }

    // MARK: - Multi-line thread topics

    @Test("Thread topic and display title of a multi-line thread title are single-line; parent stays as-is")
    func multiLineThreadTitleDisplaysOnOneLine() {
        let collapsedRoot = ChannelTitleMatcher.collapseWhitespace(ThreadTitles.rootText)
        let split = ChannelTitleMatcher.splitThreadTitle(ThreadTitles.osFull)
        #expect(split?.parentRoom == ThreadTitles.parent)
        #expect(split?.threadTopic == collapsedRoot)
        #expect(ChannelTitleMatcher.displayTitle(ThreadTitles.osFull) == "\(ThreadTitles.parent) | \(collapsedRoot)")
        #expect(ChannelTitleMatcher.displayTitle(ThreadTitles.osFull, hidingThreadTopic: true) == ThreadTitles.parent)
        #expect(ChannelTitleMatcher.displayTitle("  일반 대화방 ", hidingThreadTopic: true) == "일반 대화방")
        #expect(!ChannelTitleMatcher.displayTitle(ThreadTitles.osBanner).contains("\n"))
    }

    @Test("A hidden or muted raw multi-line thread title still hides that thread")
    func rawMultiLineHiddenTitleStillMatches() {
        let hidden = makeHarness(settings: SettingsSnapshot(hiddenChannelTitles: [ThreadTitles.osFull]))
        let now = hidden.clock.now()
        _ = hidden.engine.showBatch([makeMsg(title: ThreadTitles.osFull, body: "김개발: 확인", deliveredDate: now, confirmed: true)], bypassFilter: false)
        #expect(hidden.engine.snapshot.cards.isEmpty)

        let muted = makeHarness(settings: SettingsSnapshot(mutedUntilByTitle: [ThreadTitles.osFull: now.addingTimeInterval(3600)]))
        _ = muted.engine.showBatch([makeMsg(title: ThreadTitles.osFull, body: "김개발: 확인", deliveredDate: now, confirmed: true)], bypassFilter: false)
        #expect(muted.engine.snapshot.cards.isEmpty)
    }

    // MARK: - Thread banner coalescing across title forms

    @Test("A thread's replies are one conversation under any title, and another thread's never are")
    func threadConversationIgnoresTitleForm() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func msg(_ title: String, _ channelId: String, isTest: Bool = false) -> DoorayNotification {
            makeMsg(title: title, body: "김개발: 확인", deliveredDate: now, isTest: isTest, channelId: channelId, confirmed: true)
        }
        let id = ThreadTitles.threadChannelId
        #expect(msg(ThreadTitles.osBanner, id).isSameConversation(as: msg(ThreadTitles.feedSnippet, id)))
        #expect(msg(ThreadTitles.feedSnippet, id).isSameConversation(as: msg(ThreadTitles.osBanner, id)))
        #expect(!msg(ThreadTitles.sibling, "300301").isSameConversation(as: msg(ThreadTitles.osBanner, id)))
        #expect(!msg(ThreadTitles.osBanner, id).isSameConversation(as: msg(ThreadTitles.osBanner, "300301")))
        #expect(!msg(ThreadTitles.osBanner, id).isSameConversation(as: msg(ThreadTitles.feedSnippet, "300301")))
        #expect(!msg(ThreadTitles.osBanner, id, isTest: true).isSameConversation(as: msg(ThreadTitles.osBanner, id)))
        #expect(!msg(ThreadTitles.parent, ThreadTitles.parentChannelId).isSameConversation(as: msg(ThreadTitles.feedSnippet, id)))
    }

    @Test("Banner mode shows one banner for a thread delivered under two forms of its title")
    func threadBannerCoalescesAcrossTitleSources() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let now = h.clock.now()
        let osBanner = makeMsg(title: ThreadTitles.osBanner, body: "김개발: 1차", deliveredDate: now, channelId: ThreadTitles.threadChannelId, confirmed: true)
        let feedReply = makeMsg(title: ThreadTitles.feedSnippet, body: "이운영: 2차", deliveredDate: now.addingTimeInterval(1), channelId: ThreadTitles.threadChannelId, confirmed: true)
        let sibling = makeMsg(title: ThreadTitles.sibling, body: "박리드: 다른 글타래", deliveredDate: now.addingTimeInterval(2), channelId: "300301", confirmed: true)
        _ = h.engine.showBatch([osBanner], bypassFilter: false)
        _ = h.engine.showBatch([feedReply], bypassFilter: false)
        #expect(h.engine.visibleCount == 1)
        _ = h.engine.showBatch([sibling], bypassFilter: false)
        #expect(h.engine.visibleCount == 2)

        let dismissed = h.engine.dismissBanner(notificationId: osBanner.id)
        #expect(dismissed.contains(.dismissBanner(feedReply.id)))
        #expect(!dismissed.contains(.dismissBanner(sibling.id)))
        #expect(h.engine.visibleCount == 1)
    }

    @Test("ChannelTitleMatcher.matchesRoomOrParent matches OS-truncated and feed-snippet thread titles without loosening siblings or ellipsis rooms")
    func matchesRoomOrParentMatchesTruncatedThreadTitles() {
        #expect(ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: ThreadTitles.osBanner, targetTitle: ThreadTitles.feedSnippet, thread: ThreadIdentity(channelId: "300300", parentRoom: ThreadTitles.parent, topic: "주제")))
        #expect(ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: ThreadTitles.feedSnippet, targetTitle: ThreadTitles.osBanner, thread: ThreadIdentity(channelId: "300300", parentRoom: ThreadTitles.parent, topic: "주제")))
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: ThreadTitles.sibling, targetTitle: ThreadTitles.feedSnippet, thread: ThreadIdentity(channelId: "300300", parentRoom: ThreadTitles.parent, topic: "주제")))
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: ThreadTitles.sibling, targetTitle: ThreadTitles.osBanner, thread: ThreadIdentity(channelId: "300300", parentRoom: ThreadTitles.parent, topic: "주제")))
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: "개발팀 공지", targetTitle: "개발팀 공지…"))
        #expect(!ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: "개발팀 공지…", targetTitle: "개발팀 공지"))
    }

    @Test("Muting, unmuting, or toggling VIP on a thread banner operates symmetrically across the cut and feed forms of its title")
    func coalescedThreadBannerMuteUnmuteAndVIPParity() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let now = h.clock.now()

        let osMsg = makeMsg(title: ThreadTitles.osBanner, body: "김개발: 1차", sender: "김개발", cleanBody: "1차", deliveredDate: now, channelId: nil, confirmed: true)
        let feedMsg = makeMsg(title: ThreadTitles.feedSnippet, body: "이운영: 2차", sender: "이운영", cleanBody: "2차", deliveredDate: now.addingTimeInterval(1), channelId: nil, confirmed: true)
        _ = h.engine.showBatch([osMsg], bypassFilter: false)
        _ = h.engine.showBatch([feedMsg], bypassFilter: false)
        #expect(h.engine.visibleCount == 1)

        // Hide using the newest (feed-snippet) title: both coalesced messages must dismiss and future OS-cut arrival stays muted.
        let hideEffects = h.engine.hideChannel(title: ThreadTitles.feedSnippet)
        #expect(hideEffects.contains(.dismissBanner(osMsg.id)))
        #expect(hideEffects.contains(.dismissBanner(feedMsg.id)))
        #expect(h.engine.visibleCount == 0)

        let mutedArrival = makeMsg(title: ThreadTitles.osBanner, body: "박리드: 3차", sender: "박리드", cleanBody: "3차", deliveredDate: now.addingTimeInterval(2), channelId: nil, confirmed: true)
        let mutedEffects = h.engine.showBatch([mutedArrival], bypassFilter: false)
        #expect(!mutedEffects.contains(where: { if case .showBanner = $0 { return true }; return false }))

        // Undoing hide via the OS-truncated title clears the stored feed-snippet title cleanly.
        _ = h.engine.undoMuteChannel(title: ThreadTitles.osBanner)
        #expect(h.store.load().hiddenChannelTitles.isEmpty)

        // Temporary mute / unmute symmetry across feed-snippet and OS-truncated titles.
        let tempBanner1 = makeMsg(title: ThreadTitles.osBanner, body: "김개발: 4차", sender: "김개발", cleanBody: "4차", deliveredDate: now.addingTimeInterval(3), channelId: nil, confirmed: true)
        let tempBanner2 = makeMsg(title: ThreadTitles.feedSnippet, body: "이운영: 5차", sender: "이운영", cleanBody: "5차", deliveredDate: now.addingTimeInterval(4), channelId: nil, confirmed: true)
        _ = h.engine.showBatch([tempBanner1, tempBanner2], bypassFilter: false)
        let tempMuteEffects = h.engine.muteChannelTemporarily(title: ThreadTitles.feedSnippet, duration: 3600)
        #expect(tempMuteEffects.contains(.dismissBanner(tempBanner1.id)))
        #expect(tempMuteEffects.contains(.dismissBanner(tempBanner2.id)))
        _ = h.engine.unmuteTemporaryChannel(title: ThreadTitles.osBanner)
        #expect(h.store.load().mutedUntilByTitle.isEmpty)

        _ = h.engine.muteChannelTemporarily(title: ThreadTitles.feedSnippet, duration: 3600)
        _ = h.engine.undoTemporaryMuteChannel(title: ThreadTitles.osBanner)
        #expect(h.store.load().mutedUntilByTitle.isEmpty)

        // VIP toggle symmetry: toggling VIP with OS-cut title applies to feed-cut, and toggling off with feed-cut removes it cleanly.
        _ = h.engine.toggleVIPChannel(title: ThreadTitles.osBanner)
        #expect(h.store.load().isVIPChannel(title: ThreadTitles.feedSnippet, thread: feedMsg.thread))
        _ = h.engine.toggleVIPChannel(title: ThreadTitles.feedSnippet)
        #expect(h.store.load().vipChannelTitles.isEmpty)
        #expect(!h.store.load().isVIPChannel(title: ThreadTitles.osBanner))
    }
}
