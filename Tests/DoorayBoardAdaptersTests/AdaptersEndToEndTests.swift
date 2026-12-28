import Darwin
import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Adapters + BoardEngine End-to-End Integration")
struct AdaptersEndToEndTests {
    enum BroadcastSummaryCase: CaseIterable {
        case visible, boardHidden, hiddenSource, snoozed, filtered, sameRoom
    }

    @Test("Broadcast learning replaces summary inputs without clearing a summary for the same messages",
          arguments: BroadcastSummaryCase.allCases)
    func broadcastLearningSummary(scenario: BroadcastSummaryCase) throws {
        let hiddenRoom = "Room B"
        let store = InMemorySettingsStore(initial: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: scenario == .filtered ? .humanOnly : .priorityAll,
            hiddenChannelTitles: scenario == .hiddenSource ? [hiddenRoom] : [],
            enableOnDeviceSummary: true
        ))
        let clock = FakeClock()
        let engine = BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store,
                                 scheduler: FakeScheduler(clock: clock))
        let detail = String(repeating: "Review the synthetic release checklist. ", count: 4)
        let attachment = NotificationAttachment(title: "Build details", text: detail, titleLink: nil, colorHex: nil)
        func reply(sameRoom: Bool, sequence: Int64) -> DoorayNotification {
            let room = sameRoom ? "Room A" : hiddenRoom
            let thread = ThreadIdentity(channelId: sameRoom ? "9101" : "9201",
                                        parentChannelId: sameRoom ? "9100" : "9200", parentRoom: room, topic: "Build")
            var item = NotificationClassifier.makeNotification(
                recId: 0, title: "\(room) | \(thread.topic)", subtitle: nil, body: "Build checkpoint",
                deliveredDate: clock.now(), isTest: false, channelId: thread.channelId, rule: store.load().mentionRule,
                inferSenderFromBody: false, thread: thread, channelSeq: sequence
            )
            item.tenantHost = "tenant.example"
            item.attachment = attachment
            return item
        }

        let first = reply(sameRoom: true, sequence: 3)
        var initialEffects = engine.show(first)
        let cardID = try #require(engine.snapshot.cards.first?.id)
        var survivor: DoorayNotification?
        if scenario == .filtered {
            let thread = try #require(first.thread)
            var message = NotificationClassifier.makeNotification(
                recId: 0, title: first.title, subtitle: nil, body: detail, deliveredDate: clock.now(),
                isTest: false, channelId: thread.channelId, rule: store.load().mentionRule,
                inferSenderFromBody: false, thread: thread, channelSeq: 4
            )
            message.tenantHost = first.tenantHost
            message.sender = "Reviewer"
            survivor = message
            initialEffects = engine.show(message)
        }
        func requests(_ effects: [BoardEffect]) -> [(card: ChannelCard, fingerprint: String)] {
            effects.compactMap {
                guard case let .requestCardSummary(card, fingerprint) = $0, card.id == cardID else { return nil }
                return (card, fingerprint)
            }
        }
        let original = try #require(requests(initialEffects).first)
        #expect(original.card.highestPriority == .group)
        try #require(original.card.messages.contains { $0.id == first.id })
        engine.applyCardSummary(cardId: cardID, fingerprint: original.fingerprint, summary: "Review build checkpoint",
                                actionTag: "확인 요청", isTransientFailure: false)
        #expect(engine.snapshot.cards.first?.summaryText == "Review build checkpoint")
        #expect(engine.snapshot.cards.first?.summaryActionTag == "확인 요청")
        var staleFingerprint = original.fingerprint
        if scenario == .visible {
            let revision = engine.applyAttachment(
                notificationId: first.id, channelId: first.channelId,
                attachment: NotificationAttachment(title: attachment.title, text: detail + "Check status.",
                                                   titleLink: nil, colorHex: nil)
            )
            staleFingerprint = try #require(requests(revision.effects).first?.fingerprint)
            #expect(staleFingerprint != original.fingerprint)
            engine.markCardSummarizing(cardId: cardID, fingerprint: staleFingerprint)
        }
        if scenario == .boardHidden { engine.setBoardHidden(true) }
        if scenario == .snoozed { engine.snoozeCard(cardId: cardID, duration: 3600) }

        clock.advance(by: 2)
        let second = reply(sameRoom: scenario == .sameRoom, sequence: 5)
        var effects = engine.show(second)
        if scenario == .visible {
            #expect(effects.filter { $0 == .cancelCardSummary(cardId: cardID) }.count == 1)
        }
        if scenario == .hiddenSource {
            #expect(!engine.snapshot.cards.contains { $0.messages.contains { $0.id == second.id } })
        }
        if scenario == .snoozed {
            let held = try #require(engine.snapshot.snoozedCards.first?.card)
            #expect(held.summaryText == "Review build checkpoint")
            #expect(held.summaryActionTag == "확인 요청")
            #expect(requests(effects).isEmpty)
            effects = engine.wakeSnoozedCard(cardId: cardID)
        }
        if scenario == .boardHidden {
            #expect(engine.snapshot.isBoardHidden)
            #expect(requests(effects).isEmpty)
            effects = engine.setBoardHidden(false)
        }
        let replacements = requests(effects)
        #expect(replacements.count == 1)
        let replacement = try #require(replacements.first)
        let after = try #require(engine.snapshot.cards.first { $0.id == cardID })
        #expect(replacement.fingerprint != staleFingerprint)
        if let survivor {
            #expect(after.messages.map(\.id) == [survivor.id])
            #expect(after.summaryText == nil)
            #expect(after.summaryActionTag == nil)
            let prompt = AppleIntelligenceSummarizer.buildPrompt(for: replacement.card)
            #expect(!prompt.contains("Build checkpoint"))
            #expect(prompt.contains("- Reviewer:"))
            return
        }

        let sameRoom = scenario == .sameRoom
        #expect(after.highestPriority == (sameRoom ? .group : .bot))
        #expect(Set(after.messages.map(\.id)) == (sameRoom ? [first.id, second.id] : [first.id]))
        #expect(after.summaryText == "Review build checkpoint")
        #expect(after.summaryActionTag == "확인 요청")
        for compact in [false, true] {
            let originalPrompt = AppleIntelligenceSummarizer.buildPrompt(for: original.card, compact: compact)
            let prompt = AppleIntelligenceSummarizer.buildPrompt(for: replacement.card, compact: compact)
            #expect(originalPrompt.contains("- 참여자: Build checkpoint"))
            #expect(prompt.contains(sameRoom ? "- 참여자: Build checkpoint" : "- 봇: Build checkpoint"))
            #expect(prompt.contains(sameRoom ? "위 대화를" : "위 봇/모니터링 알림의"))
            if !sameRoom || !compact { #expect(prompt.contains("[첨부: Build details / Review")) }
        }
        engine.applyCardSummary(cardId: cardID, fingerprint: staleFingerprint, summary: "Stale result",
                                actionTag: "승인 요청", isTransientFailure: false)
        let retained = try #require(engine.snapshot.cards.first { $0.id == cardID })
        #expect(retained.summaryText == "Review build checkpoint")
        #expect(retained.summaryActionTag == "확인 요청")
        engine.applyCardSummary(cardId: cardID, fingerprint: replacement.fingerprint, summary: "Build is ready",
                                actionTag: "완료", isTransientFailure: false)
        let updated = try #require(engine.snapshot.cards.first { $0.id == cardID })
        #expect(updated.summaryText == "Build is ready")
        #expect(updated.summaryActionTag == "완료")
    }

    @MainActor
    @Test(arguments: [false, true], [false, true])
    func queuedOSArrivalUsesMentionRuleAtAdmission(removeKeyword: Bool, customFactory: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("db").path
        let keyword = "release"
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let store = InMemorySettingsStore(initial: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .dmAndMentionOnly, mentionKeywords: removeKeyword ? [keyword] : []
        ))
        let engine = BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store, scheduler: scheduler)
        let explicitPriorityFactory: UserNotedWatcher.NotificationFactory = { recId, title, subtitle, body, date in
            DoorayNotification(recId: recId, title: title, subtitle: subtitle, body: body, sender: "Reviewer",
                               priority: .dm, deliveredDate: date, isTest: false)
        }
        let watcher = UserNotedWatcher(
            dbDirPath: dir.path, clock: clock, scheduler: scheduler, settingsStore: store,
            notificationFactory: customFactory ? explicitPriorityFactory : nil
        )
        let emitted = LockedArray<DoorayNotification>()
        watcher.onEvent = { event in
            guard case .notifications(let items) = event else { return }
            emitted.append(contentsOf: items)
            engine.showBatch(items)
        }
        withTempSQLiteDB(at: db) { conn in
            execSQLite(conn, "CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier TEXT);")
            execSQLite(conn, "CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);")
            execSQLite(conn, "INSERT INTO app VALUES (1, 'com.dooray.messenger');")
        }
        watcher.pollOnceForTesting()
        withTempSQLiteDB(at: db) { conn in
            insertTestRecord(conn, recId: 1, appId: 1, deliveredDate: clock.now(),
                             data: makeNotifPlist(title: "Project Room", subtitle: "", body: "Reviewer: release checklist"))
        }
        watcher.pollOnceForTesting()
        let queued = try #require(watcher.latestNotification)
        #expect(queued.priority == (customFactory ? .dm : (removeKeyword ? .mention : .group)))
        #expect(emitted.elements.isEmpty)

        store.update { $0.mentionKeywords = removeKeyword ? [] : [keyword] }
        engine.reclassifyAll()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        #expect(emitted.elements.map(\.id) == [queued.id])
        let visible = engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.id) == (removeKeyword && !customFactory ? [] : [queued.id]))
        #expect(visible.map(\.priority) == (customFactory ? [.dm] : (removeKeyword ? [] : [.mention])))
    }

    @Test(arguments: [false, true])
    func databaseCanReuseVisibleNotificationRowID(replaceFile: Bool) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let engine = BoardEngine(
                clock: clock,
                calendar: FakeCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler
            )
            let db = dir.appendingPathComponent("db").path
            let replacement = dir.appendingPathComponent("db.next").path
            let watcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil)
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let items) = event {
                    emitted.append(contentsOf: items)
                    _ = engine.showBatch(items)
                }
            }

            func createDatabase(_ path: String) {
                withTempSQLiteDB(at: path) { conn in
                    execSQLite(conn, "CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier TEXT);")
                    execSQLite(conn, "CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);")
                    execSQLite(conn, "INSERT INTO app VALUES (1, 'com.dooray.messenger');")
                }
            }

            func insertRow3(_ path: String, room: String, body: String) {
                withTempSQLiteDB(at: path) { conn in
                    insertTestRecord(conn, recId: 3, appId: 1, deliveredDate: clock.now(), data: makeNotifPlist(title: room, subtitle: "", body: body))
                }
            }

            createDatabase(db)
            watcher.pollOnceForTesting(force: true)
            insertRow3(db, room: "기존 대화방", body: "김개발: 기존 메시지")
            watcher.pollOnceForTesting(force: true)
            try #require(engine.snapshot.cards.map(\.title) == ["기존 대화방"])
            clock.advance(by: 30)

            if replaceFile {
                createDatabase(replacement)
                insertRow3(replacement, room: "새 대화방", body: "박개발: 다른 메시지")
                for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: db + suffix) {
                    try FileManager.default.removeItem(atPath: db + suffix)
                }
                try #require(rename(replacement, db) == 0)
            } else {
                withTempSQLiteDB(at: db) { conn in
                    execSQLite(conn, "DELETE FROM record WHERE rec_id = 3;")
                }
                watcher.pollOnceForTesting(force: true)
                try #require(watcher.currentStatus == .watching(appId: 1, lastRecId: 0))
                insertRow3(db, room: "새 대화방", body: "박개발: 다른 메시지")
            }
            watcher.pollOnceForTesting(force: true)
            watcher.pollOnceForTesting(force: true)

            let notifications = emitted.elements
            #expect(notifications.map(\.recId) == [3, 3])
            #expect(notifications.map(\.title) == ["기존 대화방", "새 대화방"])
            #expect(Set(notifications.map(\.id)).count == 2)
            #expect(engine.snapshot.cards.map(\.title).sorted() == ["기존 대화방", "새 대화방"].sorted())
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func filteredWebhookPromotesWhenMappingArrives(mode: DisplayMode, mappedFirst: Bool) throws {
        let title = "Dooray! News"
        let channel = "55501"
        let clock = FakeClock()
        let store = InMemorySettingsStore(initial: SettingsSnapshot(
            displayMode: mode, filterMode: .dmAndMentionOnly, mentionKeywords: ["@담당"]
        ))
        let engine = BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store,
                                 scheduler: FakeScheduler(clock: clock))
        let webhook = NotificationClassifier.makeNotification(
            recId: 10, title: title, subtitle: nil, body: "Comment", deliveredDate: clock.now(),
            isTest: false, channelId: mappedFirst ? channel : nil, rule: store.load().mentionRule
        )

        let arrival = engine.show(webhook)
        #expect(engine.visibleCount == 0)
        let effects = mappedFirst ? arrival : engine.backfillChannelId(title: title, channelId: channel).effects
        let requested = effects.compactMap { effect -> UUID? in
            guard case .requestAttachmentEnrichment(let message, let target) = effect, target == channel else {
                return nil
            }
            return message.id
        }
        #expect(requested == [webhook.id])
        guard requested == [webhook.id] else { return }

        let attachment = NotificationAttachment(title: "업무 알림", text: "@담당 확인", titleLink: nil, colorHex: nil)
        let result = engine.applyAttachment(notificationId: webhook.id, channelId: channel, attachment: attachment)
        #expect(result.effects.contains(.notifyPromotedToMention))
        #expect(engine.visibleCount == 1)
    }

    @Test(arguments: [false, true])
    func sameTitleThreadsRetainUnreadReplyAfterOtherThreadRead(explicitOSIDs: Bool) throws {
        try withTempDirectory { dir in
            let title = "개발 | 동일 주제"
            let path = dir.appendingPathComponent("log.log").path
            try """
            [info] 노티 :: {"channelId":"201","title":"개발 | 동일 주제"}
            [info] 노티 :: {"channelId":"202","title":"개발 | 동일 주제"}

            """.write(toFile: path, atomically: true, encoding: .utf8)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: path,
                                           clock: clock, scheduler: scheduler, callbackQueue: nil)
            watcher.seedForTesting()
            #expect(watcher.lookupChannelId(forTitle: title) == nil)
            let store = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: .dedicatedBoard, cachedTitleToChannelId: [title: "202"]
            ))
            let engine = BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store,
                                     scheduler: scheduler, readSyncWatcher: watcher)

            let threads = ["201", "202"].map { ThreadIdentity(channelId: $0, parentRoom: "개발", topic: "동일 주제") }
            _ = engine.confirmThreads(threads)
            let alerts = threads.enumerated().map { index, thread in
                DoorayNotification(recId: Int64(index + 1), title: title, subtitle: nil, body: "답글 \(index + 1)",
                                  sender: "작성자", deliveredDate: clock.now(), isTest: false,
                                  channelId: explicitOSIDs ? thread.channelId : nil)
            }
            _ = engine.showBatch(alerts)
            for (index, alert) in alerts.enumerated() {
                let thread = threads[index]
                _ = engine.show(DoorayNotification(
                    recId: 0, title: title, subtitle: nil, body: alert.body, sender: alert.sender,
                    deliveredDate: alert.deliveredDate, isTest: false, channelId: thread.channelId,
                    thread: thread, channelLogId: "log-\(index + 1)", channelSeq: 1
                ))
            }

            let beforeRead = engine.snapshot.cards.flatMap(\.messages)
            #expect(beforeRead.count == 2, "\(beforeRead.map { "\($0.cleanBody):\($0.channelId ?? "nil")" })")
            _ = engine.markChannelRead(channelId: "202", knownTitles: [title])
            let unread = engine.snapshot.cards.flatMap(\.messages)
            #expect(unread.map(\.id) == [alerts[0].id], "\(unread.map { "\($0.cleanBody):\($0.channelId ?? "nil") recId=\($0.recId)" })")
            #expect(unread.map(\.channelId) == ["201"])
        }
    }

    @Test
    func newlyAmbiguousTitleDoesNotRetainAnEarlierInferredChannel() throws {
        try withTempDirectory { dir in
            let path = dir.appendingPathComponent("log.log").path
            let title = "Team | Topic"
            try Data("[info] 노티 :: {\"channelId\":\"201\",\"title\":\"Team | Topic\"}\n".utf8)
                .write(to: URL(fileURLWithPath: path))
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: path,
                                           clock: clock, scheduler: scheduler, callbackQueue: nil)
            watcher.seedForTesting()
            let engine = BoardEngine(clock: clock, calendar: FakeCalendar(),
                                     settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                                     scheduler: scheduler, readSyncWatcher: watcher)
            let threads = ["201", "202"].map { ThreadIdentity(channelId: $0, parentRoom: "Team", topic: "Topic") }
            _ = engine.confirmThreads(threads)
            let inferred = DoorayNotification(recId: 1, title: title, subtitle: nil, body: "Reply for channel B",
                                              sender: "Author", deliveredDate: clock.now(), isTest: false)
            let explicit = DoorayNotification(recId: 2, title: title, subtitle: nil, body: "Reply for channel A",
                                              sender: "Author", deliveredDate: clock.now(), isTest: false, channelId: "201")
            _ = engine.showBatch([inferred, explicit])
            #expect(engine.snapshot.cards.flatMap(\.messages).allSatisfy { $0.channelId == "201" })
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(let title, let channelId, _, _) = event {
                    _ = engine.backfillChannelId(title: title, channelId: channelId)
                }
            }

            let handle = try #require(FileHandle(forWritingAtPath: path))
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("[info] 노티 :: {\"channelId\":\"202\",\"title\":\"Team | Topic\"}\n".utf8))
            watcher.readIncrementalForTesting()
            _ = engine.markChannelRead(channelId: "201", knownTitles: [title])
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [inferred.id])

            _ = engine.show(DoorayNotification(
                recId: 0, title: title, subtitle: nil, body: inferred.body, sender: inferred.sender,
                deliveredDate: clock.now(), isTest: false, channelId: "202", thread: threads[1],
                channelLogId: "reply-b", channelSeq: 1
            ))
            let unread = engine.snapshot.cards.flatMap(\.messages)
            #expect(unread.map(\.id) == [inferred.id])
            #expect(unread.map(\.channelId) == ["202"])
        }
    }

    @Test
    func ambiguousNormalizedTitleDoesNotDismissUnidentifiedNotification() throws {
        try withTempDirectory { dir in
            let path = dir.appendingPathComponent("log.log").path
            try """
            [info] 노티 :: {"channelId":"201","title":"Shared Room"}
            [info] 노티 :: {"channelId":"202","title":"Shared  Room"}

            """.write(toFile: path, atomically: true, encoding: .utf8)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: path,
                                           clock: clock, scheduler: scheduler, callbackQueue: nil)
            watcher.seedForTesting()
            let events = LockedArray<ReadSyncEvent>()
            watcher.onEvent = { events.append($0) }
            let store = InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard))
            let engine = BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store,
                                     scheduler: scheduler, readSyncWatcher: watcher)
            let unidentified = DoorayNotification(
                recId: 1, title: "Shared Room", subtitle: nil, body: "Unread",
                deliveredDate: clock.now(), isTest: false
            )
            _ = engine.show(unidentified)
            let opened = FileHandle(forWritingAtPath: path)
            let handle = try #require(opened)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n".utf8))
            watcher.readIncrementalForTesting()
            for event in events.elements {
                if case .channelRead(let id, let titles, let observedAt, _, _, _) = event {
                    _ = engine.markChannelRead(channelId: id, knownTitles: titles, before: observedAt)
                }
            }
            #expect(watcher.lookupChannelId(forTitle: unidentified.title) == nil)
            #expect(!watcher.isAlreadyRead(channelId: nil, title: unidentified.title, deliveredDate: clock.now()))
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [unidentified.id])
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func ambiguousRoomTitleDoesNotHideDirectMessage(mode: DisplayMode, learnBeforeAmbiguity: Bool) throws {
        try withTempDirectory { dir in
            let title = "Shared Room"
            let config = dir.appendingPathComponent("config.json")
            try Data("""
                {"tenantDomains":[{"id":"1","default":true,"domain":"alpha.dooray.com"}]}
                """.utf8).write(to: config)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let host = try #require(resolver.apiHost)
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let store = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: mode, filterMode: .dmAndMentionOnly
            ))
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: log.path, clock: clock,
                                           scheduler: scheduler, settingsStore: store, callbackQueue: nil,
                                           apiHostProvider: { resolver.apiHost })
            let engine = BoardEngine(clock: clock, calendar: FakeCalendar(), settingsStore: store,
                                     scheduler: scheduler, deepLinkResolver: resolver, readSyncWatcher: watcher)
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(let title, let channelId, let tenantHost, let accountGeneration) = event {
                    _ = engine.backfillChannelId(title: title, channelId: channelId, tenantHost: tenantHost,
                                                 accountGeneration: accountGeneration)
                }
            }
            watcher.seedForTesting()

            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            func logRoom(_ channelId: String) throws {
                try handle.write(contentsOf: Data("""
                    [info] 노티 :: {"channelId":"\(channelId)","title":"\(title)"}

                    """.utf8))
                watcher.readIncrementalForTesting()
            }

            func notification(_ recId: Int64, _ body: String, channelId: String? = nil) -> DoorayNotification {
                clock.advance(by: 1)
                var item = NotificationClassifier.makeNotification(
                    recId: recId, title: title, subtitle: nil, body: body, deliveredDate: clock.now(),
                    isTest: false, channelId: channelId, rule: store.load().mentionRule
                )
                item.tenantHost = host
                return item
            }

            func displayedPriority(_ item: DoorayNotification) -> PriorityTier? {
                let effects = engine.show(item)
                if mode == .banner {
                    return effects.lazy.compactMap { effect -> PriorityTier? in
                        guard case .showBanner(let shown) = effect, shown.id == item.id else { return nil }
                        return shown.priority
                    }.first
                }
                return engine.snapshot.cards.lazy.flatMap(\.messages).first { $0.id == item.id }?.priority
            }

            try logRoom("201")
            try #require(watcher.lookupChannelId(forTitle: title) == "201")
            if !learnBeforeAmbiguity { try logRoom("202") }

            let groupBot = notification(1, "Alert Monitor", channelId: "201")
            try #require(groupBot.priority == .bot)
            #expect(displayedPriority(groupBot) == nil)
            if learnBeforeAmbiguity {
                let maybeSameRoom = notification(2, "I will check the deployment")
                try #require(maybeSameRoom.priority == .dm)
                #expect(displayedPriority(maybeSameRoom) == .dm)
                let sameRoom = notification(6, "I will check the deployment", channelId: "201")
                try #require(sameRoom.priority == .dm)
                #expect(displayedPriority(sameRoom) == nil)
                try logRoom("202")
            }

            try #require(watcher.isTitleMappingAmbiguous(title))
            #expect(watcher.lookupChannelId(forTitle: title) == nil)
            let knownGroup = notification(3, "I found the build output", channelId: "201")
            let knownDM = notification(4, "Meet me after lunch", channelId: "202")
            let unresolvedDM = notification(5, "Can we talk now")
            try #require([knownGroup, knownDM, unresolvedDM].allSatisfy { $0.priority == .dm })
            #expect(displayedPriority(knownGroup) == nil)
            #expect(displayedPriority(knownDM) == .dm)
            #expect(displayedPriority(unresolvedDM) == .dm)
        }
    }

    @Test("DoorayLogWatcher channel backfill + DoorayAttachmentEnricher StubURLProtocol + BoardEngine promotion & read-sync")
    func endToEndBackfillEnrichAndReadSync() async throws {
        try await withTempDirectoryAsync { dir in
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_173_200))
            let cal = FakeCalendar()
            let scheduler = FakeScheduler(clock: clock)
            let store = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                filterMode: .priorityAll,
                mentionKeywords: ["@김개발"]
            ))
            let logger = StubLogger()

            // 1. Setup config.json, Cookies SQLite, and log.log
            let host = "e2e-\(UUID().uuidString.lowercased()).dooray.com"
            let configURL = dir.appendingPathComponent("config.json")
            let configJSON = """
            {"currentTenantId":"t-1","tenantDomains":[{"id":"t-1","default":true,"domain":"\(host)"}]}
            """
            try configJSON.write(to: configURL, atomically: true, encoding: .utf8)

            let cookieDBURL = dir.appendingPathComponent("Cookies")
            withTempSQLiteDB(at: cookieDBURL.path) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'secret-token-value', 200, 100);")
            }

            let logFileURL = dir.appendingPathComponent("log.log")
            try "".write(to: logFileURL, atomically: true, encoding: .utf8)

            let deepLinkResolver = DoorayDeepLinkResolver(configPath: configURL.path)
            let logWatcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logFileURL.path,
                clock: clock,
                scheduler: scheduler,
                settingsStore: store,
                logger: logger,
                callbackQueue: nil
            )
            logWatcher.seedForTesting()

            let sentAtMs = Int64(clock.now().timeIntervalSince1970 * 1000.0)
            StubURLProtocol.register(host: host) { request in
                #expect(request.value(forHTTPHeaderField: "Cookie") == "SESSION=secret-token-value")
                let payload: [String: Any] = [
                    "result": [
                        "content": [
                            "logs": [
                                [
                                    "id": "msg-1",
                                    "sentAt": sentAtMs,
                                    "text": "Comment",
                                    "attachments": [
                                        [
                                            "title": "플랫폼개발팀/777: 긴급 배포 확인",
                                            "text": "[@김개발](dooray://1/members/2) 확인 부탁드립니다.",
                                            "titleLink": "https://example.dooray.com/project/tasks/777",
                                            "color": "#ff9f0a",
                                        ],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ]
                let data = try! JSONSerialization.data(withJSONObject: payload)
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (response, data)
            }
            defer { StubURLProtocol.unregister(host: host) }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDBURL.path,
                deepLinkResolver: deepLinkResolver,
                session: session,
                clock: clock,
                scheduler: scheduler,
                logger: logger,
                callbackQueue: nil,
                mentionNormalizer: { DoorayTextNormalizer.normalizeMentions($0) },
                isBotLike: { NotificationClassifier.isBotLike(title: $0.title, parsedSender: $0.sender, rawBody: $0.cleanBody, isThread: $0.isThread) }
            )

            let engine = BoardEngine(
                clock: clock,
                calendar: cal,
                settingsStore: store,
                scheduler: scheduler,
                deepLinkResolver: deepLinkResolver,
                readSyncWatcher: logWatcher,
                logger: logger
            )

            // 2. Bot arrival without channelId yet
            let botNotif = NotificationClassifier.makeNotification(
                recId: 10,
                title: "Dooray! News",
                subtitle: nil,
                body: "Comment",
                deliveredDate: clock.now(),
                isTest: false,
                channelId: nil,
                rule: store.load().mentionRule
            )
            _ = engine.show(botNotif)
            #expect(engine.snapshot.cards.count == 1)
            #expect(engine.snapshot.cards.first?.highestPriority == .bot)

            // 3. Log line discovers channelId -> backfillChannelId emits enrichment request -> enricher fetches & applies attachment
            let mappingLine = "노티 :: {\"channelId\":\"55501\",\"title\":\"Dooray! News\"}\n"
            let fh = try FileHandle(forUpdating: logFileURL)
            try fh.seekToEnd()
            try fh.write(contentsOf: Data(mappingLine.utf8))
            try fh.close()

            let discovered = LockedBox<(String, String)?>(nil)
            logWatcher.onEvent = { event in
                if case .channelMappingDiscovered(let title, let channelId, _, _) = event {
                    discovered.value = (title, channelId)
                }
            }
            logWatcher.readIncrementalForTesting(emitEvents: true)
            #expect(discovered.value?.0 == "Dooray! News")
            #expect(discovered.value?.1 == "55501")

            let (backfilled, backfillEffects) = engine.backfillChannelId(title: "Dooray! News", channelId: "55501")
            #expect(backfilled.count == 1)
            let enrichRequests = backfillEffects.compactMap { effect -> (DoorayNotification, String)? in
                if case .requestAttachmentEnrichment(let notif, let chId) = effect {
                    return (notif, chId)
                }
                return nil
            }
            #expect(enrichRequests.count == 1)

            let enrichedAtt: NotificationAttachment? = await withCheckedContinuation { cont in
                enricher.enrich(notification: enrichRequests[0].0, channelId: enrichRequests[0].1) { _, att in
                    cont.resume(returning: att)
                }
            }
            let att = try #require(enrichedAtt)
            let (applied, applyEffects) = engine.applyAttachment(notificationId: botNotif.id, channelId: enrichRequests[0].1, attachment: att)
            #expect(applied)
            #expect(applyEffects.contains(.notifyPromotedToMention))
            #expect(engine.snapshot.cards.first?.highestPriority == .mention)
            #expect(engine.snapshot.cards.first?.messages.first?.attachment?.text == "@김개발 확인 부탁드립니다.")

            // 4. Verify SESSION cookie never appeared in logs
            #expect(logger.messages.allSatisfy { !$0.contains("secret-token-value") })

            // 5. Read sync clears card without adding to undo history
            let readLog = """
            [TenantDataStore.data :: Set]
            "99999" -> "55501"
            [CountStore.data :: Set]
            12 -> 10
            """
            let fh2 = try FileHandle(forUpdating: logFileURL)
            try fh2.seekToEnd()
            try fh2.write(contentsOf: Data(readLog.utf8))
            try fh2.close()

            let readChannelEvent = LockedBox<(String, Set<String>)?>(nil)
            logWatcher.onEvent = { event in
                if case .channelRead(let chId, let titles, _, _, _, _) = event {
                    readChannelEvent.value = (chId, titles)
                }
            }
            logWatcher.readIncrementalForTesting(emitEvents: true)
            let readInfo = try #require(readChannelEvent.value)
            #expect(readInfo.0 == "55501")
            _ = engine.markChannelRead(channelId: readInfo.0, knownTitles: readInfo.1)
            #expect(engine.snapshot.cards.isEmpty)
            #expect(engine.snapshot.dismissedHistory.isEmpty)
        }
    }
}

private struct FakeCalendar: CalendarPort {
    let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return cal
    }()
}
