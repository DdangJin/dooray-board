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
            recId: 1, title: "Release room", subtitle: nil, body: "Sender: Review \(keyword)",
            deliveredDate: now, isTest: false, channelId: "101", attachment: nil,
            rule: MentionRule(keywords: initialKeywords)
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

    enum KeywordUndoPath: CaseIterable {
        case active, dismissed, hidden, temporarilyMuted
    }

    @Test(arguments: KeywordUndoPath.allCases, [false, true])
    func lateAttachmentRespectsMutedKeywordDuringUndo(path: KeywordUndoPath, containsMutedKeyword: Bool) throws {
        let keyword = "[ad]"
        let (engine, store) = makeEngine(SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mutedKeywords: [keyword]
        ))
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

        let attachmentTitle = containsMutedKeyword ? "[ad] Renewal" : "Release notes"
        engine.applyAttachment(
            notificationId: candidate.id, channelId: candidate.channelId,
            attachment: NotificationAttachment(title: attachmentTitle, text: nil, titleLink: nil, colorHex: nil)
        )

        switch path {
        case .active: break
        case .dismissed: #expect(engine.restoreLastDismissed().restoredTitle == room)
        case .hidden: engine.undoMuteChannel(title: room)
        case .temporarilyMuted: engine.undoTemporaryMuteChannel(title: room)
        }
        #expect(store.load().hiddenChannelTitles.isEmpty && store.load().mutedUntilByTitle.isEmpty)
        #expect(store.load().mutedKeywords == [keyword])
        #expect(engine.snapshot.cards.map(\.id) == [card.id])
        let visible = engine.snapshot.cards.flatMap(\.messages).map { $0.attachment?.title ?? $0.cleanBody }
        #expect(visible == (containsMutedKeyword ? [sibling.cleanBody] : [sibling.cleanBody, attachmentTitle]))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func lateCorrelationAppliesConfirmedParentHiding(mode: DisplayMode) {
        let parent = "개발팀"
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: mode, hiddenChannelTitles: [parent]))
        let os = DoorayNotification(
            recId: 1, title: room, subtitle: nil, body: "배포 완료",
            priority: .group, deliveredDate: now, isTest: false
        )
        let first = engine.show(os)
        if mode == .dedicatedBoard {
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [os.id])
        } else {
            #expect(first.contains(.showBanner(os)))
        }

        let thread = ThreadIdentity(channelId: "101", parentChannelId: "100", parentRoom: parent, topic: "운영")
        let confirmation = engine.confirmThreads([thread])
        #expect(!confirmation.contains(.dismissBanner(os.id)))
        let reply = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: os.body,
            priority: .group, deliveredDate: now, isTest: false, thread: thread, channelSeq: 5
        )

        let effects = engine.correlateReply(reply, with: os.id)
        if mode == .dedicatedBoard {
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.body).isEmpty)
        } else {
            #expect(effects.contains(.dismissBanner(os.id)))
            #expect(!effects.contains {
                if case .updateBanner(let item) = $0 { return item.id == os.id }
                return false
            })
        }
    }

    @Test(arguments: [false, true], [false, true])
    func muteUndoKeepsOnlyUnreadReplies(temporary: Bool, correlateWhileMuted: Bool) {
        let (engine, store) = makeEngine()
        let thread = ThreadIdentity(channelId: "101", parentRoom: "Example", topic: "Topic")
        let title = "Example | Topic"
        let os = message(1, title: title, body: "Older reply")
        let older = message(1, title: title, seq: 5, thread: thread, body: "Older reply")
        let newer = message(2, title: title, seq: 6, thread: thread, body: "Newer reply")
        engine.showBatch([os, newer], bypassFilter: false)
        #expect(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == [os.id, newer.id])
        if !correlateWhileMuted { _ = engine.correlateReply(older, with: os.id) }

        if temporary {
            engine.muteChannelTemporarily(title: title, duration: 600)
        } else {
            engine.hideChannel(title: title)
        }
        #expect(engine.snapshot.cards.isEmpty)
        if correlateWhileMuted { _ = engine.correlateReply(older, with: os.id) }
        engine.markThreadRead(channelId: thread.channelId, through: 5)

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

    private func message(
        _ n: Int64,
        title: String? = nil,
        channelId: String = "101",
        seq: Int64? = nil,
        thread: ThreadIdentity? = nil,
        priority: PriorityTier = .group,
        body: String? = nil
    ) -> DoorayNotification {
        DoorayNotification(
            recId: seq == nil ? n : 0, title: title ?? room, subtitle: nil,
            body: body ?? "기록 \(n)", priority: priority,
            deliveredDate: now.addingTimeInterval(TimeInterval(n)), isTest: false,
            channelId: channelId, thread: thread, channelSeq: seq
        )
    }

    @Test(arguments: [false, true])
    func pausedCatchUpCountsOnlyEligibleLateAttachments(excluded: Bool) throws {
        let keyword = "[ad]"
        let (engine, store) = makeEngine(SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .humanOnly,
            mentionKeywords: ["@dev"], isPaused: true, mutedKeywords: [keyword]
        ))
        let candidate = message(1, priority: .bot, body: "Build complete")
        let request = try #require(engine.show(candidate).compactMap { effect -> (DoorayNotification, String)? in
            guard case .requestAttachmentEnrichment(let item, let channelId) = effect else { return nil }
            return (item, channelId)
        }.first)
        try #require(request.0.id == candidate.id && request.1 == candidate.channelId)
        try #require(engine.snapshot.pausedArrivalCount == 0)

        // Keep the requested response in flight while the updated filter admits a redelivery.
        store.update { $0.filterMode = .priorityAll }
        engine.applyFilterChanges()
        engine.show(candidate)
        try #require(engine.snapshot.pausedArrivalCount == 1)
        try #require(engine.snapshot.pausedCatchUpSummary != nil)
        try #require(engine.snapshot.cards.isEmpty)

        let title = excluded ? "\(keyword) Renewal" : "Release notes"
        let change = engine.applyAttachment(
            notificationId: request.0.id, channelId: request.1,
            attachment: NotificationAttachment(title: title, text: nil, titleLink: nil, colorHex: nil)
        )

        #expect(change.effects.contains(.notifyActiveCountChanged(0)) == excluded)
        #expect(engine.snapshot.pausedArrivalCount == (excluded ? 0 : 1))
        #expect(engine.snapshot.pausedCatchUpSummary == (excluded ? nil : "일시정지 중 알림 1건 · 주요: \(room)"))

        store.update { $0.isPaused = false }
        engine.openPausedArrivals()
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == (excluded ? [] : [candidate.id]))
        #expect(engine.snapshot.cards.flatMap(\.messages).compactMap(\.attachment?.title) == (excluded ? [] : [title]))
        #expect(engine.snapshot.pausedArrivalCount == 0)
        #expect(engine.snapshot.pausedCatchUpSummary == nil)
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

    @Test func partialReadKeepsNewerAndUnknownMessagesInTheSameCard() {
        let (engine, _) = makeEngine()
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let old = message(1, seq: 5, thread: thread)
        let new = message(2, seq: 6, thread: thread)
        let unknown = message(3, thread: thread)
        let other = message(4, channelId: "102", seq: 5)
        engine.showBatch([old, new, unknown, other], bypassFilter: false)
        let original = engine.snapshot.cards.first { $0.channelId == "101" }

        let effects = engine.markThreadRead(channelId: "101", through: 5)
        let remaining = engine.snapshot.cards.first { $0.channelId == "101" }
        #expect(remaining?.id == original?.id)
        #expect(remaining?.messages.map(\.id) == [unknown.id, new.id])
        #expect(engine.snapshot.cards.first { $0.channelId == "102" }?.messages.map(\.id) == [other.id])
        #expect(engine.snapshot.dailyHandledCount == 1)
        #expect(effects.contains(.renderBoard(engine.snapshot)))

        engine.markThreadRead(channelId: "101", through: 5)
        #expect(engine.snapshot.dailyHandledCount == 1)
        engine.markChannelRead(channelId: "101", knownTitles: [room])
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

        engine.markThreadRead(channelId: thread.channelId, through: 1)
        let remaining = try card()
        #expect(remaining.totalMessageCount == 9)
        #expect(remaining.messages.map(\.id) == original.messages.map(\.id))
        engine.markThreadRead(channelId: thread.channelId, through: 1)
        #expect(try card().totalMessageCount == 9)
        engine.markThreadRead(channelId: thread.channelId, through: 2)
        #expect(try card().totalMessageCount == 8)
    }

    @Test(arguments: [false, true])
    func snoozedPromotionDuringPause(paused: Bool) throws {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@dev"]))
        let item = message(1, body: "사진을 보냈습니다.")
        let shown = engine.show(item)
        try #require(shown.contains(.requestAttachmentEnrichment(notification: item, channelId: "101")))
        engine.snoozeCard(cardId: item.id, duration: 600)
        let wakeAt = try #require(engine.snapshot.snoozedCards.first?.wakeAt)
        store.update { $0.isPaused = paused }
        let effects = engine.applyAttachment(
            notificationId: item.id, channelId: "101",
            attachment: NotificationAttachment(title: "@dev", text: nil, titleLink: nil, colorHex: nil)
        ).effects
        #expect(engine.snapshot.snoozedCards.count == (paused ? 1 : 0))
        #expect(engine.visibleCount == (paused ? 0 : 1))
        #expect(effects.contains(.notifyPromotedToMention) == !paused)
        if paused {
            let waiting = try #require(engine.snapshot.snoozedCards.first)
            #expect(waiting.wakeAt == wakeAt)
            #expect(waiting.card.messages.first?.priority == .mention)
            #expect(waiting.card.messages.first?.attachment?.title == "@dev")
        }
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
        engine.markThreadRead(channelId: thread.channelId, through: 1)
        #expect(engine.snapshot.cards.first?.totalMessageCount == count - 1)
        engine.markThreadRead(channelId: thread.channelId, through: Int64(count - 8))
        #expect(engine.snapshot.cards.first?.totalMessageCount == 8)
    }

    @Test(arguments: [8, 9])
    func lateReadAndKeywordOverflow(count: Int) throws {
        let thread = ThreadIdentity(channelId: "101", parentRoom: "Example", topic: "Review")
        for lateRead in [false, true] {
            let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
            let items = (1...count).map { message(Int64($0), thread: thread) }
            engine.showBatch(items, bypassFilter: false)
            try #require(engine.snapshot.cards.first?.totalMessageCount == count)
            if lateRead {
                engine.show(message(1, seq: 1, thread: thread))
                try #require(engine.snapshot.recentNotifications.contains { $0.id == items[0].id && $0.channelSeq == 1 })
                engine.markThreadRead(channelId: thread.channelId, through: 1)
            } else {
                store.update { $0.mutedKeywords = [items.last!.body] }
                engine.applyFilterChanges()
            }
            #expect(engine.snapshot.cards.first?.totalMessageCount == count - 1, "lateRead=\(lateRead)")
        }
    }

    @Test(arguments: [8, 9])
    func selectiveReadKeepsUnsequencedOldest(count: Int) throws {
        let (engine, _) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let thread = ThreadIdentity(channelId: "101", parentRoom: "Example", topic: "Review")
        let unknown = message(1, thread: thread)
        let replies = (2...count).map { message(Int64($0), seq: Int64($0), thread: thread) }
        engine.showBatch([unknown] + replies, bypassFilter: false)
        try #require(engine.snapshot.cards.first?.totalMessageCount == count)
        engine.markThreadRead(channelId: thread.channelId, through: Int64(count))
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [unknown.id])
        engine.markChannelRead(channelId: thread.channelId, knownTitles: [])
        #expect(engine.snapshot.dailyHandledCount == count)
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

        engine.markThreadRead(channelId: thread.channelId, through: 5)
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

    @Test func partialReadKeepsLaterIdenticalSequencedThreadBotReply() {
        let settings = SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll)
        let (engine, _) = makeEngine(settings)
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")

        func reply(_ seq: Int64) -> DoorayNotification {
            let body = "The deployment has completed and the service is ready."
            return NotificationClassifier.makeNotification(
                recId: 0, title: room, subtitle: nil, body: body,
                deliveredDate: now.addingTimeInterval(TimeInterval(seq)), isTest: false,
                channelId: thread.channelId, rule: settings.mentionRule, explicitSender: "DeployBot",
                inferSenderFromBody: false, thread: thread, channelLogId: "\(seq)",
                channelSeq: seq, originalBody: body
            )
        }

        let first = reply(1)
        let second = reply(2)
        #expect(first.priority == .bot)
        #expect(second.priority == .bot)
        engine.showBatch([first], bypassFilter: false)
        engine.showBatch([second], bypassFilter: false)

        let messages = engine.snapshot.cards.flatMap(\.messages)
        #expect(messages.compactMap(\.channelSeq) == [2, 1])

        engine.markThreadRead(channelId: thread.channelId, through: 1)

        let unread = engine.snapshot.cards.flatMap(\.messages)
        #expect(unread.map(\.id) == [second.id])
        #expect(unread.compactMap(\.channelSeq) == [2])
    }

    @Test func partialReadPreservesSnoozeUntilItsLastMessageIsRead() throws {
        let (engine, _) = makeEngine()
        let old = message(1, seq: 5)
        let new = message(2, seq: 6)
        engine.showBatch([old, new], bypassFilter: false)
        let id = try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: id, duration: 600)
        let wake = try #require(engine.snapshot.snoozedCards.first?.wakeAt)

        engine.markThreadRead(channelId: "101", through: 5)
        #expect(engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == [new.id])
        #expect(engine.snapshot.snoozedCards.first?.wakeAt == wake)
        let effects = engine.markThreadRead(channelId: "101", through: 6)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(effects.contains(.scheduleNextSnoozeWake(at: nil)))
        #expect(engine.snapshot.dailyHandledCount == 2)
    }

    @Test func partialReadDismissesOnlyMatchingBannerAndOnlyMatchingPausedArrival() {
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .banner))
        let old = message(1, seq: 5)
        let new = message(2, seq: 6)
        let unknown = message(3)
        engine.showBatch([old, new, unknown], bypassFilter: false)
        let effects = engine.markThreadRead(channelId: "101", through: 5)
        #expect(effects.contains(.dismissBanner(old.id)))
        #expect(!effects.contains(.dismissBanner(new.id)))
        #expect(!effects.contains(.dismissBanner(unknown.id)))

        store.update { $0.isPaused = true }
        let pausedOld = message(4, seq: 7)
        let pausedNew = message(5, seq: 8)
        engine.showBatch([pausedOld, pausedNew], bypassFilter: false)
        engine.markThreadRead(channelId: "101", through: 7)
        #expect(engine.snapshot.pausedArrivalCount == 1)
        store.update { $0.isPaused = false }
        let replay = engine.openPausedArrivals()
        #expect(replay.contains(.showBanner(pausedNew)))
        #expect(!replay.contains(.showBanner(pausedOld)))
    }

    @Test func partialReadPreventsLateEnrichmentFromRevivingAReadReply() {
        let (engine, _) = makeEngine(SettingsSnapshot(filterMode: .dmAndMentionOnly, mentionKeywords: ["@담당"]))
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let old = message(1, seq: 5, thread: thread, body: "사진을 보냈습니다.")
        let new = message(2, seq: 6, thread: thread, body: "사진을 보냈습니다.")
        let shown = engine.showBatch([old, new], bypassFilter: false)
        #expect(shown.contains(.requestAttachmentEnrichment(notification: old, channelId: "101")))
        #expect(shown.contains(.requestAttachmentEnrichment(notification: new, channelId: "101")))
        engine.markThreadRead(channelId: "101", through: 5)

        let attachment = NotificationAttachment(title: "@담당 확인", text: nil, titleLink: nil, colorHex: nil)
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
        engine.confirmThreads([identity])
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

    @Test func channelReadDuringTemporaryMutePreventsUndoFromRestoringTheCard() {
        let (engine, store) = makeEngine()
        let item = message(1)
        engine.show(item)
        engine.muteChannelTemporarily(title: room, duration: 600)
        #expect(engine.snapshot.cards.isEmpty)

        engine.markChannelRead(channelId: "101", knownTitles: [room])
        engine.undoTemporaryMuteChannel(title: room)

        #expect(store.load().mutedUntilByTitle[room] == nil)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test func partialThreadReadDuringHideOnlyRestoresUnreadMessages() throws {
        let (engine, store) = makeEngine()
        let thread = ThreadIdentity(channelId: "101", parentRoom: "개발팀", topic: "운영")
        let old = message(1, seq: 5, thread: thread)
        let new = message(2, seq: 6, thread: thread)
        let unknown = message(3, thread: thread)
        engine.showBatch([old, new, unknown], bypassFilter: false)
        let original = try #require(engine.snapshot.cards.first)
        engine.hideChannel(title: room)

        engine.markThreadRead(channelId: "101", through: 5)
        engine.undoMuteChannel(title: room)

        #expect(store.load().hiddenChannelTitles.isEmpty)
        #expect(engine.snapshot.cards.first?.id == original.id)
        #expect(engine.snapshot.cards.first?.messages.map(\.id) == [unknown.id, new.id])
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

    @Test(arguments: [false, true]) func snoozedWebhookReclassificationUsesHumanFilter(isVIP: Bool) throws {
        let (engine, _) = makeEngine(SettingsSnapshot(filterMode: .humanOnly, vipChannelTitles: isVIP ? [room] : []))
        let item = message(1, priority: .dm, body: "Grafana")
        engine.show(item)
        let id = try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: id, duration: 600)
        let result = engine.applyAttachment(
            notificationId: item.id,
            channelId: item.channelId,
            attachment: NotificationAttachment(title: "Alert", text: nil, titleLink: nil, colorHex: nil)
        )
        if isVIP {
            #expect(engine.snapshot.snoozedCards.first?.card.messages.first?.priority == .bot)
        } else {
            #expect(engine.snapshot.snoozedCards.isEmpty)
            #expect(result.effects.contains(.scheduleNextSnoozeWake(at: nil)))
        }
    }

    @Test func truncatedNormalRoomRulesApplyAndUndoAgainstFullTitle() {
        let roomFull = String(repeating: "가", count: 140)
        let room128 = String(roomFull.prefix(128))
        let (engine, store) = makeEngine(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))

        let truncatedMsg = message(1, title: room128, body: "처음 메시지")
        engine.show(truncatedMsg)
        #expect(engine.snapshot.cards.count == 1)

        // Hide using OS-truncated room title, then deliver full-title room & child thread.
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

    @Test func conversationMuteSplitRequestsSummaryForRemainingCardAndReorders() throws {
        let (engine, store) = makeEngine(SettingsSnapshot(
            displayMode: .dedicatedBoard,
            filterMode: .priorityAll,
            enableOnDeviceSummary: true
        ))
        let verifiedHigh = DoorayNotification(
            recId: 0, title: "동명이인방", subtitle: nil, body: "김: 긴급 장애 확인 부탁드립니다",
            priority: .mention, deliveredDate: now.addingTimeInterval(30), isTest: false,
            channelId: "101", channelSeq: 1
        )
        let inferred1 = DoorayNotification(
            recId: 11, title: "동명이인방", subtitle: nil, body: "박: 현재 원인 분석 및 로그 확인을 계속 진행하고 있습니다",
            priority: .group, deliveredDate: now.addingTimeInterval(1), isTest: false, channelId: nil
        )
        let inferred2 = DoorayNotification(
            recId: 12, title: "동명이인방", subtitle: nil, body: "이: 영향 범위 정리해서 공유드리겠습니다 조금만 기다려주세요",
            priority: .group, deliveredDate: now.addingTimeInterval(2), isTest: false, channelId: nil
        )
        let inferred3 = DoorayNotification(
            recId: 13, title: "동명이인방", subtitle: nil, body: "최: 추가 모니터링 지표도 이상 없는지 같이 보고 있습니다",
            priority: .group, deliveredDate: now.addingTimeInterval(3), isTest: false, channelId: nil
        )
        let newerRoom = DoorayNotification(
            recId: 0, title: "다른일반방", subtitle: nil, body: "정: 최신 일반 메시지",
            priority: .group, deliveredDate: now.addingTimeInterval(20), isTest: false,
            channelId: "103", channelSeq: 1
        )

        engine.showBatch([inferred1, inferred2, inferred3, verifiedHigh, newerRoom], bypassFilter: false)
        try #require(engine.snapshot.cards.count == 2)
        try #require(engine.snapshot.cards[0].title == "동명이인방")

        let muteEffects = engine.muteRoom(.conversation("101"))
        let remainingCard = try #require(engine.snapshot.cards.first { $0.title == "동명이인방" })
        #expect(muteEffects.contains {
            if case .requestCardSummary(let card, _) = $0 { return card.id == remainingCard.id }
            return false
        })
        #expect(engine.snapshot.cards.map(\.title) == ["다른일반방", "동명이인방"])

        // When hidden/locked/banner mode, splitting should not emit requestCardSummary.
        store.update { $0.isBoardHidden = true }
        let verified2 = DoorayNotification(
            recId: 0, title: "숨김테스트방", subtitle: nil, body: "김: 검증됨",
            priority: .group, deliveredDate: now.addingTimeInterval(40), isTest: false,
            channelId: "102", channelSeq: 1
        )
        let infA = DoorayNotification(recId: 21, title: "숨김테스트방", subtitle: nil, body: String(repeating: "가", count: 45), priority: .group, deliveredDate: now.addingTimeInterval(5), isTest: false, channelId: nil)
        let infB = DoorayNotification(recId: 22, title: "숨김테스트방", subtitle: nil, body: String(repeating: "나", count: 45), priority: .group, deliveredDate: now.addingTimeInterval(6), isTest: false, channelId: nil)
        let infC = DoorayNotification(recId: 23, title: "숨김테스트방", subtitle: nil, body: String(repeating: "다", count: 45), priority: .group, deliveredDate: now.addingTimeInterval(7), isTest: false, channelId: nil)
        engine.showBatch([infA, infB, infC, verified2], bypassFilter: false)
        let hiddenEffects = engine.muteRoom(.conversation("102"))
        #expect(!hiddenEffects.contains { if case .requestCardSummary = $0 { return true }; return false })
    }
}
