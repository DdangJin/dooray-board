import DoorayBoardCore
import Foundation
import Testing

@Suite("Wave 4 Core Enhancements")
struct Wave4CoreTests {
    private func makeHarness(
        settings: SettingsSnapshot = SettingsSnapshot(),
        initialDate: Date = Date(timeIntervalSince1970: 1_796_173_200)
    ) -> (
        engine: BoardEngine,
        clock: FakeClock,
        scheduler: FakeScheduler,
        store: InMemorySettingsStore
    ) {
        let clock = FakeClock(initialDate: initialDate)
        let cal = FakeCalendar()
        let store = InMemorySettingsStore(initial: settings)
        let scheduler = FakeScheduler(clock: clock)
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: store,
            scheduler: scheduler
        )
        return (engine, clock, scheduler, store)
    }

    @Test("A message that arrives again under a new ID stays as it was first shown")
    func deduplicatesByRoomAndSequence() {
        let h = makeHarness()
        let n1 = DoorayNotification(
            id: UUID(),
            title: "백엔드팀",
            subtitle: nil,
            body: "배포 확인 부탁드립니다",
            priority: .group,
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "1001",
            channelSeq: 7
        )
        let n2 = DoorayNotification(
            id: UUID(),
            title: "백엔드팀",
            subtitle: nil,
            body: "배포 확인 부탁드립니다 (다시 받음)",
            priority: .mention,
            deliveredDate: h.clock.now().addingTimeInterval(2),
            isTest: false,
            channelId: "1001",
            channelSeq: 7
        )
        h.engine.show(n1)
        #expect(h.engine.show(n2).isEmpty)

        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.messages == [n1])
        #expect(h.engine.snapshot.recentNotifications == [n1])
    }

    @Test("Evicting >30 cards cancels the orphaned in-flight summary")
    func cancelsOrphanedSummaryOnEviction() throws {
        var settings = SettingsSnapshot()
        settings.enableOnDeviceSummary = true
        let h = makeHarness(settings: settings)

        var evictedTargetId: UUID?
        for idx in 1...31 {
            let msg = DoorayNotification(
                title: "채널-\(idx)",
                subtitle: nil,
                body: idx == 1 ? String(repeating: "장애원인분석로그내용 ", count: 15) : "짧은 메시지 \(idx)",
                priority: idx == 1 ? .group : .mention,
                deliveredDate: h.clock.now().addingTimeInterval(TimeInterval(idx)),
                isTest: false,
                channelId: "\(100 + idx)",
                channelSeq: 1
            )
            let eff = h.engine.show(msg)
            if idx == 1 {
                let firstCard = try #require(h.engine.snapshot.cards.first)
                evictedTargetId = firstCard.id
                let fp = eff.compactMap { effect -> String? in
                    if case .requestCardSummary(let c, let fp) = effect, c.id == firstCard.id { return fp }
                    return nil
                }.first
                if let fp {
                    h.engine.markCardSummarizing(cardId: firstCard.id, fingerprint: fp)
                }
            } else if idx == 31 {
                let cancelledEvicted = eff.contains { effect in
                    if case .cancelCardSummary(let id) = effect { return id == evictedTargetId }
                    return false
                }
                #expect(cancelledEvicted)
            }
        }
        #expect(h.engine.snapshot.cards.count == 30)
    }

    @Test("Memory pressure syncs pausedArrivalCount with the trimmed recent list")
    func memoryPressurePausedCount() {
        var settings = SettingsSnapshot()
        settings.isPaused = true
        settings.filterMode = .priorityAll
        let h = makeHarness(settings: settings)

        // Record 8 paused arrivals, then purge memory pressure (critical: true trims recent to 5)
        for i in 1...8 {
            let dm = DoorayNotification(
                title: "DM \(i)",
                subtitle: nil,
                body: "hello \(i)",
                priority: .dm,
                deliveredDate: h.clock.now().addingTimeInterval(TimeInterval(i)),
                isTest: false,
                channelId: "\(200 + i)",
                channelSeq: 1
            )
            h.engine.show(dm)
        }
        #expect(h.engine.snapshot.pausedArrivalCount == 8)

        h.engine.purgeCachesOnMemoryPressure(critical: true)
        #expect(h.engine.snapshot.recentNotifications.count == 5)
        #expect(h.engine.snapshot.pausedArrivalCount == 5)
    }

    @Test("Inline-attachment DM stays .dm on ingest and reclassify when no mention keyword matches")
    func inlineAttachmentDMNotDowngraded() {
        let h = makeHarness()
        let att = NotificationAttachment(title: "빌드 로그", text: "성공했습니다", titleLink: nil, colorHex: "#00ff00")
        let dmWithAtt = NotificationClassifier.makeNotification(
            title: "김철수",
            subtitle: nil,
            body: "확인해주세요",
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "3000",
            attachment: att,
            rule: MentionRule(keywords: ["@alice"]),
            channelSeq: 1
        )
        #expect(dmWithAtt.priority == .dm)

        h.engine.show(dmWithAtt)
        #expect(h.engine.snapshot.cards.first?.highestPriority == .dm)

        h.engine.reclassifyAll()
        #expect(h.engine.snapshot.cards.first?.highestPriority == .dm)
    }

    @Test("Timestamp-bounded markAllRead(before:) preserves newer arrivals")
    func markAllReadBeforePreservesNewer() {
        let h = makeHarness()
        let older = DoorayNotification(
            title: "방 A",
            subtitle: nil,
            body: "이전 메시지",
            priority: .group,
            deliveredDate: h.clock.now().addingTimeInterval(-30),
            isTest: false,
            channelId: "10",
            channelSeq: 10
        )
        let newer = DoorayNotification(
            title: "방 A",
            subtitle: nil,
            body: "방금 도착한 메시지",
            priority: .group,
            deliveredDate: h.clock.now().addingTimeInterval(5),
            isTest: false,
            channelId: "10",
            channelSeq: 11
        )
        h.engine.show(older)
        h.engine.show(newer)
        #expect(h.engine.snapshot.cards.first?.messages.count == 2)

        h.engine.markAllRead(includeTest: false, before: h.clock.now())
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.messages.map(\.id) == [newer.id])
    }

    @Test(arguments: [false, true])
    func enablingSummariesOutOfViewDefersTheFirstRequestUntilReveal(screenLocked: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(enableOnDeviceSummary: false))
        let message = DoorayNotification(
            title: "개발팀", subtitle: nil,
            body: """
            API 서버의 응답 지연 원인을 파악 중입니다. 오늘 배포한 변경 사항을 되돌릴지 결정해야 합니다.
            먼저 오류가 늘기 시작한 시각을 확인하고, 이전 배포와 비교한 수치를 공유해 주세요.
            데이터베이스 연결 수도 늘어났으니 연결 대기 시간이 함께 늘어났는지 확인 부탁드립니다.
            """,
            sender: "홍길동", priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "50", channelSeq: 1
        )
        h.engine.show(message)
        let card = try #require(h.engine.snapshot.cards.first)
        try #require(CardSummaryPolicy.shouldSummarize(card))
        if screenLocked {
            h.engine.setScreenLocked(true)
        } else {
            h.engine.setBoardHidden(true)
        }

        h.store.update { $0.enableOnDeviceSummary = true }
        #expect(h.engine.refreshSummariesForSettingsChange().isEmpty)

        let revealed = screenLocked ? h.engine.setScreenLocked(false) : h.engine.setBoardHidden(false)
        let requestedCards = revealed.compactMap { effect -> UUID? in
            if case .requestCardSummary(let card, _) = effect { return card.id }
            return nil
        }
        #expect(requestedCards == [card.id])
        #expect(!h.engine.refreshSummariesForSettingsChange().contains {
            if case .requestCardSummary = $0 { return true }
            return false
        })
    }

    @Test("Substantive-only summary fingerprint skips trivial acks and keeps stale summary until refreshed",
          arguments: ["네 확인했습니다", "👍", "👩‍💻", "네 👩‍💻"])
    func staleWhileRevalidateAndTrivialAckFingerprint(acknowledgment: String) throws {
        var settings = SettingsSnapshot()
        settings.enableOnDeviceSummary = true
        let h = makeHarness(settings: settings)

        let cardId = UUID()
        let msg1 = DoorayNotification(
            title: "개발팀",
            subtitle: nil,
            body: "API 서버 레이턴시 급증 원인 파악 중입니다. 배포 롤백 여부를 결정해야 합니다.",
            sender: "홍길동",
            priority: .group,
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "50",
            channelSeq: 1
        )
        let msg2 = DoorayNotification(
            title: "개발팀",
            subtitle: nil,
            body: "데이터베이스 커넥션 풀 임계치 초과 알람도 같이 확인됐으니 즉시 조치가 필요합니다.",
            sender: "이영희",
            priority: .group,
            deliveredDate: h.clock.now().addingTimeInterval(5),
            isTest: false,
            channelId: "50",
            channelSeq: 2
        )
        h.engine.show(msg1)
        let eff2 = h.engine.show(msg2)
        let fpInitial = try #require(eff2.compactMap { eff -> String? in
            if case .requestCardSummary(_, let fp) = eff { return fp }
            return nil
        }.first)

        let resolvedCardId = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.applyCardSummary(cardId: resolvedCardId, fingerprint: fpInitial, summary: "DB 커넥션 풀 초과로 롤백 결정 필요", actionTag: "확인 필요", isTransientFailure: false)
        #expect(h.engine.snapshot.cards.first?.summaryText == "DB 커넥션 풀 초과로 롤백 결정 필요")

        // Appending trivial ack must NOT clear summary or change fingerprint
        let trivialMsg = DoorayNotification(
            title: "개발팀",
            subtitle: nil,
            body: acknowledgment,
            sender: "박민수",
            priority: .group,
            deliveredDate: h.clock.now().addingTimeInterval(10),
            isTest: false,
            channelId: "50",
            channelSeq: 3
        )
        let effTrivial = h.engine.show(trivialMsg)
        let afterAck = try #require(h.engine.snapshot.cards.first)
        #expect(afterAck.summaryText == "DB 커넥션 풀 초과로 롤백 결정 필요")
        #expect(CardSummaryPolicy.fingerprint(for: afterAck) == fpInitial)
        #expect(!effTrivial.contains { if case .requestCardSummary = $0 { return true }; return false })

        // Appending substantive message retains stale summaryText while requesting new summary
        let msg4 = DoorayNotification(
            title: "개발팀",
            subtitle: nil,
            body: "롤백 배포 2분 내 완료 예정이며 장애 티켓으로 전환하겠습니다.",
            sender: "홍길동",
            priority: .group,
            deliveredDate: h.clock.now().addingTimeInterval(20),
            isTest: false,
            channelId: "50",
            channelSeq: 4
        )
        let effSubstantive = h.engine.show(msg4)
        #expect(h.engine.snapshot.cards.first?.summaryText == "DB 커넥션 풀 초과로 롤백 결정 필요")
        #expect(effSubstantive.contains { if case .requestCardSummary = $0 { return true }; return false })
        _ = cardId
    }

    @Test("Acknowledgments do not hide retained substantive messages from board summaries")
    func acknowledgmentsBeyondRenderedRowsPreserveSummary() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))

        func show(_ id: Int, _ body: String) -> [BoardEffect] {
            h.engine.show(DoorayNotification(
                title: "Release", subtitle: nil, body: body,
                sender: "Participant", priority: .group, deliveredDate: h.clock.now().addingTimeInterval(Double(id)),
                isTest: false, channelId: "50", channelSeq: Int64(id)
            ))
        }

        func requests(in effects: [BoardEffect]) -> [String] {
            effects.compactMap { if case .requestCardSummary(_, let fingerprint) = $0 { fingerprint } else { nil } }
        }

        for id in 1...6 { _ = show(id, "Review the deployment plan for stage \(id)") }
        let fingerprint = try #require(requests(in: show(7, "Confirm readiness before deployment")).first)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.applyCardSummary(cardId: cardID, fingerprint: fingerprint, summary: "Confirm readiness")

        for id in 8...15 {
            #expect(requests(in: show(id, "OK")).isEmpty)
        }

        let after = try #require(h.engine.snapshot.cards.first)
        #expect(after.messages.map(\.channelSeq) == [15, 14, 13, 12, 11, 10, 9, 8])
        #expect(after.totalMessageCount == 15)
        #expect(after.summaryText == "Confirm readiness")
        #expect(CardSummaryPolicy.shouldSummarize(after))
        #expect(CardSummaryPolicy.promptMessages(for: after).map(\.channelSeq) == [7, 6, 5, 4, 3, 2])
        #expect(CardSummaryPolicy.fingerprint(for: after) == fingerprint)

        let updated = try #require(requests(in: show(16, "Delay deployment until tomorrow")).first)
        #expect(updated != fingerprint)
        #expect(h.engine.snapshot.cards.first?.summaryText == "Confirm readiness")
        h.engine.applyCardSummary(cardId: cardID, fingerprint: fingerprint, summary: "Obsolete result")
        #expect(h.engine.snapshot.cards.first?.summaryText == "Confirm readiness")
        h.engine.applyCardSummary(cardId: cardID, fingerprint: updated, summary: "Delay deployment")
        #expect(h.engine.snapshot.cards.first?.summaryText == "Delay deployment")
    }

    enum ConfirmationSummaryCase: CaseIterable {
        case plainText, literalJSON, hiddenParent
    }

    @Test("Late thread confirmation keeps the prior summary for a still-eligible visible card",
          arguments: ConfirmationSummaryCase.allCases)
    func lateThreadConfirmationSummary(scenario: ConfirmationSummaryCase) throws {
        let identity = ThreadIdentity(channelId: "50", parentRoom: "개발팀", topic: "배포")
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.enableOnDeviceSummary = true
        if scenario == .hiddenParent {
            settings.hiddenChannelTitles = [identity.parentRoom]
        }
        let h = makeHarness(settings: settings)
        let text = String(repeating: "Confirm the release checklist before deployment. ", count: 3)
        let body = scenario == .plainText ? text : #"{"type":0,"text":"\#(text)"}"#
        let message = DoorayNotification(
            title: "개발팀 | 배포", subtitle: nil,
            body: body, sender: "참여자 A", priority: .group, deliveredDate: h.clock.now(),
            isTest: false, channelId: identity.channelId, channelSeq: 1
        )
        func requests(_ effects: [BoardEffect]) -> [String] {
            effects.compactMap { if case .requestCardSummary(_, let fingerprint) = $0 { fingerprint } else { nil } }
        }

        let original = try #require(requests(h.engine.show(message)).first)
        let before = try #require(h.engine.snapshot.cards.first)
        #expect(before.messages.first?.thread == nil)
        h.engine.applyCardSummary(cardId: before.id, fingerprint: original, summary: "Review release checklist",
                                  actionTag: "확인 요청", isTransientFailure: false)
        #expect(h.engine.snapshot.cards.first?.summaryText == "Review release checklist")

        #expect(requests(h.engine.confirmThreads([identity])).isEmpty)
        if scenario == .hiddenParent {
            #expect(h.engine.snapshot.cards.isEmpty)
            return
        }

        let after = try #require(h.engine.snapshot.cards.first)
        #expect(after.id == before.id)
        #expect(after.messages.map(\.id) == [message.id])
        #expect(after.messages.first?.thread == identity)
        #expect(after.messages.first?.cleanBody == body)
        #expect(after.summaryText == "Review release checklist")
        #expect(after.summaryActionTag == "확인 요청")
    }

    @Test(arguments: [false, true])
    func lateThreadConfirmationKeepsInFlightSummary(literalJSON: Bool) throws {
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.enableOnDeviceSummary = true
        let h = makeHarness(settings: settings)
        let identity = ThreadIdentity(channelId: "50", parentRoom: "Example", topic: "Release")
        let text = String(repeating: "Confirm the release checklist before deployment. ", count: 3)
        let body = literalJSON ? #"{"type":0,"text":"\#(text)"}"# : text
        let message = DoorayNotification(
            title: "Example | Release", subtitle: nil, body: body,
            sender: "Sender", priority: .group, deliveredDate: h.clock.now(),
            isTest: false, channelId: identity.channelId, channelSeq: 1
        )
        let initial = h.engine.show(message)
        let card = try #require(h.engine.snapshot.cards.first)
        let original = try #require(initial.compactMap {
            if case .requestCardSummary(_, let fingerprint) = $0 { fingerprint } else { nil }
        }.first)
        let effects = h.engine.confirmThreads([identity])
        #expect(h.engine.snapshot.cards.first?.messages.first?.cleanBody == body)
        #expect(!effects.contains(.cancelCardSummary(cardId: card.id)))
        #expect(!effects.contains { if case .requestCardSummary = $0 { true } else { false } })
        h.engine.applyCardSummary(cardId: card.id, fingerprint: original, summary: "Verify checklist before launch",
                                  actionTag: nil, isTransientFailure: false)
        #expect(h.engine.snapshot.cards.first?.summaryText == "Verify checklist before launch")
    }

    @Test func partialSnoozedExclusionInvalidatesSummary() throws {
        var settings = SettingsSnapshot()
        settings.enableOnDeviceSummary = true
        let h = makeHarness(settings: settings)
        let messages = (1...2).map { DoorayNotification(title: "Example", subtitle: nil,
            body: String(repeating: "Review the release \($0). ", count: 8), sender: "Example",
            priority: .group, deliveredDate: h.clock.now().addingTimeInterval(Double($0)), isTest: false, channelId: "50",
            channelSeq: Int64($0)) }
        h.engine.showBatch(messages)
        let card = try #require(h.engine.snapshot.cards.first)
        h.engine.applyCardSummary(cardId: card.id, fingerprint: CardSummaryPolicy.fingerprint(for: card),
                                  summary: "Old information", actionTag: "Review", isTransientFailure: false)
        h.engine.snoozeCard(cardId: card.id, duration: 3600)
        let before = try #require(h.engine.snapshot.snoozedCards.first)
        try #require(before.card.summaryText != nil && before.card.summaryActionTag != nil)
        h.store.update { $0.mutedKeywords = ["release 1"] }
        let changes = h.engine.applyFilterChanges()
        let remaining = try #require(h.engine.snapshot.snoozedCards.first)
        #expect(remaining.card.messages.map(\.id) == [messages[1].id])
        #expect(remaining.wakeAt == before.wakeAt)
        #expect(remaining.card.summaryText == nil && remaining.card.summaryActionTag == nil)
        #expect(changes.contains(.renderBoard(h.engine.snapshot)))
    }

    @Test("Summary identity includes displayed prompt inputs beyond string lengths")
    func summaryIdentityTracksDisplayedInputs() {
        let message = DoorayNotification(
            title: "개발팀", subtitle: nil, body: "승인 요청", sender: "참여자 A",
            priority: .group, deliveredDate: Date(timeIntervalSince1970: 1_796_173_200), isTest: false,
            channelId: "50", channelSeq: 1
        )
        let card = ChannelCard(channelId: "50", title: message.title, messages: [message])
        let original = CardSummaryPolicy.fingerprint(for: card)
        var updated = card
        updated.messages[0].cleanBody = "취소 요청"
        #expect(CardSummaryPolicy.fingerprint(for: updated) != original)
        updated = card
        updated.messages[0].sender = "참여자 B"
        #expect(CardSummaryPolicy.fingerprint(for: updated) != original)
        updated = card
        updated.messages[0].priority = .mention
        #expect(CardSummaryPolicy.fingerprint(for: updated) != original)
        updated = card
        updated.messages[0].repeatCount = 2
        #expect(CardSummaryPolicy.fingerprint(for: updated) != original)
        updated = card
        updated.title = "운영팀"
        #expect(CardSummaryPolicy.fingerprint(for: updated) != original)
    }

    @Test("Compact mode identity tracks attachment omission but ignores acknowledgment-only padding")
    func compactSummaryIdentityTracksItsOwnInputs() {
        let date = Date(timeIntervalSince1970: 1_796_173_200)
        let content = DoorayNotification(
            title: "개발팀", subtitle: nil, body: "배포 승인 요청",
            priority: .group, deliveredDate: date, isTest: false, channelId: "50",
            attachment: NotificationAttachment(title: "배포", text: "기존 일정 참조", titleLink: nil, colorHex: nil),
            channelSeq: 1
        )
        let acknowledgments = (Int64(2)...4).map { seq in
            DoorayNotification(
                title: content.title, subtitle: nil, body: "확인",
                priority: .group, deliveredDate: date.addingTimeInterval(Double(seq)), isTest: false,
                channelId: "50", channelSeq: seq
            )
        }
        let card = ChannelCard(channelId: "50", title: content.title, messages: [content])
        var pair = card
        pair.messages.insert(acknowledgments[0], at: 0)
        #expect(CardSummaryPolicy.fingerprint(for: card) != CardSummaryPolicy.fingerprint(for: pair))

        var padded = card
        padded.messages.insert(contentsOf: acknowledgments.reversed(), at: 0)
        let original = CardSummaryPolicy.fingerprint(for: pair)
        #expect(CardSummaryPolicy.fingerprint(for: padded) == original)
        padded.messages[0].cleanBody = "감사"
        #expect(CardSummaryPolicy.fingerprint(for: padded) == original)
        padded.messages[3].cleanBody = "배포 취소 요청"
        #expect(CardSummaryPolicy.fingerprint(for: padded) != original)
    }

    @Test("The summary key ignores text outside both prompts, but keeps issue tags from clipped text")
    func summaryIdentityLimitsBodyAndWindow() {
        let date = Date(timeIntervalSince1970: 1_796_173_200)
        let longPrefix = String(repeating: "업무 검토 ", count: 50)
        let latestBody = longPrefix + "확인"
        let messages = (Int64(1)...7).reversed().map { seq -> DoorayNotification in
            let deliveredDate = date.addingTimeInterval(Double(seq))
            return DoorayNotification(
                title: "개발팀", subtitle: nil,
                body: seq == 7 ? latestBody : "배포 검토",
                priority: .group, deliveredDate: deliveredDate, isTest: false, channelId: "50", channelSeq: seq
            )
        }
        let card = ChannelCard(channelId: "50", title: "개발팀", messages: messages)
        let original = CardSummaryPolicy.fingerprint(for: card)

        var updated = card
        updated.messages[6].cleanBody = "요약 대상보다 이전에 받은 긴 공지"
        updated.messages[0].cleanBody = longPrefix + "검증 자료"
        #expect(CardSummaryPolicy.fingerprint(for: updated) == original)

        updated.messages[0].cleanBody = longPrefix + "장애"
        #expect(CardSummaryPolicy.fingerprint(for: updated) != original)
    }

    @Test("Alert-storm bot repeat coalescing folds identical bot alerts within 300s")
    func alertStormBotCoalescing() {
        let h = makeHarness()
        for i in 0..<4 {
            let bot = DoorayNotification(
                title: "Grafana Alerts",
                subtitle: nil,
                body: "Grafana: [FIRING:1] High CPU Usage on api-node-01",
                sender: "Grafana",
                cleanBody: "[FIRING:1] High CPU Usage on api-node-01",
                priority: .bot,
                deliveredDate: h.clock.now().addingTimeInterval(TimeInterval(i * 30)),
                isTest: false,
                channelId: "400",
                channelSeq: Int64(i + 1)
            )
            h.engine.show(bot)
        }

        let card = h.engine.snapshot.cards.first
        #expect(card?.messages.count == 1)
        #expect(card?.messages.first?.repeatCount == 4)
        #expect(card?.overflowMessageCount == 0)
    }

    @Test("VIP rooms bypass filterMode, sort higher within tier, and survive auto-expire when keepHighPriorityOnAutoExpire is true")
    func vipRoomsBehavior() {
        var settings = SettingsSnapshot()
        settings.filterMode = .dmAndMentionOnly
        settings.autoExpireOption = .minutes30
        settings.keepHighPriorityOnAutoExpire = true
        let h = makeHarness(settings: settings)

        h.engine.toggleVIPChannel(title: "장애 대응방")
        #expect(h.store.load().vipChannelTitles.contains("장애 대응방"))

        let vipMsg = DoorayNotification(
            title: "장애 대응방",
            subtitle: nil,
            body: "DB 복구 진행 중",
            sender: "홍길동",
            priority: .group,
            deliveredDate: h.clock.now().addingTimeInterval(-3600),
            isTest: false,
            channelId: "500",
            channelSeq: 1
        )
        let normalGroup = DoorayNotification(
            title: "잡담방",
            subtitle: nil,
            body: "점심 뭐 먹죠?",
            sender: "김철수",
            priority: .group,
            deliveredDate: h.clock.now(),
            isTest: false,
            channelId: "501",
            channelSeq: 1
        )

        h.engine.showBatch([vipMsg, normalGroup], bypassFilter: false)
        // Normal group is filtered out by dmAndMentionOnly, VIP passes through
        #expect(h.engine.snapshot.cards.map(\.title) == ["장애 대응방"])
        #expect(h.engine.snapshot.cards.first?.isVIP == true)

        // Auto-expire preserves VIP card when keepHighPriorityOnAutoExpire == true
        h.engine.pruneExpiredNotifications()
        #expect(h.engine.snapshot.cards.count == 1)
    }
}
