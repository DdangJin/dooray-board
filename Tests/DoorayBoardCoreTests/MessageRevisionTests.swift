@testable import DoorayBoardCore
import Foundation
import Testing

@Suite("Edited and deleted messages")
struct MessageRevisionTests {
    private static let host = "board.example.invalid"
    private let now = Date(timeIntervalSince1970: 1_796_173_200)

    private func makeEngine(
        _ mode: DisplayMode = .dedicatedBoard, summaries: Bool = false, paused: Bool = false
    ) -> (BoardEngine, InMemorySettingsStore) {
        let clock = FakeClock(initialDate: now)
        let store = InMemorySettingsStore(initial: SettingsSnapshot(
            displayMode: mode, filterMode: .priorityAll, isPaused: paused, enableOnDeviceSummary: summaries
        ))
        return (BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store,
                            scheduler: FakeScheduler(clock: clock)), store)
    }

    private func message(
        _ seq: Int64, room: String = "101", body: String = "회의는 3시입니다", priority: PriorityTier = .group,
        thread: ThreadIdentity? = nil
    ) -> DoorayNotification {
        var item = DoorayNotification(
            title: thread == nil ? "개발팀" : "개발팀 | 점검", subtitle: nil, body: body, sender: "김철수",
            priority: priority, deliveredDate: now.addingTimeInterval(Double(seq)), isTest: false,
            channelId: room, thread: thread, channelSeq: seq, botSenderID: priority == .bot ? "777" : nil
        )
        item.tenantHost = Self.host
        item.roomReadAccountGeneration = 1
        return item
    }

    @discardableResult
    private func apply(
        _ kind: MessageChange.Kind, _ seq: Int64 = 5, room: String = "101", host: String? = host, account: UInt64 = 1,
        to engine: BoardEngine
    ) -> [BoardEffect] {
        engine.applyMessageChange(MessageChange(channelId: room, seq: seq, kind: kind), tenantHost: host, accountGeneration: account)
    }

    private func rendered(_ effects: [BoardEffect]) -> BoardSnapshot? {
        effects.lazy.compactMap { if case .renderBoard(let snapshot) = $0 { return snapshot }; return nil }.first
    }

    @Test("An edit keeps the delivered text beside the new one, and a deletion keeps the card")
    func marksWithoutApplying() throws {
        let (engine, _) = makeEngine()
        engine.showBatch([message(5), message(6, body: "다른 말")], bypassFilter: false)
        let before = try #require(engine.snapshot.cards.first)

        let edited = try #require(rendered(apply(.edited("회의는 4시입니다"), to: engine))).cards
        let first = try #require(edited.first?.messages.first { $0.channelSeq == 5 })
        #expect(first.cleanBody == "회의는 3시입니다" && first.revision == MessageRevision(editedText: "회의는 4시입니다"))
        #expect(first.annotatedBody == "수정되었음 · 회의는 4시입니다 (수정 전: 회의는 3시입니다)")
        #expect(edited.first?.messages.first { $0.channelSeq == 6 }?.revision == nil)

        #expect(rendered(apply(.edited("회의는 5시입니다"), to: engine)) != nil)
        // The same report again changes nothing.
        #expect(apply(.edited("회의는 5시입니다"), to: engine).isEmpty)
        apply(.deleted, to: engine)
        let card = try #require(engine.snapshot.cards.first)
        let last = try #require(card.messages.first { $0.channelSeq == 5 })
        #expect(last.cleanBody == "회의는 3시입니다")
        #expect(last.annotatedBody == "삭제되었음 · 회의는 5시입니다 (수정 전: 회의는 3시입니다)")
        #expect(card.id == before.id && card.totalMessageCount == 2 && card.highestPriority == before.highestPriority)

        // Reading the room still clears the marked message.
        engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 6)], tenantHost: Self.host, accountGeneration: 1)
        #expect(engine.snapshot.cards.isEmpty)
    }

    private func read(_ seq: Int64, thread: Bool, observed: Bool = true, in engine: BoardEngine) {
        if thread {
            engine.markThreadRead(channelId: "880", through: seq, tenantHost: Self.host, accountGeneration: 1, isObserved: observed)
        } else {
            engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: seq, isObserved: observed)],
                                 tenantHost: Self.host, accountGeneration: 1)
        }
    }

    private func visibleSequences(_ engine: BoardEngine) -> [Int64] {
        engine.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted()
    }

    @Test("Reading a room or thread retires the deleted messages right after the read position", arguments: [false, true])
    func readRetiresTrailingDeletions(isThread: Bool) {
        let (engine, _) = makeEngine()
        let thread = ThreadIdentity(channelId: "880", parentChannelId: "101", parentRoom: "개발팀", topic: "점검")
        let room = isThread ? "880" : "101"
        engine.showBatch((5...9).map { message($0, room: room, thread: isThread ? thread : nil) }, bypassFilter: false)
        for seq in [Int64(6), 7, 9] { apply(.deleted, seq, room: room, to: engine) }
        // Other rooms' changes must not make the board forget what it still shows as deleted.
        for seq in Int64(1)...200 { apply(.deleted, seq, room: "999", to: engine) }

        // A position that was only looked up does not show that the user saw the deletions.
        read(5, thread: isThread, observed: false, in: engine)
        #expect(visibleSequences(engine) == [6, 7, 8, 9])
        // The unread message keeps its place, and so does the deletion after it.
        read(5, thread: isThread, in: engine)
        #expect(visibleSequences(engine) == [8, 9])
        read(8, thread: isThread, in: engine)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test("A message deleted after the room was read stays until the room is read again")
    func laterDeletionWaitsForARead() {
        let (engine, _) = makeEngine()
        read(5, thread: false, in: engine)
        engine.showBatch([message(6)], bypassFilter: false)
        apply(.deleted, 6, to: engine)
        engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 5)],
                             tenantHost: Self.host, accountGeneration: 1, replacesDirectory: true)
        #expect(visibleSequences(engine) == [6])
        // Dooray repeats the old position, because the deleted message no longer counts.
        read(5, thread: false, in: engine)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test("Opening a card retires its deleted messages and keeps the unread ones")
    func openingRetiresDeletions() throws {
        let (engine, _) = makeEngine()
        var otherAccount = message(6)
        otherAccount.roomReadAccountGeneration = 2
        engine.showBatch([message(5), message(6), otherAccount], bypassFilter: false)
        let card = try #require(engine.snapshot.cards.first { $0.totalMessageCount == 2 })
        func reportsOpening() -> Bool {
            engine.activateCard(cardId: card.id, optionPressed: false).contains {
                if case .executeReadCardActivation(_, let id) = $0 { id == card.id } else { false }
            }
        }
        #expect(!reportsOpening())
        apply(.deleted, 6, to: engine)
        apply(.deleted, 6, account: 2, to: engine)
        #expect(reportsOpening())
        engine.readCardActivationDidSucceed(cardId: card.id)
        #expect(engine.snapshot.cards.first { $0.id == card.id }?.messages.map(\.channelSeq) == [5])
        #expect(engine.snapshot.cards.contains { $0.messages.contains { $0.roomReadAccountGeneration == 2 } })
    }

    @Test("A change reaches only the same message of the same account")
    func changeIsScoped() {
        let (engine, _) = makeEngine()
        engine.showBatch([message(5), message(5, room: "102", body: "다른 방")], bypassFilter: false)
        #expect(apply(.deleted, room: "103", to: engine).isEmpty)
        #expect(apply(.deleted, 7, to: engine).isEmpty)
        #expect(apply(.deleted, host: "other.example.invalid", to: engine).isEmpty)
        #expect(apply(.deleted, account: 2, to: engine).isEmpty)
        #expect(engine.snapshot.cards.flatMap(\.messages).allSatisfy { $0.revision == nil })
        apply(.deleted, room: "102", to: engine)
        #expect(engine.snapshot.cards.flatMap(\.messages).filter { $0.revision != nil }.map(\.channelId) == ["102"])
    }

    @Test("A thread reply is marked by its own thread, not its parent room")
    func threadReply() {
        let (engine, _) = makeEngine()
        let thread = ThreadIdentity(channelId: "880", parentChannelId: "101", parentRoom: "개발팀", topic: "점검")
        engine.showBatch([message(5, room: "880", thread: thread)], bypassFilter: false)
        #expect(apply(.deleted, room: "101", to: engine).isEmpty)
        #expect(rendered(apply(.deleted, room: "880", to: engine))?.cards.first?.messages.first?.revision?.isDeleted == true)
    }

    @Test("A change that arrives before its message still marks it", arguments: [false, true])
    func changeBeforeMessage(isPaused: Bool) {
        let (engine, store) = makeEngine(paused: isPaused)
        apply(.edited("회의는 4시입니다"), to: engine)
        apply(.deleted, 9, to: engine)
        let item = message(5)
        engine.showBatch([item, message(9, body: "바로 지운 말")], bypassFilter: false)
        if isPaused {
            store.update { $0.isPaused = false }
            engine.openPausedArrivals()
        }
        let shown = engine.snapshot.cards.flatMap(\.messages)
        #expect(shown.first { $0.id == item.id }?.revision?.editedText == "회의는 4시입니다")
        #expect(shown.first { $0.channelSeq == 9 }?.revision?.isDeleted == true)
    }

    @Test("Snoozed, dismissed and recent copies carry the mark when they return")
    func inactiveCopies() throws {
        let (engine, _) = makeEngine()
        engine.showBatch([message(5), message(5, room: "102", body: "닫을 말")], bypassFilter: false)
        let snoozed = try #require(engine.snapshot.cards.first { $0.channelId == "101" })
        let dismissed = try #require(engine.snapshot.cards.first { $0.channelId == "102" })
        engine.snoozeCard(cardId: snoozed.id, duration: 600)
        engine.dismissCard(cardId: dismissed.id)
        apply(.deleted, to: engine)
        apply(.edited("고친 말"), room: "102", to: engine)
        #expect(engine.recentHistory(fallbackCandidates: []).map(\.snippet).sorted() == [
            "삭제되었음 · 회의는 3시입니다", "수정되었음 · 고친 말 (수정 전: 닫을 말)",
        ])
        engine.wakeSnoozedCard(cardId: snoozed.id)
        _ = engine.restoreDismissed(cardId: dismissed.id)
        let messages = engine.snapshot.cards.flatMap(\.messages)
        #expect(messages.first { $0.channelId == "101" }?.revision?.isDeleted == true)
        #expect(messages.first { $0.channelId == "102" }?.revision?.editedText == "고친 말")
    }

    @Test("A banner is updated in place and never shown again for a change")
    func banner() throws {
        let (engine, _) = makeEngine(.banner)
        let item = message(5)
        engine.showBatch([item], bypassFilter: false)
        let effects = apply(.deleted, to: engine)
        let updates = effects.compactMap { effect -> DoorayNotification? in
            if case .updateBanner(let item) = effect { return item }
            return nil
        }
        #expect(updates.map(\.id) == [item.id] && updates.first?.revision?.isDeleted == true)
        #expect(!effects.contains { if case .showBanner = $0 { true } else if case .playHighPrioritySound = $0 { true } else { false } })
    }

    @Test("An edit to one of the repeats in a banner row gives it a row of its own")
    func bannerRepeat() throws {
        let (engine, _) = makeEngine()
        engine.showBatch([Int64(1), 2, 3].map { message($0, body: "디스크 사용량 90% 초과", priority: .bot) }, bypassFilter: false)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.messages.map(\.repeatCount) == [3])
        // A banner row holds repeats only when a card returns as a banner.
        engine.snoozeCard(cardId: card.id, duration: 600)
        engine.setDisplayMode(.banner)
        engine.wakeSnoozedCard(cardId: card.id)
        let row = try #require(engine.bannerNotifications.first)
        try #require(engine.bannerNotifications.count == 1 && row.repeatCount == 3)

        let effects = apply(.edited("디스크 정리 완료"), 2, to: engine)
        let rows = engine.bannerNotifications
        #expect(rows.map(\.repeatCount).sorted() == [1, 2])
        #expect(rows.first { $0.repeatCount == 1 }?.channelSeq == 2)
        #expect(rows.first { $0.repeatCount == 1 }?.revision?.editedText == "디스크 정리 완료")
        #expect(rows.first { $0.repeatCount == 2 }?.revision == nil)
        #expect(effects.contains(.replaceBannerReceiptRow(row.id, with: rows)))
        #expect(!effects.contains { if case .showBanner = $0 { true } else if case .playHighPrioritySound = $0 { true } else { false } })
    }

    @Test("A summary follows the latest text and knows that a message was deleted")
    func summaries() throws {
        let long = "배포는 오늘 오후 세 시에 시작합니다. 담당자는 확인 후 회신 바랍니다. 점검 항목은 문서를 봐 주세요."
        let (engine, _) = makeEngine(summaries: true)
        let requested = engine.showBatch([message(5, body: long), message(6, body: long + " 추가")], bypassFilter: false)
        let first = try #require(requested.compactMap { effect -> String? in
            if case .requestCardSummary(_, let fingerprint) = effect { return fingerprint }
            return nil
        }.first)
        var fingerprints: Set = [first]
        for kind in [MessageChange.Kind.edited("배포는 내일로 미룹니다. " + long), .deleted] {
            for case .requestCardSummary(let card, let fingerprint) in apply(kind, to: engine) {
                #expect(card.messages.contains { $0.currentBody.hasPrefix("배포는 내일로") })
                fingerprints.insert(fingerprint)
            }
        }
        #expect(fingerprints.count == 3)
    }

    @Test("A forwarding heading is shown, filtered and hidden with its message, but never counts as a mention")
    func forwardedHeading() {
        var item = message(5)
        item.forwardedFrom = "장애 알림 · 김개발 작성"
        #expect(item.annotatedBody == "FW: 장애 알림 · 김개발 작성\n회의는 3시입니다")
        #expect(NotificationClassifier.priority(for: item, rule: MentionRule(keywords: ["김개발"])) == .group)
        #expect(SettingsSnapshot(mutedKeywords: ["장애 알림"]).isNotificationMutedByKeyword(item, isVIP: false))
        var plain = item
        plain.forwardedFrom = nil
        #expect(CardSummaryPolicy.fingerprint(for: ChannelCard(channelId: "101", title: "개발팀", messages: [item]))
            != CardSummaryPolicy.fingerprint(for: ChannelCard(channelId: "101", title: "개발팀", messages: [plain])))
        item.restrictContent(to: .senderOnly)
        #expect(item.forwardedFrom == nil && item.annotatedBody == "새 메시지가 도착했습니다.")
    }

    @Test("Text alone never repeats itself")
    func annotation() {
        var item = message(5)
        #expect(item.annotatedBody == "회의는 3시입니다")
        // The card already held the latest text when the edit was reported.
        item.revision = MessageRevision(editedText: item.cleanBody)
        #expect(item.annotatedBody == "수정되었음 · 회의는 3시입니다")
        item.cleanBody = ""
        item.revision = MessageRevision(isDeleted: true)
        #expect(item.annotatedBody == "삭제되었음")
    }
}
