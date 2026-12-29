@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Ordinary room read sync without the Messenger log")
struct RoomReadSynchronizerTests {
    private static let host = "example.invalid"

    private final class StubResolver: DeepLinkResolverPort, @unchecked Sendable {
        let apiHost: String?
        init(apiHost: String) { self.apiHost = apiHost }
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    private final class StubFetcher: RoomDirectoryFetching, ChannelLogsFetching, @unchecked Sendable {
        let directory = LockedBox<[DoorayRoomSummary]?>([])
        let details = LockedBox<[String: DoorayRoomSummary]>([:])
        let pages = LockedBox<[String: DoorayChannelLogsPage]>([:])
        let names = LockedBox<[String: String]>([:])
        let threads = LockedBox<[DoorayThreadChannelSummary]>([])
        let hasUnreadThreads = LockedBox(false)
        /// Desktop notifications are off, so the message feed asks for no log of its own.
        let account = LockedBox<MessengerNotificationRule.Account?>(.init(desktopNotifications: .off))
        let requests = LockedArray<String>()
        let logRequests = LockedArray<String>()
        let logLimits = LockedArray<Int>()
        let heldDirectory = LockedBox<(@Sendable () -> Void)?>(nil)
        let holdsDirectory = LockedBox(false)
        let heldDetail = LockedBox<(@Sendable () -> Void)?>(nil)
        let holdsDetails = LockedBox(false)
        let heldLog = LockedBox<(@Sendable () -> Void)?>(nil)
        let heldLogRoom = LockedBox<String?>(nil)

        func fetchRooms(
            channelId: String?, expectedHost: String?, expectedAccountGeneration: UInt64?,
            completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
        ) {
            requests.append(channelId ?? "all")
            guard let channelId else {
                let result = directory.value
                if holdsDirectory.value {
                    heldDirectory.withLock { $0 = { completion(result) } }
                } else {
                    completion(result)
                }
                return
            }
            let result = details.value[channelId].map { [$0] }
            if holdsDetails.value {
                heldDetail.withLock { $0 = { completion(result) } }
            } else {
                completion(result)
            }
        }

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, roomScope: RoomRequestScope,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            fetchRecentChannelLogs(channelId: channelId, limit: limit, bypassLogCache: true, completion: completion)
        }

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, bypassLogCache: Bool,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            logRequests.append(channelId)
            logLimits.append(limit)
            let page = pages.value[channelId]
            if heldLogRoom.value == channelId {
                heldLog.withLock { $0 = { completion(page) } }
            } else {
                completion(page)
            }
        }

        func fetchThreadChannels(
            channelIds: [String], expectedHost: String?, completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
        ) {
            completion(DoorayThreadChannelsSnapshot(threads: threads.value.filter { channelIds.contains($0.channelId) }))
        }

        func fetchHasUnreadThreads(roomScope: RoomRequestScope, completion: @escaping @Sendable (Bool) -> Void) {
            completion(hasUnreadThreads.value)
        }

        func fetchNotificationAccount(
            roomScope: RoomRequestScope, completion: @escaping @Sendable (MessengerNotificationRule.Account?) -> Void
        ) {
            completion(account.value)
        }

        func resolveMemberNames(
            memberIds: Set<String>, roomScope: RoomRequestScope,
            completion: @escaping @Sendable ([String: String]) -> Void
        ) {
            resolveMemberNames(memberIds: memberIds, completion: completion)
        }

