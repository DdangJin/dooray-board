import Darwin
import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Adapters + BoardEngine End-to-End Integration")
struct AdaptersEndToEndTests {
    @Test func replacementDatabaseCanReuseVisibleNotificationRowID() throws {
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

            createDatabase(replacement)
            insertRow3(replacement, room: "새 대화방", body: "박개발: 다른 메시지")
            for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: db + suffix) {
                try FileManager.default.removeItem(atPath: db + suffix)
            }
            try #require(rename(replacement, db) == 0)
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
        let result = engine.applyAttachment(notificationId: webhook.id, attachment: attachment)
        #expect(result.effects.contains(.notifyPromotedToMention))
        #expect(engine.visibleCount == 1)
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
                if case .channelMappingDiscovered(let title, let channelId) = event {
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
            let (applied, applyEffects) = engine.applyAttachment(notificationId: botNotif.id, attachment: att)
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
                if case .channelRead(let chId, let titles) = event {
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
