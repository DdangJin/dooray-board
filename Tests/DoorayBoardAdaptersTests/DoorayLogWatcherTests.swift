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
                case .channelRead(let id, let observedAt, let tenantHost, let accountGeneration, _):
                    engine.markObservedChannelRead(channelId: id, observedAt: observedAt,
                                                   tenantHost: tenantHost, accountGeneration: accountGeneration)
                    receipts.append(observedAt)
                default: break
                }
            }

            func delivery(_ seq: Int64, generation: UInt64 = 1, offset: TimeInterval = 0) -> DoorayNotification {
                var item = DoorayNotification(title: "Fixture Room", subtitle: nil, body: "Message \(seq)",
                                              deliveredDate: clock.now().addingTimeInterval(offset), isTest: false,
                                              channelId: "201", channelSeq: seq)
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
                let fresh = DoorayNotification(title: "Room", subtitle: nil, body: "Fresh unread",
                                               deliveredDate: clock.now(), isTest: false, channelId: "201", channelSeq: 1)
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
                case .channelRead(let id, let observedAt, let tenantHost, let generation, _):
                    engine.markObservedChannelRead(channelId: id, observedAt: observedAt,
                                                   tenantHost: tenantHost, accountGeneration: generation)
                default:
                    break
                }
            }
            watcher.seedForTesting()
            try append("[info] ViewUrlStore.data :: Set\n[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: log.path)
            watcher.readIncrementalForTesting()
            try #require(watcher.activeChannelId == room)

            func delivery(sequence: Int64) -> DoorayNotification {
                var item = DoorayNotification(title: "Room", subtitle: nil, body: "Message \(sequence)",
                                              deliveredDate: clock.now(), isTest: false, channelId: room, channelSeq: sequence)
                item.tenantHost = host
                item.roomReadAccountGeneration = 0
                return item
            }
            let read = delivery(sequence: 4)
            let unread = delivery(sequence: 5)
            engine.showBatch([read, unread], bypassFilter: true)
            func visible() -> Set<UUID> { Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
            try #require(visible() == [read.id, unread.id])

            func publishRoomRead(through sequence: Int64) {
                watcher.recordServerRooms([
                    ServerRoom(title: "Room", updatedAt: clock.now(),
                               receipt: RoomReadReceipt(channelId: room, through: sequence)),
                ], tenantHost: host, accountGeneration: 0)
                watcher.syncForTesting()
            }
            publishRoomRead(through: 4)
            try #require(visible() == [unread.id])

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
                let receipt = RoomReadReceipt(channelId: "201", through: 5)
                watcher.recordServerRooms([ServerRoom(title: "Room", updatedAt: cutoff, receipt: receipt)],
                                          tenantHost: host, accountGeneration: 0)
                watcher.syncForTesting()
                clock.advance(by: -3_600)

                var fresh = DoorayNotification(title: "Room", subtitle: nil, body: "Fresh unread",
                                               deliveredDate: clock.now(), isTest: false, channelId: "201", channelSeq: 6)
                fresh.tenantHost = host
                fresh.roomReadAccountGeneration = 0
                var sequenced = DoorayNotification(title: "Room", subtitle: nil, body: "Known read",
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
    func logReadFromBeforeRollbackIsNotReported(allRead: Bool) throws {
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
            let reads = LockedArray<Date>()
            watcher.onEvent = { event in
                switch event {
                case .channelRead(_, let observedAt, _, _, _): reads.append(observedAt)
                case .allReadBefore(let date, _, _, _): reads.append(date)
                default: break
                }
            }
            watcher.seedForTesting()
            watcher.readIncrementalForTesting()

            let line = allRead ? "CountStore.data :: Set\n1 -> 0\n" : "TenantDataStore.data :: Set\n\"\" -> \"201\"\n"
            try append("[2026-12-02 10:00:00.000] [info] \(line)", to: log.path)
            clock.advance(by: -3_600)
            watcher.readIncrementalForTesting()
            if allRead { scheduler.advance(by: 1.2, drain: watcher.syncForTesting) }
            #expect(watcher.activeChannelId == (allRead ? nil : "201"))
            #expect(reads.isEmpty)
        }
    }

    @Test("Buffers a line split inside a multi-byte character until its newline arrives")
    func splitUtf8Line() throws {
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

            let opened = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelTransition(let transition) = event { opened.append(transition.toChannelId) }
            }
            watcher.seedForTesting()

            let record = "[2026-12-02 10:00:00.000] [info] 코어 TenantDataStore.data :: Set\n\"\" -> \"55501\"\n"
            let utf8Data = Data(record.utf8)
            let marker = try #require(record.range(of: "코어")?.lowerBound)
            let byteOffset = record.utf8.distance(from: record.startIndex, to: marker) + 1

            try appendData(Data(utf8Data.prefix(byteOffset)), to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.activeChannelId == nil)

            try appendData(Data(utf8Data.dropFirst(byteOffset)), to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.activeChannelId == "55501")
            #expect(opened.elements == ["55501"])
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
                case .channelRead(let id, _, _, _, _): reads.append(id)
                case .allReadBefore(let date, _, _, _): allReads.append(date)
                default: break
                }
            }
            watcher.seedForTesting()
            try append("[info] TenantDataStore.data :: Set\n\"\" -> \"201\"\n", to: log.path)
            try append("[info] CountStore.data :: Set\n1 -> 0\n[info] TenantDataStore.data :: Set\n", to: log.path)
            watcher.readIncrementalForTesting()
            try #require(reads.elements == ["201"])
            watcher.recordSimulatedRead(channelId: nil)

            try writeTenant("beta", to: config)
            try #require(resolver.apiHost == "beta.dooray.com")
            #expect(watcher.activeChannelId == nil)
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
                title: "Room", subtitle: nil, body: "Previous account alert", deliveredDate: oldZero, isTest: false,
                channelId: "201", channelSeq: 1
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
                title: "Room", subtitle: nil, body: "Incoming alert",
                deliveredDate: oldZero, isTest: false, channelId: "201", channelSeq: 2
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
                accountGeneration.withLock { $0 += 1 }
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
                case .channelRead(let id, let observedAt, let tenantHost, let accountGeneration, _):
                    engine.markObservedChannelRead(channelId: id, observedAt: observedAt,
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
            let sequence = LockedBox(Int64(0))
            func delivery(
                _ body: String, host: String?, channelId: String = "201", account: UInt64? = nil, previousOwner: Bool = false
            ) -> DoorayNotification {
                // A retained thread from the previous owner must not block an ordinary-room hint for the current owner.
                let thread = allRead || previousOwner
                    ? ThreadIdentity(channelId: channelId, parentRoom: "Shared Room", topic: "Shared Topic") : nil
                let title = thread == nil ? "Shared Room" : "Shared Room | Shared Topic"
                let seq = sequence.withLock { value -> Int64 in
                    value += 1
                    return value
                }
                var item = DoorayNotification(title: title, subtitle: nil, body: body, deliveredDate: clock.now(),
                                              isTest: false, channelId: channelId, thread: thread, channelSeq: seq)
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

            try append("[info] CountStore.data :: Set\n3 -> \(allRead ? 0 : 2)\n", to: log.path)
            watcher.readIncrementalForTesting()
            if allRead { scheduler.advance(by: 3, drain: watcher.syncForTesting) }
            let expected: Set<UUID> = allRead ? [alpha.id] : [alpha.id, betaOther.id]
            #expect(visibleIDs() == expected, "A local read removes only matching Beta alerts")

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
                scheduler.advance(by: 1.2, drain: watcher.syncForTesting)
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
                if case .channelRead(let channelId, _, _, _, _) = event {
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
        case recentSeed, staleSeed, live, expiredLive, absent
    }

    @Test("Protects the first room hydration across the seed boundary only for a recent reload",
          arguments: [
              ReloadMarkerPlacement.recentSeed, .staleSeed, .live, .expiredLive, .absent,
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
                case .channelRead(let channelId, _, _, _, _): reads.append(channelId)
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

            let isHydration = placement == .recentSeed || placement == .live
            #expect(reads.elements == (isHydration ? [] : ["55501"]))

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

    @Test("Does not pair a transition value with a header from a replaced log")
    func discardsBlocksAcrossLogFiles() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            let replacement = dir.appendingPathComponent("log.next")
            let watcher = DoorayLogWatcher(logDirPath: dir.path, logFilePath: file.path, callbackQueue: nil)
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

    @Test("TenantDataStore read sync, no-op A->A suppression, and null clear")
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
                if case .channelRead(let chId, _, _, _, _) = event {
                    readChannels.append(chId)
                }
            }
            watcher.seedForTesting()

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

    @Test("A delayed room transition does not clear a message delivered after leaving")
    func delayedRoomOpenPreservesNewerMessage() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("log.log")
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .current
            let openedAt = try #require(calendar.date(from: DateComponents(
                year: 2026, month: 12, day: 2, hour: 10
            )))
            let clock = FakeClock(initialDate: openedAt)
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: file.path, clock: clock,
                scheduler: scheduler, callbackQueue: nil
            )
            let engine = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.onEvent = { event in
                guard case .channelRead(let id, let observedAt, let tenantHost, let accountGeneration, _) = event else { return }
                engine.markObservedChannelRead(channelId: id, observedAt: observedAt,
                                               tenantHost: tenantHost, accountGeneration: accountGeneration)
            }
            try Data().write(to: file)
            watcher.seedForTesting()
            func message(_ seq: Int64, after interval: TimeInterval) -> DoorayNotification {
                DoorayNotification(title: "Room A", subtitle: nil, body: "Message \(seq)",
                                   deliveredDate: openedAt.addingTimeInterval(interval), isTest: false,
                                   channelId: "55501", channelSeq: seq)
            }
            let seen = message(1, after: 0)
            let newer = message(2, after: 3)
            engine.showBatch([seen, newer], bypassFilter: true)

            try append("[2026-12-02 10:00:00.000] [info] TenantDataStore.data :: Set\n\"\" -> \"55501\"\n", to: file.path)
            clock.advance(by: 1)
            try append("[2026-12-02 10:00:01.000] [info] TenantDataStore.data :: Set\n\"55501\" -> \"55502\"\n", to: file.path)
            clock.advance(by: 3)
            watcher.readIncrementalForTesting()

            #expect(watcher.activeChannelId == "55502")
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [newer.id],
                    "A delivery at open +3s is newer than the 1.5s room-read grace")
        }
    }

    private struct LogCalendar: CalendarPort {
        let current: LockedBox<Calendar>
        var calendar: Calendar { current.value }
    }

    @Test("Read times use the new local zone without changing previously parsed records")
    func readTimesFollowLocalTimeZoneChanges() throws {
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
                case .channelRead(_, let observedAt, _, _, _): roomReads.append(observedAt)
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

            try append("[2026-12-02 19:00:05.000] [info] CountStore.data :: Set\n2 -> 0\n", to: file.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 1.2)
            #expect(allReads.elements == [openedAt.addingTimeInterval(5)])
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
                case .channelRead(let chId, _, _, _, _):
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
                if case .channelRead(let channelID, _, _, _, _) = event { reads.append(channelID) }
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
                case .channelRead(let id, _, _, _, _): reads.append(id)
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

            try #require(chmod(log.path, 0o600) == 0)
            try FileHandle(forReadingFrom: log).close()
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 2, drain: watcher.syncForTesting)
            #expect(confirmations.elements == expected)

            let newZero = clock.now()
            try append("[info] CountStore.data :: Set\n0 -> 107\n[info] CountStore.data :: Set\n107 -> 0\n", to: log.path)
            watcher.readIncrementalForTesting()
            scheduler.advance(to: newZero.addingTimeInterval(1.2), drain: watcher.syncForTesting)
            #expect(confirmations.elements == expected + [newZero])
        }
    }

    @Test("Inode rotation and truncation restart reading from the beginning of the file")
    func rotationAndTruncation() throws {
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
            func opening(_ channelId: String) -> String { "[info] TenantDataStore.data :: Set\n\"\" -> \"\(channelId)\"\n" }

            try append(opening("55501"), to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            try #require(watcher.activeChannelId == "55501")

            // APFS rename() inode rotation
            let rotatedNext = dir.appendingPathComponent("log.log.next").path
            let longPadding = String(repeating: "a", count: 250)
            try "[info] # \(longPadding)\n\(opening("55502"))".write(toFile: rotatedNext, atomically: false, encoding: .utf8)
            #expect(rename(rotatedNext, logPath) == 0)

            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.activeChannelId == "55502")

            // File truncation (size < offset)
            let fh = try #require(FileHandle(forWritingAtPath: logPath))
            try fh.truncate(atOffset: 0)
            try fh.write(contentsOf: Data(opening("55503").utf8))
            try fh.close()

            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.activeChannelId == "55503")
        }
    }

    @Test("Truncation followed by regrowth before polling still discovers replacement records",
          arguments: [false, true])
    func truncationFollowedByRegrowth(addTail: Bool) throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            func opening(_ channelId: String, from previous: String = "") -> Data {
                Data("[info] TenantDataStore.data :: Set\n\"\(previous)\" -> \"\(channelId)\"\n".utf8)
            }
            let initial = opening("55501")
            let replacement = opening("55502")
            try #require(initial.count == replacement.count)
            FileManager.default.createFile(atPath: logPath, contents: initial)

            let clock = FakeClock()
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: logPath, clock: clock,
                scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let opened = LockedArray<String>()
            watcher.onEvent = { event in
                if case .channelTransition(let transition) = event { opened.append(transition.toChannelId) }
            }
            watcher.seedForTesting()
            try #require(watcher.activeChannelId == "55501")

            let file = try #require(FileHandle(forWritingAtPath: logPath))
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: replacement)
            if addTail { try file.write(contentsOf: opening("55503", from: "55502")) }
            try file.close()

            watcher.readIncrementalForTesting()
            #expect(opened.elements == (addTail ? ["55502", "55503"] : ["55502"]))
        }
    }

    @Test("A line over 1 MB without a newline is dropped without poisoning the next record")
    func oversizedPartialLineIsDropped() throws {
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

            let oversized = Data(repeating: 0x41, count: 1_048_577)
            try appendData(oversized, to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            try append("\n[info] TenantDataStore.data :: Set\n\"\" -> \"77701\"\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(watcher.activeChannelId == "77701")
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

    @Test("All-read is dated when zero was observed, and a block does not swallow an interleaved timestamped line")
    func zeroObservedAtAndInterleavedLineGuard() throws {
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
            let allReads = LockedArray<Date>()
            let increases = LockedArray<Int>()
            let candidates = LockedArray<String>()
            watcher.onEvent = { event in
                switch event {
                case .allReadBefore(let date, _, _, _): allReads.append(date)
                case .unreadCountIncreased(_, let newCount): increases.append(newCount)
                default: break
                }
            }
            watcher.onThreadCandidates = { ids, _ in candidates.append(contentsOf: ids) }
            watcher.seedForTesting()

            let tZero = clock.now()
            try append("[info] CountStore.data :: Set\n2 -> 0\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            // Confirmed at tZero + 1.2s, but dated tZero: a message delivered in between was not read.
            scheduler.advance(by: 1.2)
            #expect(allReads.elements == [tZero])

            try append("[info] CountStore.data :: Set\n0 -> 1\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(increases.elements == [1])

            // Interleaved timestamped line containing " -> " after CountStore.data :: Set must NOT be swallowed
            try append("[info] CountStore.data :: Set\n[info] 노티 :: {\"channelId\":\"55577\",\"title\":\"끼어든방 | 가 -> 나\"}\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)
            #expect(candidates.elements == ["55577"])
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
                case .allRead, .allReadBefore, .roomsRead:
                    break
                case .threadsOverviewUnreadDecreased:
                    overviewDecreasedCount.withLock { $0 += 1 }
                case .channelRead(let chId, _, _, _, _):
                    readChannels.append(chId)
                case .channelTransition(let tr):
                    transitions.append(tr)
                case .unreadCountIncreased(let oldCount, let newCount):
                    unreadIncreases.append((oldCount, newCount))
                }
            }
            watcher.seedForTesting()

            try append("[info] TenantDataStore.data :: Set\n\"32520001\" -> \"44830001\"\n", to: logPath)
            try append("[info] TenantDataStore.data :: Set\n\"44830001\" -> \"\(AppConstants.doorayThreadsOverviewChannelId)\"\n", to: logPath)
            try append("[info] CountStore.data :: Set\n10 -> 11\n", to: logPath)
            try append("[info] CountStore.data :: Set\n11 -> 10\n", to: logPath)
            watcher.readIncrementalForTesting(emitEvents: true)

            #expect(transitions.elements.count == 2)
            #expect(transitions.elements[0] == ChannelTransitionRecord(
                fromChannelId: "32520001",
                toChannelId: "44830001"
            ))
            #expect(transitions.elements[1] == ChannelTransitionRecord(
                fromChannelId: "44830001",
                toChannelId: AppConstants.doorayThreadsOverviewChannelId
            ))
            #expect(readChannels.elements == ["44830001"])
            #expect(!readChannels.elements.contains(AppConstants.doorayThreadsOverviewChannelId))
            #expect(unreadIncreases.elements.count == 1)
            #expect(unreadIncreases.elements[0].0 == 10)
            #expect(unreadIncreases.elements[0].1 == 11)
            #expect(overviewDecreasedCount.value == 1)
        }
    }

    @Test("Seeded transitions come from the live log only, not from a rotated YYYY-MM-DD.log")
    func seedTransitionsComeFromLiveLog() throws {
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
        }
    }
}
