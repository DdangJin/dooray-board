import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import SQLite3
import Testing

@Suite("Thread & Adapter Resilience Contract Tests", .serialized)
struct ThreadAndAdapterResilienceTests {
    private struct StubCal: CalendarPort {
        let calendar: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
            return cal
        }()
    }

    private struct StubResolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    private final class MemSettings: @unchecked Sendable, SettingsStorePort {
        private let lock = NSLock()
        private var current: SettingsSnapshot
        init(_ initial: SettingsSnapshot = SettingsSnapshot()) { self.current = initial }
        func load() -> SettingsSnapshot { lock.withLock { current } }
        func save(_ snapshot: SettingsSnapshot) { lock.withLock { current = snapshot } }
        @discardableResult
        func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
            lock.withLock {
                mutate(&current)
                return current
            }
        }
    }

    private final class MockLogsFetcher: @unchecked Sendable, ChannelLogsFetching {
        private let lock = NSLock()
        private var pagesByChannel: [String: DoorayChannelLogsPage] = [:]
        private var threadSnapshot: DoorayThreadChannelsSnapshot?
        private var failThreadFeed = false
        private var threadFeedCount = 0
        private var memberNames: [String: String] = [:]

        func setThreadSnapshot(_ snap: DoorayThreadChannelsSnapshot?, fail: Bool = false) {
            lock.withLock {
                threadSnapshot = snap
                failThreadFeed = fail
            }
        }

        func setPage(_ page: DoorayChannelLogsPage?, for channelId: String) {
            lock.withLock {
                if let page { pagesByChannel[channelId] = page }
                else { pagesByChannel.removeValue(forKey: channelId) }
            }
        }

        func setMemberNames(_ names: [String: String]) {
            lock.withLock { memberNames = names }
        }

        func feedPollCount() -> Int { lock.withLock { threadFeedCount } }

        func fetchRecentChannelLogs(
            channelId: String,
            limit: Int,
            bypassLogCache: Bool,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            _ = (limit, bypassLogCache)
            let page = lock.withLock { pagesByChannel[channelId] }
            completion(page)
        }

        func fetchThreadChannels(completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void) {
            let result: DoorayThreadChannelsSnapshot? = lock.withLock {
                threadFeedCount += 1
                return failThreadFeed ? nil : threadSnapshot
            }
            completion(result)
        }

        func resolveMemberNames(memberIds: Set<String>, completion: @escaping @Sendable ([String: String]) -> Void) {
            let resolved = lock.withLock {
                memberNames.filter { memberIds.contains($0.key) }
            }
            completion(resolved)
        }
    }

    private static func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private static func makeValidCookiesSQLite(at path: String, host: String, cookieValue: String = "secret-session-token") {
        withTempSQLiteDB(at: path) { db in
            execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
            execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', '\(cookieValue)', 100, 100);")
        }
    }

    @Test("Already-read thread replies are never emitted and remote reads between polls fire onThreadRead")
    func alreadyReadSuppressionAndRemoteReadSync() {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler = FakeScheduler(clock: clock)
        let fetcher = MockLogsFetcher()
        let settings = MemSettings()
        let threadId = "88001"
        let t0 = clock.now()

        // Thread starts already read at seq=5, readSeq=5 (wasUnread == false)
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    channelId: threadId,
                    parentChannelId: "500",
                    parentChannelTitle: "[팀] 백엔드",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "501",
                    rootMessageText: "장애 대응",
                    title: nil,
                    seq: 5,
                    readSeq: 5,
                    unreadCount: 0,
                    updatedAt: t0,
                    recentEntries: []
                )
            ])
        )

        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: fetcher,
            settingsStore: settings,
            memberIdProvider: { "1001" },
            activeChannelIdProvider: { nil },
            clock: clock,
            calendar: StubCal(),
            scheduler: scheduler,
            callbackQueue: nil,
            unreadCheckDelay: 1.0,
            minPollCooldown: 1.0,
            safetyPollInterval: 60.0,
            initialLowPowerMode: false
        )
        let emitted = LockedArray<DoorayNotification>()
        let readEvents = LockedArray<(String, Set<String>)>()
        watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
        }
        watcher.onThreadRead = { chId, titles in
            readEvents.append((chId, titles))
        }
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        // Before next safety poll, seq=6 arrives AND is read on mobile (readSeq=6, unreadCount=0)
        clock.advance(by: 60.0)
        let t1 = clock.now()
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    channelId: threadId,
                    parentChannelId: "500",
                    parentChannelTitle: "[팀] 백엔드",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "501",
                    rootMessageText: "장애 대응",
                    title: nil,
                    seq: 6,
                    readSeq: 6,
                    unreadCount: 0,
                    updatedAt: t1,
                    recentEntries: [
                        DoorayChannelLogEntry(
                            id: "e6", channelId: threadId, seq: 6, type: 0,
                            senderId: "2002", senderName: "김개발", sentAt: t1,
                            text: "모바일에서 이미 읽은 답글", isBotMessage: false, attachment: nil
                        )
                    ]
                )
            ])
        )
        scheduler.advance(by: 60.0)
        watcher.flushForTesting()

        // Seq 6 is already read (seq <= readSeq), so MUST NOT emit; remote read MUST emit onThreadRead!
        #expect(emitted.elements.isEmpty)
        #expect(readEvents.elements.contains(where: { $0.0 == threadId }))
    }

    @Test("Thread watcher self-heals from offline baseline, low-power startup, and 0-thread baseline")
    func threadWatcherThreeStallRecoveriesAndLowPowerReadSync() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. Offline baseline -> recovers on safety timer and catches subsequent reply
        do {
            let clock = FakeClock(initialDate: now)
            let scheduler = FakeScheduler(clock: clock)
            let fetcher = MockLogsFetcher()
            fetcher.setThreadSnapshot(nil, fail: true)
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher,
                settingsStore: MemSettings(),
                memberIdProvider: { "1001" },
                activeChannelIdProvider: { nil },
                clock: clock,
                calendar: StubCal(),
                scheduler: scheduler,
                callbackQueue: nil,
                unreadCheckDelay: 1.0,
                minPollCooldown: 1.0,
                safetyPollInterval: 60.0,
                initialLowPowerMode: false
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onNotifications = { for item in $0 { emitted.append(item) } }
            watcher.start()
            defer { watcher.stop() }
            watcher.flushForTesting()
            #expect(fetcher.feedPollCount() == 1)

            // Network recovers and unread count bumps -> retries baseline instead of staying permanently dead
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        channelId: "9001", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "101", rootMessageText: "스레드",
                        title: nil, seq: 1, readSeq: 0, unreadCount: 1, updatedAt: clock.now(),
                        recentEntries: [
                            DoorayChannelLogEntry(
                                id: "r1", channelId: "9001", seq: 1, type: 0,
                                senderId: "2002", senderName: "박리드", sentAt: clock.now(),
                                text: "오프라인 복구 후 답글", isBotMessage: false, attachment: nil
                            )
                        ]
                    )
                ]),
                fail: false
            )
            clock.advance(by: 65.0)
            watcher.recordUnreadCountIncreased(delta: 1, activeChannelId: nil)
            watcher.flushForTesting()
            scheduler.advance(by: 1.5)
            watcher.flushForTesting()
            #expect(watcher.trackedThreadIdsForTesting == ["9001"])

            // Next reply after recovered baseline must emit cleanly
            clock.advance(by: 60.0)
            let t2 = clock.now()
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        channelId: "9001", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "101", rootMessageText: "스레드",
                        title: nil, seq: 2, readSeq: 0, unreadCount: 2, updatedAt: t2,
                        recentEntries: [
                            DoorayChannelLogEntry(
                                id: "r2", channelId: "9001", seq: 2, type: 0,
                                senderId: "2002", senderName: "박리드", sentAt: t2,
                                text: "복구 완료!", isBotMessage: false, attachment: nil
                            )
                        ]
                    )
                ])
            )
            scheduler.advance(by: 60.0)
            watcher.flushForTesting()
            #expect(emitted.elements.contains(where: { $0.cleanBody == "복구 완료!" }))
        }

        // 2. Starts in Low Power Mode -> disabling Low Power baselines immediately & supports read-sync while paused
        do {
            let clock = FakeClock(initialDate: now)
            let scheduler = FakeScheduler(clock: clock)
            let fetcher = MockLogsFetcher()
            let settings = MemSettings()
            let t0 = clock.now()
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        channelId: "9002", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "102", rootMessageText: "저전력",
                        title: nil, seq: 2, readSeq: 1, unreadCount: 1, updatedAt: t0,
                        recentEntries: []
                    )
                ])
            )
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher,
                settingsStore: settings,
                memberIdProvider: { "1001" },
                activeChannelIdProvider: { nil },
                clock: clock,
                calendar: StubCal(),
                scheduler: scheduler,
                callbackQueue: nil,
                unreadCheckDelay: 1.0,
                minPollCooldown: 1.0,
                safetyPollInterval: 60.0,
                initialLowPowerMode: true
            )
            let readEvents = LockedArray<String>()
            watcher.onThreadRead = { chId, _ in readEvents.append(chId) }
            watcher.start()
            defer { watcher.stop() }
            watcher.flushForTesting()

            // Exiting Low Power Mode triggers baseline without requiring display wake
            watcher.setLowPowerMode(false)
            watcher.flushForTesting()
            #expect(watcher.trackedThreadIdsForTesting == ["9002"])

            // Even if paused + low power returns, overview read-sync MUST still dismiss read threads
            settings.update { $0.isPaused = true }
            watcher.setLowPowerMode(true)
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        channelId: "9002", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "102", rootMessageText: "저전력",
                        title: nil, seq: 2, readSeq: 2, unreadCount: 0, updatedAt: t0,
                        recentEntries: []
                    )
                ])
            )
            watcher.recordThreadsOverviewUnreadDecreased()
            watcher.flushForTesting()
            scheduler.advance(by: 2.0)
            watcher.flushForTesting()
            #expect(readEvents.elements.contains("9002"))
        }

        // 3. Baseline succeeds with 0 threads -> later unreadCountIncreased(delta: 2) + 1 OS alert still polls feed and catches brand-new thread
        do {
            let clock = FakeClock(initialDate: now)
            let scheduler = FakeScheduler(clock: clock)
            let fetcher = MockLogsFetcher()
            fetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: []))
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher,
                settingsStore: MemSettings(),
                memberIdProvider: { "1001" },
                activeChannelIdProvider: { nil },
                clock: clock,
                calendar: StubCal(),
                scheduler: scheduler,
                callbackQueue: nil,
                unreadCheckDelay: 1.0,
                minPollCooldown: 1.0,
                safetyPollInterval: 60.0,
                initialLowPowerMode: false
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onNotifications = { for item in $0 { emitted.append(item) } }
            watcher.start()
            defer { watcher.stop() }
            watcher.flushForTesting()

            let tNew = clock.now().addingTimeInterval(1.0)
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        channelId: "9003", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "103", rootMessageText: "신규 스레드",
                        title: nil, seq: 1, readSeq: 0, unreadCount: 1, updatedAt: tNew,
                        recentEntries: [
                            DoorayChannelLogEntry(
                                id: "n1", channelId: "9003", seq: 1, type: 0,
                                senderId: "2002", senderName: "이디자인", sentAt: tNew,
                                text: "새 글타래 첫 답글", isBotMessage: false, attachment: nil
                            )
                        ]
                    )
                ])
            )
            // Jump +2 in unread count, covered by only 1 OS alert
            watcher.recordUnreadCountIncreased(delta: 2, activeChannelId: nil)
            watcher.flushForTesting()
            watcher.recordOSNotificationDelivered(
                channelId: "other-ch",
                title: "일반방",
                cleanBody: "일반 메시지",
                deliveredDate: clock.now()
            )
            scheduler.advance(by: 1.5)
            watcher.flushForTesting()
            #expect(emitted.elements.contains(where: { $0.channelId == "9003" }))
        }
    }

    @Test("Short Korean replies, media OS alerts, summary.title preservation, and safe fallback title")
    func osDedupShortAndMediaAndSafeTitle() {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler = FakeScheduler(clock: clock)
        let fetcher = MockLogsFetcher()
        let t0 = clock.now()
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    channelId: "9100", parentChannelId: "100", parentChannelTitle: "[팀] 개발",
                    parentChannelOpponentId: nil, parentChannelLogId: "110", rootMessageText: "배포 승인",
                    title: "명시적 스레드 제목", seq: 1, readSeq: 1, unreadCount: 0, updatedAt: t0, recentEntries: []
                )
            ])
        )
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: fetcher,
            settingsStore: MemSettings(),
            memberIdProvider: { "1001" },
            activeChannelIdProvider: { nil },
            clock: clock,
            calendar: StubCal(),
            scheduler: scheduler,
            callbackQueue: nil,
            unreadCheckDelay: 1.0,
            minPollCooldown: 1.0,
            safetyPollInterval: 60.0,
            initialLowPowerMode: false
        )
        let emitted = LockedArray<DoorayNotification>()
        watcher.onNotifications = { for item in $0 { emitted.append(item) } }
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        // OS usernoted delivered short reply (<12 chars) & photo without channelId
        let t1 = clock.now().addingTimeInterval(2.0)
        watcher.recordOSNotificationDelivered(
            channelId: nil,
            title: "[팀] 개발 | 명시적 스레드 제목",
            cleanBody: "넵",
            deliveredDate: t1
        )
        watcher.recordOSNotificationDelivered(
            channelId: nil,
            title: "[팀] 개발 | 명시적 스레드 제목",
            cleanBody: "사진을 보냈습니다.",
            deliveredDate: t1.addingTimeInterval(0.5)
        )
        watcher.flushForTesting()

        // Backfill scenario (seq jumped by 3 with incomplete recentEntries -> triggers fetchRecentChannelLogs)
        fetcher.setPage(
            DoorayChannelLogsPage(entries: [
                DoorayChannelLogEntry(
                    id: "m2", channelId: "9100", seq: 2, type: 0,
                    senderId: "2002", senderName: "김개발", sentAt: t1,
                    text: "넵", isBotMessage: false, attachment: nil
                ),
                DoorayChannelLogEntry(
                    id: "m3", channelId: "9100", seq: 3, type: 0,
                    senderId: "2002", senderName: "김개발", sentAt: t1.addingTimeInterval(0.5),
                    text: "", isBotMessage: false, attachment: nil, fileName: "shot.png", isImageFile: true
                ),
                DoorayChannelLogEntry(
                    id: "m4", channelId: "9100", seq: 4, type: 0,
                    senderId: "2002", senderName: "김개발", sentAt: t1.addingTimeInterval(1.0),
                    text: "추가 코멘트", isBotMessage: false, attachment: nil
                ),
            ], hasPrev: false),
            for: "9100"
        )
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    channelId: "9100", parentChannelId: "100", parentChannelTitle: "[팀] 개발",
                    parentChannelOpponentId: nil, parentChannelLogId: "110", rootMessageText: "배포 승인",
                    title: "명시적 스레드 제목", seq: 4, readSeq: 1, unreadCount: 3, updatedAt: t1.addingTimeInterval(1.0),
                    recentEntries: [
                        DoorayChannelLogEntry(
                            id: "m4", channelId: "9100", seq: 4, type: 0,
                            senderId: "2002", senderName: "김개발", sentAt: t1.addingTimeInterval(1.0),
                            text: "추가 코멘트", isBotMessage: false, attachment: nil
                        ),
                    ]
                )
            ])
        )
        clock.advance(by: 60.0)
        scheduler.advance(by: 60.0)
        watcher.flushForTesting()

        // Short "넵" and "[사진] shot.png" MUST be suppressed by OS dedup; only "추가 코멘트" emits AND keeps summary.title!
        #expect(emitted.elements.count == 1)
        #expect(emitted.elements.first?.cleanBody == "추가 코멘트")
        #expect(emitted.elements.first?.title == "[팀] 개발 | 명시적 스레드 제목")

        // Fallback title with empty parent & empty root must emit a valid thread title (" | ") so senderless reply never becomes P1 .dm
        let t2 = clock.now().addingTimeInterval(65.0)
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    channelId: "9199", parentChannelId: nil, parentChannelTitle: nil,
                    parentChannelOpponentId: nil, parentChannelLogId: nil, rootMessageText: nil,
                    title: nil, seq: 1, readSeq: 0, unreadCount: 1, updatedAt: t2,
                    recentEntries: [
                        DoorayChannelLogEntry(
                            id: "m99", channelId: "9199", seq: 1, type: 0,
                            senderId: "99999", senderName: nil, sentAt: t2,
                            text: "제목 없는 스레드 답글", isBotMessage: false, attachment: nil
                        ),
                    ]
                )
            ])
        )
        clock.advance(by: 60.0)
        scheduler.advance(by: 60.0)
        watcher.flushForTesting()
        let emittedFallback = emitted.elements.first(where: { $0.channelId == "9199" })
        #expect(emittedFallback?.isThread == true)
        #expect(emittedFallback?.priority == PriorityTier.group)
    }

    @Test("Enricher rejected cookie cooldown avoids SQLite clones and purgeGeneration cancels stale retry")
    func enricherRejectedCookieCooldownAndPurgeSafety() throws {
        try withTempDirectory { dir in
            let cookiePath = dir.appendingPathComponent("Cookies").path
            let host = "wave2-resilience-\(UUID().uuidString.lowercased()).example.invalid"
            Self.makeValidCookiesSQLite(at: cookiePath, host: host)

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            StubURLProtocol.register(host: host) { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            defer { StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookiePath,
                deepLinkResolver: StubResolver(apiHost: host),
                session: Self.makeMockSession(),
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )

            func waitUntil(_ cond: () -> Bool) {
                for _ in 0..<100 where !cond() {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                }
            }

            // 1st WAPI call reads SQLite once -> HTTP 401 records rejectedCookieCache + sig
            let exp1 = LockedBox<Bool>(false)
            enricher.fetchThreadChannels { _ in exp1.value = true }
            waitUntil { exp1.value }
            _ = enricher.hasPendingRetryForTesting
            let countAfterFirst = enricher.cookieSQLiteReadCountForTesting
            #expect(countAfterFirst == 1)

            // Subsequent WAPI calls within 60s with unchanged Cookies signature MUST short-circuit with 0 SQLite clones
            clock.advance(by: 5.0)
            let exp2 = LockedBox<Bool>(false)
            let exp3 = LockedBox<Bool>(false)
            enricher.fetchThreadChannels { _ in exp2.value = true }
            enricher.resolveMemberNames(memberIds: ["1001"]) { _ in exp3.value = true }
            waitUntil { exp2.value && exp3.value }
            _ = enricher.hasPendingRetryForTesting
            #expect(enricher.cookieSQLiteReadCountForTesting == countAfterFirst)

            // Now return 200 empty logs to verify purgeCachesOnMemoryPressure(critical: true) cancels retry scheduling cleanly
            clock.advance(by: 70.0)
            StubURLProtocol.register(host: host) { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data(#"{"result":{"content":{"logs":[],"hasPrev":false}}}"#.utf8))
            }
            let notif = NotificationClassifier.makeNotification(
                recId: 1, title: "Dooray! News", subtitle: nil, body: "업무 등록",
                deliveredDate: clock.now(), isTest: false, channelId: "700", rule: MentionRule()
            )
            let exp4 = LockedBox<Bool>(false)
            enricher.enrich(notification: notif, channelId: "700") { _, _ in exp4.value = true }
            enricher.purgeCachesOnMemoryPressure(critical: true)
            waitUntil { exp4.value }
            #expect(!enricher.hasPendingRetryForTesting)
        }
    }

    @Test("UserNotedWatcher schedules prompt retry on SQLITE_BUSY and FocusModeWatcher respects setSyncEnabled")
    func userNotedBusyRetryAndFocusSyncToggle() throws {
        try withTempDirectory { dir in
            let dbURL = dir.appendingPathComponent("db")
            withTempSQLiteDB(at: dbURL.path) { db in
                execSQLite(db, "CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier TEXT);")
                execSQLite(db, "CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);")
                execSQLite(db, "INSERT INTO app VALUES (1, 'com.dooray.messenger');")
            }

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)

            // Hold an EXCLUSIVE lock via a second connection while watcher starts
            var lockDb: OpaquePointer?
            sqlite3_open_v2(dbURL.path, &lockDb, SQLITE_OPEN_READWRITE, nil)
            execSQLite(lockDb!, "BEGIN EXCLUSIVE;")

            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil,
                busyTimeoutMs: 5
            )
            watcher.start()
            watcher.syncForTesting()
            // Because DB was SQLITE_BUSY, watcher should schedule a prompt 0.5s retry rather than waiting 15s
            execSQLite(lockDb!, "COMMIT;")
            sqlite3_close(lockDb)
            scheduler.advance(by: 0.6)
            watcher.syncForTesting()
            if case .watching(let appId, _) = watcher.currentStatus {
                #expect(appId == 1)
            } else {
                Issue.record("Expected watcher to recover within 0.6s after SQLITE_BUSY, got \(watcher.currentStatus)")
            }
            watcher.stop()

            // FocusModeWatcher setSyncEnabled(false) stops 30s fallback polling timer when assertions dir doesn't exist
            let missingDir = dir.appendingPathComponent("missing-dnd-dir")
            let missingAssertions = missingDir.appendingPathComponent("assertions.json").path
            let focusClock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let focusScheduler = FakeScheduler(clock: focusClock)
            let focus = FocusModeWatcher(
                dndDirPath: missingDir.path,
                assertionsPath: missingAssertions,
                clock: focusClock,
                scheduler: focusScheduler,
                callbackQueue: nil
            )
            focus.setSyncEnabled(false)
            focus.start()
            focus.syncForTesting()
            #expect(focusScheduler.pendingCount == 0)
            focus.setSyncEnabled(true)
            focus.syncForTesting()
            #expect(focusScheduler.pendingCount > 0)
            focus.stop()
        }
    }

    @Test("UserDefaultsSettingsStore trims mutedKeywords and GitHubReleaseUpdater rejects malformed JSON 200")
    func settingsStoreTrimAndUpdaterMalformedJSON() async {
        let suiteName = "io.github.ddangjin.dooray-board.wave2-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        let updated = store.update {
            $0.mutedKeywords = ["  광고  ", "", "   ", "스팸"]
        }
        #expect(updated.mutedKeywords == ["광고", "스팸"])
        #expect(store.load().mutedKeywords == ["광고", "스팸"])

        let apiHost = "github-\(UUID().uuidString.lowercased()).example.invalid"
        StubURLProtocol.register(host: apiHost) { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, Data("not valid json {{{".utf8))
        }
        defer { StubURLProtocol.unregister(host: apiHost) }

        let updater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://\(apiHost)")!,
            allowedHosts: [apiHost],
            currentVersion: "1.11.0",
            session: Self.makeMockSession()
        )
        let result: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { continuation in
            updater.checkLatestRelease { res in
                continuation.resume(returning: res)
            }
        }
        if case .failure(.invalidResponse) = result {
            // expected
        } else {
            Issue.record("Expected .failure(.invalidResponse) on corrupt JSON HTTP 200, got \(result)")
        }
    }

    @Test("CLI supports --subtitle, --dry-run combined flags, rejects stray options, and expands --status --json")
    func cliCombinationsSubtitleAndStatusJSON() throws {
        let bin: URL = {
            let sibling = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("DoorayBoard")
            if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            for p in [
                root.appendingPathComponent(".build/debug/DoorayBoard"),
                root.appendingPathComponent(".build/arm64-apple-macosx/debug/DoorayBoard"),
                root.appendingPathComponent(".build/out/Products/Debug/DoorayBoard"),
            ] where FileManager.default.isExecutableFile(atPath: p.path) {
                return p
            }
            return sibling
        }()

        func run(_ args: [String]) throws -> (status: Int32, out: String, err: String) {
            let p = Process()
            p.executableURL = bin
            p.arguments = args
            let out = Pipe()
            let err = Pipe()
            p.standardOutput = out
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            return (
                p.terminationStatus,
                String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            )
        }

        let dryRun = try run(["--dry-run", "--pause", "--clear", "--send-test", "--title", "제목", "--subtitle", "부제목", "--body", "내용"])
        #expect(dryRun.status == 0)
        #expect(dryRun.out.contains("remote=[\"pause\"]"))
        #expect(dryRun.out.contains("clear=true"))
        #expect(dryRun.out.contains("sendTest=true"))

        let strayTitle = try run(["--title", "제목만"])
        #expect(strayTitle.status == 2)

        let statusJSON = try run(["--status", "--json"])
        #expect(statusJSON.status == 0)
        let obj = try JSONSerialization.jsonObject(with: Data(statusJSON.out.utf8)) as? [String: Any]
        #expect(obj?["legacyLaunchAgent"] != nil)
        #expect(obj?["summarizerDetail"] != nil)
        #expect(obj?["useDeepLinkOnCardClick"] != nil)
        #expect(obj?["customQuietStartMinute"] != nil)
        #expect(obj?["customQuietEndMinute"] != nil)
        #expect(obj?["customQuietWeekdaysOnly"] != nil)
        #expect(obj?["lastThreadWatcherStatus"] != nil)
        #expect(!statusJSON.out.contains("SESSION="))
    }
}
