import DoorayBoardCore
import Foundation
import Testing

private struct FakeDeepLinkResolver: DeepLinkResolverPort {
    let apiHost: String?
    var requiresMemberId = false

    func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        guard let apiHost, let channelId, DeepLinkValidator.isStrictAsciiDigits(channelId) else { return nil }
        if requiresMemberId, !DeepLinkValidator.isStrictAsciiDigits(memberId) { return nil }
        var urlStr = "dooray-messenger-pubo://\(apiHost)/messenger/channel/\(channelId)"
        if let memberId, !memberId.isEmpty {
            urlStr += "?memberId=\(memberId)"
        }
        return URL(string: urlStr)
    }
}

private final class LocalStubWorkspace: @unchecked Sendable, WorkspacePort {
    func isDoorayMessengerRunning() -> Bool { true }
    func activateDoorayMessenger() -> Bool { true }
    func openURL(_ url: URL) -> Bool { true }
    func accessibilityMotionInput() -> AccessibilityMotionInput { AccessibilityMotionInput() }
    func playHighPrioritySound() {}
}

@Suite("Wave 5 Core Reliability & Features")
struct Wave5CoreReliabilityAndFeaturesTests {

    @Test("Late bot downgrade filters the message without losing the human conversation", arguments: FilterMode.allCases)
    func lateBotDowngradeInMixedCard(mode: FilterMode) throws {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: mode))
        let rule = MentionRule(keywords: ["@호출"])
        let now = h.clock.now()
        let human = NotificationClassifier.makeNotification(
            recId: 800, title: "업무", subtitle: nil, body: "확인 부탁해요.",
            deliveredDate: now, isTest: false, channelId: "801", attachment: nil, rule: rule
        )
        let webhook = NotificationClassifier.makeNotification(
            recId: 801, title: "업무", subtitle: nil, body: "project-label",
            deliveredDate: now.addingTimeInterval(1), isTest: false, channelId: "801", attachment: nil, rule: rule
        )
        try #require(human.priority == .dm && webhook.priority == .dm)
        let arrival = h.engine.showBatch([human, webhook], bypassFilter: false)
        try #require(arrival.contains {
            if case .requestAttachmentEnrichment(let item, "801") = $0 { return item.id == webhook.id }
            return false
        })
        let before = try #require(h.engine.snapshot.cards.first)
        try #require(Set(before.messages.map(\.id)) == [human.id, webhook.id])
        try #require(!before.isPinned && !before.isVIP)

        let (applied, effects) = h.engine.applyAttachment(
            notificationId: webhook.id,
            channelId: webhook.channelId,
            attachment: NotificationAttachment(title: "배포 안내", text: "일반 정보", titleLink: nil, colorHex: nil)
        )
        try #require(applied)
        let renderedCards = effects.compactMap { effect -> [ChannelCard]? in
            if case .renderBoard(let snapshot) = effect { return snapshot.cards }
            return nil
        }
        let card = try #require(renderedCards.last?.first { $0.id == before.id })
        #expect(card.highestPriority == .dm)
        let rows = card.messages.map { "\($0.cleanBody):\($0.priority)" }
        let expected = mode == .priorityAll ? ["project-label:bot", "확인 부탁해요.:dm"] : ["확인 부탁해요.:dm"]
        #expect(rows == expected)
    }

    private func makeTestEngine(
        initialSettings: SettingsSnapshot = SettingsSnapshot(),
        startNow: Date = Date(timeIntervalSince1970: 1_800_000_000),
        readSync: (any ReadSyncWatcherPort)? = nil,
        deepLinkResolver: (any DeepLinkResolverPort)? = nil,
        accountMemberId: (@Sendable (String) -> String?)? = nil
    ) -> (
        engine: BoardEngine,
        clock: FakeClock,
        cal: FakeCalendar,
        settings: InMemorySettingsStore,
        scheduler: FakeScheduler
    ) {
        let clock = FakeClock(initialDate: startNow)
        let cal = FakeCalendar()
        let settings = InMemorySettingsStore(initial: initialSettings)
        let scheduler = FakeScheduler(clock: clock)
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: settings,
            scheduler: scheduler,
            deepLinkResolver: deepLinkResolver,
            workspace: LocalStubWorkspace(),
            readSyncWatcher: readSync,
            accountMemberId: accountMemberId,
            logger: StubLogger()
        )
        return (engine, clock, cal, settings, scheduler)
    }

    @Test("Safe bot coalescing avoids merging unenriched or different-text webhook alerts and omits dead-UUID enrich")
    func safeBotCoalescing() {
        let h = makeTestEngine()
        let now = h.clock.now()

        // 1. Two unenriched standalone webhook alerts (shouldEnrich = true) must NOT coalesce before enrichment
        let u1 = DoorayNotification(
            recId: 10,
            title: "Grafana",
            subtitle: nil,
            body: "Grafana",
            cleanBody: "Grafana",
            priority: .bot,
            deliveredDate: now,
            isTest: false,
            channelId: "90001"
        )
        let u2 = DoorayNotification(
            recId: 11,
            title: "Grafana",
            subtitle: nil,
            body: "Grafana",
            cleanBody: "Grafana",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(5),
            isTest: false,
            channelId: "90001"
        )
        _ = h.engine.showBatch([u1, u2], bypassFilter: false)
        #expect(h.engine.snapshot.cards.first?.messages.count == 2)

        // 2. Enriched bot alerts with same title but different attachment.text do NOT coalesce
        let e1 = DoorayNotification(
            recId: 20,
            title: "Sentry",
            subtitle: nil,
            body: "Sentry Alert",
            cleanBody: "Sentry Alert",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(20),
            isTest: false,
            channelId: "bot-2",
            attachment: NotificationAttachment(title: "CPU Alert", text: "db-01 98%", titleLink: nil, colorHex: nil)
        )
        let e2 = DoorayNotification(
            recId: 21,
            title: "Sentry",
            subtitle: nil,
            body: "Sentry Alert",
            cleanBody: "Sentry Alert",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(25),
            isTest: false,
            channelId: "bot-2",
            attachment: NotificationAttachment(title: "CPU Alert", text: "app-03 95%", titleLink: nil, colorHex: nil)
        )
        _ = h.engine.showBatch([e1, e2], bypassFilter: false)
        let sentryCard = h.engine.snapshot.cards.first { $0.channelId == "bot-2" }
        #expect(sentryCard?.messages.count == 2)

        // 3. Truly identical enriched bot alerts coalesce (repeatCount == 2) and emit NO dead-UUID enrich effect for duplicate
        let dup1 = DoorayNotification(
            recId: 30,
            title: "GitHub Actions",
            subtitle: nil,
            body: "GitHub Bot: main #100 passed",
            sender: "GitHub Bot",
            cleanBody: "main #100 passed",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(40),
            isTest: false,
            channelId: "bot-3",
            attachment: NotificationAttachment(title: "CI #100", text: "ok", titleLink: nil, colorHex: nil)
        )
        let dup2 = DoorayNotification(
            recId: 31,
            title: "GitHub Actions",
            subtitle: nil,
            body: "GitHub Bot: main #100 passed",
            sender: "GitHub Bot",
            cleanBody: "main #100 passed",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(50),
            isTest: false,
            channelId: "bot-3",
            attachment: NotificationAttachment(title: "CI #100", text: "ok", titleLink: nil, colorHex: nil)
        )
        _ = h.engine.showBatch([dup1], bypassFilter: false)
        let dupEffects = h.engine.showBatch([dup2], bypassFilter: false)
        let ciCard = h.engine.snapshot.cards.first { $0.channelId == "bot-3" }
        #expect(ciCard?.messages.count == 1)
        #expect(ciCard?.messages.first?.repeatCount == 2)
        let enrichedDup2 = dupEffects.contains { effect in
            if case .requestAttachmentEnrichment(let n, _) = effect {
                return n.id == dup2.id
            }
            return false
        }
        #expect(!enrichedDup2)
    }

    @Test("applyAttachment .dm -> .bot downgrade prunes filtered cards/banners and notifies active count")
    func dmToBotDowngradePrunesAndNotifies() {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
        let now = h.clock.now()
        // Standalone broadcast candidate initially classified as .dm (no sender prefix)
        let webhookDM = DoorayNotification(
            recId: 100,
            title: "Dooray! 업무",
            subtitle: nil,
            body: "deploy-job",
            sender: nil,
            cleanBody: "deploy-job",
            priority: .dm,
            deliveredDate: now,
            isTest: false,
            channelId: "ch-wh"
        )
        _ = h.engine.showBatch([webhookDM], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 1)

        // Attaching non-mention payload downgrades .dm -> .bot; humanOnly must prune it & notifyActiveCountChanged(0)
        let (_, downgradeEffects) = h.engine.applyAttachment(
            notificationId: webhookDM.id,
            channelId: webhookDM.channelId,
            attachment: NotificationAttachment(title: "Task #1", text: "내용", titleLink: nil, colorHex: nil)
        )
        #expect(h.engine.snapshot.cards.isEmpty)
        #expect(downgradeEffects.contains {
            if case .notifyActiveCountChanged(0) = $0 { return true }
            return false
        })

        // Banner mode also dismisses downgraded .bot banner under .humanOnly
        h.settings.update { $0.displayMode = .banner }
        let webhookBanner = DoorayNotification(
            recId: 101,
            title: "Dooray! 배포",
            subtitle: nil,
            body: "build-job",
            sender: nil,
            cleanBody: "build-job",
            priority: .dm,
            deliveredDate: now.addingTimeInterval(10),
            isTest: false,
            channelId: "90002"
        )
        _ = h.engine.showBatch([webhookBanner], bypassFilter: false)
        let (_, bannerEffects) = h.engine.applyAttachment(
            notificationId: webhookBanner.id,
            channelId: webhookBanner.channelId,
            attachment: NotificationAttachment(title: "Task #2", text: "일반 정보", titleLink: nil, colorHex: nil)
        )
        #expect(bannerEffects.contains(.dismissBanner(webhookBanner.id)))
    }

    @Test(arguments: FilterMode.allCases, [false, true])
    func lateBotDowngradeFiltersBannerWithoutRemovingPinnedBoardCopy(mode: FilterMode, hidden: Bool) throws {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: mode))
        let webhook = NotificationClassifier.makeNotification(
            recId: 802, title: "업무", subtitle: nil, body: "project-label",
            deliveredDate: h.clock.now(), isTest: false, channelId: "802", attachment: nil,
            rule: MentionRule(keywords: [])
        )
        try #require(webhook.priority == .dm)
        let arrival = h.engine.showBatch([webhook], bypassFilter: false)
        try #require(arrival.contains {
            if case .requestAttachmentEnrichment(let item, "802") = $0 { return item.id == webhook.id }
            return false
        })
        let card = try #require(h.engine.snapshot.cards.first)
        h.engine.togglePin(cardId: card.id)
        h.engine.snoozeCard(cardId: card.id, duration: 60)
        h.engine.switchDisplayMode()
        let wake = h.engine.wakeSnoozedCard(cardId: card.id)
        try #require(wake.contains(.showBanner(webhook)))
        try #require(h.engine.snapshot.cards.first?.isPinned == true)
        if hidden {
            try #require(h.engine.setBannerStackHidden(true).contains(.dismissAllBanners))
        }

        let attachment = NotificationAttachment(title: "배포 안내", text: "일반 정보", titleLink: nil, colorHex: nil)
        let (applied, effects) = h.engine.applyAttachment(
            notificationId: webhook.id, channelId: webhook.channelId, attachment: attachment
        )
        try #require(applied)
        let retained = try #require(h.engine.snapshot.cards.first { $0.id == card.id })
        #expect(retained.isPinned)
        #expect(retained.messages.first?.id == webhook.id)
        #expect(retained.messages.first?.priority == .bot)
        #expect(retained.messages.first?.attachment == attachment)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == webhook.id }?.priority == .bot)

        let allowsBot = mode == .priorityAll
        #expect(effects.contains(.dismissBanner(webhook.id)) == !allowsBot)
        #expect(effects.contains(.notifyActiveCountChanged(allowsBot ? 1 : 0)))
        let presentations = effects + (hidden ? h.engine.setBannerStackHidden(false) : [])
        let shown = presentations.compactMap { effect -> DoorayNotification? in
            if case .showBanner(let item) = effect, item.id == webhook.id { return item }
            return nil
        }
        #expect(shown.map(\.priority) == (allowsBot ? [.bot] : []))

        h.engine.switchDisplayMode()
        #expect(h.engine.snapshot.cards.first { $0.id == card.id }?.isPinned == true)
    }

    @Test("Dedicated paused catch-up buffer preserves >20 arrivals, updates count, respects broadcast filters, and computes digest")
    func dedicatedPausedBufferAndCatchUpDigest() {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(filterMode: .humanOnly, isPaused: true))
        let now = h.clock.now()

        var batch: [DoorayNotification] = []
        for idx in 1...25 {
            batch.append(
                DoorayNotification(
                    recId: Int64(idx),
                    title: "대화방 \(idx % 4)",
                    subtitle: nil,
                    body: "김개발: 메시지 \(idx)",
                    sender: "김개발",
                    cleanBody: "메시지 \(idx)",
                    priority: idx == 1 ? .mention : .group,
                    deliveredDate: now.addingTimeInterval(TimeInterval(idx)),
                    isTest: false,
                    channelId: "ch-\(idx % 4)"
                )
            )
        }
        _ = h.engine.showBatch(batch, bypassFilter: false)
        #expect(h.engine.snapshot.pausedArrivalCount == 25)
        let digest = h.engine.snapshot.pausedCatchUpSummary ?? ""
        #expect(digest.contains("25건"))
        #expect(digest.contains("중요 1건"))

        // Read sync prunes matching channel from buffer and updates count
        _ = h.engine.markChannelRead(channelId: "ch-1", knownTitles: [])
        #expect(h.engine.snapshot.pausedArrivalCount < 25)

        // Open paused arrivals recovers remaining cards (>0 even though >20 arrived)
        h.settings.update { $0.isPaused = false }
        let replayEffects = h.engine.openPausedArrivals()
        #expect(!h.engine.snapshot.cards.isEmpty)
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(replayEffects.contains {
            if case .renderBoard = $0 { return true }
            return false
        })
    }

    enum PausedWebhookAttachmentChange: CaseIterable {
        case title, text, link, color, extraCount, extraSearchableText, none
    }

    @Test("Paused webhook catch-up folds only matching enriched alerts", arguments: PausedWebhookAttachmentChange.allCases)
    func pausedWebhookAttachmentCoalescing(change: PausedWebhookAttachmentChange) throws {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: ["@oncall"], isPaused: true
        ))
        let now = h.clock.now()
        let alerts = (0..<2).map { index -> DoorayNotification in
            let recID = Int64(101 + index)
            let date = now.addingTimeInterval(TimeInterval(index * 10))
            return NotificationClassifier.makeNotification(
                recId: recID, title: "Grafana Alerts", subtitle: nil,
                body: "Grafana: [FIRING:1] High CPU Usage",
                deliveredDate: date, isTest: false,
                channelId: "802", attachment: nil, rule: MentionRule()
            )
        }
        let effects = h.engine.showBatch(alerts, bypassFilter: false)
        let requested = effects.compactMap { effect -> UUID? in
            if case .requestAttachmentEnrichment(let alert, "802") = effect { return alert.id }
            return nil
        }
        try #require(Set(requested) == Set(alerts.map(\.id)))
        try #require(h.engine.snapshot.pausedArrivalCount == 2)
        try #require(h.engine.snapshot.cards.isEmpty)

        let original = NotificationAttachment(
            title: "CPU alert", text: "Utilization above threshold",
            titleLink: "https://example.com/alerts/1", colorHex: "#CC0000",
            extraCount: 1, extraSearchableText: "Region A\nZone 1"
        )
        let revised = NotificationAttachment(
            title: change == .title ? "Capacity alert" : original.title,
            text: change == .text ? "Utilization returned to normal" : original.text,
            titleLink: change == .link ? "https://example.com/alerts/2" : original.titleLink,
            colorHex: change == .color ? "#00AA00" : original.colorHex,
            extraCount: change == .extraCount ? 2 : original.extraCount,
            extraSearchableText: change == .extraSearchableText ? "Region B\nZone 2" : original.extraSearchableText
        )
        for (alert, attachment) in zip(alerts, [original, revised]) {
            try #require(h.engine.applyAttachment(notificationId: alert.id, channelId: "802", attachment: attachment).applied)
        }

        h.settings.update { $0.isPaused = false }
        _ = h.engine.openPausedArrivals()
        let rows = try #require(h.engine.snapshot.cards.first?.messages)
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        if change == .none {
            #expect(rows.map(\.repeatCount) == [2])
            #expect(rows.map(\.attachment) == [original])
            _ = h.engine.showBatch([alerts[1]], bypassFilter: false)
            #expect(h.engine.snapshot.cards.first?.messages.map(\.repeatCount) == [2])
        } else {
            #expect(rows.map(\.repeatCount) == [1, 1])
            #expect(rows.map(\.id) == [alerts[1].id, alerts[0].id])
            #expect(rows.map(\.attachment) == [revised, original])
        }
    }

    @Test("Paused catch-up digest counts mentions added by late attachment enrichment")
    func pausedCatchUpDigestReflectsLateAttachmentMention() throws {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: ["@dev"], isPaused: true
        ))
        let notification = DoorayNotification(
            recId: 26, title: "CI방", subtitle: nil, body: "빌드 완료", cleanBody: "빌드 완료",
            priority: .bot, deliveredDate: h.clock.now(), isTest: false, channelId: "802"
        )
        let arrival = h.engine.showBatch([notification], bypassFilter: false)
        #expect(arrival.filter {
            if case .requestAttachmentEnrichment = $0 { return true }
            return false
        } == [.requestAttachmentEnrichment(notification: notification, channelId: "802")])
        let initial = try #require(h.engine.snapshot.pausedCatchUpSummary)
        try #require(h.engine.snapshot.pausedArrivalCount == 1)
        try #require(!initial.contains("중요"))

        _ = h.engine.applyAttachment(
            notificationId: notification.id, channelId: notification.channelId,
            attachment: NotificationAttachment(title: nil, text: "일반 정보", titleLink: nil, colorHex: nil)
        )
        #expect(h.engine.snapshot.pausedCatchUpSummary == initial)

        _ = h.engine.applyAttachment(
            notificationId: notification.id, channelId: notification.channelId,
            attachment: NotificationAttachment(title: nil, text: "@dev 확인", titleLink: nil, colorHex: nil)
        )
        let updated = try #require(h.engine.snapshot.pausedCatchUpSummary)
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        #expect(h.engine.snapshot.cards.isEmpty)

        h.settings.update { $0.isPaused = false }
        _ = h.engine.openPausedArrivals()
        let replayed = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(replayed.id == notification.id)
        #expect(replayed.priority == .mention)
        #expect(replayed.attachment?.text == "@dev 확인")
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(h.engine.snapshot.pausedCatchUpSummary == nil)

        #expect(updated == "일시정지 중 알림 1건 · 중요 1건 · 주요: CI방")
    }

    @Test
    func localizedNewsMemberIDNavigatesFromEveryOpenPath() throws {
        let expected = try #require(URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/8888?memberId=999999"))
        for title in ["Dooray! 뉴스", "두레이! 뉴스", "[TENANT] 두레이! 뉴스"] {
            let actions = try roomNavigationActions(cachedTitles: [title: "999999"])
            #expect(actions.allSatisfy { $0 == .openDeepLink(expected) }, Comment(rawValue: title))
        }
    }

    @Test
    func roomNavigationMemberIDControls() throws {
        let english = try #require(URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/8888?memberId=999999"))
        let configured = try #require(URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/8888?memberId=111111"))
        let englishActions = try roomNavigationActions(cachedTitles: ["Dooray! News": "999999"])
        let configuredActions = try roomNavigationActions(cachedTitles: ["Dooray! 뉴스": "999999"], configuredMemberID: "111111")
        let unknownActions = try roomNavigationActions(cachedTitles: ["Other title": "999999"])
        // The confirmed account names the member even when no title does, and outranks a title.
        for titles in [[:], ["Dooray! News": "222222"]] {
            let actions = try roomNavigationActions(cachedTitles: titles, accountMemberID: "999999")
            #expect(actions.allSatisfy { $0 == .openDeepLink(english) })
        }
        let configuredOverAccount = try roomNavigationActions(cachedTitles: [:], configuredMemberID: "111111", accountMemberID: "999999")
        #expect(configuredOverAccount.allSatisfy { $0 == .openDeepLink(configured) })
        #expect(englishActions.allSatisfy { $0 == .openDeepLink(english) })
        #expect(configuredActions.allSatisfy { $0 == .openDeepLink(configured) })
        #expect(unknownActions.allSatisfy { $0 == .activateMessenger })
    }

    private func roomNavigationActions(
        cachedTitles: [String: String],
        configuredMemberID: String? = nil,
        accountMemberID: String? = nil
    ) throws -> [ActivationAction] {
        let h = makeTestEngine(
            initialSettings: SettingsSnapshot(
                cachedTitleToChannelId: cachedTitles,
                doorayMemberId: configuredMemberID
            ),
            deepLinkResolver: FakeDeepLinkResolver(apiHost: "example.dooray.com", requiresMemberId: true),
            accountMemberId: { $0 == "example.dooray.com" ? accountMemberID : nil }
        )
        let notification = DoorayNotification(
            recId: 501, title: "Sample Room", subtitle: nil, body: "Sample message",
            priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "8888"
        )

        func action(from effects: [BoardEffect]) throws -> ActivationAction {
            let activation = effects.compactMap { effect -> ActivationAction? in
                switch effect {
                case .executeActivation(let action), .executeBannerActivation(let action, _): action
                default: nil
                }
            }
            #expect(activation.count == 1)
            return try #require(activation.first)
        }

        let recentEffects = h.engine.activateNotification(
            notificationId: notification.id, fallbackCandidates: [notification]
        )
        _ = h.engine.showBatch([notification], bypassFilter: false)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        let cardEffects = h.engine.activateCard(cardId: cardID)
        _ = h.engine.setDisplayMode(.banner)
        let banner = DoorayNotification(
            recId: 502, title: notification.title, subtitle: nil, body: "New message",
            priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "8888"
        )
        _ = h.engine.showBatch([banner], bypassFilter: false)
        let bannerEffects = h.engine.activateCard(cardId: banner.id)
        let hotKeyEffects = h.engine.openTopPriorityCard(topmostBannerId: banner.id).effects
        return try [cardEffects, recentEffects, bannerEffects, hotKeyEffects].map(action(from:))
    }

    @Test("Grace-aware nextAutoExpireDate, VIP sync, dismissedHistory backfill, and Dooray! News memberId fallback")
    func graceAwareAutoExpireAndVIPConsistency() {
        let dl = FakeDeepLinkResolver(apiHost: "example.dooray.com")
        let h = makeTestEngine(
            initialSettings: SettingsSnapshot(
                cachedTitleToChannelId: ["Dooray! News": "999999"],
                autoExpireOption: .minutes30,
                vipChannelTitles: ["VIP룸"]
            ),
            deepLinkResolver: dl
        )
        let now = h.clock.now()
        // Old message delivered 40 minutes ago, ingested via replay/wake with grace granted at `now`
        let oldMsg = DoorayNotification(
            recId: 500,
            title: "일반방",
            subtitle: nil,
            body: "김개발: 40분 전 메시지",
            sender: "김개발",
            cleanBody: "40분 전 메시지",
            priority: .group,
            deliveredDate: now.addingTimeInterval(-40 * 60),
            isTest: false,
            channelId: nil
        )
        _ = h.engine.showBatch([oldMsg], bypassFilter: false)
        if let cardId = h.engine.snapshot.cards.first?.id {
            _ = h.engine.dismissCard(cardId: cardId)
            _ = h.engine.restoreLastDismissed()
        }
        // Grace was granted at `now`, so nextAutoExpireDate MUST be >= now + 30*60 (not in the past!)
        let nextDate = h.engine.nextAutoExpireDate(settings: h.settings.load(), now: now)
        #expect(nextDate != nil)
        if let nextDate {
            #expect(nextDate > now.addingTimeInterval(25 * 60))
        }

        // Dismiss -> backfill updates dismissedHistory channelId
        if let cardId = h.engine.snapshot.cards.first?.id {
            _ = h.engine.dismissCard(cardId: cardId)
        }
        _ = h.engine.backfillChannelId(title: "일반방", channelId: "7777")
        #expect(h.engine.snapshot.dismissedHistory.first?.channelId == "7777")

        // Restoring card whose title became VIP gets isVIP = true; activating uses Dooray! News cached memberId
        let vipNotif = DoorayNotification(
            recId: 501,
            title: "VIP룸",
            subtitle: nil,
            body: "안내",
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "8888"
        )
        _ = h.engine.showBatch([vipNotif], bypassFilter: false)
        if let vipId = h.engine.snapshot.cards.first?.id {
            _ = h.engine.snoozeCard(cardId: vipId, duration: 600)
            let wakeEffects = h.engine.wakeSnoozedCard(cardId: vipId)
            #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "8888" })?.isVIP == true)
            _ = wakeEffects
            let actEffects = h.engine.activateCard(cardId: h.engine.snapshot.cards.first!.id, optionPressed: false)
            #expect(actEffects.contains {
                if case .executeActivation(.openDeepLink(let url)) = $0 {
                    return url.absoluteString.contains("memberId=999999")
                }
                return false
            })
        }
    }

    @Test("MentionHighlighter boundary, MessageParser DM labels, mutedKeywords, Custom Quiet Hours & AccessibilityMotionInput")
    func parsingMutedKeywordsAndCustomQuietHours() {
        // 1. MentionHighlighter ASCII boundary vs Korean suffix
        let rule = MentionRule(keywords: ["@dev", "@홍길동"], includeChannelMention: false)
        #expect(!MentionHighlighter.containsMatch(in: "contact user@dev.com", rule: rule))
        #expect(!MentionHighlighter.containsMatch(in: "ping @developer", rule: rule))
        #expect(MentionHighlighter.containsMatch(in: "안녕하세요 @dev 확인", rule: rule))
        #expect(MentionHighlighter.containsMatch(in: "@홍길동님 부탁드립니다", rule: rule))

        // 2. MessageParser preserves 1:1 DMs starting with task/status/fyi labels
        let dm1 = MessageParser.parse(body: "작업: 데이터베이스 마이그레이션")
        #expect(dm1.sender == nil)
        let dm2 = MessageParser.parse(body: "fyi: check latest build")
        #expect(dm2.sender == nil)
        let grp = MessageParser.parse(body: "김개발: 확인했습니다")
        #expect(grp.sender == "김개발")

        // 3. mutedKeywords suppresses noisy non-VIP/non-mention alerts, keeps VIP & @멘션
        let h = makeTestEngine(
            initialSettings: SettingsSnapshot(
                mentionKeywords: ["@김개발"],
                vipChannelTitles: ["중요VIP방"],
                mutedKeywords: ["dependabot", "[staging]"]
            )
        )
        let now = h.clock.now()
        let noisy = DoorayNotification(
            recId: 700,
            title: "CI방",
            subtitle: nil,
            body: "Dependabot bump swift",
            cleanBody: "Dependabot bump swift",
            priority: .bot,
            deliveredDate: now,
            isTest: false,
            channelId: "ci-1"
        )
        let noisyMention = DoorayNotification(
            recId: 701,
            title: "CI방",
            subtitle: nil,
            body: "@김개발 [staging] 확인 필요",
            cleanBody: "@김개발 [staging] 확인 필요",
            priority: .mention,
            deliveredDate: now.addingTimeInterval(1),
            isTest: false,
            channelId: "ci-1"
        )
        let vipMutedKw = DoorayNotification(
            recId: 702,
            title: "중요VIP방",
            subtitle: nil,
            body: "김개발: [staging] 긴급",
            sender: "김개발",
            cleanBody: "[staging] 긴급",
            priority: .group,
            deliveredDate: now.addingTimeInterval(2),
            isTest: false,
            channelId: "vip-1"
        )
        _ = h.engine.showBatch([noisy, noisyMention, vipMutedKw], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)
        #expect(h.engine.snapshot.cards.contains(where: { $0.channelId == "vip-1" }))

        // 4. Custom Quiet Hours (overnight wrap & weekdays only)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 9 * 3600)!
        var quietSettings = SettingsSnapshot(
            quietHoursOption: .custom,
            customQuietStartMinute: 22 * 60 + 30,
            customQuietEndMinute: 8 * 60 + 30,
            customQuietWeekdaysOnly: true
        )
        // Monday 23:00 KST -> quiet; Monday 10:00 KST -> active; Sunday 10:00 KST -> active or quiet per weekdaysOnly (outside weekday working = quiet)
        let mon23 = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 23, minute: 0))!
        let mon10 = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 10, minute: 0))!
        #expect(quietSettings.isQuietHoursActive(at: mon23, calendar: cal))
        #expect(!quietSettings.isQuietHoursActive(at: mon10, calendar: cal))

        quietSettings.customQuietStartMinute = 12 * 60
        quietSettings.customQuietEndMinute = 13 * 60
        quietSettings.customQuietWeekdaysOnly = false
        let sun1230 = cal.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 12, minute: 30))!
        #expect(quietSettings.isQuietHoursActive(at: sun1230, calendar: cal))

        // 5. AccessibilityMotionInput differentiateWithoutColor
        let motion = AccessibilityMotionInput(differentiateWithoutColor: true)
        #expect(motion.differentiateWithoutColor)
        #expect(!AccessibilityMotionInput().differentiateWithoutColor)
    }
}
