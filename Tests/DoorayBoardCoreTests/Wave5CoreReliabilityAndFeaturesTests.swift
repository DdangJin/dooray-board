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

    @Test("A downloaded picture is added to its message without changing priority, order or alerts",
          arguments: DisplayMode.allCases)
    func downloadedPictureOnlyAddsPreview(mode: DisplayMode) throws {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(
            displayMode: mode, filterMode: .humanOnly, mentionKeywords: ["@호출"]
        ))
        let now = h.clock.now()
        let photo = DoorayNotification(
            title: "업무", subtitle: nil, body: "김개발: [사진] a.png", sender: "김개발", cleanBody: "[사진] a.png",
            priority: .group, deliveredDate: now, isTest: false, channelId: "801", channelSeq: 1
        )
        let later = DoorayNotification(
            title: "업무", subtitle: nil, body: "김개발: 확인 부탁해요.", sender: "김개발", cleanBody: "확인 부탁해요.",
            priority: .group, deliveredDate: now.addingTimeInterval(1), isTest: false, channelId: "801", channelSeq: 2
        )
        let arrival = h.engine.showBatch([photo, later], bypassFilter: false)
        // Only the picture has something left to download.
        #expect(arrival.compactMap { effect -> UUID? in
            if case .requestAttachmentEnrichment(let item, "801") = effect { return item.id }
            return nil
        } == [photo.id])

        let preview = NotificationAttachment(title: "@호출", text: nil, titleLink: nil, colorHex: nil, previewData: Data([1, 2, 3]))
        #expect(!h.engine.applyAttachment(notificationId: photo.id, channelId: "802", attachment: preview).applied)
        let result = h.engine.applyAttachment(notificationId: photo.id, channelId: "801", attachment: preview)
        try #require(result.applied)
        let shown: [DoorayNotification]
        if mode == .banner {
            shown = result.effects.compactMap { effect -> DoorayNotification? in
                if case .updateBanner(let item) = effect { return item }
                return nil
            }
        } else {
            shown = try #require(h.engine.snapshot.cards.first).messages.filter { $0.id == photo.id }
        }
        #expect(shown.map(\.id) == [photo.id])
        #expect(shown.first?.attachment == preview && shown.first?.priority == .group)
        if mode == .dedicatedBoard {
            #expect(h.engine.snapshot.cards.first?.messages.map(\.id) == [later.id, photo.id])
            #expect(result.effects == [.renderBoard(h.engine.snapshot)])
        } else {
            #expect(result.effects.count == 1)
        }
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == photo.id }?.attachment == preview)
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

    @Test("Bot repeats fold only when their text and attachment match and no picture is pending")
    func safeBotCoalescing() {
        let h = makeTestEngine()
        let now = h.clock.now()

        // 1. Two pictures still to be downloaded stay apart, and each is requested.
        let u1 = DoorayNotification(
            title: "Grafana",
            subtitle: nil,
            body: "[사진]",
            cleanBody: "[사진]",
            priority: .bot,
            deliveredDate: now,
            isTest: false,
            channelId: "90001",
            channelSeq: 1
        )
        let u2 = DoorayNotification(
            title: "Grafana",
            subtitle: nil,
            body: "[사진]",
            cleanBody: "[사진]",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(5),
            isTest: false,
            channelId: "90001",
            channelSeq: 2
        )
        let pictureEffects = h.engine.showBatch([u1, u2], bypassFilter: false)
        #expect(h.engine.snapshot.cards.first?.messages.count == 2)
        #expect(pictureEffects.compactMap { effect -> UUID? in
            if case .requestAttachmentEnrichment(let item, "90001") = effect { return item.id }
            return nil
        } == [u1.id, u2.id])

        // 2. Bot alerts with the same title but different attachment.text do NOT coalesce
        let e1 = DoorayNotification(
            title: "Sentry",
            subtitle: nil,
            body: "Sentry Alert",
            cleanBody: "Sentry Alert",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(20),
            isTest: false,
            channelId: "90002",
            attachment: NotificationAttachment(title: "CPU Alert", text: "db-01 98%", titleLink: nil, colorHex: nil),
            channelSeq: 1
        )
        let e2 = DoorayNotification(
            title: "Sentry",
            subtitle: nil,
            body: "Sentry Alert",
            cleanBody: "Sentry Alert",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(25),
            isTest: false,
            channelId: "90002",
            attachment: NotificationAttachment(title: "CPU Alert", text: "app-03 95%", titleLink: nil, colorHex: nil),
            channelSeq: 2
        )
        _ = h.engine.showBatch([e1, e2], bypassFilter: false)
        let sentryCard = h.engine.snapshot.cards.first { $0.channelId == "90002" }
        #expect(sentryCard?.messages.count == 2)

        // 3. Truly identical bot alerts coalesce (repeatCount == 2)
        let dup1 = DoorayNotification(
            title: "GitHub Actions",
            subtitle: nil,
            body: "GitHub Bot: main #100 passed",
            sender: "GitHub Bot",
            cleanBody: "main #100 passed",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(40),
            isTest: false,
            channelId: "90003",
            attachment: NotificationAttachment(title: "CI #100", text: "ok", titleLink: nil, colorHex: nil),
            channelSeq: 1
        )
        let dup2 = DoorayNotification(
            title: "GitHub Actions",
            subtitle: nil,
            body: "GitHub Bot: main #100 passed",
            sender: "GitHub Bot",
            cleanBody: "main #100 passed",
            priority: .bot,
            deliveredDate: now.addingTimeInterval(50),
            isTest: false,
            channelId: "90003",
            attachment: NotificationAttachment(title: "CI #100", text: "ok", titleLink: nil, colorHex: nil),
            channelSeq: 2
        )
        _ = h.engine.showBatch([dup1], bypassFilter: false)
        _ = h.engine.showBatch([dup2], bypassFilter: false)
        let ciCard = h.engine.snapshot.cards.first { $0.channelId == "90003" }
        #expect(ciCard?.messages.count == 1)
        #expect(ciCard?.messages.first?.repeatCount == 2)
    }

    @Test("Dedicated paused catch-up buffer preserves >20 arrivals, updates count, respects broadcast filters, and computes digest")
    func dedicatedPausedBufferAndCatchUpDigest() {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(filterMode: .humanOnly, isPaused: true))
        let now = h.clock.now()

        var batch: [DoorayNotification] = []
        for idx in 1...25 {
            var item = DoorayNotification(
                title: "대화방 \(idx % 4)",
                subtitle: nil,
                body: "김개발: 메시지 \(idx)",
                sender: "김개발",
                cleanBody: "메시지 \(idx)",
                priority: idx == 1 ? .mention : .group,
                deliveredDate: now.addingTimeInterval(TimeInterval(idx)),
                isTest: false,
                channelId: String(810 + idx % 4),
                channelSeq: Int64(idx)
            )
            item.tenantHost = "example.dooray.com"
            item.roomReadAccountGeneration = 1
            batch.append(item)
        }
        _ = h.engine.showBatch(batch, bypassFilter: false)
        #expect(h.engine.snapshot.pausedArrivalCount == 25)
        let digest = h.engine.snapshot.pausedCatchUpSummary ?? ""
        #expect(digest.contains("25건"))
        #expect(digest.contains("중요 1건"))

        // Reading a room up to a sequence prunes exactly those arrivals (1, 5, 9 and 13) and updates the count
        _ = h.engine.markRoomsRead(
            [RoomReadReceipt(channelId: "811", through: 13)], tenantHost: "example.dooray.com", accountGeneration: 1
        )
        #expect(h.engine.snapshot.pausedArrivalCount == 21)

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

    @Test("Paused webhook catch-up folds only alerts with matching attachments", arguments: PausedWebhookAttachmentChange.allCases)
    func pausedWebhookAttachmentCoalescing(change: PausedWebhookAttachmentChange) throws {
        let h = makeTestEngine(initialSettings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: ["@oncall"], isPaused: true
        ))
        let now = h.clock.now()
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
        let alerts = [original, revised].enumerated().map { index, attachment in
            NotificationClassifier.makeNotification(
                title: "Grafana Alerts", subtitle: nil,
                body: "Grafana: [FIRING:1] High CPU Usage",
                deliveredDate: now.addingTimeInterval(TimeInterval(index * 10)), isTest: false,
                channelId: "802", attachment: attachment, rule: MentionRule(), channelSeq: Int64(index + 1)
            )
        }
        try #require(alerts.allSatisfy { $0.priority == .bot })
        _ = h.engine.showBatch(alerts, bypassFilter: false)
        try #require(h.engine.snapshot.pausedArrivalCount == 2)
        try #require(h.engine.snapshot.cards.isEmpty)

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

    @Test("A room opens with the configured member ID, or else the signed-in account's")
    func roomNavigationMemberIDControls() throws {
        let account = try #require(URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/8888?memberId=999999"))
        let configured = try #require(URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/8888?memberId=111111"))
        #expect(try roomNavigationActions(accountMemberID: "999999").allSatisfy { $0 == .openDeepLink(account) })
        #expect(try roomNavigationActions(configuredMemberID: "111111").allSatisfy { $0 == .openDeepLink(configured) })
        #expect(try roomNavigationActions(configuredMemberID: "111111", accountMemberID: "999999")
            .allSatisfy { $0 == .openDeepLink(configured) })
        // Without either, the link cannot name the member and only Messenger comes forward.
        #expect(try roomNavigationActions().allSatisfy { $0 == .activateMessenger })
    }

    private func roomNavigationActions(
        configuredMemberID: String? = nil,
        accountMemberID: String? = nil
    ) throws -> [ActivationAction] {
        let h = makeTestEngine(
            initialSettings: SettingsSnapshot(doorayMemberId: configuredMemberID),
            deepLinkResolver: FakeDeepLinkResolver(apiHost: "example.dooray.com", requiresMemberId: true),
            accountMemberId: { $0 == "example.dooray.com" ? accountMemberID : nil }
        )
        let notification = DoorayNotification(
            title: "Sample Room", subtitle: nil, body: "Sample message",
            priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "8888", channelSeq: 1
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
            title: notification.title, subtitle: nil, body: "New message",
            priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "8888", channelSeq: 2
        )
        _ = h.engine.showBatch([banner], bypassFilter: false)
        let bannerEffects = h.engine.activateCard(cardId: banner.id)
        let hotKeyEffects = h.engine.openTopPriorityCard(topmostBannerId: banner.id).effects
        return try [cardEffects, recentEffects, bannerEffects, hotKeyEffects].map(action(from:))
    }

    @Test("Grace-aware nextAutoExpireDate and VIP sync when a snoozed card wakes")
    func graceAwareAutoExpireAndVIPConsistency() {
        let h = makeTestEngine(
            initialSettings: SettingsSnapshot(
                autoExpireOption: .minutes30,
                vipChannelTitles: ["VIP룸"]
            )
        )
        let now = h.clock.now()
        // Old message delivered 40 minutes ago, ingested via replay/wake with grace granted at `now`
        let oldMsg = DoorayNotification(
            title: "일반방",
            subtitle: nil,
            body: "김개발: 40분 전 메시지",
            sender: "김개발",
            cleanBody: "40분 전 메시지",
            priority: .group,
            deliveredDate: now.addingTimeInterval(-40 * 60),
            isTest: false,
            channelId: "7777",
            channelSeq: 1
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

        // A woken card whose title is VIP gets isVIP = true
        let vipNotif = DoorayNotification(
            title: "VIP룸",
            subtitle: nil,
            body: "안내",
            priority: .group,
            deliveredDate: now,
            isTest: false,
            channelId: "8888",
            channelSeq: 1
        )
        _ = h.engine.showBatch([vipNotif], bypassFilter: false)
        if let vipId = h.engine.snapshot.cards.first(where: { $0.channelId == "8888" })?.id {
            _ = h.engine.snoozeCard(cardId: vipId, duration: 600)
            _ = h.engine.wakeSnoozedCard(cardId: vipId)
        }
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "8888" })?.isVIP == true)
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
            title: "CI방",
            subtitle: nil,
            body: "Dependabot bump swift",
            cleanBody: "Dependabot bump swift",
            priority: .bot,
            deliveredDate: now,
            isTest: false,
            channelId: "901",
            channelSeq: 1
        )
        let noisyMention = DoorayNotification(
            title: "CI방",
            subtitle: nil,
            body: "@김개발 [staging] 확인 필요",
            cleanBody: "@김개발 [staging] 확인 필요",
            priority: .mention,
            deliveredDate: now.addingTimeInterval(1),
            isTest: false,
            channelId: "901",
            channelSeq: 2
        )
        let vipMutedKw = DoorayNotification(
            title: "중요VIP방",
            subtitle: nil,
            body: "김개발: [staging] 긴급",
            sender: "김개발",
            cleanBody: "[staging] 긴급",
            priority: .group,
            deliveredDate: now.addingTimeInterval(2),
            isTest: false,
            channelId: "902",
            channelSeq: 1
        )
        _ = h.engine.showBatch([noisy, noisyMention, vipMutedKw], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)
        #expect(h.engine.snapshot.cards.contains(where: { $0.channelId == "902" }))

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
