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
        /// Returned instead of `pages` when more than 100 rows are requested.
        let widePages = LockedBox<[String: DoorayChannelLogsPage]>([:])
        let names = LockedBox<[String: String]>([:])
        let threads = LockedBox<[DoorayThreadChannelSummary]>([])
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
            let page = (limit > 100 ? widePages.value[channelId] : nil) ?? pages.value[channelId]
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
        let identified = LockedArray<DoorayNotification>()
        let identifiedDeliveries = LockedArray<UUID>()
        let order = LockedArray<String>()
        let logger = StubLogger()
        let accountGeneration = LockedBox(UInt64(0))
        let sync: RoomReadSynchronizer

        init(
            beforeAccountRead: @escaping @Sendable () -> Void = {},
            confirmedAccount: (@Sendable (String?) -> UInt64?)? = nil,
            sharedTitles: [String: Set<String>] = [:], callbackQueue: DispatchQueue? = nil, clock: FakeClock = FakeClock(),
            scheduler: FakeScheduler? = nil, directoryWatcher: DoorayLogWatcher? = nil,
            readClockGeneration: @escaping @Sendable () -> UInt64 = { 0 },
            candidates: (@Sendable (String) -> Set<String>)? = nil,
            publish: @escaping @Sendable (
                [ServerRoom], RoomDirectoryUpdate, UInt64, @escaping @Sendable (RoomReadPublication) -> Void
            ) -> Void = { _, _, _, done in done(.accepted) }
        ) {
            self.clock = clock
            self.scheduler = scheduler ?? FakeScheduler(clock: clock)
            let (applied, completeLists, identified, identifiedDeliveries, order) = (applied, completeLists, identified, identifiedDeliveries, order)
            sync = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, scheduler: self.scheduler, logger: logger, callbackQueue: callbackQueue,
                directoryWatcher: directoryWatcher, accountGenerationProvider: { [accountGeneration] host in
                    beforeAccountRead()
                    if let confirmedAccount { return confirmedAccount(host) }
                    return accountGeneration.value
                },
                readClockGeneration: readClockGeneration,
                candidates: { title, host in
                    host == RoomReadSynchronizerTests.host ? candidates?(title) ?? sharedTitles[title] ?? [] : []
                }
            ) { rooms, update, host, _, clockGeneration, _, published in
                #expect(host == RoomReadSynchronizerTests.host)
                applied.append(contentsOf: rooms)
                completeLists.append(update == .complete)
                order.append(contentsOf: rooms.map { "read \($0.receipt.channelId)" })
                publish(rooms, update, clockGeneration, published)
            }
            sync.onResolved = { message, delivery in
                identified.append(message)
                identifiedDeliveries.append(delivery)
                order.append("identified \(message.channelId ?? "-")")
            }
        }

        func delivery(_ recId: Int64, _ title: String, _ body: String, at date: Date) -> DoorayNotification {
            var item = NotificationClassifier.makeNotification(
                recId: recId, title: title, subtitle: nil, body: body, deliveredDate: date, isTest: false, rule: MentionRule()
            )
            item.tenantHost = RoomReadSynchronizerTests.host
            item.roomReadAccountGeneration = accountGeneration.value
            return item
        }

        func resolve(_ item: DoorayNotification) {
            sync.resolve(item)
            sync.flushForTesting()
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
                channelId: id, isDirect: opponent != nil, title: title, opponentId: opponent,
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

    @Test("A delivery under a shared title is identified by the one room whose log holds it")
    func sharedTitleDeliveryIsIdentified() {
        let h = Harness(sharedTitles: ["홍길동": ["201", "202"]])
        h.send(.connected)
        let at = h.clock.now()
        h.fetcher.pages.withLock {
            $0 = [
                "201": page(hasPrev: true, entry(4, room: "201", at: at.addingTimeInterval(-60), text: "네"),
                            entry(5, room: "201", at: at, text: "확인했습니다"),
                            entry(6, room: "201", at: at.addingTimeInterval(30), text: "수고하셨습니다")),
                // The same words long before do not count.
                "202": page(hasPrev: true, entry(9, room: "202", at: at.addingTimeInterval(-60), text: "확인했습니다"),
                            entry(10, room: "202", at: at.addingTimeInterval(1), text: "네"),
                            entry(11, room: "202", at: at.addingTimeInterval(31), text: "수고하셨습니다")),
            ]
        }
        let first = h.delivery(1, "홍길동", "확인했습니다", at: at.addingTimeInterval(1))
        let second = h.delivery(2, "홍길동", "네", at: at.addingTimeInterval(2))
        h.resolve(first)
        h.resolve(second)
        #expect(h.identified.elements.map(\.channelId) == ["201", "202"])
        #expect(h.identified.elements.map(\.channelSeq) == [5, 10])
        #expect(h.identified.elements.allSatisfy { $0.recId == 0 && $0.tenantHost == Self.host && !$0.channelIdInferredFromTitle })
        #expect(h.identifiedDeliveries.elements == [first.id, second.id])

        // Both rooms received the same words at the same moment, so neither is chosen and no later log can tell.
        h.resolve(h.delivery(3, "홍길동", "수고하셨습니다", at: at.addingTimeInterval(31)))
        let requests = h.fetcher.logRequests.elements.count
        h.send(.connected)
        #expect(h.identified.elements.count == 2)
        #expect(h.fetcher.logRequests.elements.count == requests)
    }

    enum PausedWebhookIdentification: CaseIterable { case unread, alreadyRead, ambiguous }

    @Test("Paused webhook attachment mentions wait for unique unread room identification",
          arguments: PausedWebhookIdentification.allCases)
    func pausedWebhookAttachmentAfterRoomIdentification(identification: PausedWebhookIdentification) throws {
        let title = "Grafana Alerts"
        let body = "Grafana: [FIRING:1] High CPU Usage"
        let h = Harness(sharedTitles: [title: ["201", "202"]])
        let settings = InMemorySettingsStore(initial: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: ["@dev"], isPaused: true
        ))
        let board = BoardEngine(clock: h.clock, calendar: SystemCalendar(), settingsStore: settings, scheduler: h.scheduler)
        let resolutions = LockedArray<DoorayNotification>()
        let correlationEffects = LockedArray<BoardEffect>()
        h.sync.onResolved = { message, id in
            resolutions.append(message)
            correlationEffects.append(contentsOf: board.correlateReply(message, with: id))
        }
        func requests(_ effects: [BoardEffect]) -> [BoardEffect] {
            effects.filter { if case .requestAttachmentEnrichment = $0 { return true }; return false }
        }

        let at = h.clock.now()
        let delivery = h.delivery(1, title, body, at: at)
        try #require(delivery.priority == .bot && delivery.channelId == nil)
        #expect(requests(board.showBatch([delivery])).isEmpty)
        let initialDigest = try #require(board.snapshot.pausedCatchUpSummary)
        try #require(!initialDigest.contains("중요"))

        let attachment = NotificationAttachment(title: nil, text: "@dev 확인", titleLink: nil, colorHex: nil)
        func webhookLog(in room: String) -> DoorayChannelLogsPage {
            page(DoorayChannelLogEntry(
                id: "5", channelId: room, seq: 5, type: 1, senderId: nil, senderName: delivery.sender,
                sentAt: at, text: delivery.cleanBody, isBotMessage: true, attachment: attachment
            ))
        }
        h.fetcher.pages.value = [
            "201": webhookLog(in: "201"), "202": identification == .ambiguous ? webhookLog(in: "202") : page(),
        ]
        h.send(.connected)
        if identification == .alreadyRead {
            let receipt = RoomReadReceipt(channelId: "201", through: 5, unsequencedThrough: nil)
            _ = board.markRoomsRead([receipt], tenantHost: Self.host, accountGeneration: 0)
            #expect(board.snapshot.pausedCatchUpSummary == initialDigest)
        }
        h.resolve(delivery)
        #expect(h.fetcher.logRequests.elements == ["201", "202"])
        #expect(board.snapshot.cards.isEmpty)

        if identification == .alreadyRead {
            #expect(resolutions.elements.map(\.channelId) == ["201"])
            #expect(requests(correlationEffects.elements).isEmpty)
            #expect(board.snapshot.pausedArrivalCount == 0)
            #expect(board.snapshot.pausedCatchUpSummary == nil)
            return
        }
        #expect(board.snapshot.pausedCatchUpSummary == initialDigest)
        if identification == .ambiguous {
            #expect(resolutions.elements.isEmpty)
            #expect(requests(correlationEffects.elements).isEmpty)
            return
        }
        let resolved = try #require(resolutions.elements.first)
        let request = try #require(requests(correlationEffects.elements).first)
        #expect(requests(correlationEffects.elements).count == 1)
        guard case .requestAttachmentEnrichment(let item, "201") = request else {
            Issue.record("Expected enrichment for the identified room")
            return
        }
        #expect(item.id == delivery.id && item.channelId == "201" && item.channelSeq == 5)
        #expect(requests(board.correlateReply(resolved, with: delivery.id)).isEmpty)

        let stale = board.applyAttachment(notificationId: item.id, channelId: "202", attachment: attachment)
        #expect(!stale.applied && stale.effects.isEmpty)
        #expect(board.snapshot.pausedCatchUpSummary == initialDigest)

        let completion = board.applyAttachment(notificationId: item.id, channelId: "201", attachment: attachment)
        #expect(completion.applied)
        #expect(completion.effects.contains(.notifyActiveCountChanged(0)))
        #expect(board.snapshot.pausedCatchUpSummary == "일시정지 중 알림 1건 · 중요 1건 · 주요: \(title)")
        #expect(board.snapshot.cards.isEmpty)

        settings.update { $0.isPaused = false }
        #expect(requests(board.openPausedArrivals()).isEmpty)
        let replayed = try #require(board.snapshot.cards.first?.messages.first)
        #expect(replayed.id == delivery.id && replayed.priority == .mention && replayed.attachment == attachment)
        #expect(board.snapshot.pausedArrivalCount == 0)
    }

    @Test("A truncated room log cannot establish uniqueness until it covers the matching window",
          arguments: [false, true])
    func truncatedCandidateLogDoesNotProveUniqueness(hiddenMatch: Bool) {
        let h = Harness(sharedTitles: ["홍길동": ["201", "202"]])
        h.send(.connected)
        let at = h.clock.now()
        let delivery = h.delivery(1, "홍길동", "확인했습니다", at: at)
        let matchingPage = page(hasPrev: true, entry(5, room: "201", at: at.addingTimeInterval(-6)),
                                entry(6, room: "201", at: at, text: "확인했습니다"))
        let newer = (11...30).map { entry(Int64($0), room: "202", at: at.addingTimeInterval(Double($0))) }
        let boundaryEntry = entry(10, room: "202", at: at.addingTimeInterval(-5))
        h.fetcher.pages.withLock {
            $0 = ["201": matchingPage, "202": DoorayChannelLogsPage(entries: newer, hasPrev: true)]
        }
        h.resolve(delivery)
        #expect(h.identifiedDeliveries.elements.isEmpty)
        #expect(h.fetcher.logRequests.elements == ["201", "202"])
        #expect(h.fetcher.logLimits.elements == [20, 20])

        // At the inclusive lower bound, an omitted entry could still share its timestamp.
        h.fetcher.pages.withLock {
            $0["202"] = DoorayChannelLogsPage(entries: [boundaryEntry] + newer, hasPrev: true)
        }
        h.send(.connected)
        #expect(h.identifiedDeliveries.elements.isEmpty)
        #expect(h.fetcher.logLimits.elements == [20, 20, 100, 100])

        let earlier = entry(8, room: "202", at: at.addingTimeInterval(-6))
        let hidden = entry(9, room: "202", at: at.addingTimeInterval(-5), text: hiddenMatch ? "확인했습니다" : "다른 말")
        h.fetcher.pages.withLock {
            $0["202"] = DoorayChannelLogsPage(entries: [earlier, hidden, boundaryEntry] + newer, hasPrev: true)
        }
        h.send(.connected)
        #expect(h.identifiedDeliveries.elements == (hiddenMatch ? [] : [delivery.id]))
        #expect(h.identified.elements.compactMap(\.channelId) == (hiddenMatch ? [] : ["201"]))
        #expect(h.fetcher.logLimits.elements == [20, 20, 100, 100, 100, 100])
    }

    @Test("A delivery under an unknown title is identified among the rooms that received a message at that moment")
    func unknownTitleDeliveryIsIdentifiedFromRoomMessages() {
        let h = Harness()
        h.fetcher.directory.withLock { $0 = [h.room("300", title: "배포 알림", seq: 9, read: 9)] }
        h.send(.connected)
        h.send(.message(channelId: "303"))
        h.clock.advance(by: 60)
        let at = h.clock.now()
        h.fetcher.pages.withLock {
            $0 = [
                "301": page(entry(7, room: "301", at: at, text: "회의 시작합니다")),
                "302": page(entry(3, room: "302", at: at, text: "다른 말")),
                // Its message came a minute earlier, so this room is never consulted.
                "303": page(entry(5, room: "303", at: at, text: "회의 시작합니다")),
                "304": page(entry(2, room: "304", at: at.addingTimeInterval(2), text: "점심 드실 분")),
                // A room with a title would have delivered under that title, so it is never consulted either.
                "300": page(entry(9, room: "300", at: at, text: "회의 시작합니다")),
            ]
        }
        h.send(.message(channelId: "300"))
        h.send(.message(channelId: "301"))
        h.send(.message(channelId: "302"))
        let first = h.delivery(1, "김개발, 이영희", "회의 시작합니다", at: at.addingTimeInterval(1))
        h.resolve(first)
        // Another room could still report the same words, including at the boundary.
        h.advance(by: 6)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        h.advance(by: 1)
        #expect(h.identified.elements.map(\.channelId) == ["301"])
        #expect(h.identified.elements.map(\.channelSeq) == [7])
        #expect(h.identifiedDeliveries.elements == [first.id])
        #expect(Set(h.fetcher.logRequests.elements) == ["301", "302"])

        // The notification can be seen before the socket reports its room.
        h.advance(by: 20)
        let later = h.clock.now()
        h.fetcher.pages.withLock { $0["304"] = page(entry(2, room: "304", at: later, text: "점심 드실 분")) }
        h.resolve(h.delivery(2, "박민수, 최지우", "점심 드실 분", at: later))
        #expect(h.identified.elements.count == 1)
        h.advance(by: 1)
        h.send(.message(channelId: "304"))
        h.advance(by: 5)
        #expect(h.identified.elements.map(\.channelId) == ["301", "304"])

        // Without a message near the delivery there is no room to ask.
        h.advance(by: 60)
        let requests = h.fetcher.logRequests.elements.count
        h.resolve(h.delivery(3, "박민수, 최지우", "점심 드실 분", at: h.clock.now()))
        h.advance(by: 6)
        #expect(h.fetcher.logRequests.elements.count == requests)
        #expect(h.identified.elements.count == 2)
    }

    @Test("Every candidate reported in the full unknown-title window participates", arguments: ["same", "different", "unavailable"])
    func unknownTitleWaitsForEveryCandidate(secondPage: String) {
        let h = Harness()
        h.send(.connected)
        h.advance(by: 6)
        let at = h.clock.now()
        h.fetcher.pages.withLock {
            $0["301"] = page(entry(7, room: "301", at: at, text: "회의 시작합니다"))
            if secondPage != "unavailable" {
                $0["302"] = page(entry(3, room: "302", at: at, text: secondPage == "same" ? "회의 시작합니다" : "다른 말"))
            }
        }
        h.send(.message(channelId: "301"))
        let delivery = h.delivery(1, "김개발, 이영희", "회의 시작합니다", at: at)
        h.resolve(delivery)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        h.scheduler.advance(by: 5) { h.sync.flushForTesting() }
        h.send(.message(channelId: "302"))
        h.send(.message(channelId: "302"))
        #expect(h.identified.elements.isEmpty)
        h.scheduler.advance(by: 1) { h.sync.flushForTesting() }

        #expect(h.fetcher.logRequests.elements == ["301", "302"])
        #expect(h.identifiedDeliveries.elements == (secondPage == "different" ? [delivery.id] : []))
        #expect(h.identified.elements.compactMap(\.channelId) == (secondPage == "different" ? ["301"] : []))
    }

    @Test("Room identification waits for logs to reach the observed socket sequence",
          arguments: ["same", "different", "unknown", "latest"])
    func roomIdentificationWaitsForSocketSequence(catchUp: String) {
        final class Stream: ThreadEventStreaming, @unchecked Sendable {
            let receiver = LockedBox<(@Sendable (ThreadSocketEvent) -> Void)?>(nil)
            func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { receiver.value = receive }
            func stop() { receiver.value = nil }
        }
        let h = Harness()
        let stream = Stream()
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: h.fetcher, settingsStore: InMemorySettingsStore(initial: SettingsSnapshot()),
            memberIdProvider: { nil }, activeChannelIdProvider: { nil }, clock: h.clock, monotonicClock: h.clock,
            scheduler: h.scheduler, callbackQueue: nil, initialLowPowerMode: false,
            eventStream: stream, apiHostProvider: { Self.host }
        )
        watcher.onRoomSyncSignal = { signal, host, _ in
            h.sync.handle(signal, tenantHost: host, connectedAccountGeneration: h.accountGeneration.value)
        }
        watcher.start()
        watcher.flushForTesting()
        defer { watcher.stop() }

        func send(_ event: ThreadSocketEvent) {
            stream.receiver.value?(event)
            watcher.flushForTesting()
            h.sync.flushForTesting()
        }
        func receive(_ json: String) {
            for event in ThreadSocket.decode(Data(json.utf8), memberId: "7").events { send(event) }
        }
        send(.connected(memberId: "7"))
        h.advance(by: 6)
        let at = h.clock.now()
        h.fetcher.pages.value = [
            "301": page(entry(7, room: "301", at: at)),
            "302": page(entry(3, room: "302", at: at, text: "다른 말")),
        ]
        if catchUp == "latest" {
            h.fetcher.pages.withLock {
                $0["302"] = page(
                    entry(5, room: "302", at: at, text: "가장 최근"),
                    entry(4, room: "302", at: at, text: "다른 말"),
                    entry(3, room: "302", at: at, text: "이전 기록")
                )
            }
        }
        receive(#"{"type":"channelLogCreate","content":{"channelId":"301","seq":7}}"#)
        let observed = #"{"type":"channelLogCreate","content":{"channelId":"302","seq":"4"}}"#
        if catchUp == "same" || catchUp == "latest" { receive(observed) }
        let delivery = h.delivery(1, "이름 없는 방", "기록", at: at)
        h.resolve(delivery)
        if catchUp == "different" { receive(observed) }
        if catchUp != "unknown" {
            receive(#"{"type":"channelLogCreate","content":{"channelId":"302","seq":3}}"#)
        }
        // Unknown fields and invalid sequences signal activity, not log coverage.
        receive(#"{"type":"channelLogCreate","contents":[{"channelId":"302","latestSeq":99},{"channelId":"302","seq":true}]}"#)
        h.scheduler.advance(by: 6) { h.sync.flushForTesting() }

        #expect(h.fetcher.logRequests.elements == ["301", "302"])
        if catchUp == "unknown" || catchUp == "latest" {
            #expect(h.identifiedDeliveries.elements == [delivery.id])
            #expect(h.identified.elements.compactMap(\.channelId) == ["301"])
            return
        }
        #expect(h.identifiedDeliveries.elements.isEmpty)

        h.fetcher.pages.withLock {
            $0["302"] = page(entry(4, room: "302", at: at, text: catchUp == "same" ? "기록" : "다른 말"))
        }
        send(.disconnected)
        send(.connected(memberId: "7"))
        #expect(h.fetcher.logRequests.elements == ["301", "302", "301", "302"])
        #expect(h.identifiedDeliveries.elements == (catchUp == "different" ? [delivery.id] : []))
        #expect(h.identified.elements.compactMap(\.channelId) == (catchUp == "different" ? ["301"] : []))
    }

    @Test("A delayed notification requires only socket sequences within its own matching window",
          arguments: [0.0, 5, 9, 11], [true, false])
    func delayedNotificationUsesOnlyInWindowSequences(laterOffset: TimeInterval, caughtUpToFirst: Bool) {
        let h = Harness()
        h.send(.connected)
        h.advance(by: 6)
        let at = h.clock.now()
        let matchedSeq: Int64 = caughtUpToFirst ? 7 : 6
        h.fetcher.pages.value = ["301": page(entry(matchedSeq, room: "301", at: at))]
        h.send(.message(channelId: "301", seq: 7))
        h.clock.advance(by: laterOffset)
        h.send(.message(channelId: "301", seq: 8))
        h.clock.advance(by: 1 + max(0, 5 - laterOffset))

        let delivery = h.delivery(1, "이름 없는 방", "기록", at: at)
        h.resolve(delivery)

        let shouldIdentify = caughtUpToFirst && laterOffset > 5
        #expect(h.fetcher.logRequests.elements == ["301"])
        #expect(h.identifiedDeliveries.elements == (shouldIdentify ? [delivery.id] : []))
        #expect(h.identified.elements.compactMap(\.channelSeq) == (shouldIdentify ? [7] : []))
    }

    @Test("Evicting sequence evidence within the matching window prevents delayed identification")
    func unknownTitleSequencedSocketBurst() {
        let h = Harness()
        h.send(.connected)
        h.advance(by: 6)
        let at = h.clock.now()
        h.fetcher.pages.value = [
            "301": page(entry(1, room: "301", at: at)),
            "302": page(entry(256, room: "302", at: at.addingTimeInterval(2.56), text: "다른 말")),
        ]
        h.send(.message(channelId: "301", seq: 1))
        for seq in 1...256 {
            h.clock.advance(by: 0.01)
            h.sync.handle(.message(channelId: "302", seq: Int64(seq)), tenantHost: Self.host,
                          connectedAccountGeneration: h.accountGeneration.value)
        }
        h.clock.advance(by: 6)
        h.resolve(h.delivery(1, "이름 없는 방", "기록", at: at))

        #expect(h.fetcher.logRequests.elements.isEmpty)
        #expect(h.identifiedDeliveries.elements.isEmpty)

        let later = h.clock.now()
        h.fetcher.pages.value = ["301": page(entry(2, room: "301", at: later))]
        h.send(.message(channelId: "301", seq: 2))
        let delivery = h.delivery(2, "이름 없는 방", "기록", at: later)
        h.resolve(delivery)
        h.scheduler.advance(by: 6) { h.sync.flushForTesting() }

        #expect(h.fetcher.logRequests.elements == ["301"])
        #expect(h.identifiedDeliveries.elements == [delivery.id])
        #expect(h.identified.elements.compactMap(\.channelSeq) == [2])
    }

    @Test("Repeated messages do not crowd out another room's pre-delivery evidence", arguments: [true, false])
    func unknownTitleRepeatedSocketBurst(sameBody: Bool) {
        let h = Harness()
        h.fetcher.directory.withLock { $0 = ["301", "302"].map { h.room($0, seq: 0, read: 0) } }
        h.send(.connected)
        h.advance(by: 6)
        let at = h.clock.now()
        h.fetcher.pages.withLock {
            $0["301"] = page(entry(7, room: "301", at: at))
            $0["302"] = page(entry(3, room: "302", at: at, text: sameBody ? "기록" : "다른 말"))
        }
        h.send(.message(channelId: "302"))
        for _ in 0..<256 {
            h.clock.advance(by: 0.01)
            h.sync.handle(.message(channelId: "301"), tenantHost: Self.host, connectedAccountGeneration: h.accountGeneration.value)
        }
        h.sync.flushForTesting()
        let delivery = h.delivery(1, "이름 없는 방", "기록", at: h.clock.now())
        h.resolve(delivery)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        h.scheduler.advance(by: 6) { h.sync.flushForTesting() }

        #expect(h.fetcher.logRequests.elements == ["301", "302"])
        #expect(h.identifiedDeliveries.elements == (sameBody ? [] : [delivery.id]))
        #expect(h.identified.elements.compactMap(\.channelId) == (sameBody ? [] : ["301"]))
    }

    @Test("A burst beyond the recent evidence bound cannot resolve a nearby unknown title")
    func unknownTitleDistinctSocketBurst() {
        let h = Harness()
        let laterRooms = (303...557).map(String.init)
        h.fetcher.directory.withLock { $0 = (["301", "302"] + laterRooms).map { h.room($0, seq: 0, read: 0) } }
        h.send(.connected)
        h.advance(by: 6)
        let at = h.clock.now()
        h.send(.message(channelId: "301"))
        h.clock.advance(by: 4)
        let delivered = h.clock.now()
        h.send(.message(channelId: "302"))
        h.fetcher.pages.withLock {
            $0["301"] = page(entry(1, room: "301", at: at))
            $0["302"] = page(entry(1, room: "302", at: delivered))
        }

        // Only 301 and 302 are in the matching window, but the delayed OS delivery arrives
        // after enough later rooms have reported messages to evict the first candidate.
        h.clock.advance(by: 7)
        for id in laterRooms {
            h.sync.handle(.message(channelId: id), tenantHost: Self.host, connectedAccountGeneration: h.accountGeneration.value)
        }
        h.sync.flushForTesting()
        h.resolve(h.delivery(1, "이름 없는 방", "기록", at: delivered))

        #expect(h.fetcher.logRequests.elements.isEmpty)
        #expect(h.identified.elements.isEmpty)

        // The excess evidence must not suspend correlation outside the affected time range.
        h.clock.advance(by: 6)
        let later = h.clock.now()
        h.fetcher.pages.withLock { $0["557"] = page(entry(2, room: "557", at: later)) }
        h.send(.message(channelId: "557"))
        let delivery = h.delivery(2, "이름 없는 방", "기록", at: later)
        h.resolve(delivery)
        h.scheduler.advance(by: 6) { h.sync.flushForTesting() }

        #expect(h.fetcher.logRequests.elements == ["557"])
        #expect(h.identifiedDeliveries.elements == [delivery.id])
        #expect(h.identified.elements.compactMap(\.channelSeq) == [2])
    }

    @Test("Separate message windows in one room do not count as continuous activity")
    func unknownTitleSparseSocketEvents() {
        let h = Harness()
        h.fetcher.directory.withLock { $0 = ["301", "302"].map { h.room($0, seq: 0, read: 0) } }
        h.send(.connected)
        h.send(.message(channelId: "301"))
        h.clock.advance(by: 6)
        let delivered = h.clock.now()
        h.send(.message(channelId: "302"))
        h.clock.advance(by: 6)
        h.send(.message(channelId: "301"))
        h.fetcher.pages.withLock {
            $0["301"] = page(entry(1, room: "301", at: delivered))
            $0["302"] = page(entry(1, room: "302", at: delivered))
        }

        let delivery = h.delivery(1, "이름 없는 방", "기록", at: delivered)
        h.resolve(delivery)
        #expect(h.fetcher.logRequests.elements == ["302"])
        #expect(h.identifiedDeliveries.elements == [delivery.id])
        #expect(h.identified.elements.compactMap(\.channelId) == ["302"])
    }

    @Test("Identification waits for the shared titles from a directory to become visible")
    func directoryTitlePublicationWakesIdentification() {
        let titles = LockedBox<Set<String>>([])
        let publishDirectory = LockedBox<(@Sendable () -> Void)?>(nil)
        let h = Harness(candidates: { title in title == "홍길동" ? titles.value : [] }) { rooms, update, _, done in
            guard update == .complete else { done(.accepted); return }
            publishDirectory.withLock { $0 = {
                titles.withLock { $0 = Set(rooms.filter { $0.title == "홍길동" }.map(\.receipt.channelId)) }
                done(.accepted)
            } }
        }
        let at = h.clock.now()
        let first = h.room("201", title: "홍길동", seq: 5, read: 5)
        h.fetcher.directory.withLock { $0 = [first, h.room("202", title: "홍길동", seq: 3, read: 3)] }
        h.fetcher.details.withLock { $0["201"] = first }
        h.fetcher.pages.withLock {
            $0["201"] = page(entry(5, room: "201", at: at, text: "확인했습니다"))
            $0["202"] = page(entry(3, room: "202", at: at, text: "다른 말"))
        }
        let delivery = h.delivery(1, "홍길동", "확인했습니다", at: at)
        h.resolve(delivery)
        h.send(.connected)
        #expect(h.fetcher.logRequests.elements.isEmpty)

        h.send(.read(channelId: "201", through: 5))
        #expect(h.fetcher.requests.elements == ["all"])
        publishDirectory.value?()
        h.sync.flushForTesting()
        #expect(h.fetcher.logRequests.elements == ["201", "202"])
        #expect(h.identifiedDeliveries.elements == [delivery.id])
    }

    @Test("A new title candidate published during a lookup invalidates its old result")
    func changedTitleCandidatesInvalidateActiveLookup() {
        let titles = LockedBox<Set<String>>(["301"])
        let publishRoom = LockedBox<(@Sendable () -> Void)?>(nil)
        let h = Harness(candidates: { title in title == "홍길동" ? titles.value : [] }) { _, update, _, done in
            guard update == .read else { done(.accepted); return }
            publishRoom.withLock { $0 = {
                titles.withLock { _ = $0.insert("302") }
                done(.accepted)
            } }
        }
        let at = h.clock.now()
        h.fetcher.pages.withLock {
            $0["301"] = page(entry(7, room: "301", at: at))
            $0["302"] = page(entry(3, room: "302", at: at))
        }
        h.fetcher.details.withLock { $0["302"] = h.room("302", title: "홍길동", seq: 3, read: 3) }
        h.fetcher.heldLogRoom.withLock { $0 = "301" }
        h.send(.connected)
        h.resolve(h.delivery(1, "홍길동", "기록", at: at))
        #expect(h.fetcher.logRequests.elements == ["301"])
        h.send(.read(channelId: "302", through: 3))
        h.fetcher.heldLogRoom.withLock { $0 = nil }
        h.fetcher.heldLog.value?()
        h.sync.flushForTesting()
        #expect(h.identified.elements.isEmpty)

        publishRoom.value?()
        h.sync.flushForTesting()
        #expect(h.fetcher.logRequests.elements == ["301", "301", "302"])
        #expect(h.identified.elements.isEmpty)
    }

    @Test("More than five unknown-title candidates cannot resolve a delivery")
    func unknownTitleCandidateOverflowDoesNotFetchLogs() {
        let h = Harness()
        h.send(.connected)
        h.advance(by: 6)
        let at = h.clock.now()
        h.fetcher.pages.withLock { $0["301"] = page(entry(1, room: "301", at: at)) }
        h.send(.message(channelId: "301"))
        h.resolve(h.delivery(1, "이름 없는 방", "기록", at: at))
        for id in 302...306 { h.send(.message(channelId: "\(id)")) }
        h.scheduler.advance(by: 6) { h.sync.flushForTesting() }

        #expect(h.fetcher.logRequests.elements.isEmpty)
        #expect(h.identified.elements.isEmpty)
    }

    @Test("An unknown title stays unidentified when messages near the delivery may have been missed")
    func incompleteMessageHistoryPreventsIdentification() {
        // The room that sent the delivery reported its message before the connection was replaced.
        let reconnected = Harness()
        reconnected.send(.connected)
        reconnected.advance(by: 60)
        let at = reconnected.clock.now()
        let pages = ["301": page(entry(7, room: "301", at: at, text: "네")), "302": page(entry(3, room: "302", at: at, text: "네"))]
        reconnected.fetcher.pages.withLock { $0 = pages }
        reconnected.send(.message(channelId: "301"))
        reconnected.resolve(reconnected.delivery(1, "김개발, 이영희", "네", at: at))
        reconnected.advance(by: 1)
        reconnected.send(.connected)
        reconnected.send(.message(channelId: "302"))
        reconnected.advance(by: 6)
        #expect(reconnected.fetcher.logRequests.elements.isEmpty)
        #expect(reconnected.identified.elements.isEmpty)

        // The delivery was seen after the first room's message had already been discarded.
        let late = Harness()
        late.send(.connected)
        late.advance(by: 60)
        late.fetcher.pages.withLock { $0 = pages }
        late.send(.message(channelId: "301"))
        late.advance(by: 3)
        late.send(.message(channelId: "302"))
        late.advance(by: 29)
        late.send(.message(channelId: "303"))
        late.resolve(late.delivery(2, "김개발, 이영희", "네", at: at))
        late.advance(by: 6)
        #expect(late.fetcher.logRequests.elements.isEmpty)
        #expect(late.identified.elements.isEmpty)
    }

    @Test("Waiting deliveries share one timer and deliveries closing together share one log request per room")
    func waitingDeliveriesShareOneTimer() {
        let h = Harness()
        h.send(.connected)
        h.advance(by: 60)
        let at = h.clock.now()
        h.fetcher.pages.withLock {
            $0 = [
                "301": page(entry(7, room: "301", at: at, text: "첫 번째"),
                            entry(8, room: "301", at: at, text: "같은 시각")),
                "302": page(entry(3, room: "302", at: at.addingTimeInterval(3), text: "두 번째")),
            ]
        }
        h.send(.message(channelId: "301"))
        h.resolve(h.delivery(1, "김개발, 이영희", "첫 번째", at: at))
        h.resolve(h.delivery(2, "김개발, 이영희", "같은 시각", at: at))
        h.advance(by: 3)
        h.send(.message(channelId: "302"))
        h.resolve(h.delivery(3, "박민수, 최지우", "두 번째", at: at.addingTimeInterval(3)))
        #expect(h.scheduler.pendingCount == 1)
        h.advance(by: 2.01)
        #expect(h.identified.elements.compactMap(\.channelSeq) == [7, 8])
        #expect(h.fetcher.logRequests.elements == ["301", "302"])
        h.advance(by: 3)
        #expect(h.identified.elements.map(\.channelId) == ["301", "301", "302"])
        #expect(h.fetcher.logRequests.elements == ["301", "302", "301", "302"])
        #expect(h.scheduler.pendingCount == 0)

        let burst = h.clock.now()
        h.send(.message(channelId: "302"))
        for index in 0..<200 { h.resolve(h.delivery(Int64(100 + index), "김개발, 이영희", "기록 \(index)", at: burst)) }
        #expect(h.scheduler.pendingCount == 1)
    }

    @Test("Rooms seen near an unknown title are kept until the room list arrives")
    func nearbyRoomsSurviveDelayedDirectory() {
        let h = Harness()
        h.fetcher.directory.withLock { $0 = nil }
        h.send(.connected)
        h.advance(by: 20)
        let at = h.clock.now()
        h.fetcher.pages.withLock {
            $0 = ["300": page(entry(9, room: "300", at: at, text: "네")), "301": page(entry(7, room: "301", at: at, text: "네"))]
        }
        h.send(.message(channelId: "300"))
        h.send(.message(channelId: "301"))
        h.resolve(h.delivery(1, "김개발, 이영희", "네", at: at))
        h.advance(by: 6)
        #expect(h.fetcher.logRequests.elements.isEmpty)

        h.fetcher.directory.withLock { $0 = [h.room("300", title: "배포 알림", seq: 9, read: 9)] }
        h.advance(by: 40)
        #expect(h.identified.elements.map(\.channelId) == ["301"])
    }

    @Test("An unidentified delivery waits for the room list and is retried when a candidate room is read")
    func unidentifiedDeliveryIsRetried() {
        let h = Harness(sharedTitles: ["홍길동": ["201", "202"]])
        let at = h.clock.now()
        h.resolve(h.delivery(1, "홍길동", "확인했습니다", at: at))
        #expect(h.fetcher.logRequests.elements.isEmpty)

        // One room's log cannot be read, so the other cannot be shown to be the only match.
        h.fetcher.pages.withLock { $0 = ["201": page(entry(5, room: "201", at: at, text: "확인했습니다"))] }
        h.send(.connected)
        #expect(Set(h.fetcher.logRequests.elements) == ["201", "202"])
        #expect(h.identified.elements.isEmpty)

        h.fetcher.pages.withLock { $0["202"] = page(entry(9, room: "202", at: at, text: "회의 시작합니다")) }
        h.fetcher.details.withLock {
            $0 = ["300": h.room("300", title: "운영", seq: 3, read: 3), "201": h.room("201", title: "홍길동", seq: 5, read: 5)]
        }
        h.send(.read(channelId: "300", through: 3))
        #expect(h.identified.elements.isEmpty)

        // The read is applied first, so the delivery is retired as soon as it is identified.
        h.order.removeAll()
        h.send(.read(channelId: "201", through: 5))
        #expect(h.order.elements == ["read 201", "identified 201"])
    }

    @Test("Deliveries that no log explains stop being retried, and only the newest are kept")
    func unidentifiedDeliveriesAreBounded() {
        let h = Harness(sharedTitles: ["홍길동": ["201", "202"]])
        let at = h.clock.now()
        h.fetcher.pages.withLock { $0 = ["201": page(entry(5, room: "201", at: at, text: "다른 말")), "202": page()] }
        h.resolve(h.delivery(1, "홍길동", "확인했습니다", at: at))
        let attempts = (0..<6).map { _ in
            h.send(.connected)
            return h.fetcher.logRequests.elements.count
        }
        #expect(attempts[0] == 2)
        #expect(attempts[5] == attempts[4])

        h.send(.disconnected)
        for index in 0..<200 { h.resolve(h.delivery(Int64(100 + index), "홍길동", "기록 \(index)", at: at)) }
        h.fetcher.pages.withLock {
            $0["201"] = DoorayChannelLogsPage(entries: (0..<200).map {
                entry(Int64(100 + $0), room: "201", at: at, text: "기록 \($0)")
            }, hasPrev: false)
        }
        h.send(.connected)
        let kept = h.identified.elements.compactMap(\.channelSeq)
        #expect(kept.count < 100)
        #expect(kept.contains(299))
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

        let now = h.clock.now()
        h.send(.connected)

        #expect(h.completeLists.elements == [true])
        #expect(h.applied.elements.map(\.title) == ["배포 알림", nil])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 9, unsequencedThrough: now),
            RoomReadReceipt(channelId: "102", through: 3, unsequencedThrough: nil),
        ])
        #expect(h.logger.messages.contains { $0.contains("event=directoryLoaded") && $0.contains("unnamedDirect=1") })

        h.send(.read(channelId: "101", through: 10))
        #expect(h.applied.elements.last?.receipt == RoomReadReceipt(channelId: "101", through: 10, unsequencedThrough: now))
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "101"])
        #expect(h.completeLists.elements == [true, false])
        #expect(h.fetcher.logRequests.elements.isEmpty)
    }

    @Test("Missing member names cannot narrow a shared title on startup or reconnect", arguments: [false, true])
    func incompleteMemberNamesCannotResolveTitle(reconnect: Bool) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, settingsStore: InMemorySettingsStore(initial: SettingsSnapshot()), callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let h = Harness(
                clock: clock, directoryWatcher: watcher, readClockGeneration: { watcher.captureReadClockGeneration() },
                publish: { rooms, update, generation, done in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                              update: update, originatingClockGeneration: generation, published: done)
                    watcher.syncForTesting()
                }
            )
            let rooms = [
                h.room("201", opponent: "901", seq: 8, read: 8),
                h.room("202", opponent: "902", seq: 10, read: 3),
            ]
            h.fetcher.directory.value = rooms
            if reconnect {
                h.fetcher.names.value = ["901": "Alex", "902": "Alex"]
                h.send(.connected)
                #expect(watcher.isTitleMappingAmbiguous("Alex"))
                #expect(watcher.candidateChannelIds(forTitle: "Alex", tenantHost: Self.host) == ["201", "202"])
                h.applied.removeAll()
            }
            h.fetcher.names.value = ["901": "Alex"]
            h.send(.connected)
            #expect(watcher.lookupChannelId(forTitle: "Alex") == nil)
            #expect(watcher.candidateChannelIds(forTitle: "Alex", tenantHost: Self.host).isEmpty)
            #expect(h.applied.elements.map(\.receipt) == [
                RoomReadReceipt(channelId: "201", through: 8, unsequencedThrough: h.clock.now()),
                RoomReadReceipt(channelId: "202", through: 3, unsequencedThrough: nil),
            ])
            #expect(watcher.isAlreadyRead(channelId: "201", title: "Alex", deliveredDate: h.clock.now(),
                                          tenantHost: Self.host, accountGeneration: 0))
            #expect(!watcher.isAlreadyRead(channelId: nil, title: "Alex", deliveredDate: h.clock.now(),
                                           tenantHost: Self.host, accountGeneration: 0))

            let at = h.clock.now()
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: h.scheduler, deepLinkResolver: StubResolver(apiHost: Self.host), readSyncWatcher: watcher
            )
            var known = h.delivery(99, "Alex", "Verified room message", at: at.addingTimeInterval(1))
            known.channelId = "201"
            known.channelSeq = 9
            let fresh = h.delivery(100, "Alex", "Unidentified room message", at: at.addingTimeInterval(1))
            board.showBatch([known, fresh], bypassFilter: false)
            #expect(board.snapshot.cards.count == 2)
            #expect(board.snapshot.cards.first { $0.messages.contains { $0.id == fresh.id } }?.messages.map(\.id) == [fresh.id])

            let delivery = h.delivery(1, "Alex", "홍길동: Same message", at: at)
            h.fetcher.pages.value = [
                "201": page(entry(8, room: "201", at: at, text: "Same message")),
                "202": page(entry(4, room: "202", at: at, text: "Same message")),
            ]
            h.send(.message(channelId: "202"))
            h.resolve(delivery)
            h.scheduler.advance(by: 6) { h.sync.flushForTesting() }
            #expect(h.identified.elements.isEmpty)
            #expect(h.fetcher.logRequests.elements.isEmpty)

            // A real read can still verify where the unread messages begin, without exposing a name.
            let unreadAt = at.addingTimeInterval(6)
            h.fetcher.details.value = ["202": h.room("202", opponent: "902", seq: 10, read: 4)]
            h.fetcher.pages.value["202"] = page(entry(5, room: "202", at: unreadAt))
            h.send(.read(channelId: "202", through: 4))
            #expect(h.fetcher.logRequests.elements == ["202"])
            #expect(h.applied.elements.last?.receipt == RoomReadReceipt(
                channelId: "202", through: 4, unsequencedThrough: unreadAt.addingTimeInterval(-1)
            ))
            #expect(h.applied.elements.last?.title == nil)
            #expect(watcher.isAlreadyRead(channelId: "202", title: "Alex", deliveredDate: unreadAt.addingTimeInterval(-1),
                                          tenantHost: Self.host, accountGeneration: 0))
            #expect(!watcher.isAlreadyRead(channelId: "202", title: "Alex", deliveredDate: unreadAt,
                                           tenantHost: Self.host, accountGeneration: 0))

            h.fetcher.names.value = ["901": "Alex", "902": "Alex"]
            h.fetcher.directory.value?[1] = h.room("202", opponent: "902", seq: 10, read: 4)
            h.scheduler.advance(by: 54) { h.sync.flushForTesting() }
            #expect(h.fetcher.requests.elements == (reconnect ? ["all", "all", "202", "all"] : ["all", "202", "all"]))
            #expect(watcher.lookupChannelId(forTitle: "Alex") == nil)
            #expect(watcher.candidateChannelIds(forTitle: "Alex", tenantHost: Self.host) == ["201", "202"])
            #expect(h.identifiedDeliveries.elements == [delivery.id])
            #expect(h.fetcher.logRequests.elements == ["202", "201", "202"])
        }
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
            RoomReadReceipt(channelId: "101", through: 9, unsequencedThrough: h.clock.now()),
            RoomReadReceipt(channelId: "102", through: 3, unsequencedThrough: nil),
        ])
        #expect(h.fetcher.logRequests.elements.isEmpty)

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
        let now = h.clock.now()
        h.send(.connected)

        #expect(h.completeLists.elements == [true])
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
        // One room's update says nothing about the rest of the list.
        #expect(h.completeLists.elements == [true, false])

        // Without the last read entry, the page cannot show where the unread messages begin.
        h.applied.removeAll()
        h.fetcher.pages.withLock {
            $0 = ["101": DoorayChannelLogsPage(entries: [entry(7, room: "101", at: unreadAt)], hasPrev: true)]
        }
        h.send(.read(channelId: "101", through: 5))
        #expect(h.applied.elements.map(\.receipt.unsequencedThrough) == [nil])
    }

    @Test("Reconnecting checks only changed partial reads and preserves deliveries without a proven cutoff")
    func reconnectRecoversPartialReads() {
        let h = Harness()
        let unchanged = (200..<260).map { h.room("\($0)", seq: 9, read: 4) }
        h.fetcher.directory.withLock { $0 = [
            h.room("101", seq: 5, read: 4), h.room("102", seq: 5, read: 4),
        ] + unchanged }
        h.send(.connected)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        h.send(.disconnected)

        h.clock.advance(by: 30)
        let unreadAt = h.clock.now()
        h.fetcher.directory.withLock { $0 = [
            h.room("101", seq: 6, read: 5), h.room("102", seq: 7, read: 5),
        ] + unchanged }
        h.fetcher.pages.withLock { $0 = [
            "101": page(hasPrev: true, entry(5, room: "101", at: unreadAt.addingTimeInterval(-20)), entry(6, room: "101", at: unreadAt)),
            "102": page(hasPrev: true, entry(7, room: "102", at: unreadAt)),
        ] }
        h.applied.removeAll()
        h.send(.connected)

        #expect(h.fetcher.requests.elements == ["all", "all"])
        #expect(h.fetcher.logRequests.elements.sorted() == ["101", "102"])
        #expect(h.applied.elements.last { $0.receipt.channelId == "101" }?.receipt ==
            RoomReadReceipt(channelId: "101", through: 5, unsequencedThrough: unreadAt.addingTimeInterval(-1)))
        #expect(h.applied.elements.filter { $0.receipt.channelId == "102" }.map(\.receipt.unsequencedThrough) == [nil])
        #expect(h.completeLists.elements == [true, true, false])
    }

    enum DirectoryReadBaseline: CaseIterable {
        case omittedReadSeq, laggingReadSeq, noPriorPosition, withdrawn, sequencesOnly
    }

    @Test("Reconnect compares a partial read against the effective sequence published by the full directory",
          arguments: DirectoryReadBaseline.allCases)
    func reconnectUsesPublishedDirectoryReadPosition(baseline: DirectoryReadBaseline) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let notifications = NotificationCenter()
            let readClock = ReadClock(clock: clock, notificationCenter: notifications, elapsed: clock.elapsed)
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, readClock: readClock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            let events = LockedArray<ReadSyncEvent>()
            watcher.onEvent = { events.append($0) }
            watcher.seedForTesting()

            let fetcher = StubFetcher()
            let holdPublication = LockedBox(baseline == .withdrawn || baseline == .sequencesOnly)
            let heldPublication = LockedBox<(@Sendable () -> Void)?>(nil)
            let publications = LockedArray<RoomReadPublication>()
            let sync = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, scheduler: scheduler, callbackQueue: nil,
                directoryWatcher: watcher, accountGenerationProvider: { _ in 0 },
                readClockGeneration: watcher.captureReadClockGeneration
            ) { rooms, update, host, owner, generation, isCurrent, done in
                let publish: @Sendable () -> Void = {
                    watcher.recordServerRooms(rooms, tenantHost: host, accountGeneration: owner, update: update,
                                              isCurrent: isCurrent, originatingClockGeneration: generation) { result in
                        publications.append(result)
                        done(result)
                    }
                    watcher.syncForTesting()
                }
                if holdPublication.value {
                    heldPublication.value = publish
                } else {
                    publish()
                }
            }
            func send(_ signal: RoomSyncSignal) {
                sync.handle(signal, tenantHost: Self.host, connectedAccountGeneration: 0)
                sync.flushForTesting()
            }
            func receipt(_ through: Int64?, cutoff: Date?, directory: Bool = true) -> ReadSyncEvent {
                .roomsRead([RoomReadReceipt(channelId: "101", through: through, unsequencedThrough: cutoff)],
                           tenantHost: Self.host, accountGeneration: 0, replacesDirectory: directory)
            }
            func isRead(at date: Date) -> Bool {
                watcher.isAlreadyRead(channelId: "101", title: "Room", deliveredDate: date,
                                      tenantHost: Self.host, accountGeneration: 0)
            }

            let initial = clock.now()
            fetcher.directory.value = [DoorayRoomSummary(
                channelId: "101", title: "Room", seq: 9, readSeq: baseline == .laggingReadSeq ? 7 : nil,
                unreadCount: baseline == .noPriorPosition ? 1 : 0, updatedAt: initial
            )]
            send(.connected)
            if holdPublication.value {
                let release = try #require(heldPublication.value)
                holdPublication.value = false
                if baseline == .withdrawn {
                    send(.disconnected)
                } else {
                    notifications.post(name: .NSSystemClockDidChange, object: nil)
                }
                release()
                sync.flushForTesting()
            }
            switch baseline {
            case .withdrawn:
                #expect(events.elements.isEmpty)
                #expect(publications.elements == [.rejected])
            case .noPriorPosition:
                #expect(events.elements == [receipt(nil, cutoff: nil)])
                #expect(publications.elements == [.accepted])
            case .sequencesOnly:
                #expect(events.elements == [receipt(9, cutoff: nil)])
                #expect(publications.elements == [.sequencesOnly])
            default:
                #expect(events.elements == [receipt(9, cutoff: initial)])
                #expect(publications.elements == [.accepted])
            }
            #expect(fetcher.logRequests.elements.isEmpty)

            send(.disconnected)
            clock.advance(by: 30)
            let firstUnreadAt = clock.now()
            // A lagging field must not mistake the already-published sequence for a new read.
            // A sequence-only publication still needs to recover its unapplied cutoff.
            let read: Int64 = baseline == .laggingReadSeq || baseline == .sequencesOnly ? 9 : 10
            fetcher.directory.value = [DoorayRoomSummary(
                channelId: "101", title: "Room", seq: read + 1, readSeq: read,
                unreadCount: 1, updatedAt: firstUnreadAt
            )]
            fetcher.pages.value["101"] = page(
                entry(read, room: "101", at: firstUnreadAt.addingTimeInterval(-5)),
                entry(read + 1, room: "101", at: firstUnreadAt)
            )
            events.removeAll()
            send(.connected)

            let shouldRecover = baseline == .omittedReadSeq || baseline == .sequencesOnly
            let cutoff = firstUnreadAt.addingTimeInterval(-1)
            let expectedLogs = shouldRecover ? ["101"] : []
            #expect(events.elements == [receipt(read, cutoff: nil)] +
                    (shouldRecover ? [receipt(read, cutoff: cutoff, directory: false)] : []))
            #expect(isRead(at: cutoff) == shouldRecover)
            #expect(!isRead(at: firstUnreadAt))
            #expect(fetcher.logRequests.elements == expectedLogs)

            send(.disconnected)
            send(.connected)
            scheduler.advance(by: 180, drain: sync.flushForTesting)
            #expect(fetcher.requests.elements == ["all", "all", "all"])
            #expect(fetcher.logRequests.elements == expectedLogs)
        }
    }

    enum InterruptedSocketRead: CaseIterable {
        case detail, log, publication, queued, omittedCursor, omittedRoom, profileSwitch, failedRecovery
        case omittedRoomProfileSwitch, omittedRoomFailedRecovery
    }

    @Test("Only fresh same-account evidence can finish a socket read interrupted by reconnect",
          arguments: InterruptedSocketRead.allCases)
    func reconnectRecoversInterruptedSocketRead(stage: InterruptedSocketRead) throws {
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let board = BoardEngine(
            clock: clock, calendar: SystemCalendar(),
            settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
            scheduler: scheduler
        )
        let fetcher = StubFetcher()
        let generation = LockedBox(UInt64(0))
        let holdPublication = LockedBox(stage == .publication)
        let heldPublication = LockedBox<(@Sendable () -> Void)?>(nil)
        let publishedReads = LockedArray<RoomReadReceipt>()
        let sync = RoomReadSynchronizer(
            fetcher: fetcher, clock: clock, scheduler: scheduler, callbackQueue: nil,
            accountGenerationProvider: { _ in generation.value }, readClockGeneration: { 0 }
        ) { rooms, update, host, owner, _, isCurrent, done in
            let receipts = rooms.map(\.receipt)
            let apply: @Sendable () -> Void = {
                guard isCurrent() else { done(.rejected); return }
                board.markRoomsRead(receipts, tenantHost: host, accountGeneration: owner,
                                    replacesDirectory: update != .read)
                if update == .read { publishedReads.append(contentsOf: receipts) }
                done(.accepted)
            }
            if update == .read, holdPublication.value {
                heldPublication.value = apply
            } else {
                apply()
            }
        }
        func send(_ signal: RoomSyncSignal) {
            sync.handle(signal, tenantHost: Self.host, connectedAccountGeneration: generation.value)
            sync.flushForTesting()
        }
        func room(_ id: String = "101", read: Int64?, latest: Int64 = 9) -> DoorayRoomSummary {
            DoorayRoomSummary(channelId: id, title: "Room \(id)", seq: latest,
                              readSeq: read, unreadCount: latest - (read ?? 4), updatedAt: clock.now())
        }
        func visible() -> [Int64] { board.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted() }

        fetcher.directory.value = [room(read: 4), room("102", read: 4)]
        send(.connected)
        let messages = (5...7).map { seq in
            var item = NotificationClassifier.makeNotification(
                recId: Int64(seq), title: "Room 101", subtitle: nil, body: "Message \(seq)",
                deliveredDate: clock.now(), isTest: false, rule: MentionRule()
            )
            item.tenantHost = Self.host
            item.roomReadAccountGeneration = 0
            item.channelId = "101"
            item.channelSeq = Int64(seq)
            return item
        }
        board.showBatch(messages, bypassFilter: true)
        try #require(visible() == [5, 6, 7])

        fetcher.details.value = ["101": room(read: 8), "102": room("102", read: 5)]
        fetcher.holdsDetails.value = stage != .log && stage != .publication
        if stage == .log { fetcher.heldLogRoom.value = "101" }
        let firstRoom = stage == .queued ? "102" : "101"
        send(.read(channelId: firstRoom, through: 5))
        let multipleHints = stage == .queued || stage == .omittedCursor
        if multipleHints {
            // A weaker hint must not overwrite the strongest one.
            send(.read(channelId: "101", through: 6))
            send(.read(channelId: "101", through: 5))
        }
        #expect(fetcher.requests.elements == ["all", firstRoom])
        #expect(visible() == [5, 6, 7])
        let stale: @Sendable () -> Void
        switch stage {
        case .log: stale = try #require(fetcher.heldLog.value)
        case .publication: stale = try #require(heldPublication.value)
        default: stale = try #require(fetcher.heldDetail.value)
        }

        send(.disconnected)
        let switchesAccount = stage == .profileSwitch || stage == .omittedRoomProfileSwitch
        let omitsRoom = stage == .omittedRoom || stage == .omittedRoomProfileSwitch || stage == .omittedRoomFailedRecovery
        let failsRecovery = stage == .failedRecovery || stage == .omittedRoomFailedRecovery
        if switchesAccount { generation.value = 1 }
        holdPublication.value = false
        fetcher.holdsDetails.value = false
        fetcher.heldLogRoom.value = nil
        let otherRoom = room("102", read: 5)
        fetcher.directory.value = omitsRoom ? [otherRoom] : [room(read: stage == .omittedCursor ? nil : 4), otherRoom]
        fetcher.details.value = failsRecovery ? [:] : ["101": room(read: 4)]
        let through: Int64 = multipleHints ? 6 : 5
        let unreadAt = clock.now().addingTimeInterval(30)
        fetcher.pages.value = [
            "101": page(entry(through, room: "101", at: clock.now()), entry(through + 1, room: "101", at: unreadAt)),
            "102": page(entry(5, room: "102", at: clock.now()), entry(6, room: "102", at: unreadAt)),
        ]
        send(.connected)

        let recovered = !switchesAccount && !failsRecovery
        let expectedRequests = ["all", firstRoom, "all"] + (switchesAccount ? [] : ["101"])
        let expectedReceipts = recovered ? [
            RoomReadReceipt(channelId: "101", through: through, unsequencedThrough: unreadAt.addingTimeInterval(-1)),
        ] : []
        let expectedVisible = recovered ? Array((through + 1)...7) : [5, 6, 7]
        #expect(fetcher.requests.elements == expectedRequests)
        #expect(publishedReads.elements.filter { $0.channelId == "101" } == expectedReceipts)
        #expect(visible() == expectedVisible)

        stale()
        sync.flushForTesting()
        scheduler.advance(by: 180, drain: sync.flushForTesting)
        #expect(fetcher.requests.elements == expectedRequests)
        #expect(publishedReads.elements.filter { $0.channelId == "101" } == expectedReceipts)
        #expect(visible() == expectedVisible)

        if stage == .omittedRoomFailedRecovery {
            fetcher.details.value = ["101": room(read: 4)]
            send(.connected)
            #expect(fetcher.requests.elements == expectedRequests + ["all", "101"])
            #expect(publishedReads.elements.filter { $0.channelId == "101" } == [
                RoomReadReceipt(channelId: "101", through: 5, unsequencedThrough: unreadAt.addingTimeInterval(-1)),
            ])
            #expect(visible() == [6, 7])
            send(.connected)
            #expect(fetcher.requests.elements == expectedRequests + ["all", "101", "all"])
        }
    }

    enum MissingDirectoryCursor: CaseIterable {
        case advanced, advancedAfterSequenceOnlyDetail, advancedWithIncompleteLog
        case unchanged, unchangedWithUnappliedCutoff, rejectedSequenceOnlyDetail, noDetail
    }

    @Test("Only published detail read sequences establish a missing list baseline for later cutoff recovery",
          arguments: MissingDirectoryCursor.allCases)
    func reconnectUsesPublishedDetailReadPosition(scenario: MissingDirectoryCursor) {
        let h = Harness(publish: { _, update, _, done in
            switch (update, scenario) {
            case (.read, .rejectedSequenceOnlyDetail): done(.rejected)
            case (.read, .unchangedWithUnappliedCutoff): done(.sequencesOnly)
            default: done(.accepted)
            }
        })
        let detailReadAt = h.clock.now()
        let firstUnreadAt = detailReadAt.addingTimeInterval(10)
        h.fetcher.directory.value = [DoorayRoomSummary(
            channelId: "101", isDirect: false, title: nil, opponentId: nil,
            seq: 6, readSeq: nil, unreadCount: 2, updatedAt: detailReadAt
        )]
        h.send(.connected)
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: nil, unsequencedThrough: nil),
        ])
        #expect(h.fetcher.logRequests.elements.isEmpty)

        if scenario != .noDetail {
            let hasDetailCutoff = scenario != .advancedAfterSequenceOnlyDetail && scenario != .rejectedSequenceOnlyDetail
            h.fetcher.details.value["101"] = h.room("101", seq: 6, read: 5)
            let unread = entry(6, room: "101", at: firstUnreadAt)
            h.fetcher.pages.value["101"] = hasDetailCutoff
                ? page(hasPrev: true, entry(5, room: "101", at: detailReadAt), unread)
                : page(hasPrev: true, unread)
            h.applied.removeAll()
            h.send(.read(channelId: "101", through: 5))
            #expect(h.applied.elements.map(\.receipt) == [
                RoomReadReceipt(channelId: "101", through: 5,
                                unsequencedThrough: hasDetailCutoff ? firstUnreadAt.addingTimeInterval(-1) : nil),
            ])
            #expect(h.fetcher.logRequests.elements == ["101"])
        }

        h.send(.disconnected)
        h.clock.advance(by: 30)
        let unchanged = scenario == .unchanged || scenario == .unchangedWithUnappliedCutoff
        let read: Int64 = unchanged ? 5 : 6
        let unreadAt = unchanged ? firstUnreadAt : h.clock.now()
        h.fetcher.directory.value = [h.room("101", seq: read + 1, read: read)]
        let unread = entry(read + 1, room: "101", at: unreadAt)
        h.fetcher.pages.value["101"] = scenario == .advancedWithIncompleteLog
            ? page(hasPrev: true, unread)
            : page(hasPrev: true, entry(read, room: "101", at: detailReadAt), unread)
        h.applied.removeAll()
        h.fetcher.logRequests.removeAll()
        h.send(.connected)

        let looksUpCutoff = scenario == .advanced || scenario == .advancedAfterSequenceOnlyDetail
            || scenario == .advancedWithIncompleteLog || scenario == .unchangedWithUnappliedCutoff
        let recoversCutoff = looksUpCutoff && scenario != .advancedWithIncompleteLog
        #expect(h.fetcher.logRequests.elements == (looksUpCutoff ? ["101"] : []))
        var receipts = [RoomReadReceipt(channelId: "101", through: read, unsequencedThrough: nil)]
        if recoversCutoff {
            receipts.append(RoomReadReceipt(channelId: "101", through: read,
                                            unsequencedThrough: unreadAt.addingTimeInterval(-1)))
        }
        #expect(h.applied.elements.map(\.receipt) == receipts)
    }

    enum FullReadDelivery: CaseIterable {
        case accepted, sequencesOnly, interrupted, interruptedWithIncompleteLog
    }

    @Test("Reconnect recovers an undelivered fully read detail cutoff only with complete evidence",
          arguments: FullReadDelivery.allCases)
    func reconnectRecoversUndeliveredFullReadDetail(delivery: FullReadDelivery) throws {
        let clock = FakeClock()
        let detailCutoff = clock.now()
        let acknowledge = LockedBox<(@Sendable (RoomReadPublication) -> Void)?>(nil)
        let h = Harness(clock: clock, publish: { rooms, update, _, done in
            guard update == .read, rooms.first?.receipt.unsequencedThrough == detailCutoff else {
                done(.accepted)
                return
            }
            switch delivery {
            case .accepted: done(.accepted)
            case .sequencesOnly: done(.sequencesOnly)
            case .interrupted, .interruptedWithIncompleteLog: acknowledge.withLock { $0 = done }
            }
        })
        h.fetcher.directory.withLock { $0 = [h.room("101", seq: 11, read: 10)] }
        h.send(.connected)
        h.fetcher.details.withLock { $0 = ["101": h.room("101", seq: 12, read: 11, unread: 0)] }
        h.applied.removeAll()
        h.send(.read(channelId: "101", through: 11))
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 12, unsequencedThrough: detailCutoff),
        ])
        #expect(h.fetcher.logRequests.elements.isEmpty)

        h.send(.disconnected)
        if delivery == .interrupted || delivery == .interruptedWithIncompleteLog {
            let staleAcknowledgement = try #require(acknowledge.value)
            staleAcknowledgement(.accepted)
        }

        clock.advance(by: 30)
        let unreadAt = clock.now()
        let listRead: Int64 = delivery == .sequencesOnly ? 11 : 12
        h.fetcher.directory.value = [h.room("101", seq: 13, read: listRead)]
        h.fetcher.details.value["101"] = h.room("101", seq: 13, read: listRead)
        h.fetcher.pages.withLock {
            let read = entry(12, room: "101", at: detailCutoff)
            let unread = entry(13, room: "101", at: unreadAt)
            $0 = ["101": delivery == .interruptedWithIncompleteLog
                ? page(hasPrev: true, unread) : page(hasPrev: true, read, unread)]
        }
        h.applied.removeAll()
        h.send(.connected)

        var recovered = [RoomReadReceipt(channelId: "101", through: listRead, unsequencedThrough: nil)]
        if delivery == .interrupted || delivery == .sequencesOnly {
            recovered.append(RoomReadReceipt(channelId: "101", through: 12, unsequencedThrough: unreadAt.addingTimeInterval(-1)))
        }
        #expect(h.applied.elements.map(\.receipt) == recovered)
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "101", "all"] + (delivery == .sequencesOnly ? ["101"] : []))
        #expect(h.fetcher.logRequests.elements == (delivery == .accepted ? [] : ["101"]))
    }

    @Test("Listed rooms keep unapplied cutoffs independently of the unlisted recovery budget")
    func listedReadRecoverySurvivesLargeDirectory() {
        let acceptCutoffs = LockedBox(false)
        let h = Harness(publish: { _, _, _, done in
            done(acceptCutoffs.value ? .accepted : .sequencesOnly)
        })
        let ids = (101...357).map(String.init)
        h.fetcher.directory.value = ids.map { h.room($0, seq: 5, read: 5) }
        h.send(.connected)
        h.send(.disconnected)

        acceptCutoffs.value = true
        let unread = h.clock.now().addingTimeInterval(10)
        h.fetcher.directory.withLock { $0?[0] = h.room("101", seq: 6, read: 5) }
        h.fetcher.pages.value["101"] = page(hasPrev: true,
            entry(5, room: "101", at: h.clock.now()), entry(6, room: "101", at: unread))
        h.applied.removeAll()
        h.send(.connected)
        #expect(h.fetcher.logRequests.elements == ["101"])
        #expect(h.applied.elements.filter { $0.receipt.channelId == "101" }.last?.receipt.unsequencedThrough
                == unread.addingTimeInterval(-1))
    }

    @Test("When rooms leave the directory only the newest 256 pending reads are retried")
    func omittedReadRecoveryStaysBounded() {
        let h = Harness(publish: { _, _, _, done in done(.sequencesOnly) })
        let ids = (101...357).map(String.init)
        h.fetcher.directory.value = ids.map { h.room($0, seq: 5, read: 5) }
        h.send(.connected)
        h.send(.disconnected)
        h.fetcher.directory.value = []
        h.send(.connected)
        for _ in 0..<17 { h.scheduler.advance(by: 1, drain: h.sync.flushForTesting) }
        #expect(h.fetcher.requests.elements == ["all", "all"] + ids.dropFirst())
    }

    @Test("Reconnection batches log requests without dropping rooms after the first batch", arguments: [false, true])
    func reconnectBoundsCutoffRequests(interruptBatch: Bool) {
        let h = Harness()
        let ids = (101...135).map(String.init)
        h.fetcher.directory.withLock { $0 = ids.map { h.room($0, seq: 5, read: 4) } }
        h.send(.connected)
        h.send(.disconnected)
        h.fetcher.directory.withLock { $0 = ids.map { h.room($0, seq: 6, read: 5) } }
        let unreadAt = h.clock.now()
        h.fetcher.pages.withLock {
            $0 = Dictionary(uniqueKeysWithValues: ids.map { id in
                (id, page(hasPrev: true, entry(5, room: id, at: unreadAt.addingTimeInterval(-20)), entry(6, room: id, at: unreadAt)))
            })
        }
        h.applied.removeAll()
        h.send(.connected)
        h.sync.flushForTesting()

        #expect(h.fetcher.logRequests.elements.count == 16)
        #expect(h.applied.elements.filter { $0.receipt.unsequencedThrough != nil }.count == 16)
        #expect(Set(h.applied.elements.filter { $0.receipt.through == 5 }.map(\.receipt.channelId)) == Set(ids))

        if interruptBatch {
            h.send(.disconnected)
            h.scheduler.advance(by: 1) { h.sync.flushForTesting() }
            #expect(h.fetcher.logRequests.elements.count == 16)
            h.send(.connected)
            h.sync.flushForTesting()
        } else {
            h.scheduler.advance(by: 1) {
                h.sync.flushForTesting()
                h.sync.flushForTesting()
            }
        }
        #expect(h.fetcher.logRequests.elements.count == 32)
        h.scheduler.advance(by: 1) { h.sync.flushForTesting() }
        let finished = h.applied.elements.filter { $0.receipt.unsequencedThrough != nil }
        #expect(h.fetcher.logRequests.elements.count == ids.count)
        #expect(finished.count == ids.count)
        #expect(Set(finished.map(\.receipt.channelId)) == Set(ids))
        #expect(h.fetcher.requests.elements == Array(repeating: "all", count: interruptBatch ? 3 : 2))
    }

    @Test("A failed live detail or log lookup recovers a partial cutoff after 60 elapsed seconds",
          arguments: [false, true], [-3_600.0, 0, 3_600.0])
    func failedPartialReadLookupRecovers(failLog: Bool, wallCorrection: TimeInterval) {
        let clock = FakeClock()
        let timerClock = RoomReadSynchronizer.directoryRetryUsesWallClock ? clock : FakeClock()
        let h = Harness(clock: clock, scheduler: FakeScheduler(clock: timerClock))
        func advance(by seconds: TimeInterval) {
            if timerClock !== clock { clock.advance(by: seconds) }
            h.scheduler.advance(by: seconds, drain: h.sync.flushForTesting)
        }
        let room = h.room("101", seq: 6, read: 5)
        h.fetcher.directory.withLock { $0 = [room] }
        h.send(.connected)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        #expect(h.applied.elements.last?.receipt.unsequencedThrough == nil)
        if failLog {
            h.fetcher.details.withLock { $0 = ["101": room] }
        }
        h.send(.read(channelId: "101", through: 5))
        #expect(h.applied.elements.last?.receipt.unsequencedThrough == nil)

        let unreadAt = h.clock.now()
        h.fetcher.pages.withLock {
            $0 = ["101": page(hasPrev: true, entry(5, room: "101", at: unreadAt.addingTimeInterval(-20)), entry(6, room: "101", at: unreadAt))]
        }
        clock.set(clock.now().addingTimeInterval(wallCorrection))
        advance(by: 59)
        #expect(h.fetcher.requests.elements == ["all", "101"])
        advance(by: 1)
        #expect(h.fetcher.requests.elements == ["all", "101", "all"])
        #expect(h.fetcher.logRequests.elements == (failLog ? ["101", "101"] : ["101"]))
        #expect(h.applied.elements.last?.receipt ==
            RoomReadReceipt(channelId: "101", through: 5, unsequencedThrough: unreadAt.addingTimeInterval(-1)))
    }

    enum DetailRetry: CaseIterable {
        case recovered, persistentFailure, wrongRoom, accountChanged, behindHint
    }

    @Test("A failed socket read recovers only with verified room evidence",
          arguments: DetailRetry.allCases)
    func failedSocketReadWithMissingDirectoryCursor(recovery: DetailRetry) throws {
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let board = BoardEngine(
            clock: clock, calendar: SystemCalendar(),
            settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
            scheduler: scheduler
        )
        let generation = LockedBox(UInt64(0))
        let h = Harness(clock: clock, scheduler: scheduler, publish: { rooms, update, _, done in
            board.markRoomsRead(rooms.map(\.receipt), tenantHost: Self.host,
                                accountGeneration: generation.value, replacesDirectory: update != .read)
            done(.accepted)
        })
        let roomId = "101"
        let previous = h.room(roomId, title: "Room", seq: 6, read: 4)
        let partial = DoorayRoomSummary(channelId: roomId, title: "Room", seq: 6,
                                         readSeq: recovery == .behindHint ? 4 : nil, unreadCount: 1, updatedAt: clock.now())
        h.fetcher.directory.value = [previous]
        h.send(.connected)

        let messages = [Int64(5), 6].map { seq in
            var item = h.delivery(seq, "Room", "Message \(seq)", at: clock.now())
            item.channelId = roomId
            item.channelSeq = seq
            return item
        }
        func visible() -> [Int64] { board.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted() }
        board.showBatch(messages, bypassFilter: true)
        try #require(visible() == [5, 6])

        if recovery == .wrongRoom {
            // A nonempty detail response for another room is a failure, not a thread.
            h.fetcher.details.value[roomId] = h.room("102", seq: 3, read: 3)
        }
        h.send(.read(channelId: roomId, through: 5))
        #expect(visible() == [5, 6])
        #expect(h.fetcher.requests.elements == ["all", "101"])

        h.fetcher.directory.value = [partial]
        if recovery != .persistentFailure {
            h.fetcher.details.value[roomId] = partial
            h.fetcher.pages.value[roomId] = page(entry(5, room: roomId, at: clock.now()),
                                                 entry(6, room: roomId, at: clock.now().addingTimeInterval(10)))
        }
        if recovery == .accountChanged {
            h.send(.disconnected)
            generation.value = 1
            h.accountGeneration.value = 1
            h.send(.connected)
        }
        scheduler.advance(by: 59, drain: h.sync.flushForTesting)
        #expect(visible() == [5, 6])
        scheduler.advance(by: 1, drain: h.sync.flushForTesting)
        let success = recovery != .persistentFailure && recovery != .accountChanged
        #expect(visible() == (success ? [6] : [5, 6]))
        let requests = recovery == .accountChanged ? ["all", "101", "all"] : ["all", "101", "all", "101"]
        #expect(h.fetcher.requests.elements == requests)
        #expect(h.fetcher.logLimits.elements == (success ? [11] : []))
        scheduler.advance(by: 180, drain: h.sync.flushForTesting)
        #expect(h.fetcher.requests.elements == requests)
        if recovery == .persistentFailure {
            h.fetcher.details.value[roomId] = partial
            h.send(.connected)
            #expect(h.fetcher.requests.elements == requests + ["all", "101"])
            #expect(visible() == [6])
        }
    }

    @Test("An omitted room keeps only pending progress and its recovery cannot establish title membership")
    func omittedRoomRecoveryKeepsProgressWithoutRestoringMembership() throws {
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
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.onEvent = { [weak board] event in
                if case .roomsRead(let receipts, let host, let account, let replacesDirectory) = event {
                    board?.markRoomsRead(receipts, tenantHost: host, accountGeneration: account, replacesDirectory: replacesDirectory)
                }
            }
            let h = Harness(clock: clock, scheduler: scheduler, directoryWatcher: watcher, publish: { rooms, update, generation, done in
                watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: update,
                                          originatingClockGeneration: generation, published: done)
                watcher.syncForTesting()
            })
            h.fetcher.directory.value = [h.room("101", title: "Room", seq: 9, read: 4)]
            h.send(.connected)

            // Accept sequence 7 without a cutoff. Both the list and the eventual detail omit this progress.
            h.fetcher.details.value["101"] = h.room("101", title: "Room", seq: 9, read: 7)
            h.send(.read(channelId: "101", through: 5))
            #expect(h.applied.elements.last?.receipt ==
                RoomReadReceipt(channelId: "101", through: 7, unsequencedThrough: nil))
            var verified = h.delivery(1, "Room", "Verified", at: clock.now())
            verified.channelId = "101"
            let titleOnly = h.delivery(2, "Room", "Unidentified", at: clock.now())
            board.showBatch([verified, titleOnly], bypassFilter: true)
            try #require(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) == [verified.id, titleOnly.id])
            let other = h.room("102", title: "Other", seq: 9, read: 4)
            h.fetcher.directory.value = [other]
            h.fetcher.details.value["101"] = h.room("101", title: "Room", seq: 9, read: 5)
            let unreadAt = clock.now().addingTimeInterval(10)
            h.fetcher.pages.value["101"] = page(entry(7, room: "101", at: clock.now()),
                                               entry(8, room: "101", at: unreadAt))
            h.applied.removeAll()
            scheduler.advance(by: 60, drain: h.sync.flushForTesting)

            #expect(h.fetcher.requests.elements == ["all", "101", "all", "101"])
            #expect(h.applied.elements.map(\.receipt) == [
                RoomReadReceipt(channelId: "102", through: 4, unsequencedThrough: nil),
                RoomReadReceipt(channelId: "101", through: 7, unsequencedThrough: unreadAt.addingTimeInterval(-1)),
            ])
            #expect(watcher.lookupChannelId(forTitle: "Room") == nil)
            #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [titleOnly.id])

            // With its pending lookup resolved, a normal complete absence retires the accepted evidence.
            h.send(.connected)
            #expect(!watcher.isAlreadyRead(channelId: "101", title: "Room", deliveredDate: clock.now(),
                                           tenantHost: Self.host, accountGeneration: 0))
            h.fetcher.directory.value = [other, h.room("101", title: "Room", seq: 9, read: 8)]
            h.send(.connected)
            #expect(h.fetcher.requests.elements == ["all", "101", "all", "101", "all", "all"])
            #expect(h.fetcher.logRequests.elements == ["101", "101"])
        }
    }

    @Test("An omitted-room read backlog keeps recent hints and shares the directory lookup limit")
    func omittedRoomRecoveryIsBounded() {
        let h = Harness()
        let ids = (1000..<1258).map(String.init)
        h.fetcher.holdsDirectory.value = true
        h.send(.connected)
        for id in ids {
            h.sync.handle(.read(channelId: id, through: 5), tenantHost: Self.host, connectedAccountGeneration: 0)
        }
        h.sync.flushForTesting()
        h.fetcher.holdsDirectory.value = false
        h.send(.connected)
        let retained = Array(ids.dropFirst(2))
        #expect(h.fetcher.requests.elements == ["all", "all"] + Array(retained.prefix(16)))
        for _ in 1..<16 { h.scheduler.advance(by: 1, drain: h.sync.flushForTesting) }
        #expect(h.fetcher.requests.elements == ["all", "all"] + retained)
        h.scheduler.advance(by: 180, drain: h.sync.flushForTesting)
        #expect(h.fetcher.requests.elements == ["all", "all"] + retained)
        #expect(h.applied.elements.isEmpty)
    }

    @Test("A persistently failing cutoff lookup does not keep reloading the room directory")
    func cutoffRecoveryDoesNotPoll() {
        let h = Harness()
        let room = h.room("101", seq: 6, read: 5)
        h.fetcher.directory.withLock { $0 = [room] }
        h.fetcher.details.withLock { $0 = ["101": room] }
        h.send(.connected)
        h.send(.read(channelId: "101", through: 5))
        for _ in 0..<3 {
            h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        }
        #expect(h.fetcher.requests.elements == ["all", "101", "all"])
        #expect(h.fetcher.logRequests.elements == ["101", "101"])
        #expect(h.applied.elements.allSatisfy { $0.receipt.unsequencedThrough == nil })

        // A directory reload for a different room must not reset the exhausted retry.
        h.send(.read(channelId: "102", through: 5))
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "101", "all", "102", "all", "102"])
        #expect(h.fetcher.logRequests.elements == ["101", "101"])

        h.send(.disconnected)
        let unreadAt = h.clock.now()
        h.fetcher.pages.withLock {
            $0 = ["101": page(hasPrev: true, entry(5, room: "101", at: unreadAt.addingTimeInterval(-20)), entry(6, room: "101", at: unreadAt))]
        }
        h.send(.connected)
        #expect(h.fetcher.requests.elements == ["all", "101", "all", "102", "all", "102", "all", "102"])
        #expect(h.fetcher.logRequests.elements == ["101", "101", "101"])
        #expect(h.applied.elements.last?.receipt ==
            RoomReadReceipt(channelId: "101", through: 5, unsequencedThrough: unreadAt.addingTimeInterval(-1)))

        h.send(.connected)
        #expect(h.fetcher.logRequests.elements == ["101", "101", "101"])
    }

    enum RecoveryListPosition: CaseIterable {
        case missing, behind, equal, advanced

        var readSeq: Int64? {
            switch self {
            case .missing: nil
            case .behind: 4
            case .equal: 5
            case .advanced: 6
            }
        }
    }

    enum RecoveryLogResult: CaseIterable {
        case valid, failed, incomplete, sequencesOnly
    }

    @Test("Accepted detail progress scopes a single cutoff retry and survives only same-account reconnects",
          arguments: RecoveryListPosition.allCases.flatMap { position in RecoveryLogResult.allCases.map { (position, $0) } },
          [false, true].flatMap { incomplete in [false, true].map { (incomplete, $0) } })
    func acceptedDetailCutoffRecovery(
        scenario: (RecoveryListPosition, RecoveryLogResult), control: (initialIncomplete: Bool, accountSwap: Bool)
    ) {
        let (position, result) = scenario
        let applied = LockedArray<RoomReadReceipt>()
        let acceptCutoffs = LockedBox(true)
        let h = Harness(publish: { rooms, _, _, done in
            let acceptsCutoffs = acceptCutoffs.value
            applied.append(contentsOf: rooms.map { room in
                RoomReadReceipt(channelId: room.receipt.channelId, through: room.receipt.through,
                                unsequencedThrough: acceptsCutoffs ? room.receipt.unsequencedThrough : nil)
            })
            done(acceptsCutoffs ? .accepted : .sequencesOnly)
        })
        let id = "101"
        let at = h.clock.now()
        let read = entry(5, room: id, at: at)
        let next = entry(6, room: id, at: at.addingTimeInterval(10))
        let newest = entry(7, room: id, at: at.addingTimeInterval(20))
        let complete = page(hasPrev: true, read, next, newest)
        func list(_ through: Int64?) -> DoorayRoomSummary {
            DoorayRoomSummary(channelId: id, title: "Room", seq: 7, readSeq: through,
                              unreadCount: 1, updatedAt: at)
        }
        func cutoff(_ through: Int64) -> RoomReadReceipt {
            RoomReadReceipt(channelId: id, through: through,
                            unsequencedThrough: (through == 5 ? next : newest).sentAt.addingTimeInterval(-1))
        }

        h.fetcher.directory.value = [list(nil)]
        h.fetcher.details.value[id] = list(5)
        h.send(.connected)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        if control.initialIncomplete { h.fetcher.pages.value[id] = page(hasPrev: true, newest) }
        h.send(.read(channelId: id, through: 5))
        #expect(applied.elements.last == RoomReadReceipt(channelId: id, through: 5, unsequencedThrough: nil))
        #expect(h.fetcher.requests.elements == ["all", id])
        #expect(h.fetcher.logRequests.elements == [id])

        let through = max(5, position.readSeq ?? 5)
        let needsDetail = position.readSeq.map { $0 < 5 } ?? true
        h.fetcher.directory.value = [list(position.readSeq)]
        acceptCutoffs.value = result != .sequencesOnly
        switch result {
        case .valid, .sequencesOnly: h.fetcher.pages.value[id] = complete
        case .failed: h.fetcher.pages.value[id] = nil
        case .incomplete: h.fetcher.pages.value[id] = page(hasPrev: true, newest)
        }
        h.scheduler.advance(by: 59, drain: h.sync.flushForTesting)
        #expect(h.fetcher.logRequests.elements == [id])
        h.scheduler.advance(by: 1, drain: h.sync.flushForTesting)
        let retryRequests = ["all", id, "all"] + (needsDetail ? [id] : [])
        #expect(h.fetcher.requests.elements == retryRequests)
        #expect(h.fetcher.logRequests.elements == [id, id])
        let accepted = result == .valid
        #expect(applied.elements.filter { $0.unsequencedThrough != nil } == (accepted ? [cutoff(through)] : []))

        h.scheduler.advance(by: 180, drain: h.sync.flushForTesting)
        #expect(h.fetcher.requests.elements == retryRequests)
        if !accepted { h.fetcher.directory.value = [list(6)] }
        h.send(.read(channelId: "102", through: 1))
        h.scheduler.advance(by: 60, drain: h.sync.flushForTesting)
        let unrelatedRequests = retryRequests + ["102", "all", "102"]
        #expect(h.fetcher.requests.elements == unrelatedRequests)
        #expect(h.fetcher.logRequests.elements == [id, id])

        h.send(.disconnected)
        if control.accountSwap { h.accountGeneration.value += 1 }
        acceptCutoffs.value = true
        let shouldRecover = !accepted && !control.accountSwap
        // Neither this list nor the lagging detail contains the newer published cursor.
        h.fetcher.details.value[id] = list(5)
        h.fetcher.directory.value = [list(nil)]
        h.fetcher.pages.value[id] = complete
        applied.removeAll()
        h.send(.connected)
        let otherRecovery = control.accountSwap ? [] : ["102"]
        let reconnectRequests = unrelatedRequests + ["all"] + (shouldRecover ? [id] : []) + otherRecovery
        #expect(h.fetcher.requests.elements == reconnectRequests)
        #expect(h.fetcher.logRequests.elements == (shouldRecover ? [id, id, id] : [id, id]))
        #expect(applied.elements.filter { $0.unsequencedThrough != nil } == (shouldRecover ? [cutoff(6)] : []))

        h.send(.connected)
        #expect(h.fetcher.requests.elements == reconnectRequests + ["all"] + otherRecovery)
        #expect(h.fetcher.logRequests.elements == (shouldRecover ? [id, id, id] : [id, id]))
    }

    enum ReadClockChange: CaseIterable {
        case unchanged, sampledRollback, elapsedRollback, clockChangeEvent
    }

    @Test("A held room read keeps only sequence evidence across a clock rollback",
          arguments: ReadClockChange.allCases, [false, true])
    func heldRoomDetailAcrossClockRollback(change: ReadClockChange, fullRead: Bool) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let notifications = NotificationCenter()
            let readClock = ReadClock(clock: clock, notificationCenter: notifications, elapsed: clock.elapsed)
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, readClock: readClock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }
            )
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            let events = LockedArray<ReadSyncEvent>()
            watcher.onEvent = { [weak board] event in
                events.append(event)
                if case .roomsRead(let receipts, let host, let account, let replacesDirectory) = event {
                    board?.markRoomsRead(receipts, tenantHost: host, accountGeneration: account,
                                         replacesDirectory: replacesDirectory)
                }
            }
            watcher.seedForTesting()
            let h = Harness(clock: clock, readClockGeneration: { watcher.captureReadClockGeneration() }, publish: { rooms, update, generation, done in
                watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                          update: update, originatingClockGeneration: generation, published: done)
                watcher.syncForTesting()
            })
            h.fetcher.directory.value = [h.room("101", title: "Room", seq: 12, read: 7)]
            h.send(.connected)
            events.removeAll()

            let requestedAt = clock.now()
            let firstUnread = requestedAt.addingTimeInterval(240)
            h.fetcher.details.value = ["101": h.room("101", title: "Room", seq: 12, read: 8, unread: fullRead ? 0 : 4)]
            if !fullRead {
                h.fetcher.pages.value["101"] = page(hasPrev: true, entry(8, room: "101", at: requestedAt),
                                                  entry(9, room: "101", at: firstUnread))
            }
            h.fetcher.holdsDetails.value = true
            h.send(.read(channelId: "101", through: 8))
            let release = try #require(h.fetcher.heldDetail.withLock { held in defer { held = nil }; return held })
            switch change {
            case .unchanged: break
            case .sampledRollback: clock.advance(by: -3_600)
            case .elapsedRollback:
                clock.advance(by: 300)
                clock.set(requestedAt.addingTimeInterval(fullRead ? 0 : 60))
            case .clockChangeEvent:
                // Neither a lower date nor a change in sampled wall/elapsed offset is visible.
                if !fullRead { clock.advance(by: 60) }
                notifications.post(name: .NSSystemClockDidChange, object: nil)
            }
            let fresh = clock.now()
            #expect(!watcher.isAlreadyRead(channelId: "101", title: "Room", deliveredDate: fresh,
                                           tenantHost: Self.host, accountGeneration: 0))
            var os = h.delivery(1, "Room", "Fresh unread", at: fresh)
            os.channelId = "101"
            var verified = h.delivery(2, "Room", "Known read", at: fresh)
            verified.channelId = "101"
            verified.channelSeq = 8
            board.showBatch([os, verified], bypassFilter: true)
            try #require(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) == [os.id, verified.id])

            release()
            h.sync.flushForTesting()
            let cutoff = fullRead ? requestedAt : firstUnread.addingTimeInterval(-1)
            #expect(events.elements == [.roomsRead(
                [RoomReadReceipt(channelId: "101", through: fullRead ? 12 : 8,
                                 unsequencedThrough: change == .unchanged ? cutoff : nil)],
                tenantHost: Self.host, accountGeneration: 0
            )])
            #expect(watcher.isAlreadyRead(channelId: "101", title: "Room", deliveredDate: fresh,
                                          tenantHost: Self.host, accountGeneration: 0) == (change == .unchanged))
            #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == (change == .unchanged ? [] : [os.id]))
            #expect(h.fetcher.logRequests.elements == (fullRead ? [] : ["101"]))

            guard !fullRead else { return }
            let recoveredCutoff = fresh.addingTimeInterval(29)
            var newer = h.delivery(3, "Room", "Still unread", at: recoveredCutoff.addingTimeInterval(2))
            newer.channelId = "101"
            board.showBatch([newer], bypassFilter: true)
            h.fetcher.directory.value = [h.room("101", title: "Room", seq: 12, read: 8)]
            h.fetcher.pages.value["101"] = page(entry(9, room: "101", at: recoveredCutoff.addingTimeInterval(1)))
            events.removeAll()
            h.send(.disconnected)
            h.send(.connected)

            #expect(h.fetcher.logRequests.elements == (change == .unchanged ? ["101"] : ["101", "101"]))
            if change != .unchanged {
                #expect(events.elements.last == .roomsRead(
                    [RoomReadReceipt(channelId: "101", through: 8, unsequencedThrough: recoveredCutoff)],
                    tenantHost: Self.host, accountGeneration: 0
                ))
                #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [newer.id])
                #expect(watcher.isAlreadyRead(channelId: "101", title: "Room", deliveredDate: fresh,
                                              tenantHost: Self.host, accountGeneration: 0))
                #expect(!watcher.isAlreadyRead(channelId: "101", title: "Room", deliveredDate: newer.deliveredDate,
                                               tenantHost: Self.host, accountGeneration: 0))
            }
        }
    }

    enum RoomDetailReadEvidence: CaseIterable {
        case omittedCount, omittedCountWithUnreadLog, explicitZero, receiptReachesLatest
    }

    @Test("Only verified server evidence establishes a fully read room",
          arguments: RoomDetailReadEvidence.allCases)
    func roomDetailUnreadCountEvidence(evidence: RoomDetailReadEvidence) throws {
        let h = Harness()
        h.send(.connected)
        let unreadField = evidence == .explicitZero ? #","unreadCount":0"# : ""
        let detail = Data(#"{"result":{"content":{"channelId":"101","type":"private","seq":12,"readSeq":8\#(unreadField)}}}"#.utf8)
        let room = try #require(DoorayRoomSummary.decode(detail)?.first)
        h.fetcher.details.value = ["101": room]

        let now = h.clock.now()
        let firstUnread = now.addingTimeInterval(-20)
        let fullyRead = evidence == .explicitZero || evidence == .receiptReachesLatest
        h.fetcher.pages.value["101"] = evidence == .omittedCountWithUnreadLog
            ? page(hasPrev: true, entry(8, room: "101", at: firstUnread.addingTimeInterval(-10)),
                   entry(9, room: "101", at: firstUnread), entry(12, room: "101", at: now))
            : page(hasPrev: true, entry(12, room: "101", at: now))
        h.send(.read(channelId: "101", through: evidence == .receiptReachesLatest ? 12 : 8))

        let cutoff = fullyRead ? now : evidence == .omittedCountWithUnreadLog ? firstUnread.addingTimeInterval(-1) : nil
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: fullyRead ? 12 : 8, unsequencedThrough: cutoff),
        ])
        #expect(h.fetcher.logRequests.elements == (fullyRead ? [] : ["101"]))
    }

    @Test("Ordinary room reads distinguish absent evidence and follow the current directory")
    func directoryReadPositionsReachLateRoomCorrelation() throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0, session: .confirmed(1)) }
            )
            watcher.seedForTesting()
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(),
                settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
                scheduler: scheduler, readSyncWatcher: watcher
            )
            watcher.onEvent = { [weak board] event in
                if case .roomsRead(let receipts, let host, let account, let replacesDirectory) = event {
                    board?.markRoomsRead(receipts, tenantHost: host, accountGeneration: account,
                                         replacesDirectory: replacesDirectory)
                }
            }
            let h = Harness(clock: clock, scheduler: scheduler, readClockGeneration: watcher.captureReadClockGeneration,
                            publish: { rooms, update, generation, published in
                watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                          update: update, originatingClockGeneration: generation, published: published)
                watcher.syncForTesting()
            })

            func room(_ id: String, through: Int64?, unread: Int64 = 2) -> DoorayRoomSummary {
                DoorayRoomSummary(channelId: id, title: "Room \(id)", seq: 5, readSeq: through,
                                  unreadCount: unread, updatedAt: clock.now())
            }
            func connect(_ rooms: [DoorayRoomSummary]) {
                h.send(.disconnected)
                h.fetcher.directory.value = rooms
                h.send(.connected)
            }
            var recId: Int64 = 0
            func check(_ id: String, seq: Int64, visible: Bool) throws {
                recId += 1
                let delivered = h.delivery(recId, "Room \(id)", "Message \(recId)", at: clock.now())
                func containsDelivery() -> Bool {
                    board.snapshot.cards.contains { $0.messages.contains { $0.id == delivered.id } }
                }
                board.showBatch([delivered], bypassFilter: true)
                try #require(containsDelivery())
                var identified = h.delivery(0, delivered.title, delivered.body, at: delivered.deliveredDate)
                identified.channelId = id
                identified.channelSeq = seq
                _ = board.correlateReply(identified, with: delivered.id)
                #expect(containsDelivery() == visible, "room \(id), sequence \(seq)")
            }

            connect([room("101", through: nil), room("102", through: 0), room("103", through: 3)])
            for id in ["101", "102", "103"] {
                try #require(watcher.recordSimulatedRead(channelId: id) != nil)
            }
            try check("101", seq: 1, visible: false) // No server evidence: use the same-account local read.
            try check("102", seq: 1, visible: true) // An explicit zero outweighs the local time.
            try check("103", seq: 3, visible: false)
            connect([room("102", through: nil), room("103", through: nil)])
            try check("102", seq: 1, visible: true)
            try check("103", seq: 4, visible: true)
            try check("103", seq: 3, visible: false)

            var departed = "103"
            for start in [1000, 1500, 2000] {
                let ids = (start..<(start + 300)).map(String.init)
                connect(ids.map { room($0, through: 3) })
                let active = try #require(ids.first)
                try check(active, seq: 3, visible: false) // A full directory must not be truncated to a cache size.
                try check(departed, seq: 3, visible: departed != "103") // The local read still applies to room 103.
                departed = active
            }
            connect([room("1000", through: nil)])
            try check("1000", seq: 3, visible: true) // Re-entry without a cursor does not resurrect an old one.
            h.fetcher.details.value["901"] = room("901", through: 5, unread: 0)
            h.send(.read(channelId: "901", through: 5))
            try check("901", seq: 5, visible: false) // A live lookup still proves the read before correlation.
            #expect(watcher.isAlreadyRead(channelId: "901", title: "Room 901", deliveredDate: clock.now(),
                                          tenantHost: Self.host, accountGeneration: 0))
            connect([])
            #expect(!watcher.isAlreadyRead(channelId: "901", title: "Room 901", deliveredDate: clock.now(),
                                           tenantHost: Self.host, accountGeneration: 0))
            try check("901", seq: 5, visible: true)
        }
    }

    enum RoomSequenceFields: CaseIterable {
        case missingLatest, missingLatestWithUnreadLog, zeroUnreadWithoutLatest, zeroLatest, missingRead, bothMissing
        case negativeLatest, negativeRead
    }

    @Test("Missing or negative room sequences are not zero in directory or detail reads",
          arguments: RoomSequenceFields.allCases, [false, true])
    func roomReadSequenceEvidence(fields: RoomSequenceFields, directory: Bool) throws {
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let board = BoardEngine(
            clock: clock, calendar: SystemCalendar(),
            settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
            scheduler: scheduler
        )
        let h = Harness(clock: clock, scheduler: scheduler, publish: { rooms, _, _, done in
            board.markRoomsRead(rooms.map(\.receipt), tenantHost: Self.host, accountGeneration: 0)
            done(.accepted)
        })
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
        let now = h.clock.now()
        let firstUnread = now.addingTimeInterval(-20)
        var message = h.delivery(1, "Room", "Unsequenced message", at: firstUnread.addingTimeInterval(-5))
        message.channelId = "101"
        board.showBatch([message], bypassFilter: true)
        try #require(!board.snapshot.cards.isEmpty)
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
        if fields == .missingLatestWithUnreadLog {
            h.fetcher.pages.value["101"] = page(hasPrev: true,
                entry(8, room: "101", at: firstUnread.addingTimeInterval(-10)), entry(9, room: "101", at: firstUnread))
        } else {
            // A truncated page with no read entry cannot establish a cutoff.
            h.fetcher.pages.value["101"] = page(hasPrev: true, entry(12, room: "101", at: now))
        }

        h.send(.connected)
        if !directory {
            h.send(.read(channelId: "101", through: read == 8 ? 8 : 0))
        }

        // A zero socket cursor is evidence in a detail lookup; a missing directory cursor is not.
        let full = fields == .zeroUnreadWithoutLatest || fields == .zeroLatest
            || ((fields == .missingRead || fields == .negativeRead) && !directory)
        let validRead = fields == .negativeRead ? nil : read
        let cutoff = full ? now : fields == .missingLatestWithUnreadLog && !directory ? firstUnread.addingTimeInterval(-1) : nil
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: directory ? validRead : validRead ?? 0, unsequencedThrough: cutoff),
        ])
        #expect(h.fetcher.logRequests.elements == (directory || full ? [] : ["101"]))
        #expect(board.snapshot.cards.isEmpty == (cutoff != nil))
    }

    @Test("A missing read position does not erase the directory's last observed prefix")
    func reconnectPreservesKnownPositionThroughIncompleteDirectory() throws {
        let h = Harness()
        func connect(_ fields: String) throws {
            let payload = #"{"result":{"contents":[{"channelId":"101","type":"private","unreadCount":1\#(fields)}]}}"#
            let rooms = try #require(DoorayRoomSummary.decode(Data(payload.utf8)))
            h.fetcher.directory.value = rooms
            h.send(.connected)
        }
        try connect(#","seq":9,"readSeq":8"#)
        h.send(.disconnected)
        try connect(#","seq":10"#)
        h.send(.disconnected)
        try connect(#","seq":10,"readSeq":8"#)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        h.send(.disconnected)

        let firstUnread = h.clock.now().addingTimeInterval(-10)
        h.fetcher.pages.value["101"] = page(hasPrev: true,
            entry(9, room: "101", at: firstUnread.addingTimeInterval(-10)), entry(10, room: "101", at: firstUnread))
        h.applied.removeAll()
        try connect(#","readSeq":9"#)

        #expect(h.fetcher.logRequests.elements == ["101"])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 9, unsequencedThrough: nil),
            RoomReadReceipt(channelId: "101", through: 9, unsequencedThrough: firstUnread.addingTimeInterval(-1)),
        ])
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

        h.send(.read(channelId: "101", through: 6)) // The list is behind this read and detail is unavailable.
        h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all", "all", "101", "all", "101"])

        h.fetcher.directory.withLock { $0 = nil }
        h.send(.connected)
        h.send(.disconnected)
        h.scheduler.advance(by: 600) { h.sync.flushForTesting() }
        #expect(h.fetcher.requests.elements == ["all", "all", "all", "101", "all", "101", "all"])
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
            watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0)
            watcher.syncForTesting()

            #expect(watcher.lookupChannelId(forTitle: "배포 알림") == "101")
            #expect(many.allSatisfy { watcher.lookupChannelId(forTitle: $0.title ?? "") == $0.receipt.channelId })
            #expect(watcher.isTitleMappingAmbiguous("홍길동"))
            #expect(watcher.candidateChannelIds(forTitle: "홍길동", tenantHost: Self.host) == ["201", "202"])
            #expect(watcher.candidateChannelIds(forTitle: "배포 알림", tenantHost: Self.host) == ["101"])
            #expect(watcher.candidateChannelIds(forTitle: "홍길동", tenantHost: "other.invalid").isEmpty)
            // A third room joins a title that is already shared.
            watcher.recordServerRooms([room("203", "홍길동")], tenantHost: Self.host, accountGeneration: 0)
            watcher.syncForTesting()
            #expect(watcher.candidateChannelIds(forTitle: "홍길동", tenantHost: Self.host) == ["201", "202", "203"])
            // Only a complete list shows that a room is gone. A room that was left must stop being a candidate,
            // or its unreadable log would keep every delivery under the title unidentified.
            watcher.recordServerRooms([room("201", "홍길동")], tenantHost: Self.host, accountGeneration: 0)
            watcher.syncForTesting()
            #expect(watcher.candidateChannelIds(forTitle: "홍길동", tenantHost: Self.host) == ["201", "202", "203"])
            watcher.recordServerRooms(
                many + [room("101", "배포 알림"), room("201", "홍길동"), room("203", "홍길동")],
                tenantHost: Self.host, accountGeneration: 0, update: .complete
            )
            watcher.syncForTesting()
            #expect(watcher.candidateChannelIds(forTitle: "홍길동", tenantHost: Self.host) == ["201", "203"])
            #expect(watcher.isTitleMappingAmbiguous("홍길동"))
            #expect(events.elements.first == .roomsRead(rooms.map(\.receipt), tenantHost: Self.host, accountGeneration: 0))
            func isRead(_ offset: TimeInterval, channelId: String? = "101", accountGeneration: UInt64? = 0) -> Bool {
                watcher.isAlreadyRead(channelId: channelId, title: "배포 알림",
                                      deliveredDate: readAt.addingTimeInterval(offset), tenantHost: Self.host,
                                      accountGeneration: accountGeneration)
            }
            #expect(isRead(0))
            // The title names one listed room, so that room's cutoff applies before the room is identified.
            #expect(isRead(0, channelId: nil))
            #expect(!isRead(0.1, channelId: nil))
            #expect(!isRead(0.1))
            #expect(!isRead(0, accountGeneration: nil))

            watcher.recordServerRooms([room("999", "다른 조직")], tenantHost: "other.invalid", accountGeneration: 0)
            watcher.syncForTesting()
            #expect(watcher.lookupChannelId(forTitle: "다른 조직") == nil)
        }
    }

    @Test("Only a complete directory retires server-only titles, including after a restart", arguments: [false, true])
    func completeDirectoryRetiresServerOnlyTitles(restart: Bool) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let (suiteName, defaults) = makeIsolatedUserDefaults()
            defer { defaults.removePersistentDomain(forName: suiteName) }
            var settings = UserDefaultsSettingsStore(defaults: defaults)
            let log = dir.appendingPathComponent("log.log")
            func makeWatcher() -> DoorayLogWatcher {
                DoorayLogWatcher(
                    logDirPath: dir.path, logFilePath: log.path,
                    clock: clock, scheduler: scheduler, settingsStore: settings, callbackQueue: nil,
                    apiHostProvider: { Self.host }
                )
            }
            var watcher = makeWatcher()
            watcher.seedForTesting()
            let readAt = clock.now()
            func room(_ id: String, _ title: String) -> ServerRoom {
                ServerRoom(title: title, updatedAt: clock.now(),
                           receipt: RoomReadReceipt(channelId: id, through: 5, unsequencedThrough: readAt))
            }
            func publish(_ rooms: [ServerRoom], complete: Bool = false) {
                watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: complete ? .complete : .read)
                watcher.syncForTesting()
            }
            let unchanged = room("103", "Unchanged")
            publish([
                room("101", "Old"), room("102", "Departed"), unchanged,
                room("104", "Both sources"), room("106", "Reused"),
            ], complete: true)
            try Data("""
            [info] 노티 :: {"channelId":"104","title":"Both sources"}
            [info] 노티 :: {"channelId":"105","title":"Log only"}

            """.utf8).write(to: log)
            watcher.readIncrementalForTesting()
            scheduler.advance(by: 1, drain: watcher.syncForTesting)

            if restart {
                settings = UserDefaultsSettingsStore(defaults: defaults)
                watcher = makeWatcher()
                watcher.seedForTesting()
            }

            publish([room("101", "New")])
            #expect(watcher.lookupChannelId(forTitle: "Old") == "101")
            #expect(watcher.lookupChannelId(forTitle: "Departed") == "102")
            #expect(watcher.lookupChannelId(forTitle: "Unchanged") == "103")
            if !restart {
                #expect(watcher.isAlreadyRead(channelId: "102", title: "Departed", deliveredDate: readAt,
                                              tenantHost: Self.host, accountGeneration: 0))
                #expect(watcher.isAlreadyRead(channelId: nil, title: "Departed", deliveredDate: readAt,
                                              tenantHost: Self.host, accountGeneration: 0))
            }

            publish([room("101", "New"), unchanged, room("206", "Reused")], complete: true)
            #expect(watcher.lookupChannelId(forTitle: "Old") == nil)
            #expect(watcher.candidateChannelIds(forTitle: "Old", tenantHost: Self.host).isEmpty)
            #expect(watcher.lookupChannelId(forTitle: "Departed") == nil)
            #expect(!watcher.isAlreadyRead(channelId: nil, title: "Departed", deliveredDate: readAt, tenantHost: Self.host))
            #expect(watcher.lookupChannelId(forTitle: "New") == "101")
            #expect(watcher.lookupChannelId(forTitle: "Unchanged") == "103")
            #expect(watcher.lookupChannelId(forTitle: "Reused") == "206")
            #expect(watcher.lookupChannelId(forTitle: "Both sources") == "104")
            #expect(watcher.lookupChannelId(forTitle: "Log only") == "105")

            scheduler.advance(by: 1, drain: watcher.syncForTesting)
            #expect(settings.load().cachedTitleToChannelId["Old"] == nil)
            #expect(settings.load().cachedTitleToChannelId["Departed"] == nil)

            publish([room("202", "Old")], complete: true)
            #expect(watcher.lookupChannelId(forTitle: "Old") == "202")
        }
    }

    enum DirectoryRecovery: CaseIterable, Sendable {
        case retry, reconnect, distinctActivity
    }

    @Test("A live message from an unlisted room blocks the stale link until its shared title is verified",
          arguments: DirectoryRecovery.allCases, [false, true])
    func liveUnlistedRoomCannotOpenPreviouslyUniqueRoom(recovery: DirectoryRecovery, beforeAccountAdoption: Bool) throws {
        final class LinkResolver: DeepLinkResolverPort, @unchecked Sendable {
            var apiHost: String? { RoomReadSynchronizerTests.host }
            func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
                channelId.flatMap { URL(string: "dooray-messenger-pubo://\(RoomReadSynchronizerTests.host)/messenger/channel/\($0)") }
            }
        }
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
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(
                    displayMode: .dedicatedBoard, useDeepLinkOnCardClick: true
                )), scheduler: scheduler, deepLinkResolver: LinkResolver(), readSyncWatcher: watcher
            )
            let fetcher = StubFetcher()
            func room(_ id: String) -> DoorayRoomSummary {
                DoorayRoomSummary(channelId: id, title: "Ops", seq: 5, readSeq: 0, unreadCount: 5, updatedAt: at)
            }

            fetcher.directory.value = [room("101")]
            fetcher.pages.value = [
                "101": page(entry(5, room: "101", at: at, text: "A different message")),
                "202": page(entry(5, room: "202", at: at, text: "New room message")),
            ]
            let sync = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, scheduler: scheduler, callbackQueue: nil,
                directoryWatcher: watcher, accountGenerationProvider: { _ in generation.value },
                readClockGeneration: { watcher.captureReadClockGeneration() }
            ) { rooms, update, host, owner, generation, isCurrent, published in
                watcher.recordServerRooms(rooms, tenantHost: host, accountGeneration: owner, update: update,
                                          isCurrent: isCurrent, originatingClockGeneration: generation, published: published)
            }
            sync.onResolved = { reply, id in _ = board.correlateReply(reply, with: id) }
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
            #expect(watcher.lookupChannelId(forTitle: "Ops") == "101")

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
            var old = NotificationClassifier.makeNotification(
                recId: 0, title: "Ops", subtitle: nil, body: "Previously confirmed room",
                deliveredDate: at, isTest: false, rule: MentionRule()
            )
            old.tenantHost = Self.host
            old.roomReadAccountGeneration = generation.value
            old.channelId = "101"
            board.showBatch([old], bypassFilter: false)
            let oldCard = try #require(board.snapshot.cards.first)

            // The first refresh still sees the old list. Repeated traffic must neither unmask the
            // old title nor trigger more requests while the directory is catching up.
            if !beforeAccountAdoption {
                try receive("202")
                #expect(watcher.lookupChannelId(forTitle: "Ops") == nil)
                flush()
                try receive("202")
                flush()
            }
            #expect(watcher.lookupChannelId(forTitle: "Ops") == nil)
            #expect(fetcher.requests.elements == ["all", "all"])
            var delivery = NotificationClassifier.makeNotification(
                recId: 1, title: "Ops", subtitle: nil, body: "홍길동: New room message",
                deliveredDate: at, isTest: false, rule: MentionRule()
            )
            delivery.tenantHost = Self.host
            delivery.roomReadAccountGeneration = generation.value
            board.showBatch([delivery], bypassFilter: false)
            if watcher.lookupChannelId(forTitle: delivery.title) == nil { sync.resolve(delivery) }
            flush()
            let card = try #require(board.snapshot.cards.first { $0.messages.contains { $0.id == delivery.id } })
            #expect(card.id != oldCard.id)
            #expect(board.activateCard(cardId: card.id).contains(.executeActivation(.activateMessenger)))
            let oldLink = try #require(URL(string: "dooray-messenger-pubo://\(Self.host)/messenger/channel/101"))
            #expect(board.activateCard(cardId: oldCard.id).contains(.executeActivation(.openDeepLink(oldLink))))
            #expect(fetcher.logRequests.elements.isEmpty)

            var expectedLogRequests = ["101", "202"]
            if recovery == .retry { fetcher.directory.value = [room("101"), room("202")] }
            scheduler.advance(by: 60) { flush() }
            #expect(fetcher.requests.elements == ["all", "all", "all"])
            if recovery != .retry {
                try receive("202")
                try receive("202")
                scheduler.advance(by: 60) { flush() }
                #expect(fetcher.requests.elements == ["all", "all", "all"])
                #expect(board.activateCard(cardId: card.id).contains(.executeActivation(.activateMessenger)))
                let recovered = [room("101"), room("202")]
                if recovery == .distinctActivity {
                    let another = DoorayRoomSummary(
                        channelId: "404", title: "Another room", seq: 5, readSeq: 0, unreadCount: 5, updatedAt: at
                    )
                    fetcher.directory.value = recovered + [another]
                    fetcher.pages.withLock { $0["404"] = page(entry(5, room: "404", at: at, text: "Another message")) }
                    expectedLogRequests.append("404")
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
            #expect(watcher.isTitleMappingAmbiguous("Ops"))
            #expect(fetcher.logRequests.elements == expectedLogRequests)
            let resolved = try #require(board.snapshot.cards.first { $0.channelId == "202" })
            let link = try #require(URL(string: "dooray-messenger-pubo://\(Self.host)/messenger/channel/202"))
            #expect(board.activateCard(cardId: resolved.id).contains(.executeActivation(.openDeepLink(link))))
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
            let h = Harness(clock: clock, scheduler: scheduler, directoryWatcher: watcher, publish: { rooms, update, _, done in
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
            try #require(watcher.lookupChannelId(forTitle: "Ops") == "101")

            let direct = h.room("404", opponent: "44", seq: 1, read: 0)
            let incomplete = [original, direct]
            let keepsRecovering = demand == .failedRead || demand == .missingName
            switch demand {
            case .membershipOnly, .failedRead, .newRoomDuringRecheck: h.fetcher.directory.value = [original]
            case .failedImmediateRefresh: h.fetcher.directory.value = nil
            case .missingName: h.fetcher.directory.value = incomplete
            }
            h.send(.message(channelId: "202", seq: 5))
            flush()
            try #require(h.fetcher.requests.elements == ["all", "all"])
            try #require(!watcher.hasUsableTitleDirectory)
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
            let unreadAt = clock.now()
            h.fetcher.pages.value = ["101": page(hasPrev: false, entry(6, room: "101", at: unreadAt))]
            scheduler.advance(by: 60, drain: flush)
            if keepsRecovering { expected.append("all") }
            #expect(h.fetcher.requests.elements == expected)
            if demand == .failedRead {
                #expect(h.applied.elements.last?.receipt.unsequencedThrough == unreadAt.addingTimeInterval(-1))
            }

            scheduler.advance(by: 60, drain: flush)
            #expect(h.fetcher.requests.elements == expected)
            h.fetcher.directory.value = [
                original, h.room("202", seq: 6, read: 0), h.room("303", seq: 1, read: 0), h.room("505", seq: 1, read: 0),
            ]
            h.send(.message(channelId: "505", seq: 1))
            flush()
            #expect(h.fetcher.requests.elements == expected + ["all"])
            #expect(watcher.lookupChannelId(forTitle: "Ops") == "101")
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
            let harness = Harness(clock: clock, scheduler: scheduler, directoryWatcher: watcher, publish: { rooms, update, _, done in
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
            #expect(watcher.lookupChannelId(forTitle: "Ops") == "101")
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
            #expect(!watcher.hasUsableTitleDirectory)

            if overflow {
                // The next list accounts for every retained ID, but not the overflow.
                fetcher.directory.value = [original, harness.room("202", title: "Other", seq: 5, read: 0)]
                    + Array(newRooms.prefix(255))
            }
            scheduler.advance(by: 60) { flush() }
            #expect(fetcher.requests.elements.count == (overflow ? 4 : 3))
            #expect(watcher.lookupChannelId(forTitle: "Ops") == nil)
            scheduler.advance(by: 120) { flush() }
            #expect(fetcher.requests.elements.count == (overflow ? 4 : 3))
        }
    }

    enum DirectSenderEvidence: CaseIterable, Sendable {
        case verified, embeddedMember, idOnly, group, wrongId, wrongName, missingId, bot, late
        case conflictingIds, conflictingNames, customName, changedOpponent
        case duplicateTitle, competingRoom, competingUnknownSender, repeated, failedCompetition, truncatedCompetition, laggingCompetition

        // Dooray sends only the member ID on rows people write, and repeated text cannot change the room.
        var isVerified: Bool {
            switch self {
            case .verified, .embeddedMember, .idOnly, .duplicateTitle, .repeated: true
            default: isSettledByTitle
            }
        }

        // The same words in a room of another name are ruled out by reloading the room list.
        var isSettledByTitle: Bool { self == .competingRoom || self == .competingUnknownSender }
    }

    @Test("A senderless DM is assigned its room only with verified opponent proof; otherwise its title still opens it",
          arguments: DirectSenderEvidence.allCases)
    func senderlessDirectRoom(evidence: DirectSenderEvidence) async throws {
        final class LinkResolver: DeepLinkResolverPort, @unchecked Sendable {
            var apiHost: String? { RoomReadSynchronizerTests.host }
            func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
                channelId.flatMap { URL(string: "dooray-messenger-pubo://\(RoomReadSynchronizerTests.host)/messenger/channel/\($0)") }
            }
        }

        try await withTempDirectoryAsync { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let settings = InMemorySettingsStore(initial: SettingsSnapshot(
                displayMode: .dedicatedBoard, filterMode: .dmAndMentionOnly, useDeepLinkOnCardClick: true
            ))
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: settings,
                scheduler: scheduler, deepLinkResolver: LinkResolver(), readSyncWatcher: watcher
            )
            let callbackQueue = DispatchQueue(label: "test.direct-opponent-resolution")
            let h = Harness(
                callbackQueue: callbackQueue, clock: clock, scheduler: scheduler, directoryWatcher: watcher,
                readClockGeneration: watcher.captureReadClockGeneration,
                publish: { rooms, update, generation, published in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: update,
                                              originatingClockGeneration: generation, published: published)
                }
            )
            func flush() {
                h.sync.flushForTesting()
                watcher.syncForTesting()
                h.sync.flushForTesting()
            }

            let title = "테스트 상대"
            let text = "확인 부탁드립니다"
            h.fetcher.names.value = ["901": title, "902": title]
            h.fetcher.directory.value = [
                h.room("101", title: title, opponent: evidence == .group ? nil : "901", seq: 6, read: 5),
                h.room("202", title: "경쟁 대화방", opponent: evidence == .duplicateTitle ? "902" : nil, seq: 6, read: 5),
            ]
            h.send(.connected)
            flush()
            let at = clock.now()
            let ms = Int64(at.timeIntervalSince1970 * 1000) - (evidence == .late ? 6000 : 0)
            let sender: String = switch evidence {
            case .embeddedMember: #","sender":{"member":{"id":"901","name":"\#(title)"}}"#
            case .idOnly: #","senderId":"901""#
            case .missingId: #","senderName":"\#(title)""#
            case .wrongId: #","senderId":"902","senderName":"\#(title)""#
            case .wrongName: #","senderId":"901","senderName":"다른 이름""#
            case .bot: #","senderId":"901","senderName":"\#(title)","bot":{"name":"\#(title)"}"#
            case .conflictingIds: #","senderId":"901","senderName":"\#(title)","sender":{"member":{"id":"902","name":"\#(title)"}}"#
            case .conflictingNames: #","senderId":"901","senderName":"\#(title)","sender":{"member":{"id":"901","name":"다른 이름"}}"#
            case .customName: #","senderId":"901","customName":"\#(title)""#
            default: #","senderId":"901","senderName":"\#(title)""#
            }
            func row(_ seq: Int, sender: String) -> String {
                #"{"seq":\#(seq),"sentAt":\#(ms),"text":"\#(text)"\#(sender)}"#
            }
            var rooms = ["101": evidence == .repeated ? [row(5, sender: sender), row(6, sender: sender)] : [row(6, sender: sender)]]
            if evidence != .failedCompetition { rooms["202"] = [] }
            if evidence == .competingRoom { rooms["202"] = [row(6, sender: #","senderId":"902","senderName":"다른 사람""#)] }
            if evidence == .competingUnknownSender { rooms["202"] = [row(6, sender: "")] }
            h.fetcher.pages.value = try await decodedLogPages(
                rooms, pagination: evidence == .truncatedCompetition ? ["202": #","hasPrev":true"#] : [:]
            )
            if evidence == .laggingCompetition { h.send(.message(channelId: "202", seq: 6)) }

            let resolved = LockedArray<DoorayNotification>()
            h.sync.onResolved = { message, id in
                resolved.append(message)
                _ = board.correlateReply(message, with: id)
            }
            let delivery = h.delivery(1, title, text, at: at)
            try #require(delivery.sender == nil)
            _ = board.showBatch([delivery], bypassFilter: false)
            let original = try #require(board.snapshot.cards.first)
            let url = try #require(URL(string: "dooray-messenger-pubo://\(Self.host)/messenger/channel/101"))
            #expect(board.activateCard(cardId: original.id).contains(
                .executeActivation(evidence == .duplicateTitle ? .activateMessenger : .openDeepLink(url))
            ))
            h.resolve(delivery)
            flush()
            #expect(h.fetcher.logRequests.elements.isEmpty)

            callbackQueue.suspend()
            scheduler.advance(by: 6, drain: flush)
            if evidence == .changedOpponent {
                // Same room ID and name, but the detail names a different account member.
                h.fetcher.details.value["101"] = h.room("101", opponent: "902", seq: 6, read: 6)
                h.send(.read(channelId: "101", through: 6))
                flush()
            }
            callbackQueue.resume()
            callbackQueue.sync {}
            let current = try #require(board.snapshot.cards.first)
            if evidence.isVerified {
                #expect(h.fetcher.logRequests.elements == (evidence.isSettledByTitle ? ["101", "202", "101", "202"] : ["101", "202"]))
                #expect(resolved.elements.map(\.channelSeq) == [6])
                #expect(current.channelId == "101")
                #expect(current.messages.first?.sender == title)
            } else {
                #expect(resolved.elements.isEmpty)
                #expect(current.channelId == nil)
            }
            #expect(board.activateCard(cardId: current.id).contains(.executeActivation(.openDeepLink(url))))

            settings.update { $0.mentionKeywords = ["부탁드립니다"] }
            board.reclassifyAll()
            #expect(board.snapshot.cards.first?.messages.first?.priority == .mention)
            let group = h.delivery(2, "운영 회의", "다른 사람: 별도 공지", at: at)
            try #require(group.priority == .group)
            board.showBatch([group], bypassFilter: false)
            #expect(!board.snapshot.cards.contains { $0.messages.contains { $0.id == group.id } })

            settings.update { $0.mentionKeywords = ["unrelated-keyword"] }
            board.reclassifyAll()
            let reclassified = try #require(board.snapshot.cards.first)
            #expect(reclassified.messages.first?.priority == .dm)
            #expect(reclassified.messages.first?.id == delivery.id)
            #expect(reclassified.channelId == current.channelId)

            h.fetcher.details.value["101"] = h.room("101", title: title, opponent: "901", seq: 6, read: 6)
            h.send(.read(channelId: "101", through: 6))
            flush()
            let receipt = try #require(h.applied.elements.last?.receipt)
            #expect(receipt.channelId == "101" && receipt.through == 6)
            // A sequence covers only an identified delivery; reading the whole room covers both.
            let sequenceOnly = RoomReadReceipt(channelId: "101", through: 6, unsequencedThrough: nil)
            board.markRoomsRead([sequenceOnly], tenantHost: Self.host, accountGeneration: 0)
            #expect(board.snapshot.cards.isEmpty == evidence.isVerified)
            board.markRoomsRead([receipt], tenantHost: Self.host, accountGeneration: 0)
            #expect(board.snapshot.cards.isEmpty)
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
                readClockGeneration: watcher.captureReadClockGeneration,
                publish: { rooms, update, generation, published in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: update,
                                              originatingClockGeneration: generation, published: published)
                    watcher.syncForTesting()
                }
            )
            h.sync.onResolved = { message, id in
                h.identified.append(message)
                h.identifiedDeliveries.append(id)
                _ = board.correlateReply(message, with: id)
            }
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

    @Test("Messages whose rows carry only a member ID share their room's card, open it and follow its reads")
    func memberIdRowsIdentifyRooms() throws {
        try withBoard { h, board, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            h.fetcher.pages.value = [
                "101": page(wireEntry(5, room: "101", sender: "901", at: at, text: "첫 번째 말"),
                            wireEntry(6, room: "101", sender: "901", at: at.addingTimeInterval(2), text: "두 번째 말")),
                "201": page(wireEntry(5, room: "201", sender: "902", at: at, text: "확인 가능하실까요?")),
            ]
            let items = [
                h.delivery(1, "홍길동", "첫 번째 말", at: at),
                h.delivery(2, "홍길동", "두 번째 말", at: at.addingTimeInterval(2)),
                h.delivery(3, "서버 도구", "김개발: 확인 가능하실까요?", at: at),
            ]
            h.send(.message(channelId: "101", seq: 5))
            h.send(.message(channelId: "201", seq: 5))
            for item in items {
                _ = board.showBatch([item], bypassFilter: true)
                h.resolve(item)
            }
            h.clock.advance(by: 2)
            h.send(.message(channelId: "101", seq: 6))
            h.scheduler.advance(by: 6, drain: flush)

            #expect(Set(h.identifiedDeliveries.elements) == Set(items.map(\.id)))
            #expect(board.snapshot.cards.count == 2)
            let direct = try #require(board.snapshot.cards.first { $0.channelId == "101" })
            let group = try #require(board.snapshot.cards.first { $0.channelId == "201" })
            #expect(direct.messages.map(\.channelSeq) == [6, 5])
            #expect(board.activateCard(cardId: direct.id).contains(.executeActivation(.openDeepLink(RoomLinks.url("101")))))
            #expect(board.activateCard(cardId: group.id).contains(.executeActivation(.openDeepLink(RoomLinks.url("201")))))

            for (id, left) in [("201", ["101"]), ("101", [])] {
                board.markRoomsRead([RoomReadReceipt(channelId: id, through: 9, unsequencedThrough: nil)],
                                    tenantHost: Self.host, accountGeneration: 0)
                #expect(board.snapshot.cards.compactMap(\.channelId) == left)
            }
        }
    }

    @Test("A sender the server cannot name is accepted only from the room the title names",
          arguments: ["titled", "untitled", "otherMember"])
    func unnamedSenderNeedsTheTitledRoom(scenario: String) throws {
        try withBoard { h, _, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            // App replies carry an app ID that the member directory does not know.
            let sender = scenario == "otherMember" ? "901" : "777"
            h.fetcher.pages.value = ["201": page(wireEntry(5, room: "201", sender: sender, at: at, text: "작업을 마쳤습니다", type: 6))]
            h.send(.message(channelId: "201", seq: 5))
            let delivery = h.delivery(1, scenario == "untitled" ? "이름 바뀐 방" : "서버 도구", "배포 도우미: 작업을 마쳤습니다", at: at)
            h.resolve(delivery)
            h.scheduler.advance(by: 6, drain: flush)
            #expect(h.identified.elements.compactMap(\.channelId) == (scenario == "titled" ? ["201"] : []))
        }
    }

    @Test("A colon in a direct message is text, not a sender")
    func directMessageWithColon() throws {
        try withBoard { h, board, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            let text = "서버 도구: 재시작했습니다"
            h.fetcher.pages.value = ["101": page(wireEntry(5, room: "101", sender: "901", at: at, text: text))]
            h.send(.message(channelId: "101", seq: 5))
            let delivery = h.delivery(1, "홍길동", text, at: at)
            try #require(delivery.sender == "서버 도구")
            _ = board.showBatch([delivery], bypassFilter: true)
            h.resolve(delivery)
            h.scheduler.advance(by: 6, drain: flush)
            let card = try #require(board.snapshot.cards.first)
            #expect(card.channelId == "101")
            #expect(card.messages.first?.sender == "홍길동" && card.messages.first?.cleanBody == text)
            #expect(card.messages.first?.priority == .dm)
        }
    }

    @Test("A delivery without socket evidence is identified by its title and message",
          arguments: ["reloaded", "sameTitleTwice", "otherBody", "startup"])
    func socketGapUsesTitleAndMessage(scenario: String) throws {
        try withBoard { h, board, flush in
            if scenario == "sameTitleTwice" {
                let twin = h.room("202", title: "서버 도구", seq: 9, read: 4)
                h.fetcher.directory.withLock { $0?.append(twin) }
            }
            if scenario != "startup" {
                h.send(.connected)
                h.scheduler.advance(by: 60, drain: flush)
                h.send(.disconnected)
            }
            h.scheduler.advance(by: 600, drain: flush)
            let at = h.clock.now()
            let row = wireEntry(5, room: "201", sender: "902", at: at, text: scenario == "otherBody" ? "다른 말" : "확인 가능하실까요?")
            let twinRow = wireEntry(5, room: "202", sender: "902", at: at, text: "확인 가능하실까요?")
            h.fetcher.pages.value = ["201": page(row), "202": page(twinRow)]
            let delivery = h.delivery(1, "서버 도구", "김개발: 확인 가능하실까요?", at: at)
            _ = board.showBatch([delivery], bypassFilter: true)
            if scenario == "startup" { h.send(.connected) }
            h.resolve(delivery)
            h.scheduler.advance(by: scenario == "startup" ? 6 : 600, drain: flush)
            if scenario != "startup" { h.send(.connected) }
            let identified = scenario == "reloaded" || scenario == "startup"
            #expect(h.identified.elements.compactMap(\.channelId) == (identified ? ["201"] : []))
            #expect(board.snapshot.cards.first?.channelId == (identified ? "201" : nil))
        }
    }

    @Test("A room seen before a disconnect cannot answer for a title that names another room")
    func interruptedWindowRequiresTheTitledRoom() throws {
        try withBoard { h, _, flush in
            h.send(.connected)
            h.scheduler.advance(by: 60, drain: flush)
            let at = h.clock.now()
            let text = "확인 가능하실까요?"
            h.fetcher.pages.value = [
                "201": page(wireEntry(5, room: "201", sender: "902", at: at, text: "다른 말")),
                "301": page(wireEntry(5, room: "301", sender: "902", at: at, text: text)),
            ]
            h.send(.message(channelId: "301", seq: 5))
            h.resolve(h.delivery(1, "서버 도구", "김개발: \(text)", at: at))
            h.scheduler.advance(by: 1, drain: flush)
            h.send(.disconnected)
            h.scheduler.advance(by: 60, drain: flush)
            h.send(.connected)
            #expect(h.fetcher.logRequests.elements == ["201", "301"])
            #expect(h.identifiedDeliveries.elements.isEmpty)
        }
    }

    @Test("A service message without a sender prefix is identified in the room its title names",
          arguments: ["bot", "person", "otherTitle"])
    func serviceMessageWithoutSender(scenario: String) throws {
        try withBoard { h, board, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            let text = "새 댓글이 등록되었습니다"
            let row = DoorayChannelLogEntry(
                id: "5", channelId: "700", seq: 5, type: scenario == "person" ? 0 : 2, senderId: "700",
                senderName: "Dooray! 업무", sentAt: at, text: text, isBotMessage: scenario != "person", attachment: nil
            )
            h.fetcher.pages.value = ["700": page(row)]
            h.send(.message(channelId: "700", seq: 5))
            let delivery = h.delivery(1, scenario == "otherTitle" ? "모르는 제목" : "Dooray! News", text, at: at)
            try #require(delivery.sender == nil)
            _ = board.showBatch([delivery], bypassFilter: true)
            h.resolve(delivery)
            h.scheduler.advance(by: 6, drain: flush)
            #expect(h.identified.elements.compactMap(\.channelId) == (scenario == "bot" ? ["700"] : []))
            guard scenario == "bot" else { return }

            let card = try #require(board.snapshot.cards.first)
            #expect(card.highestPriority == .bot)
            #expect(board.activateCard(cardId: card.id).contains(.executeActivation(.openDeepLink(RoomLinks.url("700")))))
            board.markRoomsRead([RoomReadReceipt(channelId: "700", through: 5, unsequencedThrough: nil)],
                                tenantHost: Self.host, accountGeneration: 0)
            #expect(board.snapshot.cards.isEmpty)
        }
    }

    enum TitleFallback: CaseIterable { case unique, shared, unlisted, threadUnderRoom, threadUnderUnlisted }

    @Test("An unidentified delivery still opens the only room its title names and follows that room's full read",
          arguments: TitleFallback.allCases, [DisplayMode.dedicatedBoard, .banner])
    func unidentifiedDeliveryFallsBackToTitle(title kind: TitleFallback, mode: DisplayMode) throws {
        try withBoard(mode: mode) { h, board, flush in
            if kind == .shared {
                let twin = h.room("202", title: "서버 도구", seq: 9, read: 4)
                h.fetcher.directory.withLock { $0?.append(twin) }
            }
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let title = switch kind {
            case .unique, .shared: "서버 도구"
            case .unlisted: "모르는 제목"
            case .threadUnderRoom: "서버 도구 | 점검 일정"
            case .threadUnderUnlisted: "모르는 제목 | 점검 일정"
            }
            let at = h.clock.now()
            // The message was deleted, so no log can identify it.
            h.fetcher.pages.value = ["201": page(), "202": page()]
            let delivery = h.delivery(1, title, "김개발: 지운 메시지", at: at)
            _ = board.showBatch([delivery], bypassFilter: true)
            h.resolve(delivery)
            h.scheduler.advance(by: 60, drain: flush)
            #expect(h.identified.elements.isEmpty)

            let opens = kind == .unique || kind == .threadUnderRoom
            let actions = board.activateNotification(notificationId: delivery.id)
            #expect(actions.contains { effect in
                switch effect {
                case .executeActivation(.openDeepLink(let url)), .executeBannerActivation(.openDeepLink(let url), _):
                    url == RoomLinks.url("201")
                default: false
                }
            } == opens)

            func read(_ id: String, before cutoff: Date?) {
                board.markRoomsRead([RoomReadReceipt(channelId: id, through: 9, unsequencedThrough: cutoff)],
                                    tenantHost: Self.host, accountGeneration: 0)
            }
            // Neither a sequence nor an earlier cutoff covers a delivery without a sequence.
            read("201", before: nil)
            read("201", before: at.addingTimeInterval(-1))
            read("301", before: at.addingTimeInterval(60))
            #expect(board.visibleCount == 1)
            read("201", before: at.addingTimeInterval(60))
            #expect(board.visibleCount == (kind == .unique ? 0 : 1))
        }
    }

    @Test("A delivery that arrives after its uniquely titled room was read is not shown", arguments: [false, true])
    func lateDeliveryOfReadRoom(isShared: Bool) throws {
        try withBoard { h, board, flush in
            let twin = h.room("202", title: "서버 도구", seq: 9, read: 4)
            if isShared { h.fetcher.directory.withLock { $0?.append(twin) } }
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            h.clock.advance(by: 2)
            h.fetcher.details.value["201"] = h.room("201", title: "서버 도구", seq: 10, read: 10)
            h.send(.read(channelId: "201", through: 10))
            h.clock.advance(by: 3)
            _ = board.showBatch([h.delivery(1, "서버 도구", "김개발: 이미 읽은 말", at: at)], bypassFilter: false)
            #expect(board.snapshot.cards.isEmpty == !isShared)
            _ = board.showBatch([h.delivery(2, "서버 도구", "김개발: 새 말", at: h.clock.now())], bypassFilter: false)
            #expect(board.snapshot.cards.flatMap(\.messages).contains { $0.recId == 2 })
        }
    }

    @Test("A thread delivery received while disconnected is traced through its parent room",
          arguments: ["recent", "older", "failed", "directParent"])
    func threadDeliveryIsTracedThroughParent(scenario: String) throws {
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
            if scenario != "failed" { h.fetcher.pages.value = [parent: page(root, other)] }
            h.resolve(h.delivery(1, "\(scenario == "directParent" ? "홍길동" : "서버 도구") | 점검 일정", "김개발: 답글입니다", at: at))
            h.scheduler.advance(by: 60, drain: flush)
            #expect(h.fetcher.logRequests.elements.isEmpty)

            h.send(.connected)
            #expect(h.fetcher.logRequests.elements == [parent])
            if scenario == "failed" {
                h.fetcher.pages.value = [parent: page(root, other)]
                h.scheduler.advance(by: 6, drain: flush)
            }
            #expect(candidates.elements == (scenario == "older" ? [] : ["880"]))
            let requests = h.fetcher.logRequests.elements.count
            h.scheduler.advance(by: 60, drain: flush)
            #expect(h.fetcher.logRequests.elements.count == requests)
        }
    }

    @Test("A renamed room is reloaded at once, so messages under its new name are identified")
    func renamedRoomIsReloaded() throws {
        try withBoard { h, board, flush in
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
            let at = h.clock.now()
            h.fetcher.pages.value = ["201": page(wireEntry(10, room: "201", sender: "902", at: at, text: "새 이름으로 온 말"))]
            h.send(.message(channelId: "201", seq: 10))
            let delivery = h.delivery(1, "서버 도구 2팀", "김개발: 새 이름으로 온 말", at: at)
            _ = board.showBatch([delivery], bypassFilter: false)
            h.resolve(delivery)
            h.scheduler.advance(by: 6, drain: flush)
            #expect(board.snapshot.cards.first?.messages.first?.channelId == "201")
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
                var item = h.delivery(0, "서버 도구", "김개발: \(body)", at: at.addingTimeInterval(Double(seq)))
                item.channelId = "201"
                item.channelSeq = seq
                return item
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

    @Test("A long parent room is searched further only when its recent messages hold no thread", arguments: [false, true])
    func threadTraceWidens(isRecent: Bool) throws {
        try withBoard { h, _, flush in
            let candidates = LockedArray<String>()
            h.sync.onThreadCandidates = { ids, _ in candidates.append(contentsOf: ids) }
            h.send(.connected)
            h.scheduler.advance(by: 60, drain: flush)
            h.send(.disconnected)
            let at = h.clock.now()
            var root = wireEntry(5, room: "201", sender: "902", at: at.addingTimeInterval(-86_400), text: "점검 일정")
            root.threadChannelId = "880"
            root.threadUpdatedAt = at
            let recent = wireEntry(900, room: "201", sender: "902", at: at.addingTimeInterval(-60), text: "다른 글")
            h.fetcher.pages.value = ["201": page(hasPrev: true, isRecent ? root : recent)]
            h.fetcher.widePages.value = ["201": page(root, recent)]
            h.resolve(h.delivery(1, "서버 도구 | 점검 일정", "김개발: 답글입니다", at: at))
            h.scheduler.advance(by: 60, drain: flush)
            h.send(.connected)
            h.scheduler.advance(by: 60, drain: flush)
            #expect(candidates.elements == ["880"])
            #expect(h.fetcher.logLimits.elements == (isRecent ? [100] : [100, 1_000]))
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
                scheduler: h.scheduler, callbackQueue: nil, initialLowPowerMode: false,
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
            let delivery = h.delivery(1, "서버 도구 | 점검 일정", "김개발: 답글입니다", at: at)
            _ = board.showBatch([delivery], bypassFilter: false)
            h.resolve(delivery)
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
            let before = try #require(board.snapshot.cards.first)
            #expect(before.thread == nil)
            #expect(board.activateCard(cardId: before.id).contains(.executeActivation(.openDeepLink(RoomLinks.url("201")))))

            send(.connected(memberId: "7"))
            #expect(board.snapshot.cards.count == 1)
            let card = try #require(board.snapshot.cards.first)
            #expect(card.thread?.channelId == "880")
            #expect(card.messages.map(\.recId) == [1] && card.messages.first?.channelSeq == 1)
            #expect(board.activateCard(cardId: card.id).contains(.executeActivation(.openDeepLink(RoomLinks.url("880")))))
            send(.read(channelId: "880", through: 1))
            #expect(board.snapshot.cards.isEmpty)
        }
    }

    @Test("A transient lookup failure is retried without waiting for another event", arguments: ["fetchFailed", "truncated", "names", "lagging"])
    func transientFailureIsRetried(failure: String) throws {
        try withBoard { h, _, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            let row = wireEntry(5, room: "201", sender: "902", at: at, text: "확인 가능하실까요?")
            switch failure {
            case "truncated": h.fetcher.pages.value = ["201": page(hasPrev: true, row)]
            case "lagging": h.fetcher.pages.value = ["201": page(row)]
            case "names": h.fetcher.pages.value = ["201": page(row)]
            default: break
            }
            // An unlisted title leaves the sender's name as the only proof.
            if failure == "names" { h.fetcher.names.withLock { $0["902"] = nil } }
            h.send(.message(channelId: "201", seq: failure == "lagging" ? 6 : 5))
            let delivery = h.delivery(1, failure == "names" ? "이름 바뀐 방" : "서버 도구", "김개발: 확인 가능하실까요?", at: at)
            h.resolve(delivery)
            h.scheduler.advance(by: 5.01, drain: flush)
            #expect(h.fetcher.logRequests.elements == ["201"])
            #expect(h.identifiedDeliveries.elements.isEmpty)

            h.fetcher.names.withLock { $0["902"] = "김개발" }
            h.fetcher.pages.value = ["201": page(row, wireEntry(6, room: "201", sender: "902", at: at.addingTimeInterval(1), text: "다른 말"))]
            h.scheduler.advance(by: 6, drain: flush)
            #expect(h.identifiedDeliveries.elements == [delivery.id])
            #expect(h.fetcher.logLimits.elements == [20, 100])
            #expect(h.scheduler.pendingCount == 0)
        }
    }

    @Test("A failing lookup keeps an attempt for the next read instead of polling")
    func persistentFailureStopsTimedRetries() throws {
        try withBoard { h, _, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            h.send(.message(channelId: "201", seq: 5))
            let delivery = h.delivery(1, "서버 도구", "김개발: 확인 가능하실까요?", at: at)
            h.resolve(delivery)
            h.scheduler.advance(by: 30, drain: flush)
            #expect(h.fetcher.logRequests.elements == ["201", "201"])

            h.fetcher.pages.value = ["201": page(wireEntry(5, room: "201", sender: "902", at: at, text: "확인 가능하실까요?"))]
            h.fetcher.details.value["201"] = h.room("201", title: "서버 도구", seq: 5, read: 5)
            h.send(.read(channelId: "201", through: 5))
            #expect(h.identifiedDeliveries.elements == [delivery.id])
        }
    }

    @Test("A delivery with no room to check records why, once")
    func missingEvidenceIsRecordedOnce() throws {
        try withBoard { h, _, flush in
            h.send(.connected)
            h.scheduler.advance(by: 60, drain: flush)
            let at = h.clock.now()
            h.resolve(h.delivery(1, "목록에 없는 방", "김개발: 확인", at: at))
            h.resolve(h.delivery(2, "목록에 없는 상대", "확인", at: at))
            h.scheduler.advance(by: 6, drain: flush)
            h.send(.connected)
            let reasons = h.logger.messages.filter { $0.contains("event=roomUnidentified") }
            #expect(reasons.filter { $0.contains("reason=noCandidate") }.count == 1)
            #expect(reasons.filter { $0.contains("reason=noDirectRoom") }.count == 1)
            #expect(reasons.count == 2 && h.fetcher.logRequests.elements.isEmpty)
        }
    }

    enum RenameEvidence: CaseIterable, Sendable {
        case activityOnly, cachedInference, desktopNotification, readDetail, sameAccountReconnect
        case sameBodyInTwoRooms, unknownSenderInOtherRoom, matchingTextInIdleRoom
    }

    @Test("A title-only delivery is assigned only a uniquely verified room", arguments: RenameEvidence.allCases)
    func knownRoomRenameWithoutReconnect(evidence: RenameEvidence) throws {
        final class LinkResolver: DeepLinkResolverPort, @unchecked Sendable {
            var apiHost: String? { RoomReadSynchronizerTests.host }
            func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
                channelId.flatMap { URL(string: "dooray-messenger-pubo://\(RoomReadSynchronizerTests.host)/messenger/channel/\($0)") }
            }
        }
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let log = dir.appendingPathComponent("log.log")
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0, session: .confirmed(1)) }
            )
            watcher.start()
            watcher.syncForTesting()
            let board = BoardEngine(
                clock: clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(
                    displayMode: .dedicatedBoard, useDeepLinkOnCardClick: true
                )), scheduler: scheduler, deepLinkResolver: LinkResolver(), readSyncWatcher: watcher
            )
            let h = Harness(
                clock: clock, scheduler: scheduler, directoryWatcher: watcher, readClockGeneration: watcher.captureReadClockGeneration,
                publish: { rooms, update, generation, published in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0, update: update,
                                              originatingClockGeneration: generation, published: published)
                }
            )
            func flush() {
                h.sync.flushForTesting()
                watcher.syncForTesting()
                h.sync.flushForTesting()
            }
            func receive(_ id: String) throws {
                let frame = #"{"type":"channelLogCreate","content":{"channelId":"\#(id)","seq":5}}"#
                let events = ThreadSocket.decode(Data(frame.utf8), memberId: "7").events
                guard case .message(let channelId, let seq) = try #require(events.first) else {
                    Issue.record("Expected ordinary room activity")
                    return
                }
                h.send(.message(channelId: channelId, seq: seq))
            }

            let renamed = h.room("101", title: "Ops", seq: 5, read: 0)
            let ops = h.room("202", title: "Ops", seq: 5, read: 0)
            let otherRooms = (301...306).map { h.room("\($0)", title: "Room \($0)", seq: 1, read: 0) }
            h.fetcher.directory.value = [h.room("101", title: "Build", seq: 4, read: 0), ops] + otherRooms
            h.send(.connected)
            flush()
            let opsLink = try #require(URL(string: "dooray-messenger-pubo://\(Self.host)/messenger/channel/202"))
            scheduler.advance(by: 6, drain: flush)
            // Keep the control that a proven room can open directly without reading any logs.
            var original = h.delivery(1, "Ops", "Verified notification before rename", at: clock.now())
            original.channelId = "202"
            _ = board.showBatch([original], bypassFilter: false)
            let originalCard = try #require(board.snapshot.cards.first)
            #expect(board.activateCard(cardId: originalCard.id).contains(.executeActivation(.openDeepLink(opsLink))))

            // The server now knows a different title, but there is no evidence of the change in the
            // already-supported message events. Both listed IDs may be active in either case.
            h.fetcher.directory.value = [renamed, ops] + otherRooms
            try receive("101")
            #expect(h.fetcher.requests.elements == ["all"])
            #expect(h.fetcher.logRequests.elements.isEmpty)
            switch evidence {
            case .activityOnly, .cachedInference, .sameAccountReconnect,
                 .sameBodyInTwoRooms, .unknownSenderInOtherRoom, .matchingTextInIdleRoom:
                #expect(watcher.lookupChannelId(forTitle: "Ops") == "202")
            case .desktopNotification:
                let localRecord = #"노티 :: {"channelId":"101","title":"Ops"}"# + "\n"
                try Data(localRecord.utf8).write(to: log)
                watcher.readIncrementalForTesting()
                #expect(h.fetcher.requests.elements == ["all"])
            case .readDetail:
                h.fetcher.details.value = ["101": h.room("101", title: "Ops", seq: 5, read: 5)]
                let frame = #"{"type":"channelMemberReadSeqUpdate","content":{"memberId":"7","channelId":"101","readSeq":5}}"#
                let events = ThreadSocket.decode(Data(frame.utf8), memberId: "7").events
                guard case .read(let channelId, let through) = try #require(events.first) else {
                    Issue.record("Expected a read sequence for the connected member")
                    return
                }
                h.send(.read(channelId: channelId, through: through))
                flush()
                #expect(h.fetcher.requests.elements == ["all", "101"])
            }
            if evidence == .desktopNotification || evidence == .readDetail {
                #expect(watcher.isTitleMappingAmbiguous("Ops"))
                #expect(watcher.candidateChannelIds(forTitle: "Ops", tenantHost: Self.host) == ["101", "202"])
            }

            let text = "A new message from the renamed room"
            let at = clock.now()
            let competing = DoorayChannelLogEntry(
                id: "8", channelId: "202", seq: 8, type: 1, senderId: nil,
                senderName: evidence == .unknownSenderInOtherRoom ? nil : "홍길동",
                sentAt: at, text: text, isBotMessage: false, attachment: nil
            )
            let duplicate = evidence == .sameBodyInTwoRooms || evidence == .unknownSenderInOtherRoom
            let idleMatch = evidence == .matchingTextInIdleRoom
            let actual = entry(6, room: "101", at: at, text: idleMatch ? "A different message" : text)
            h.fetcher.pages.value = ["101": page(actual), "202": duplicate || idleMatch ? page(competing) : page()]
            let enrichmentRooms = LockedArray<String>()
            func captureEnrichment(_ effects: [BoardEffect]) {
                for effect in effects {
                    if case .requestAttachmentEnrichment(_, let id) = effect { enrichmentRooms.append(id) }
                }
            }
            h.sync.onResolved = { reply, id in
                for effect in board.correlateReply(reply, with: id) {
                    if case .requestAttachmentEnrichment(_, let channelId) = effect { enrichmentRooms.append(channelId) }
                }
            }
            var delivery = h.delivery(3, "Ops", "홍길동: \(text)", at: at)
            delivery.priority = .bot
            if evidence == .cachedInference {
                delivery.channelId = "202"
                delivery.channelIdInferredFromTitle = true
                try #require(NotificationClassifier.shouldEnrich(delivery))
            }
            try #require(watcher.recordSimulatedRead(channelId: "202") != nil)
            captureEnrichment(board.showBatch([delivery], bypassFilter: false))
            #expect(enrichmentRooms.elements.isEmpty)
            h.resolve(delivery)
            flush()
            #expect(h.fetcher.logRequests.elements.isEmpty)
            let unresolved = try #require(board.snapshot.cards.first { $0.messages.contains { $0.id == delivery.id } })
            #expect(unresolved.id != originalCard.id)
            #expect(unresolved.channelId == nil)
            // Until the room is known, a click follows the title if it names a single room.
            let isShared = evidence == .desktopNotification || evidence == .readDetail
            let titleAction: ActivationAction = isShared ? .activateMessenger : .openDeepLink(opsLink)
            #expect(board.activateCard(cardId: unresolved.id).contains(.executeActivation(titleAction)))
            _ = board.markRoomsRead(
                [RoomReadReceipt(channelId: "202", through: 10, unsequencedThrough: nil)],
                tenantHost: Self.host, accountGeneration: 0
            )
            #expect(board.snapshot.cards.contains { $0.id == unresolved.id })

            if evidence == .sameAccountReconnect { h.fetcher.heldLogRoom.value = "101" }
            scheduler.advance(by: 5.01, drain: flush)
            if evidence == .sameAccountReconnect {
                #expect(h.fetcher.logRequests.elements == ["101"])
                let oldResult = try #require(h.fetcher.heldLog.value)
                h.fetcher.heldLogRoom.value = nil
                h.send(.disconnected)
                h.send(.connected)
                flush()
                oldResult()
                flush()
                #expect(h.fetcher.logRequests.elements == ["101", "101", "202"])
            } else {
                // Two matches make it reload the room list, which reports that both rooms now have this title.
                #expect(h.fetcher.logRequests.elements == (duplicate ? ["101", "202", "101", "202"] : ["101", "202"]))
            }
            let resolved = try #require(board.snapshot.cards.first { $0.messages.contains { $0.id == delivery.id } })
            if duplicate || idleMatch {
                #expect(enrichmentRooms.elements.isEmpty)
                #expect(resolved.channelId == nil)
                #expect(board.activateCard(cardId: resolved.id).contains(.executeActivation(duplicate ? .activateMessenger : titleAction)))
            } else {
                #expect(enrichmentRooms.elements == ["101"])
                #expect(resolved.channelId == "101")
                let renamedLink = try #require(URL(string: "dooray-messenger-pubo://\(Self.host)/messenger/channel/101"))
                #expect(board.activateCard(cardId: resolved.id).contains(.executeActivation(.openDeepLink(renamedLink))))
            }
        }
    }

    @Test("An app message is identified in whichever language Messenger announced it", arguments: ["ko", "ja", "en", "fr"])
    func translatedAppMessage(language: String) async throws {
        let h = Harness(sharedTitles: ["서버 도구": ["201"]])
        let at = h.clock.now()
        let texts = ["en": "Kim wrote the report.", "ja": "Kimがレポートを作成しました。", "ko": "Kim 님이 보고서를 작성하였습니다."]
        let row = """
            {"seq":8,"sentAt":\(Int64(at.timeIntervalSince1970 * 1000)),"type":6,"senderId":"777","text":"\(texts["en"]!)",
             "texts":{"en":"\(texts["en"]!)","ja":"\(texts["ja"]!)","ko":"\(texts["ko"]!)","zh":""},
             "attachments":[{"title":"Report","titles":{"en":"Report","ko":"보고서"},
                             "fields":[{"title":"What did:","titles":{"en":"What did:","ko":"완료한 일:"},"value":"배포"}]}]}
            """
        h.fetcher.pages.value = try await decodedLogPages(["201": [row]])
        let entry = try #require(h.fetcher.pages.value["201"]?.entries.first)
        #expect(entry.text == texts["ko"])
        #expect(entry.attachment?.title == "보고서" && entry.attachment?.text == "완료한 일: 배포")
        // Without a usable translation the default text stays.
        for languages in [["fr-FR"], ["zh-Hans"], []] {
            let page = try #require(try await decodedLogPages(["201": [row]], languages: languages)["201"])
            #expect(page.entries.first?.text == texts["en"])
        }

        h.send(.connected)
        let delivery = h.delivery(1, "서버 도구", "배포 도우미: \(texts[language] ?? "Kim a rédigé le rapport.")", at: at)
        h.resolve(delivery)
        #expect(h.identifiedDeliveries.elements == (language == "fr" ? [] : [delivery.id]))
        #expect(h.identified.elements.map(\.cleanBody) == (language == "fr" ? [] : [texts[language]!]))
    }

    @Test("A notification cut at the storage limit is identified by the message it was cut from")
    func cutDeliveryIsIdentified() throws {
        try withBoard { h, board, flush in
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: flush)
            let at = h.clock.now()
            let text = "```\n[ 서버 ] 목록\n" + (1...200).map { "node-\($0)" }.joined(separator: "\n") + "\n```"
            let row = DoorayChannelLogEntry(
                id: "5", channelId: "201", seq: 5, type: 2, senderId: "777", senderName: "배포 봇",
                sentAt: at, text: text, isBotMessage: true, attachment: nil
            )
            h.fetcher.pages.value = ["201": page(row)]
            h.send(.message(channelId: "201", seq: 5))
            let delivery = h.delivery(1, "서버 도구", String("배포 봇: \(text)".prefix(1024)), at: at)
            _ = board.showBatch([delivery], bypassFilter: true)
            h.resolve(delivery)
            h.scheduler.advance(by: 6, drain: flush)
            #expect(h.identified.elements.compactMap(\.channelId) == ["201"])
            let shown = try #require(board.snapshot.cards.first?.messages.first)
            #expect(shown.channelSeq == 5 && shown.cleanBody.hasSuffix("node-200"))
        }
    }

    @Test("The same alert posted to two rooms belongs to the one a fresh room list names",
          arguments: ["confirmed", "renamed", "twin", "untitledOnly", "reloadFails"])
    func sameBodyIsSettledByTitle(scenario: String) throws {
        try withBoard { h, _, flush in
            if scenario == "twin" {
                let twin = h.room("202", title: "서버 도구", seq: 9, read: 4)
                h.fetcher.directory.withLock { $0?.append(twin) }
            }
            h.send(.connected)
            h.scheduler.advance(by: 60, drain: flush)
            func loads() -> Int { h.fetcher.requests.elements.filter { $0 == "all" }.count }
            #expect(loads() == 1)
            let at = h.clock.now()
            let other = scenario == "twin" ? "202" : "301"
            func row(_ room: String) -> DoorayChannelLogsPage {
                page(DoorayChannelLogEntry(
                    id: "5", channelId: room, seq: 5, type: 2, senderId: "777", senderName: "감시 봇",
                    sentAt: at, text: "디스크 사용량 경고", isBotMessage: true, attachment: nil
                ))
            }
            h.fetcher.pages.value = ["201": row("201"), other: row(other)]
            h.send(.message(channelId: "201", seq: 5))
            h.send(.message(channelId: other, seq: 5))
            // The server knows a rename that no event has reported yet.
            if scenario == "renamed" {
                h.fetcher.directory.withLock { rooms in
                    rooms = rooms?.map { room in
                        switch room.channelId {
                        case "201": h.room("201", title: "옛 서버 도구", seq: 9, read: 4)
                        case "301": h.room("301", title: "서버 도구", seq: 9, read: 4)
                        default: room
                        }
                    }
                }
            }
            if scenario == "reloadFails" { h.fetcher.directory.value = nil }
            let title = scenario == "untitledOnly" ? "모르는 방" : "서버 도구"
            h.resolve(h.delivery(1, title, "감시 봇: 디스크 사용량 경고", at: at))
            h.scheduler.advance(by: 6, drain: flush)
            let expected: [String] = switch scenario {
            case "confirmed": ["201"]
            case "renamed": ["301"]
            default: []
            }
            #expect(h.identified.elements.compactMap(\.channelId) == expected)
            // A title that cannot settle the tie gives no reason to load the list again.
            #expect(loads() == (["confirmed", "renamed", "reloadFails"].contains(scenario) ? 2 : 1))

            // The list just loaded also covers the messages delivered before it.
            guard scenario == "confirmed" else { return }
            h.resolve(h.delivery(2, title, "감시 봇: 디스크 사용량 경고", at: at.addingTimeInterval(0.1)))
            #expect(h.identified.elements.compactMap(\.channelId) == ["201", "201"])
            #expect(loads() == 2)
        }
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
                           receipt: RoomReadReceipt(channelId: id, through: 5, unsequencedThrough: clock.now()))
            }

            let fetcher = StubFetcher()
            let synchronizer = RoomReadSynchronizer(
                fetcher: fetcher, clock: clock, callbackQueue: nil, accountGenerationProvider: { _ in generation.value },
                readClockGeneration: { watcher.captureReadClockGeneration() }
            ) { rooms, update, host, owner, clockGeneration, isCurrent, published in
                watcher.recordServerRooms(rooms, tenantHost: host, accountGeneration: owner,
                                          update: update, isCurrent: isCurrent,
                                          originatingClockGeneration: clockGeneration, published: published)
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
            #expect(watcher.lookupChannelId(forTitle: "Queued A") == nil)
            #expect(!watcher.isAlreadyRead(channelId: "102", title: "Queued A", deliveredDate: clock.now(),
                                           tenantHost: Self.host, accountGeneration: 1))
            #expect(watcher.lookupChannelId(forTitle: "Current B") == "103")
            #expect(watcher.isAlreadyRead(channelId: "103", title: "Current B", deliveredDate: clock.now(),
                                          tenantHost: Self.host, accountGeneration: 1))
            #expect(!watcher.isAlreadyRead(channelId: "103", title: "Current B", deliveredDate: clock.now(),
                                          tenantHost: Self.host, accountGeneration: 0))
            #expect(events.elements == [
                .roomsRead([first.receipt], tenantHost: Self.host, accountGeneration: 0),
                .roomsRead([current.receipt], tenantHost: Self.host, accountGeneration: 1, replacesDirectory: true),
            ])
        }
    }

    @Test("Only the current connection and credentials can publish queued room evidence",
          arguments: [false, true], ["unchanged", "disconnect", "lowPower", "reconnect", "partial", "credentials"])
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
                clock: clock, scheduler: scheduler, settingsStore: settings, callbackQueue: holdDelivery ? callbacks : nil,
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
                accountGenerationProvider: { _ in confirmedAccount.value }, readClockGeneration: log.captureReadClockGeneration
            ) { rooms, update, host, owner, clockGeneration, isCurrent, published in
                log.recordServerRooms(rooms, tenantHost: host, accountGeneration: owner, update: update,
                                      isCurrent: isCurrent, originatingClockGeneration: clockGeneration,
                                      published: published)
            }
            let stream = Stream()
            let thread = DoorayThreadReplyWatcher(
                logsFetcher: fetcher, settingsStore: settings, memberIdProvider: { nil }, activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock, scheduler: scheduler, callbackQueue: nil, initialLowPowerMode: false,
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
            let unreadAt = clock.now().addingTimeInterval(2)
            if partial {
                fetcher.pages.value["101"] = page(entry(6, room: "101", at: unreadAt))
            }
            fetcher.details.value = ["101": room]
            if holdDelivery {
                callbacks.suspend()
            } else {
                let barrier = RoomReadReceipt(channelId: "100", through: 0, unsequencedThrough: nil)
                log.recordServerRooms([ServerRoom(title: nil, updatedAt: clock.now(), receipt: barrier)],
                                      tenantHost: Self.host, accountGeneration: 0)
            }
            if !holdDelivery {
                #expect(entered.wait(timeout: .now() + 30) == .success)
            }

            send(.read(channelId: "101", through: 5))
            if holdDelivery {
                drain()
                #expect(!log.isAlreadyRead(channelId: "101", title: "Queued read", deliveredDate: clock.now(),
                                           tenantHost: Self.host, accountGeneration: 0))
            }
            switch transition {
            case "credentials":
                // The observed account is still the same, but its current session has not been confirmed.
                confirmedAccount.value = nil
            case "lowPower":
                thread.setLowPowerMode(true)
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
            func delivery(_ recId: Int64, at date: Date, sequence: Int64? = nil) -> DoorayNotification {
                var item = NotificationClassifier.makeNotification(
                    recId: recId, title: "Queued read", subtitle: nil, body: "Message \(recId)",
                    deliveredDate: date, isTest: false, rule: MentionRule()
                )
                item.channelId = "101"
                item.channelSeq = sequence
                item.tenantHost = Self.host
                item.roomReadAccountGeneration = 0
                return item
            }
            let unsequenced = delivery(1, at: clock.now())
            let sequenced = delivery(2, at: clock.now(), sequence: 5)
            let later = delivery(3, at: unreadAt)
            board.showBatch([unsequenced, sequenced, later])
            #expect(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) ==
                    Set(accepted ? [later.id] : [unsequenced.id, sequenced.id, later.id]))
            #expect(log.isAlreadyRead(channelId: "101", title: "Queued read", deliveredDate: clock.now(),
                                      tenantHost: Self.host, accountGeneration: 0) == accepted)
            #expect(!log.isAlreadyRead(channelId: "101", title: "Queued read", deliveredDate: unreadAt,
                                       tenantHost: Self.host, accountGeneration: 0))
            #expect(fetcher.requests.elements == (transition == "reconnect" ? ["all", "101", "all", "101"] : ["all", "101"]))

            if transition == "lowPower" || transition == "disconnect" || transition == "credentials" || partial {
                confirmedAccount.value = 0
                fetcher.directory.value = [room]
                if transition == "lowPower" {
                    thread.setLowPowerMode(false)
                    thread.flushForTesting()
                }
                send(.connected(memberId: "42"))
                drain()
                callbacks.sync {}
                if partial {
                    sync.flushForTesting()
                    drain()
                    callbacks.sync {}
                    #expect(received.elements.filter { $0.channelId == "101" }.last ==
                            RoomReadReceipt(channelId: "101", through: 5, unsequencedThrough: unreadAt.addingTimeInterval(-1)))
                    #expect(fetcher.logRequests.elements == ["101", "101"])
                } else {
                    #expect(received.elements.filter { $0.channelId == "101" }.map(\.through) == [5])
                    #expect(fetcher.logRequests.elements.isEmpty)
                }
                #expect(fetcher.requests.elements == ["all", "101", "all"])
                #expect(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) == [later.id])
                #expect(log.isAlreadyRead(channelId: "101", title: "Queued read", deliveredDate: clock.now(),
                                          tenantHost: Self.host, accountGeneration: 0))
            }
        }
    }

    @Test("Unresolved deliveries retry only within the same confirmed account")
    func unresolvedDeliveryKeepsItsAccountOnReconnect() {
        let h = Harness(sharedTitles: ["Shared": ["201", "202"]])
        let at = h.clock.now()
        let a = h.delivery(1, "Shared", "Same message", at: at)
        h.resolve(a)
        h.send(.connected)
        #expect(h.identifiedDeliveries.elements.isEmpty)
        h.send(.disconnected)

        h.accountGeneration.withLock { $0 += 1 }
        h.fetcher.pages.withLock {
            $0 = ["201": page(entry(5, room: "201", at: at, text: "Same message")), "202": page()]
        }
        h.send(.connected)
        #expect(h.identifiedDeliveries.elements.isEmpty)

        h.send(.disconnected)
        let b = h.delivery(2, "Shared", "Same message", at: at)
        h.resolve(b)
        h.send(.connected)
        #expect(h.identifiedDeliveries.elements == [b.id])
    }

    @Test("An OS delivery queued before a profile switch cannot be identified by the next profile")
    func delayedOSDeliveryKeepsItsCaptureProfile() {
        let h = Harness(sharedTitles: ["Shared": ["201", "202"]])
        let at = h.clock.now()
        let previous = h.delivery(1, "Shared", "Same message", at: at)
        h.accountGeneration.value += 1
        h.fetcher.pages.value = ["201": page(entry(5, room: "201", at: at, text: "Same message")), "202": page()]
        h.send(.connected)

        h.resolve(previous)
        #expect(h.fetcher.logRequests.elements.isEmpty)
        #expect(h.identifiedDeliveries.elements.isEmpty)

        let current = h.delivery(2, "Shared", "Same message", at: at)
        h.resolve(current)
        #expect(h.identifiedDeliveries.elements == [current.id])
        #expect(h.identified.elements.first?.roomReadAccountGeneration == current.roomReadAccountGeneration)
    }

    @Test("A queued resolution cannot identify a delivery after an account change")
    func queuedResolutionKeepsItsAccount() {
        let callbacks = DispatchQueue(label: "test.room-identification-callbacks")
        let h = Harness(sharedTitles: ["Shared": ["201", "202"]], callbackQueue: callbacks)
        let at = h.clock.now()
        h.fetcher.pages.value = ["201": page(entry(5, room: "201", at: at, text: "Same message")), "202": page()]

        h.send(.connected)
        callbacks.suspend()
        h.resolve(h.delivery(1, "Shared", "Same message", at: at))
        #expect(h.fetcher.logRequests.elements == ["201", "202"])
        h.accountGeneration.value += 1
        callbacks.resume()
        callbacks.sync {}
        #expect(h.identifiedDeliveries.elements.isEmpty)

        h.send(.connected)
        let current = h.delivery(2, "Shared", "Same message", at: at)
        h.resolve(current)
        callbacks.sync {}
        #expect(h.identifiedDeliveries.elements == [current.id])
    }

    enum Reauthorization: CaseIterable {
        case same, different, missing, revoked, sameDuringClaim, lostDuringClaim, disconnectFirst, exhausted
    }

    @Test("Queued identification keeps the original delivery, not its proof, through reauthorization",
          arguments: Reauthorization.allCases)
    func queuedIdentificationReauthorization(scenario: Reauthorization) {
        let callbacks = DispatchQueue(label: "test.room-reauthorization")
        let key = LockedBox(DispatchSpecificKey<Bool>())
        callbacks.setSpecific(key: key.value, value: true)
        let confirmed = LockedBox<UInt64?>(0)
        let changeDuringClaim = LockedBox(false)
        let h = Harness(confirmedAccount: { _ in
            let generation = confirmed.value
            if DispatchQueue.getSpecific(key: key.value) == true,
               changeDuringClaim.withLock({ armed in defer { armed = false }; return armed }) {
                confirmed.value = scenario == .sameDuringClaim ? 0 : nil
            }
            return generation
        }, sharedTitles: ["Shared": ["201", "202"]], callbackQueue: callbacks)
        h.send(.connected)
        h.advance(by: 6)
        let at = h.clock.now()
        let original = h.delivery(1, "Shared", "Original", at: at)
        let unconfirmed = h.delivery(2, "Shared", "Unconfirmed", at: at)
        let attempts = scenario == .exhausted ? 3 : 1
        if attempts > 1 {
            // Spend the first two attempts against complete pages that have no match.
            h.fetcher.pages.value = ["201": page(), "202": page()]
            h.resolve(original)
            h.send(.disconnected)
            h.send(.connected)
        }

        callbacks.suspend()
        h.fetcher.pages.value = ["201": page(entry(5, room: "201", at: at, text: "Original")), "202": page()]
        if attempts == 1 { h.resolve(original) }
        else {
            // Reconnect once more only after supplying the winning page.
            h.send(.disconnected)
            h.send(.connected)
        }
        let firstRequests = Array(repeating: ["201", "202"], count: attempts).flatMap { $0 }
        #expect(h.fetcher.logRequests.elements == firstRequests)
        let siblings = scenario == .same ? [
            h.delivery(5, "Nearby", "Sibling A", at: at), h.delivery(6, "Nearby", "Sibling B", at: at),
        ] : []
        if !siblings.isEmpty {
            h.send(.message(channelId: "203", seq: 12))
            for sibling in siblings { h.resolve(sibling) }
            #expect(h.scheduler.pendingCount == 1)
        }
        confirmed.value = nil
        h.resolve(unconfirmed)
        if scenario == .disconnectFirst { h.send(.disconnected) }
        if scenario == .lostDuringClaim { confirmed.value = 0 }
        changeDuringClaim.value = scenario == .sameDuringClaim || scenario == .lostDuringClaim
        callbacks.resume()
        callbacks.sync {}

        #expect(h.identifiedDeliveries.elements.isEmpty)
        #expect(h.fetcher.logRequests.elements == firstRequests)
        if !siblings.isEmpty {
            #expect(h.scheduler.pendingCount == 1)
            h.advance(by: 6)
            #expect(h.fetcher.logRequests.elements == firstRequests)
        }
        if scenario == .sameDuringClaim {
            // Further activity on the old socket must not rerun the preserved delivery there.
            h.send(.message(channelId: "201", seq: 5))
            callbacks.sync {}
            #expect(h.fetcher.logRequests.elements == firstRequests)
            #expect(h.identifiedDeliveries.elements.isEmpty)
        }
        h.send(.disconnected)
        h.advance(by: 10)
        #expect(h.scheduler.pendingCount == 0)
        h.fetcher.pages.value = [
            "201": page(entry(6, room: "201", at: at, text: "Unrelated")),
            "202": page(entry(8, room: "202", at: at, text: "Original"),
                        entry(9, room: "202", at: at, text: "Unconfirmed"),
                        entry(10, room: "202", at: h.clock.now(), text: "Current")),
            "203": page(entry(11, room: "203", at: at, text: "Sibling A"),
                        entry(12, room: "203", at: at, text: "Sibling B")),
        ]
        if scenario == .missing || scenario == .revoked {
            // Neither a missing session nor a rejected replacement confirms an account.
            h.sync.handle(.connected, tenantHost: scenario == .missing ? nil : Self.host)
            h.sync.flushForTesting()
            h.resolve(h.delivery(3, "Shared", "Current", at: h.clock.now()))
            callbacks.sync {}
            #expect(h.fetcher.logRequests.elements == firstRequests)
            #expect(h.identifiedDeliveries.elements.isEmpty)
            return
        }
        if scenario == .different { h.accountGeneration.value = 1 }
        confirmed.value = h.accountGeneration.value
        h.send(.connected)
        callbacks.sync {}
        let retries = scenario != .different && scenario != .exhausted
        let identified = (retries ? [original.id] : []) + siblings.map(\.id)
        let sequences: [Int64] = (retries ? [8] : []) + (siblings.isEmpty ? [] : [11, 12])
        #expect(h.fetcher.logRequests.elements == firstRequests + (retries ? ["201", "202"] : []) + (siblings.isEmpty ? [] : ["203"]))
        #expect(h.identifiedDeliveries.elements == identified)
        #expect(h.identified.elements.compactMap(\.channelSeq) == sequences)
        #expect(h.scheduler.pendingCount == 0)

        let newDelivery = h.delivery(4, "Shared", "Current", at: h.clock.now())
        h.resolve(newDelivery)
        callbacks.sync {}
        #expect(h.identifiedDeliveries.elements == identified + [newDelivery.id])
        #expect(h.identified.elements.compactMap(\.channelSeq) == sequences + [10])
    }

    @Test("Queued identification is adopted only with current room candidates",
          arguments: ["unchanged", "suspended", "refreshed", "invalidatedDuringClaim",
                      "reconnectedAmbiguous", "reconnectedUnique", "disconnected", "exhausted"])
    func queuedResolutionKeepsCurrentCandidates(state: String) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let callbacks = DispatchQueue(label: "test.room-membership-callbacks")
            let callbackKey = LockedBox(DispatchSpecificKey<Bool>())
            callbacks.setSpecific(key: callbackKey.value, value: true)
            let entered = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let shouldBlock = LockedBox(state == "invalidatedDuringClaim")
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, callbackQueue: nil, apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let h = Harness(
                beforeAccountRead: {
                    guard DispatchQueue.getSpecific(key: callbackKey.value) == true,
                          shouldBlock.withLock({ armed in defer { armed = false }; return armed }) else { return }
                    entered.signal()
                    #expect(resume.wait(timeout: .now() + 30) == .success)
                }, callbackQueue: callbacks, clock: clock, directoryWatcher: watcher,
                readClockGeneration: { watcher.captureReadClockGeneration() },
                publish: { rooms, update, generation, done in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                              update: update, originatingClockGeneration: generation, published: done)
                    watcher.syncForTesting()
                }
            )
            let at = clock.now()
            h.fetcher.directory.value = ["201", "202"].map { h.room($0, title: "Shared", seq: 5, read: 0) }
            h.fetcher.pages.value = ["201": page(entry(5, room: "201", at: at, text: "Same message")), "202": page()]
            h.send(.connected)

            let delivery = h.delivery(1, "Shared", "홍길동: Same message", at: at)
            callbacks.suspend()
            h.resolve(delivery)
            #expect(h.fetcher.logRequests.elements.isEmpty)
            h.scheduler.advance(by: 5.01, drain: h.sync.flushForTesting)
            #expect(h.fetcher.logRequests.elements == ["201", "202"])

            if state == "invalidatedDuringClaim" {
                callbacks.resume()
                #expect(entered.wait(timeout: .now() + 30) == .success)
                h.fetcher.directory.value?.append(h.room("303", title: "Shared", seq: 5, read: 0))
                h.fetcher.pages.value["303"] = page(entry(5, room: "303", at: at, text: "Same message"))
                h.fetcher.holdsDirectory.value = true
                h.send(.message(channelId: "303"))
                #expect(watcher.candidateChannelIds(forTitle: "Shared", tenantHost: Self.host).isEmpty)
                resume.signal()
                callbacks.sync {}
                #expect(h.identifiedDeliveries.elements.isEmpty)
                let release = try #require(h.fetcher.heldDirectory.value)
                release()
                h.sync.flushForTesting()
                callbacks.sync {}
                #expect(h.fetcher.logRequests.elements == ["201", "202", "201", "202", "303"])
                #expect(h.identifiedDeliveries.elements.isEmpty)
                return
            }

            switch state {
            case "suspended", "refreshed":
                h.fetcher.directory.value = [
                    h.room("202", title: "Shared", seq: 5, read: 0),
                    h.room("303", title: "Shared", seq: 5, read: 0),
                ]
                h.fetcher.pages.value["303"] = page(entry(5, room: "303", at: at, text: "Same message"))
                h.fetcher.holdsDirectory.value = state == "suspended"
                h.send(.message(channelId: "303"))
            case "reconnectedAmbiguous", "reconnectedUnique", "disconnected":
                h.send(.disconnected)
                h.fetcher.pages.value["202"] = page(entry(5, room: "202", at: at, text: "Same message"))
                if state != "reconnectedAmbiguous" { h.fetcher.pages.value["201"] = page() }
                if state != "disconnected" {
                    h.send(.connected)
                    #expect(h.fetcher.logRequests.elements == ["201", "202", "201", "202"])
                }
            case "exhausted":
                for _ in 0..<3 {
                    h.send(.disconnected)
                    h.send(.connected)
                }
            default:
                break
            }
            callbacks.resume()
            callbacks.sync {}
            h.sync.flushForTesting()

            if state == "suspended" {
                #expect(h.identified.elements.isEmpty)
                let release = try #require(h.fetcher.heldDirectory.value)
                h.fetcher.holdsDirectory.value = false
                release()
                h.sync.flushForTesting()
            }
            callbacks.sync {}
            if state == "disconnected" {
                #expect(h.identifiedDeliveries.elements.isEmpty)
                #expect(h.fetcher.logRequests.elements == ["201", "202"])
                h.send(.connected)
                callbacks.sync {}
            }
            if state == "reconnectedAmbiguous" || state == "exhausted" {
                #expect(h.identifiedDeliveries.elements.isEmpty)
                #expect(h.fetcher.logRequests.elements == (state == "exhausted"
                        ? ["201", "202", "201", "202", "201", "202"] : ["201", "202", "201", "202"]))
            } else {
                #expect(h.identifiedDeliveries.elements == [delivery.id])
                switch state {
                case "unchanged":
                    #expect(h.identified.elements.map(\.channelId) == ["201"])
                    #expect(h.fetcher.logRequests.elements == ["201", "202"])
                case "suspended", "refreshed":
                    #expect(h.identified.elements.map(\.channelId) == ["303"])
                    #expect(h.fetcher.logRequests.elements == ["201", "202", "202", "303"])
                default:
                    #expect(h.identified.elements.map(\.channelId) == ["202"])
                    #expect(h.fetcher.logRequests.elements == ["201", "202", "201", "202"])
                }
            }
        }
    }

    enum LateRoomDelivery: CaseIterable {
        case caughtUp, competingRoom, accountChanged, clockChanged, expiredEvidence, largeDirectory
    }

    @Test("A first OS delivery after reconnect checks the earlier socket sequence in fresh logs",
          arguments: LateRoomDelivery.allCases)
    func firstDeliveryAfterReconnect(scenario: LateRoomDelivery) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let notifications = NotificationCenter()
            let readClock = ReadClock(clock: clock, notificationCenter: notifications, elapsed: clock.elapsed)
            let account = LockedBox(UInt64(0))
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, readClock: readClock, callbackQueue: nil, apiHostProvider: { Self.host },
                accountScopeProvider: { _ in .init(generation: account.value) }
            )
            watcher.seedForTesting()
            let h = Harness(clock: clock, directoryWatcher: watcher, readClockGeneration: watcher.captureReadClockGeneration,
                            publish: { rooms, update, generation, done in
                watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: account.value,
                                          update: update, originatingClockGeneration: generation, published: done)
                watcher.syncForTesting()
            })
            h.fetcher.directory.value = [
                h.room("1", title: "Room 1", seq: 11, read: 10),
                h.room("2", title: "Room 2", seq: 9, read: 0),
            ]
            if scenario == .largeDirectory {
                h.fetcher.directory.value?.append(contentsOf: (3...6).map { h.room("\($0)", title: "Room \($0)", seq: 1, read: 0) })
            }
            h.send(.connected)
            clock.advance(by: 6)
            let at = clock.now()
            h.send(.message(channelId: "1", seq: 11))
            let delay: TimeInterval = scenario == .clockChanged ? 4 : scenario == .expiredEvidence ? 31 : 6
            clock.advance(by: delay)
            h.send(.disconnected)
            if scenario == .accountChanged {
                account.value = 1
                h.accountGeneration.value = 1
                watcher.readIncrementalForTesting()
            }
            if scenario == .clockChanged {
                notifications.post(name: .NSSystemClockDidChange, object: nil)
            }
            for _ in 0..<2 {
                h.send(.connected)
                h.send(.disconnected)
            }
            h.send(.connected)
            let date = scenario == .clockChanged ? clock.now() : at
            let older = entry(10, room: "1", at: date)
            h.fetcher.pages.value = ["1": page(older), "2": page()]
            let delivery = h.delivery(1, "Room 1", "홍길동: 기록", at: date)
            h.resolve(delivery)
            if scenario == .clockChanged {
                h.scheduler.advance(by: 6) { h.sync.flushForTesting() }
            }
            if scenario == .largeDirectory {
                // The reloaded title narrows the search, but the log has not reached the observed sequence.
                #expect(h.fetcher.logRequests.elements == ["1"])
                #expect(h.identifiedDeliveries.elements.isEmpty)
                return
            }
            if scenario == .expiredEvidence {
                #expect(h.fetcher.logRequests.elements == ["1"])
                #expect(h.identified.elements.compactMap(\.channelId) == ["1"])
                return
            }
            #expect(h.fetcher.logRequests.elements == ["1", "2"])
            if scenario == .accountChanged || scenario == .clockChanged {
                #expect(h.identifiedDeliveries.elements == [delivery.id])
                #expect(h.identified.elements.compactMap(\.channelSeq) == [10])
                return
            }

            #expect(h.identifiedDeliveries.elements.isEmpty)
            h.send(.disconnected)
            h.send(.connected)
            #expect(h.fetcher.logRequests.elements == ["1", "2", "1", "2"])
            #expect(h.identifiedDeliveries.elements.isEmpty)

            h.fetcher.pages.value["1"] = page(entry(11, room: "1", at: date), older)
            if scenario == .competingRoom {
                h.fetcher.pages.value["2"] = page(entry(9, room: "2", at: date))
            }
            h.send(.disconnected)
            h.send(.connected)
            #expect(h.fetcher.logRequests.elements == ["1", "2", "1", "2", "1", "2"])
            // The room list loaded since the delivery names Room 1 only, whatever Room 2 holds.
            #expect(h.identifiedDeliveries.elements == [delivery.id])
            #expect(h.identified.elements.compactMap(\.channelSeq) == [11])
        }
    }

    enum QueuedDisconnect: CaseIterable {
        case beforeWindowEnd, beforeWindowEndSmallDirectory, afterWindowEnd, afterWindowEndWithQueuedMatch
    }

    @Test("Disconnect preserves only complete observation windows, and an incomplete one relies on the reloaded title",
          arguments: QueuedDisconnect.allCases)
    func disconnectUsesObservedWindowEnd(scenario: QueuedDisconnect) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let entered = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let shouldBlock = LockedBox(false)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, callbackQueue: nil, apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let h = Harness(beforeAccountRead: {
                guard shouldBlock.withLock({ armed in defer { armed = false }; return armed }) else { return }
                entered.signal()
                #expect(resume.wait(timeout: .now() + 30) == .success)
            }, clock: clock, directoryWatcher: watcher, readClockGeneration: { watcher.captureReadClockGeneration() },
               publish: { rooms, update, generation, done in
                   watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                             update: update, originatingClockGeneration: generation, published: done)
                   watcher.syncForTesting()
               }
            )
            let small = scenario == .beforeWindowEndSmallDirectory
            h.fetcher.directory.value = (1...(small ? 2 : 6)).map {
                h.room("\($0)", title: "Room \($0)", seq: 5, read: 0)
            }
            h.send(.connected)
            clock.advance(by: 6)
            let at = clock.now()
            h.fetcher.pages.value = [
                "1": page(entry(5, room: "1", at: at)),
                "2": scenario == .afterWindowEnd ? page() : page(entry(5, room: "2", at: at.addingTimeInterval(4.5))),
            ]
            let delivery = h.delivery(1, "Room 1", "홍길동: 기록", at: at)
            h.send(.message(channelId: "1", seq: 5))
            h.resolve(delivery)
            #expect(h.fetcher.logRequests.elements.isEmpty)

            func enqueue(_ signal: RoomSyncSignal) {
                h.sync.handle(signal, tenantHost: Self.host, connectedAccountGeneration: h.accountGeneration.value)
            }

            clock.advance(by: 4)
            shouldBlock.value = true
            enqueue(.read(channelId: "1", through: 5))
            #expect(entered.wait(timeout: .now() + 30) == .success)
            if scenario == .afterWindowEndWithQueuedMatch {
                clock.advance(by: 0.5)
                enqueue(.message(channelId: "2", seq: 5))
            }
            if scenario == .afterWindowEnd || scenario == .afterWindowEndWithQueuedMatch {
                clock.advance(by: 1.5)
            }
            enqueue(.disconnected)
            clock.advance(by: 2)
            enqueue(.connected)
            resume.signal()
            h.sync.flushForTesting()

            let expectedRequests: [String] = switch scenario {
            case .beforeWindowEnd, .afterWindowEnd: ["1"]
            case .beforeWindowEndSmallDirectory, .afterWindowEndWithQueuedMatch: ["1", "2"]
            }
            #expect(h.fetcher.logRequests.elements == expectedRequests)
            // The same words in Room 2 do not matter: the reloaded list gives the title to Room 1.
            #expect(h.identified.elements.compactMap(\.channelId) == ["1"])
        }
    }

    enum IdentificationClockBoundary: CaseIterable {
        case systemEvent, sampledRollback, smallDirectory, heldLog, heldCallback
    }

    @Test("Room identification retires pre-correction evidence and resumes on the same connection",
          arguments: IdentificationClockBoundary.allCases)
    func roomIdentificationAcrossClockBoundary(scenario: IdentificationClockBoundary) throws {
        final class Stream: ThreadEventStreaming, @unchecked Sendable {
            let receiver = LockedBox<(@Sendable (ThreadSocketEvent) -> Void)?>(nil)
            func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { receiver.value = receive }
            func stop() { receiver.value = nil }
        }
        try withTempDirectory { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let notifications = NotificationCenter()
            let readClock = ReadClock(clock: clock, notificationCenter: notifications, elapsed: clock.elapsed)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, readClock: readClock, callbackQueue: nil, apiHostProvider: { Self.host },
                accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let callbacks = DispatchQueue(label: "Clock boundary room identification")
            let h = Harness(
                callbackQueue: scenario == .heldCallback ? callbacks : nil, clock: clock, scheduler: scheduler,
                directoryWatcher: watcher, readClockGeneration: watcher.captureReadClockGeneration,
                publish: { rooms, update, generation, done in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                              update: update, originatingClockGeneration: generation, published: done)
                    watcher.syncForTesting()
                }
            )
            let small = scenario == .smallDirectory
            h.fetcher.directory.value = (1...(small ? 5 : 6)).map {
                h.room("\($0)", title: "Room \($0)", seq: 9, read: 0)
            }
            let stream = Stream()
            let threads = DoorayThreadReplyWatcher(
                logsFetcher: h.fetcher, settingsStore: InMemorySettingsStore(initial: SettingsSnapshot()),
                memberIdProvider: { nil }, activeChannelIdProvider: { nil }, clock: clock, monotonicClock: clock,
                readClock: readClock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil, initialLowPowerMode: false,
                eventStream: stream, apiHostProvider: { Self.host }
            )
            threads.onRoomSyncSignal = { signal, host, member in
                h.sync.handle(signal, tenantHost: host,
                              connectedAccountGeneration: member == "7" ? h.accountGeneration.value : nil)
            }
            threads.start()
            threads.flushForTesting()
            defer { threads.stop() }
            func send(_ event: ThreadSocketEvent) {
                stream.receiver.value?(event)
                threads.flushForTesting()
                h.sync.flushForTesting()
            }
            send(.connected(memberId: "7"))
            clock.advance(by: 10)
            let oldDate = clock.now()
            h.fetcher.pages.value = [
                "1": page(entry(9, room: "1", at: oldDate)),
                "2": page(), "3": page(), "4": page(), "5": page(),
            ]
            if scenario == .heldLog { h.fetcher.heldLogRoom.value = "1" }
            if scenario == .heldCallback { callbacks.suspend() }
            var callbacksSuspended = scenario == .heldCallback
            defer { if callbacksSuspended { callbacks.resume() } }
            send(.message(channelId: "1", seq: 9))
            if scenario == .heldLog {
                // The stale first page must not start a request for the next candidate.
                send(.message(channelId: "2", seq: nil))
            }
            let old = h.delivery(1, "Room 1", "홍길동: 기록", at: oldDate)
            h.resolve(old)
            if scenario == .heldLog || scenario == .heldCallback {
                scheduler.advance(by: 6, drain: h.sync.flushForTesting)
                #expect(h.fetcher.logRequests.elements == ["1"])
            } else {
                #expect(scheduler.pendingCount == 1)
                #expect(h.fetcher.logRequests.elements.isEmpty)
            }

            switch scenario {
            case .systemEvent, .sampledRollback, .smallDirectory:
                clock.advance(by: -3_600)
            case .heldLog, .heldCallback:
                // A new delivery can overlap old socket dates. In the held-log
                // case the old sequence and the extra candidate both overlap it.
                clock.advance(by: scenario == .heldLog ? -8 : -1)
            }
            let boundary = clock.now()
            if scenario == .sampledRollback {
                _ = watcher.captureReadClockGeneration()
            } else {
                notifications.post(name: .NSSystemClockDidChange, object: nil)
            }

            let freshDate = boundary.addingTimeInterval(small ? 1 : 6)
            clock.set(freshDate)
            if callbacksSuspended {
                // No fresh signal has reached the synchronizer; the delivery
                // callback itself must notice the change before it claims.
                callbacks.resume()
                callbacksSuspended = false
                callbacks.sync {}
                #expect(h.identifiedDeliveries.elements.isEmpty)
            }
            let earlyDate = boundary.addingTimeInterval(1)
            if !small {
                // No listed title can make up for the missing activity.
                let incomplete = h.delivery(2, "Unlisted room", "홍길동: 너무 이른 알림", at: earlyDate)
                send(.message(channelId: "1", seq: 1))
                h.resolve(incomplete)
            }
            let fresh = h.delivery(3, "Room 1", "홍길동: 새 기록", at: freshDate)
            h.fetcher.pages.withLock {
                $0["1"] = page(
                    entry(2, room: "1", at: freshDate, text: "새 기록"),
                    entry(1, room: "1", at: earlyDate, text: "너무 이른 알림")
                )
            }
            // Leave the old log response held while starting fresh work.
            let oldLog = h.fetcher.heldLog.value
            h.fetcher.heldLogRoom.value = nil
            if !small { send(.message(channelId: "1", seq: 2)) }
            h.resolve(fresh)
            #expect(scheduler.pendingCount == 1)
            scheduler.advance(by: 6, drain: h.sync.flushForTesting)

            oldLog?()
            h.sync.flushForTesting()
            callbacks.sync {}
            #expect(h.identifiedDeliveries.elements == [fresh.id])
            #expect(h.identified.elements.compactMap(\.channelSeq) == [2])
            #expect(h.fetcher.requests.elements == ["all"])
            let priorRequests = (scenario == .heldLog || scenario == .heldCallback) ? ["1"] : []
            #expect(h.fetcher.logRequests.elements == priorRequests + (small ? ["1", "2", "3", "4", "5"] : ["1"]))
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test("Reconnecting after delivery-queue validation still invalidates the old proof")
    func reconnectDuringResolutionDelivery() {
        let callbacks = DispatchQueue(label: "test.room-validation-callback")
        let callbackKey = LockedBox(DispatchSpecificKey<Bool>())
        callbacks.setSpecific(key: callbackKey.value, value: true)
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let first = LockedBox(true)
        let h = Harness(beforeAccountRead: {
            guard DispatchQueue.getSpecific(key: callbackKey.value) == true,
                  first.withLock({ first in defer { first = false }; return first }) else { return }
            entered.signal()
            #expect(resume.wait(timeout: .now() + 30) == .success)
        }, sharedTitles: ["Shared": ["201", "202"]], callbackQueue: callbacks)
        let at = h.clock.now()
        h.fetcher.pages.value = ["201": page(entry(5, room: "201", at: at, text: "Same message")), "202": page()]
        h.send(.connected)
        let delivery = h.delivery(1, "Shared", "Same message", at: at)
        h.resolve(delivery)
        #expect(entered.wait(timeout: .now() + 30) == .success)

        h.send(.disconnected)
        h.fetcher.pages.value = ["201": page(), "202": page(entry(5, room: "202", at: at, text: "Same message"))]
        h.send(.connected)
        #expect(h.fetcher.logRequests.elements == ["201", "202", "201", "202"])
        resume.signal()
        callbacks.sync {}

        #expect(h.identifiedDeliveries.elements == [delivery.id])
        #expect(h.identified.elements.map(\.channelId) == ["202"])
    }

    @Test("A log error arriving from a disconnected socket cannot affect the new lookup")
    func lateIdentificationLogErrorDoesNotAffectReconnect() throws {
        let h = Harness(sharedTitles: ["Shared": ["201", "202"]])
        let at = h.clock.now()
        let delivery = h.delivery(1, "Shared", "Same message", at: at)
        h.fetcher.heldLogRoom.value = "201"
        h.send(.connected)
        h.resolve(delivery)
        let releaseOldError = try #require(h.fetcher.heldLog.value)
        #expect(h.fetcher.logRequests.elements == ["201"])

        h.send(.disconnected)
        h.fetcher.heldLogRoom.value = nil
        h.fetcher.pages.value = ["201": page(), "202": page(entry(5, room: "202", at: at, text: "Same message"))]
        h.send(.connected)
        releaseOldError()
        h.sync.flushForTesting()

        #expect(h.identifiedDeliveries.elements == [delivery.id])
        #expect(h.identified.elements.map(\.channelId) == ["202"])
        #expect(h.fetcher.logRequests.elements == ["201", "201", "202"])
        #expect(!h.logger.messages.contains { $0.contains("event=roomUnidentified") })
    }

    @Test("Queued identification still requires activity in the winning room after the directory grows",
          arguments: ["small", "grownWithoutWinnerActivity", "grownWithWinnerActivity"])
    func queuedResolutionRequiresCurrentSocketProof(state: String) throws {
        try withTempDirectory { dir in
            let clock = FakeClock()
            let callbacks = DispatchQueue(label: "test.room-socket-proof-callbacks")
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, callbackQueue: nil, apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let h = Harness(
                callbackQueue: callbacks, clock: clock, directoryWatcher: watcher,
                publish: { rooms, update, generation, done in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                              update: update, originatingClockGeneration: generation, published: done)
                    watcher.syncForTesting()
                }
            )
            let otherRooms = ["202", "203", "204", "205"]
            let candidates = ["201"] + otherRooms
            h.fetcher.directory.value = [h.room("201", title: "Shared", seq: 5, read: 0)]
                + otherRooms.map { h.room($0, title: "Other \($0)", seq: 5, read: 0) }
            h.send(.connected)
            h.scheduler.advance(by: 6, drain: h.sync.flushForTesting)
            let at = clock.now()
            h.fetcher.pages.value = Dictionary(uniqueKeysWithValues: candidates.map { ($0, page()) })
            h.fetcher.pages.value["201"] = page(entry(5, room: "201", at: at, text: "Same message"))

            let delivery = h.delivery(1, "Shared", "홍길동: Same message", at: at)
            callbacks.suspend()
            h.resolve(delivery)
            for room in otherRooms { h.send(.message(channelId: room)) }
            if state == "grownWithWinnerActivity" { h.send(.message(channelId: "201", seq: 5)) }
            h.scheduler.advance(by: 5.01, drain: h.sync.flushForTesting)
            #expect(h.fetcher.logRequests.elements == candidates)

            if state != "small" {
                // This message falls outside the matching window so the candidate set is unchanged.
                let addedRoom = h.room("206", title: "Unrelated", seq: 5, read: 0)
                h.fetcher.directory.withLock { $0?.append(addedRoom) }
                h.send(.message(channelId: "206"))
                #expect(h.completeLists.elements == [true, true])
            }
            callbacks.resume()
            callbacks.sync {}
            h.sync.flushForTesting()
            callbacks.sync {}

            if state == "grownWithoutWinnerActivity" {
                #expect(h.identifiedDeliveries.elements.isEmpty)
            } else {
                #expect(h.identifiedDeliveries.elements == [delivery.id])
                #expect(h.identified.elements.map(\.channelId) == ["201"])
                #expect(h.fetcher.logRequests.elements == candidates)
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
            scheduler: FakeScheduler(clock: clock), callbackQueue: nil, initialLowPowerMode: false,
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
            DoorayRoomSummary(channelId: "102", isDirect: true, opponentId: "901", seq: 4, readSeq: 4, unreadCount: 0, updatedAt: date),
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

    @Test("HTTP logs must rule out a competing match before assigning the room",
          arguments: ["missing timestamp", "false timestamp", "true timestamp", "same body", "different body"])
    func decodedLogUniqueness(evidence: String) async throws {
        let h = Harness(sharedTitles: ["홍길동": ["201", "202"]])
        let at = h.clock.now()
        let ms = Int64(at.timeIntervalSince1970 * 1000)
        let match = #"{"seq":8,"sentAt":\#(ms),"senderName":"홍길동","text":"확인했습니다"}"#
        let separate = #"{"seq":8,"sentAt":\#(ms),"senderName":"홍길동","text":"다른 말"}"#
        let competing = switch evidence {
        case "missing timestamp": #"{"seq":8,"senderName":"홍길동","text":"확인했습니다"}"#
        case "false timestamp": #"{"seq":8,"sentAt":false,"senderName":"홍길동","text":"확인했습니다"}"#
        case "true timestamp": #"{"seq":8,"sentAt":true,"senderName":"홍길동","text":"확인했습니다"}"#
        case "same body": match
        default: separate
        }
        h.fetcher.pages.value = try await decodedLogPages(["201": [match], "202": [competing]])
        h.send(.connected)

        let delivery = h.delivery(1, "홍길동", "확인했습니다", at: at)
        h.resolve(delivery)
        #expect(h.fetcher.logRequests.elements == ["201", "202"])
        #expect(h.identifiedDeliveries.elements == (evidence == "different body" ? [delivery.id] : []))
        #expect(h.identified.elements.compactMap(\.channelId) == (evidence == "different body" ? ["201"] : []))
    }

    enum ResponseRoom: CaseIterable {
        case omitted, matching, wrong, null, number

        var field: String {
            switch self {
            case .omitted: ""
            case .matching: #","channelId":"201""#
            case .wrong: #","channelId":"202""#
            case .null: #","channelId":null"#
            case .number: #","channelId":201"#
            }
        }

        var isValid: Bool { self == .omitted || self == .matching }
    }

    @Test("A contradictory log row can neither identify a room nor rule out a competing room",
          arguments: ResponseRoom.allCases, [false, true])
    func decodedLogResponseRoom(room: ResponseRoom, targetInOtherRoom: Bool) async throws {
        let h = Harness(sharedTitles: ["홍길동": ["201", "202"]])
        let at = h.clock.now()
        let ms = Int64(at.timeIntervalSince1970 * 1000)
        let target = "확인했습니다"
        let separate = "다른 말"
        let checkedBody = targetInOtherRoom ? separate : target
        let otherBody = targetInOtherRoom ? target : separate
        let checked = #"{"seq":8,"sentAt":\#(ms),"senderName":"홍길동","text":"\#(checkedBody)"\#(room.field)}"#
        let other = #"{"seq":8,"sentAt":\#(ms),"senderName":"홍길동","text":"\#(otherBody)"}"#
        h.fetcher.pages.value = try await decodedLogPages(["201": [checked], "202": [other]])
        h.send(.connected)

        let delivery = h.delivery(1, "홍길동", target, at: at)
        h.resolve(delivery)
        #expect(h.fetcher.logRequests.elements == ["201", "202"])
        let expectedRoom = targetInOtherRoom ? "202" : "201"
        #expect(h.identifiedDeliveries.elements == (room.isValid ? [delivery.id] : []))
        #expect(h.identified.elements.compactMap(\.channelId) == (room.isValid ? [expectedRoom] : []))
    }

    enum LogProof: CaseIterable {
        case twoPhotos, twoPhotosAndCompetingRoom, namedPhoto, captionedPhoto, duplicatePhotoCaption, competingPhotoCaption,
             duplicateText, complete, truncated, missing, missingWithCoverage, null, string, number
    }

    @Test("Decoded logs only route and auto-read a delivery with sufficient evidence", arguments: LogProof.allCases)
    func decodedLogProofControlsActivationAndReads(proof: LogProof) async throws {
        final class LinkResolver: DeepLinkResolverPort, @unchecked Sendable {
            var apiHost: String? { RoomReadSynchronizerTests.host }
            func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
                channelId.flatMap { URL(string: "dooray-messenger-pubo://\(RoomReadSynchronizerTests.host)/messenger/channel/\($0)") }
            }
        }

        try await withTempDirectoryAsync { dir in
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let at = clock.now()
            let ms = Int64(at.timeIntervalSince1970 * 1000)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: dir.appendingPathComponent("log.log").path,
                clock: clock, scheduler: scheduler, callbackQueue: nil,
                apiHostProvider: { Self.host }, accountScopeProvider: { _ in .init(generation: 0) }
            )
            watcher.seedForTesting()
            let h = Harness(
                clock: clock, scheduler: scheduler, directoryWatcher: watcher,
                readClockGeneration: watcher.captureReadClockGeneration,
                publish: { rooms, update, generation, published in
                    watcher.recordServerRooms(rooms, tenantHost: Self.host, accountGeneration: 0,
                                              update: update, originatingClockGeneration: generation, published: published)
                    watcher.syncForTesting()
                }
            )
            h.fetcher.directory.value = ["201", "202"].map { h.room($0, title: "Ops", seq: 9, read: 0) }
            let links = LinkResolver()
            let board = BoardEngine(
                clock: h.clock, calendar: SystemCalendar(), settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(
                    displayMode: .dedicatedBoard, useDeepLinkOnCardClick: true
                )), scheduler: h.scheduler, deepLinkResolver: links, readSyncWatcher: watcher
            )
            let enrichment = LockedArray<BoardEffect>()
            h.sync.onResolved = { message, id in
                enrichment.append(contentsOf: board.correlateReply(message, with: id).filter {
                    if case .requestAttachmentEnrichment = $0 { return true }
                    return false
                })
            }

            let captioned = proof == .captionedPhoto || proof == .duplicatePhotoCaption || proof == .competingPhotoCaption
            let photos = captioned || proof == .twoPhotos || proof == .twoPhotosAndCompetingRoom || proof == .namedPhoto
            let caption = "검토했습니다"
            let body = captioned || !photos ? caption : (proof == .namedPhoto ? "[사진] a.png" : "[사진]")
            func row(_ seq: Int, _ body: String, file: String? = nil) -> String {
                let fields = file.map { #","file":{"id":"\#(seq + 80)","fileName":"\#($0)","mimeType":"image/png"}"# } ?? ""
                return #"{"seq":\#(seq),"sentAt":\#(ms + Int64(seq - 8) * 1000),"senderName":"홍길동","text":"\#(body)"\#(fields)}"#
            }
            let roomRows = photos ? [
                row(8, captioned ? caption : "", file: "a.png"),
                row(9, captioned ? (proof == .duplicatePhotoCaption ? caption : "다른 사진 설명") : "", file: "b.png"),
            ] : [row(8, body), row(9, proof == .duplicateText ? body : "다음 메시지")]
            let paging: String = switch proof {
            case .missing, .missingWithCoverage: ""
            case .null: #","hasPrev":null"#
            case .string: #","hasPrev":"false""#
            case .number: #","hasPrev":0"#
            case .truncated: #","hasPrev":true"#
            default: #","hasPrev":false"#
            }
            let competingRows: [String] = switch proof {
            case .twoPhotosAndCompetingRoom: [row(9, "", file: "c.png")]
            case .competingPhotoCaption: [row(9, caption, file: "c.png")]
            case .missingWithCoverage: [row(1, body), row(9, "다른 메시지")]
            default: [row(9, "다른 메시지")]
            }
            h.fetcher.pages.value = try await decodedLogPages(
                ["201": roomRows, "202": competingRows], pagination: ["202": paging]
            )
            let delivery = h.delivery(1, "Ops", "홍길동: \(body)", at: at)
            var thread = h.delivery(2, "Replies", "A confirmed thread reply", at: at)
            thread.channelId = "301"
            thread.channelSeq = 5
            thread.thread = ThreadIdentity(channelId: "301", parentRoom: "Another room", topic: "Replies")
            func card(for id: UUID) -> ChannelCard? {
                board.snapshot.cards.first { $0.messages.contains { $0.id == id } }
            }

            h.send(.connected)
            _ = board.showBatch([delivery, thread], bypassFilter: true)
            var resident = h.delivery(3, "Ops", "홍길동: 기존 메시지", at: at.addingTimeInterval(-1))
            resident.channelId = "201"
            resident.channelSeq = 7
            if captioned {
                _ = board.showBatch([resident], bypassFilter: true)
                #expect(card(for: delivery.id)?.id != card(for: resident.id)?.id)
            }
            h.resolve(delivery)
            scheduler.advance(by: 5.01, drain: h.sync.flushForTesting)
            #expect(h.fetcher.logRequests.elements == ["201", "202"])

            let expectedSequence: Int64? = switch proof {
            case .namedPhoto, .captionedPhoto, .complete, .missingWithCoverage: 8
            case .duplicateText: 9
            default: nil
            }
            let current = try #require(card(for: delivery.id))
            let message = try #require(current.messages.first { $0.id == delivery.id })
            #expect(current.channelId == (expectedSequence == nil ? nil : "201"))
            #expect(message.channelSeq == expectedSequence)
            if captioned {
                #expect((current.id == card(for: resident.id)?.id) == (expectedSequence != nil))
                #expect(message.cleanBody == caption && message.deliveredDate == delivery.deliveredDate)
                #expect(!message.isThread)
            }
            if proof == .namedPhoto || proof == .captionedPhoto {
                #expect(enrichment.elements.count == 1)
                if case .requestAttachmentEnrichment(let upload, let room)? = enrichment.elements.first {
                    #expect(room == "201" && upload.channelSeq == 8)
                    #expect(upload.id == delivery.id && upload.deliveredDate == delivery.deliveredDate)
                    let logs = try #require(JSONSerialization.jsonObject(
                        with: Data("[\(roomRows.joined(separator: ","))]".utf8)
                    ) as? [[String: Any]])
                    #expect(MediaPreview.path(in: logs, for: upload, channelId: room) == "/messenger/v2/api/channel/201/file/88")
                    if proof == .captionedPhoto {
                        var unsequenced = upload
                        unsequenced.channelSeq = nil
                        #expect(MediaPreview.path(in: logs, for: unsequenced, channelId: room) == nil)
                    }
                }
            } else {
                #expect(enrichment.elements.isEmpty)
            }
            let link = try #require(links.buildChannelURL(channelId: "201", memberId: nil))
            let activation: ActivationAction = expectedSequence == nil ? .activateMessenger : .openDeepLink(link)
            #expect(board.activateCard(cardId: current.id).contains(.executeActivation(activation)))

            let threadCard = try #require(card(for: thread.id))
            let threadLink = try #require(links.buildChannelURL(channelId: "301", memberId: nil))
            #expect(board.activateCard(cardId: threadCard.id).contains(.executeActivation(.openDeepLink(threadLink))))
            board.markThreadRead(channelId: "301", through: 5, tenantHost: Self.host, accountGeneration: 0)
            #expect(card(for: thread.id) == nil)

            h.fetcher.details.value["201"] = h.room("201", seq: 9, read: 8)
            h.send(.read(channelId: "201", through: 8))
            let partial = try #require(h.applied.elements.last?.receipt)
            #expect(partial.channelId == "201" && partial.through == 8)
            board.markRoomsRead([partial], tenantHost: Self.host, accountGeneration: 0)
            #expect((card(for: delivery.id) == nil) == (expectedSequence == 8))

            h.fetcher.details.value["201"] = h.room("201", seq: 9, read: 9)
            h.send(.read(channelId: "201", through: 9))
            let full = try #require(h.applied.elements.last?.receipt)
            #expect(full.channelId == "201" && full.through == 9)
            board.markRoomsRead([full], tenantHost: Self.host, accountGeneration: 0)
            if expectedSequence == nil {
                let unresolved = try #require(card(for: delivery.id))
                _ = board.dismissCard(cardId: unresolved.id)
                #expect(card(for: delivery.id) == nil)
                _ = board.replayNotification(id: delivery.id)
                let recalled = try #require(card(for: delivery.id))
                #expect(recalled.channelId == nil)
                #expect(board.activateCard(cardId: recalled.id).contains(.executeActivation(.activateMessenger)))
            } else {
                #expect(card(for: delivery.id) == nil)
            }
        }
    }

    @Test("HTTP logs without a proven first unread timestamp still publish the read sequence",
          arguments: [false, true], ["false", "true", "0", nil] as [String?])
    func decodedLogUnreadCutoff(complete: Bool, hasPrev: String?) async throws {
        let h = Harness()
        let unreadAt = h.clock.now().addingTimeInterval(-15)
        let ms = Int64(unreadAt.timeIntervalSince1970 * 1000)
        let head = complete
            ? #"{"seq":9,"sentAt":\#(ms),"text":"첫 미읽음"}"#
            : #"{"seq":9,"text":"첫 미읽음"}"#
        let next = #"{"seq":10,"sentAt":\#(ms + 10_000),"text":"둘째 미읽음"}"#
        let paging = hasPrev.map { #","hasPrev":\#($0)"# } ?? ""
        h.fetcher.pages.value = try await decodedLogPages(["101": [head, next]], pagination: ["101": paging])
        h.send(.connected)
        h.fetcher.details.value["101"] = h.room("101", seq: 10, read: 8)
        h.send(.read(channelId: "101", through: 8))

        #expect(h.fetcher.logRequests.elements == ["101"])
        let cutoff = complete && hasPrev == "false" ? unreadAt.addingTimeInterval(-1) : nil
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 8, unsequencedThrough: cutoff),
        ])
    }

    @Test("A Boolean send time on either side of the read cursor permits only a sequence receipt",
          arguments: [false, true], ["false", "true", nil] as [String?])
    func decodedLogUnreadCutoffRejectsBooleanTime(isReadRow: Bool, wireTime: String?) async throws {
        let h = Harness()
        let unreadAt = h.clock.now().addingTimeInterval(-15)
        let ms = Int64(unreadAt.timeIntervalSince1970 * 1000)
        let readTime = (isReadRow ? wireTime : nil) ?? String(ms - 10_000)
        let unreadTime = (isReadRow ? nil : wireTime) ?? String(ms)
        let read = #"{"seq":8,"sentAt":\#(readTime),"text":"Read fixture"}"#
        let unread = #"{"seq":9,"sentAt":\#(unreadTime),"text":"Unread fixture"}"#
        h.fetcher.pages.value = try await decodedLogPages(["101": [read, unread]])
        h.send(.connected)
        h.fetcher.details.value["101"] = h.room("101", seq: 9, read: 8)
        h.send(.read(channelId: "101", through: 8))

        #expect(h.fetcher.logRequests.elements == ["101"])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 8,
                            unsequencedThrough: wireTime == nil ? unreadAt.addingTimeInterval(-1) : nil),
        ])
    }

    @Test("HTTP logs with an unknown message sequence cannot establish the first unread time",
          arguments: [nil, "null", "true", "0", "-1", "6.5", #""unknown""#, #""6""#] as [String?])
    func decodedLogUnreadCutoffWithUnknownSequence(wireSequence: String?) async throws {
        let h = Harness()
        let unreadAt = h.clock.now().addingTimeInterval(-15)
        let ms = Int64(unreadAt.timeIntervalSince1970 * 1000)
        let prefix = #"{"id":"501","seq":5,"sentAt":\#(ms - 10_000),"text":"읽은 메시지"}"#
        let field = wireSequence.map { #""seq":\#($0),"# } ?? ""
        let head = #"{\#(field)"id":"502","sentAt":\#(ms),"text":"첫 미읽음"}"#
        let next = #"{"id":"503","seq":7,"sentAt":\#(ms + 10_000),"text":"둘째 미읽음"}"#
        let pages = try await decodedLogPages(["101": [prefix, head, next]])
        let decoded = try #require(pages["101"])
        #expect(decoded.entries.map(\.id) == ["501", "502", "503"])
        #expect(decoded.entries.map(\.text) == ["읽은 메시지", "첫 미읽음", "둘째 미읽음"])
        h.fetcher.pages.value = pages
        h.send(.connected)
        h.fetcher.details.value["101"] = h.room("101", seq: 7, read: 5)
        h.send(.read(channelId: "101", through: 5))

        let cutoff = wireSequence == #""6""# ? unreadAt.addingTimeInterval(-1) : nil
        #expect(h.fetcher.logRequests.elements == ["101"])
        #expect(h.applied.elements.map(\.receipt) == [
            RoomReadReceipt(channelId: "101", through: 5, unsequencedThrough: cutoff),
        ])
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
            let heldPublish = LockedBox<(@Sendable (RoomReadPublication) -> Void)?>(nil)
            let h = Harness(publish: { _, _, _, done in
                if holdPublish.value { heldPublish.withLock { $0 = done } }
                else { done(.accepted) }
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
            publish(.accepted)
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
                h.send(.read(channelId: "101", through: 5))
                h.fetcher.directory.withLock { $0 = nil }
                h.scheduler.advance(by: 60) { h.sync.flushForTesting() }
            }
            let before = previouslyLoaded ? ["all", "101", "all"] : ["all"]
            try #require(h.fetcher.requests.elements == before)
            try #require(h.logger.messages.last?.contains("event=directoryFailed") == true)
            let count = h.applied.elements.count
            h.fetcher.details.withLock { $0 = ["101": h.room("101", title: "Test room", seq: 6, read: 6)] }
            h.send(.read(channelId: "101", through: 6))
            let receipts = h.applied.elements.dropFirst(count).map(\.receipt)
            #expect(h.fetcher.requests.elements == before + (previouslyLoaded ? ["101"] : []))
            #expect(receipts == (previouslyLoaded ? [RoomReadReceipt(channelId: "101", through: 6, unsequencedThrough: h.clock.now())] : []))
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