        func resolveMemberNames(memberIds: Set<String>, completion: @escaping @Sendable ([String: String]) -> Void) {
            completion(names.value.filter { memberIds.contains($0.key) })
        }
    }

    private struct Harness {
        let clock: FakeClock
        let scheduler: FakeScheduler
        let fetcher = StubFetcher()
        let applied = LockedArray<ServerRoom>()
        let completeLists = LockedArray<Bool>()
        let order = LockedArray<String>()
        let logger = StubLogger()
        let accountGeneration = LockedBox(UInt64(0))
        let sync: RoomReadSynchronizer

        init(
            beforeAccountRead: @escaping @Sendable () -> Void = {},
            confirmedAccount: (@Sendable (String?) -> UInt64?)? = nil,
            callbackQueue: DispatchQueue? = nil, clock: FakeClock = FakeClock(),
            scheduler: FakeScheduler? = nil, directoryWatcher: DoorayLogWatcher? = nil,
            publish: @escaping @Sendable (
                [ServerRoom], RoomDirectoryUpdate, @escaping @Sendable (_ accepted: Bool) -> Void
            ) -> Void = { _, _, done in done(true) }
        ) {
            self.clock = clock
            self.scheduler = scheduler ?? FakeScheduler(clock: clock)
            let (applied, completeLists, order) = (applied, completeLists, order)
            sync = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, scheduler: self.scheduler, logger: logger, callbackQueue: callbackQueue,
                directoryWatcher: directoryWatcher, accountGenerationProvider: { [accountGeneration] host in
                    beforeAccountRead()
                    if let confirmedAccount { return confirmedAccount(host) }
                    return accountGeneration.value
                }
            ) { rooms, update, host, _, _, published in
                #expect(host == RoomReadSynchronizerTests.host)
                applied.append(contentsOf: rooms)
                completeLists.append(update == .complete)
                order.append(contentsOf: rooms.map { "read \($0.receipt.channelId)" })
                publish(rooms, update, published)
            }
        }

        func message(_ seq: Int64, in channelId: String, _ title: String, _ body: String, at date: Date) -> DoorayNotification {
            var item = NotificationClassifier.makeNotification(
                title: title, subtitle: nil, body: body, deliveredDate: date, isTest: false, channelId: channelId,
                rule: MentionRule(), channelSeq: seq
            )
            item.tenantHost = RoomReadSynchronizerTests.host
            item.roomReadAccountGeneration = accountGeneration.value
            return item
        }

        func advance(by interval: TimeInterval) {
            scheduler.advance(by: interval, drain: sync.flushForTesting)
        }

        func send(_ signal: RoomSyncSignal) {
            sync.handle(signal, tenantHost: RoomReadSynchronizerTests.host, connectedAccountGeneration: accountGeneration.value)
            sync.flushForTesting()
        }

        func room(
            _ id: String, title: String? = nil, opponent: String? = nil, seq: Int64, read: Int64, unread: Int64? = nil
        ) -> DoorayRoomSummary {
            DoorayRoomSummary(
                channelId: id, kind: opponent != nil ? .direct : .group, title: title, opponentId: opponent,
                seq: seq, readSeq: read, unreadCount: unread ?? max(0, seq - read), updatedAt: clock.now()
            )
        }
    }

    private func entry(_ seq: Int64, room: String, at date: Date, text: String = "기록") -> DoorayChannelLogEntry {
        DoorayChannelLogEntry(
            id: "\(seq)", channelId: room, seq: seq, type: 1, senderId: nil, senderName: "홍길동",
            sentAt: date, text: text, isBotMessage: false, attachment: nil
        )
    }

    private func page(hasPrev: Bool = false, _ entries: DoorayChannelLogEntry...) -> DoorayChannelLogsPage {
        DoorayChannelLogsPage(entries: entries, hasPrev: hasPrev)
    }

    @Test("The room list and each read record the rooms that no notification title can name")
    func roomsWithoutTitleAreCounted() {
        let h = Harness()
        h.fetcher.names.withLock { $0 = ["901": "홍길동"] }
        h.fetcher.directory.withLock {
            $0 = [
                h.room("101", title: "배포 알림", seq: 9, read: 9),
                h.room("102", opponent: "901", seq: 5, read: 5),
                h.room("103", seq: 4, read: 4),
                h.room("104", title: "  ", seq: 3, read: 3),
                // The member lookup returns no name for this one.
                h.room("105", opponent: "902", seq: 2, read: 2),
            ]
        }
        h.send(.connected)
        let loaded = h.logger.messages.filter { $0.contains("event=directoryLoaded") }
        #expect(loaded.count == 1)
        #expect(loaded.first.map { line in
            ["roomCount=5", "untitledRooms=2", "unnamedDirect=1"].allSatisfy(line.contains)
        } == true)

        h.fetcher.details.withLock {
            $0 = ["103": h.room("103", seq: 4, read: 4), "101": h.room("101", title: "배포 알림", seq: 9, read: 9)]
        }
        h.send(.read(channelId: "103", through: 4))
        h.send(.read(channelId: "101", through: 9))
        let reads = h.logger.messages.filter { $0.contains("event=roomRead") }
        #expect(reads.map { $0.contains("hasTitle=false") } == [true, false])
        #expect(reads.map { $0.contains("hasTitle=true") } == [false, true])
    }

    @Test("A direct room without an opponent ID does not block the directory or subsequent reads")
    func missingOpponentDoesNotBlockDirectory() throws {
        let h = Harness()
        let rooms = try #require(DoorayRoomSummary.decode(Data(#"""
        {"result":{"contents":[
          {"channelId":"101","type":"private","title":"배포 알림","seq":9,"readSeq":9},
          {"channelId":"102","type":"direct","title":"확인되지 않은 이름","seq":5,"readSeq":3,"unreadCount":2}
        ]}}
        """#.utf8)))
        h.fetcher.directory.withLock { $0 = rooms }
        h.fetcher.details.withLock { $0 = ["101": h.room("101", title: "배포 알림", seq: 10, read: 10)] }

        h.send(.connected)

        #expect(h.completeLists.elements == [true])
        #expect(h.applied.elements.map(\.title) == ["배포 알림", nil])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 9),
            RoomReadReceipt(channelId: "102", through: 3),
        ])
        #expect(h.logger.messages.contains { $0.contains("event=directoryLoaded") && $0.contains("unnamedDirect=1") })

        h.send(.read(channelId: "101", through: 10))
        #expect(h.applied.elements.last?.receipt == RoomReadReceipt(channelId: "101", through: 10))
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "101"])
        #expect(h.completeLists.elements == [true, false, false])
    }

    @Test("A directory with opponent IDs retries when the member lookup resolves no names")
    func unresolvedOpponentLookupStillRetries() {
        let h = Harness()
        h.fetcher.directory.withLock {
            $0 = [
                h.room("101", title: "배포 알림", seq: 9, read: 9),
                h.room("102", opponent: "901", seq: 5, read: 3),
            ]
        }

        h.send(.connected)
        #expect(h.fetcher.requests.elements == ["all"])
        #expect(h.completeLists.elements == [false])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 9),
            RoomReadReceipt(channelId: "102", through: 3),
        ])

        h.fetcher.names.withLock { $0 = ["901": "홍길동"] }
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all"])
        #expect(h.completeLists.elements == [false, true])
        #expect(h.applied.elements.suffix(2).map(\.title) == ["배포 알림", "홍길동"])
    }

    @Test("Connecting loads titles, direct-message names and read positions for every room")
    func connectReconcilesDirectory() {
        let h = Harness()
        h.fetcher.names.withLock { $0 = ["901": "홍길동"] }
        h.fetcher.directory.withLock {
            $0 = [
                h.room("101", title: "배포 알림", seq: 9, read: 9),
                h.room("102", opponent: "901", seq: 5, read: 3),
                // A read room can have a sequence ahead of its receipt.
                h.room("103", title: "공지", seq: 8, read: 6, unread: 0),
            ]
        }
        h.send(.connected)

        #expect(h.completeLists.elements == [true])
        #expect(h.applied.elements.map(\.title) == ["배포 알림", "홍길동", "공지"])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 9),
            RoomReadReceipt(channelId: "102", through: 3),
            RoomReadReceipt(channelId: "103", through: 8),
        ])
    }

    enum DetailAnswer: CaseIterable { case stillUnread, nothingUnread, failed }

    @Test("A read is applied at once, and the room's detail then confirms how far it reaches", arguments: DetailAnswer.allCases)
    func readIsAppliedThenConfirmed(detail: DetailAnswer) throws {
        let h = Harness()
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 7, read: 4)]
        h.send(.connected)
        h.applied.removeAll()
        h.fetcher.holdsDetails.value = true
        switch detail {
        case .stillUnread: h.fetcher.details.value = ["101": h.room("101", title: "배포 알림", seq: 7, read: 5)]
        // The latest message was deleted, so the read position cannot reach the latest sequence.
        case .nothingUnread: h.fetcher.details.value = ["101": h.room("101", title: "배포 알림", seq: 7, read: 5, unread: 0)]
        case .failed: break
        }
        h.send(.read(channelId: "101", through: 5))
        #expect(h.applied.elements.map(\.receipt) == [RoomReadReceipt(channelId: "101", through: 5)])
        #expect(h.fetcher.requests.elements == ["all", "101"])

        let answer = try #require(h.fetcher.heldDetail.withLock { held in defer { held = nil }; return held })
        h.fetcher.holdsDetails.value = false
        answer()
        h.sync.flushForTesting()
        let confirmed: [Int64?] = switch detail {
        case .stillUnread: [5, 5]
        case .nothingUnread: [5, 7]
        case .failed: [5]
        }
        #expect(h.applied.elements.map(\.receipt.through) == confirmed)
        // One room's update says nothing about the rest of the list.
        #expect(h.completeLists.elements == [true] + confirmed.map { _ in false })
        // A detail that failed is not asked for again.
        h.advance(by: 600)
        #expect(h.fetcher.requests.elements == ["all", "101"])
    }

    @Test("A thread's read is left to the thread watcher")
    func threadReadIsNotARoomRead() {
        let h = Harness()
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 7, read: 4)]
        h.send(.connected)
        h.applied.removeAll()
        // No list names a thread, and the room endpoint knows no room by its ID.
        h.send(.read(channelId: "880", through: 3))
        #expect(h.applied.elements.isEmpty)
        #expect(h.fetcher.requests.elements == ["all", "880"])
    }

    @Test("A room list does not move a read position back, except for another account")
    func roomListKeepsLaterReadPosition() {
        let h = Harness()
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", seq: 7, read: 4)]
        h.send(.connected)
        h.send(.read(channelId: "101", through: 6))
        h.send(.disconnected)
        h.applied.removeAll()
        // The list was compiled before the read reached it.
        h.send(.connected)
        #expect(h.applied.elements.map(\.receipt) == [RoomReadReceipt(channelId: "101", through: 6)])

        // Neither does an earlier position that arrives late.
        h.applied.removeAll()
        h.send(.read(channelId: "101", through: 5))
        #expect(h.applied.elements.isEmpty)

        h.accountGeneration.value = 1
        h.send(.connected)
        #expect(h.applied.elements.map(\.receipt) == [RoomReadReceipt(channelId: "101", through: 4)])
    }

    @Test("A message that arrives after its room was read past it is not shown")
    func lateMessageOfReadRoom() {
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let board = BoardEngine(
            clock: clock, calendar: SystemCalendar(),
            settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
            scheduler: scheduler
        )
        let h = Harness(clock: clock, scheduler: scheduler, publish: { rooms, _, done in
            board.markRoomsRead(rooms.map(\.receipt), tenantHost: Self.host, accountGeneration: 0)
            done(true)
        })
        h.fetcher.directory.value = [h.room("201", title: "서버 도구", seq: 9, read: 4)]
        h.send(.connected)
        h.send(.read(channelId: "201", through: 10))
        _ = board.showBatch([h.message(10, in: "201", "서버 도구", "김개발: 이미 읽은 말", at: clock.now())], bypassFilter: false)
        #expect(board.snapshot.cards.isEmpty)
        let fresh = h.message(11, in: "201", "서버 도구", "김개발: 새 말", at: clock.now())
        _ = board.showBatch([fresh], bypassFilter: false)
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [fresh.id])
    }

    enum RoomSequenceFields: CaseIterable {
        case missingLatest, zeroUnreadWithoutLatest, zeroLatest, missingRead, bothMissing
        case negativeLatest, negativeRead
    }

    @Test("Missing or negative room sequences are not zero in directory or detail reads",
          arguments: RoomSequenceFields.allCases, [false, true])
    func roomReadSequenceEvidence(fields: RoomSequenceFields, directory: Bool) throws {
        let h = Harness()
        let latest: Int64? = switch fields {
        case .zeroLatest, .missingRead: 0
        case .negativeLatest: -1
        case .negativeRead: 0
        default: nil
        }
        let read: Int64? = switch fields {
        case .zeroLatest, .negativeLatest: 0
        case .negativeRead: -1
        case .missingRead, .bothMissing: nil
        default: 8
        }
        let count = fields == .zeroUnreadWithoutLatest ? 0 : 1
        func field(_ name: String, _ value: Int64?) -> String {
            value.map { ",\"\(name)\":\($0)" } ?? ""
        }
        let row = #"{"channelId":"101","type":"private","unreadCount":\#(count)\#(field("seq", latest))\#(field("readSeq", read))}"#
        let payload = directory ? #"{"result":{"contents":[\#(row)]}}"# : #"{"result":{"content":\#(row)}}"#
        let rooms = try #require(DoorayRoomSummary.decode(Data(payload.utf8)))
        if directory {
            h.fetcher.directory.value = rooms
        } else {
            h.fetcher.details.value = ["101": try #require(rooms.first)]
        }

        h.send(.connected)
        let reported: Int64 = read == 8 ? 8 : 0
        if !directory { h.send(.read(channelId: "101", through: reported)) }

        // A zero socket cursor is evidence in a detail lookup; a missing directory cursor is not.
        let validRead = fields == .negativeRead ? nil : read
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: directory ? validRead : max(validRead ?? 0, reported)),
        ])
    }

    @Test("A room list without a read position does not erase the one already known")
    func reconnectPreservesKnownPositionThroughIncompleteDirectory() throws {
        let h = Harness()
        func connect(_ fields: String) throws {
            let payload = #"{"result":{"contents":[{"channelId":"101","type":"private","unreadCount":1\#(fields)}]}}"#
            let rooms = try #require(DoorayRoomSummary.decode(Data(payload.utf8)))
            h.fetcher.directory.value = rooms
            h.send(.connected)
            h.send(.disconnected)
        }
        try connect(#","seq":9,"readSeq":8"#)
        try connect(#","seq":10"#)
        try connect(#","seq":10,"readSeq":8"#)
        try connect(#","readSeq":9"#)
        #expect(h.applied.elements.map(\.receipt.through) == [8, 8, 8, 9])
    }

    @Test("A read arriving during its own lookup is looked up again")
    func readDuringLookupIsNotLost() {
        let h = Harness()
        h.send(.connected)
        h.applied.removeAll()
        h.fetcher.holdsDetails.withLock { $0 = true }
        h.fetcher.details.withLock { $0 = ["101": h.room("101", title: "배포 알림", seq: 5, read: 5)] }
        h.send(.read(channelId: "101", through: 5))
        h.fetcher.details.withLock { $0 = ["101": h.room("101", title: "배포 알림", seq: 6, read: 6)] }
        h.send(.read(channelId: "101", through: 6))
        for _ in 0..<2 {
            let release = h.fetcher.heldDetail.withLock { held in defer { held = nil }; return held }
            release?()
            h.sync.flushForTesting()
        }
        #expect(h.applied.elements.map(\.receipt.through) == [5, 6])
        #expect(h.fetcher.requests.elements == ["all", "101", "101"])
    }

    @Test("A failed room list is retried, a failed room detail is not, and disconnecting stops retries")
    func failureRetriesUntilDisconnected() {
        let h = Harness()
        h.fetcher.directory.withLock { $0 = nil }
        h.send(.connected)
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all"])

        h.fetcher.directory.withLock { $0 = [h.room("101", title: "배포 알림", seq: 5, read: 5)] }
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.applied.elements.map(\.receipt.channelId) == ["101"])

        h.send(.read(channelId: "101", through: 6)) // The list is behind this read and detail is unavailable.
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all", "all", "101"])
        #expect(h.applied.elements.last?.receipt == RoomReadReceipt(channelId: "101", through: 6))

        h.fetcher.directory.withLock { $0 = nil }
        h.send(.connected)
        h.send(.disconnected)
        h.scheduler.advance(by: 600) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all", "all", "101", "all"])
    }

    enum DirectoryRecovery: CaseIterable, Sendable {
        case retry, reconnect, distinctActivity
    }

    @Test("A live message from an unlisted room leaves every title unproven until the room list names the room",
          arguments: DirectoryRecovery.allCases, [false, true])
    func liveUnlistedRoomLeavesTitlesUnproven(recovery: DirectoryRecovery, beforeAccountAdoption: Bool) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let at = clock.now()
            let generation = LockedBox(UInt64(0))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: generation.value) }
            )
            watcher.start()
            watcher.syncForTesting()
            let fetcher = StubFetcher()
            func room(_ id: String) -> DoorayRoomSummary {
                DoorayRoomSummary(channelId: id, title: "Ops", seq: 5, readSeq: 0, unreadCount: 5, updatedAt: at)
            }

            fetcher.directory.value = [room("101")]
            let sync = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, scheduler: scheduler, callbackQueue: nil,
                directoryWatcher: watcher, accountGenerationProvider: { _ in generation.value }
            ) { rooms, update, host, owner, isCurrent, published in
                watcher.recordServerRooms(rooms, tenantHost: host, accountGeneration: owner, update: update,
                                          isCurrent: isCurrent, published: published)
            }
            // Whether the title "Ops" could belong to a room other than 101.
            func isShared() -> Bool { watcher.isRoomTitleShared("Ops", besides: "101") }
            func flush() {
                sync.flushForTesting()
                watcher.syncForTesting()
                sync.flushForTesting()
            }
            func receive(_ id: String, from accountGeneration: UInt64? = nil) throws {
                let frame = #"{"type":"channelLogCreate","content":{"channelId":"\#(id)","seq":5}}"#
                let events = ThreadSocket.decode(Data(frame.utf8), memberId: "7").events
                let event = try #require(events.first)
                guard case .message(let channelId, let seq) = event else {
                    Issue.record("Expected ordinary-room activity, got \(event)")
                    return
                }
                sync.handle(.message(channelId: channelId, seq: seq), tenantHost: Self.host,
                            connectedAccountGeneration: accountGeneration ?? generation.value)
            }
            func connect() {
                sync.handle(.connected, tenantHost: Self.host, connectedAccountGeneration: generation.value)
            }
            connect()
            flush()
            try receive("101")
            flush()
            #expect(fetcher.requests.elements == ["all"])
            #expect(!isShared())

            if beforeAccountAdoption {
                generation.value += 1
                fetcher.holdsDirectory.value = true
                connect()
                sync.flushForTesting()
                let release = try #require(fetcher.heldDirectory.withLock { held in defer { held = nil }; return held })
                try receive("202")
                try receive("303", from: 0) // A late event from the previous account must not block recovery.
                sync.flushForTesting()
                fetcher.holdsDirectory.value = false
                release()
                flush()
            }

            // The first refresh still sees the old list. Repeated traffic must neither prove the
            // old title nor trigger more requests while the directory is catching up.
            if !beforeAccountAdoption {
                try receive("202")
                #expect(isShared())
                flush()
                try receive("202")
                flush()
            }
            #expect(isShared())
            #expect(fetcher.requests.elements == ["all", "all"])

            if recovery == .retry { fetcher.directory.value = [room("101"), room("202")] }
            scheduler.advance(by: 60) { flush() }
            #expect(fetcher.requests.elements == ["all", "all", "all"])
            if recovery != .retry {
                try receive("202")
                try receive("202")
                scheduler.advance(by: 60) { flush() }
                #expect(fetcher.requests.elements == ["all", "all", "all"])
                #expect(isShared())
                let recovered = [room("101"), room("202")]
                if recovery == .distinctActivity {
                    let another = DoorayRoomSummary(
                        channelId: "404", title: "Another room", seq: 5, readSeq: 0, unreadCount: 5, updatedAt: at
                    )
                    fetcher.directory.value = recovered + [another]
                    try receive("404")
                } else {
                    fetcher.directory.value = recovered
                    connect()
                }
                flush()
                #expect(fetcher.requests.elements == ["all", "all", "all", "all"])
            }
            scheduler.advance(by: 120) { flush() }
            #expect(fetcher.requests.elements.count == (recovery == .retry ? 3 : 4))
            // Two rooms now share the title, so it still names neither of them.
            #expect(isShared())
            #expect(watcher.isRoomTitleShared("Ops", besides: "202"))
        }
    }

    enum DirectoryRecoveryDemand: CaseIterable {
        case membershipOnly, failedImmediateRefresh, failedRead, missingName, newRoomDuringRecheck
    }

    @Test("A failed membership recheck stops unless the directory has another reason to recover",
          arguments: DirectoryRecoveryDemand.allCases)
    func failedMembershipRecheck(demand: DirectoryRecoveryDemand) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: nil, apiHostProvider: { Self.host }
            )
            watcher.start()
            defer { watcher.stop() }
            let h = Harness(clock: clock, scheduler: scheduler, directoryWatcher: watcher, publish: { rooms, update, done in
                watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: update, published: done)
            })
            func flush() {
                h.sync.flushForTesting()
                watcher.syncForTesting()
                h.sync.flushForTesting()
            }
            let original = h.room("101", title: "Ops", seq: 6, read: 5)
            h.fetcher.directory.value = [original]
            h.send(.connected)
            flush()
            try #require(!watcher.isRoomTitleShared("Ops", besides: "101"))

            let direct = h.room("404", opponent: "44", seq: 1, read: 0)
            let incomplete = [original, direct]
            let keepsRecovering = demand == .missingName
            switch demand {
            case .membershipOnly, .failedRead, .newRoomDuringRecheck: h.fetcher.directory.value = [original]
            case .failedImmediateRefresh: h.fetcher.directory.value = nil
            case .missingName: h.fetcher.directory.value = incomplete
            }
            h.send(.message(channelId: "202", seq: 5))
            flush()
            try #require(h.fetcher.requests.elements == ["all", "all"])
            try #require(watcher.isRoomTitleShared("Ops", besides: "101"))
            var expected = ["all", "all"]
            if demand == .failedRead {
                h.send(.read(channelId: "101", through: 5))
                expected.append("101")
            }
            h.fetcher.directory.value = nil
            h.fetcher.holdsDirectory.value = demand == .newRoomDuringRecheck
            scheduler.advance(by: 60, drain: flush)
            expected.append("all")
            try #require(h.fetcher.requests.elements == expected)
            if demand == .newRoomDuringRecheck {
                let release = try #require(h.fetcher.heldDirectory.value)
                h.send(.message(channelId: "303", seq: 1))
                h.fetcher.holdsDirectory.value = false
                release()
                flush()
                #expect(h.fetcher.requests.elements == expected)
            }

            h.send(.message(channelId: "202", seq: 6))
            scheduler.advance(by: 60, drain: flush)
            if keepsRecovering || demand == .newRoomDuringRecheck { expected.append("all") }
            #expect(h.fetcher.requests.elements == expected)

            h.fetcher.directory.value = demand == .missingName ? incomplete : [original]
            h.fetcher.names.value = ["44": "Partner"]
            scheduler.advance(by: 60, drain: flush)
            if keepsRecovering { expected.append("all") }
            #expect(h.fetcher.requests.elements == expected)

            scheduler.advance(by: 60, drain: flush)
            #expect(h.fetcher.requests.elements == expected)
            h.fetcher.directory.value = [
                original, h.room("202", seq: 6, read: 0), h.room("303", seq: 1, read: 0), h.room("505", seq: 1, read: 0),
            ]
            h.send(.message(channelId: "505", seq: 1))
            flush()
            #expect(h.fetcher.requests.elements == expected + ["all"])
            #expect(!watcher.isRoomTitleShared("Ops", besides: "101"))
        }
    }

    @Test("New room observations coalesce with an outstanding membership retry", arguments: [false, true])
    func membershipRetryCoalescesNewRoomObservations(overflow: Bool) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: nil, apiHostProvider: { Self.host }
            )
            watcher.start()
            watcher.syncForTesting()
            let harness = Harness(clock: clock, scheduler: scheduler, directoryWatcher: watcher, publish: { rooms, update, done in
                watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: update, published: done)
            })
            let fetcher = harness.fetcher
            func flush() {
                harness.sync.flushForTesting()
                watcher.syncForTesting()
                harness.sync.flushForTesting()
            }
            let original = harness.room("101", title: "Ops", seq: 5, read: 0)
            fetcher.directory.value = [original]
            harness.send(.connected)
            flush()
            #expect(!watcher.isRoomTitleShared("Ops", besides: "101"))
            harness.send(.message(channelId: "202", seq: 5))
            flush()
            #expect(fetcher.requests.elements.count == 2)

            fetcher.holdsDirectory.value = true
            let newRooms = (300..<(overflow ? 600 : 302)).map {
                harness.room(String($0), title: "Room \($0)", seq: 5, read: 0)
            }
            if !overflow { fetcher.directory.value = [original] + newRooms }
            scheduler.advance(by: 60) { flush() }
            let release = try #require(fetcher.heldDirectory.withLock { held in defer { held = nil }; return held })
            for room in newRooms {
                harness.sync.handle(.message(channelId: room.channelId, seq: 5), tenantHost: Self.host, connectedAccountGeneration: 0)
            }
            flush()
            #expect(fetcher.requests.elements.count == 3)
            fetcher.holdsDirectory.value = false
            release()
            flush()
            #expect(fetcher.requests.elements.count == 3)
            #expect(watcher.isRoomTitleShared("Ops", besides: "101"))

            if overflow {
                // The next list accounts for every retained ID, but not the overflow.
                fetcher.directory.value = [original, harness.room("202", title: "Other", seq: 5, read: 0)]
                    + Array(newRooms.prefix(255))
            }
            scheduler.advance(by: 60) { flush() }
            #expect(fetcher.requests.elements.count == (overflow ? 4 : 3))
            #expect(watcher.isRoomTitleShared("Ops", besides: "101"))
            scheduler.advance(by: 120) { flush() }
            #expect(fetcher.requests.elements.count == (overflow ? 4 : 3))
        }
    }

    private final class RoomLinks: DeepLinkResolverPort, @unchecked Sendable {
        var apiHost: String? { RoomReadSynchronizerTests.host }
        static func url(_ id: String) -> URL { URL(string: "dooray-messenger-pubo://\(RoomReadSynchronizerTests.host)/messenger/channel/\(id)")! }
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { channelId.map(Self.url) }
    }

    /// The account-owned directory, synchronizer and board wired as in the app.
    private func withBoard(
        mode: DisplayMode = .dedicatedBoard, _ body: (Harness, BoardEngine, @escaping () -> Void) throws -> Void
    ) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(
                    displayMode: mode, useDeepLinkOnCardClick: true
                )), scheduler: scheduler, deepLinkResolver: RoomLinks(), readSyncWatcher: watcher
            )
            let h = Harness(
                clock: clock, scheduler: scheduler, directoryWatcher: watcher,
                publish: { rooms, update, published in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: update,
                                              published: published)
                    watcher.syncForTesting()
                }
            )
            // More rooms than can be checked without evidence that narrows them.
            h.fetcher.directory.value = [
                h.room("101", opponent: "901", seq: 9, read: 4), h.room("201", title: "서버 도구", seq: 9, read: 4),
                h.room("700", title: "Dooray! News", seq: 9, read: 4),
            ] + (301...306).map { h.room("\($0)", title: "방 \($0)", seq: 1, read: 0) }
            h.fetcher.names.value = ["901": "홍길동", "902": "김개발"]
            try body(h, board, h.sync.flushForTesting)
        }
    }

    /// A row as the server sends it: people are identified by ID, never by name.
    private func wireEntry(
        _ seq: Int64, room: String, sender: String, at date: Date, text: String, type: Int = 0
    ) -> DoorayChannelLogEntry {
        DoorayChannelLogEntry(
            id: "\(seq)", channelId: room, seq: seq, type: type, senderId: sender, senderName: nil,
            sentAt: date, text: text, isBotMessage: false, attachment: nil
        )
    }

    @Test("A thread that changed while disconnected is traced through its parent room",
          arguments: ["recent", "older", "failed", "directParent"])
    func missedThreadIsTracedThroughParent(scenario: String) throws {
        try withBoard { h, _, flush in
            let candidates = LockedArray<String>()
            h.sync.onThreadCandidates = { ids, host in
                #expect(host == Self.host)
                candidates.append(contentsOf: ids)
            }
            h.send(.connected)
            h.scheduler.advance(by: 60, drain: flush)
            h.send(.disconnected)
            let at = h.clock.now()
            let parent = scenario == "directParent" ? "101" : "201"
            var root = wireEntry(5, room: parent, sender: "902", at: at.addingTimeInterval(-3_600), text: "점검 일정")
            root.threadChannelId = "880"
            root.threadUpdatedAt = scenario == "older" ? at.addingTimeInterval(-60) : at.addingTimeInterval(1)
            var other = wireEntry(6, room: parent, sender: "902", at: at.addingTimeInterval(-3_000), text: "다른 글")
            other.threadChannelId = "881"
            other.threadUpdatedAt = at.addingTimeInterval(-600)
            let rooms = try #require(h.fetcher.directory.value).map(\.channelId)
            h.fetcher.pages.value = rooms.reduce(into: [:]) { $0[$1] = page() }
            h.fetcher.pages.value[parent] = scenario == "failed" ? nil : page(root, other)
            h.fetcher.hasUnreadThreads.value = true
            h.scheduler.advance(by: 60, drain: flush)
            #expect(h.fetcher.logRequests.elements.isEmpty)

            h.send(.connected)
            #expect(Set(h.fetcher.logRequests.elements) == Set(rooms))
            if scenario == "failed" {
                // The next room list searches the gap again.
                #expect(candidates.elements.isEmpty)
                h.fetcher.pages.value[parent] = page(root, other)
                h.send(.settingsChanged)
            }
            #expect(candidates.elements == (scenario == "older" ? [] : ["880"]))
            let requests = h.fetcher.logRequests.elements.count
            h.send(.settingsChanged)
            h.scheduler.advance(by: 60, drain: flush)
            #expect(h.fetcher.logRequests.elements.count == requests)
        }
    }

    @Test("A renamed room is reloaded at once")
    func renamedRoomIsReloaded() throws {
        try withBoard { h, _, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            var loads = h.completeLists.elements.count
            // The same name, a thread or another unlisted channel gives no reason to reload.
            h.send(.renamed(channelId: "201", title: "서버 도구"))
            h.send(.renamed(channelId: "880", title: "글타래"))
            #expect(h.completeLists.elements.count == loads)

            h.fetcher.directory.withLock { rooms in
                rooms = rooms?.map { $0.channelId == "201" ? h.room("201", title: "서버 도구 2팀", seq: 9, read: 4) : $0 }
            }
            h.send(.renamed(channelId: "201", title: "서버 도구 2팀"))
            loads += 1
            #expect(h.completeLists.elements.count == loads)
            // A failed reload is retried, because no further event will report the new name.
            let renamed = h.fetcher.directory.value
            h.fetcher.directory.value = nil
            h.send(.renamed(channelId: "201", title: "서버 도구 3팀"))
            h.fetcher.directory.value = renamed
            h.scheduler.advance(by: 61, drain: flush)
            #expect(h.completeLists.elements.count == loads + 1)
        }
    }

    @Test("Changes missed while disconnected are found for the messages still on display", arguments: ["complete", "truncated", "failed"])
    func changesMissedWhileDisconnected(page scenario: String) throws {
        try withBoard { h, board, flush in
            let changes = LockedArray<MessageChange>()
            h.sync.retainedMessages = { board.retainedMessageSequences(tenantHost: $0, accountGeneration: $1) }
            h.sync.onMessageChange = { change, host, account in
                changes.append(change)
                board.applyMessageChange(change, tenantHost: host, accountGeneration: account)
            }
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            #expect(h.fetcher.logRequests.elements.isEmpty)
            let at = h.clock.now()
            func shown(_ seq: Int64, _ body: String) -> DoorayNotification {
                h.message(seq, in: "201", "서버 도구", "김개발: \(body)", at: at.addingTimeInterval(Double(seq)))
            }
            _ = board.showBatch([shown(3, "오래된 말"), shown(5, "회의는 3시입니다"), shown(6, "그대로인 말"), shown(7, "지운 말")], bypassFilter: true)
            h.send(.disconnected)
            var edited = wireEntry(5, room: "201", sender: "902", at: at, text: "회의는 4시입니다")
            edited.change = .edited("회의는 4시입니다")
            let kept = wireEntry(6, room: "201", sender: "902", at: at, text: "그대로인 말")
            if scenario != "failed" { h.fetcher.pages.value = ["201": page(hasPrev: scenario == "truncated", edited, kept)] }
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            #expect(h.fetcher.logRequests.elements == ["201"])
            func change(_ seq: Int64, _ kind: MessageChange.Kind) -> MessageChange { MessageChange(channelId: "201", seq: seq, kind: kind) }
            let found = [change(5, .edited("회의는 4시입니다")), change(7, .deleted)]
            // A page that does not reach back to a message says nothing about it.
            #expect(changes.elements == (scenario == "failed" ? [] : scenario == "truncated" ? found : [change(3, .deleted)] + found))
            #expect(board.snapshot.cards.flatMap(\.messages).count == 4)
        }
    }

    @Test("A thread started while disconnected gets its own card, link and read position after reconnecting")
    func threadStartedDuringSocketGap() throws {
        final class Stream: ThreadEventStreaming, @unchecked Sendable {
            let receiver = LockedBox<(@Sendable (ThreadSocketEvent) -> Void)?>(nil)
            func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { receiver.value = receive }
            func stop() { receiver.value = nil }
        }
        try withBoard { h, board, flush in
            let stream = Stream()
            let threads = DoorayThreadReplyWatcher(
                logsFetcher: h.fetcher, settingsStore: InMemorySettingsStore(initial: SettingsSnapshot()),
                memberIdProvider: { nil }, activeChannelIdProvider: { nil }, clock: h.clock, monotonicClock: h.clock,
                scheduler: h.scheduler, callbackQueue: nil,
                eventStream: stream, apiHostProvider: { Self.host }, accountGenerationProvider: { 0 }
            )
            defer { threads.stop() }
            threads.onRoomSyncSignal = { signal, host, _ in h.sync.handle(signal, tenantHost: host, connectedAccountGeneration: 0) }
            threads.onNotifications = { _ = board.showBatch($0, bypassFilter: false) }
            threads.onThreadReadThrough = { id, seq, host, generation in
                board.markThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: generation)
            }
            h.sync.onThreadCandidates = { threads.seedThreadCandidates($0, tenantHost: $1) }
            func settle() {
                for _ in 0..<3 { threads.flushForTesting(); flush() }
            }
            func send(_ event: ThreadSocketEvent) {
                stream.receiver.value?(event)
                settle()
            }
            threads.start()
            settle()
            send(.connected(memberId: "7"))
            h.scheduler.advance(by: 60, drain: settle)
            send(.disconnected)

            let at = h.clock.now()
            h.scheduler.advance(by: 30, drain: settle)
            var root = wireEntry(5, room: "201", sender: "902", at: at.addingTimeInterval(-60), text: "점검 일정")
            root.threadChannelId = "880"
            root.threadUpdatedAt = at
            h.fetcher.pages.value = ["201": page(root)]
            h.fetcher.threads.value = [DoorayThreadChannelSummary(
                isFollowing: true, viewerId: "7", channelId: "880", parentChannelId: "201", parentChannelTitle: "서버 도구",
                parentChannelOpponentId: nil, parentChannelLogId: "5", rootMessageText: "점검 일정", title: nil,
                seq: 1, readSeq: 0, unreadCount: 1, updatedAt: at,
                recentEntries: [wireEntry(1, room: "880", sender: "902", at: at, text: "답글입니다")]
            )]
            h.fetcher.hasUnreadThreads.value = true
            #expect(board.snapshot.cards.isEmpty)

            send(.connected(memberId: "7"))
            #expect(board.snapshot.cards.count == 1)
            let card = try #require(board.snapshot.cards.first)
            #expect(card.thread?.channelId == "880")
            #expect(card.messages.map(\.cleanBody) == ["답글입니다"] && card.messages.first?.channelSeq == 1)
            #expect(board.activateCard(cardId: card.id).contains(.executeActivation(.openDeepLink(RoomLinks.url("880")))))
            send(.read(channelId: "880", through: 1))
            #expect(board.snapshot.cards.isEmpty)
        }
    }

    @Test("An app message is read in the user's language, and keeps every text Messenger could announce it with")
    func translatedAppMessage() async throws {
        let at = FakeClock().now()
        let texts = ["en": "Kim wrote the report.", "ja": "Kimがレポートを作成しました。", "ko": "Kim 님이 보고서를 작성하였습니다."]
        let row = """
            {"seq":8,"sentAt":\(Int64(at.timeIntervalSince1970 * 1000)),"type":6,"senderId":"777","text":"\(texts["en"]!)",
             "texts":{"en":"\(texts["en"]!)","ja":"\(texts["ja"]!)","ko":"\(texts["ko"]!)","zh":""},
             "attachments":[{"title":"Report","titles":{"en":"Report","ko":"보고서"},
                             "fields":[{"title":"What did:","titles":{"en":"What did:","ko":"완료한 일:"},"value":"배포"}]}]}
            """
        let entry = try #require(try await decodedLogPages(["201": [row]])["201"]?.entries.first)
        #expect(entry.text == texts["ko"])
        #expect(entry.attachment?.title == "보고서" && entry.attachment?.text == "완료한 일: 배포")
        // Without a usable translation the default text stays.
        for languages in [["fr-FR"], ["zh-Hans"], []] {
            let page = try #require(try await decodedLogPages(["201": [row]], languages: languages)["201"])
            #expect(page.entries.first?.text == texts["en"])
        }

        #expect(Set(entry.translations + [entry.text]) == Set(texts.values))
    }

    @Test("A queued room result cannot adopt a different confirmed account on the same host")
    func queuedRoomResultKeepsItsAccount() throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let generation = LockedBox(UInt64(0))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: generation.value) }
            )
            let events = LockedArray<ReadSyncEvent>()
            let entered = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            watcher.onEvent = { event in
                events.append(event)
                if case .roomsRead(let receipts, _, _, _) = event, receipts.first?.channelId == "101" {
                    entered.signal()
                    _ = resume.wait(timeout: .now() + 30)
                }
            }
            watcher.start()
            watcher.syncForTesting()
            func room(_ id: String, _ title: String) -> ServerRoom {
                ServerRoom(title: title, updatedAt: clock.now(),
                           receipt: RoomReadReceipt(channelId: id, through: 5))
            }

            let fetcher = StubFetcher()
            let synchronizer = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, callbackQueue: nil, accountGenerationProvider: { _ in generation.value }
            ) { rooms, update, host, owner, isCurrent, published in
                watcher.recordServerRooms(rooms, tenantHost: host, accountGeneration: owner,
                                          update: update, isCurrent: isCurrent, published: published)
            }
            func enqueueDirectory(_ id: String, _ title: String) {
                fetcher.directory.value = [
                    DoorayRoomSummary(channelId: id, title: title, seq: 5, readSeq: 5, unreadCount: 0, updatedAt: clock.now()),
                ]
                synchronizer.handle(.connected, tenantHost: Self.host, connectedAccountGeneration: generation.value)
                synchronizer.flushForTesting()
            }

            let first = room("101", "First A")
            let current = room("103", "Current B")
            watcher.recordServerRooms([first], tenantHost: Self.host, accountGeneration: 0)
            #expect(entered.wait(timeout: .now() + 30) == .success)
            enqueueDirectory("102", "Queued A")
            generation.withLock { $0 += 1 }
            resume.signal()
            watcher.syncForTesting()

            enqueueDirectory("103", "Current B")
            watcher.syncForTesting()
            // The current list names room 103 only.
            #expect(!watcher.isRoomTitleShared("Queued A", besides: nil))
            #expect(watcher.isRoomTitleShared("Current B", besides: nil))
            #expect(!watcher.isRoomTitleShared("Current B", besides: "103"))
            #expect(events.elements == [
                .roomsRead([first.receipt], tenantHost: Self.host, accountGeneration: 0),
                .roomsRead([current.receipt], tenantHost: Self.host, accountGeneration: 1, replacesDirectory: true),
            ])
        }
    }

    @Test("Only the current connection and credentials can publish queued room evidence",
          arguments: [false, true], ["unchanged", "disconnect", "displaySleep", "reconnect", "partial", "credentials"])
    func queuedRoomEvidenceKeepsItsConnection(holdDelivery: Bool, transition: String) throws {
        try withTempDirectory { dir in
            final class Stream: ThreadEventStreaming, @unchecked Sendable {
                let receiver = LockedBox<(@Sendable (ThreadSocketEvent) -> Void)?>(nil)
                func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { receiver.value = receive }
                func stop() { receiver.value = nil }
            }
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let settings = InMemorySettingsStore(initial: SettingsSnapshot())
            let callbacks = DispatchQueue(label: "test.queued-room-read")
            let log = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: holdDelivery ? callbacks : nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            log.seedForTesting()
            let board = BoardEngine(clock: clock, calendar: SystemCalendar(), settingsStore: settings,
                                    scheduler: scheduler, readSyncWatcher: log)
            let entered = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let received = LockedArray<RoomReadReceipt>()
            log.onEvent = { [weak board] event in
                guard case .roomsRead(let receipts, let host, let account, let replacesDirectory) = event else { return }
                board?.markRoomsRead(receipts, tenantHost: host, accountGeneration: account, replacesDirectory: replacesDirectory)
                received.append(contentsOf: receipts)
                if !holdDelivery, receipts.first?.channelId == "100" {
                    entered.signal()
                    _ = resume.wait(timeout: .now() + 30)
                }
            }
            let fetcher = StubFetcher()
            let confirmedAccount = LockedBox<UInt64?>(0)
            let sync = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, scheduler: scheduler, callbackQueue: nil, directoryWatcher: log,
                accountGenerationProvider: { _ in confirmedAccount.value }
            ) { rooms, update, host, owner, isCurrent, published in
                log.recordServerRooms(rooms, tenantHost: host, accountGeneration: owner, update: update,
                                      isCurrent: isCurrent, published: published)
            }
            let stream = Stream()
            let thread = DoorayThreadReplyWatcher(
                logsFetcher: fetcher, settingsStore: settings, memberIdProvider: { nil }, activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock, scheduler: scheduler, callbackQueue: nil,
                eventStream: stream, apiHostProvider: { Self.host }
            )
            thread.onRoomSyncSignal = { signal, host, _ in
                sync.handle(signal, tenantHost: host, connectedAccountGeneration: confirmedAccount.value)
            }
            thread.start()
            thread.flushForTesting()
            defer { thread.stop() }
            func send(_ event: ThreadSocketEvent) {
                stream.receiver.value?(event)
                thread.flushForTesting()
                sync.flushForTesting()
            }
            func drain() {
                log.syncForTesting()
                sync.flushForTesting()
            }

            let partial = transition == "partial"
            if partial {
                fetcher.directory.value = [
                    DoorayRoomSummary(channelId: "101", title: "Queued read", seq: 6, readSeq: 4, unreadCount: 2, updatedAt: clock.now()),
                ]
            }
            send(.connected(memberId: "42"))
            drain()
            callbacks.sync {}
            received.removeAll()
            let room = DoorayRoomSummary(
                channelId: "101", title: "Queued read", seq: partial ? 6 : 5, readSeq: 5,
                unreadCount: partial ? 1 : 0, updatedAt: clock.now()
            )
            fetcher.details.value = ["101": room]
            if holdDelivery {
                callbacks.suspend()
            } else {
                let barrier = RoomReadReceipt(channelId: "100", through: 0)
                log.recordServerRooms([ServerRoom(title: nil, updatedAt: clock.now(), receipt: barrier)],
                                      tenantHost: Self.host, accountGeneration: 0)
            }
            if !holdDelivery {
                #expect(entered.wait(timeout: .now() + 30) == .success)
            }

            send(.read(channelId: "101", through: 5))
            if holdDelivery { drain() }
            switch transition {
            case "credentials":
                // The observed account is still the same, but its current session has not been confirmed.
                confirmedAccount.value = nil
            case "displaySleep":
                thread.setDisplaySleeping(true)
                thread.flushForTesting()
                sync.flushForTesting()
            case "disconnect", "reconnect", "partial":
                send(.disconnected)
                if transition == "reconnect" {
                    // Only the old connection's lookup succeeds; the fresh recovery cannot confirm it.
                    fetcher.details.value = [:]
                    send(.connected(memberId: "42"))
                }
            default:
                break
            }

            if holdDelivery { callbacks.resume() } else { resume.signal() }
            drain()
            callbacks.sync {}
            sync.flushForTesting()
            let accepted = transition == "unchanged"
            #expect(received.elements.filter { $0.channelId == "101" }.map(\.through) == (accepted ? [5] : []))
            func message(_ sequence: Int64) -> DoorayNotification {
                var item = NotificationClassifier.makeNotification(
                    title: "Queued read", subtitle: nil, body: "Message \(sequence)",
                    deliveredDate: clock.now(), isTest: false, channelId: "101", rule: MentionRule(), channelSeq: sequence
                )
                item.tenantHost = Self.host
                item.roomReadAccountGeneration = 0
                return item
            }
            let read = message(5)
            let later = message(6)
            board.showBatch([read, later])
            #expect(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) == Set(accepted ? [later.id] : [read.id, later.id]))
            #expect(fetcher.requests.elements == (transition == "reconnect" ? ["all", "101", "all"] : ["all", "101"]))

            if transition == "displaySleep" || transition == "disconnect" || transition == "credentials" || partial {
                confirmedAccount.value = 0
                fetcher.directory.value = [room]
                if transition == "displaySleep" {
                    thread.setDisplaySleeping(false)
                    thread.flushForTesting()
                }
                send(.connected(memberId: "42"))
                drain()
                callbacks.sync {}
                #expect(received.elements.filter { $0.channelId == "101" }.map(\.through) == [5])
                #expect(fetcher.requests.elements == ["all", "101", "all"])
                #expect(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) == [later.id])
            }
        }
    }

    @Test("The socket watcher forwards room reads and connection changes")
    func threadWatcherForwardsRoomSignals() {
        final class Stream: ThreadEventStreaming, @unchecked Sendable {
            let receiver = LockedBox<(@Sendable (ThreadSocketEvent) -> Void)?>(nil)
            func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { receiver.withLock { $0 = receive } }
            func stop() { receiver.withLock { $0 = nil } }
        }
        let clock = FakeClock()
        let stream = Stream()
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: StubFetcher(), settingsStore: InMemorySettingsStore(initial: SettingsSnapshot()),
            memberIdProvider: { nil }, activeChannelIdProvider: { nil }, clock: clock, monotonicClock: clock,
            scheduler: FakeScheduler(clock: clock), callbackQueue: nil,
            eventStream: stream, apiHostProvider: { Self.host }
        )
        let signals = LockedArray<RoomSyncSignal>()
        watcher.onRoomSyncSignal = { signal, host, memberId in
            #expect(host == Self.host)
            if case .connected = signal { #expect(memberId == "42") }
            signals.append(signal)
        }
        watcher.start()
        watcher.flushForTesting()
        func send(_ event: ThreadSocketEvent) {
            stream.receiver.value?(event)
            watcher.flushForTesting()
        }
        send(.connected(memberId: "42"))
        send(.read(channelId: "101", through: 5))
        send(.message(channelId: "201"))
        send(.disconnected)
        send(.message(channelId: "202"))
        send(.connected(memberId: "42"))
        watcher.setDisplaySleeping(true)
        watcher.flushForTesting()
        #expect(signals.elements == [
            .connected, .read(channelId: "101", through: 5), .message(channelId: "201"), .disconnected, .connected, .disconnected,
        ])
        watcher.stop()
    }

    @Test("Room payloads decode with threads omitted")
    func roomPayloads() throws {
        let list = Data(#"""
        {"result":{"contents":[
          {"channelId":"101","type":"private","title":"배포 알림","opponentId":"0","seq":9,"readSeq":7,"unreadCount":2,"updatedAt":1800000000000},
          {"channelId":"102","type":"direct","title":"","opponentId":"901","seq":4,"readSeq":4,"unreadCount":0,"updatedAt":1800000000000},
          {"channelId":"103","type":"thread","title":"답글","seq":1,"readSeq":0,"unreadCount":1,"updatedAt":1800000000000}
        ],"totalCount":3}}
        """#.utf8)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(DoorayRoomSummary.decode(list) == [
            DoorayRoomSummary(channelId: "101", title: "배포 알림", seq: 9, readSeq: 7, unreadCount: 2, updatedAt: date),
            DoorayRoomSummary(channelId: "102", kind: .direct, opponentId: "901", seq: 4, readSeq: 4, unreadCount: 0, updatedAt: date),
        ])
        let thread = Data(#"{"result":{"content":{"channelId":"103","type":"thread","seq":1,"readSeq":0}}}"#.utf8)
        #expect(DoorayRoomSummary.decode(thread) == [])
        #expect(DoorayRoomSummary.decode(Data(#"{"result":{}}"#.utf8)) == nil)
        let partial = Data(#"{"result":{"contents":[{"channelId":"102","type":"direct","opponentId":"901"}],"totalCount":2}}"#.utf8)
        #expect(DoorayRoomSummary.decode(partial) == nil)
        let malformedRoom = Data(#"{"result":{"contents":[{"channelId":"102","type":"direct","opponentId":"901"},{"channelId":"unknown","type":"private"}]}}"#.utf8)
        #expect(DoorayRoomSummary.decode(malformedRoom) == nil)
    }

    private func decodedLogPages(
        _ rowsByRoom: [String: [String]], pagination: [String: String] = [:], languages: [String] = ["ko-KR", "en-KR"]
    ) async throws -> [String: DoorayChannelLogsPage] {
        var pages: [String: DoorayChannelLogsPage] = [:]
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'fixture', 100, 100);")
            }
            let host = "room-logs-\(UUID().uuidString.lowercased()).dooray.com"
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let parts = url.pathComponents
                let id = try #require(parts.dropLast().last)
                #expect(url.path == "/messenger/v1/api/channel/\(id)/logs")
                let rows = try #require(rowsByRoom[id]).joined(separator: ",")
                let paging = pagination[id, default: #","hasPrev":false"#]
                let body = #"{"result":{"content":{"logs":[\#(rows)]\#(paging)}}}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            defer { StubURLProtocol.unregister(host: host) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host), session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil,
                preferredLanguages: { languages }
            )
            for id in rowsByRoom.keys.sorted() {
                let page: DoorayChannelLogsPage? = await withCheckedContinuation { done in
                    enricher.fetchRecentChannelLogs(channelId: id) { done.resume(returning: $0) }
                }
                let decoded: DoorayChannelLogsPage = try #require(page)
                pages[id] = decoded
            }
        }
        return pages
    }

    enum RoomDetailIdentity: CaseIterable {
        case ordinary, thread, differentRoom, differentThread, empty, extraRoom
    }

    @Test("Only a matching single room can be trusted as a detail response",
          arguments: RoomDetailIdentity.allCases)
    func roomDetailResponseIdentity(identity: RoomDetailIdentity) async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'fixture', 100, 100);")
            }
            let host = "room-identity-\(UUID().uuidString.lowercased()).dooray.com"
            let matching = #"{"channelId":"101","type":"private","seq":0,"readSeq":0}"#
            let result = switch identity {
            case .ordinary: #""content":\#(matching)"#
            case .thread: #""content":{"channelId":"101","type":"thread"}"#
            case .differentRoom: #""content":{"channelId":"102","type":"private"}"#
            case .differentThread: #""content":{"channelId":"102","type":"thread"}"#
            case .empty: #""contents":[]"#
            case .extraRoom: #""contents":[\#(matching),{"channelId":"102","type":"thread"}]"#
            }
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                #expect(url.path == "/messenger/v1/api/channel/101")
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"result":{\#(result)}}"#.utf8))
            }
            defer { StubURLProtocol.unregister(host: host) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host), session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            let rooms: [DoorayRoomSummary]? = await withCheckedContinuation { done in
                enricher.fetchRooms(channelId: "101", expectedHost: host) { done.resume(returning: $0) }
            }
            switch identity {
            case .ordinary: #expect(rooms?.map(\.channelId) == ["101"])
            case .thread: #expect(rooms == [])
            default: #expect(rooms == nil)
            }
        }
    }

    @Test("Room requests use the list and single-room endpoints of the current tenant")
    func roomEndpoints() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.dooray.com', 'SESSION', 'fixture', 100, 100);")
            }
            let host = "rooms-\(UUID().uuidString.lowercased()).dooray.com"
            let paths = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                paths.append(url.path)
                let row = #"{"channelId":"101","type":"private","title":"배포 알림","seq":2,"readSeq":2,"unreadCount":0,"updatedAt":0}"#
                let body = url.lastPathComponent == "channels" ? "{\"result\":{\"contents\":[\(row)]}}" : "{\"result\":{\"content\":\(row)}}"
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            defer { StubURLProtocol.unregister(host: host) }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host), session: session, scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            func fetch(_ id: String?, host: String) async -> [DoorayRoomSummary]? {
                await withCheckedContinuation { done in
                    enricher.fetchRooms(channelId: id, expectedHost: host) { done.resume(returning: $0) }
                }
            }
            #expect(await fetch(nil, host: host)?.map(\.channelId) == ["101"])
            #expect(await fetch("101", host: host)?.map(\.channelId) == ["101"])
            #expect(await fetch(nil, host: "other.dooray.com") == nil)
            #expect(paths.elements == ["/messenger/v1/api/channels", "/messenger/v1/api/channel/101"])
        }
    }

    @Test("Status follows the current directory, not the socket heartbeat", arguments: [false, true])
    func statusWaitsForCurrentDirectory(reconnect: Bool) throws {
        try withTempDirectory { dir in
            let holdPublish = LockedBox(false)
            let heldPublish = LockedBox<(@Sendable (Bool) -> Void)?>(nil)
            let h = Harness(publish: { _, _, done in
                if holdPublish.value { heldPublish.withLock { $0 = done } }
                else { done(true) }
            })
            let file = dir.appendingPathComponent("history.log")
            let room = h.room("101", title: "Updates", seq: 5, read: 5)
            h.fetcher.directory.withLock { $0 = [room] }
            h.fetcher.details.withLock { $0[room.channelId] = room }
            h.logger.log("app", "started", fields: ["pid": .number(123)])
            if reconnect {
                h.logger.log("thread-socket", "connected")
                h.send(.connected)
                #expect(try readSyncStatus(h.logger, at: file) == .server)
                h.logger.log("thread-socket", "disconnected")
                h.send(.disconnected)
                #expect(try readSyncStatus(h.logger, at: file) == .stopped)
            }

            h.fetcher.holdsDirectory.withLock { $0 = true }
            h.logger.log("thread-socket", "connected")
            h.send(.connected)
            let complete = try #require(h.fetcher.heldDirectory.value)
            let requestsBeforeRead = h.fetcher.requests.elements
            h.send(.read(channelId: room.channelId, through: 5))
            #expect(h.fetcher.requests.elements == requestsBeforeRead)
            #expect(try readSyncStatus(h.logger, at: file) == .stopped)
            h.logger.log("thread-socket", "pong")
            #expect(try readSyncStatus(h.logger, at: file) == .stopped)

            holdPublish.withLock { $0 = true }
            complete()
            h.sync.flushForTesting()
            let publish = try #require(heldPublish.value)
            #expect(h.fetcher.requests.elements == requestsBeforeRead)
            #expect(try readSyncStatus(h.logger, at: file) == .stopped)

            holdPublish.withLock { $0 = false }
            publish(true)
            h.sync.flushForTesting()
            #expect(h.fetcher.requests.elements == requestsBeforeRead + [room.channelId])
            #expect(try readSyncStatus(h.logger, at: file) == .server)
        }
    }

    @Test("Status distinguishes a failed refresh from a failed initial load", arguments: [false, true])
    func statusAfterDirectoryFailure(previouslyLoaded: Bool) throws {
        try withTempDirectory { dir in
            let h = Harness()
            let file = dir.appendingPathComponent("history.log")
            let initial = h.room("101", title: "Test room", seq: 5, read: 4)
            h.fetcher.directory.withLock { $0 = previouslyLoaded ? [initial] : nil }
            h.logger.log("app", "started", fields: ["pid": .number(123)])
            h.logger.log("thread-socket", "pong")
            h.send(.connected)
            if previouslyLoaded {
                try #require(h.completeLists.elements == [true])
                h.fetcher.directory.withLock { $0 = nil }
                h.send(.settingsChanged)
            }
            let before = previouslyLoaded ? ["all", "all"] : ["all"]
            try #require(h.fetcher.requests.elements == before)
            try #require(h.logger.messages.last?.contains("event=directoryFailed") == true)
            let count = h.applied.elements.count
            h.fetcher.details.withLock { $0 = ["101": h.room("101", title: "Test room", seq: 6, read: 6)] }
            h.send(.read(channelId: "101", through: 6))
            let receipts = h.applied.elements.dropFirst(count).map(\.receipt)
            #expect(h.fetcher.requests.elements == before + (previouslyLoaded ? ["101"] : []))
            // The position the socket reported, then the room's own answer.
            #expect(receipts == Array(repeating: RoomReadReceipt(channelId: "101", through: 6), count: previouslyLoaded ? 2 : 0))
            #expect(try readSyncStatus(h.logger, at: file) == (previouslyLoaded ? .server : .stopped))
        }
    }

    private func readSyncStatus(_ logger: StubLogger, at file: URL) throws -> ReadSyncSource {
        let lines = logger.messages.map { "[2026-01-01T00:00:00.000Z] \($0)\n" }.joined()
        try Data(lines.utf8).write(to: file)
        let run = ConsoleLogger.currentRun(at: file.path, runningPIDs: [123], launchedAt: Date(timeIntervalSince1970: 0))
        return run.readSyncSource(isRunning: true, messengerLogPath: file.deletingLastPathComponent().appendingPathComponent("missing.log").path)
    }

    @Test("Read-sync readiness survives diagnostics rotation without trusting a heartbeat")
    func statusAfterDiagnosticsRotation() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("history.log")
            let messengerLog = dir.appendingPathComponent("messenger.log")
            try Data().write(to: messengerLog)
            let logger = ConsoleLogger(filePath: file.path, maxBytes: 1_024, keepBytes: 128)
            let launch = Date()
            let pid: Int32 = 123

            func run() -> ConsoleLogger.RunRecords {
                logger.flush()
                return ConsoleLogger.currentRun(at: file.path, runningPIDs: [pid], launchedAt: launch)
            }
            func source() -> ReadSyncSource {
                run().readSyncSource(isRunning: true, messengerLogPath: messengerLog.path)
            }
            func rotate() {
                for index in 0..<30 {
                    logger.log("board", "renderRequested", fields: ["cardCount": .number(index)])
                }
            }

            logger.log("app", "started", fields: ["pid": .number(Int(pid))])
            logger.log("thread-socket", "pong")
            #expect(run().latestEvents["thread-socket"]?.hasSuffix("event=pong") == true)
            #expect(source() == .stopped)

            let logHandle = try FileHandle(forReadingFrom: messengerLog)
            defer { try? logHandle.close() }
            let logReady = try #require(ReadSyncReadiness.messengerLogReady(in: logHandle))
            logger.log(ReadSyncReadiness.server.record(true))
            logger.log(logReady)
            rotate()
            #expect(run().latestEvents["thread-socket"] == nil)
            #expect(source() == .serverAndMessengerLog)
            #expect(run().readSyncSource(isRunning: false, messengerLogPath: messengerLog.path) == .notRunning)

            logger.log(ReadSyncReadiness.server.record(false))
            rotate()
            #expect(source() == .messengerLog)
            let next = Date().addingTimeInterval(1)
            let old = ConsoleLogger.currentRun(at: file.path, runningPIDs: [pid + 1], launchedAt: next)
            #expect(old.readSyncSource(isRunning: true, messengerLogPath: messengerLog.path) == .stopped)
        }
    }

    @Test("Status finds the room directory result behind frequent diagnostics")
    func statusKeepsDirectoryResult() throws {
        try withTempDirectory { dir in
            let file = dir.appendingPathComponent("history.log")
            let logger = ConsoleLogger(filePath: file.path)
            logger.log("read-sync", "directoryFailed", level: .warning)
            logger.log("read-sync", "roomRead", fields: ["channelId": .id("101")])
            for index in 0..<1500 { logger.log("board", "renderRequested", fields: ["cardCount": .number(index)]) }
            logger.flush()
            #expect(ConsoleLogger.latestEvents(at: file.path)["read-sync"]?.hasSuffix("event=directoryFailed") == true)
        }
    }
}
