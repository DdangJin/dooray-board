import Darwin
@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("DoorayLogWatcher Parity")
struct DoorayLogWatcherTests {
    private func append(_ text: String, to path: String) throws {
        try appendData(Data(text.utf8), to: path)
    }

    private func appendData(_ data: Data, to path: String) throws {
        let fh = try #require(FileHandle(forWritingAtPath: path))
        defer { try? fh.close() }
        try fh.seekToEnd()
        try fh.write(contentsOf: data)
    }

    @Test("The current watcher proves the legacy log works, independently of the server")
    func legacyReadSyncStatus() throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("messenger.log")
            let diagnostics = dir.appendingPathComponent("board.log")
            let fixture = "[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n"
            try Data(fixture.utf8).write(to: log)
            let logger = StubLogger()
            logger.log("app", "started", fields: ["pid": .number(123)])
            let clock = FakeClock()
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: FakeScheduler(clock: clock),
                logger: logger, callbackQueue: nil
            )
            defer { watcher.stop() }
            watcher.setLowPowerMode(true)
            watcher.start()
            watcher.syncForTesting()

            func status() throws -> ReadSyncSource {
                try Data(logger.messages.map { "[2026-01-01T00:00:00.000Z] \($0)\n" }.joined().utf8).write(to: diagnostics)
                let run = ConsoleLogger.currentRun(at: diagnostics.path, runningPIDs: [123], launchedAt: Date(timeIntervalSince1970: 0))
                return run.readSyncSource(isRunning: true, messengerLogPath: log.path)
            }

            #expect(try status() == .stopped)
            try append("[info] TenantDataStore.data :: Set\n\"201\" -> \"202\"\n", to: log.path)
            watcher.readIncrementalForTesting()
            try #require(logger.messages.contains { $0.contains("event=channelOpened") })
            #expect(try status() == .messengerLog)

            // A replacement can use the same pathname but carry no live evidence yet.
            try FileManager.default.moveItem(at: log, to: dir.appendingPathComponent("rotated.log"))
            try Data().write(to: log)
            #expect(try status() == .stopped)
            watcher.readIncrementalForTesting()
            #expect(try status() == .stopped)
            try append(fixture, to: log.path)
            watcher.readIncrementalForTesting()
            #expect(try status() == .messengerLog)

            if geteuid() != 0 {
                try #require(chmod(log.path, 0) == 0)
                #expect(try status() == .stopped)
                try #require(chmod(log.path, 0o600) == 0)
                #expect(try status() == .messengerLog)
            }
            try FileManager.default.removeItem(at: log)
            try #require(mkfifo(log.path, 0o600) == 0)
            #expect(try status() == .stopped)
            watcher.stop()
            watcher.start()
            watcher.syncForTesting()
            #expect(!watcher.isUsingKqueueModeForTesting)
            try FileManager.default.removeItem(at: log)
            try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
            #expect(try status() == .stopped)
            try FileManager.default.removeItem(at: log)
            #expect(try status() == .stopped)
        }
    }

    @Test(arguments: [false, true])
    func clockRollbackDoesNotSuppressFreshArrivals(allRead: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings,
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.seedForTesting()
            try append("[info] 노티 :: {\"channelId\":\"201\",\"title\":\"Room\"}\n", to: log.path)
            let readLine = allRead
                ? "[info] CountStore.data :: Set\n1 -> 0\n"
                : "[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n"
            try append(readLine, to: log.path)
            watcher.readIncrementalForTesting()
            if allRead { scheduler.advance(by: 1.2, drain: watcher.syncForTesting) }

            func arrival(_ recId: Int64, _ body: String) -> DoorayNotification {
                DoorayNotification(recId: recId, title: "Room", subtitle: nil, body: body,
                                   deliveredDate: clock.now(), isTest: false)
            }

            engine.show(arrival(1, "Already read, arrived late"))
            #expect(engine.snapshot.cards.isEmpty)

            clock.advance(by: -3_600)
            let fresh = arrival(2, "Unread after rollback")
            engine.show(fresh)
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [fresh.id])

            // Current-clock receipts still suppress genuinely late deliveries, but
            // do not inherit the upper bound from the previous clock.
            clock.advance(by: 5)
            let newReadLine = allRead ? readLine : "[info] CountStore.data :: Set\n2 -> 1\n"
            try append(newReadLine, to: log.path)
            watcher.readIncrementalForTesting()
            if allRead { scheduler.advance(by: 1.2, drain: watcher.syncForTesting) }
            engine.show(arrival(3, "Already read on the current clock"))
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [fresh.id])

            clock.advance(by: 5)
            let newer = arrival(4, "Unread after the new receipt")
            engine.show(newer)
            #expect(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == [fresh.id, newer.id])
        }
    }

    enum LateRoomReadEvidence {
        case localLog, rolledBackLog, newerSequence, confirmedSequenceAfterRollback, serverCutoffOnly
    }

    @Test(arguments: [LateRoomReadEvidence.localLog, .rolledBackLog, .newerSequence,
                      .confirmedSequenceAfterRollback, .serverCutoffOnly])
    func lateOrdinaryCorrelationUsesTheOwningRoomsReadEvidence(evidence: LateRoomReadEvidence) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let host = "fixture.dooray.com"
            let channel = "201"
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil, apiHostProvider: { host },
                accountScopeProvider: { _ in .init(generation: 1) }
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            let logReads = LockedArray<String>()
            watcher.onEvent = { event in
                guard case .channelRead(let id, let titles, let observedAt, let tenantHost, let generation, _) = event else { return }
                engine.markObservedChannelRead(channelId: id, knownTitles: titles, observedAt: observedAt,
                                               tenantHost: tenantHost, accountGeneration: generation)
                logReads.append(id)
            }
            watcher.seedForTesting()

            func delivery(_ recId: Int64, generation: UInt64 = 1, tenant: String = host) -> DoorayNotification {
                var item = DoorayNotification(recId: recId, title: "Shared", subtitle: nil, body: "Message \(recId)",
                                              deliveredDate: clock.now(), isTest: false)
                item.tenantHost = tenant
                item.roomReadAccountGeneration = generation
                return item
            }
            func correlate(_ delivery: DoorayNotification, in room: String = channel, generation: UInt64 = 1, seq: Int64 = 5) {
                var match = DoorayNotification(recId: 0, title: delivery.title, subtitle: nil, body: delivery.body,
                                               deliveredDate: delivery.deliveredDate.addingTimeInterval(-10), isTest: false,
                                               channelId: room, channelSeq: seq)
                match.tenantHost = delivery.tenantHost
                match.roomReadAccountGeneration = generation
                _ = engine.correlateReply(match, with: delivery.id)
            }
            func visible() -> Set<UUID> { Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) }

            let target = delivery(1)
            let otherRoom = delivery(2)
            let previousAccount = delivery(3, generation: 0)
            let otherTenant = delivery(4, tenant: "other.example.invalid")
            let replayed = delivery(5)
            let original = Set([target.id, otherRoom.id, previousAccount.id, otherTenant.id, replayed.id])
            engine.showBatch([target, otherRoom, previousAccount, otherTenant, replayed])
            try #require(visible() == original)

            if evidence == .serverCutoffOnly {
                // The watcher has cached the cutoff but Core has not received the sequence receipt.
                watcher.recordServerRooms([
                    ServerRoom(title: "Shared", updatedAt: clock.now(),
                               receipt: RoomReadReceipt(channelId: channel, through: 4, unsequencedThrough: clock.now())),
                ], tenantHost: host, accountGeneration: 1)
                watcher.syncForTesting()
                try #require(watcher.isAlreadyRead(channelId: channel, title: target.title, deliveredDate: target.deliveredDate,
                                                   tenantHost: host, accountGeneration: 1))
            } else {
                try append("[info] ViewUrlStore.data :: Set\n[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: log.path)
                watcher.readIncrementalForTesting()
                try #require(watcher.activeChannelId == channel)
                try append("[info] CountStore.data :: Set\n2 -> 1\n", to: log.path)
                watcher.readIncrementalForTesting()
                try #require(logReads.elements == [channel])
            }
            if evidence == .newerSequence || evidence == .confirmedSequenceAfterRollback {
                engine.markRoomsRead([
                    RoomReadReceipt(channelId: channel, through: evidence == .newerSequence ? 4 : 5, unsequencedThrough: nil),
                ], tenantHost: host, accountGeneration: 1)
            }
            try #require(visible() == original, "Reads cannot guess the room of an unresolved delivery")

            let replayedCard = try #require(engine.snapshot.cards.first { $0.messages.map(\.id) == [replayed.id] })
            engine.dismissCard(cardId: replayedCard.id)
            engine.replayNotification(id: replayed.id)
            try #require(visible() == original)
            clock.advance(by: 5)
            let afterCutoff = delivery(6)
            engine.show(afterCutoff)

            if evidence == .rolledBackLog || evidence == .confirmedSequenceAfterRollback {
                clock.advance(by: -3_600)
            }
            correlate(target)
            correlate(otherRoom, in: "202")
            correlate(previousAccount)
            #expect(engine.snapshot.recentNotifications.first { $0.id == previousAccount.id }?.channelSeq == nil)
            correlate(previousAccount, generation: 0)
            correlate(otherTenant)
            correlate(replayed, seq: 4)
            correlate(afterCutoff, seq: 7)

            let retireTarget = evidence == .localLog || evidence == .confirmedSequenceAfterRollback
            let expected = retireTarget ? original.subtracting([target.id]) : original
            #expect(visible() == expected.union([afterCutoff.id]))
            #expect(engine.snapshot.recentNotifications.first { $0.id == target.id }?.channelSeq == 5)
        }
    }

    @Test("A delayed legacy read retires older replays but preserves a newer explicit replay", arguments: [false, true], [false, true])
    func delayedLegacyReadPreservesNewerReplay(allRead: Bool, rollsBackBeforeLaterRead: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let host = "fixture.example.invalid"
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let callbacks = DispatchQueue(label: "Delayed legacy read receipts")
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler, callbackQueue: callbacks,
                apiHostProvider: { host }, accountScopeProvider: { _ in .init(generation: 1) }
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.seedForTesting()
            // Start in the room without emitting an opening read.
            try append("[info] ViewUrlStore.data :: Set\n[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: log.path)
            watcher.readIncrementalForTesting()
            callbacks.sync {}
            try #require(watcher.activeChannelId == "201")
            let receipts = LockedArray<Date>()
            watcher.onEvent = { event in
                switch event {
                case .allReadBefore(let before, let tenantHost, let accountGeneration, _):
                    engine.markObservedAllRead(before: before, tenantHost: tenantHost, accountGeneration: accountGeneration)
                    receipts.append(before)
                case .channelRead(let id, let titles, let observedAt, let tenantHost, let accountGeneration, _):
                    engine.markObservedChannelRead(channelId: id, knownTitles: titles, observedAt: observedAt,
                                                   tenantHost: tenantHost, accountGeneration: accountGeneration)
                    receipts.append(observedAt)
                default: break
                }
            }

            func delivery(_ recId: Int64, generation: UInt64 = 1, offset: TimeInterval = 0) -> DoorayNotification {
                var item = DoorayNotification(recId: recId, title: "Fixture Room", subtitle: nil, body: "Message \(recId)",
                                              deliveredDate: clock.now().addingTimeInterval(offset), isTest: false, channelId: "201")
                item.tenantHost = host
                item.roomReadAccountGeneration = generation
                return item
            }
            func visible() -> Set<UUID> { Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
            let oldReplay = delivery(1)
            let newReplay = delivery(2)
            engine.showBatch([oldReplay, newReplay])
            engine.dismissCard(cardId: try #require(engine.snapshot.cards.first).id)
            engine.replayNotification(id: oldReplay.id)
            let ordinary = delivery(3)
            let previousAccount = delivery(4, generation: 0)
            engine.showBatch([ordinary, previousAccount])
            try #require(visible() == [oldReplay.id, ordinary.id, previousAccount.id])

            scheduler.advance(by: 6, drain: watcher.syncForTesting)
            let observedAt = clock.now()
            func queueReadAndReplay() throws {
                callbacks.suspend()
                defer { callbacks.resume() }
                try append("[info] CountStore.data :: Set\n3 -> \(allRead ? 0 : 2)\n", to: log.path)
                watcher.readIncrementalForTesting()
                scheduler.advance(by: 0.5, drain: watcher.syncForTesting)
                engine.replayNotification(id: newReplay.id)
                try #require(visible() == [oldReplay.id, newReplay.id, ordinary.id, previousAccount.id])
                try #require(receipts.elements.isEmpty)
                scheduler.advance(to: observedAt.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            }
            try queueReadAndReplay()
            callbacks.sync {}
            #expect(receipts.elements == [observedAt])
            #expect(visible() == [newReplay.id, previousAccount.id])

            if rollsBackBeforeLaterRead {
                // The next read is newer even when its wall-clock date precedes the replay.
                clock.set(observedAt.addingTimeInterval(0.25))
            } else {
                scheduler.advance(by: 2, drain: watcher.syncForTesting)
            }
            let laterRead = clock.now()
            let newer = delivery(5, offset: 2)
            engine.show(newer)
            try append("[info] CountStore.data :: Set\n3 -> \(allRead ? 0 : 2)\n", to: log.path)
            watcher.readIncrementalForTesting()
            if allRead { scheduler.advance(by: 1.2, drain: watcher.syncForTesting) }
            callbacks.sync {}
            #expect(receipts.elements == [observedAt, laterRead])
            #expect(visible() == [newer.id, previousAccount.id])
        }
    }

    @Test(arguments: [false, true])
    func preRollbackAllReadDoesNotRetireFreshArrival(confirmed: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let callbacks = DispatchQueue(label: "Clock rollback read receipts")
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock,
                scheduler: scheduler, callbackQueue: callbacks
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.onEvent = { event in
                if case .allReadBefore(let before, let tenantHost, let accountGeneration, _) = event {
                    engine.markObservedAllRead(before: before, tenantHost: tenantHost, accountGeneration: accountGeneration)
                }
            }
            watcher.seedForTesting()
            let originalTime = clock.now()
            func rollBackWithQueuedReceipt() throws -> DoorayNotification {
                callbacks.suspend()
                defer { callbacks.resume() }
                try append("[info] CountStore.data :: Set\n1 -> 0\n", to: log.path)
                watcher.readIncrementalForTesting()
                if confirmed { scheduler.advance(by: 1.2, drain: watcher.syncForTesting) }
                clock.set(originalTime.addingTimeInterval(-3_600))
                // The discovery path can see the rollback before any receipt callbacks run.
                watcher.readIncrementalForTesting()
                let fresh = DoorayNotification(recId: 1, title: "Room", subtitle: nil, body: "Fresh unread",
                                               deliveredDate: clock.now(), isTest: false)
                engine.show(fresh, bypassFilter: true)
                return fresh
            }

            let fresh = try rollBackWithQueuedReceipt()
            if !confirmed { scheduler.advance(to: originalTime.addingTimeInterval(1.2), drain: watcher.syncForTesting) }
            callbacks.sync {}
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [fresh.id])
        }
    }

    @Test("Aggregate legacy decrement cannot override the active room's known unread sequence")
    func legacyUnreadDecrementRespectsRoomSequence() throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let host = "sequence-test.example.invalid"
            let room = "201"
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                callbackQueue: nil, apiHostProvider: { host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.onEvent = { event in
                switch event {
                case .roomsRead(let receipts, let tenantHost, let generation, let replacesDirectory):
                    engine.markRoomsRead(receipts, tenantHost: tenantHost, accountGeneration: generation,
                                         replacesDirectory: replacesDirectory)
                case .channelRead(let id, let titles, let observedAt, let tenantHost, let generation, _):
                    engine.markObservedChannelRead(channelId: id, knownTitles: titles, observedAt: observedAt,
                                                   tenantHost: tenantHost, accountGeneration: generation)
                default:
                    break
                }
            }
            watcher.seedForTesting()
            try append("[info] ViewUrlStore.data :: Set\n[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: log.path)
            watcher.readIncrementalForTesting()
            try #require(watcher.activeChannelId == room)

            func delivery(_ id: Int64, sequence: Int64?) -> DoorayNotification {
                var item = DoorayNotification(recId: id, title: "Room", subtitle: nil, body: "Message \(id)",
                                              deliveredDate: clock.now(), isTest: false, channelId: room, channelSeq: sequence)
                item.tenantHost = host
                item.roomReadAccountGeneration = 0
                return item
            }
            let unread = delivery(1, sequence: 5)
            let legacy = delivery(2, sequence: nil)
            engine.showBatch([unread, legacy], bypassFilter: true)
            func visible() -> Set<UUID> { Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
            try #require(visible() == [unread.id, legacy.id])

            func publishRoomRead(through sequence: Int64) {
                watcher.recordServerRooms([
                    ServerRoom(title: "Room", updatedAt: clock.now(),
                               receipt: RoomReadReceipt(channelId: room, through: sequence, unsequencedThrough: nil)),
                ], tenantHost: host, accountGeneration: 0)
                watcher.syncForTesting()
            }
            publishRoomRead(through: 4)
            try #require(visible() == [unread.id, legacy.id])

            try append("[info] CountStore.data :: Set\n3 -> 2\n", to: log.path)
            watcher.readIncrementalForTesting()
            #expect(visible() == [unread.id])

            publishRoomRead(through: 5)
            #expect(visible().isEmpty)
        }
    }

    @Test
    func queuedServerReadAcrossClockRollbackKeepsSequenceEvidence() throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let callbacks = DispatchQueue(label: "Clock rollback server receipts")
            let host = "clock-test.example.invalid"
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                callbackQueue: callbacks, apiHostProvider: { host }
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.onEvent = { event in
                if case .roomsRead(let receipts, let tenantHost, let accountGeneration, let replacesDirectory) = event {
                    engine.markRoomsRead(receipts, tenantHost: tenantHost, accountGeneration: accountGeneration,
                                         replacesDirectory: replacesDirectory)
                }
            }
            watcher.seedForTesting()
            func queueReadBeforeRollback() -> (DoorayNotification, DoorayNotification) {
                callbacks.suspend()
                defer { callbacks.resume() }
                let cutoff = clock.now()
                let receipt = RoomReadReceipt(channelId: "201", through: 5, unsequencedThrough: cutoff)
                watcher.recordServerRooms([ServerRoom(title: "Room", updatedAt: cutoff, receipt: receipt)],
                                          tenantHost: host, accountGeneration: 0)
                watcher.syncForTesting()
                clock.advance(by: -3_600)

                var fresh = DoorayNotification(recId: 1, title: "Room", subtitle: nil, body: "Fresh unread",
                                               deliveredDate: clock.now(), isTest: false)
                fresh.tenantHost = host
                fresh.roomReadAccountGeneration = 0
                var sequenced = DoorayNotification(recId: 2, title: "Room", subtitle: nil, body: "Known read",
                                                   deliveredDate: clock.now(), isTest: false)
                sequenced.tenantHost = host
                sequenced.roomReadAccountGeneration = 0
                sequenced.channelId = "201"
                sequenced.channelSeq = 5
                engine.showBatch([fresh, sequenced], bypassFilter: true)
                return (fresh, sequenced)
            }

            let (fresh, sequenced) = queueReadBeforeRollback()
            callbacks.sync {}
            let visibleIDs = engine.snapshot.cards.flatMap(\.messages).map(\.id)
            #expect(visibleIDs.contains(fresh.id))
            #expect(!visibleIDs.contains(sequenced.id))
        }
    }

    @Test(arguments: [false, true])
    func delayedLogReadFromBeforeRollbackDoesNotSuppressCurrentDelivery(allRead: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
            let before = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10)))
            let clock = FakeClock(initialDate: before)
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock,
                calendar: LogCalendar(current: LockedBox(calendar)), scheduler: scheduler, callbackQueue: nil
            )
            watcher.seedForTesting()
            watcher.readIncrementalForTesting()

            let line = allRead ? "CountStore.data :: Set\n1 -> 0\n" : "TenantDataStore.data :: Set\n\"\" -> \"201\"\n"
            try append("[2026-12-02 10:00:00.000] [info] \(line)", to: log.path)
            clock.advance(by: -3_600)
            watcher.readIncrementalForTesting()
            if allRead { scheduler.advance(by: 1.2, drain: watcher.syncForTesting) }
            #expect(!watcher.isAlreadyRead(channelId: "201", title: "Room", deliveredDate: clock.now()))
        }
    }

    @Test("Buffers split multi-byte UTF-8 line until newline and emits mapping")
    func splitUtf8LineAndMapping() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )

            let discovered = LockedArray<(String, String)>()
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(let title, let chId, _, _) = event {
                    discovered.append((title, chId))
                }
            }
            watcher.seedForTesting()

            let title = "코어 CountStore.data :: Set"
            let utf8Line = "[2026-12-02 10:00:00.000] [info] 노티 :: {\"channelId\":\"55501\",\"title\":\"\(title)\"}\n"
            let utf8Data = Data(utf8Line.utf8)
            let titleMarker = try #require(utf8Line.range(of: "코어")?.lowerBound)
            let byteOffset = utf8Line.utf8.distance(from: utf8Line.startIndex, to: titleMarker) + 1

            try appendData(Data(utf8Data.prefix(byteOffset)), to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L660
            #expect(watcher.lookupChannelId(forTitle: title) == nil)

            try appendData(Data(utf8Data.dropFirst(byteOffset)), to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L670-671
            #expect(watcher.lookupChannelId(forTitle: title) == "55501")
            #expect(discovered.elements.contains(where: { $0.0 == title && $0.1 == "55501" }))
        }
    }

    @Test("Startup keeps the valid room mapping when a later notification ID is not ASCII digits",
          arguments: ["undefined", "５５５０２"])
    func rejectsInvalidSeededNotificationMapping(channelId: String) throws {
        try withTempDirectory { dir in
            let logFile = dir.appendingPathComponent("log.log")
            let lines = """
            [info] 노티 :: {"channelId":"55501","title":"Release Room"}
            [info] 노티 :: {"channelId":"\(channelId)","title":"Release Room"}

            """
            try lines.write(to: logFile, atomically: true, encoding: .utf8)
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: logFile.path, callbackQueue: nil)

            watcher.seedForTesting()

            #expect(watcher.lookupChannelId(forTitle: "Release Room") == "55501")
        }
    }

    @Test("An existing card opens the room even if a malformed log ID precedes the valid ID",
          arguments: [false, true])
    func invalidNotificationMappingDoesNotPoisonExistingCard(injectInvalid: Bool) throws {
        try withTempDirectory { dir in
            let logFile = dir.appendingPathComponent("log.log")
            let configFile = dir.appendingPathComponent("config.json")
            try Data().write(to: logFile)
            try #"{"tenantDomains":[{"id":"t-1","default":true,"domain":"alpha.dooray.com"}]}"#
                .write(to: configFile, atomically: true, encoding: .utf8)

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let store = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: .dedicatedBoard, filterMode: .priorityAll,
                doorayMemberId: "998877", useDeepLinkOnCardClick: true
            ))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: logFile.path,
                clock: clock, scheduler: scheduler, settingsStore: store, callbackQueue: nil
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: store, scheduler: scheduler,
                deepLinkResolver: DoorayDeepLinkResolver(configPath: configFile.path), readSyncWatcher: watcher
            )
            let title = "Release Room"
            let discovered = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(let title, let channelId, _, _) = event {
                    discovered.append(channelId)
                    _ = engine.backfillChannelId(title: title, channelId: channelId)
                }
            }
            watcher.seedForTesting()
            _ = engine.show(NotificationClassifier.makeNotification(
                recId: 1, title: title, subtitle: nil, body: "Alex: Release is ready",
                deliveredDate: clock.now(), isTest: false, channelId: nil, rule: store.load().mentionRule
            ))
            let card = try #require(engine.snapshot.cards.first)
            try #require(card.channelId == nil)

            if injectInvalid {
                try append("[info] 노티 :: {\"channelId\":\"undefined\",\"title\":\"Release Room\"}\n", to: logFile.path)
                watcher.readIncrementalForTesting()
                #expect(watcher.lookupChannelId(forTitle: title) == nil)
            }

            try append("[info] 노티 :: {\"channelId\":\"55501\",\"title\":\"Release Room\"}\n", to: logFile.path)
            watcher.readIncrementalForTesting()
            #expect(watcher.lookupChannelId(forTitle: title) == "55501")
            #expect(discovered.elements == ["55501"])
            #expect(engine.snapshot.cards.first?.channelId == "55501")

            let url = try #require(URL(string: "dooray-messenger-pubo://alpha.dooray.com/messenger/channel/55501?memberId=998877"))
            let activation = engine.activateCard(cardId: card.id)
            #expect(activation.contains(.executeActivation(.openDeepLink(url))))
        }
    }

    @Test("First launch opens only Messenger until a fresh mapping can be attributed",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func firstLaunchDoesNotAttributeUnknownLogHistory(mode: DisplayMode) throws {
        try assertFirstLaunchMapping(mode: mode, initialLog: .existing)
    }

    @Test("A log created after verified absence records the first room candidate",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func firstLaunchLearnsFromFirstCreatedLog(mode: DisplayMode) throws {
        try assertFirstLaunchMapping(mode: mode, initialLog: .missing)
    }

    @Test("A permission failure at startup does not verify the existing log",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func firstLaunchSkipsInitiallyInaccessibleLog(mode: DisplayMode) throws {
        try assertFirstLaunchMapping(mode: mode, initialLog: .inaccessible)
    }

    private enum InitialLog {
        case existing, missing, inaccessible
    }

    private func assertFirstLaunchMapping(mode: DisplayMode, initialLog: InitialLog) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let archivedLog = dir.appendingPathComponent("2026-12-01.log")
            let config = dir.appendingPathComponent("config.json")
            let liveTitle = "Shared Room"
            let archivedTitle = "Archived Room"
            if initialLog != .missing {
                try Data("[info] 노티 :: {\"channelId\":\"201\",\"title\":\"Shared Room\"}\n".utf8).write(to: log)
            }
            if initialLog == .inaccessible {
                try #require(chmod(log.path, 0) == 0)
                let fd = open(log.path, O_RDONLY)
                let openError = errno
                if fd >= 0 { close(fd) }
                try #require(fd == -1 && openError == EACCES)
            }
            try Data("[info] 노티 :: {\"channelId\":\"202\",\"title\":\"Archived Room\"}\n".utf8).write(to: archivedLog)
            try writeTenant("beta", to: config)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: mode, filterMode: .priorityAll, doorayMemberId: "42", useDeepLinkOnCardClick: true
            ))
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            func makeWatcher() -> DoorayLogWatcher {
                DoorayLogWatcher(
                    logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                    settingsStore: settings, callbackQueue: nil, apiHostProvider: { resolver.apiHost }
                )
            }
            func makeEngine(_ watcher: DoorayLogWatcher) -> BoardEngine {
                BoardEngine(clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                            deepLinkResolver: resolver, readSyncWatcher: watcher)
            }
            func deliver(_ id: Int64, title: String, channelId: String? = nil, to engine: BoardEngine) -> DoorayNotification {
                var item = NotificationClassifier.makeNotification(
                    recId: id, title: title, subtitle: nil, body: "Alex: Message \(id)",
                    deliveredDate: clock.now(), isTest: false, channelId: channelId, rule: settings.load().mentionRule
                )
                item.tenantHost = resolver.apiHost
                _ = engine.show(item)
                return item
            }
            func activates(_ item: DoorayNotification, as action: ActivationAction, in engine: BoardEngine) -> Bool {
                let effects = engine.activateNotification(notificationId: item.id)
                return effects.contains(.executeActivation(action))
                    || effects.contains(.executeBannerActivation(action, notificationId: item.id))
            }

            let watcher = makeWatcher()
            watcher.seedForTesting()
            #expect(settings.load().cachedTitleToChannelId.isEmpty)
            let engine = makeEngine(watcher)
            for (id, title) in [(1, liveTitle), (2, archivedTitle)] {
                #expect(watcher.lookupChannelId(forTitle: title) == nil)
                #expect(activates(deliver(Int64(id), title: title, to: engine), as: .activateMessenger, in: engine))
            }

            let fresh = deliver(3, title: liveTitle, to: engine)
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(let title, let id, let tenantHost, let accountGeneration) = event {
                    _ = engine.backfillChannelId(title: title, channelId: id, tenantHost: tenantHost, accountGeneration: accountGeneration)
                }
            }
            if initialLog == .inaccessible {
                watcher.readIncrementalForTesting()
                try #require(chmod(log.path, 0o600) == 0)
                watcher.readIncrementalForTesting()
                #expect(watcher.lookupChannelId(forTitle: liveTitle) == nil)
                #expect(activates(fresh, as: .activateMessenger, in: engine))
            }

            let record = "[info] 노티 :: {\"channelId\":\"301\",\"title\":\"Shared Room\"}\n"
            if initialLog == .missing {
                try Data(record.utf8).write(to: log)
            } else {
                try append(record, to: log.path)
            }
            watcher.readIncrementalForTesting()
            let freshURL = try #require(URL(string: "dooray-messenger-pubo://beta.dooray.com/messenger/channel/301?memberId=42"))
            #expect(watcher.lookupChannelId(forTitle: liveTitle) == "301")
            #expect(activates(fresh, as: .openDeepLink(freshURL), in: engine))
            #expect(activates(deliver(5, title: liveTitle, channelId: "301", to: engine), as: .openDeepLink(freshURL), in: engine))

            let restarted = makeWatcher()
            restarted.seedForTesting()
            #expect(settings.load().cachedTitleToChannelId == [liveTitle: "301"])
            #expect(restarted.lookupChannelId(forTitle: liveTitle) == "301")
            #expect(restarted.lookupChannelId(forTitle: archivedTitle) == nil)
            let restartedEngine = makeEngine(restarted)
            #expect(activates(deliver(4, title: liveTitle, to: restartedEngine), as: .openDeepLink(freshURL), in: restartedEngine))
            #expect(activates(deliver(6, title: liveTitle, channelId: "301", to: restartedEngine),
                              as: .openDeepLink(freshURL), in: restartedEngine))
        }
    }

    @Test("A timestamp after the baseline does not verify startup history",
          arguments: [false, true])
    func scopedRestartRejectsFutureDatedUnknownHistory(rotated: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let oldFile = rotated ? dir.appendingPathComponent("2026-12-01.log") : log
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 0))
            let host = "alpha.dooray.com"
            var initial = SettingsSnapshot(cachedTitleToChannelId: ["Verified Room": "301"])
            initial.cachedTitleMappingScope = TitleMappingScope(
                discriminator: alphaMappingDiscriminator, historyCutoff: clock.now()
            )
            let settings = InMemorySettingsStore(initial: initial)
            try Data("[2026-12-01 00:00:00.000] [info] 노티 :: {\"channelId\":\"201\",\"title\":\"Unknown Room\"}\n".utf8)
                .write(to: oldFile)
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: log.path, clock: clock,
                                           settingsStore: settings, callbackQueue: nil, apiHostProvider: { host })
            watcher.seedForTesting()

            #expect(watcher.lookupChannelId(forTitle: "Verified Room") == "301")
            #expect(watcher.lookupChannelId(forTitle: "Unknown Room") == nil)
            #expect(settings.load().cachedTitleToChannelId == ["Verified Room": "301"])
        }
    }

    // SHA-256 of the synthetic Alpha host, as stored in existing preferences.
    private var alphaMappingDiscriminator: String {
        "ce03b4642250b0430fae4f2d1803ac979f474a21ef5883c91d35f6b6dbc2b420"
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func tenantSwitchDoesNotOpenOldTitleMapping(mode: DisplayMode, sameHost: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let config = dir.appendingPathComponent("config.json")
            let title = "Shared Room"
            try Data("[info] 노티 :: {\"channelId\":\"201\",\"title\":\"Shared Room\"}\n".utf8).write(to: log)
            try writeTenant("alpha", to: config)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            var initial = SettingsSnapshot(
                displayMode: mode, filterMode: .priorityAll,
                doorayMemberId: "42", useDeepLinkOnCardClick: true
            )
            initial.cachedTitleMappingScope = TitleMappingScope(discriminator: alphaMappingDiscriminator, historyCutoff: nil)
            let settings = InMemorySettingsStore(initial: initial)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let generation = LockedBox(UInt64(0))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock,
                scheduler: scheduler, settingsStore: settings, callbackQueue: nil,
                apiHostProvider: { resolver.apiHost }, accountScopeProvider: { _ in .init(generation: generation.value) }
            )
            watcher.seedForTesting()
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: scheduler,
                deepLinkResolver: resolver, readSyncWatcher: watcher
            )
            let discoveries = LockedArray<ReadSyncEvent>()
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(let title, let id, let tenantHost, let accountGeneration) = event {
                    discoveries.append(event)
                    _ = engine.backfillChannelId(title: title, channelId: id, tenantHost: tenantHost, accountGeneration: accountGeneration)
                }
            }
            func deliver(_ id: Int64, channelId: String? = nil) -> DoorayNotification {
                var item = NotificationClassifier.makeNotification(
                    recId: id, title: title, subtitle: nil, body: "Alex: Message \(id)",
                    deliveredDate: clock.now(), isTest: false, channelId: channelId, rule: settings.load().mentionRule
                )
                item.tenantHost = resolver.apiHost
                item.roomReadAccountGeneration = generation.value
                _ = engine.show(item)
                return item
            }
            func activated(_ item: DoorayNotification, as action: ActivationAction) -> Bool {
                let effects = engine.activateNotification(notificationId: item.id)
                return effects.contains(.executeActivation(action))
                    || effects.contains(.executeBannerActivation(action, notificationId: item.id))
            }

            let existing = deliver(1, channelId: "201")
            let oldURL = try #require(URL(string: "dooray-messenger-pubo://alpha.dooray.com/messenger/channel/201?memberId=42"))
            try #require(activated(existing, as: .openDeepLink(oldURL)))

            if sameHost { generation.value = 1 } else { try writeTenant("beta", to: config) }
            let host = try #require(resolver.apiHost)
            try #require(host == (sameHost ? "alpha.dooray.com" : "beta.dooray.com"))
            #expect(activated(existing, as: .activateMessenger))
            #expect(watcher.lookupChannelId(forTitle: title) == nil)
            let arriving = deliver(2)
            #expect(activated(arriving, as: .activateMessenger))
            watcher.readIncrementalForTesting()
            #expect(settings.load().cachedTitleToChannelId[title] == nil)

            try append("[info] 노티 :: {\"channelId\":\"301\",\"title\":\"Shared Room\"}\n", to: log.path)
            watcher.readIncrementalForTesting()
            let newURL = try #require(URL(string: "dooray-messenger-pubo://\(host)/messenger/channel/301?memberId=42"))
            #expect(discoveries.elements == [
                .channelMappingDiscovered(title: title, channelId: "301", tenantHost: host, accountGeneration: generation.value)
            ])
            #expect(watcher.lookupChannelId(forTitle: title) == "301")
            #expect(activated(arriving, as: .openDeepLink(newURL)))
            #expect(activated(existing, as: .activateMessenger))
            #expect(engine.snapshot.recentNotifications.first { $0.id == existing.id }?.channelId == "201")
            #expect(engine.visibleCount == 2)
            #expect(activated(deliver(3, channelId: "301"), as: .openDeepLink(newURL)))
            #expect(engine.visibleCount == 3)
            #expect(settings.load().cachedTitleToChannelId[title] == "301")
        }
    }

    @Test
    func tenantSwitchDiscardsOldReadsAndPendingHydration() throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let config = dir.appendingPathComponent("config.json")
            try Data().write(to: log)
            try writeTenant("alpha", to: config)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { resolver.apiHost }
            )
            let reads = LockedArray<String>()
            let allReads = LockedArray<Date>()
            watcher.onEvent = { event in
                switch event {
                case .channelRead(let id, _, _, _, _, _): reads.append(id)
                case .allReadBefore(let date, _, _, _): allReads.append(date)
                default: break
                }
            }
            watcher.seedForTesting()
            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: log.path)
            try append("[info] CountStore.data :: Set\n1 -> 0\n[info] TenantDataStore.data :: Set\n", to: log.path)
            watcher.readIncrementalForTesting()
            try #require(reads.elements == ["201"])
            try #require(watcher.isAlreadyRead(channelId: "201", title: "Shared Room", deliveredDate: clock.now()))
            watcher.recordSimulatedRead(channelId: nil)

            try writeTenant("beta", to: config)
            try #require(resolver.apiHost == "beta.dooray.com")
            #expect(watcher.activeChannelId == nil)
            #expect(!watcher.isAlreadyRead(channelId: "201", title: "Shared Room", deliveredDate: clock.now()))
            #expect(!watcher.isAlreadyRead(channelId: nil, title: "", deliveredDate: clock.now()))
            try append("\"201\" -> \"202\"\n", to: log.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 1.2, drain: watcher.syncForTesting)
            #expect(allReads.isEmpty)
            #expect(reads.elements == ["201"])

            try append("[info] ViewUrlStore.data :: Set\n[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: log.path)
            watcher.readIncrementalForTesting()
            #expect(watcher.activeChannelId == "201")
            #expect(reads.elements == ["201"])
            try append("[info] CountStore.data :: Set\n3 -> 2\n", to: log.path)
            watcher.readIncrementalForTesting()
            #expect(reads.elements == ["201", "201"])
        }
    }

    @Test(arguments: [false, true])
    func pendingAllReadAcrossSameHostRotation(changesAccount: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let host = "same-host.example.invalid"
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let accountGeneration = LockedBox(UInt64(0))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                callbackQueue: nil, apiHostProvider: { host },
                accountScopeProvider: { _ in .init(generation: accountGeneration.value) }
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            let receipts = LockedArray<Date>()
            watcher.onEvent = { event in
                if case .allReadBefore(let before, let tenantHost, let accountGeneration, _) = event {
                    receipts.append(before)
                    engine.markObservedAllRead(before: before, tenantHost: tenantHost, accountGeneration: accountGeneration)
                }
            }
            watcher.seedForTesting()
            try append("[info] CountStore.data :: Set\n1 -> 0\n[info] CountStore.data :: Set\n", to: log.path)
            watcher.readIncrementalForTesting()
            let oldZero = clock.now()
            let previous = DoorayNotification(
                recId: 2, title: "Room", subtitle: nil, body: "Previous account alert", deliveredDate: oldZero, isTest: false
            )
            var oldArrival = previous
            oldArrival.tenantHost = host
            oldArrival.roomReadAccountGeneration = 0
            engine.show(oldArrival)

            let deadline = oldZero.addingTimeInterval(1.2)
            scheduler.advance(to: deadline, drain: watcher.syncForTesting)
            #expect(receipts.elements.isEmpty)

            if changesAccount { accountGeneration.withLock { $0 += 1 } }
            var arrival = DoorayNotification(
                recId: 1, title: "Room", subtitle: nil, body: "Incoming alert",
                deliveredDate: oldZero, isTest: false
            )
            arrival.tenantHost = host
            arrival.roomReadAccountGeneration = accountGeneration.value
            engine.show(arrival)
            #expect(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == [oldArrival.id, arrival.id])

            // The old block's value arriving later cannot become a new-account zero.
            try append("2 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            #expect(receipts.elements.isEmpty)
            scheduler.advance(by: 3, drain: watcher.syncForTesting)
            let earlierReceipts = changesAccount ? [] : [deadline]
            #expect(receipts.elements == earlierReceipts)
            #expect(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == (changesAccount ? [oldArrival.id, arrival.id] : []))

            let newZero = clock.now()
            try append("[info] CountStore.data :: Set\n2 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 3, drain: watcher.syncForTesting)
            #expect(receipts.elements == earlierReceipts + [newZero])
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == (changesAccount ? [oldArrival.id] : []))
        }
    }

    @Test
    func queuedAllReadCannotCrossSameHostAccountChange() throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let host = "same-queued-host.example.invalid"
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let accountGeneration = LockedBox(UInt64(0))
            let callbacks = DispatchQueue(label: "Same-host account receipts")
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                callbackQueue: callbacks, apiHostProvider: { host },
                accountScopeProvider: { _ in .init(generation: accountGeneration.value) }
            )
            let receipts = LockedArray<Date>()
            watcher.onEvent = { event in
                if case .allReadBefore(let date, _, _, _) = event { receipts.append(date) }
            }
            watcher.seedForTesting()

            func enqueueReceiptAndChangeAccount() throws {
                callbacks.suspend()
                defer { callbacks.resume() }
                try append("[info] CountStore.data :: Set\n2 -> 0\n", to: log.path)
                watcher.readIncrementalForTesting()
                scheduler.advance(by: 1.2, drain: watcher.syncForTesting)
                try #require(watcher.isAlreadyRead(
                    channelId: nil, title: "", deliveredDate: clock.now(), tenantHost: host, accountGeneration: 0
                ))
                accountGeneration.withLock { $0 += 1 }
                let suppressed = watcher.isAlreadyRead(
                    channelId: nil, title: "", deliveredDate: clock.now(), tenantHost: host, accountGeneration: 0
                )
                #expect(!suppressed)
            }

            try enqueueReceiptAndChangeAccount()
            callbacks.sync {}
            #expect(receipts.isEmpty)
        }
    }

    @Test("Local CountStore reads affect only the owner that reported them", arguments: [false, true], [false, true])
    func localReadPreservesOtherTenantReplies(allRead: Bool, sameHost: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let config = dir.appendingPathComponent("config.json")
            try Data().write(to: log)
            try writeTenant("alpha", to: config)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let generation = LockedBox(UInt64(0))
            let provider: (@Sendable (String?) -> DoorayLogWatcher.AccountScope)?
            if sameHost { provider = { _ in .init(generation: generation.value) } } else { provider = nil }
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                callbackQueue: nil, apiHostProvider: { resolver.apiHost }, accountScopeProvider: provider
            )
            watcher.seedForTesting()
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.onEvent = { event in
                switch event {
                case .channelRead(let id, let titles, let observedAt, let tenantHost, let accountGeneration, _):
                    engine.markObservedChannelRead(channelId: id, knownTitles: titles, observedAt: observedAt,
                                                   tenantHost: tenantHost, accountGeneration: accountGeneration)
                case .allReadBefore(let before, let tenantHost, let accountGeneration, _):
                    engine.markObservedAllRead(before: before, tenantHost: tenantHost, accountGeneration: accountGeneration)
                default: break
                }
            }
            watcher.isConfirmedThread = { [weak engine] id, host, account in
                engine?.hasRetainedVerifiedThread(channelId: id, tenantHost: host, accountGeneration: account) == true
            }
            let channel = "201"
            func delivery(
                _ body: String, host: String?, channelId: String = "201", account: UInt64? = nil, previousOwner: Bool = false
            ) -> DoorayNotification {
                // A retained thread from the previous owner must not block an ordinary-room hint for the current owner.
                let thread = allRead || previousOwner
                    ? ThreadIdentity(channelId: channelId, parentRoom: "Shared Room", topic: "Shared Topic") : nil
                let title = thread == nil ? "Shared Room" : "Shared Room | Shared Topic"
                var item = DoorayNotification(recId: 0, title: title, subtitle: nil, body: body,
                                              deliveredDate: clock.now(), isTest: false, channelId: channelId, thread: thread)
                item.tenantHost = host
                item.roomReadAccountGeneration = account
                return item
            }
            func visibleIDs() -> Set<UUID> { Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
            let alpha = delivery("alpha", host: resolver.apiHost, account: sameHost ? generation.value : nil, previousOwner: true)
            engine.show(alpha)
            if sameHost {
                generation.withLock { $0 += 1 }
            } else {
                try writeTenant("beta", to: config)
            }
            watcher.readIncrementalForTesting()
            try #require(resolver.apiHost == (sameHost ? "alpha.dooray.com" : "beta.dooray.com"))
            try append("[info] ViewUrlStore.data :: Set\n[info] TenantDataStore.data :: Set\n\"\" -> \"\(channel)\"\n", to: log.path)
            watcher.readIncrementalForTesting()
            try #require(watcher.activeChannelId == channel)
            let beta = delivery("beta", host: resolver.apiHost, account: sameHost ? generation.value : nil)
            let betaOther = delivery("beta other room", host: resolver.apiHost, channelId: "202", account: sameHost ? generation.value : nil)
            engine.showBatch([beta, betaOther])
            try #require(visibleIDs() == [alpha.id, beta.id, betaOther.id])
            let lateAlpha = delivery("late alpha", host: alpha.tenantHost,
                                     account: alpha.roomReadAccountGeneration, previousOwner: true)
            let lateBeta = delivery("late beta", host: beta.tenantHost, account: beta.roomReadAccountGeneration)
            let unowned = delivery("unowned", host: beta.tenantHost)

            try append("[info] CountStore.data :: Set\n3 -> \(allRead ? 0 : 2)\n", to: log.path)
            watcher.readIncrementalForTesting()
            if allRead { scheduler.advance(by: 3, drain: watcher.syncForTesting) }
            let expected: Set<UUID> = allRead ? [alpha.id] : [alpha.id, betaOther.id]
            #expect(visibleIDs() == expected, "A local read removes only matching Beta alerts")

            engine.showBatch(sameHost ? [lateAlpha, lateBeta, unowned] : [lateAlpha, lateBeta])
            let retainedLate: Set<UUID> = sameHost ? [lateAlpha.id, unowned.id] : [lateAlpha.id]
            #expect(visibleIDs() == expected.union(retainedLate), "Read suppression also follows the original owner")
            engine.markAllRead(includeTest: true)
            #expect(visibleIDs().isEmpty, "Explicit read-all is not scoped to the current tenant")
        }
    }

    @Test("A simulated room read carries only the account applied when the watcher records it")
    func simulatedReadObservationFollowsAppliedAccount() throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let host = "fixture.dooray.com"
            let channel = "201"
            let clock = FakeClock()
            let account = LockedBox(DoorayLogWatcher.AccountScope(generation: 6, session: .confirmed(1)))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock,
                scheduler: FakeScheduler(clock: clock), callbackQueue: nil,
                apiHostProvider: { host }, accountScopeProvider: { _ in account.value }
            )
            watcher.seedForTesting()

            account.withLock { $0 = .init(generation: 7, session: .confirmed(2)) }
            #expect(watcher.recordSimulatedRead(channelId: channel) == nil)
            watcher.readIncrementalForTesting()
            let observedAt = clock.now()
            let read = try #require(watcher.recordSimulatedRead(channelId: channel))
            #expect(read.tenantHost == host)
            #expect(read.accountGeneration == 7)
            #expect(read.observedAt == observedAt)
            #expect(read.clockGeneration == watcher.captureReadClockGeneration())
            #expect(watcher.isAlreadyRead(channelId: channel, title: "", deliveredDate: observedAt,
                                          tenantHost: host, accountGeneration: 7))
            #expect(!watcher.isAlreadyRead(channelId: channel, title: "", deliveredDate: observedAt,
                                           tenantHost: host, accountGeneration: 6))
            #expect(!watcher.isAlreadyRead(channelId: "202", title: "", deliveredDate: observedAt,
                                           tenantHost: host, accountGeneration: 7))
        }
    }

    @Test
    func queuedReadCannotCrossTenantSwitch() throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let config = dir.appendingPathComponent("config.json")
            try Data().write(to: log)
            try writeTenant("alpha", to: config)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let callbacks = DispatchQueue(label: "tenant switch test callbacks")
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                callbackQueue: callbacks, apiHostProvider: { resolver.apiHost }
            )
            let receipts = LockedArray<Date>()
            watcher.onEvent = { event in
                if case .allReadBefore(let date, _, _, _) = event { receipts.append(date) }
            }
            watcher.seedForTesting()

            func enqueueReadAcrossSwitch() throws {
                callbacks.suspend()
                defer { callbacks.resume() }
                try append("[info] CountStore.data :: Set\n1 -> 0\n", to: log.path)
                watcher.readIncrementalForTesting()
                let observedAt = clock.now()
                scheduler.advance(by: 1.2, drain: watcher.syncForTesting)
                try #require(watcher.isAlreadyRead(channelId: nil, title: "", deliveredDate: observedAt))
                try writeTenant("beta", to: config)
                watcher.readIncrementalForTesting()
            }

            try enqueueReadAcrossSwitch()
            callbacks.sync {}
            #expect(receipts.isEmpty)
            clock.advance(by: 6)
            let observedAt = clock.now()
            try append("[info] CountStore.data :: Set\n1 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 1.2, drain: watcher.syncForTesting)
            callbacks.sync {}
            #expect(receipts.elements == [observedAt])
        }
    }

    @Test(arguments: [false, true])
    func tenantScopedCacheAfterRestart(switchesTenant: Bool) throws {
        try withTempDirectory { dir in
            let (suiteName, defaults) = makeIsolatedUserDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let log = dir.appendingPathComponent("log.log")
            let config = dir.appendingPathComponent("config.json")
            try writeTenant("alpha", to: config)
            try Data().write(to: log)
            let clock = FakeClock()

            func reopenSettings() throws -> UserDefaultsSettingsStore {
                UserDefaultsSettingsStore(defaults: try #require(UserDefaults(suiteName: suiteName)))
            }
            func makeWatcher(settings: UserDefaultsSettingsStore) -> DoorayLogWatcher {
                let resolver = DoorayDeepLinkResolver(configPath: config.path)
                return DoorayLogWatcher(logDirPath: dir.path, logFilePath: log.path, clock: clock,
                                       settingsStore: settings, callbackQueue: nil,
                                       apiHostProvider: { resolver.apiHost })
            }
            do {
                let watcher = makeWatcher(settings: try reopenSettings())
                watcher.seedForTesting()
                try append("[info] 노티 :: {\"channelId\":\"201\",\"title\":\"Old Room\"}\n", to: log.path)
                watcher.readIncrementalForTesting()
                try #require(watcher.lookupChannelId(forTitle: "Old Room") == "201")
            }
            // Keep the old records on disk as well as in preferences.
            if switchesTenant { try writeTenant("beta", to: config) }
            let settings = try reopenSettings()
            let restarted = makeWatcher(settings: settings)
            restarted.seedForTesting()
            #expect(restarted.lookupChannelId(forTitle: "Old Room") == (switchesTenant ? nil : "201"))
            #expect(settings.load().cachedTitleToChannelId["Old Room"] == (switchesTenant ? nil : "201"))
            guard switchesTenant else { return }
            try append("[info] 노티 :: {\"channelId\":\"301\",\"title\":\"New Room\"}\n", to: log.path)
            restarted.readIncrementalForTesting()
            let secondRestart = makeWatcher(settings: try reopenSettings())
            secondRestart.seedForTesting()
            #expect(secondRestart.lookupChannelId(forTitle: "Old Room") == nil)
            #expect(secondRestart.lookupChannelId(forTitle: "New Room") == "301")
        }
    }

    private func writeTenant(_ name: String, to config: URL) throws {
        try "{\"tenantDomains\":[{\"id\":\"1\",\"default\":true,\"domain\":\"\(name).dooray.com\"}]}"
            .write(to: config, atomically: true, encoding: .utf8)
    }

    @Test("An independent log record ends an unfinished CountStore block",
          arguments: ["[2026-12-02 10:00:02.000] [info]", "[info]"])
    func interruptedSeededCountStoreBlock(prefix: String) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: file.path, allReadConfirmDelay: 1.2,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let observed = LockedArray<Date>()
            watcher.onEvent = { event in
                if case .allReadBefore(let date, _, _, _) = event {
                    observed.append(date)
                }
            }
            try Data("[info] CountStore.data :: Set\n".utf8).write(to: file)
            watcher.seedForTesting()

            try append("\(prefix) OtherStore.data :: Set\n1 -> 0\n", to: file.path)
            watcher.readIncrementalForTesting()
            #expect(observed.isEmpty)
            scheduler.advance(by: 1.2)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 3.0)
            #expect(observed.isEmpty)
        }
    }


    @Test("Finishes a CountStore block split between startup and incremental reading exactly once")
    func completesSeededCountStoreBlock() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: file.path, allReadConfirmDelay: 1.2,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let observed = LockedArray<Date>()
            watcher.onEvent = { event in
                if case .allReadBefore(let date, _, _, _) = event {
                    observed.append(date)
                }
            }
            try Data("[info] CountStore.data :: Set\n".utf8).write(to: file)
            watcher.seedForTesting()
            let zeroTime = clock.now()

            try append("1 -> 0\n", to: file.path)
            watcher.readIncrementalForTesting()
            #expect(observed.isEmpty)
            scheduler.advance(by: 1.2)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 3.0)
            #expect(observed.elements == [zeroTime])
        }
    }

    @Test("Retains a TenantDataStore header and its incomplete value line together when seeding")
    func completesSeededTenantDataBlock() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let logger = StubLogger()
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, logger: logger, callbackQueue: nil)
            let readChannels = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelRead(let channelId, _, _, _, _, _) = event {
                    readChannels.append(channelId)
                }
            }
            try Data("[info] TenantDataStore.data :: Set\n\"\" -> \"55".utf8).write(to: file)
            watcher.seedForTesting()
            #expect(watcher.activeChannelId == nil)

            try append("501\"\n", to: file.path)
            watcher.readIncrementalForTesting()
            try append("\"55501\" -> \"55502\"\n", to: file.path)
            watcher.readIncrementalForTesting()
            #expect(watcher.activeChannelId == "55501")
            #expect(readChannels.elements == ["55501"])
            #expect(logger.messages.filter { $0.contains("event=channelOpened") } == [
                "[dooray-log] level=debug event=channelOpened",
            ])
        }
    }

    enum ReloadMarkerPlacement: Sendable {
        case recentSeed, staleSeed, recentDailySeed, staleDailySeed, live, expiredLive, absent
    }

    @Test("Protects the first room hydration across the seed boundary only for a recent reload",
          arguments: [
              ReloadMarkerPlacement.recentSeed, .staleSeed, .recentDailySeed, .staleDailySeed,
              .live, .expiredLive, .absent,
          ])
    func reloadGuardForSplitStartupHydration(_ placement: ReloadMarkerPlacement) throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let timestamp = DateFormatter()
            timestamp.locale = Locale(identifier: "en_US_POSIX")
            timestamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            let markerTime = try #require(timestamp.date(from: "2026-12-02 10:00:00.000"))
            let clock = FakeClock(initialDate: markerTime)
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: file.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let reads = LockedArray<String>()
            let allReads = LockedArray<Date>()
            watcher.onEvent = { event in
                switch event {
                case .channelRead(let channelId, _, _, _, _, _): reads.append(channelId)
                case .allReadBefore(let at, _, _, _): allReads.append(at)
                default: break
                }
            }

            let marker = "[2026-12-02 10:00:00.000] [info] DEEP LINK :: 특정 경로로 URL 로드 중: https://example.dooray.com/messenger/channel/55501?memberId=1\n"
            let header = "[info] TenantDataStore.data :: Set\n"
            switch placement {
            case .recentSeed, .staleSeed:
                try Data((marker + header).utf8).write(to: file)
                clock.advance(by: placement == .recentSeed ? 1 : 6)
                watcher.seedForTesting()
            case .recentDailySeed, .staleDailySeed:
                let archive = marker + "[info] TenantDataStore.data :: Set\n\"\" -> \"55502\"\n"
                    + "[info] CountStore.data :: Set\n3 -> 0\n"
                try Data(archive.utf8).write(to: dir.appendingPathComponent("2026-12-02.log"))
                try Data(header.utf8).write(to: file)
                clock.advance(by: placement == .recentDailySeed ? 1 : 6)
                watcher.seedForTesting()
            case .live, .expiredLive, .absent:
                try Data().write(to: file)
                watcher.seedForTesting()
                try append((placement == .absent ? "" : marker) + header, to: file.path)
                watcher.readIncrementalForTesting()
                clock.advance(by: placement == .expiredLive ? 6 : 1)
            }
            #expect(reads.isEmpty)
            #expect(watcher.activeChannelId == nil)

            try append("\"\" -> \"55501\"\n", to: file.path)
            watcher.readIncrementalForTesting()
            #expect(watcher.activeChannelId == "55501")

            let isHydration = placement == .recentSeed || placement == .recentDailySeed || placement == .live
            #expect(reads.elements == (isHydration ? [] : ["55501"]))
            #expect(watcher.isAlreadyRead(channelId: "55501", title: "room", deliveredDate: clock.now()) == !isHydration)

            try append("[info] CountStore.data :: Set\n5 -> 3\n", to: file.path)
            watcher.readIncrementalForTesting()
            #expect(reads.elements == (isHydration ? ["55501"] : ["55501", "55501"]))

            let zeroTime = clock.now()
            try append("[info] CountStore.data :: Set\n3 -> 0\n", to: file.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(to: zeroTime.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            #expect(allReads.elements == (isHydration ? [] : [zeroTime]))
            scheduler.advance(to: zeroTime.addingTimeInterval(3), drain: watcher.syncForTesting)
            #expect(allReads.elements == [zeroTime])
        }
    }

    @Test("Does not pair a transition value with a header from a daily or replaced log")
    func discardsBlocksAcrossLogFiles() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let daily = dir.appendingPathComponent("2026-12-01.log")
            let replacement = dir.appendingPathComponent("log.next")
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, callbackQueue: nil)
            let header = Data("[info] TenantDataStore.data :: Set\n".utf8)
            try header.write(to: daily)
            try Data("\"\" -> \"55501\"\n".utf8).write(to: file)
            watcher.seedForTesting()
            #expect(watcher.activeChannelId == nil)

            try append("[info] TenantDataStore.data :: Set\n", to: file.path)
            watcher.readIncrementalForTesting()
            try Data("\"\" -> \"55502\"\n".utf8).write(to: replacement)
            try #require(rename(replacement.path, file.path) == 0)
            watcher.readIncrementalForTesting()
            #expect(watcher.activeChannelId == nil)

            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"55503\"\n", to: file.path)
            watcher.readIncrementalForTesting()
            #expect(watcher.activeChannelId == "55503")
        }
    }

    @Test("TenantDataStore read sync, no-op A->A suppression, 1.5s grace window, and null clear")
    func tenantDataStoreReadSyncAndSuppression() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
            let readMoment = try #require(calendar.date(from: DateComponents(
                year: 2026, month: 12, day: 2, hour: 10, second: 1
            )))
            let clock = FakeClock(initialDate: readMoment)
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                calendar: LogCalendar(current: LockedBox(calendar)),
                scheduler: scheduler,
                callbackQueue: nil
            )

            let readChannels = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelRead(let chId, _, _, _, _, _) = event {
                    readChannels.append(chId)
                }
            }
            watcher.seedForTesting()

            try append("[2026-12-02 10:00:00.000] [info] 노티 :: {\"channelId\":\"55501\",\"title\":\"코어플랫폼\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            try append("[2026-12-02 10:00:01.000] [info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L685-686
            #expect(readChannels.last == "55501")
            #expect(watcher.activeChannelId == "55501")

            let readsAfterOpen = readChannels.count
            try append("[2026-12-02 10:00:01.500] [info] TenantDataStore.data :: Set\n\"55501\" -> \"55501\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L689
            #expect(readChannels.count == readsAfterOpen)

            // PARITY_MATRIX §1.8 L692-693
            #expect(watcher.isAlreadyRead(channelId: "55501", title: "코어플랫폼", deliveredDate: readMoment.addingTimeInterval(1.0)))
            #expect(!watcher.isAlreadyRead(channelId: "55501", title: "코어플랫폼", deliveredDate: readMoment.addingTimeInterval(3.0)))

            let prevReadCount = readChannels.count
            try append("[2026-12-02 10:00:02.000] [info] TenantDataStore.data :: Set\n\"55501\" -> \"null\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L697-698
            #expect(readChannels.count == prevReadCount)
            #expect(watcher.activeChannelId == nil)

            // Also clears on "undefined" and ""
            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.activeChannelId == "55501")
            try append("[info] TenantDataStore.data :: Set\n\"55501\" -> \"undefined\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.activeChannelId == nil)
        }
    }

    @Test("A delayed room transition does not suppress a notification delivered after leaving")
    func delayedRoomOpenPreservesNewerNotification() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let openedAt = try #require(calendar.date(from: DateComponents(
                year: 2026, month: 12, day: 2, hour: 10
            )))
            let clock = FakeClock(initialDate: openedAt)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: file.path, clock: clock,
                scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            try Data().write(to: file)
            watcher.seedForTesting()

            try append("[2026-12-02 10:00:00.000] [info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: file.path)
            clock.advance(by: 1)
            try append("[2026-12-02 10:00:01.000] [info] TenantDataStore.data :: Set\n\"55501\" -> \"55502\"\n", to: file.path)
            clock.advance(by: 3)
            watcher.readIncrementalForTesting()

            #expect(watcher.activeChannelId == "55502")
            #expect(watcher.isAlreadyRead(channelId: "55501", title: "Room A", deliveredDate: openedAt))
            let newerIsRead = watcher.isAlreadyRead(
                channelId: "55501", title: "Room A", deliveredDate: openedAt.addingTimeInterval(3)
            )
            #expect(!newerIsRead, "A delivery at open +3s is newer than the 1.5s room-read grace")
        }
    }

    private struct LogCalendar: CalendarPort {
        let current: LockedBox<Calendar>
        var calendar: Calendar { current.value }
    }

    @Test("Read cutoffs use the new local zone without changing previously parsed records")
    func readCutoffsFollowLocalTimeZoneChanges() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            try Data().write(to: file)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
            let openedAt = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 10)))
            let logCalendar = LogCalendar(current: LockedBox(calendar))
            let clock = FakeClock(initialDate: openedAt)
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: file.path, clock: clock, calendar: logCalendar,
                scheduler: scheduler, callbackQueue: nil
            )
            let roomReads = LockedArray<Date>()
            let allReads = LockedArray<Date>()
            watcher.onEvent = { event in
                switch event {
                case .channelRead(_, _, let observedAt, _, _, _): roomReads.append(observedAt)
                case .allReadBefore(let before, _, _, _): allReads.append(before)
                default: break
                }
            }
            watcher.seedForTesting()

            try append("[2026-12-02 10:00:00.000] [info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: file.path)
            watcher.readIncrementalForTesting()
            try #require(roomReads.elements == [openedAt])

            calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
            logCalendar.current.value = calendar
            clock.advance(by: 6)
            try append("[2026-12-02 19:00:02.000] [info] TenantDataStore.data :: Set\n\"55501\" -> \"55502\"\n", to: file.path)
            watcher.readIncrementalForTesting()

            #expect(roomReads.elements == [openedAt, openedAt.addingTimeInterval(2)])
            #expect(watcher.isAlreadyRead(channelId: "55501", title: "First room", deliveredDate: openedAt))
            #expect(!watcher.isAlreadyRead(channelId: "55501", title: "First room", deliveredDate: openedAt.addingTimeInterval(2)))
            #expect(watcher.isAlreadyRead(channelId: "55502", title: "Second room", deliveredDate: openedAt.addingTimeInterval(3)))
            #expect(!watcher.isAlreadyRead(channelId: "55502", title: "Second room", deliveredDate: openedAt.addingTimeInterval(4)))

            try append("[2026-12-02 19:00:05.000] [info] CountStore.data :: Set\n2 -> 0\n", to: file.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 1.2)
            #expect(allReads.elements == [openedAt.addingTimeInterval(5)])
            #expect(watcher.isAlreadyRead(channelId: "55503", title: "Other room", deliveredDate: openedAt.addingTimeInterval(6)))
            #expect(!watcher.isAlreadyRead(channelId: "55503", title: "Other room", deliveredDate: openedAt.addingTimeInterval(7)))
        }
    }

    @Test("CountStore decrement, transient N->0->N cancel, debounce, DEEP LINK reload guard, and hydration")
    func countStoreReloadGuardAndHydration() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                allReadConfirmDelay: 1.2,
                reloadAllReadConfirmDelay: 3.0,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )

            let readChannels = LockedArray<String>()
            let allReadCount = LockedBox(0)
            watcher.onEvent = { event in
                switch event {
                case .channelMappingDiscovered:
                    break
                case .channelRead(let chId, _, _, _, _, _):
                    readChannels.append(chId)
                case .allRead, .allReadBefore:
                    allReadCount.withLock { $0 += 1 }
                case .channelTransition, .unreadCountIncreased, .threadsOverviewUnreadDecreased, .roomsRead:
                    break
                }
            }
            watcher.seedForTesting()

            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            let readsBeforeCount = readChannels.count
            try append("[info] CountStore.data :: Set\n5 -> 3\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L704-705
            #expect(readChannels.count == readsBeforeCount + 1)
            #expect(readChannels.last == "55501")

            // Transient 107 -> 0 -> 107 in same read chunk must cancel allRead
            let allReadBeforeTransient = allReadCount.value
            try append("[info] CountStore.data :: Set\n107 -> 0\n[info] CountStore.data :: Set\n0 -> 107\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            scheduler.advance(by: 3.5)
            // PARITY_MATRIX §1.8 L711-712
            #expect(allReadCount.value == allReadBeforeTransient)
            #expect(!watcher.isAlreadyRead(channelId: "55599", title: "안읽은방", deliveredDate: clock.now()))

            // Genuine 3 -> 0 without reload marker confirms allRead after 1.2s
            try append("[info] CountStore.data :: Set\n3 -> 0\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L716
            #expect(allReadCount.value == allReadBeforeTransient)
            scheduler.advance(by: 1.2)
            // PARITY_MATRIX §1.8 L718
            #expect(allReadCount.value >= allReadBeforeTransient + 1)

            // Reload-guarded delayed drop: DEEP LINK marker extends delay to 3.0s; recovery before 3.0s cancels allRead
            let allReadBeforeReloadGuard = allReadCount.value
            try append("[info] DEEP LINK :: 특정 경로로 URL 로드 중: https://example.dooray.com/messenger/channel/55501?memberId=1\n[info] CountStore.data :: Set\n107 -> 0\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            scheduler.advance(by: 1.5)
            // PARITY_MATRIX §1.8 L724
            #expect(allReadCount.value == allReadBeforeReloadGuard)
            try append("[info] CountStore.data :: Set\n0 -> 107\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            scheduler.advance(by: 3.5)
            // PARITY_MATRIX §1.8 L727
            #expect(allReadCount.value == allReadBeforeReloadGuard)

            // Post-reload TenantDataStore hydration must wait for actual CountStore decrease before emitting channelRead
            let readsBeforeHydration = readChannels.count
            try append("[info] TenantDataStore.data :: Set\n\"44400\" -> \"55508\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L732-733
            #expect(watcher.activeChannelId == "55508")
            #expect(readChannels.count == readsBeforeHydration)

            try append("[info] CountStore.data :: Set\n107 -> 105\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L735-736
            #expect(readChannels.count == readsBeforeHydration + 1)
            #expect(readChannels.last == "55508")

            try append("[info] TenantDataStore.data :: Set\n\"55508\" -> \"55509\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L738-739
            #expect(readChannels.count == readsBeforeHydration + 2)
            #expect(readChannels.last == "55509")
        }
    }

    @Test("A positive CountStore record written before confirmation cancels transient zero",
          arguments: [false, true])
    func countStoreReboundWrittenBeforeConfirmation(dropsAgain: Bool) throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            try Data().write(to: URL(fileURLWithPath: logPath))
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: logPath,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let confirmations = LockedArray<Date>()
            let restoredCounts = LockedArray<Int>()
            watcher.onEvent = { event in
                switch event {
                case .allReadBefore(let date, _, _, _): confirmations.append(date)
                case .allRead: confirmations.append(clock.now())
                case .unreadCountIncreased(_, let newCount): restoredCounts.append(newCount)
                default: break
                }
            }
            watcher.seedForTesting()

            let zeroTime = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: logPath)
            watcher.readIncrementalForTesting()
            let confirmationTime = zeroTime.addingTimeInterval(1.2)
            scheduler.advance(to: confirmationTime.addingTimeInterval(-0.03))
            #expect(confirmations.elements.isEmpty)
            try append("[info] CountStore.data :: Set\n0 -> 107\n", to: logPath)
            if dropsAgain {
                try append("[info] CountStore.data :: Set\n107 -> 0\n", to: logPath)
            }
            // Model the production vnode ingestion delay on the fake clock, not with a real timer.
            scheduler.scheduleOnce(after: 0.06) { watcher.readIncrementalForTesting() }

            scheduler.advance(to: confirmationTime, drain: watcher.syncForTesting)
            #expect(confirmations.elements.isEmpty)
            #expect(!watcher.isAlreadyRead(channelId: "55599", title: "Fixture room", deliveredDate: zeroTime))

            scheduler.advance(to: confirmationTime.addingTimeInterval(0.06), drain: watcher.syncForTesting)
            #expect(restoredCounts.elements == [107])
            #expect(confirmations.elements.isEmpty)

            scheduler.advance(to: confirmationTime.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            #expect(confirmations.elements == (dropsAgain ? [confirmationTime] : []))
        }
    }

    @Test("A write during deadline ingestion must be read before deciding whether zero still holds",
          arguments: [false, true])
    func appendDuringZeroConfirmation(rebounds: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let confirmations = LockedArray<Date>()
            let restoredCounts = LockedArray<Int>()
            watcher.onEvent = { event in
                switch event {
                case .channelTransition:
                    let suffix = rebounds ? "[info] CountStore.data :: Set\n0 -> 107\n" : "[info] unrelated output\n"
                    do {
                        try append(suffix, to: log.path)
                    } catch {
                        Issue.record("Could not append the concurrent log record: \(error)")
                    }
                case .allReadBefore(let date, _, _, _): confirmations.append(date)
                case .unreadCountIncreased(_, let count): restoredCounts.append(count)
                default: break
                }
            }
            watcher.seedForTesting()

            let zeroTime = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: log.path)

            scheduler.advance(to: zeroTime.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            #expect(watcher.activeChannelId == "55501")
            #expect(confirmations.elements.isEmpty)
            #expect(restoredCounts.elements.isEmpty)

            watcher.readIncrementalForTesting()
            #expect(confirmations.elements == (rebounds ? [] : [zeroTime]))
            #expect(restoredCounts.elements == (rebounds ? [107] : []))
            #expect(watcher.isAlreadyRead(channelId: "55599", title: "Other room", deliveredDate: zeroTime) == !rebounds)
            watcher.readIncrementalForTesting()
            #expect(confirmations.elements == (rebounds ? [] : [zeroTime]))
        }
    }

    enum SplitCountRebound: Sendable {
        case marker, headerNewline, betweenLines, value, valueNewline
    }

    @Test("A split CountStore rebound cannot confirm zero before either line finishes",
          arguments: [SplitCountRebound.marker, .headerNewline, .betweenLines, .value, .valueNewline])
    func splitCountStoreRebound(_ split: SplitCountRebound) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let confirmations = LockedArray<Date>()
            let restoredCounts = LockedArray<Int>()
            watcher.onEvent = { event in
                switch event {
                case .allReadBefore(let date, _, _, _): confirmations.append(date)
                case .unreadCountIncreased(_, let newCount): restoredCounts.append(newCount)
                default: break
                }
            }
            watcher.seedForTesting()

            let zeroTime = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            let deadline = zeroTime.addingTimeInterval(1.2)
            scheduler.advance(to: deadline.addingTimeInterval(-0.03))
            let (prefix, suffix) = switch split {
            case .marker: ("[info] CountSto", "re.data :: Set\n0 -> 107\n")
            case .headerNewline: ("[info] CountStore.data :: Set", "\n0 -> 107\n")
            case .betweenLines: ("[info] CountStore.data :: Set\n", "0 -> 107\n")
            case .value: ("[info] CountStore.data :: Set\n0 -> 1", "07\n")
            case .valueNewline: ("[info] CountStore.data :: Set\n0 -> 107", "\n")
            }
            try append(prefix, to: log.path)
            if split == .value { watcher.readIncrementalForTesting() }

            scheduler.advance(to: deadline, drain: watcher.syncForTesting)
            #expect(confirmations.elements.isEmpty)
            let alreadyRead = watcher.isAlreadyRead(channelId: "55599", title: "Fixture room", deliveredDate: zeroTime)
            #expect(!alreadyRead)
            #expect(restoredCounts.elements.isEmpty)

            // The original deadline can pass without the writer finishing either line.
            scheduler.advance(by: 2, drain: watcher.syncForTesting)
            #expect(confirmations.elements.isEmpty)
            try append(suffix, to: log.path)
            watcher.readIncrementalForTesting()
            #expect(restoredCounts.elements == [107])
            #expect(confirmations.elements.isEmpty)

            let laterZero = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(to: laterZero.addingTimeInterval(1.19), drain: watcher.syncForTesting)
            #expect(confirmations.elements.isEmpty)
            scheduler.advance(to: laterZero.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            #expect(confirmations.elements == [laterZero])
        }
    }

    enum ZeroCountTail: Sendable {
        case unrelatedPartial, otherBlock, notificationText, unfinishedCount, abandonedCount
    }

    @Test("Genuine zero confirms once unrelated or zero-count bytes are accounted for",
          arguments: [ZeroCountTail.unrelatedPartial, .otherBlock, .notificationText, .unfinishedCount, .abandonedCount])
    func genuineZeroWithTrailingLogBytes(_ tail: ZeroCountTail) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let confirmations = LockedArray<Date>()
            watcher.onEvent = { event in
                if case .allReadBefore(let date, _, _, _) = event { confirmations.append(date) }
            }
            watcher.seedForTesting()

            let zeroTime = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            let deadline = zeroTime.addingTimeInterval(1.2)
            scheduler.advance(to: deadline.addingTimeInterval(-0.03))
            let (prefix, suffix, waits) = switch tail {
            case .unrelatedPartial: ("[info] unrelated output", "\n", false)
            case .otherBlock: ("[info] TenantDataStore.data :: Set\n\"\" -> \"555", "01\"\n", false)
            case .notificationText: ("[info] 노티 :: {\"title\":\"CountStore.data :: Set", "\"}\n", false)
            case .unfinishedCount: ("[info] CountStore.data :: Set\n0 -> ", "0\n", true)
            case .abandonedCount: ("[info] CountStore.data :: Set\n", "[info] unrelated output\n", true)
            }
            try append(prefix, to: log.path)
            #expect(confirmations.elements.isEmpty)

            scheduler.advance(to: deadline, drain: watcher.syncForTesting)
            #expect(confirmations.elements == (waits ? [] : [zeroTime]))

            try append(suffix, to: log.path)
            watcher.readIncrementalForTesting()
            #expect(confirmations.elements == [zeroTime])
            scheduler.advance(by: 4, drain: watcher.syncForTesting)
            #expect(confirmations.elements == [zeroTime])
        }
    }

    @Test("Room reads written to the live log survive rotation across debounce",
          arguments: [false, true])
    func liveRoomReadAcrossRotationDebounce(rotateBeforeIngestion: Bool) throws {
        try withTempDirectory { dir in
            let live = dir.appendingPathComponent("log.log")
            let rotated = dir.appendingPathComponent("2026-12-02.log")
            let replacement = dir.appendingPathComponent("log.next")
            try Data("[info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n".utf8).write(to: live)
            try Data("09\"\n[info] TenantDataStore.data :: Set\n\"55502\" -> \"55503\"\n".utf8).write(to: replacement)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: live.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let reads = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelRead(let channelID, _, _, _, _, _) = event { reads.append(channelID) }
            }
            watcher.seedForTesting()
            try #require(watcher.activeChannelId == "55501")

            try append("[info] TenantDataStore.data :: Set\n\"55501\" -> \"55502\"\n", to: live.path)
            // Model the vnode debounce without wall-clock or delivery-order dependencies.
            scheduler.scheduleOnce(after: 0.06) { watcher.readIncrementalForTesting() }
            if !rotateBeforeIngestion {
                scheduler.advance(by: 0.06)
                try #require(reads.elements == ["55502"])
            } else {
                scheduler.advance(by: 0.03)
                try #require(reads.isEmpty)
            }

            try append("[info] TenantDataStore.data :: Set\n\"55502\" -> \"555", to: live.path)
            try #require(rename(live.path, rotated.path) == 0)
            try #require(rename(replacement.path, live.path) == 0)
            scheduler.scheduleOnce(after: 0.06) { watcher.readIncrementalForTesting() }
            scheduler.advance(by: 0.06)
            try #require(watcher.activeChannelId == "55503")
            #expect(reads.elements == ["55502", "55503"])
        }
    }

    enum ReloadAcrossRotation: Sendable {
        case observed, drained, atWindowEnd, expired, future, consumed, absent
    }

    @Test("A complete recent reload marker survives inode replacement until the first room restores",
          arguments: [ReloadAcrossRotation.observed, .drained, .atWindowEnd, .expired, .future, .consumed, .absent])
    func reloadHydrationAcrossRotation(_ placement: ReloadAcrossRotation) throws {
        try withTempDirectory { dir in
            let live = dir.appendingPathComponent("log.log")
            let rotated = dir.appendingPathComponent("log.log.old")
            let replacement = dir.appendingPathComponent("log.next")
            try Data().write(to: live)
            let timestamp = DateFormatter()
            timestamp.locale = Locale(identifier: "en_US_POSIX")
            timestamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            let markerText = "2026-12-02 10:00:00.000"
            let markerTime = try #require(timestamp.date(from: markerText))
            let clock = FakeClock(initialDate: markerTime)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: live.path, clock: clock,
                scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let reads = LockedArray<String>()
            let transitions = LockedArray<String>()
            watcher.onEvent = { event in
                switch event {
                case .channelRead(let id, _, _, _, _, _): reads.append(id)
                case .channelTransition(let transition): transitions.append(transition.toChannelId)
                default: break
                }
            }
            watcher.seedForTesting()

            if placement != .absent {
                try append("[\(markerText)] [info] DEEP LINK :: loading room\n", to: live.path)
            }
            if placement == .consumed {
                try append("[info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: live.path)
            }
            if placement != .drained { watcher.readIncrementalForTesting() }
            try #require(reads.isEmpty)

            let hydrationDelay: TimeInterval = switch placement {
            case .atWindowEnd: 5
            case .expired: 5.001
            case .future: -0.001
            default: 1
            }
            let roomTime = markerTime.addingTimeInterval(hydrationDelay)
            // Read the file outside the reload window. The transition carries its own observation time.
            clock.advance(by: 8)
            let roomHeader = "[\(timestamp.string(from: roomTime))] [info] TenantDataStore.data :: Set\n"
            try Data((roomHeader + "\"\" -> \"55502\"\n").utf8).write(to: replacement)
            try #require(rename(live.path, rotated.path) == 0)
            try #require(rename(replacement.path, live.path) == 0)
            watcher.readIncrementalForTesting()
            watcher.readIncrementalForTesting()

            let isHydration = placement == .observed || placement == .drained || placement == .atWindowEnd
            #expect(watcher.activeChannelId == "55502")
            #expect(transitions.elements == (placement == .consumed ? ["55501", "55502"] : ["55502"]))
            #expect(reads.elements == (isHydration ? [] : ["55502"]))
            #expect(watcher.isAlreadyRead(channelId: "55502", title: "Room", deliveredDate: roomTime) == !isHydration)

            try append("[info] CountStore.data :: Set\n5 -> 3\n", to: live.path)
            try append("[info] TenantDataStore.data :: Set\n\"55502\" -> \"55503\"\n", to: live.path)
            watcher.readIncrementalForTesting()
            watcher.readIncrementalForTesting()
            #expect(reads.elements == (isHydration ? ["55502", "55503"] : ["55502", "55502", "55503"]))
        }
    }

    enum LiveLogReplacement: Sendable {
        case immediate, missing, directory, gapThenRestore
    }

    @Test("Rotation or a failed live read cannot confirm an old zero",
          arguments: [LiveLogReplacement.immediate, .missing, .directory, .gapThenRestore])
    func rotationCannotConfirmOldZero(_ replacementKind: LiveLogReplacement) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            let archived = dir.appendingPathComponent("log.log.old")
            let replacement = dir.appendingPathComponent("log.log.next")
            try Data().write(to: log)
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let confirmations = LockedArray<Date>()
            let restoredCounts = LockedArray<Int>()
            watcher.onEvent = { event in
                switch event {
                case .allReadBefore(let date, _, _, _): confirmations.append(date)
                case .allRead: confirmations.append(clock.now())
                case .unreadCountIncreased(_, let newCount): restoredCounts.append(newCount)
                default: break
                }
            }
            watcher.seedForTesting()

            let zeroTime = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            let confirmationTime = zeroTime.addingTimeInterval(1.2)
            scheduler.advance(to: confirmationTime.addingTimeInterval(-0.03), drain: watcher.syncForTesting)
            try #require(confirmations.elements.isEmpty)

            try "[info] CountStore.data :: Set\n0 -> 107\n".write(to: replacement, atomically: false, encoding: .utf8)
            if replacementKind == .immediate {
                try #require(rename(replacement.path, log.path) == 0)
            } else {
                try FileManager.default.moveItem(at: log, to: archived)
                if replacementKind == .directory {
                    try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
                } else if replacementKind == .gapThenRestore {
                    watcher.readIncrementalForTesting()
                    try FileManager.default.moveItem(at: archived, to: log)
                }
            }
            scheduler.advance(to: confirmationTime, drain: watcher.syncForTesting)
            #expect(confirmations.elements.isEmpty)
            let alreadyRead = watcher.isAlreadyRead(channelId: "55599", title: "Fixture room", deliveredDate: zeroTime)
            #expect(!alreadyRead)

            if replacementKind != .immediate {
                if replacementKind == .directory { try FileManager.default.removeItem(at: log) }
                try #require(rename(replacement.path, log.path) == 0)
                watcher.readIncrementalForTesting()
            }
            #expect(restoredCounts.elements == [107])

            let newZeroTime = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(to: newZeroTime.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            #expect(confirmations.elements.last == newZeroTime)
        }
    }

    @Test("All-read confirmation requires the same live inode to remain readable", arguments: [false, true])
    func permissionLossCannotConfirmOldZero(revokeReadPermission: Bool) throws {
        try withTempDirectory { dir in
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let confirmations = LockedArray<Date>()
            watcher.onEvent = { event in
                if case .allReadBefore(let observedAt, _, _, _) = event { confirmations.append(observedAt) }
            }
            watcher.seedForTesting()

            let oldZero = clock.now()
            try append("[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            let snapshot = StatSnapshot.capture(path: log.path)
            scheduler.advance(by: 1.17, drain: watcher.syncForTesting)
            try #require(confirmations.elements.isEmpty)
            if revokeReadPermission {
                try #require(chmod(log.path, 0) == 0)
                let fd = open(log.path, O_RDONLY)
                let openError = errno
                if fd >= 0 { close(fd) }
                try #require(fd == -1 && openError == EACCES)
            }
            #expect(StatSnapshot.capture(path: log.path).inode == snapshot.inode)
            scheduler.advance(to: oldZero.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            let expected = revokeReadPermission ? [] : [oldZero]
            #expect(confirmations.elements == expected)
            #expect(watcher.isAlreadyRead(channelId: "55599", title: "Fixture room", deliveredDate: oldZero)
                    == !revokeReadPermission)

            try #require(chmod(log.path, 0o600) == 0)
            try FileHandle(forReadingFrom: log).close()
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 2, drain: watcher.syncForTesting)
            #expect(confirmations.elements == expected)
            #expect(watcher.isAlreadyRead(channelId: "55599", title: "Fixture room", deliveredDate: oldZero)
                    == !revokeReadPermission)

            let newZero = clock.now()
            try append("[info] CountStore.data :: Set\n0 -> 107\n[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(to: newZero.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            #expect(confirmations.elements == expected + [newZero])
        }
    }

    @Test("Inode rotation, truncation reset, and startup seeding from YYYY-MM-DD.log")
    func rotationTruncationAndDailySeeding() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.seedForTesting()

            try append("[info] 노티 :: {\"channelId\":\"55501\",\"title\":\"기존방\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            // APFS rename() inode rotation
            let rotatedNext = dir.appendingPathComponent("log.log.next").path
            let longPadding = String(repeating: "a", count: 250)
            let rotatedContent = "[info] # \(longPadding)\n[info] 노티 :: {\"channelId\":\"55502\",\"title\":\"회전방\"}\n"
            try rotatedContent.write(toFile: rotatedNext, atomically: false, encoding: .utf8)
            #expect(rename(rotatedNext, logPath) == 0)

            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L749
            #expect(watcher.lookupChannelId(forTitle: "회전방") == "55502")

            // File truncation (size < offset)
            let shrunkContent = "[info] 노티 :: {\"channelId\":\"55503\",\"title\":\"축소방\"}\n"
            let fh = try #require(FileHandle(forWritingAtPath: logPath))
            try fh.truncate(atOffset: 0)
            try fh.write(contentsOf: Data(shrunkContent.utf8))
            try fh.close()

            watcher.readIncrementalForTesting(emitEvents: true)
            // PARITY_MATRIX §1.8 L759
            #expect(watcher.lookupChannelId(forTitle: "축소방") == "55503")

            // Startup seeding from newest YYYY-MM-DD.log
            try withTempDirectory { seedDir in
                let dailyPath = seedDir.appendingPathComponent("2026-12-01.log").path
                try "[info] 노티 :: {\"channelId\":\"55509\",\"title\":\"어제대화방\"}\n"
                    .write(toFile: dailyPath, atomically: true, encoding: .utf8)

                let settings = InMemorySettingsStore()
                let seedWatcher = DoorayLogWatcher(
                    logDirPath: seedDir.path,
                    logFilePath: seedDir.appendingPathComponent("log.log").path,
                    clock: clock,
                    scheduler: scheduler,
                    settingsStore: settings,
                    callbackQueue: nil
                )
                seedWatcher.seedForTesting()
                // PARITY_MATRIX §1.8 L769
                #expect(seedWatcher.lookupChannelId(forTitle: "어제대화방") == "55509")
                #expect(settings.load().cachedTitleToChannelId["어제대화방"] == "55509")
            }
        }
    }

    @Test("Truncation followed by regrowth before polling still discovers replacement records",
          arguments: [false, true])
    func truncationFollowedByRegrowth(addTail: Bool) throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            let initial = Data("[info] 노티 :: {\"channelId\":\"55501\",\"title\":\"Old room\"}\n".utf8)
            let replacement = Data("[info] 노티 :: {\"channelId\":\"55502\",\"title\":\"New room\"}\n".utf8)
            try #require(initial.count == replacement.count)
            FileManager.default.createFile(atPath: logPath, contents: initial)

            let clock = FakeClock()
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: logPath, clock: clock,
                scheduler: FakeScheduler(clock: clock), settingsStore: InMemorySettingsStore(),
                callbackQueue: nil
            )
            let discoveries = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelMappingDiscovered(_, let id, _, _) = event { discoveries.append(id) }
            }
            watcher.seedForTesting()
            try #require(watcher.lookupChannelId(forTitle: "Old room") == "55501")

            let file = try #require(FileHandle(forWritingAtPath: logPath))
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: replacement)
            if addTail {
                try file.write(contentsOf: Data("[info] 노티 :: {\"channelId\":\"55503\",\"title\":\"Tail room\"}\n".utf8))
            }
            try file.close()

            watcher.readIncrementalForTesting()
            #expect(watcher.lookupChannelId(forTitle: "New room") == "55502")
            #expect(discoveries.elements == (addTail ? ["55502", "55503"] : ["55502"]))
        }
    }

    @Test(arguments: [false, true])
    func restartPreservesKnownTitleAmbiguity(retainOlderEvidence: Bool) throws {
        try withTempDirectory { dir in
            let (suiteName, defaults) = makeIsolatedUserDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let log = dir.appendingPathComponent("log.log")
            let title = "Team | Shared Topic"
            let first = "[info] 노티 :: {\"channelId\":\"201\",\"title\":\"\(title)\"}\n"
            let second = "[info] 노티 :: {\"channelId\":\"202\",\"title\":\"\(title)\"}\n"
            let unique = "[info] 노티 :: {\"channelId\":\"203\",\"title\":\"Control Room\"}\n"
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)

            func makeWatcher(defaults: UserDefaults) -> DoorayLogWatcher {
                DoorayLogWatcher(logDirPath: dir.path, logFilePath: log.path,
                                 clock: clock, scheduler: scheduler,
                                 settingsStore: UserDefaultsSettingsStore(defaults: defaults),
                                 callbackQueue: nil)
            }

            do {
                try (first + unique).write(to: log, atomically: true, encoding: .utf8)
                let watcher = makeWatcher(defaults: defaults)
                watcher.seedForTesting()
                try #require(watcher.lookupChannelId(forTitle: title) == "201")

                try append(second, to: log.path)
                watcher.readIncrementalForTesting()
                try #require(watcher.lookupChannelId(forTitle: title) == nil)

                if retainOlderEvidence {
                    let daily = dir.appendingPathComponent("2026-12-01.log")
                    try first.write(to: daily, atomically: true, encoding: .utf8)
                }
                try second.write(to: log, atomically: true, encoding: .utf8)
                watcher.readIncrementalForTesting()
                try #require(watcher.lookupChannelId(forTitle: title) == nil)
            }

            let reopenedDefaults = try #require(UserDefaults(suiteName: suiteName))
            let restarted = makeWatcher(defaults: reopenedDefaults)
            restarted.seedForTesting()
            #expect(restarted.lookupChannelId(forTitle: "Control Room") == "203")
            #expect(restarted.lookupChannelId(forTitle: title) == nil)
        }
    }

    @Test("1 MB partial buffer cap, 500-entry title prune keeping Dooray! News, and 200-entry read prune")
    func bufferCapAndPrunes() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore()
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                settingsStore: settings,
                callbackQueue: nil
            )
            watcher.seedForTesting()

            // 1. Over-1MB line without newline is dropped cleanly without poisoning subsequent valid lines
            let oversized = Data(repeating: 0x41, count: 1_048_577)
            try appendData(oversized, to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            try append("\n[info] 노티 :: {\"channelId\":\"77701\",\"title\":\"오버플로우이후방\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.lookupChannelId(forTitle: "오버플로우이후방") == "77701")

            // 2. 500-entry title cache prune preserves "Dooray! News" even if oldest
            try append("[info] 노티 :: {\"channelId\":\"10000\",\"title\":\"Dooray! News\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            for idx in 1...520 {
                clock.advance(by: 1)
                try append("[info] 노티 :: {\"channelId\":\"\(20_000 + idx)\",\"title\":\"채널-\(idx)\"}\n", to: logPath)
            }
            try append("[info] 노티 :: {\"channelId\":\"77702\",\"title\":\"채널-520\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.lookupChannelId(forTitle: "Dooray! News") == "10000")
            #expect(watcher.lookupChannelId(forTitle: "채널-1") == nil)
            #expect(watcher.lookupChannelId(forTitle: "채널-519") == "20519")
            #expect(watcher.isTitleMappingAmbiguous("채널-520"))
            let cached = settings.load()
            #expect(cached.cachedAmbiguousTitles == ["채널-520"])
            #expect(cached.cachedTitleToChannelId.count + cached.cachedAmbiguousTitles.count == 500)

            // 3. Prune legacy room hints older than 12 hours after 200 entries.
            let oldTime = clock.now()
            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"90001\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            try #require(watcher.isAlreadyRead(channelId: "90001", title: "없는방", deliveredDate: oldTime))
            clock.advance(by: 43_201) // > 12h
            for idx in 1...205 {
                try append("[info] TenantDataStore.data :: Set\n\"\" -> \"\(80_000 + idx)\"\n", to: logPath)
                watcher.readIncrementalForTesting(emitEvents: true)
            }
            #expect(!watcher.isAlreadyRead(channelId: "90001", title: "없는방", deliveredDate: oldTime))
            #expect(watcher.isAlreadyRead(channelId: "80205", title: "없는방", deliveredDate: clock.now()))
        }
    }

    @Test("Thread candidates from startup and new notifications retain distinct IDs even for identical titles")
    func threadCandidatesFromLog() throws {
        try withTempDirectory { dir in
            let path = dir.appendingPathComponent("log.log").path
            try """
            [info] 노티 :: {"channelId":"201","title":"개발 | 동일 주제"}
            [info] 노티 :: {"channelId":"202","title":"개발 | 동일 주제"}
            [info] 노티 :: {"channelId":"203","title":"개발"}

            """.write(toFile: path, atomically: true, encoding: .utf8)
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: path, callbackQueue: nil)
            let candidates = LockedArray<String>()
            watcher.onThreadCandidates = { ids, _ in for id in ids { candidates.append(id) } }
            watcher.seedForTesting()
            #expect(Set(candidates.elements) == ["201", "202"])
            try append("[info] 노티 :: {\"channelId\":\"204\",\"title\":\"개발 | 새 글\"}\n", to: path)
            watcher.readIncrementalForTesting()
            #expect(candidates.last == "204")
        }
    }

    @Test("Truncated 128-char thread title resolves thread channelId and read-suppression instead of parent room")
    func truncatedThreadTitleLookupAndReadSuppression() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.seedForTesting()

            let parentRoom = "서버 배포 도구 (DEPLOY/CI)"
            let fullThreadTitle = "서버 배포 도구 (DEPLOY/CI) | [릴리즈 작업 TASK-412](https://example.dooray.com/task/412)에서 배포 전 검증이 정상적으로 완료되었는지 담당자 확인 요청드립니다. 추가 세부 내역이 이어지는 매우 긴 글타래 제목입니다."
            let truncated128 = String(fullThreadTitle.prefix(128))

            try append("[info] 노티 :: {\"channelId\":\"9001000000000001001\",\"title\":\"\(parentRoom)\"}\n", to: logPath)
            try append("[info] 노티 :: {\"channelId\":\"9001000000000002002\",\"title\":\"\(fullThreadTitle)\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            #expect(watcher.lookupChannelId(forTitle: truncated128) == "9001000000000002002")
            #expect(watcher.lookupChannelId(forTitle: parentRoom) == "9001000000000001001")

            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"9001000000000002002\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.isAlreadyRead(channelId: nil, title: truncated128, deliveredDate: clock.now()))
            #expect(!watcher.isAlreadyRead(channelId: nil, title: parentRoom, deliveredDate: clock.now()))
        }
    }

    @Test(arguments: [false, true])
    func completePrefixRoomTitleDoesNotInheritAnotherRoomsReadState(mapLongerTitle: Bool) throws {
        try withTempDirectory { dir in
            let path = dir.appendingPathComponent("log.log").path
            let short = String(repeating: "a", count: 80)
            let long = short + String(repeating: "b", count: 41)
            let (mapped, unknown) = mapLongerTitle ? (long, short) : (short, long)
            try """
            [info] 노티 :: {"channelId":"201","title":"\(mapped)"}

            """.write(toFile: path, atomically: true, encoding: .utf8)

            let clock = FakeClock()
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: path, clock: clock,
                                           scheduler: FakeScheduler(clock: clock), callbackQueue: nil)
            watcher.seedForTesting()
            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: path)
            watcher.readIncrementalForTesting(emitEvents: true)

            #expect(watcher.lookupChannelId(forTitle: unknown) == nil)
            #expect(!watcher.isAlreadyRead(channelId: nil, title: unknown, deliveredDate: clock.now()))
            #expect(watcher.isAlreadyRead(channelId: nil, title: mapped, deliveredDate: clock.now()))
        }
    }

    @Test("A 128-unit title shared by an exact and a truncated candidate cannot suppress unread alerts",
          arguments: [false, true])
    func exactAndTruncatedThreadTitleCollision(hasTenantPrefix: Bool) throws {
        try withTempDirectory { dir in
            let path = dir.appendingPathComponent("log.log").path
            let bareTitle = "Team | " + String(repeating: "x", count: 121)
            let boundary = (hasTenantPrefix ? "[TENANT] " : "") + bareTitle
            let longer = bareTitle + " II"
            try """
            [info] 노티 :: {"channelId":"202","title":"\(longer)"}

            """.write(toFile: path, atomically: true, encoding: .utf8)

            let clock = FakeClock()
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: path,
                clock: clock,
                scheduler: FakeScheduler(clock: clock),
                callbackQueue: nil
            )
            watcher.seedForTesting()
            #expect(watcher.lookupChannelId(forTitle: boundary) == "202")

            try append("[info] 노티 :: {\"channelId\":\"201\",\"title\":\"\(boundary)\"}\n", to: path)
            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: path)
            watcher.readIncrementalForTesting(emitEvents: true)

            #expect(watcher.lookupChannelId(forTitle: boundary) == nil)
            #expect(watcher.isTitleMappingAmbiguous(boundary))
            #expect(!watcher.isAlreadyRead(channelId: nil, title: boundary, deliveredDate: clock.now()))
            #expect(watcher.isAlreadyRead(channelId: "201", title: boundary, deliveredDate: clock.now()))
            #expect(!watcher.isAlreadyRead(channelId: "202", title: boundary, deliveredDate: clock.now()))
            #expect(watcher.lookupChannelId(forTitle: longer) == "202")
        }
    }

    @Test("OS-truncated thread title with `$$` resolves the thread channelId although the `노티 ::` log line records `$`")
    func dollarCollapsedThreadTitleLookup() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.seedForTesting()

            let parentRoom = "개발팀 공지방"
            let osFullTitle = "\(parentRoom) | ★☆긴급 점검 안내☆★ 배포 비용 $$절감$$ 관련\n☞오늘 18시 이후☜ 서버 재시작 예정이며 관련 서비스가 잠시 중단됩니다 ♬참고♬ 바랍니다!!\n※주의※ 작업 중 배포 금지 ◈문의는 담당자에게◈\n☞ https://example.com/notice/maintenance-2026 ☜"
            let osBannerTitle = String(decoding: Array(osFullTitle.utf16.prefix(128)), as: UTF16.self)
            let loggedTitle = osFullTitle.replacingOccurrences(of: "$$", with: "$")

            func notiLine(channelId: String, title: String) throws -> String {
                let json = try JSONSerialization.data(withJSONObject: ["channelId": channelId, "title": title])
                return "[info] 노티 :: \(String(decoding: json, as: UTF8.self))\n"
            }
            try append(try notiLine(channelId: "9001000000000001001", title: parentRoom), to: logPath)
            try append(try notiLine(channelId: "9001000000000003003", title: loggedTitle), to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            #expect(watcher.lookupChannelId(forTitle: osBannerTitle) == "9001000000000003003")
            #expect(watcher.lookupChannelId(forTitle: osFullTitle) == "9001000000000003003")
            #expect(watcher.lookupChannelId(forTitle: parentRoom) == "9001000000000001001")

            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"9001000000000003003\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.isAlreadyRead(channelId: nil, title: osBannerTitle, deliveredDate: clock.now()))
        }
    }

    @Test("Step 4 audit: allRead stamps zeroObservedAt, clears on unread increase, and does not swallow interleaved timestamped lines")
    func zeroObservedAtClearOnIncreaseAndInterleavedLineGuard() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            watcher.seedForTesting()

            let tZero = clock.now()
            try append("[info] CountStore.data :: Set\n2 -> 0\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            // Confirm at tZero + 1.2s: lastAllReadAt must be anchored at tZero (not tZero + 1.2s),
            // so a fresh alert delivered at tZero + 2.0s (past tZero + 1.5s grace) is NOT suppressed.
            scheduler.advance(by: 1.2)
            let postGraceArrival = tZero.addingTimeInterval(2.0)
            #expect(!watcher.isAlreadyRead(channelId: "1234", title: "신규방", deliveredDate: postGraceArrival))

            // Even within tZero + 1.0s, once CountStore jumps 0 -> 1, lastAllReadAt clears so new unread alert isn't suppressed.
            let midGraceArrival = tZero.addingTimeInterval(1.0)
            #expect(watcher.isAlreadyRead(channelId: "1234", title: "신규방", deliveredDate: midGraceArrival))
            try append("[info] CountStore.data :: Set\n0 -> 1\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(!watcher.isAlreadyRead(channelId: "1234", title: "신규방", deliveredDate: midGraceArrival))

            // Interleaved timestamped line containing " -> " after CountStore.data :: Set must NOT be swallowed
            try append("[info] CountStore.data :: Set\n[info] 노티 :: {\"channelId\":\"55577\",\"title\":\"끼어든방 -> 테스트\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.lookupChannelId(forTitle: "끼어든방 -> 테스트") == "55577")
        }
    }

    @Test("Emits channelTransition and unreadCountIncreased, while skipping channelRead for Dooray threads overview")
    func emitsTransitionsUnreadIncreasesAndSkipsOverviewRead() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )

            let readChannels = LockedArray<String>()
            let transitions = LockedArray<ChannelTransitionRecord>()
            let unreadIncreases = LockedArray<(Int, Int)>()
            let overviewDecreasedCount = LockedBox(0)
            watcher.onEvent = { event in
                switch event {
                case .channelMappingDiscovered, .allRead, .allReadBefore, .roomsRead:
                    break
                case .threadsOverviewUnreadDecreased:
                    overviewDecreasedCount.withLock { $0 += 1 }
                case .channelRead(let chId, _, _, _, _, _):
                    readChannels.append(chId)
                case .channelTransition(let tr):
                    transitions.append(tr)
                case .unreadCountIncreased(let oldCount, let newCount):
                    unreadIncreases.append((oldCount, newCount))
                }
            }
            watcher.seedForTesting()

            try append("[info] 노티 :: {\"channelId\":\"32520001\",\"title\":\"Monitor Alerts\"}\n", to: logPath)
            try append("[info] TenantDataStore.data :: Set\n\"32520001\" -> \"44830001\"\n", to: logPath)
            try append("[info] TenantDataStore.data :: Set\n\"44830001\" -> \"\(AppConstants.doorayThreadsOverviewChannelId)\"\n", to: logPath)
            try append("[info] CountStore.data :: Set\n10 -> 11\n", to: logPath)
            try append("[info] CountStore.data :: Set\n11 -> 10\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            #expect(transitions.elements.count == 2)
            #expect(transitions.elements[0] == ChannelTransitionRecord(
                fromChannelId: "32520001",
                toChannelId: "44830001",
                fromTitle: "Monitor Alerts",
                toKnownTitles: []
            ))
            #expect(transitions.elements[1] == ChannelTransitionRecord(
                fromChannelId: "44830001",
                toChannelId: AppConstants.doorayThreadsOverviewChannelId,
                fromTitle: nil,
                toKnownTitles: []
            ))
            #expect(readChannels.elements == ["44830001"])
            #expect(!readChannels.elements.contains(AppConstants.doorayThreadsOverviewChannelId))
            #expect(unreadIncreases.elements.count == 1)
            #expect(unreadIncreases.elements[0].0 == 10)
            #expect(unreadIncreases.elements[0].1 == 11)
            #expect(overviewDecreasedCount.value == 1)
        }
    }

    @Test("O(1) normalized and tenant-stripped lookup index resolves quickly and prunes cleanly")
    func indexedLookupParityAndPrune() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock()
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: logPath, clock: clock, callbackQueue: nil)
            watcher.seedForTesting()

            try append("[info] 노티 :: {\"channelId\":\"9001\",\"title\":\"[CORP]   개발   대화방\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            #expect(watcher.lookupChannelId(forTitle: "개발 대화방") == "9001")
            #expect(watcher.lookupChannelId(forTitle: "[CORP] 개발\n대화방") == "9001")
            #expect(watcher.lookupChannelId(forTitle: "[OTHER] 개발 대화방") == nil)
        }
    }

    @Test("Milestone 8: longTitleKeys guard and streaming-only seed transitions excluding rotated YYYY-MM-DD.log")
    func longTitleGuardAndStreamingOnlySeedTransitions() throws {
        try withTempDirectory { dir in
            let rotatedPath = dir.appendingPathComponent("2026-12-01.log").path
            let logPath = dir.appendingPathComponent("log.log").path

            let rotatedLines = """
            [2026-12-01 10:00:00] TenantDataStore.data :: Set
            "1111" -> "2222"

            """
            let liveLines = """
            [2026-12-02 09:00:00] TenantDataStore.data :: Set
            "3333" -> "4444"

            """
            FileManager.default.createFile(atPath: rotatedPath, contents: Data(rotatedLines.utf8))
            FileManager.default.createFile(atPath: logPath, contents: Data(liveLines.utf8))

            let seededTransitions = LockedArray<ChannelTransitionRecord>()
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: logPath, callbackQueue: nil)
            watcher.onSeededTransitions = { transitions, _ in
                seededTransitions.append(contentsOf: transitions)
            }
            watcher.seedForTesting()

            // Only streaming log.log transitions should be emitted; rotated daily log transitions are excluded
            #expect(seededTransitions.elements.count == 1)
            #expect(seededTransitions.elements.first?.toChannelId == "4444")

            // Long title (>120 UTF-16 code units) still resolves via O(1) longTitleKeys guard
            let longTitle = "스레드 부모 대화방 | " + String(repeating: "긴스레드제목", count: 25)
            try append("[info] 노티 :: {\"channelId\":\"9002\",\"title\":\"\(longTitle)\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            let truncatedQuery = String(longTitle.prefix(128))
            #expect(watcher.lookupChannelId(forTitle: truncatedQuery) == "9002")
        }
    }
}
