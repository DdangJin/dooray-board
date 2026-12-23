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

    private final class StubFetcher: RoomDirectoryFetching, @unchecked Sendable {
        let directory = LockedBox<[DoorayRoomSummary]?>([])
        let details = LockedBox<[String: DoorayRoomSummary]>([:])
        let pages = LockedBox<[String: DoorayChannelLogsPage]>([:])
        let names = LockedBox<[String: String]>([:])
        let requests = LockedArray<String>()
        let heldDetail = LockedBox<(@Sendable () -> Void)?>(nil)
        let holdsDetails = LockedBox(false)

        func fetchRooms(
            channelId: String?, expectedHost: String?, completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
        ) {
            requests.append(channelId ?? "all")
            guard let channelId else { return completion(directory.value) }
            let result = details.value[channelId].map { [$0] }
            if holdsDetails.value {
                heldDetail.withLock { $0 = { completion(result) } }
            } else {
                completion(result)
            }
        }

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, bypassLogCache: Bool,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) { completion(pages.value[channelId]) }

        func resolveMemberNames(memberIds: Set<String>, completion: @escaping @Sendable ([String: String]) -> Void) {
            completion(names.value.filter { memberIds.contains($0.key) })
        }
    }

    private struct Harness {
        let clock = FakeClock()
        let scheduler: FakeScheduler
        let fetcher = StubFetcher()
        let applied = LockedArray<ServerRoom>()
        let sync: RoomReadSynchronizer

        init() {
            scheduler = FakeScheduler(clock: clock)
            let applied = applied
            sync = RoomReadSynchronizer(fetcher: fetcher, clock: clock, scheduler: scheduler) { rooms, host in
                #expect(host == RoomReadSynchronizerTests.host)
                applied.append(contentsOf: rooms)
            }
        }

        func send(_ signal: RoomSyncSignal) {
            sync.handle(signal, tenantHost: RoomReadSynchronizerTests.host)
            sync.flushForTesting()
        }

        func room(
            _ id: String, title: String? = nil, opponent: String? = nil, seq: Int64, read: Int64, unread: Int64? = nil
        ) -> DoorayRoomSummary {
            DoorayRoomSummary(
                channelId: id, isDirect: opponent != nil, title: title, opponentId: opponent,
                seq: seq, readSeq: read, unreadCount: unread ?? max(0, seq - read), updatedAt: clock.now()
            )
        }
    }

    private func entry(_ seq: Int64, room: String, at date: Date) -> DoorayChannelLogEntry {
        DoorayChannelLogEntry(
            id: "\(seq)", channelId: room, seq: seq, type: 1, senderId: nil, senderName: "홍길동",
            sentAt: date, text: "기록", isBotMessage: false, attachment: nil
        )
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
        let now = h.clock.now()
        h.send(.connected)

        #expect(h.applied.elements.map(\.title) == ["배포 알림", "홍길동", "공지"])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 9, unsequencedThrough: now),
            RoomReadReceipt(channelId: "102", through: 3, unsequencedThrough: nil),
            RoomReadReceipt(channelId: "103", through: 8, unsequencedThrough: now),
        ])
    }

    @Test("A read event confirms the room before retiring deliveries, and a newer unread message stays")
    func partialReadStopsBeforeFirstUnread() {
        let h = Harness()
        h.send(.connected)
        h.applied.removeAll()
        let unreadAt = h.clock.now().addingTimeInterval(30)
        h.clock.advance(by: 40)
        h.fetcher.details.withLock { $0 = ["101": h.room("101", title: "배포 알림", seq: 7, read: 5)] }
        h.fetcher.pages.withLock {
            $0 = ["101": DoorayChannelLogsPage(entries: [
                entry(5, room: "101", at: unreadAt.addingTimeInterval(-20)),
                entry(6, room: "101", at: unreadAt), entry(7, room: "101", at: unreadAt.addingTimeInterval(5)),
            ], hasPrev: true)]
        }
        h.send(.read(channelId: "101", through: 5))

        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 5, unsequencedThrough: unreadAt.addingTimeInterval(-1)),
        ])

        // Without the last read entry, the page cannot show where the unread messages begin.
        h.applied.removeAll()
        h.fetcher.pages.withLock {
            $0 = ["101": DoorayChannelLogsPage(entries: [entry(7, room: "101", at: unreadAt)], hasPrev: true)]
        }
        h.send(.read(channelId: "101", through: 5))
        #expect(h.applied.elements.map(\.receipt.unsequencedThrough) == [nil])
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

    @Test("Failed lookups recover from the directory, and disconnecting stops retries")
    func failureRetriesUntilDisconnected() {
        let h = Harness()
        h.fetcher.directory.withLock { $0 = nil }
        h.send(.connected)
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all"])

        h.fetcher.directory.withLock { $0 = [h.room("101", title: "배포 알림", seq: 5, read: 5)] }
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.applied.elements.map(\.receipt.channelId) == ["101"])

        h.send(.read(channelId: "101", through: 6)) // No detail is available.
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all", "all", "101", "all"])

        h.fetcher.directory.withLock { $0 = nil }
        h.send(.connected)
        h.send(.disconnected)
        h.scheduler.advance(by: 600) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements.count == 6)
    }

    @Test("Server rooms supply title mappings and read state when the Messenger log is missing")
    func logWatcherUsesServerRooms() throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let settings = InMemorySettingsStore(initial: SettingsSnapshot())
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path, clock: clock,
                scheduler: FakeScheduler(clock: clock), settingsStore: settings, callbackQueue: nil,
                apiHostProvider: { Self.host }
            )
            let events = LockedArray<ReadSyncEvent>()
            watcher.onEvent = { events.append($0) }
            watcher.seedForTesting()
            let readAt = clock.now()
            func room(_ id: String, _ title: String, cutoff: Date? = nil) -> ServerRoom {
                ServerRoom(title: title, updatedAt: readAt,
                           receipt: RoomReadReceipt(channelId: id, through: 5, unsequencedThrough: cutoff))
            }
            // More rooms than the log-derived cache used to keep.
            let many = (1000..<1700).map { room("\($0)", "대화방 \($0)") }
            let rooms = many + [room("101", "배포 알림", cutoff: readAt), room("201", "홍길동"), room("202", "홍길동")]
            watcher.recordServerRooms(rooms, tenantHost: Self.host)
            watcher.syncForTesting()

            #expect(watcher.lookupChannelId(forTitle: "배포 알림") == "101")
            #expect(many.allSatisfy { watcher.lookupChannelId(forTitle: $0.title ?? "") == $0.receipt.channelId })
            #expect(watcher.isTitleMappingAmbiguous("홍길동"))
            #expect(events.elements == [.roomsRead(rooms.map(\.receipt), tenantHost: Self.host)])
            func isRead(_ offset: TimeInterval) -> Bool {
                watcher.isAlreadyRead(channelId: nil, title: "배포 알림",
                                      deliveredDate: readAt.addingTimeInterval(offset), tenantHost: Self.host)
            }
            #expect(isRead(0))
            #expect(!isRead(0.1))

            watcher.recordServerRooms([room("999", "다른 조직")], tenantHost: "other.invalid")
            watcher.syncForTesting()
            #expect(watcher.lookupChannelId(forTitle: "다른 조직") == nil)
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
            memberIdProvider: { nil }, activeChannelIdProvider: { nil }, clock: clock,
            scheduler: FakeScheduler(clock: clock), callbackQueue: nil, initialLowPowerMode: false,
            eventStream: stream, apiHostProvider: { Self.host }
        )
        let signals = LockedArray<RoomSyncSignal>()
        watcher.onRoomSyncSignal = { signal, host in
            #expect(host == Self.host)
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
        send(.disconnected)
        send(.connected(memberId: "42"))
        watcher.setDisplaySleeping(true)
        watcher.flushForTesting()
        #expect(signals.elements == [.connected, .read(channelId: "101", through: 5), .disconnected, .connected, .disconnected])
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
            DoorayRoomSummary(channelId: "102", isDirect: true, opponentId: "901", seq: 4, readSeq: 4, unreadCount: 0, updatedAt: date),
        ])
        let thread = Data(#"{"result":{"content":{"channelId":"103","type":"thread","seq":1,"readSeq":0}}}"#.utf8)
        #expect(DoorayRoomSummary.decode(thread) == [])
        #expect(DoorayRoomSummary.decode(Data(#"{"result":{}}"#.utf8)) == nil)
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
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host), session: session, callbackQueue: nil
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
