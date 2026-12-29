import DoorayBoardCore
import Foundation
import Testing

@Suite("Sequence read sync and confirmed thread settings")
struct ReadSyncAndFilterTests {
    @Test func keywordExclusionDoesNotDisplaceLastUserDismissal() throws {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let dismissed = message(1, title: "배포", channelId: "102", body: "배포 완료")
        let excluded = message(2, title: "공지", body: "[광고] 정기 점검")
        engine.showBatch([dismissed, excluded], bypassFilter: false)
        let dismissedCard = try #require(engine.snapshot.cards.first { $0.channelId == "102" })
        engine.dismissCard(cardId: dismissedCard.id)

        store.update { $0.mutedKeywords = ["[광고]"] }
        engine.applyFilterChanges()
        try #require(engine.snapshot.cards.isEmpty)
        #expect(engine.recentHistory(fallbackCandidates: [excluded]).allSatisfy { $0.title != excluded.title })

        let restored = engine.restoreLastDismissed()
        #expect(restored.restoredTitle == dismissed.title)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.body) == [dismissed.body])
    }

    @Test(arguments: [false, true], [false, true])
    func mutedUndoUsesCurrentMentionRule(temporaryMute: Bool, removeKeyword: Bool) throws {
        let keyword = "@deploy"
        let initialKeywords = removeKeyword ? [keyword] : ["@other"]
        let (engine, store) = makeEngine(SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: initialKeywords
        ))
        let item = NotificationClassifier.makeNotification(
            title: "Release room", subtitle: nil, body: "Sender: Review \(keyword)",
            deliveredDate: now, isTest: false, channelId: "101", attachment: nil,
            rule: MentionRule(keywords: initialKeywords), channelSeq: 1
        )
        engine.show(item)
        try #require(engine.snapshot.cards.first?.highestPriority == (removeKeyword ? .mention : .group))
        if temporaryMute {
            engine.muteChannelTemporarily(title: item.title, duration: 600)
        } else {
            engine.hideChannel(title: item.title)
        }
        try #require(engine.snapshot.cards.isEmpty)

        store.update {
            $0.mentionKeywords = removeKeyword ? ["@other"] : [keyword]
            $0.filterMode = .dmAndMentionOnly
        }
        engine.reclassifyAll()
        if temporaryMute {
            engine.undoTemporaryMuteChannel(title: item.title)
        } else {
            engine.undoMuteChannel(title: item.title)
        }

