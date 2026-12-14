import Darwin
import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import SQLite3
import Testing

@Suite("UserNotedWatcher Parity")
struct UserNotedWatcherTests {
    private let schemaSQL = """
    CREATE TABLE IF NOT EXISTS app (app_id INTEGER PRIMARY KEY, identifier TEXT);
    CREATE TABLE IF NOT EXISTS record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);
    """

    @Test("Cold start, corrupt plist skip, no-duplicate advance, compaction reset, inode recreation, and appNotFound recovery")
    func fullUserNotedParityLifecycle() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let now = clock.now()

            // 1. Cold start seeds MAX(rec_id)=1 without replaying historical rows
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 1, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "초기방", subtitle: "", body: "과거 메시지"))
            }

            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let emittedBatches = LockedArray<[DoorayNotification]>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event {
                    emittedBatches.append(batch)
                }
            }

            watcher.pollOnceForTesting(force: true)
            // PARITY_MATRIX §1.9 L798-799
            #expect(watcher.currentStatus.isHealthy)
            #expect(emittedBatches.isEmpty)

            // Insert rec_id 2 (corrupt plist) + rec_id 3 (valid plist)
            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: now, data: Data("not-a-valid-plist".utf8))
                insertTestRecord(db, recId: 3, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "실시간방", subtitle: "", body: "김개발: 새 알림"))
            }
            watcher.pollOnceForTesting(force: true)
            let firstEmitted = emittedBatches.elements.flatMap { $0 }
            // PARITY_MATRIX §1.9 L809-811
            #expect(firstEmitted.count == 1)
            #expect(firstEmitted.first?.title == "실시간방")
            #expect(firstEmitted.first?.body == "김개발: 새 알림")

            emittedBatches.removeAll()
            watcher.pollOnceForTesting(force: true)
            // PARITY_MATRIX §1.9 L816
            #expect(emittedBatches.isEmpty)

            // 2. Compaction reset when MAX(rec_id) < lastSeenRecId
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "DELETE FROM record WHERE rec_id > 1;")
            }
            watcher.pollOnceForTesting(force: true)
            // PARITY_MATRIX §1.9 L824
            #expect(emittedBatches.isEmpty)

            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "복구방", subtitle: "", body: "컴팩션 후 메시지"))
            }
            watcher.pollOnceForTesting(force: true)
            let postCompact = emittedBatches.elements.flatMap { $0 }
            // PARITY_MATRIX §1.9 L832
            #expect(postCompact.first?.title == "복구방")

            // 3. In-session DB inode recreation via rename
            emittedBatches.removeAll()
            let dbNext = dir.appendingPathComponent("db.next").path
            withTempSQLiteDB(at: dbNext) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (9, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 1, appId: 9, deliveredDate: now, data: makeNotifPlist(title: "재생성DB방", subtitle: "", body: "인노드 교체 알림"))
            }
            try? FileManager.default.removeItem(atPath: dbPath + "-wal")
            try? FileManager.default.removeItem(atPath: dbPath + "-shm")
            #expect(rename(dbNext, dbPath) == 0)

            watcher.pollOnceForTesting(force: true)
            let postInode = emittedBatches.elements.flatMap { $0 }
            // PARITY_MATRIX §1.9 L848
            #expect(postInode.first?.title == "재생성DB방")
        }

        // 4. .appNotFound recovery sets shouldEmitOnFirstInit = true
        try withTempDirectory { recoveryDir in
            let recoveryDB = recoveryDir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let now = clock.now()

            withTempSQLiteDB(at: recoveryDB) { db in
                execSQLite(db, schemaSQL)
            }
            let recoveryWatcher = UserNotedWatcher(
                dbDirPath: recoveryDir.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let recovered = LockedArray<DoorayNotification>()
            recoveryWatcher.onEvent = { event in
                if case .notifications(let batch) = event {
                    recovered.append(contentsOf: batch)
                }
            }

            recoveryWatcher.pollOnceForTesting(force: true)
            // PARITY_MATRIX §1.9 L865
            #expect(recoveryWatcher.currentStatus == .appNotFound)

            withTempSQLiteDB(at: recoveryDB) { db in
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (7, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 1, appId: 7, deliveredDate: now, data: makeNotifPlist(title: "복구첫알림", subtitle: "", body: "앱 등록 직후"))
            }
            recoveryWatcher.pollOnceForTesting(force: true)
            // PARITY_MATRIX §1.9 L873-874
            #expect(recoveryWatcher.currentStatus.isHealthy)
            #expect(recovered.elements.first?.title == "복구첫알림")
        }
    }

    @Test("Permission denied sets .permissionDenied(rc:) without bypassing TCC and caps bursts at 20")
    func permissionDeniedAndBurstCap() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let now = clock.now()

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }

            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil,
                notificationFactory: { recId, title, subtitle, body, deliveredDate in
                    DoorayNotification(
                        recId: recId,
                        title: title,
                        subtitle: subtitle,
                        body: body,
                        sender: "김개발",
                        cleanBody: body,
                        priority: .group,
                        deliveredDate: deliveredDate,
                        isTest: false
                    )
                }
            )
            let emittedBatches = LockedArray<[DoorayNotification]>()
            let statuses = LockedArray<WatcherStatus>()
            watcher.onEvent = { event in
                switch event {
                case .notifications(let batch):
                    emittedBatches.append(batch)
                case .statusChanged(let status):
                    statuses.append(status)
                }
            }

            // Revoke permissions to simulate TCC denial
            #expect(chmod(dbPath, 0o000) == 0)
            watcher.pollOnceForTesting(force: true)
            #expect(watcher.currentStatus == .permissionDenied(rc: SQLITE_CANTOPEN))
            #expect(statuses.elements.contains(.permissionDenied(rc: SQLITE_CANTOPEN)))

            // Restore read access and verify recovery + 20-item burst cap
            #expect(chmod(dbPath, 0o600) == 0)
            watcher.pollOnceForTesting(force: true)
            #expect(watcher.currentStatus.isHealthy)

            withTempSQLiteDB(at: dbPath) { db in
                for recId in Int64(1)...25 {
                    insertTestRecord(
                        db,
                        recId: recId,
                        appId: 1,
                        deliveredDate: now,
                        data: makeNotifPlist(title: "버스트방-\(recId)", subtitle: "", body: "메시지 \(recId)")
                    )
                }
            }
            watcher.pollOnceForTesting(force: true)
            let lastBatch = try #require(emittedBatches.last)
            #expect(lastBatch.count == 20)
            #expect(lastBatch.first?.recId == 6)
            #expect(lastBatch.last?.recId == 25)
            #expect(lastBatch.last?.sender == "김개발")
        }
    }

    @Test("Polling intervals adapt for Low Power (4.0s) and Display Sleep (6.0s) and throttle unhealthy retries to 3s")
    func pollingIntervalsAndRetryThrottle() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
            }

            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.setLowPowerMode(false)
            watcher.setDisplaySleeping(false)
            watcher.start()
            watcher.syncForTesting()
            #expect(watcher.currentStatus == .appNotFound)

            // Unhealthy retry throttled until 3.0s elapses
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            // At t+2.0s, still < 3.0s throttle -> stays .appNotFound
            scheduler.advance(by: 2.0)
            watcher.syncForTesting()
            #expect(watcher.currentStatus == .appNotFound)

            // At t+4.0s, throttle allows retry -> transitions to .watching
            scheduler.advance(by: 2.0)
            watcher.syncForTesting()
            #expect(watcher.currentStatus.isHealthy)

            watcher.setLowPowerMode(true)
            watcher.syncForTesting()
            watcher.setDisplaySleeping(true)
            watcher.syncForTesting()
            #expect(scheduler.repeatingIntervals.contains(15.0))
            #expect(scheduler.repeatingIntervals.contains(30.0))
            #expect(scheduler.pendingCount == 0)
            watcher.stop()

            // Missing dir cannot attach kqueue -> verify 2.0s / 4.0s / 6.0s fallback polling intervals
            let fallbackScheduler = FakeScheduler(clock: clock)
            let missingDirWatcher = UserNotedWatcher(
                dbDirPath: dir.appendingPathComponent("missing-dir").path,
                clock: clock,
                scheduler: fallbackScheduler,
                callbackQueue: nil
            )
            missingDirWatcher.setLowPowerMode(false)
            missingDirWatcher.setDisplaySleeping(false)
            missingDirWatcher.start()
            missingDirWatcher.syncForTesting()
            missingDirWatcher.setLowPowerMode(true)
            missingDirWatcher.syncForTesting()
            missingDirWatcher.setDisplaySleeping(true)
            missingDirWatcher.syncForTesting()
            #expect(fallbackScheduler.repeatingIntervals.contains(2.0))
            #expect(fallbackScheduler.repeatingIntervals.contains(4.0))
            #expect(fallbackScheduler.repeatingIntervals.contains(6.0))
            missingDirWatcher.stop()
        }
    }

    @Test("Step 4 audit: same-appId lastRecId changes do not emit redundant .statusChanged")
    func sameAppIdRecIdDoesNotEmitRedundantStatusChanged() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let now = clock.now()

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 1, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "방1", subtitle: "", body: "김개발: 첫 알림"))
            }

            let watcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil)
            let statuses = LockedArray<WatcherStatus>()
            watcher.onEvent = { event in
                if case .statusChanged(let s) = event {
                    statuses.append(s)
                }
            }

            watcher.pollOnceForTesting(force: true)
            #expect(statuses.count == 1)

            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: now.addingTimeInterval(1), data: makeNotifPlist(title: "방2", subtitle: "", body: "김개발: 둘째 알림"))
            }
            watcher.pollOnceForTesting(force: true)
            #expect(statuses.count == 1)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 2))
        }
    }

    @Test("Cold start seeds recentNotifications up to 20 newest-first without emitting and prepends new arrivals")
    func recentNotificationsSeedAndPrepend() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let now = clock.now()

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                for recId in Int64(1)...25 {
                    insertTestRecord(
                        db,
                        recId: recId,
                        appId: 1,
                        deliveredDate: now.addingTimeInterval(Double(recId)),
                        data: makeNotifPlist(title: "방-\(recId)", subtitle: "", body: "김개발: 메시지 \(recId)")
                    )
                }
            }

            let watcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil)
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event {
                    emitted.append(contentsOf: batch)
                }
            }

            watcher.pollOnceForTesting(force: true)
            #expect(emitted.isEmpty)
            #expect(watcher.recentNotifications.count == 20)
            #expect(watcher.recentNotifications.first?.recId == 25)
            #expect(watcher.recentNotifications.last?.recId == 6)
            #expect(watcher.latestNotification?.recId == 25)

            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(
                    db,
                    recId: 26,
                    appId: 1,
                    deliveredDate: now.addingTimeInterval(26),
                    data: makeNotifPlist(title: "방-26", subtitle: "", body: "박리드: 실시간 26")
                )
                insertTestRecord(
                    db,
                    recId: 27,
                    appId: 1,
                    deliveredDate: now.addingTimeInterval(27),
                    data: makeNotifPlist(title: "방-27", subtitle: "", body: "이디자인: 실시간 27")
                )
            }

            watcher.pollOnceForTesting(force: true)
            #expect(emitted.count == 2)
            #expect(watcher.recentNotifications.count == 20)
            #expect(watcher.recentNotifications[0].recId == 27)
            #expect(watcher.recentNotifications[1].recId == 26)
            #expect(watcher.recentNotifications[2].recId == 25)
            #expect(watcher.recentNotifications.last?.recId == 8)
            #expect(watcher.latestNotification?.recId == 27)
        }
    }
}
