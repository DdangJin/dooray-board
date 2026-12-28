import Darwin
@testable import DoorayBoardAdapters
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

    @Test("Measure a real notification DB scan but not an unchanged signature")
    func scanMemory() throws {
        try withTempDirectory { dir in
            withTempSQLiteDB(at: dir.appendingPathComponent("db").path) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app VALUES (1, 'com.dooray.messenger');")
            }
            let log = dir.appendingPathComponent("scan.log")
            let logger = ConsoleLogger(filePath: log.path)
            let clock = FakeClock()
            let watcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock),
                                          logger: logger, callbackQueue: nil)
            watcher.pollOnceForTesting()
            watcher.pollOnceForTesting(force: false)
            logger.flush()
            let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            #expect(lines.filter { $0.contains("operation=notificationDB ") }.count == 1)
        }
    }

    @Test("A database-delivered photo matches its literal upload filename",
          arguments: ["", " ", "\t", "\u{00A0}"])
    func literalPhotoFilenameSurvivesWatcher(suffix: String) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { emitted.append(contentsOf: batch) }
            }
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 1, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "History", subtitle: "", body: "Old notification"))
            }
            watcher.pollOnceForTesting()
            try #require(emitted.isEmpty)

            clock.advance(by: 1)
            let filename = "a.png" + suffix
            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "Fixture", subtitle: "", body: "[사진] \(filename)"))
            }
            watcher.pollOnceForTesting()
            try #require(emitted.count == 1)
            let item = try #require(emitted.elements.first)
            let channelId = "12"
            let sentAt = clock.now().timeIntervalSince1970 * 1000
            func photo(_ id: String, named name: String) -> [String: Any] {
                ["channelId": channelId, "type": 4, "sentAt": sentAt,
                 "file": ["id": id, "fileName": name, "mimeType": "image/png"]]
            }
            let target = photo("81", named: filename)
            let lookalike = photo("82", named: suffix.isEmpty ? "a.png " : "a.png")
            let expected = "/messenger/v2/api/channel/12/file/81"
            #expect(MediaPreview.path(in: [lookalike, target], for: item, channelId: channelId) == expected)
            #expect(MediaPreview.path(in: [target], for: item, channelId: channelId) == expected)
            #expect(MediaPreview.path(in: [lookalike], for: item, channelId: channelId) == nil)
        }
    }

    @Test("Repeated fallback from the notification database keeps a late attachment exclusion")
    func lateAttachmentExclusionSurvivesWatcherHistory() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(mutedKeywords: ["[ad]"]))
            let scheduler = FakeScheduler(clock: clock)
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil, settingsStore: settings,
                apiHostProvider: { "api.example.invalid" }, accountGenerationProvider: { 1 }
            )
            let delivered = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { delivered.append(contentsOf: batch) }
            }
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app VALUES (1, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 1, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "Review room", subtitle: "", body: "Review"))
            }
            watcher.pollOnceForTesting()
            let eligible = try #require(watcher.latestNotification)
            clock.advance(by: 1)
            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "Build room", subtitle: "", body: "[사진]"))
            }
            watcher.pollOnceForTesting()
            try #require(delivered.count == 1)
            var enriched = try #require(delivered.elements.first)
            try #require(watcher.latestNotification?.id == enriched.id)
            try #require(watcher.latestNotification?.channelId == nil)
            enriched.channelId = "12" // Verified room on the engine copy, not written back to the watcher.
            let engine = BoardEngine(clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler)
            engine.show(enriched)
            try #require(engine.snapshot.isNotificationVisible(enriched))
            engine.markAllRead()
            try #require(!engine.snapshot.isNotificationVisible(enriched))
            engine.applyAttachment(
                notificationId: enriched.id, channelId: enriched.channelId,
                attachment: NotificationAttachment(title: "[ad] Renewal", text: nil, titleLink: nil, colorHex: nil)
            )

            for _ in 0..<3 {
                #expect(engine.recentHistory(fallbackCandidates: watcher.recentNotifications).map(\.id) == [eligible.id])
            }
            #expect(engine.replayNotification(id: enriched.id, fallbackCandidates: watcher.recentNotifications).isEmpty)
            engine.replayLatest(fallbackCandidates: watcher.recentNotifications)
            #expect(engine.snapshot.isNotificationVisible(eligible))
        }
    }

    @Test("Delivers a reused record ID written before the first poll after an in-place reset", arguments: [0.0, 1.0])
    func deliversReusedIDBeforeFirstPollAfterCursorReset(resetOffset: TimeInterval) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                for id in Int64(1)...30 {
                    insertTestRecord(db, recId: id, appId: 1, deliveredDate: clock.now(),
                                     data: makeNotifPlist(title: "History", subtitle: "", body: "Old notification"))
                }
            }
            let watcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil)
            let titles = LockedArray<String>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event {
                    for item in batch { titles.append(item.title) }
                }
            }
            watcher.pollOnceForTesting(force: true)
            try #require(watcher.currentStatus == .watching(appId: 1, lastRecId: 30))
            try #require(titles.isEmpty)

            // The retained history row is outside the recent 20. Only row 2 was replaced.
            clock.advance(by: resetOffset)
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "BEGIN; DELETE FROM record WHERE rec_id > 1;")
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "Fresh", subtitle: "", body: "New notification"))
                execSQLite(db, "COMMIT;")
            }
            watcher.pollOnceForTesting(force: true)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 2))
            #expect(titles.elements == ["Fresh"])

            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 3, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "Later", subtitle: "", body: "Next notification"))
            }
            watcher.pollOnceForTesting(force: true)
            watcher.pollOnceForTesting(force: true)
            #expect(titles.elements == ["Fresh", "Later"])

            // A second rewind at the same instant must not deliver the surviving row 2 again.
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "DELETE FROM record WHERE rec_id = 3;")
            }
            watcher.pollOnceForTesting(force: true)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 2))
            #expect(titles.elements == ["Fresh", "Later"])
        }
    }

    @Test("Delivers reused record IDs when an in-place reset meets or exceeds the old maximum", arguments: [false, true])
    func deliversReusedIDsAfterReset(growsPastCursor: Bool) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                for id: Int64 in [1, 30] {
                    insertTestRecord(db, recId: id, appId: 1, deliveredDate: clock.now(),
                                     data: makeNotifPlist(title: "History", subtitle: "", body: "Old notification"))
                }
            }
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let titles = LockedArray<String>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event {
                    titles.append(contentsOf: batch.map(\.title))
                }
            }
            watcher.pollOnceForTesting()
            try #require(watcher.currentStatus == .watching(appId: 1, lastRecId: 30))
            try #require(titles.isEmpty)

            let inode = StatSnapshot.capture(path: dbPath).inode
            clock.advance(by: 1)
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "BEGIN; DELETE FROM record WHERE rec_id > 1;")
                insertTestRecord(db, recId: 30, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "Fresh", subtitle: "", body: "New notification"))
                if growsPastCursor {
                    insertTestRecord(db, recId: 31, appId: 1, deliveredDate: clock.now(),
                                     data: makeNotifPlist(title: "Later", subtitle: "", body: "Next notification"))
                }
                execSQLite(db, "COMMIT;")
            }
            try #require(StatSnapshot.capture(path: dbPath).inode == inode)
            watcher.pollOnceForTesting()
            watcher.pollOnceForTesting()
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: growsPastCursor ? 31 : 30))
            #expect(titles.elements == (growsPastCursor ? ["Fresh", "Later"] : ["Fresh"]))
        }
    }

    @Test("A database replaced between stat and open delivers its new row only once")
    func replacementBetweenStatAndOpen() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let nextPath = dir.appendingPathComponent("db.next").path
            let clock = FakeClock()
            for (path, recId) in [(dbPath, Int64(10)), (nextPath, Int64(11))] {
                withTempSQLiteDB(at: path) { db in
                    execSQLite(db, schemaSQL)
                    execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: clock.now(),
                                     data: makeNotifPlist(title: "Fixture", subtitle: "", body: "Row \(recId)"))
                }
            }
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { emitted.append(contentsOf: batch) }
            }
            watcher.pollOnceForTesting()
            try #require(watcher.currentStatus == .watching(appId: 1, lastRecId: 10))
            let oldEpoch = try #require(watcher.latestNotification?.osDatabaseEpoch)
            try #require(emitted.isEmpty)

            let inode = StatSnapshot.capture(path: dbPath).inode
            watcher.pollOnceForTesting(afterSignatureCapture: {
                #expect(rename(nextPath, dbPath) == 0)
            })
            try #require(StatSnapshot.capture(path: dbPath).inode != inode)
            watcher.pollOnceForTesting(force: false)
            watcher.pollOnceForTesting()

            #expect(emitted.elements.map(\.recId) == [11])
            #expect(!emitted.elements.contains { $0.osDatabaseEpoch == oldEpoch })
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 11))
        }
    }

    @Test("A lower-ID replacement after clock rollback emits only rows newer than the last observed snapshot",
          arguments: [false, true])
    func replacementAfterClockRollback(observedRollback: Bool) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let nextPath = dir.appendingPathComponent("db.next").path
            let clock = FakeClock()
            let arrival = clock.now()
            let history = makeNotifPlist(title: "History", subtitle: "", body: "Retained notification")
            for path in [dbPath, nextPath] {
                withTempSQLiteDB(at: path) { db in
                    execSQLite(db, schemaSQL)
                    execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                }
            }
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let titles = LockedArray<String>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event {
                    titles.append(contentsOf: batch.map(\.title))
                }
            }
            withTempSQLiteDB(at: dbPath) { db in
                // Row 1 remains outside the 20 rows available for explicit recall.
                for id in Int64(1)...30 {
                    insertTestRecord(db, recId: id, appId: 1, deliveredDate: arrival, data: history)
                }
            }
            watcher.pollOnceForTesting()
            try #require(watcher.currentStatus == .watching(appId: 1, lastRecId: 30))
            try #require(titles.isEmpty)
            clock.advance(by: 60)
            watcher.pollOnceForTesting()

            clock.set(arrival)
            if observedRollback {
                watcher.pollOnceForTesting()
                try #require(titles.isEmpty)
            }
            withTempSQLiteDB(at: nextPath) { db in
                insertTestRecord(db, recId: 1, appId: 1, deliveredDate: arrival, data: history)
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: arrival,
                                 data: makeNotifPlist(title: "Fresh", subtitle: "", body: "New delivery"))
                insertTestRecord(db, recId: 3, appId: 1, deliveredDate: arrival.addingTimeInterval(-1),
                                 data: makeNotifPlist(title: "Older snapshot", subtitle: "", body: "Unseen history"))
            }
            let inode = StatSnapshot.capture(path: dbPath).inode
            try #require(rename(nextPath, dbPath) == 0)
            try #require(StatSnapshot.capture(path: dbPath).inode != inode)
            watcher.pollOnceForTesting()
            watcher.pollOnceForTesting()

            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 3))
            #expect(titles.elements == (observedRollback ? ["Fresh"] : []))
        }
    }

    @Test("A replacement snapshot does not replay an already delivered row", arguments: [false, true])
    func replacementRetainingDeliveredRow(retainsRow: Bool) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let nextPath = dir.appendingPathComponent("db.next").path
            let clock = FakeClock()
            for path in [dbPath, nextPath] {
                withTempSQLiteDB(at: path) { db in
                    execSQLite(db, schemaSQL)
                    execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                }
            }
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { emitted.append(contentsOf: batch) }
            }
            watcher.pollOnceForTesting()
            try #require(emitted.isEmpty)

            clock.advance(by: 1)
            let delivered = clock.now()
            let row = makeNotifPlist(title: "Fixture", subtitle: "", body: "Row 10")
            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 10, appId: 1, deliveredDate: delivered, data: row)
            }
            watcher.pollOnceForTesting()
            try #require(emitted.elements.map(\.recId) == [10])
            emitted.removeAll()

            clock.advance(by: 1)
            withTempSQLiteDB(at: nextPath) { db in
                if retainsRow {
                    insertTestRecord(db, recId: 10, appId: 1, deliveredDate: delivered, data: row)
                }
                insertTestRecord(db, recId: 11, appId: 1, deliveredDate: clock.now(),
                                 data: makeNotifPlist(title: "Fixture", subtitle: "", body: "Row 11"))
            }
            try #require(rename(nextPath, dbPath) == 0)
            watcher.pollOnceForTesting()
            watcher.pollOnceForTesting()

            #expect(emitted.elements.map(\.recId) == [11])
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 11))
        }
    }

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

    @Test("Resolving a replaced or missing registration in the same database resets the cursor and recent history")
    func sameDatabaseRegistrationChanges() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let now = clock.now()
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 10, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "이전 등록", subtitle: "", body: "과거 메시지"))
            }
            let watcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil)
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event {
                    emitted.append(contentsOf: batch)
                }
            }
            watcher.pollOnceForTesting()
            #expect(emitted.isEmpty)
            #expect(watcher.latestNotification?.recId == 10)

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "UPDATE app SET app_id = 9 WHERE app_id = 1;")
                insertTestRecord(db, recId: 2, appId: 9, deliveredDate: now, data: makeNotifPlist(title: "교체된 등록", subtitle: "", body: "새 메시지"))
            }
            watcher.pollOnceForTesting(force: false)
            #expect(watcher.currentStatus == .watching(appId: 9, lastRecId: 2))
            #expect(watcher.recentNotifications.map(\.title) == ["교체된 등록"])
            watcher.pollOnceForTesting()
            #expect(emitted.elements.map(\.title) == ["교체된 등록"])

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "DELETE FROM app WHERE app_id = 9; DELETE FROM record WHERE rec_id = 2;")
            }
            watcher.pollOnceForTesting(force: false)
            #expect(watcher.currentStatus == .appNotFound)
            #expect(watcher.latestNotification == nil)
            #expect(watcher.recentNotifications.isEmpty)

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (9, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 2, appId: 9, deliveredDate: now, data: makeNotifPlist(title: "다시 등록", subtitle: "", body: "재등록 후 메시지"))
            }
            watcher.pollOnceForTesting(force: false)
            watcher.pollOnceForTesting()
            #expect(watcher.currentStatus == .watching(appId: 9, lastRecId: 2))
            #expect(watcher.latestNotification?.title == "다시 등록")
            #expect(watcher.recentNotifications.map(\.title) == ["다시 등록"])
            let notifications = emitted.elements
            try #require(notifications.map(\.title) == ["교체된 등록", "다시 등록"])
            #expect(!notifications[0].hasSameDeliveryIdentity(as: notifications[1]))
        }
    }

    @Test("Permission denied sets .permissionDenied(rc:) without bypassing TCC and delivers a recovered burst in pages")
    func permissionDeniedAndPagedBurst() throws {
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

            // Restore read access and verify recovery and delivery of both pages.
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
            #expect(emittedBatches.elements.map { $0.map(\.recId) } == [Array(Int64(1)...20), Array(Int64(21)...25)])
            #expect(emittedBatches.last?.last?.sender == "김개발")
            watcher.pollOnceForTesting()
            #expect(emittedBatches.count == 2)
        }
    }

    @Test("Preserves the earliest mention, skips corrupt rows, and defers rows above the poll's initial upper bound")
    func pagesThroughInitialUpperBound() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let now = clock.now()
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(mentionKeywords: ["@테스트"]))
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock),
                callbackQueue: nil, settingsStore: settings
            )
            let emittedBatches = LockedArray<[DoorayNotification]>()
            watcher.onEvent = { event in
                guard case .notifications(let batch) = event else { return }
                emittedBatches.append(batch)
                if batch.first?.recId == 1 {
                    withTempSQLiteDB(at: dbPath) { db in
                        insertTestRecord(db, recId: 41, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "다음 조회", subtitle: "", body: "조회 중 도착"))
                    }
                }
            }
            watcher.pollOnceForTesting()
            withTempSQLiteDB(at: dbPath) { db in
                for recId in Int64(1)...40 {
                    let body = recId == 1 ? "@테스트 확인 요청" : "메시지 \(recId)"
                    let data = recId == 20 ? Data("invalid-plist".utf8) : makeNotifPlist(title: "순서 확인", subtitle: "", body: body)
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: now, data: data)
                }
            }

            watcher.pollOnceForTesting(force: false)
            let firstPoll = [Array(Int64(1)...19), Array(Int64(21)...40)]
            #expect(emittedBatches.elements.map { $0.map(\.recId) } == firstPoll)
            #expect(emittedBatches.elements.first?.first?.priority == .mention)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 40))
            #expect(watcher.recentNotifications.map(\.recId) == Array((Int64(21)...40).reversed()))

            watcher.pollOnceForTesting(force: false)
            watcher.pollOnceForTesting()
            #expect(emittedBatches.elements.map { $0.map(\.recId) } == firstPoll + [[41]])
            #expect(watcher.latestNotification?.recId == 41)
        }
    }

    @Test("A rewind between pages does not skip reused IDs or replay a retained row", arguments: [false, true])
    func recoversFromRewindBetweenPages(reusesCheckpoint: Bool) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let now = clock.now()
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock),
                callbackQueue: nil
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                guard case .notifications(let batch) = event else { return }
                let isFirstPage = emitted.elements.isEmpty
                emitted.append(contentsOf: batch)
                if isFirstPage {
                    withTempSQLiteDB(at: dbPath) { db in
                        execSQLite(db, "BEGIN; DELETE FROM record WHERE rec_id BETWEEN 2 AND 20;")
                        for id in Int64(2)...Int64(reusesCheckpoint ? 20 : 19) {
                            insertTestRecord(
                                db, recId: id, appId: 1, deliveredDate: now,
                                data: makeNotifPlist(title: "Replacement \(id)", subtitle: "", body: "New message")
                            )
                        }
                        execSQLite(db, "COMMIT;")
                    }
                }
            }
            watcher.pollOnceForTesting(force: false)
            withTempSQLiteDB(at: dbPath) { db in
                for id in Int64(1)...40 {
                    insertTestRecord(
                        db, recId: id, appId: 1, deliveredDate: now,
                        data: makeNotifPlist(title: "Original \(id)", subtitle: "", body: "Original message")
                    )
                }
            }

            watcher.pollOnceForTesting(force: false)
            watcher.pollOnceForTesting(force: false)
            watcher.pollOnceForTesting(force: false)

            let original = (1...20).map { "Original \($0)" }
            let replacements = (2...(reusesCheckpoint ? 20 : 19)).map { "Replacement \($0)" }
            let tail = (21...40).map { "Original \($0)" }
            #expect(emitted.elements.map(\.title) == original + replacements + tail)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 40))
        }
    }

    @Test("A failed page resumes after the last delivered page once the query recovers")
    func resumesAfterFailedPage() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let now = clock.now()
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            let watcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil)
            let emitted = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                guard case .notifications(let batch) = event else { return }
                emitted.append(contentsOf: batch)
                if batch.first?.recId == 1 {
                    withTempSQLiteDB(at: dbPath) { db in
                        execSQLite(db, "ALTER TABLE record RENAME TO backup_record;")
                    }
                }
            }
            watcher.pollOnceForTesting()
            withTempSQLiteDB(at: dbPath) { db in
                for recId in Int64(1)...21 {
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: now, data: makeNotifPlist(title: "조회 복구", subtitle: "", body: "메시지 \(recId)"))
                }
            }
            watcher.pollOnceForTesting()
            #expect(emitted.elements.map(\.recId) == Array(Int64(1)...20))
            #expect(!watcher.currentStatus.isHealthy)
            #expect(watcher.latestNotification?.recId == 20)

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "ALTER TABLE backup_record RENAME TO record;")
            }
            watcher.pollOnceForTesting(force: false)
            #expect(emitted.elements.map(\.recId) == Array(Int64(1)...21))
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 21))
        }
    }

    @Test("The fallback timer detects revoked read access without a file signature change")
    func detectsRevokedReadAccessWithoutStatChange() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: clock,
                retryUptime: { clock.now().timeIntervalSinceReferenceDate },
                scheduler: scheduler,
                callbackQueue: nil
            )
            let statuses = LockedArray<WatcherStatus>()
            watcher.onEvent = { event in
                if case .statusChanged(let status) = event { statuses.append(status) }
            }
            watcher.setLowPowerMode(false)
            watcher.start()
            watcher.syncForTesting()
            defer { watcher.stop() }
            let healthy = WatcherStatus.watching(appId: 1, lastRecId: 0)
            let denied = WatcherStatus.permissionDenied(rc: SQLITE_CANTOPEN)
            try #require(watcher.currentStatus == healthy)

            let dbSnapshot = StatSnapshot.capture(path: dbPath)
            let walSnapshot = StatSnapshot.capture(path: dbPath + "-wal")
            try #require(chmod(dbPath, 0o000) == 0)
            defer { _ = chmod(dbPath, 0o600) }
            try #require(access(dbPath, R_OK) != 0)
            try #require(StatSnapshot.capture(path: dbPath) == dbSnapshot)
            try #require(StatSnapshot.capture(path: dbPath + "-wal") == walSnapshot)

            scheduler.advance(by: 15, drain: watcher.syncForTesting)
            #expect(watcher.currentStatus == denied)
            #expect(statuses.elements == [healthy, denied])

            try #require(chmod(dbPath, 0o600) == 0)
            scheduler.advance(by: 3, drain: watcher.syncForTesting)
            #expect(watcher.currentStatus == healthy)
            #expect(statuses.elements == [healthy, denied, healthy])
        }
    }

    @Test("An awake watcher automatically recovers within three seconds of permission being restored")
    func r4PermissionRecoveryDeadline() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }

            try #require(chmod(dbPath, 0o000) == 0)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: clock,
                retryUptime: { clock.now().timeIntervalSinceReferenceDate },
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.setLowPowerMode(false)
            watcher.setDisplaySleeping(false)
            watcher.start()
            watcher.syncForTesting()
            defer { watcher.stop() }
            try #require(watcher.currentStatus == .permissionDenied(rc: SQLITE_CANTOPEN))

            // Only the DB file's permissions change; no directory entries or WAL are written.
            scheduler.advance(by: 0.25, drain: watcher.syncForTesting)
            try #require(chmod(dbPath, 0o600) == 0)
            scheduler.advance(by: 3, drain: watcher.syncForTesting)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 0))
            scheduler.advance(by: 0.75, drain: watcher.syncForTesting)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 0))

            try #require(chmod(dbPath, 0o000) == 0)
            watcher.pollOnceForTesting(force: true)
            scheduler.advance(by: 3.25, drain: watcher.syncForTesting)
            try #require(watcher.currentStatus == .permissionDenied(rc: SQLITE_CANTOPEN))

            // A failed retry re-arms for another three seconds, even if power mode changes.
            try #require(chmod(dbPath, 0o600) == 0)
            watcher.setLowPowerMode(true)
            watcher.syncForTesting()
            scheduler.advance(by: 2.75, drain: watcher.syncForTesting)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 0))
        }
    }

    @Test("Permission recovery follows elapsed time when the wall clock rolls back")
    func permissionRecoveryAfterClockRollback() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            try #require(chmod(dbPath, 0o000) == 0)
            let wallClock = FakeClock()
            let timerClock = FakeClock()
            let scheduler = FakeScheduler(clock: timerClock)
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: wallClock,
                retryUptime: { timerClock.now().timeIntervalSinceReferenceDate },
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.start()
            watcher.syncForTesting()
            defer { watcher.stop() }
            let denied = WatcherStatus.permissionDenied(rc: SQLITE_CANTOPEN)
            try #require(watcher.currentStatus == denied)

            scheduler.advance(by: 0.25, drain: watcher.syncForTesting)
            wallClock.set(wallClock.now().addingTimeInterval(-3_600))
            try #require(chmod(dbPath, 0o600) == 0)
            scheduler.advance(by: 2.5, drain: watcher.syncForTesting)
            #expect(watcher.currentStatus == denied)
            scheduler.advance(by: 0.25, drain: watcher.syncForTesting)
            #expect(watcher.currentStatus == .watching(appId: 1, lastRecId: 0))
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
                retryUptime: { clock.now().timeIntervalSinceReferenceDate },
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

            let logger = StubLogger()
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: scheduler, logger: logger, callbackQueue: nil
            )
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
            #expect(logger.messages.filter { $0.contains("event=status ") } == [
                "[watcher] level=info event=status state=watching",
            ])
        }
    }

    @Test("Startup history replays without borrowing the active tenant's destination",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func startupHistoryReplaysWithoutBorrowingActiveTenant(displayMode: DisplayMode) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let title = "Shared room"
            let body = "[사진] example.png"
            let data = makeNotifPlist(title: title, subtitle: "", body: body)

            // A's row remains in the local database after Messenger switches to B.
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
                insertTestRecord(db, recId: 1, appId: 1, deliveredDate: clock.now(), data: data)
            }
            let config = dir.appendingPathComponent("config.json")
            try """
            {"currentTenantId":"b","tenantDomains":[{"id":"a","domain":"alpha.dooray.com"},{"id":"b","domain":"beta.dooray.com"}]}
            """.write(to: config, atomically: true, encoding: .utf8)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: displayMode, cachedTitleToChannelId: [title: "42"], doorayMemberId: "700"
            ))
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { resolver.apiHost }
            )
            let live = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { live.append(contentsOf: batch) }
            }
            watcher.pollOnceForTesting()
            #expect(live.isEmpty)
            let historical = try #require(watcher.latestNotification)
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                deepLinkResolver: resolver
            )
            // Both the menu activation and replay consume the watcher's real startup history.
            let menu = engine.recentHistory(fallbackCandidates: watcher.recentNotifications)
            #expect(menu.map(\.id) == [historical.id])
            #expect(engine.activateNotification(notificationId: historical.id) == [.executeActivation(.activateMessenger)])
            let replay = engine.replayNotification(id: historical.id, fallbackCandidates: watcher.recentNotifications)
            #expect(!replay.contains {
                if case .requestAttachmentEnrichment = $0 { return true }
                return false
            })
            let visibleID: UUID
            if displayMode == .banner {
                #expect(replay.contains {
                    if case .showBanner(let item) = $0 { return item.id == historical.id && item.channelId == nil }
                    return false
                })
                visibleID = historical.id
            } else {
                visibleID = try #require(engine.snapshot.cards.first?.id)
                #expect(engine.snapshot.isNotificationVisible(historical))
            }
            #expect(!engine.cardRoomOpening(cardId: visibleID).click)
            let messengerActivation: BoardEffect = displayMode == .banner
                ? .executeBannerActivation(.activateMessenger, notificationId: historical.id)
                : .executeActivation(.activateMessenger)
            #expect(engine.activateCard(cardId: visibleID).contains(messengerActivation))

            // A matching authenticated copy in B is not evidence about the startup row.
            var server = DoorayNotification(
                recId: 0, title: title, subtitle: nil, body: body, deliveredDate: clock.now(),
                isTest: false, channelId: "42", channelSeq: 9
            )
            server.tenantHost = resolver.apiHost
            #expect(!historical.matchesDelivery(of: server))
            let correlationEngine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                deepLinkResolver: resolver
            )
            let separate = correlationEngine.recentHistory(fallbackCandidates: watcher.recentNotifications + [server])
            #expect(Set(separate.map(\.id)) == [historical.id, server.id])

            // A later SQLite insertion still retains normal scoped delivery and routing.
            clock.advance(by: 1)
            withTempSQLiteDB(at: dbPath) { db in
                insertTestRecord(db, recId: 2, appId: 1, deliveredDate: clock.now(), data: data)
            }
            watcher.pollOnceForTesting()
            try #require(live.count == 1)
            let fresh = try #require(live.elements.first)
            #expect(fresh.tenantHost == "beta.dooray.com")
            #expect(fresh.tenantDiscriminator != nil)
            #expect(!historical.isSameBannerConversation(as: fresh))
            #expect(engine.show(fresh, bypassFilter: false).contains {
                if case .requestAttachmentEnrichment(let item, "42") = $0 { return item.id == fresh.id }
                return false
            })
            let url = try #require(resolver.buildChannelURL(channelId: "42", memberId: "700"))
            let freshActivation: BoardEffect = displayMode == .banner
                ? .executeBannerActivation(.openDeepLink(url), notificationId: fresh.id)
                : .executeActivation(.openDeepLink(url))
            #expect(engine.activateNotification(notificationId: fresh.id).contains(freshActivation))
            #expect(engine.activateNotification(notificationId: historical.id).contains(messengerActivation))
        }
    }

    @Test("A same-host profile switch leaves notifications through the scan boundary unscoped")
    func pendingDeliveryAcrossObservedProfileChange() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let generation = LockedBox(UInt64(0))
            let host = "shared.example"
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil,
                apiHostProvider: { host }, accountGenerationProvider: { generation.value }
            )
            let deliveries = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { deliveries.append(contentsOf: batch) }
            }
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            watcher.pollOnceForTesting()
            func insert(_ recId: Int64) {
                clock.advance(by: 1)
                withTempSQLiteDB(at: dbPath) { db in
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: clock.now(),
                                     data: makeNotifPlist(title: "Shared room", subtitle: "", body: "Message \(recId)"))
                }
            }

            insert(1)
            watcher.pollOnceForTesting()
            insert(2)
            generation.value += 1
            watcher.pollOnceForTesting()
            insert(3)
            watcher.pollOnceForTesting()

            let items = deliveries.elements
            try #require(items.map(\.recId) == [1, 2, 3])
            #expect(items.map(\.tenantHost) == [host, nil, host])
            #expect(items.map(\.roomReadAccountGeneration) == [0, nil, 1])
            #expect(items.map(\.hasUnverifiedTenantOrigin) == [false, true, false])
        }
    }

    @Test("An origin switch before the SQLite high-water read leaves those rows local-only",
          arguments: [false, true])
    func pendingDeliveryAcrossInScanOriginChange(changesHost: Bool) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let firstHost = "alpha.example"
            let nextHost = changesHost ? "beta.example" : firstHost
            let host = LockedBox(firstHost)
            let generation = LockedBox(UInt64(0))
            let switchOnSample = LockedBox(false)
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil,
                apiHostProvider: { host.value },
                accountGenerationProvider: {
                    let sampled = generation.value
                    if switchOnSample.withLock({ pending in
                        let shouldSwitch = pending
                        pending = false
                        return shouldSwitch
                    }) {
                        host.value = nextHost
                        generation.value = 1
                        // Commit a new-profile row after the old origin fields have been sampled.
                        withTempSQLiteDB(at: dbPath) { db in
                            insertTestRecord(db, recId: 2, appId: 1, deliveredDate: clock.now(),
                                             data: makeNotifPlist(title: "Shared room", subtitle: "", body: "During switch"))
                        }
                    }
                    return sampled
                }
            )
            let deliveries = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { deliveries.append(contentsOf: batch) }
            }

            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            watcher.pollOnceForTesting()
            func insert(_ recId: Int64) {
                withTempSQLiteDB(at: dbPath) { db in
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: clock.now(),
                                     data: makeNotifPlist(title: "Shared room", subtitle: "", body: "Message \(recId)"))
                }
            }

            insert(1)
            watcher.pollOnceForTesting()
            switchOnSample.value = true
            watcher.pollOnceForTesting()
            insert(3)
            watcher.pollOnceForTesting()

            let items = deliveries.elements
            try #require(items.map(\.recId) == [1, 2, 3])
            #expect(items.map(\.tenantHost) == [firstHost, nil, nextHost])
            #expect(items.map(\.tenantDiscriminator) == [
                DoorayDeepLinkResolver.tenantDiscriminator(for: firstHost), nil,
                DoorayDeepLinkResolver.tenantDiscriminator(for: nextHost),
            ])
            #expect(items.map(\.roomReadAccountGeneration) == [0, nil, 1])
            #expect(items.map(\.hasUnverifiedTenantOrigin) == [false, true, false])
        }
    }

    @Test("Pending OS notifications keep local history without borrowing a newly observed tenant",
          arguments: [true, false])
    func pendingDeliveryAcrossObservedTenantChange(changesHost: Bool) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let config = dir.appendingPathComponent("config.json")
            let log = dir.appendingPathComponent("log.log")
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let alpha = "alpha.dooray.com"
            let activeHost = changesHost ? "beta.dooray.com" : alpha
            let title = "Shared room"
            let body = "[사진] example.png"

            func selectTenant(_ id: String, secondHost: String) throws {
                try """
                {"currentTenantId":"\(id)","tenantDomains":[{"id":"a","domain":"\(alpha)"},{"id":"b","domain":"\(secondHost)"}]}
                """.write(to: config, atomically: true, encoding: .utf8)
            }
            try selectTenant("a", secondHost: activeHost)
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: .dedicatedBoard, doorayMemberId: "700"
            ))
            try Data().write(to: log)
            let readSync = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                settingsStore: settings, callbackQueue: nil, apiHostProvider: { resolver.apiHost },
                accountScopeProvider: { _ in .init(generation: 0) }
            )
            readSync.seedForTesting()
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { resolver.apiHost }, accountGenerationProvider: { 0 }
            )
            let deliveries = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { deliveries.append(contentsOf: batch) }
            }
            watcher.pollOnceForTesting(force: false)
            try #require(watcher.currentStatus == .watching(appId: 1, lastRecId: 0))

            func append(_ recId: Int64) {
                clock.advance(by: 1)
                withTempSQLiteDB(at: dbPath) { db in
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: clock.now(),
                                     data: makeNotifPlist(title: title, subtitle: "", body: body))
                }
            }
            // The SQLite commit precedes the config change; the watcher observes both on its next poll.
            append(1)
            try selectTenant(changesHost ? "b" : "a", secondHost: activeHost)
            try #require(resolver.apiHost == activeHost)
            // The log watcher independently establishes a valid current-tenant mapping.
            readSync.readIncrementalForTesting()
            try Data("[info] 노티 :: {\"channelId\":\"42\",\"title\":\"Shared room\"}\n".utf8).write(to: log)
            readSync.readIncrementalForTesting()
            try #require(readSync.lookupChannelId(forTitle: title) == "42")
            watcher.pollOnceForTesting(force: false)
            try #require(deliveries.count == 1)
            let pending = try #require(deliveries.elements.first)
            #expect(pending.recId == 1)
            #expect(pending.tenantHost == (changesHost ? nil : activeHost))
            #expect((pending.tenantDiscriminator == nil) == changesHost)
            #expect(watcher.recentNotifications.map(\.id) == [pending.id])

            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                deepLinkResolver: resolver, readSyncWatcher: readSync
            )
            let url = try #require(resolver.buildChannelURL(channelId: "42", memberId: "700"))
            func verify(_ row: DoorayNotification, sequence: Int64) -> [BoardEffect] {
                let initial = engine.showBatch([row], bypassFilter: false)
                #expect(!initial.contains { if case .requestAttachmentEnrichment = $0 { return true }; return false })
                #expect(engine.activateNotification(notificationId: row.id).contains(
                    .executeActivation(row.hasUnverifiedTenantOrigin ? .activateMessenger : .openDeepLink(url))
                ))
                var result = DoorayNotification(
                    recId: 0, title: title, subtitle: nil, body: body, deliveredDate: row.deliveredDate,
                    isTest: false, channelId: "42", channelSeq: sequence
                )
                result.tenantHost = activeHost
                result.roomReadAccountGeneration = 0
                return engine.correlateReply(result, with: row.id)
            }
            let effects = verify(pending, sequence: 9)
            #expect(effects.contains {
                if case .requestAttachmentEnrichment(let item, "42") = $0 { return item.id == pending.id }
                return false
            } == !changesHost)
            #expect(engine.activateNotification(notificationId: pending.id).contains(
                .executeActivation(changesHost ? .activateMessenger : .openDeepLink(url))
            ))
            var server = DoorayNotification(
                recId: 0, title: title, subtitle: nil, body: body, deliveredDate: clock.now(),
                isTest: false, channelId: "42", channelSeq: 9
            )
            server.tenantHost = activeHost
            server.roomReadAccountGeneration = 0
            #expect(pending.matchesDelivery(of: server) == !changesHost)

            append(2)
            watcher.pollOnceForTesting(force: false)
            let fresh = try #require(deliveries.elements.last)
            #expect(fresh.recId == 2)
            #expect(fresh.tenantHost == activeHost)
            #expect(fresh.tenantDiscriminator != nil)
            #expect(fresh.matchesDelivery(of: server))
            #expect(verify(fresh, sequence: 10).contains {
                if case .requestAttachmentEnrichment(let item, "42") = $0 { return item.id == fresh.id }
                return false
            })
            #expect(engine.activateNotification(notificationId: fresh.id).contains(.executeActivation(.openDeepLink(url))))

            if changesHost {
                // A config change observed on a quiet poll still establishes the next tenant's boundary.
                try selectTenant("a", secondHost: activeHost)
                watcher.pollOnceForTesting(force: false)
                append(3)
                watcher.pollOnceForTesting(force: false)
                #expect(deliveries.elements.last?.tenantHost == alpha)
            }
            watcher.pollOnceForTesting(force: false)
            #expect(deliveries.elements.map(\.recId) == (changesHost ? [1, 2, 3] : [1, 2]))
        }
    }

    @Test("A live OS alert captured without a tenant cannot open a matching room after a tenant is resolved",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func liveDeliveryCapturedWithoutTenant(displayMode: DisplayMode) throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let config = dir.appendingPathComponent("config.json")
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let title = "Shared room"
            let body = "[사진] example.png"
            let data = makeNotifPlist(title: title, subtitle: "", body: body)
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }
            try """
            {"currentTenantId":"a","tenantDomains":[{"id":"b","domain":"beta.dooray.com"}]}
            """.write(to: config, atomically: true, encoding: .utf8)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            try #require(resolver.apiHost == nil)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: displayMode, cachedTitleToChannelId: [title: "42"], doorayMemberId: "700"
            ))
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                deepLinkResolver: resolver
            )
            let watcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { resolver.apiHost }
            )
            let deliveries = LockedArray<DoorayNotification>()
            watcher.onEvent = { event in
                if case .notifications(let batch) = event { deliveries.append(contentsOf: batch) }
            }
            watcher.pollOnceForTesting()
            func append(_ recId: Int64) {
                clock.advance(by: 1)
                withTempSQLiteDB(at: dbPath) { db in
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: clock.now(), data: data)
                }
                watcher.pollOnceForTesting()
            }
            append(1)
            try #require(deliveries.count == 1)
            let unknown = try #require(watcher.latestNotification)

            try """
            {"currentTenantId":"b","tenantDomains":[{"id":"b","domain":"beta.dooray.com"}]}
            """.write(to: config, atomically: true, encoding: .utf8)
            let url = try #require(resolver.buildChannelURL(channelId: "42", memberId: "700"))

            let messengerActivation: BoardEffect = displayMode == .banner
                ? .executeBannerActivation(.activateMessenger, notificationId: unknown.id)
                : .executeActivation(.activateMessenger)
            #expect(engine.activateNotification(
                notificationId: unknown.id, fallbackCandidates: watcher.recentNotifications
            ) == [.executeActivation(.activateMessenger)])
            let effects = engine.showBatch(deliveries.elements, bypassFilter: false)
            #expect(!effects.contains {
                if case .requestAttachmentEnrichment = $0 { return true }
                return false
            })
            let visibleID: UUID
            if displayMode == .banner {
                #expect(effects.contains {
                    if case .showBanner(let item) = $0 { return item.id == unknown.id && item.channelId == nil }
                    return false
                })
                visibleID = unknown.id
            } else {
                visibleID = try #require(engine.snapshot.cards.first?.id)
                #expect(engine.snapshot.isNotificationVisible(unknown))
                _ = engine.snoozeCard(cardId: visibleID, duration: 60)
                #expect(!engine.snapshot.isNotificationVisible(unknown))
                _ = engine.wakeAllSnoozedCards()
                #expect(engine.snapshot.isNotificationVisible(unknown))
            }
            #expect(engine.roomMuteTarget(for: unknown) == nil)
            #expect(!engine.cardRoomOpening(cardId: visibleID).click)
            #expect(engine.activateNotification(notificationId: unknown.id).contains(messengerActivation))

            // Dismissal and replay stay local even after the matching room becomes available.
            _ = engine.dismissCard(cardId: visibleID)
            #expect(!engine.snapshot.isNotificationVisible(unknown))
            _ = engine.replayNotification(id: unknown.id, fallbackCandidates: watcher.recentNotifications)
            #expect(engine.activateNotification(notificationId: unknown.id).contains(messengerActivation))

            watcher.pollOnceForTesting()
            append(2)
            let fresh = try #require(deliveries.elements.last)
            #expect(fresh.recId == 2)
            #expect(fresh.tenantHost == "beta.dooray.com")
            let freshEffects = engine.showBatch([fresh], bypassFilter: false)
            #expect(freshEffects.contains {
                if case .requestAttachmentEnrichment(let item, "42") = $0 { return item.id == fresh.id }
                return false
            })
            let freshActivation: BoardEffect = displayMode == .banner
                ? .executeBannerActivation(.openDeepLink(url), notificationId: fresh.id)
                : .executeActivation(.openDeepLink(url))
            #expect(engine.activateNotification(notificationId: fresh.id).contains(freshActivation))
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