        #expect(store.load().hiddenChannelTitles.isEmpty && store.load().mutedUntilByTitle.isEmpty)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.priority) == (removeKeyword ? [] : [.mention]))
    }

    enum AwayPath: CaseIterable {
        case active, dismissed, hidden, temporarilyMuted
    }

    @Test("A picture downloaded while its card is away is there when the card returns", arguments: AwayPath.allCases)
    func pictureDownloadedWhileCardIsAway(path: AwayPath) throws {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let candidate = message(1, body: "사진을 보냈습니다.")
        let sibling = message(2, body: "Deployment finished")
        let shown = engine.showBatch([candidate, sibling], bypassFilter: false)
        try #require(shown.contains(.requestAttachmentEnrichment(notification: candidate, channelId: "101")))
        let card = try #require(engine.snapshot.cards.first)
        try #require(Set(card.messages.map(\.id)) == [candidate.id, sibling.id])

        switch path {
        case .active: break
        case .dismissed: engine.dismissCard(cardId: card.id)
        case .hidden: engine.hideChannel(title: room)
        case .temporarilyMuted: engine.muteChannelTemporarily(title: room, duration: 600)
        }
        if path != .active {
            try #require(engine.snapshot.cards.isEmpty)
        }

        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1, 2, 3]))
        let change = engine.applyAttachment(notificationId: candidate.id, channelId: candidate.channelId, attachment: preview)
        // Nothing on screen changes while the card is away.
        #expect(change.applied == (path == .active))
        #expect(change.effects.isEmpty == (path != .active))

        switch path {
        case .active: break
        case .dismissed: #expect(engine.restoreLastDismissed().restoredTitle == room)
        case .hidden: engine.undoMuteChannel(title: room)
        case .temporarilyMuted: engine.undoTemporaryMuteChannel(title: room)
        }
        #expect(store.load().hiddenChannelTitles.isEmpty && store.load().mutedUntilByTitle.isEmpty)
        #expect(engine.snapshot.cards.map(\.id) == [card.id])
        let rows = engine.snapshot.cards.flatMap(\.messages)
        #expect(rows.map(\.id) == [sibling.id, candidate.id])
        #expect(rows.map(\.attachment) == [nil, preview])
    }

    @Test("A reply shown before its thread was confirmed follows the parent room's hiding once it is",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func lateConfirmationAppliesParentHiding(mode: DisplayMode) {
        let parent = "개발팀"
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: mode, hiddenChannelTitles: [parent]))
        let reply = message(1, body: "배포 완료")
        let first = engine.show(reply)
        if mode == .dedicatedBoard {
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [reply.id])
        } else {
            #expect(first.contains(.showBanner(reply)))
        }

        let thread = ThreadIdentity(channelId: "101", parentChannelId: "100", parentRoom: parent, topic: "운영")
        // Another account's thread with the same ID says nothing about this reply.
        #expect(engine.confirmThreads([thread], tenantHost: Self.host, accountGeneration: 2).isEmpty)
        let effects = engine.confirmThreads([thread], tenantHost: Self.host, accountGeneration: 1)
        if mode == .dedicatedBoard {
            #expect(engine.snapshot.cards.isEmpty)
        } else {
            #expect(effects.contains(.dismissBanner(reply.id)))
            #expect(!effects.contains {
                if case .updateBanner(let item) = $0 { return item.id == reply.id }
                return false
            })
        }
    }

    @Test(arguments: [false, true])
    func muteUndoKeepsOnlyUnreadReplies(temporary: Bool) {
        let (engine, store) = makeEngine()
        let thread = ThreadIdentity(channelId: "101", parentRoom: "Example", topic: "Topic")
        let title = "Example | Topic"
        let older = message(1, title: title, seq: 5, thread: thread, body: "Older reply")
        let newer = message(2, title: title, seq: 6, thread: thread, body: "Newer reply")
        engine.showBatch([older, newer], bypassFilter: false)
        #expect(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == [older.id, newer.id])

        if temporary {
            engine.muteChannelTemporarily(title: title, duration: 600)
        } else {
            engine.hideChannel(title: title)
        }
        #expect(engine.snapshot.cards.isEmpty)
        readThread(engine, through: 5)

        if temporary {
            engine.undoTemporaryMuteChannel(title: title)
        } else {
            engine.undoMuteChannel(title: title)
        }
        #expect(store.load().hiddenChannelTitles.isEmpty && store.load().mutedUntilByTitle.isEmpty)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.cleanBody) == ["Newer reply"])
        #expect(engine.snapshot.dailyHandledCount == 1)
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let room = "개발팀 | 운영"

    private func makeEngine(_ settings: SettingsSnapshot = SettingsSnapshot()) -> (BoardEngine, InMemorySettingsStore) {
        let clock = FakeClock(initialDate: now)
        let store = InMemorySettingsStore(initial: settings)
        return (
            BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store, scheduler: FakeScheduler(clock: clock)),
            store
        )
    }

    private static let host = "board.example.invalid"

    /// A message of the fixture account. Its sequence is its ordinal unless the test reads by sequence.
    private func message(
        _ n: Int64,
        title: String? = nil,
        channelId: String = "101",
        seq: Int64? = nil,
        thread: ThreadIdentity? = nil,
        priority: PriorityTier = .group,
        body: String? = nil
    ) -> DoorayNotification {
        var item = DoorayNotification(
            title: title ?? room, subtitle: nil,
            body: body ?? "기록 \(n)", priority: priority,
            deliveredDate: now.addingTimeInterval(TimeInterval(n)), isTest: false,
            channelId: channelId, thread: thread, channelSeq: seq ?? n
        )
        item.tenantHost = Self.host
        item.roomReadAccountGeneration = 1
        return item
    }

    @discardableResult
    private func readThread(_ engine: BoardEngine, _ channelId: String = "101", through seq: Int64) -> [BoardEffect] {
        engine.markThreadRead(channelId: channelId, through: seq, tenantHost: Self.host, accountGeneration: 1)
    }

    @discardableResult
    private func readRoom(_ engine: BoardEngine, _ channelId: String = "101", through seq: Int64) -> [BoardEffect] {
        engine.markRoomsRead([RoomReadReceipt(channelId: channelId, through: seq)], tenantHost: Self.host, accountGeneration: 1)
    }

    @Test(arguments: [false, true])
    func humanOnlyCountsOnlyEligibleOverflow(oldestIsBot: Bool) throws {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let oldest = message(1, priority: oldestIsBot ? .bot : .group)
        let retained = (2...9).map { message(Int64($0)) }
        for arrival in [oldest] + retained {
            engine.show(arrival)
        }

        let before = try #require(engine.snapshot.cards.first)
        try #require(before.messages.map(\.id) == retained.reversed().map(\.id))
        try #require(before.totalMessageCount == 9)

        store.update { $0.filterMode = .humanOnly }
        engine.applyFilterChanges()

        let after = try #require(engine.snapshot.cards.first)
        #expect(after.messages.map(\.id) == before.messages.map(\.id))
        #expect(after.totalMessageCount == (oldestIsBot ? 8 : 9))
    }

    @Test("A message the account had already read stays off the board and only in recent history", arguments: [false, true])
    func alreadyReadOnArrival(isThread: Bool) {
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let thread = isThread ? ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영") : nil
        // A position reported late does not move the read position back.
        for through: Int64 in [5, 3] {
            if isThread { readThread(engine, through: through) } else { readRoom(engine, through: through) }
        }
        let read = message(1, seq: 5, thread: thread)
        let unread = message(2, seq: 6, thread: thread)
        let elsewhere = message(3, channelId: "102", seq: 4)
        engine.showBatch([read, unread, elsewhere], bypassFilter: false)
        #expect(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == [unread.id, elsewhere.id])
        #expect(Set(engine.snapshot.recentNotifications.map(\.id)) == [read.id, unread.id, elsewhere.id])
        #expect(engine.snapshot.dailyHandledCount == 0)
    }

    @Test func partialReadKeepsNewerMessagesInTheSameCard() {
        let (engine, _) = makeEngine()
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let old = message(1, seq: 5, thread: thread)
        let new = message(2, seq: 6, thread: thread)
        let later = message(3, seq: 7, thread: thread)
        let other = message(4, channelId: "102", seq: 5)
        engine.showBatch([old, new, later, other], bypassFilter: false)
        let original = engine.snapshot.cards.first { $0.channelId == "101" }

        let effects = readThread(engine, through: 5)
        let remaining = engine.snapshot.cards.first { $0.channelId == "101" }
        #expect(remaining?.id == original?.id)
        #expect(remaining?.messages.map(\.id) == [later.id, new.id])
        #expect(engine.snapshot.cards.first { $0.channelId == "102" }?.messages.map(\.id) == [other.id])
        #expect(engine.snapshot.dailyHandledCount == 1)
        #expect(effects.contains(.renderBoard(engine.snapshot)))

        readThread(engine, through: 5)
        #expect(engine.snapshot.dailyHandledCount == 1)
        // Messenger's log reports a whole conversation as read, without a sequence.
        engine.markChannelRead(channelId: "101", tenantHost: Self.host, accountGeneration: 1)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [other.id])
        #expect(engine.snapshot.dailyHandledCount == 3)
    }

    @Test(arguments: [false, true])
    func partialReadSubtractsOnlyMatchingOverflowedReplies(snoozed: Bool) throws {
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let replies = (1...10).map { message(Int64($0), seq: Int64($0), thread: thread) }
        engine.showBatch(replies, bypassFilter: false)
        let original = try #require(engine.snapshot.cards.first)
        let expectedSequences = Array((Int64(3)...10).reversed())
        try #require(original.messages.compactMap(\.channelSeq) == expectedSequences)
        try #require(original.totalMessageCount == 10)
        if snoozed { engine.snoozeCard(cardId: original.id, duration: 600) }

        func card() throws -> ChannelCard {
            let snapshot = engine.snapshot
            return try #require(snoozed ? snapshot.snoozedCards.first?.card : snapshot.cards.first)
        }

        readThread(engine, through: 1)
        let remaining = try card()
        #expect(remaining.totalMessageCount == 9)
        #expect(remaining.messages.map(\.id) == original.messages.map(\.id))
        readThread(engine, through: 1)
        #expect(try card().totalMessageCount == 9)
        readThread(engine, through: 2)
        #expect(try card().totalMessageCount == 8)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func catchUpKeepsUnpresentedRooms(mode: DisplayMode) throws {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: mode, filterMode: .priorityAll, isPaused: true))
        let cap = mode == .banner ? 4 : 30
        let arrivals = (1...(cap + 5)).map { message(Int64($0), title: "Room \($0)", channelId: String($0)) }
        engine.showBatch(arrivals, bypassFilter: false)
        try #require(engine.snapshot.pausedArrivalCount == cap + 5)
        store.update { $0.isPaused = false }
        func catchUp() -> [DoorayNotification] {
            let effects = engine.openPausedArrivals()
            if mode == .dedicatedBoard { return engine.snapshot.cards.flatMap(\.messages) }
            return effects.compactMap {
                if case let .showBanner(item) = $0 { return item }
                return nil
            }
        }
        let presented = catchUp()
        #expect(engine.visibleCount == cap)
        #expect(engine.snapshot.pausedArrivalCount == 5)

        engine.dismissVisible()
        var remaining = catchUp()
        if mode == .banner {
            #expect(engine.snapshot.pausedArrivalCount == 1)
            engine.dismissVisible()
            remaining += catchUp()
        }
        #expect(remaining.count == 5)
        #expect(Set(remaining.map(\.id)) == Set(arrivals.map(\.id)).subtracting(presented.map(\.id)))
        #expect(engine.snapshot.pausedArrivalCount == 0)
    }

    @Test(arguments: [28, 29, 50])
    func readPrefixAfterHistoryEviction(count: Int) throws {
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let thread = ThreadIdentity(channelId: "101", parentRoom: "Example", topic: "Review")
        let replies = (1...count).map { message(Int64($0), seq: Int64($0), thread: thread) }
        engine.showBatch(replies, bypassFilter: false)
        try #require(engine.snapshot.cards.first?.totalMessageCount == count)
        readThread(engine, through: 1)
        #expect(engine.snapshot.cards.first?.totalMessageCount == count - 1)
        readThread(engine, through: Int64(count - 8))
        #expect(engine.snapshot.cards.first?.totalMessageCount == 8)
    }

    @Test(arguments: [8, 9])
    func readAndKeywordOverflow(count: Int) throws {
        let thread = ThreadIdentity(channelId: "101", parentRoom: "Example", topic: "Review")
        for read in [false, true] {
            let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
            let items = (1...count).map { message(Int64($0), thread: thread) }
            engine.showBatch(items, bypassFilter: false)
            try #require(engine.snapshot.cards.first?.totalMessageCount == count)
            if read {
                readThread(engine, through: 1)
            } else {
                store.update { $0.mutedKeywords = [items.last!.body] }
                engine.applyFilterChanges()
            }
            #expect(engine.snapshot.cards.first?.totalMessageCount == count - 1, "read=\(read)")
        }
    }

    @Test(arguments: [8, 9])
    func handledReadIncludesOlderRows(count: Int) throws {
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let replies = (1...count).map { message(Int64($0), priority: .dm) }
        engine.showBatch(replies, bypassFilter: false)
        try #require(engine.snapshot.cards.first?.totalMessageCount == count)
        #expect(engine.visibleHighPriorityCount == count)
        engine.markAllRead()
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.snapshot.dailyHandledCount == count)
        #expect(engine.snapshot.dailyHandledHighPriorityCount == count)
    }

    @Test(arguments: [0, 1])
    func replayThenUndoCountsEachReceiptOnce(index: Int) throws {
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard))
        let items = (1...9).map { message(Int64($0)) }
        engine.showBatch(items, bypassFilter: false)
        let original = try #require(engine.snapshot.cards.first)
        engine.dismissCard(cardId: original.id)
        engine.replayNotification(id: items[index].id)
        try #require(engine.snapshot.cards.first?.totalMessageCount == 1)
        _ = engine.restoreLastDismissed()
        #expect(engine.snapshot.cards.first?.totalMessageCount == 9)
    }

    @Test func receiptCapacityRetiresRowsWithoutLeavingUnaccountableCounts() throws {
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard))
        let thread = ThreadIdentity(channelId: "101", parentRoom: "Example", topic: "Review")
        let replies = (1...260).map { message(Int64($0), seq: Int64($0), thread: thread) }
        engine.showBatch(replies, bypassFilter: false)

        let card = try #require(engine.snapshot.cards.first)
        let expectedSequences = (Int64(253)...260).reversed().map(Optional.some)
        #expect(card.messages.map(\.channelSeq) == expectedSequences)
        #expect(card.totalMessageCount == 256)

        readThread(engine, through: 5)
        #expect(engine.snapshot.cards.first?.totalMessageCount == 255)
        #expect(engine.snapshot.dailyHandledCount == 1)
        engine.markAllRead()
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.snapshot.dailyHandledCount == 256)
    }

    enum HiddenRowTransition: CaseIterable {
        case active, snoozed, muted, dismissed
    }

    @Test(arguments: HiddenRowTransition.allCases)
    func olderEligibleRowsReturnAfterNewerRowsAreRemoved(transition: HiddenRowTransition) throws {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let older = message(1, priority: .dm, body: "Review decision")
        let newer = (2...10).map { message(Int64($0), body: "[broadcast] Update \($0)") }
        engine.showBatch([older] + newer, bypassFilter: false)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.messages.count == 8 && card.totalMessageCount == 10)
        switch transition {
        case .active: break
        case .snoozed: engine.snoozeCard(cardId: card.id, duration: 600)
        case .muted: engine.muteChannelTemporarily(title: room, duration: 600)
        case .dismissed: engine.dismissCard(cardId: card.id)
        }
        store.update { $0.mutedKeywords = ["[broadcast]"] }
        engine.applyFilterChanges()
        switch transition {
        case .active: break
        case .snoozed: engine.wakeSnoozedCard(cardId: card.id)
        case .muted: engine.undoTemporaryMuteChannel(title: room)
        case .dismissed: _ = engine.restoreLastDismissed()
        }
        let restored = try #require(engine.snapshot.cards.first)
        #expect(restored.messages.map(\.id) == [older.id])
        #expect(restored.totalMessageCount == 1)
        #expect(engine.visibleHighPriorityCount == 1)
    }

    @Test func partialReadKeepsLaterRepeatOfFoldedThreadBotReply() {
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll)
        let (engine, _) = makeEngine(settings)
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")

        func reply(_ seq: Int64) -> DoorayNotification {
            let body = "The deployment has completed and the service is ready."
            var item = NotificationClassifier.makeNotification(
                title: room, subtitle: nil, body: body,
                deliveredDate: now.addingTimeInterval(TimeInterval(seq)), isTest: false,
                channelId: thread.channelId, rule: settings.mentionRule, explicitSender: "DeployBot",
                inferSenderFromBody: false, thread: thread, channelSeq: seq, originalBody: body
            )
            item.tenantHost = Self.host
            item.roomReadAccountGeneration = 1
            return item
        }

        let first = reply(1)
        let second = reply(2)
        #expect(first.priority == .bot)
        #expect(second.priority == .bot)
        engine.showBatch([first], bypassFilter: false)
        engine.showBatch([second], bypassFilter: false)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount) == [2])

        readThread(engine, through: 1)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount) == [1])
        #expect(engine.snapshot.dailyHandledCount == 1)
        readThread(engine, through: 2)
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.snapshot.dailyHandledCount == 2)
    }

    @Test func partialReadPreservesSnoozeUntilItsLastMessageIsRead() throws {
        let (engine, _) = makeEngine()
        let old = message(1, seq: 5)
        let new = message(2, seq: 6)
        engine.showBatch([old, new], bypassFilter: false)
        let id = try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: id, duration: 600)
        let wake = try #require(engine.snapshot.snoozedCards.first?.wakeAt)

        readRoom(engine, through: 5)
        #expect(engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == [new.id])
        #expect(engine.snapshot.snoozedCards.first?.wakeAt == wake)
        let effects = readRoom(engine, through: 6)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(effects.contains(.scheduleNextSnoozeWake(at: nil)))
        #expect(engine.snapshot.dailyHandledCount == 2)
    }

    @Test func partialReadDismissesOnlyMatchingBannerAndOnlyMatchingPausedArrival() {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .banner))
        let old = message(1, seq: 5)
        let new = message(2, seq: 6)
        let later = message(3, seq: 9)
        engine.showBatch([old, new, later], bypassFilter: false)
        let effects = readRoom(engine, through: 5)
        #expect(effects.contains(.dismissBanner(old.id)))
        #expect(!effects.contains(.dismissBanner(new.id)))
        #expect(!effects.contains(.dismissBanner(later.id)))

        store.update { $0.isPaused = true }
        let pausedOld = message(4, seq: 7)
        let pausedNew = message(5, seq: 8)
        engine.showBatch([pausedOld, pausedNew], bypassFilter: false)
        readRoom(engine, through: 7)
        #expect(engine.snapshot.pausedArrivalCount == 1)
        store.update { $0.isPaused = false }
        let replay = engine.openPausedArrivals()
        #expect(replay.contains(.showBanner(pausedNew)))
        #expect(!replay.contains(.showBanner(pausedOld)))
    }

    @Test func pictureForAReadReplyDoesNotBringItBack() {
        let (engine, _) = makeEngine()
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let old = message(1, seq: 5, thread: thread, body: "사진을 보냈습니다.")
        let new = message(2, seq: 6, thread: thread, body: "사진을 보냈습니다.")
        let shown = engine.showBatch([old, new], bypassFilter: false)
        #expect(shown.contains(.requestAttachmentEnrichment(notification: old, channelId: "101")))
        #expect(shown.contains(.requestAttachmentEnrichment(notification: new, channelId: "101")))
        readThread(engine, through: 5)

        let attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1, 2, 3]))
        #expect(!engine.applyAttachment(notificationId: old.id, channelId: old.channelId, attachment: attachment).applied)
        #expect(engine.applyAttachment(notificationId: new.id, channelId: new.channelId, attachment: attachment).applied)
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [new.id])
    }

    @Test func titleWithSeparatorDoesNotInheritVIPOrHideUntilConfirmed() {
        let (engine, store) = makeEngine()
        let raw = message(1)
        let parent = "개발팀"
        engine.show(raw)
        engine.toggleVIPChannel(title: parent)
        #expect(engine.snapshot.cards.first?.isVIP == false)
        engine.hideChannel(title: parent)
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [raw.id])
        engine.undoMuteChannel(title: parent)

        let identity = ThreadIdentity(channelId: "101", parentChannelId: "100", parentRoom: parent, topic: "운영")
        engine.confirmThreads([identity], tenantHost: Self.host, accountGeneration: 1)
        #expect(engine.snapshot.cards.first?.isVIP == true)
        engine.hideChannel(title: parent)
        #expect(engine.snapshot.cards.isEmpty)
        engine.undoMuteChannel(title: parent)
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [raw.id])
        #expect(engine.snapshot.cards.first?.messages.first?.thread == identity)

        store.update { $0.filterMode = .dmAndMentionOnly }
        engine.applyFilterChanges()
        #expect(engine.snapshot.cards.first?.isVIP == true)
        engine.toggleVIPChannel(title: parent)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test func titleActionsDoNotTreatUnconfirmedTopicSnippetsAsAliases() {
        let snippet = room + "…"
        let longTitle = room + " 진행"
        let (engine, store) = makeEngine(SettingsSnapshot(
            hiddenChannelTitles: [snippet], mutedUntilByTitle: [snippet: now.addingTimeInterval(600)], vipChannelTitles: [snippet]
        ))
        engine.show(message(1, title: longTitle))
        engine.unmuteTemporaryChannel(title: longTitle)
        engine.undoMuteChannel(title: longTitle)
        engine.toggleVIPChannel(title: longTitle)
        #expect(store.load().mutedUntilByTitle[snippet] != nil)
        #expect(store.load().hiddenChannelTitles == [snippet])
        #expect(store.load().vipChannelTitles == [snippet, longTitle])
    }

    @Test func roomReadDuringTemporaryMutePreventsUndoFromRestoringTheCard() {
        let (engine, store) = makeEngine()
        let item = message(1)
        engine.show(item)
        engine.muteChannelTemporarily(title: room, duration: 600)
        #expect(engine.snapshot.cards.isEmpty)

        readRoom(engine, through: 1)
        engine.undoTemporaryMuteChannel(title: room)

        #expect(store.load().mutedUntilByTitle[room] == nil)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test func partialThreadReadDuringHideOnlyRestoresUnreadMessages() throws {
        let (engine, store) = makeEngine()
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let old = message(1, seq: 5, thread: thread)
        let new = message(2, seq: 6, thread: thread)
        let later = message(3, seq: 7, thread: thread)
        engine.showBatch([old, new, later], bypassFilter: false)
        let original = try #require(engine.snapshot.cards.first)
        engine.hideChannel(title: room)

        readThread(engine, through: 5)
        engine.undoMuteChannel(title: room)

        #expect(store.load().hiddenChannelTitles.isEmpty)
        #expect(engine.snapshot.cards.first?.id == original.id)
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [later.id, new.id])
    }

    @Test(arguments: [false, true])
    func catchUpFiltersAgainstTheCurrentMentionRule(reclassifyFirst: Bool) {
        let (engine, store) = makeEngine(SettingsSnapshot(mentionKeywords: ["@Jordan"], isPaused: true))
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let promoted = message(1, seq: 5, thread: thread, body: "배포 상황 @Alex")
        let demoted = message(2, seq: 6, thread: thread, priority: .mention, body: "배포 상황 @Jordan")
        engine.showBatch([promoted, demoted], bypassFilter: false)
        #expect(engine.snapshot.pausedArrivalCount == 2)

        store.update {
            $0.mentionKeywords = ["@Alex"]
            $0.filterMode = .dmAndMentionOnly
            $0.isPaused = false
        }
        if reclassifyFirst {
            engine.reclassifyAll()
        }
        engine.openPausedArrivals()

        #expect(engine.snapshot.pausedArrivalCount == 0)
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [promoted.id])
        #expect(engine.snapshot.cards.first?.messages.first?.priority == .mention)
    }

    @Test func undoTemporaryMuteUsesConfirmedTitleInUndoBufferWithoutTouchingParentVIP() {
        let (engine, store) = makeEngine(SettingsSnapshot(vipChannelTitles: [room]))
        let prefix = String(repeating: "배포", count: 30)
        let snippet = room + " | " + prefix + "…"
        let full = room + " | " + prefix + " 보고서"
        let identity = ThreadIdentity(channelId: "101", parentRoom: room, topic: prefix + " 보고서")
        let item = message(1, title: full, thread: identity)
        engine.show(item)

        engine.muteChannelTemporarily(title: snippet, duration: 600)
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.snapshot.recentNotifications.isEmpty)
        engine.undoTemporaryMuteChannel(title: full)
        #expect(store.load().mutedUntilByTitle[snippet] == nil)
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [item.id])

        engine.toggleVIPChannel(title: full)
        #expect(store.load().vipChannelTitles == [room, full])
        engine.toggleVIPChannel(title: full)
        #expect(store.load().vipChannelTitles == [room])
        #expect(engine.snapshot.cards.first?.isVIP == true)
    }

    @Test func truncatedNormalRoomRulesApplyAndUndoAgainstFullTitle() {
        let roomFull = String(repeating: "가", count: 140)
        let room128 = String(roomFull.prefix(128))
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))

        let truncatedMsg = message(1, title: room128, body: "처음 메시지")
        engine.show(truncatedMsg)
        #expect(engine.snapshot.cards.count == 1)

        // Hide using a title stored cut at 128 UTF-16, then deliver the full-title room & child thread.
        engine.hideChannel(title: room128)
        #expect(engine.snapshot.cards.isEmpty)

        let fullMsg = message(2, title: roomFull, body: "전체 제목 메시지")
        let childThread = ThreadIdentity(channelId: "901", parentRoom: roomFull, topic: "하위 글타래")
        let threadMsg = message(3, title: "\(roomFull) | 하위 글타래", thread: childThread, body: "글타래 답글")
        engine.showBatch([fullMsg, threadMsg], bypassFilter: false)
        #expect(engine.snapshot.cards.isEmpty)

        // Undo with full room title should remove the truncated hidden key.
        engine.undoMuteChannel(title: roomFull)
        #expect(store.load().hiddenChannelTitles.isEmpty)

        // Temporary mute with truncated title -> full title blocked -> undo with full title clears key.
        engine.show(truncatedMsg)
        engine.muteChannelTemporarily(title: room128, duration: 600)
        #expect(engine.snapshot.cards.isEmpty)
        engine.show(fullMsg)
        #expect(engine.snapshot.cards.isEmpty)
        engine.undoTemporaryMuteChannel(title: roomFull)
        #expect(store.load().mutedUntilByTitle.isEmpty)

        // VIP with truncated title -> applies to full room & child thread -> toggle off with full title.
        engine.toggleVIPChannel(title: room128)
        #expect(store.load().isVIPChannel(title: roomFull))
        #expect(store.load().isVIPChannel(title: threadMsg.title, thread: childThread))
        engine.toggleVIPChannel(title: roomFull)
        #expect(store.load().vipChannelTitles.isEmpty)
    }
}
