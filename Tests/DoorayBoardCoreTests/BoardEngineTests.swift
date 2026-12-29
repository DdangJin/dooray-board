@testable import DoorayBoardCore
import Foundation
import Testing

private struct StubDeepLinkResolver: DeepLinkResolverPort {
    let apiHost: String?

    init(apiHost: String? = "example.dooray.com") {
        self.apiHost = apiHost
    }

    func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        DeepLinkValidator.buildChannelURL(domain: apiHost, channelId: channelId, memberId: memberId)
    }
}

private final class SwitchingDeepLinkResolver: @unchecked Sendable, DeepLinkResolverPort {
    var apiHost: String? = "alpha.example"
    var nextURLHost: String?

    func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        DeepLinkValidator.buildChannelURL(domain: nextURLHost ?? apiHost, channelId: channelId, memberId: memberId)
    }
}

private final class StubWorkspace: @unchecked Sendable, WorkspacePort {
    var isRunning = true
    var motionInput = AccessibilityMotionInput()

    func isDoorayMessengerRunning() -> Bool { isRunning }
    func activateDoorayMessenger() -> Bool { true }
    func openURL(_ url: URL) -> Bool { true }
    func accessibilityMotionInput() -> AccessibilityMotionInput { motionInput }
    func playHighPrioritySound() {}
}

private final class StubReadSyncWatcher: ReadSyncWatcherPort {
    var activeChannelId: String?
    var onEvent: (@Sendable (ReadSyncEvent) -> Void)?
    var titleToChannelId: [String: String] = [:]
    var ambiguousTitles: Set<String> = []
    var ownsTitleMappingCache = false
    var accountGeneration: UInt64?
    var alreadyReadHandler: ((String?, String, Date) -> Bool)?

    func start() {}
    func stop() {}
    func setDisplaySleeping(_ sleeping: Bool) {}
    func setLowPowerMode(_ enabled: Bool) {}
    func lookupChannelId(forTitle title: String) -> String? {
        ChannelTitleMatcher.lookupChannelId(forTitle: title, in: titleToChannelId)
    }
    func isTitleMappingAmbiguous(_ title: String) -> Bool {
        ambiguousTitles.contains(title)
    }
    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        tenantHost == nil || accountGeneration == self.accountGeneration
    }
    func isAlreadyRead(channelId: String?, title: String, deliveredDate: Date, tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        alreadyReadHandler?(channelId, title, deliveredDate) ?? false
    }
    func recordSimulatedRead(channelId: String?) -> SimulatedChannelRead? { nil }
    func captureReadClockGeneration() -> UInt64 { 0 }
}

@Suite("BoardEngine State Machine")
struct BoardEngineTests {
    @Test("Server room reads retire only deliveries proven read")
    func roomsReadRetiresOnlyProvenDeliveries() {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.titleToChannelId = ["배포 알림": "101", "운영": "102"]
        watcher.ambiguousTitles = ["홍길동"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll), readSyncWatcher: watcher)
        let start = h.clock.now()
        func item(_ n: Int64, _ title: String, channelId: String? = nil, seq: Int64? = nil) -> DoorayNotification {
            var item = DoorayNotification(
                recId: n, title: title, subtitle: nil, body: "기록 \(n)", priority: .group,
                deliveredDate: start.addingTimeInterval(TimeInterval(n)), isTest: false, channelId: channelId, channelSeq: seq
            )
            item.roomReadAccountGeneration = 0
            return item
        }
        for next in [
            item(1, "배포 알림", channelId: "101"), item(2, "운영", channelId: "102"), item(3, "홍길동"),
            item(4, "검증", channelId: "103", seq: 5), item(5, "검증", channelId: "103", seq: 6),
            item(6, "배포 알림", channelId: "101"), item(7, "배포 알림"),
        ] { h.engine.show(next) }
        func visible() -> Set<String> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.body)) }
        let before = visible()

        h.engine.markRoomsRead([
            RoomReadReceipt(channelId: "101", through: 9, unsequencedThrough: start.addingTimeInterval(5)),
            // Sequence evidence alone cannot retire an OS delivery without one.
            RoomReadReceipt(channelId: "102", through: 9, unsequencedThrough: nil),
            RoomReadReceipt(channelId: "103", through: 5, unsequencedThrough: start.addingTimeInterval(9)),
        ], tenantHost: nil, accountGeneration: 0)
        #expect(visible() == before.subtracting(["기록 1", "기록 4"]))
        #expect(visible().isSuperset(of: ["기록 6", "기록 5", "기록 2", "기록 3"]))

        h.engine.markRoomsRead([
            RoomReadReceipt(channelId: "101", through: 10, unsequencedThrough: start.addingTimeInterval(9)),
        ], tenantHost: "other.invalid", accountGeneration: 0)
        #expect(visible().contains("기록 6"))
        h.engine.markRoomsRead([
            RoomReadReceipt(channelId: "101", through: 10, unsequencedThrough: start.addingTimeInterval(9)),
        ], tenantHost: nil, accountGeneration: 0)
        #expect(!visible().contains("기록 6"))
        // Its title names only this room, and the whole room was read after it arrived.
        #expect(!visible().contains("기록 7"))
    }

    @Test("Paused catch-up uses the correlated room sequence before the OS delivery time",
          arguments: DisplayMode.allCases, [false, true])
    func pausedCatchUpUsesRoomSequence(mode: DisplayMode, fullRead: Bool) throws {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.titleToChannelId = ["Room": "101"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll, isPaused: true),
                            readSyncWatcher: watcher)
        let start = h.clock.now()
        func message(_ n: Int64, seq: Int64? = nil) -> DoorayNotification {
            var item = DoorayNotification(
                recId: seq == nil ? n : 0, title: "Room", subtitle: nil, body: "Message \(n)", priority: .group,
                deliveredDate: start.addingTimeInterval(TimeInterval(n)), isTest: false,
                channelId: seq == nil ? nil : "101", channelSeq: seq
            )
            item.roomReadAccountGeneration = 0
            return item
        }
        let read = message(1)
        let newer = message(2)
        var unsequenced = message(3)
        unsequenced.channelId = "101"
        let unresolved = message(4)
        let afterCutoff = message(6)
        h.engine.showBatch([read, newer, unsequenced, unresolved, afterCutoff])
        _ = h.engine.correlateReply(message(1, seq: 10), with: read.id)
        _ = h.engine.correlateReply(message(2, seq: 11), with: newer.id)
        try #require(h.engine.snapshot.pausedArrivalCount == 5)

        let cutoff = start.addingTimeInterval(4)
        watcher.alreadyReadHandler = { room, _, date in room == "101" && date <= cutoff }
        h.engine.markRoomsRead([
            RoomReadReceipt(channelId: "101", through: fullRead ? 11 : 10, unsequencedThrough: cutoff),
        ], tenantHost: nil, accountGeneration: 0)
        // The unidentified delivery goes with the room its title names.
        try #require(h.engine.snapshot.pausedArrivalCount == (fullRead ? 1 : 2))

        h.store.update { $0.isPaused = false }
        h.engine.openPausedArrivals()
        let visible = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(Set(visible.map(\.id)) == (fullRead ? [afterCutoff.id] : [afterCutoff.id, newer.id]))
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
    }

    @Test("Room correlation does not use a cached cutoff while its read event is pending")
    func roomCorrelationBeforeReadEventUsesSequenceEvidence() {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.ambiguousTitles = ["Shared"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll),
                            readSyncWatcher: watcher)
        let now = h.clock.now()
        func message(_ n: Int64, seq: Int64? = nil) -> DoorayNotification {
            var item = DoorayNotification(
                recId: seq == nil ? n : 0, title: "Shared", subtitle: nil, body: "Message \(n)", priority: .group,
                deliveredDate: now.addingTimeInterval(TimeInterval(n)), isTest: false,
                channelId: seq == nil ? nil : "101", channelSeq: seq
            )
            item.roomReadAccountGeneration = 0
            return item
        }
        let read = message(1)
        let newer = message(2)
        h.engine.showBatch([read, newer])
        let cutoff = newer.deliveredDate
        watcher.alreadyReadHandler = { room, _, date in room == "101" && date <= cutoff }
        _ = h.engine.correlateReply(message(1, seq: 10), with: read.id)
        _ = h.engine.correlateReply(message(2, seq: 11), with: newer.id)
        h.engine.markRoomsRead([
            RoomReadReceipt(channelId: "101", through: 10, unsequencedThrough: cutoff),
        ], tenantHost: nil, accountGeneration: 0)
        #expect(h.engine.bannerNotifications.map(\.id) == [newer.id])
    }

    @Test("A delivery under a shared title follows its room's reads once the server identifies it")
    func identifiedSharedTitleDeliveryFollowsRoomReads() {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.ambiguousTitles = ["홍길동"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll), readSyncWatcher: watcher)
        let start = h.clock.now()
        func message(_ n: Int64, room: String? = nil, seq: Int64? = nil) -> DoorayNotification {
            var item = DoorayNotification(
                recId: room == nil ? n : 0, title: "홍길동", subtitle: nil, body: "기록 \(n)", priority: .group,
                deliveredDate: start.addingTimeInterval(TimeInterval(n)), isTest: false, channelId: room, channelSeq: seq
            )
            item.roomReadAccountGeneration = 0
            return item
        }
        let deliveries = (1...4).map { message($0) }
        deliveries.forEach { h.engine.show($0) }
        func visible() -> Set<String> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.body)) }

        _ = h.engine.correlateReply(message(1, room: "201", seq: 5), with: deliveries[0].id)
        _ = h.engine.correlateReply(message(2, room: "202", seq: 9), with: deliveries[1].id)
        h.engine.markRoomsRead([
            RoomReadReceipt(channelId: "201", through: 6, unsequencedThrough: start.addingTimeInterval(10)),
        ], tenantHost: nil, accountGeneration: 0)
        // The other room's delivery stays, and so do the ones no room has claimed yet.
        #expect(visible() == ["기록 2", "기록 3", "기록 4"])

        // The read above arrived while this delivery was still unidentified.
        watcher.alreadyReadHandler = { room, _, date in room == "201" && date <= start.addingTimeInterval(10) }
        _ = h.engine.correlateReply(message(3, room: "201", seq: 6), with: deliveries[2].id)
        _ = h.engine.correlateReply(message(4, room: "202", seq: 10), with: deliveries[3].id)
        #expect(visible() == ["기록 2", "기록 4"])
        #expect(h.logger.messages.contains { $0.contains("event=readRemoved") && $0.contains("reason=roomRead") && $0.contains("seq=6") })
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func roomReadSequenceSurvivesLateCorrelation(mode: DisplayMode, hasCutoff: Bool) {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.ambiguousTitles = ["Shared"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll), readSyncWatcher: watcher)
        let now = h.clock.now()
        let tenant = "alpha.example"
        func message(_ n: Int64, room: String? = nil, seq: Int64? = nil, host: String = tenant) -> DoorayNotification {
            var item = DoorayNotification(
                recId: room == nil ? n : 0, title: "Shared", subtitle: nil, body: "Message \(n)", priority: .group,
                deliveredDate: now.addingTimeInterval(TimeInterval(n)), isTest: false, channelId: room, channelSeq: seq
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = 0
            return item
        }
        let read = message(1)
        let unread = message(2)
        let otherRoom = message(3)
        let otherTenant = message(4, host: "beta.example")
        let deliveries = [read, unread, otherRoom, otherTenant]
        h.engine.showBatch(deliveries)
        func visible() -> Set<UUID> {
            Set((mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)).map(\.id))
        }
        let cutoff = hasCutoff ? unread.deliveredDate : nil
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 5, unsequencedThrough: cutoff)],
                               tenantHost: tenant, accountGeneration: 0)
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 4, unsequencedThrough: nil)],
                               tenantHost: tenant, accountGeneration: 0)
        #expect(visible() == Set(deliveries.map(\.id)))

        watcher.alreadyReadHandler = { channel, _, date in
            guard channel == "201", let cutoff else { return false }
            return date <= cutoff
        }
        let resolvedRead = message(1, room: "201", seq: 5)
        _ = h.engine.correlateReply(resolvedRead, with: read.id)
        _ = h.engine.correlateReply(message(2, room: "201", seq: 6), with: unread.id)
        _ = h.engine.correlateReply(message(3, room: "202", seq: 5), with: otherRoom.id)
        _ = h.engine.correlateReply(message(4, room: "201", seq: 5, host: "beta.example"), with: otherTenant.id)
        #expect(visible() == [unread.id, otherRoom.id, otherTenant.id])
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == read.id }?.channelSeq == 5)

        h.engine.replayNotification(id: read.id)
        _ = h.engine.correlateReply(resolvedRead, with: read.id)
        #expect(visible() == Set(deliveries.map(\.id)))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func explicitReplaySurvivesLateReadCorrelation(mode: DisplayMode, threadReply: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll))
        let now = h.clock.now()
        let title = threadReply ? "Room | Topic" : "Room"
        let thread = threadReply ? ThreadIdentity(channelId: "201", parentRoom: "Room", topic: "Topic") : nil
        func item(_ number: Int64, sequence: Int64? = nil) -> DoorayNotification {
            var notification = DoorayNotification(
                recId: sequence == nil ? number : 0, title: title, subtitle: nil, body: "Message \(number)",
                deliveredDate: now.addingTimeInterval(TimeInterval(number)), isTest: false,
                channelId: sequence == nil ? nil : "201", thread: sequence == nil ? nil : thread, channelSeq: sequence
            )
            notification.roomReadAccountGeneration = 0
            return notification
        }
        func markRead(through sequence: Int64) {
            if threadReply {
                h.engine.markThreadRead(channelId: "201", through: sequence, accountGeneration: 0)
            } else {
                h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: sequence, unsequencedThrough: nil)],
                                       tenantHost: nil, accountGeneration: 0)
            }
        }
        func visible() -> [DoorayNotification] {
            mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        }

        let replayed = item(1)
        let readLater = item(2)
        h.engine.showBatch([replayed, readLater])
        h.engine.dismissAll()
        markRead(through: 5)
        h.engine.replayNotification(id: replayed.id)
        h.engine.replayNotification(id: readLater.id)
        try #require(Set(visible().map(\.id)) == [replayed.id, readLater.id])

        _ = h.engine.correlateReply(item(1, sequence: 5), with: replayed.id)
        #expect(visible().first { $0.id == replayed.id }?.channelSeq == 5)
        markRead(through: 5)
        #expect(Set(visible().map(\.id)) == [replayed.id, readLater.id])

        // An advancing read still applies, including if its target is not yet correlated.
        markRead(through: 6)
        #expect(visible().map(\.id) == [readLater.id])
        _ = h.engine.correlateReply(item(2, sequence: 6), with: readLater.id)
        #expect(visible().isEmpty)
    }

    @Test
    func delayedThreadReadCutoffPreservesUnsequencedReplay() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let now = h.clock.now()
        let thread = ThreadIdentity(channelId: "201", parentRoom: "Room", topic: "Topic")
        let replayed = DoorayNotification(
            recId: 1, title: "Room | Topic", subtitle: nil, body: "Replayed",
            deliveredDate: now, isTest: false, channelId: thread.channelId, thread: thread
        )
        h.engine.show(replayed)
        h.engine.dismissBanner(notificationId: replayed.id)
        h.engine.markThreadRead(channelId: thread.channelId, through: 5)
        h.engine.replayNotification(id: replayed.id)

        h.engine.markThreadRead(channelId: thread.channelId, through: 5, unsequencedThrough: now)
        #expect(h.engine.bannerNotifications.map(\.id) == [replayed.id])
        h.engine.markThreadRead(channelId: thread.channelId, through: 6, unsequencedThrough: now)
        #expect(h.engine.bannerNotifications.isEmpty)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func roomReadReceiptsAndCorrelationsKeepTheirProfile(mode: DisplayMode) {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.ambiguousTitles = ["Shared"]
        watcher.titleToChannelId = ["Known": "201"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll), readSyncWatcher: watcher)
        let host = "tenant.example"
        let now = h.clock.now()
        func message(_ n: Int64, generation: UInt64, title: String = "Shared", room: String? = nil, seq: Int64? = nil) -> DoorayNotification {
            var item = DoorayNotification(
                recId: seq == nil ? n : 0, title: title, subtitle: nil, body: "Message \(n)", priority: .group,
                deliveredDate: now, isTest: false, channelId: room, channelSeq: seq
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            return item
        }
        func visible() -> Set<UUID> {
            Set((mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)).map(\.id))
        }

        let previousUnresolved = message(1, generation: 0)
        let previousKnown = message(2, generation: 0, title: "Known", room: "201")
        h.engine.showBatch([previousUnresolved, previousKnown])
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 100, unsequencedThrough: nil)],
                               tenantHost: host, accountGeneration: 0)

        let currentUnread = message(3, generation: 1)
        let currentRead = message(4, generation: 1)
        let currentKnown = message(5, generation: 1, title: "Known", room: "201")
        let otherRoom = message(6, generation: 1)
        h.engine.showBatch([currentKnown, currentRead])
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 50, unsequencedThrough: now)],
                               tenantHost: host, accountGeneration: 1)
        #expect(visible() == [previousUnresolved.id, previousKnown.id, currentRead.id])
        _ = h.engine.correlateReply(message(4, generation: 1, room: "201", seq: 50), with: currentRead.id)
        h.engine.showBatch([currentUnread, otherRoom])

        _ = h.engine.correlateReply(message(1, generation: 1, room: "201", seq: 50), with: previousUnresolved.id)
        _ = h.engine.correlateReply(message(3, generation: 1, room: "201", seq: 80), with: currentUnread.id)
        _ = h.engine.correlateReply(message(6, generation: 1, room: "202", seq: 50), with: otherRoom.id)
        #expect(visible() == [previousUnresolved.id, previousKnown.id, currentUnread.id, otherRoom.id])
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == previousUnresolved.id }?.channelSeq == nil)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == currentUnread.id }?.channelSeq == 80)
    }

    @Test
    func threadReadDoesNotSuppressAnotherAccountsReply() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let host = "tenant.example"
        let thread = ThreadIdentity(channelId: "400", parentRoom: "Builds", topic: "Deploy")
        h.engine.markThreadRead(channelId: thread.channelId, through: 100, tenantHost: host, accountGeneration: 0)
        func reply(_ seq: Int64, generation: UInt64?, recId: Int64 = 0) -> DoorayNotification {
            var item = DoorayNotification(
                recId: recId, title: "Builds › Deploy", subtitle: nil, body: "Reply \(seq)", priority: .group,
                deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
                thread: recId == 0 ? thread : nil, channelSeq: recId == 0 ? seq : nil
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            return item
        }
        func visible() -> Set<UUID> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
        let previousUnread = reply(101, generation: 0)
        let currentRead = reply(20, generation: 1)
        let currentUnread = reply(21, generation: 1, recId: 1)
        let previousOS = reply(22, generation: 0, recId: 2)
        h.engine.showBatch([reply(20, generation: 0), previousUnread, currentRead, currentUnread, previousOS])
        #expect(visible() == [previousUnread.id, currentRead.id, currentUnread.id, previousOS.id])
        h.engine.confirmThreads([thread], tenantHost: host, accountGeneration: 1)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == currentUnread.id }?.thread == thread)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == previousOS.id }?.thread == nil)

        h.engine.markThreadRead(channelId: thread.channelId, through: 20, tenantHost: host, accountGeneration: 1)
        _ = h.engine.correlateReply(reply(21, generation: 1), with: currentUnread.id)
        _ = h.engine.correlateReply(reply(22, generation: 1), with: previousOS.id)
        #expect(visible() == [previousUnread.id, currentUnread.id, previousOS.id])
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == currentUnread.id }?.channelSeq == 21)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == previousOS.id }?.channelSeq == nil)

        h.engine.replayNotification(id: currentRead.id)
        #expect(visible().contains(currentRead.id))
    }

    enum FoldedRead {
        case room, lateSequence, channelLog, globalLog, thread
    }

    @Test(arguments: [FoldedRead.room, .lateSequence, .channelLog, .globalLog, .thread])
    func readScopesIndividualFoldedReceipts(kind: FoldedRead) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let room = "400"
        let host = "tenant.example"
        var previous = makeNotif(recId: 400, title: "Builds", body: "GitHub Bot: Build completed.",
                                 deliveredDate: h.clock.now(), channelId: room)
        var current = makeNotif(recId: 401, title: previous.title, body: previous.body,
                                deliveredDate: previous.deliveredDate.addingTimeInterval(1), channelId: room)
        previous.tenantHost = host
        previous.roomReadAccountGeneration = 0
        current.tenantHost = host
        current.roomReadAccountGeneration = 1
        h.engine.showBatch([previous, current])
        try #require(h.engine.snapshot.cards.count == 2)
        // Exercise per-receipt retirement even when presented with a pre-existing mixed row.
        let previousIndex = try #require(h.engine._snapshot.cards.firstIndex { $0.messages.first?.id == previous.id })
        h.engine._snapshot.cards[previousIndex].retainedMessages[0].foldBotRepeat(current, receiptLimit: 2)
        h.engine._snapshot.cards.removeAll { $0.messages.first?.id == current.id }
        try #require(h.engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount) == [2])

        switch kind {
        case .room, .lateSequence:
            h.engine.markRoomsRead([
                RoomReadReceipt(channelId: room, through: 5, unsequencedThrough: kind == .lateSequence ? nil : current.deliveredDate),
            ], tenantHost: host, accountGeneration: 1)
        case .channelLog:
            h.engine.markChannelRead(
                channelId: room, knownTitles: [], before: current.deliveredDate, tenantHost: host, accountGeneration: 1
            )
        case .globalLog:
            h.engine.markAllRead(before: current.deliveredDate, tenantHost: host, accountGeneration: 1)
        case .thread:
            h.engine.markThreadRead(
                channelId: room, through: 5, unsequencedThrough: current.deliveredDate, tenantHost: host, accountGeneration: 1
            )
        }
        if kind == .lateSequence {
            var matched = DoorayNotification(
                recId: 0, title: current.title, subtitle: nil, body: current.cleanBody, priority: .bot,
                deliveredDate: current.deliveredDate, isTest: false, channelId: room, channelSeq: 5
            )
            matched.tenantHost = host
            matched.roomReadAccountGeneration = 1
            _ = h.engine.correlateReply(matched, with: current.id)
        }

        let remaining = h.engine.snapshot.cards.flatMap(\.messages)
        #expect(remaining.map(\.id) == [previous.id])
        #expect(remaining.map(\.repeatCount) == [1])
        #expect(remaining.map(\.deliveredDate) == [previous.deliveredDate])
    }

    enum AccountRouting: CaseIterable {
        case unresolved, inferred, explicit
    }

    @Test(arguments: AccountRouting.allCases, [DisplayMode.dedicatedBoard, .banner])
    func roomRoutingStaysWithDeliveryAccount(kind: AccountRouting, mode: DisplayMode) throws {
        let host = "example.dooray.com"
        let title = "Ops"
        let previousRoom = "101"
        let currentRoom = kind == .unresolved ? "202" : previousRoom
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.accountGeneration = 0
        if kind == .inferred { watcher.titleToChannelId[title] = previousRoom }
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: mode, filterMode: .priorityAll, doorayMemberId: "300", useDeepLinkOnCardClick: true
        ), readSyncWatcher: watcher)
        func message(_ recId: Int64, generation: UInt64, channelId: String? = nil) -> DoorayNotification {
            var item = makeNotif(recId: recId, title: title, body: "Delivery \(recId)",
                                 deliveredDate: h.clock.now().addingTimeInterval(Double(recId)), channelId: channelId)
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            return item
        }
        func target(_ id: UUID) throws -> UUID {
            if mode == .banner { return id }
            return try #require(h.engine.snapshot.cards.first { $0.messages.contains { $0.id == id } }).id
        }

        var previous = message(1, generation: 0, channelId: kind == .unresolved ? nil : previousRoom)
        previous.channelIdInferredFromTitle = kind == .inferred
        h.engine.show(previous)
        let previousTarget = try target(previous.id)
        #expect(h.engine.cardRoomOpening(cardId: previousTarget).click == (kind != .unresolved))

        watcher.accountGeneration = 1
        watcher.titleToChannelId.removeAll()
        let current = message(2, generation: 1)
        h.engine.show(current)
        watcher.titleToChannelId[title] = currentRoom

        #expect(!h.engine.cardRoomOpening(cardId: previousTarget).click)
        let oldAction: BoardEffect = mode == .banner
            ? .executeBannerActivation(.activateMessenger, notificationId: previous.id)
            : .executeActivation(.activateMessenger)
        #expect(h.engine.activateNotification(notificationId: previous.id) == [oldAction])
        #expect(h.engine.backfillChannelId(title: title, channelId: currentRoom, tenantHost: host, accountGeneration: 0).effects.isEmpty)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == current.id }?.channelId == nil)
        #expect(h.engine.backfillChannelId(title: title, channelId: currentRoom, tenantHost: host, accountGeneration: 1).effects.isEmpty)
        let currentUnverified = try target(current.id)
        #expect(h.engine.cardRoomOpening(cardId: currentUnverified).click)
        var evidence = message(0, generation: 1, channelId: currentRoom)
        evidence.channelSeq = 5
        _ = h.engine.correlateReply(evidence, with: current.id)

        let recent = h.engine.snapshot.recentNotifications
        #expect(recent.first { $0.id == previous.id }?.channelId == (kind == .explicit ? previousRoom : nil))
        #expect(recent.first { $0.id == current.id }?.channelId == currentRoom)
        let currentTarget = try target(current.id)
        #expect(currentTarget != previousTarget)
        #expect(h.engine.visibleCount == 2)
        let url = try #require(StubDeepLinkResolver().buildChannelURL(channelId: currentRoom, memberId: "300"))
        let newAction: BoardEffect = mode == .banner
            ? .executeBannerActivation(.openDeepLink(url), notificationId: current.id)
            : .executeActivation(.openDeepLink(url))
        #expect(h.engine.activateNotification(notificationId: current.id) == [newAction])
        #expect(h.engine.snapshot.recentNotifications.contains { $0.id == previous.id })
    }

    @Test
    func recalledDeliveryDoesNotUseCurrentAccountTitle() throws {
        let host = "example.dooray.com"
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.accountGeneration = 1
        watcher.titleToChannelId["Ops"] = "202"
        let h = makeHarness(settings: SettingsSnapshot(doorayMemberId: "300", useDeepLinkOnCardClick: true),
                            readSyncWatcher: watcher)
        var old = makeNotif(recId: 1, title: "Ops", body: "Archived delivery", deliveredDate: h.clock.now())
        old.tenantHost = host
        old.roomReadAccountGeneration = 0
        var current = makeNotif(recId: 2, title: old.title, body: "Current delivery", deliveredDate: h.clock.now())
        current.tenantHost = host
        current.roomReadAccountGeneration = 1
        let local = makeNotif(recId: 3, title: old.title, body: "Local delivery", deliveredDate: h.clock.now())
        var verified = makeNotif(recId: 4, title: old.title, body: "Verified delivery", deliveredDate: h.clock.now(), channelId: "202")
        verified.tenantHost = host
        verified.roomReadAccountGeneration = 1
        let options = [old, current, local, verified]
        let url = try #require(StubDeepLinkResolver().buildChannelURL(channelId: "202", memberId: "300"))
        #expect(h.engine.activateNotification(notificationId: old.id, fallbackCandidates: options)
                == [.executeActivation(.activateMessenger)])
        #expect(h.engine.activateNotification(notificationId: current.id, fallbackCandidates: options)
                == [.executeActivation(.openDeepLink(url))])
        #expect(h.engine.activateNotification(notificationId: local.id, fallbackCandidates: options)
                == [.executeActivation(.activateMessenger)])
        #expect(h.engine.activateNotification(notificationId: verified.id, fallbackCandidates: options)
                == [.executeActivation(.openDeepLink(url))])
        h.engine.replayNotification(id: old.id, fallbackCandidates: options)
        #expect(h.engine.snapshot.isNotificationVisible(old))
    }

    @Test("A delivery accepted without a room records whether its title is shared or unknown")
    func acceptedDeliveryExplainsMissingRoom() {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.titleToChannelId = ["배포 알림": "101"]
        watcher.ambiguousTitles = ["홍길동"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll), readSyncWatcher: watcher)
        for (index, title) in ["배포 알림", "홍길동", "새 대화방"].enumerated() {
            h.engine.show(DoorayNotification(
                recId: Int64(index + 1), title: title, subtitle: nil, body: "기록 \(index)", priority: .group,
                deliveredDate: h.clock.now(), isTest: false
            ))
        }
        let accepted = h.logger.messages.filter { $0.contains("[board]") && $0.contains("event=accepted") }
        let roomKinds = accepted.map { line -> String in
            ["room=sharedTitle", "room=unknownTitle", "room=unverifiedTitle"].first(where: line.contains) ?? "identified"
        }
        #expect(roomKinds == ["room=unverifiedTitle", "room=sharedTitle", "room=unknownTitle"])
    }

    @Test("Status reads the room counts from the latest room list record")
    func roomDirectoryCounts() {
        let loaded = "[2026-01-01T12:00:00.000+09:00] [read-sync] level=info event=directoryLoaded roomCount=668 unnamedDirect=3 untitledRooms=25"
        let counts = RoomDirectoryCounts(latestDirectoryEvent: loaded)
        #expect(counts?.rooms == 668)
        #expect(counts?.untitledRooms == 25)
        #expect(counts?.unnamedDirect == 3)
        #expect(RoomDirectoryCounts(latestDirectoryEvent: "[2026-01-01T12:00:00.000+09:00] [read-sync] level=warning event=directoryFailed") == nil)
        #expect(RoomDirectoryCounts(latestDirectoryEvent: nil) == nil)
    }

    @Test("Read-sync status names the source that is actually working", arguments: [
        (false, true, true, ReadSyncSource.notRunning),
        (true, true, false, .server),
        (true, false, false, .stopped),
        (true, false, true, .messengerLog),
        (true, true, true, .serverAndMessengerLog),
    ] as [(Bool, Bool, Bool, ReadSyncSource)])
    func readSyncSource(running: Bool, server: Bool, log: Bool, expected: ReadSyncSource) {
        #expect(ReadSyncSource.resolve(isRunning: running, serverReady: server, messengerLogReady: log) == expected)
    }

    @Test(arguments: ["board", "banner", "history"], ["selected", "switched", "resolver changed", "missing title mapping"])
    func notificationActivationUsesOrigin(surface: String, scenario: String) throws {
        let resolver = SwitchingDeepLinkResolver()
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: surface == "board" ? .dedicatedBoard : .banner,
                doorayMemberId: "123456", useDeepLinkOnCardClick: true
            ),
            deepLinkResolver: resolver, readSyncWatcher: watcher
        )
        let hasID = scenario != "missing title mapping"
        var item = makeNotif(recId: 1, title: "Weekly Updates", body: "Alex: Schedule posted",
                             deliveredDate: h.clock.now(), channelId: hasID ? "901" : nil)
        item.tenantHost = "alpha.example"
        h.engine.show(item)
        let target = surface == "board" ? try #require(h.engine.snapshot.cards.first?.id) : item.id
        if surface == "history" { h.engine.dismissBanner(notificationId: item.id) }
        if scenario == "switched" || !hasID { resolver.apiHost = "beta.example" }
        if !hasID { watcher.titleToChannelId[item.title] = "901" }
        if scenario == "resolver changed" { resolver.nextURLHost = "beta.example" }

        if surface != "history" {
            #expect(h.engine.cardRoomOpening(cardId: target).click == (scenario == "selected"))
        }
        let effects = h.engine.activateNotification(notificationId: target)
        let action = try #require(effects.compactMap { effect -> ActivationAction? in
            switch effect {
            case .executeActivation(let action), .executeBannerActivation(let action, _): action
            default: nil
            }
        }.first)
        if scenario == "selected" {
            guard case .openDeepLink(let url) = action else {
                Issue.record("Expected navigation to the originating room")
                return
            }
            #expect(url.host == "alpha.example")
            #expect(url.path.hasSuffix("/901"))
        } else {
            #expect(action == .activateMessenger)
        }
    }

    @Test(arguments: ["board", "banner", "history"],
          ["mapped test title", "late mapping for test title", "explicit test channel ID", "mapped real title"])
    func activationUsesTitleMappingOnlyForRealNotifications(surface: String, scenario: String) throws {
        let watcher = StubReadSyncWatcher()
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: surface == "board" ? .dedicatedBoard : .banner,
            doorayMemberId: "123456", useDeepLinkOnCardClick: true
        ), readSyncWatcher: watcher)
        let title = "Weekly Updates"
        let lateMapping = scenario == "late mapping for test title"
        let explicitID = scenario == "explicit test channel ID" ? "902" : nil
        let isTest = scenario != "mapped real title"
        if !lateMapping { watcher.titleToChannelId[title] = "901" }
        let item = makeNotif(recId: 1, title: title, body: "Schedule posted",
                             deliveredDate: h.clock.now(), isTest: isTest, channelId: explicitID)
        h.engine.show(item, bypassFilter: isTest)

        let target = surface == "board" ? try #require(h.engine.snapshot.cards.first?.id) : item.id
        if surface == "history" {
            try #require(h.engine.bannerNotifications.contains { $0.id == item.id })
            h.engine.dismissBanner(notificationId: item.id)
        }
        if lateMapping { watcher.titleToChannelId[title] = "901" }
        let destination = isTest ? explicitID : "901"
        if surface != "history" {
            #expect(h.engine.cardRoomOpening(cardId: target).click == (destination != nil))
        }
        let effects = surface == "history"
            ? h.engine.activateNotification(notificationId: target)
            : h.engine.activateCard(cardId: target)
        let action: ActivationAction
        if let destination {
            let url = try #require(URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/\(destination)?memberId=123456"))
            action = .openDeepLink(url)
        } else {
            action = .activateMessenger
        }
        #expect(effects == (surface == "banner"
            ? [.executeBannerActivation(action, notificationId: item.id)]
            : [.executeActivation(action)]))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner],
          ["same origin", "different origins", "same title without IDs", "known and unqualified"])
    func groupingAndDismissalRespectNotificationOrigin(mode: DisplayMode, scenario: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let title = "Weekly Updates"
        let explicit = scenario != "same title without IDs"
        var first = makeNotif(recId: 1, title: title, body: "Alex: Schedule posted",
                              deliveredDate: h.clock.now(), channelId: explicit ? "901" : nil)
        var second = makeNotif(recId: 2, title: title, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1),
                               channelId: explicit && scenario != "known and unqualified" ? "901" : nil)
        first.tenantHost = "alpha.example"
        second.tenantHost = switch scenario {
        case "same origin": "alpha.example"
        case "known and unqualified": nil
        default: "beta.example"
        }
        h.engine.showBatch([first, second])
        let sameOrigin = scenario == "same origin"
        #expect(h.engine.visibleCount == (sameOrigin ? 1 : 2))
        switch mode {
        case .banner:
            h.engine.dismissBanner(notificationId: second.id)
        case .dedicatedBoard:
            let card = try #require(h.engine.snapshot.cards.first { $0.messages.contains { $0.id == second.id } })
            h.engine.dismissCard(cardId: card.id)
        }
        #expect(h.engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id) == (sameOrigin ? [] : [first.id]))
        #expect(h.engine.snapshot.dailyHandledCount == (sameOrigin ? 2 : 1))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner],
          ["complete titles", "different IDs", "normalized title", "OS truncation", "conflicting mapping"])
    func prefixRoomTitlesDoNotShareDismissalWithoutTruncationEvidence(mode: DisplayMode, scenario: String) throws {
        let shared = String(repeating: "a", count: 80)
        let complete = shared + String(repeating: "b", count: 41)
        let boundary = complete + String(repeating: "c", count: 7)
        let full = boundary + " follow-up"
        let (firstTitle, secondTitle) = switch scenario {
        case "normalized title": ("[TEAM] " + shared, shared)
        case "OS truncation", "conflicting mapping": (boundary, full)
        default: (shared, complete)
        }
        let cachedTitles = scenario == "conflicting mapping" ? [boundary: "901", full: "902"] : [:]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, cachedTitleToChannelId: cachedTitles))
        let first = makeNotif(recId: 1, title: firstTitle, body: "Alex: Schedule posted",
                              deliveredDate: h.clock.now(), channelId: scenario == "different IDs" ? "901" : nil)
        let second = makeNotif(recId: 2, title: secondTitle, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1),
                               channelId: scenario == "different IDs" ? "902" : nil)

        h.engine.showBatch([first, second])

        let shouldGroup = scenario == "normalized title" || scenario == "OS truncation"
        #expect(h.engine.visibleCount == (shouldGroup ? 1 : 2))
        switch mode {
        case .banner:
            h.engine.dismissBanner(notificationId: second.id)
        case .dedicatedBoard:
            let card = try #require(h.engine.snapshot.cards.first { $0.messages.contains { $0.id == second.id } })
            h.engine.dismissCard(cardId: card.id)
        }
        #expect(h.engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id) == (shouldGroup ? [] : [first.id]))
        #expect(h.engine.snapshot.dailyHandledCount == (shouldGroup ? 2 : 1))
    }

    @Test(arguments: ["title discovery", "thread confirmation"])
    func reconciliationOnlyUpdatesDeliveriesFromItsOrigin(event: String) throws {
        let resolver = SwitchingDeepLinkResolver()
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard),
                            deepLinkResolver: resolver, readSyncWatcher: watcher)
        let title = "Weekly Updates | Notes"
        let explicitID = event == "thread confirmation" ? "901" : nil
        var first = makeNotif(recId: 1, title: title, body: "Alex: Schedule posted",
                              deliveredDate: h.clock.now(), channelId: explicitID)
        first.tenantHost = "alpha.example"
        h.engine.show(first)

        resolver.apiHost = "beta.example"
        if event == "thread confirmation" {
            h.engine.confirmThreads([ThreadIdentity(channelId: "901", parentRoom: "Weekly Updates", topic: "Notes")],
                                    tenantHost: "beta.example")
            #expect(h.engine.snapshot.cards.first?.thread == nil)
        } else {
            watcher.titleToChannelId[title] = "901"
            h.engine.backfillChannelId(title: title, channelId: "901", tenantHost: "beta.example")
            #expect(h.engine.snapshot.cards.first?.channelId == nil)
        }

        var second = makeNotif(recId: 2, title: title, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1), channelId: explicitID)
        second.tenantHost = "beta.example"
        h.engine.show(second)
        let messages = h.engine.snapshot.cards.flatMap(\.messages)
        let old = try #require(messages.first { $0.id == first.id })
        let current = try #require(messages.first { $0.id == second.id })
        #expect(old.channelId == explicitID)
        #expect(old.thread == nil)
        #expect(current.channelId == explicitID)
        #expect(current.isThread == (event == "thread confirmation"))
    }

    @Test(arguments: [true, false])
    func serverStableDeliveryIDsAreTenantScoped(sameOrigin: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let title = "Weekly Updates"
        let body = "Alex: Follow-up"
        var first = makeNotif(recId: 0, title: title, body: body, deliveredDate: h.clock.now(), channelId: "901")
        var second = makeNotif(recId: 0, title: title, body: body,
                               deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "901")
        first.tenantHost = "alpha.example"
        second.tenantHost = sameOrigin ? "alpha.example" : "beta.example"
        first.channelLogId = "42"
        second.channelLogId = "42"
        first.channelSeq = 42
        second.channelSeq = 42
        h.engine.showBatch([first, second])
        #expect(h.engine.bannerNotifications.count == (sameOrigin ? 1 : 2))
        #expect(h.engine.visibleCount == (sameOrigin ? 1 : 2))
        h.engine.bannerActivationDidSucceed(notificationId: first.id)
        #expect(h.engine.bannerNotifications.map(\.id) == (sameOrigin ? [] : [second.id]))
    }

    @Test(arguments: DisplayMode.allCases, [false, true])
    func unresolvedSharedTitleHasNoMuteMenuAfterAccountSwitch(mode: DisplayMode, changesHost: Bool) throws {
        let title = "Shared Room"
        let resolver = SwitchingDeepLinkResolver()
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.accountGeneration = 1
        watcher.ambiguousTitles = [title]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll),
                            deepLinkResolver: resolver, readSyncWatcher: watcher)

        var old = makeNotif(recId: 1, title: title, body: "Alex: Old", deliveredDate: h.clock.now())
        old.tenantHost = resolver.apiHost
        old.roomReadAccountGeneration = 1
        h.engine.show(old)
        let visible = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        let unresolved = try #require(visible.first)
        try #require(unresolved.id == old.id && unresolved.hasAmbiguousConversationTitle)
        #expect(h.engine.roomMuteTarget(for: unresolved) == nil)

        watcher.accountGeneration = 2
        watcher.ambiguousTitles = []
        watcher.titleToChannelId = [title: "902"]
        if changesHost { resolver.apiHost = "beta.example" }
        #expect(h.engine.roomMuteTarget(for: unresolved) == nil)

        let scope = String(repeating: "b", count: 64)
        var current = makeNotif(recId: 2, title: title, body: "Alex: Current",
                                deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "902")
        current.tenantHost = resolver.apiHost
        current.roomReadAccountGeneration = 2
        current.tenantDiscriminator = scope
        h.engine.show(current)
        #expect(h.engine.roomMuteTarget(for: current) == .title(title))
        watcher.ambiguousTitles = [title]
        #expect(h.engine.roomMuteTarget(for: current) == .conversation("\(scope)/902"))

        #expect(Set(h.engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id)) == [old.id, current.id])
        _ = h.engine.hideChannel(title: title)
        #expect(h.store.load().hiddenChannelTitles == [title])
        #expect(h.engine.recentHistory().filter(\.isCurrentlyVisible).isEmpty)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func explicitRoomMuteOnlyAffectsItsOrigin(mode: DisplayMode, temporary: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        func item(_ record: Int64, _ host: String, _ title: String, _ channel: String) -> DoorayNotification {
            var notification = makeNotif(recId: record, title: title, body: "Alex: Note \(record)",
                                         deliveredDate: h.clock.now().addingTimeInterval(Double(record)),
                                         channelId: channel)
            notification.tenantHost = host
            notification.tenantDiscriminator = String(repeating: host == "alpha.example" ? "a" : "b", count: 64)
            return notification
        }
        let room = item(1, "alpha.example", "Weekly Updates", "901")
        let alias = item(2, "alpha.example", "Weekly Updates", "902")
        let other = item(3, "beta.example", "Announcements", "901")
        h.engine.showBatch([room, alias, other])

        let target = try #require(h.engine.roomMuteTarget(for: room))
        guard case .conversation = target else {
            Issue.record("Expected an explicit room action, not a title rule")
            return
        }
        _ = h.engine.muteRoom(target, duration: temporary ? 600 : nil)
        #expect(Set(h.engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id)) == [alias.id, other.id])

        let freshFromOther = item(4, "beta.example", other.title, "901")
        let freshFromMutedRoom = item(5, "alpha.example", room.title, "901")
        h.engine.showBatch([freshFromOther, freshFromMutedRoom])
        let visible = Set(h.engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id))
        #expect(visible.contains(freshFromOther.id))
        #expect(!visible.contains(freshFromMutedRoom.id))
        _ = h.engine.undoRoomMute(target, temporarily: temporary)
        let freshFromUnmutedRoom = item(6, "alpha.example", room.title, "901")
        h.engine.show(freshFromUnmutedRoom)
        #expect(h.engine.recentHistory().filter(\.isCurrentlyVisible).contains { $0.id == freshFromUnmutedRoom.id })
    }

    @Test(arguments: ["dismiss", "clear", "snooze", "open", "board dismissal", "unrelated banner", "whole card", "acknowledgment"])
    func bannerRemovalDoesNotStrandBoardSummary(scenario: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let engine = h.engine
        let bodies = [
            "Dana: Prepare the deployment checklist before the scheduled maintenance window.",
            "Lee: Confirm the database backup is available before changing the configuration.",
            scenario == "acknowledgment" ? "Alex: 확인" : "Alex: Send the service owners an update once the deployment has finished."
        ]
        let items = bodies.enumerated().map { index, body in
            makeNotif(recId: Int64(index + 1), title: "Deployment", body: body,
                      deliveredDate: h.clock.now().addingTimeInterval(Double(index)), channelId: "101")
        }
        func requests(_ effects: [BoardEffect]) -> [String] {
            effects.compactMap { if case let .requestCardSummary(_, fingerprint) = $0 { return fingerprint }; return nil }
        }

        let initial = requests(engine.showBatch(items))
        try #require(initial.count == 1)
        let fingerprint = initial[0]
        let cardID = try #require(engine.snapshot.cards.first?.id)
        _ = engine.markCardsSummarizing([(cardId: cardID, fingerprint: fingerprint)])

        if scenario == "board dismissal" {
            let effects = engine.dismissCard(cardId: cardID)
            #expect(effects.contains(.cancelCardSummary(cardId: cardID)))
            return
        }
        engine.setDisplayMode(.banner)
        if scenario == "unrelated banner" {
            let unrelated = makeNotif(recId: 10, title: "Other room", body: "Dana: Unrelated note",
                                      deliveredDate: h.clock.now(), channelId: "202")
            try #require(presented(engine.show(unrelated)) == [unrelated.id])
            let effects = engine.dismissBanner(notificationId: unrelated.id)
            #expect(!effects.contains(.cancelCardSummary(cardId: cardID)))
            #expect(engine.snapshot.cards.first?.messages.map(\.id) == items.reversed().map(\.id))
            #expect(requests(engine.setDisplayMode(.dedicatedBoard)).isEmpty)
            return
        }

        let removed = try #require(items.last)
        try #require(presented(engine.replayNotification(id: removed.id)) == [removed.id])
        if scenario == "whole card" {
            for item in items.dropLast() {
                try #require(presented(engine.replayNotification(id: item.id)).contains(item.id))
            }
            let removal = engine.dismissVisible()
            #expect(removal.filter { $0 == .cancelCardSummary(cardId: cardID) }.count == 1)
            #expect(engine.snapshot.cards.isEmpty)
            #expect(requests(engine.setDisplayMode(.dedicatedBoard)).isEmpty)
            return
        }
        let removal = switch scenario {
        case "open": engine.bannerActivationDidSucceed(notificationId: removed.id)
        case "clear": engine.dismissVisible()
        case "snooze": engine.snoozeCard(cardId: removed.id, duration: 600)
        default: engine.dismissBanner(notificationId: removed.id)
        }
        let cancellations = removal.filter { $0 == .cancelCardSummary(cardId: cardID) }
        #expect(requests(removal).isEmpty)
        if scenario == "acknowledgment" {
            #expect(cancellations.isEmpty)
            #expect(engine.snapshot.cards.first?.messages.map(\.id) == items.dropLast().reversed().map(\.id))
            #expect(requests(engine.setDisplayMode(.dedicatedBoard)).isEmpty)
            engine.applyCardSummary(cardId: cardID, fingerprint: fingerprint, summary: "Deployment checklist and backup")
            #expect(engine.snapshot.cards.first?.summaryText == "Deployment checklist and backup")
            return
        }
        #expect(cancellations.count == 1)
        #expect(engine.snapshot.cards.first?.isSummarizing == false)
        try #require(engine.snapshot.cards.first?.messages.map(\.id) == items.dropLast().reversed().map(\.id))
        let replacement = requests(engine.setDisplayMode(.dedicatedBoard))
        try #require(replacement.count == 1 && replacement[0] != fingerprint)
        // A coordinator that starts the replacement ignores the old request's completion.
        engine.applyCardSummary(cardId: cardID, fingerprint: replacement[0], summary: "Deployment checklist and backup")

        if scenario == "snooze" {
            // Snoozed messages are restored only when explicitly woken or the timer expires.
            #expect(engine.snapshot.snoozedCards.flatMap(\.card.messages).map(\.id) == [removed.id])
            return
        }
        let replayRequests = requests(engine.replayNotification(id: removed.id))
        try #require(engine.snapshot.cards.first?.messages.map(\.id) == items.reversed().map(\.id))
        #expect(replayRequests == [fingerprint])
    }

    @Test(arguments: ["ambiguous board", "same room", "different room", "ambiguous banner"])
    func ambiguousArrivalPreservesUnrelatedSnooze(scenario: String) throws {
        let title = "Shared room title"
        let mode: DisplayMode = scenario == "ambiguous banner" ? .banner : .dedicatedBoard
        let watcher = StubReadSyncWatcher()
        watcher.ambiguousTitles.insert(title)
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard), readSyncWatcher: watcher)
        let existing = makeNotif(recId: 1, title: title, body: "Dana: Earlier note",
                                 deliveredDate: h.clock.now(), channelId: "101")
        h.engine.show(existing)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.snoozeCard(cardId: cardID, duration: 600)
        h.engine.setDisplayMode(mode)
        try #require(h.engine.snapshot.snoozedCards.map(\.card.id) == [cardID])

        let incomingRoom = scenario == "same room" ? "101" : scenario == "different room" ? "202" : nil
        let incoming = makeNotif(recId: 2, title: title, body: "Lee: A different note",
                                 deliveredDate: h.clock.now().addingTimeInterval(1), channelId: incomingRoom)
        let effects = h.engine.show(incoming)

        if scenario == "same room" {
            #expect(h.engine.snapshot.snoozedCards.isEmpty)
            #expect(h.engine.snapshot.cards.map(\.id) == [cardID])
            #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == [incoming.id, existing.id])
        } else if mode == .banner {
            #expect(h.engine.snapshot.snoozedCards.map(\.card.id) == [cardID])
            #expect(presented(effects) == [incoming.id])
        } else {
            #expect(h.engine.snapshot.snoozedCards.map(\.card.id) == [cardID])
            #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == [incoming.id])
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func recentReplayKeepsVerifiedConversationSnoozed(mode: DisplayMode, pinned: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, mentionKeywords: ["@Demo"], toastDuration: 0
        ))
        let engine = h.engine
        let start = h.clock.now()
        func reply(_ sequence: Int64, body: String) -> DoorayNotification {
            DoorayNotification(
                recId: sequence, title: "Example room", subtitle: nil, body: body,
                deliveredDate: start.addingTimeInterval(TimeInterval(sequence)), isTest: false,
                channelId: "201", channelSeq: sequence
            )
        }
        func visible() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }

        let a = reply(1, body: "Earlier reply")
        let b = reply(2, body: "[사진]")
        engine.showBatch([a, b], bypassFilter: false)
        let card = try #require(engine.snapshot.cards.first)
        if pinned { engine.togglePin(cardId: card.id) }
        engine.snoozeCard(cardId: card.id, duration: 60)
        engine.setDisplayMode(mode)
        let original = try #require(engine.snapshot.snoozedCards.first)
        try #require(original.card.isPinned == pinned)

        h.clock.advance(by: 3)
        engine.replayNotification(id: b.id)
        #expect(engine.snapshot.snoozedCards == [original])
        #expect(visible().map(\.id) == [b.id])

        engine.replayNotification(id: b.id)
        engine.show(b)
        #expect(engine.snapshot.snoozedCards == [original])
        #expect(visible().map(\.id) == [b.id])

        let attachment = NotificationAttachment(title: "Example photo", text: "@Demo updated detail", titleLink: nil, colorHex: nil)
        let completion = engine.applyAttachment(notificationId: b.id, channelId: "201", attachment: attachment)
        #expect(completion.effects.filter { $0 == .notifyPromotedToMention }.count == 1)
        #expect(visible().filter { $0.id == b.id }.map(\.attachment) == [attachment])
        #expect(engine.snapshot.snoozedCards.map(\.wakeAt) == [original.wakeAt])
        #expect(engine.snapshot.snoozedCards.flatMap(\.card.messages).filter { $0.id == b.id }.map(\.attachment) == [attachment])

        // An explicit wake, unlike recall, brings back the rest of the group.
        let currentSnooze = try #require(engine.snapshot.snoozedCards.first)
        engine.wakeSnoozedCard(cardId: currentSnooze.id)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(Set(visible().map(\.id)) == [a.id, b.id])
        #expect(visible().count == 2)
        #expect(visible().filter { $0.id == b.id }.map(\.attachment) == [attachment])

        let liveCardID = mode == .banner ? b.id : try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: liveCardID, duration: 120)
        let renewed = try #require(engine.snapshot.snoozedCards.first)
        #expect(renewed.card.isPinned == pinned)
        #expect(renewed.wakeAt == h.clock.now().addingTimeInterval(120))
        engine.replayNotification(id: b.id)
        #expect(engine.snapshot.snoozedCards == [renewed])
        #expect(visible().map(\.id) == [b.id])

        // A fresh unread arrival still wakes the snooze and merges the replayed copy.
        h.clock.advance(by: 1)
        let c = reply(3, body: "New unread reply")
        engine.show(c)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(Set(visible().map(\.id)) == [a.id, b.id, c.id])
        #expect(visible().count == 3)
        #expect(visible().filter { $0.id == b.id }.map(\.attachment) == [attachment])
        if pinned { #expect(engine.snapshot.cards.filter(\.isPinned).count == 1) }
    }

    enum ThreadAttachmentEntry: CaseIterable {
        case explicitCorrelation, dualDelivery
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], ThreadAttachmentEntry.allCases.flatMap { entry in
        [false, true].flatMap { pinned in [false, true].map { replay in (entry, pinned, replay) } }
    })
    func lateThreadAttachmentKeepsReplayedConversationSnoozed(
        mode: DisplayMode, scenario: (entry: ThreadAttachmentEntry, pinned: Bool, replay: Bool)
    ) throws {
        let (entry, pinned, replay) = scenario
        let rule = MentionRule(keywords: ["@Demo"])
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, mentionKeywords: rule.keywords, toastDuration: 0,
            playSoundOnHighPriority: true
        ))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "201", parentRoom: "Example room", topic: "Thread")
        func reply(recId: Int64, body: String, sequence: Int64? = nil,
                   attachment: NotificationAttachment? = nil) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                recId: recId, title: "Example room | Thread", subtitle: nil, body: body,
                deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
                attachment: attachment, rule: rule, explicitSender: "Sender", inferSenderFromBody: false,
                thread: thread, channelSeq: sequence
            )
        }
        func visible() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        let older = reply(recId: 1, body: "Earlier reply", sequence: 1)
        let os = reply(recId: 2, body: "Reply to replay")
        engine.showBatch([older, os], bypassFilter: false)
        let card = try #require(engine.snapshot.cards.first)
        if pinned { engine.togglePin(cardId: card.id) }
        engine.snoozeCard(cardId: card.id, duration: 60)
        engine.setDisplayMode(mode)
        let original = try #require(engine.snapshot.snoozedCards.first)
        try #require(original.card.isPinned == pinned)
        try #require(visible().isEmpty)

        h.clock.advance(by: 1)
        let attachment = NotificationAttachment(title: "Example file", text: "@Demo review",
                                                titleLink: nil, colorHex: nil)
        let server = reply(recId: 0, body: os.body, sequence: 2, attachment: attachment)
        func complete() -> [BoardEffect] {
            switch entry {
            case .explicitCorrelation: engine.correlateReply(server, with: os.id)
            case .dualDelivery: engine.show(server)
            }
        }
        try #require(server.priority == .mention && os.priority == .group)
        if replay {
            #expect(!engine.replayNotification(id: os.id).contains(.playHighPrioritySound))
            try #require(visible().map(\.id) == [os.id])
        }

        let effects = complete()
        #expect(effects.filter { $0 == .playHighPrioritySound }.count == (replay ? 0 : 1))
        #expect(effects.filter { $0 == .notifyPromotedToMention }.count == (replay ? 0 : 1))
        let row = try #require(visible().first { $0.id == os.id })
        #expect(row.priority == .mention && row.channelSeq == 2)
        #expect(row.attachment == attachment && row.deliveredDate == os.deliveredDate)
        if !replay {
            #expect(engine.snapshot.snoozedCards.isEmpty)
            #expect(Set(visible().map(\.id)) == [older.id, os.id])
            #expect(visible().count == 2)
            if pinned { #expect(engine.snapshot.cards.filter(\.isPinned).count == 1) }
            let duplicate = complete()
            #expect(!duplicate.contains(.notifyPromotedToMention))
            #expect(!duplicate.contains(.playHighPrioritySound))
            #expect(presented(duplicate).isEmpty)
            return
        }

        #expect(presented(effects).isEmpty)
        #expect(!effects.contains { if case .scheduleNextSnoozeWake = $0 { true } else { false } })
        #expect(visible().map(\.id) == [os.id])
        if mode == .banner { #expect(effects.contains(.updateBanner(row))) }
        let retained = try #require(engine.snapshot.snoozedCards.first)
        #expect(engine.snapshot.snoozedCards.count == 1)
        #expect(retained.id == original.id && retained.wakeAt == original.wakeAt && retained.card.isPinned == pinned)
        #expect(Set(retained.card.messages.map(\.id)) == [older.id, os.id])
        let snoozed = try #require(retained.card.messages.first { $0.id == os.id })
        #expect(snoozed.priority == .mention && snoozed.channelSeq == 2 && snoozed.attachment == attachment)

        let duplicate = complete()
        #expect(!duplicate.contains(.notifyPromotedToMention))
        #expect(!duplicate.contains(.playHighPrioritySound))
        #expect(presented(duplicate).isEmpty)
        #expect(engine.snapshot.snoozedCards == [retained])
        #expect(visible().map(\.id) == [os.id])

        h.clock.advance(by: 1)
        let fresh = reply(recId: 3, body: "@Demo New unread reply", sequence: 3)
        let arrival = engine.show(fresh)
        #expect(arrival.filter { $0 == .playHighPrioritySound }.count == 1)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(Set(visible().map(\.id)) == [older.id, os.id, fresh.id])
        #expect(visible().count == 3)
        #expect(visible().first { $0.id == os.id }?.attachment == attachment)
        if pinned { #expect(engine.snapshot.cards.filter(\.isPinned).count == 1) }
    }

    enum VerifiedRoomSnoozeOutcome: CaseIterable {
        case unread, duplicateSequence, olderSequence, read, filtered, replay, paused, pausedArrival, locked
        case otherRoom, otherAccount, sameReceipt, noSequence
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], VerifiedRoomSnoozeOutcome.allCases)
    func lateVerifiedRoomArrivalWakesSnooze(mode: DisplayMode, outcome: VerifiedRoomSnoozeOutcome) throws {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, toastDuration: 0,
                                                       mutedKeywords: ["Exclude this note"]), readSyncWatcher: watcher)
        let engine = h.engine
        func notification(_ record: Int64, channel: String? = nil, sequence: Int64? = nil,
                          generation: UInt64 = 0) -> DoorayNotification {
            let title = record == 1 && outcome == .unread ? "Previous Room Name" : "Example Room"
            var message = DoorayNotification(recId: record, title: title, subtitle: nil,
                                             body: "Note \(record)", sender: "Sender", priority: .group,
                                             deliveredDate: h.clock.now(), isTest: false, channelId: channel,
                                             channelSeq: sequence)
            message.roomReadAccountGeneration = generation
            return message
        }
        func active() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        let first = outcome == .sameReceipt ? notification(1)
            : notification(1, channel: "201", sequence: outcome == .read ? nil : 5)
        engine.show(first)
        let snoozeID = mode == .banner ? first.id : try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: snoozeID, duration: 60)
        let original = try #require(engine.snapshot.snoozedCards.first)
        if outcome != .unread { h.clock.advance(by: 1) }
        let generation: UInt64 = outcome == .otherAccount ? 1 : 0
        let receipt = outcome == .sameReceipt ? first : notification(2, generation: generation)
        if outcome == .pausedArrival { h.store.update { $0.isPaused = true } }
        if outcome != .sameReceipt { engine.show(receipt) }
        if outcome == .paused { h.store.update { $0.isPaused = true } }
        if outcome == .replay {
            let cardID = mode == .banner ? receipt.id : try #require(engine.snapshot.cards.first?.id)
            engine.dismissCard(cardId: cardID)
            engine.replayNotification(id: receipt.id)
        }
        if outcome == .read {
            engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 6, unsequencedThrough: nil)],
                                 tenantHost: nil, accountGeneration: 0)
        }
        if outcome == .locked { engine.setScreenLocked(true) }
        try #require(engine.snapshot.snoozedCards == [original])
        let wasActive = outcome != .pausedArrival && outcome != .sameReceipt && !(outcome == .locked && mode == .banner)
        try #require(active().map(\.id) == (wasActive ? [receipt.id] : []))
        let sequence: Int64?
        switch outcome {
        case .noSequence: sequence = nil
        case .duplicateSequence: sequence = 5
        case .olderSequence: sequence = 4
        default: sequence = 6
        }
        var verified = notification(0, channel: outcome == .otherRoom ? "202" : "201",
                                    sequence: sequence, generation: generation)
        if outcome == .filtered {
            verified.attachment = NotificationAttachment(title: "Exclude this note", text: nil, titleLink: nil, colorHex: nil)
        }

        let effects = engine.correlateReply(verified, with: receipt.id)
        let staysActive = wasActive && outcome != .read && outcome != .filtered
        if outcome == .unread {
            #expect(engine.snapshot.snoozedCards.isEmpty)
            #expect(effects.contains(.scheduleNextSnoozeWake(at: nil)))
            #expect(Set(active().map(\.id)) == [first.id, receipt.id])
            #expect(active().count == 2)
            #expect(Set(presented(effects)) == (mode == .banner ? [first.id] : []))
            if mode == .dedicatedBoard {
                #expect(engine.snapshot.cards.count == 1)
                #expect(effects.last { if case .renderBoard = $0 { return true }; return false } == .renderBoard(engine.snapshot))
            } else {
                let updated = try #require(effects.firstIndex {
                    if case .updateBanner(let row) = $0 { return row.id == receipt.id }; return false
                })
                let restored = try #require(effects.firstIndex {
                    if case .showBanner(let row) = $0 { return row.id == first.id }; return false
                })
                #expect(updated < restored)
            }
            let id = mode == .banner ? receipt.id : try #require(engine.snapshot.cards.first?.id)
            engine.snoozeCard(cardId: id, duration: 120)
        } else {
            #expect(engine.snapshot.snoozedCards.map(\.wakeAt) == [original.wakeAt])
            #expect(presented(effects).isEmpty)
            #expect(active().map(\.id) == (staysActive ? [receipt.id] : []))
        }
        if staysActive {
            let resolved = outcome == .unread
                ? engine.snapshot.snoozedCards.flatMap(\.card.messages).first { $0.id == receipt.id }
                : active().first
            #expect(resolved?.channelId == verified.channelId)
            #expect(resolved?.channelSeq == verified.channelSeq)
        }
        let snoozes = engine.snapshot.snoozedCards
        let duplicate = engine.correlateReply(verified, with: receipt.id)
        #expect(presented(duplicate).isEmpty)
        #expect(engine.snapshot.snoozedCards == snoozes)
        #expect(!effects.contains(.notifyPromotedToMention))
    }

    @Test(arguments: [false, true])
    func lateVerifiedRoomArrivalRestoresPinnedBannerOnlyWithBoardCapacity(fullBoard: Bool) throws {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, toastDuration: 0),
                            readSyncWatcher: watcher)
        let engine = h.engine
        var first = makeNotif(recId: 1, title: "Example Room", body: "Sender: Earlier note",
                              deliveredDate: h.clock.now(), channelId: "201")
        first.roomReadAccountGeneration = 0
        first.channelSeq = 5
        engine.show(first)
        let firstCard = try #require(engine.snapshot.cards.first?.id)
        engine.togglePin(cardId: firstCard)
        engine.snoozeCard(cardId: firstCard, duration: 60)
        let original = try #require(engine.snapshot.snoozedCards.first)
        let pins = try fillPinnedBoard(engine, now: h.clock.now(), count: fullBoard ? 30 : 29)
        engine.setDisplayMode(.banner)
        h.clock.advance(by: 1)
        var receipt = makeNotif(recId: 2, title: first.title, body: "Sender: Later note", deliveredDate: h.clock.now())
        receipt.roomReadAccountGeneration = 0
        engine.show(receipt)
        var verified = DoorayNotification(recId: 0, title: receipt.title, subtitle: nil, body: receipt.cleanBody,
                                         sender: receipt.sender, priority: .group, deliveredDate: receipt.deliveredDate,
                                         isTest: false, channelId: "201", channelSeq: 6)
        verified.roomReadAccountGeneration = 0

        let effects = engine.correlateReply(verified, with: receipt.id)
        #expect(presented(effects) == (fullBoard ? [] : [first.id]))
        #expect(Set(engine.bannerNotifications.map(\.id)) == (fullBoard ? [receipt.id] : [receipt.id, first.id]))
        #expect(engine.snapshot.snoozedCards == (fullBoard ? [original] : []))
        #expect(Set(engine.snapshot.cards.map(\.id)) == (fullBoard ? pins : pins.union([firstCard])))
        #expect(engine.snapshot.cards.allSatisfy { $0.isPinned })
    }

    @Test(arguments: ["muted split", "muted single", "unmuted split"])
    func undoCorrelatedMuteKeepsDistinctCardIDs(scenario: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let title = "Ops | Status"
        let room = makeNotif(recId: 1, title: title, body: "Dana: Room note",
                             deliveredDate: h.clock.now(), channelId: "101")
        let unresolved = makeNotif(recId: 2, title: title, body: "Lee: Thread note",
                                   deliveredDate: h.clock.now().addingTimeInterval(1))
        let hasSurvivor = scenario != "muted single"
        let isMuted = scenario != "unmuted split"
        if isMuted { h.engine.hideChannel(title: "Ops") }
        h.engine.showBatch(hasSurvivor ? [room, unresolved] : [unresolved])
        try #require(h.engine.snapshot.cards.map { $0.messages.map(\.id) }
            == [hasSurvivor ? [unresolved.id, room.id] : [unresolved.id]])
        let originalID = try #require(h.engine.snapshot.cards.first?.id)
        let thread = ThreadIdentity(channelId: "202", parentRoom: "Ops", topic: "Status")
        let reply = DoorayNotification(recId: 0, title: title, subtitle: nil, body: unresolved.cleanBody,
                                       sender: "Lee", deliveredDate: unresolved.deliveredDate,
                                       isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 5)

        _ = h.engine.correlateReply(reply, with: unresolved.id)
        if isMuted {
            try #require(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == (hasSurvivor ? [room.id] : []))
            h.engine.undoMuteChannel(title: "Ops")
        }

        let cards = h.engine.snapshot.cards
        let restored = try #require(cards.first { $0.messages.map(\.id) == [unresolved.id] })
        #expect(restored.thread == thread)
        if hasSurvivor {
            let survivor = try #require(cards.first { $0.messages.map(\.id) == [room.id] })
            #expect(survivor.channelId == "101")
            if isMuted { #expect(survivor.id == originalID) }
            #expect(restored.id != survivor.id)
        } else {
            #expect(cards.count == 1)
        }
    }

    @Test func replayOverflowDoesNotInventReceipts() throws {
        let h = makeHarness()
        let items = (1...9).map { i in
            DoorayNotification(
                recId: Int64(i), title: "Demo", subtitle: nil, body: "Notice \(i)",
                deliveredDate: h.clock.now().addingTimeInterval(Double(i)), isTest: false, channelId: "201"
            )
        }
        h.engine.showBatch(items, bypassFilter: false)
        for selected in [items[0], items[0], items[1], items[0]] {
            h.engine.replayNotification(id: selected.id)
            let card = try #require(h.engine.snapshot.cards.first)
            #expect(card.messages.count == 8)
            #expect(card.overflowMessageCount == 1)
            #expect(card.messages.last?.id == selected.id)
            #expect(card.messages.last?.deliveredDate == selected.deliveredDate)
            #expect(h.engine.snapshot.recentNotifications.map(\.id) == items.reversed().map(\.id))
        }
    }

    enum UnreadCapacityCase: CaseIterable {
        case visibleOnly, overflow, replay
    }

    @Test(arguments: UnreadCapacityCase.allCases)
    func autoExpiryUsesOverflowedUnreadDeliveryDates(scenario: UnreadCapacityCase) throws {
        let settings = SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll,
            autoExpireOption: .minutes30, keepHighPriorityOnAutoExpire: false
        )
        let h = makeHarness(settings: settings)
        let initial = h.clock.now()
        let old = makeNotif(recId: 1, title: "Example", body: "Sender: Old",
                            deliveredDate: initial, channelId: "201")
        h.engine.show(old)
        h.clock.advance(by: 10 * 60)
        let freshCount = scenario == .visibleOnly ? 7 : 8
        let fresh = (1...freshCount).map { index in
            makeNotif(recId: Int64(index + 1), title: old.title, body: "Sender: Fresh \(index)",
                      deliveredDate: h.clock.now(), channelId: old.channelId)
        }
        h.engine.showBatch(fresh)
        let before = try #require(h.engine.snapshot.cards.first)
        try #require(before.totalMessageCount == freshCount + 1)
        try #require(before.messages.contains { $0.id == old.id } == (scenario == .visibleOnly))
        h.clock.advance(by: 21 * 60)

        if scenario == .replay {
            h.engine.replayNotification(id: old.id)
            try #require(h.engine.snapshot.cards.first?.messages.contains { $0.id == old.id } == true)
            let graceExpiry = h.clock.now().addingTimeInterval(30 * 60 + 1)
            #expect(h.engine.nextAutoExpireDate(settings: settings, now: h.clock.now()) == graceExpiry)
            h.engine.pruneExpiredNotifications()
            #expect(h.engine.snapshot.cards.first?.totalMessageCount == freshCount + 1)
            h.clock.advance(by: 30 * 60 + 1)
            h.engine.pruneExpiredNotifications()
            #expect(h.engine.snapshot.cards.isEmpty)
            return
        }

        #expect(h.engine.nextAutoExpireDate(settings: settings, now: h.clock.now()) ==
            initial.addingTimeInterval(30 * 60 + 1))
        h.engine.pruneExpiredNotifications()
        let after = try #require(h.engine.snapshot.cards.first)
        #expect(after.totalMessageCount == freshCount)
        #expect(Set(after.messages.map(\.id)) == Set(fresh.map(\.id)))
        #expect(h.engine.nextAutoExpireDate(settings: settings, now: h.clock.now()) ==
            initial.addingTimeInterval(40 * 60 + 1))
    }

    @Test(arguments: UnreadCapacityCase.allCases)
    func lateAttachmentExclusionPreservesUnrelatedUnread(scenario: UnreadCapacityCase) throws {
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mutedKeywords: ["[ad]"]
        ))
        let initial = h.clock.now()
        let siblingCount = scenario == .visibleOnly ? 7 : 8
        let siblings = (1...siblingCount).map { index in
            makeNotif(recId: Int64(index), title: "Example", body: "Sender: Message \(index)",
                      deliveredDate: initial.addingTimeInterval(Double(index)), channelId: "201")
        }
        let target = makeNotif(recId: 20, title: "Example", body: "사진을 보냈습니다.",
                               deliveredDate: initial.addingTimeInterval(20), channelId: "201")
        let delivery = h.engine.showBatch(siblings + [target])
        try #require(delivery.contains(.requestAttachmentEnrichment(notification: target, channelId: "201")))
        if scenario == .replay {
            h.engine.replayNotification(id: siblings[0].id)
        }
        let before = try #require(h.engine.snapshot.cards.first)
        try #require(before.totalMessageCount == siblingCount + 1)
        try #require(before.messages.contains { $0.id == target.id })
        try #require(before.messages.contains { $0.id == siblings[0].id } == (scenario != .overflow))

        let result = h.engine.applyAttachment(
            notificationId: target.id, channelId: target.channelId,
            attachment: NotificationAttachment(title: "[ad] Renewal", text: nil, titleLink: nil, colorHex: nil)
        )
        #expect(result.applied)
        let after = try #require(h.engine.snapshot.cards.first)
        #expect(after.totalMessageCount == siblingCount)
        #expect(!after.messages.contains { $0.id == target.id })
        let survivingVisible = Set(before.messages.map(\.id)).subtracting([target.id])
        #expect(survivingVisible.isSubset(of: Set(after.messages.map(\.id))))
    }

    @Test func boundedAllReadPreservesNewerOverflowAfterReplay() throws {
        let h = makeHarness()
        let items = (1...9).map { index in
            makeNotif(recId: Int64(index), title: "Example", body: "Sender: Message \(index)",
                      deliveredDate: h.clock.now().addingTimeInterval(Double(index)), channelId: "201")
        }
        h.engine.showBatch(items)
        h.engine.replayNotification(id: items[0].id)
        let before = try #require(h.engine.snapshot.cards.first)
        try #require(before.totalMessageCount == 9)
        try #require(Set(before.messages.map(\.id)) == Set(([items[0]] + items.dropFirst(2)).map(\.id)))

        h.engine.markAllRead(before: items[0].deliveredDate)

        let after = try #require(h.engine.snapshot.cards.first)
        #expect(after.messages.allSatisfy { $0.deliveredDate > items[0].deliveredDate })
        #expect(after.totalMessageCount == 8)
        #expect(h.engine.snapshot.recentNotifications.map(\.id) == items.reversed().map(\.id))
        h.engine.markAllRead()
        #expect(h.engine.snapshot.cards.isEmpty)
    }

    @Test(arguments: [false, true])
    func bannerCapacitySurvivesCorrelatedConversationSplit(hidden: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let time = h.clock.now()
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "Example", topic: "Thread")
        let first = makeNotif(recId: 1, title: "Example | Thread", body: "Sender: First message",
                              deliveredDate: time)
        let second = makeNotif(recId: 2, title: first.title, body: "Sender: Second message",
                               deliveredDate: time.addingTimeInterval(1))
        let others = (3...5).map { index in
            makeNotif(recId: Int64(index), title: "Room \(index)", body: "Sender: Message \(index)",
                      deliveredDate: time.addingTimeInterval(Double(index)), channelId: String(index))
        }
        h.engine.showBatch([first, second] + others)
        try #require(h.engine.visibleCount == 4)
        try #require(h.engine.bannerNotifications.count == 5)
        if hidden { _ = h.engine.setBannerStackHidden(true) }

        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: first.title, subtitle: nil, body: "First message",
            deliveredDate: time, isTest: false, channelId: thread.channelId, rule: MentionRule(),
            explicitSender: "Sender", inferSenderFromBody: false, thread: thread, channelSeq: 1
        )
        let effects = h.engine.correlateReply(reply, with: first.id)

        #expect(h.engine.snapshot.recentNotifications.first { $0.id == first.id }?.thread == thread)
        #expect(h.engine.visibleCount == 4)
        #expect(effects.contains { if case .dismissBanner = $0 { return true }; return false } == !hidden)
        if !hidden { _ = h.engine.setBannerStackHidden(true) }
        let revealed = h.engine.setBannerStackHidden(false).compactMap { effect -> DoorayNotification? in
            if case let .showBanner(notification) = effect { return notification }
            return nil
        }
        #expect(BoardEngine.groupBanners(revealed).count == 4)

        _ = h.engine.applyFilterChanges()
        #expect(h.engine.visibleCount == 4)
    }

    @Test(arguments: [false, true], [false, true])
    func bannerRecallOnlyShowsDisappearedAlerts(dismissOlder: Bool, hideStack: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let time = h.clock.now()
        let older = makeNotif(recId: 1, title: "Older", body: "Sender: first", deliveredDate: time, channelId: "100")
        let newer = makeNotif(recId: 2, title: "Newer", body: "Sender: second", deliveredDate: time.addingTimeInterval(1), channelId: "200")
        h.engine.showBatch([older, newer])
        if dismissOlder {
            h.engine.dismissBanner(notificationId: older.id)
        }

        if hideStack {
            _ = h.engine.setBannerStackHidden(true)
        }

        let history = h.engine.recentHistory()
        try #require(history.first { $0.id == older.id }?.isCurrentlyVisible == !dismissOlder)
        try #require(history.first { $0.id == newer.id }?.isCurrentlyVisible == true)
        #expect(h.engine.nextDisappearedReplayCandidate()?.title == (dismissOlder ? "Older" : nil))

        let effects = h.engine.replayLatest()
        let shownTitles = effects.compactMap { effect -> String? in
            if case let .showBanner(item) = effect { return item.title }
            return nil
        }
        #expect(shownTitles == (dismissOlder ? (hideStack ? ["Newer", "Older"] : ["Older"]) : []))
        #expect(h.engine.snapshot.isBannerStackHidden == (hideStack && !dismissOlder))
    }

    @Test func recentPresentedBannerVisibilityDistinguishesDatabaseEpochs() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let now = h.clock.now()
        var older = makeNotif(recId: 1, title: "Older", body: "Sender: first", deliveredDate: now, channelId: "100")
        older.osDatabaseEpoch = UUID()
        var newer = makeNotif(recId: 1, title: "Newer", body: "Sender: second", deliveredDate: now.addingTimeInterval(1), channelId: "200")
        newer.osDatabaseEpoch = UUID()
        h.engine.show(older)
        h.engine.dismissBanner(notificationId: older.id)
        h.engine.show(newer)

        try #require(h.engine.bannerNotifications.map(\.id) == [newer.id])
        let localHistory = h.engine.recentHistory()
        try #require(localHistory.map(\.id) == [newer.id, older.id])
        #expect(localHistory.map(\.isCurrentlyVisible) == [true, false])
        #expect(h.engine.recentHistory(presentedBanners: []).map(\.isCurrentlyVisible) == [false, false])

        var presentedCopy = makeNotif(recId: newer.recId, title: newer.title, body: newer.body,
                                     deliveredDate: newer.deliveredDate, channelId: newer.channelId)
        presentedCopy.osDatabaseEpoch = newer.osDatabaseEpoch
        for presentedBanner in [newer, presentedCopy] {
            let history = h.engine.recentHistory(presentedBanners: [presentedBanner])
            #expect(history.map(\.isCurrentlyVisible) == [true, false])
        }
        #expect(h.engine.nextDisappearedReplayCandidate()?.id == older.id)
        #expect(presented(h.engine.replayNotification(id: older.id)) == [older.id])
    }

    @Test(arguments: [true, false])
    func openTopPriorityInBannerModePrefersUnreadBoardDM(retainDM: Bool) throws {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, doorayMemberId: "123456", useDeepLinkOnCardClick: true)
        )
        let now = h.clock.now()
        let dm = makeNotif(recId: 21, title: "이디자인", body: "안 읽은 DM", deliveredDate: now, channelId: "2021")
        h.engine.show(dm)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        _ = h.engine.setDisplayMode(.banner)
        if !retainDM { _ = h.engine.dismissCard(cardId: cardID) }
        let group = makeNotif(recId: 22, title: "일반방", body: "박리드: 새 알림",
                              deliveredDate: now.addingTimeInterval(1), channelId: "2022")
        h.engine.show(group)
        try #require(h.engine.bannerNotifications.map(\.priority) == [.group])
        try #require(h.engine.snapshot.cards.map(\.highestPriority) == (retainDM ? [.dm] : []))

        let (activated, effects) = h.engine.openTopPriorityCard(topmostBannerId: group.id)
        let openedPaths = effects.compactMap { effect -> String? in
            switch effect {
            case .executeActivation(.openDeepLink(let url)) where retainDM: return url.path
            case .executeBannerActivation(.openDeepLink(let url), group.id) where !retainDM: return url.path
            default: return nil
            }
        }
        #expect(activated)
        #expect(openedPaths == ["/messenger/channel/\(retainDM ? "2021" : "2022")"])
    }

    @Test func openTopPriorityInBannerModeFallsBackToRetainedGroupWithoutBanners() throws {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, doorayMemberId: "123456", useDeepLinkOnCardClick: true)
        )
        let group = DoorayNotification(recId: 22, title: "Project", subtitle: nil, body: "New message",
                                       priority: .group, deliveredDate: h.clock.now(), isTest: false, channelId: "2022")
        h.engine.show(group)
        h.engine.setDisplayMode(.banner)
        try #require(h.engine.snapshot.displayMode == .banner)
        try #require(h.engine.bannerNotifications.isEmpty)
        try #require(h.engine.snapshot.cards.map(\.highestPriority) == [.group])

        let (activated, effects) = h.engine.openTopPriorityCard()
        let openedPaths = effects.compactMap { effect -> String? in
            if case .executeActivation(.openDeepLink(let url)) = effect { return url.path }
            return nil
        }
        #expect(activated)
        #expect(openedPaths == ["/messenger/channel/2022"])
    }

    @Test func coreReviewOpeningWokenBannerAttachmentStaysDismissedAcrossModeSwitch() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let engine = h.engine
        let attachment = NotificationAttachment(title: "Report", text: nil,
                                  titleLink: "https://example.invalid/report", colorHex: nil)
        let message = makeNotif(recId: 1, title: "Example", body: "Sender: Report",
                                deliveredDate: h.clock.now(), channelId: "123", attachment: attachment)
        engine.show(message)
        engine.snoozeCard(cardId: message.id, duration: 60)
        let snoozedID = try #require(engine.snapshot.snoozedCards.first?.id)
        engine.wakeSnoozedCard(cardId: snoozedID)
        try #require(engine.bannerNotifications.map(\.id) == [message.id])
        let effects = engine.bannerActivationDidSucceed(notificationId: message.id)
        #expect(effects.contains(.dismissBanner(message.id)))
        #expect(engine.bannerNotifications.isEmpty)
        #expect(engine.bannerActivationDidSucceed(notificationId: message.id).isEmpty)
        #expect(engine.snapshot.dailyHandledCount == 1)
        engine.switchDisplayMode()

        #expect(engine.snapshot.displayMode == .dedicatedBoard)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.recId).isEmpty)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner],
          ["Run `key: value`", "Run ``key: value``", "Run ```key: value```", "Run ````key: value````"])
    func inlineCodeColonKeepsSenderlessDMVisible(mode: DisplayMode, body: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       includeChannelMention: false, mentionKeywords: []))
        let item = makeNotif(recId: 71, title: "Mina", body: body, deliveredDate: h.clock.now())
        let group = makeNotif(recId: 72, title: "Release Room", body: "Alex: \(body)", deliveredDate: h.clock.now())
        #expect(group.sender == "Alex")
        #expect(group.cleanBody == body)
        #expect(group.priority == .group)

        let effects = h.engine.show(item) + h.engine.show(group)
        let visible = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.id) == [item.id])
        let dm = try #require(visible.first)
        #expect(dm.sender == nil)
        #expect(dm.cleanBody == body)
        #expect(dm.priority == .dm)
        if mode == .banner {
            #expect(presented(effects) == [item.id])
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func filteredOSCopyDoesNotSwallowThreadAttachmentMention(mode: DisplayMode) {
        let rule = MentionRule(keywords: ["@담당"])
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: rule.keywords))
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let item = makeNotif(recId: 71, title: "Example | Topic", body: "Sender: Review the release",
                             deliveredDate: h.clock.now(), channelId: thread.channelId, rule: rule)
        let attachment = NotificationAttachment(title: nil, text: "@담당 확인 요청", titleLink: nil, colorHex: nil)
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: item.title, subtitle: nil, body: item.cleanBody, deliveredDate: item.deliveredDate,
            isTest: false, channelId: thread.channelId, attachment: attachment, rule: rule,
            explicitSender: "Sender", thread: thread, channelSeq: 2
        )
        let first = h.engine.show(item)
        #expect(!first.contains { if case .requestAttachmentEnrichment = $0 { return true }; return false })
        #expect(h.engine.visibleCount == 0)

        _ = h.engine.correlateReply(reply, with: item.id)

        let visible = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.id) == [item.id])
        #expect(visible.first?.channelSeq == 2)
        #expect(visible.first?.attachment == attachment)
    }


    enum DirectMentionSuppression: CaseIterable {
        case dismissed, cleared, hiddenParent, threadRead, channelRead, allRead, readBeforeDelivery, noOSDelivery, noDirectEvidence
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], DirectMentionSuppression.allCases)
    func lateDirectMentionDoesNotReviveSuppressedReply(mode: DisplayMode, suppression: DirectMentionSuppression) throws {
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let readSync = StubReadSyncWatcher()
        readSync.alreadyReadHandler = { _, _, _ in suppression == .readBeforeDelivery }
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: mode,
            hiddenChannelTitles: suppression == .hiddenParent ? [thread.parentRoom] : [],
            mutedKeywords: suppression == .dismissed ? [] : ["draft"]
        ), readSyncWatcher: readSync)
        let os = makeNotif(recId: 1, title: "Example | Topic", body: "Sender: draft review",
                           deliveredDate: h.clock.now(), channelId: thread.channelId)
        if suppression != .noOSDelivery { h.engine.show(os) }

        switch suppression {
        case .dismissed:
            try #require(h.engine.visibleCount == 1)
            if mode == .banner {
                h.engine.dismissBanner(notificationId: os.id)
            } else {
                h.engine.dismissCard(cardId: try #require(h.engine.snapshot.cards.first?.id))
            }
        case .cleared:
            h.engine.dismissAll()
        case .threadRead:
            h.engine.markThreadRead(channelId: thread.channelId, through: 1)
        case .channelRead:
            h.engine.markChannelRead(channelId: thread.channelId, knownTitles: [os.title], before: os.deliveredDate)
        case .allRead:
            h.engine.markAllRead(before: os.deliveredDate)
        default: break
        }
        try #require(h.engine.visibleCount == 0)

        var reply = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "draft review", sender: "Sender", priority: .mention,
            deliveredDate: os.deliveredDate, isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 1
        )
        reply.hasDirectMemberMention = suppression != .noDirectEvidence
        let effects = h.engine.confirmThreads([thread]) + h.engine.correlateReply(reply, with: os.id)

        #expect(h.engine.visibleCount == 0)
        #expect(presented(effects).isEmpty)
        if suppression != .dismissed { #expect(h.engine.snapshot.recentNotifications.isEmpty) }
    }

    @Test(arguments: [false, true])
    func directMentionCorrelationRespectsPausedOrHiddenBanners(paused: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, isPaused: paused, mutedKeywords: ["draft"]))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 2, title: "Example | Topic", body: "Sender: draft review",
                           deliveredDate: h.clock.now(), channelId: thread.channelId)
        if !paused {
            let existing = makeNotif(recId: 1, title: "Other", body: "Sender: earlier alert",
                                     deliveredDate: h.clock.now(), channelId: "456")
            engine.show(existing)
            try #require(engine.setBannerStackHidden(true) == [.dismissAllBanners])
        }
        engine.show(os)
        try #require(!engine.snapshot.recentNotifications.contains { $0.id == os.id })

        var reply = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "draft review", sender: "Sender", priority: .mention,
            deliveredDate: os.deliveredDate, isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 1
        )
        reply.hasDirectMemberMention = true
        let effects = engine.confirmThreads([thread]) + engine.correlateReply(reply, with: os.id)

        #expect(presented(effects).isEmpty)
        #expect(engine.snapshot.recentNotifications.first { $0.id == os.id }?.priority == .mention)
        if paused {
            #expect(engine.snapshot.pausedArrivalCount == 1)
            #expect(engine.bannerNotifications.isEmpty)
        } else {
            #expect(engine.snapshot.isBannerStackHidden)
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func coreReviewCorrelatedReplyRespectsMutedKeyword(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, mutedKeywords: ["draft"]))
        let engine = h.engine
        let now = h.clock.now()
        let thread = ThreadIdentity(channelId: "123", parentChannelId: "456", parentRoom: "Example", topic: "Topic")
        let placeholder = makeNotif(recId: 1, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                                    deliveredDate: now, channelId: thread.channelId)
        let reply = DoorayNotification(
            recId: 0, title: placeholder.title, subtitle: nil, body: "[사진] draft.png", sender: "Sender",
            deliveredDate: now, isTest: false, channelId: thread.channelId, thread: thread,
            channelLogId: "900", channelSeq: 1
        )
        func visibleMessages() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        engine.confirmThreads([thread])
        engine.show(placeholder)
        try #require(visibleMessages().map(\.id) == [placeholder.id])

        _ = engine.correlateReply(reply, with: placeholder.id)

        #expect(visibleMessages().map(\.cleanBody).isEmpty)
    }

    @Test(arguments: DisplayMode.allCases, [FilterMode.humanOnly, .priorityAll])
    func pausedCatchUpHonorsBroadcastFilter(mode: DisplayMode, filter: FilterMode) throws {
        try checkPausedCatchUpBroadcast(mode: mode, filter: filter, sameBroadcast: true)
        try checkPausedCatchUpBroadcast(mode: mode, filter: filter, sameBroadcast: false)
    }

    private func checkPausedCatchUpBroadcast(mode: DisplayMode, filter: FilterMode, sameBroadcast: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: filter, isPaused: true))
        let first = makeNotif(
            recId: 530, title: "Room A", body: "커스텀알람", deliveredDate: h.clock.now(), channelId: "9101"
        )
        _ = h.engine.show(first)
        try #require(h.engine.snapshot.pausedArrivalCount == 1)
        h.clock.advance(by: 2)
        let second = makeNotif(
            recId: 531, title: "Room B", body: sameBroadcast ? first.body : "별도알람",
            deliveredDate: h.clock.now(), channelId: "9102"
        )
        _ = h.engine.show(second)
        let firstPriority = h.engine.snapshot.recentNotifications.first { $0.id == first.id }?.priority
        try #require(firstPriority == (sameBroadcast ? .bot : .dm))
        let excluded = sameBroadcast && filter == .humanOnly
        #expect(h.engine.snapshot.pausedArrivalCount == (excluded ? 0 : 2))
        _ = h.store.update { $0.isPaused = false }

        let effects = h.engine.openPausedArrivals()
        let shown = mode == .banner ? effects.compactMap {
            if case .showBanner(let item) = $0 { return item }
            return nil
        } : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(shown.map(\.title).sorted() == (excluded ? [] : ["Room A", "Room B"]))
        #expect(shown.allSatisfy { $0.priority == (sameBroadcast ? .bot : .dm) })
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
    }

    @Test(arguments: DisplayMode.allCases, ["Dooray! Test", "[TENANT] Dooray! Test", "Monitor Alerts", "Weekly Updates"])
    func humanOnlyShowsConfirmedHumanThreadReplies(mode: DisplayMode, room: String) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .humanOnly))
        let thread = ThreadIdentity(channelId: "9101", parentChannelId: "9100", parentRoom: room, topic: "Review")
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: "\(thread.parentRoom) | \(thread.topic)", subtitle: nil, body: "I reviewed the draft.",
            deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId, rule: MentionRule(),
            explicitSender: "Alex", inferSenderFromBody: false, thread: thread, channelSeq: 3
        )

        let effects = h.engine.show(reply)
        switch mode {
        case .dedicatedBoard:
            #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == [reply.id])
        case .banner:
            #expect(presented(effects) == [reply.id])
        }
        #expect(h.engine.snapshot.recentNotifications.first?.priority == .group)
    }

    @Test(arguments: DisplayMode.allCases, [false, true])
    func humanOnlyPrunesReclassifiedBroadcast(mode: DisplayMode, paused: Bool) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .humanOnly))
        let first = makeNotif(
            recId: 530, title: "일반채널A", body: "커스텀알람", deliveredDate: h.clock.now(), channelId: "9101"
        )
        let firstEffects = h.engine.show(first)
        if mode == .banner {
            #expect(presented(firstEffects) == [first.id])
        }
        #expect(h.engine.visibleCount == 1)
        _ = h.store.update { $0.isPaused = paused }
        h.clock.advance(by: 2)
        let second = makeNotif(
            recId: 531, title: "일반채널B", body: "커스텀알람", deliveredDate: h.clock.now(), channelId: "9102"
        )

        let effects = h.engine.show(second)
        #expect(effects.contains { effect in
            if case let .requestAttachmentEnrichment(notification, channelId) = effect {
                return notification.id == first.id && channelId == "9101"
            }
            return false
        })
        let empty = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil)
        let completion = h.engine.applyAttachment(notificationId: first.id, channelId: first.channelId, attachment: empty)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == first.id }?.priority == .bot)
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(h.engine.visibleCount == 0)

        let presentation = effects + completion.effects
        if mode == .dedicatedBoard {
            let renderedTitles = presentation.compactMap { effect -> [String]? in
                if case let .renderBoard(snapshot) = effect { return snapshot.cards.map(\.title) }
                return nil
            }.last
            #expect(renderedTitles == [])
        } else {
            #expect(presentation.contains(.dismissBanner(first.id)))
            #expect(presented(presentation).isEmpty)
        }
    }

    @Test("Cross-room broadcast evidence expires after five elapsed minutes",
          arguments: [-3600.0, 0.0, 3600.0], [300.0, 301.0])
    func broadcastEvidenceUsesElapsedTime(wallAdjustment: TimeInterval, elapsed: TimeInterval) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly))
        let first = makeNotif(recId: 530, title: "Room A", body: "커스텀알람",
                              deliveredDate: h.clock.now(), channelId: "9101")
        _ = h.engine.show(first)
        #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == [first.id])

        h.clock.advance(by: elapsed)
        h.clock.set(h.clock.now().addingTimeInterval(wallAdjustment))
        let second = makeNotif(recId: 531, title: "Room B", body: first.body,
                               deliveredDate: h.clock.now(), channelId: "9102")
        _ = h.engine.show(second)

        let matchesBroadcast = elapsed == 300
        let shown = Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id))
        #expect(shown == (matchesBroadcast ? [] : [first.id, second.id]))
    }

    @Test("Explicit replay does not extend cross-room broadcast evidence",
          arguments: DisplayMode.allCases, [300.0, 301.0])
    func replayDoesNotRefreshBroadcastEvidence(mode: DisplayMode, elapsed: TimeInterval) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .humanOnly))
        func reply(channelId: String, parentChannelId: String, room: String) -> DoorayNotification {
            let thread = ThreadIdentity(channelId: channelId, parentChannelId: parentChannelId,
                                        parentRoom: room, topic: "Review")
            var item = NotificationClassifier.makeNotification(
                recId: 0, title: "\(room) | \(thread.topic)", subtitle: nil, body: "커스텀알람",
                deliveredDate: h.clock.now(), isTest: false, channelId: channelId, rule: MentionRule(),
                inferSenderFromBody: false, thread: thread, channelSeq: 3
            )
            item.tenantHost = "tenant.example"
            return item
        }
        func visibleIDs() -> Set<UUID> {
            if mode == .banner { return Set(h.engine.bannerNotifications.map(\.id)) }
            return Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id))
        }

        let first = reply(channelId: "9101", parentChannelId: "9100", room: "Room A")
        h.engine.show(first)
        try #require(visibleIDs() == [first.id])
        h.engine.dismissVisible()
        try #require(visibleIDs().isEmpty)

        h.clock.advance(by: elapsed)
        let replayEffects = h.engine.replayNotification(id: first.id)
        try #require(visibleIDs() == [first.id])
        if mode == .banner { #expect(presented(replayEffects) == [first.id]) }

        let second = reply(channelId: "9201", parentChannelId: "9200", room: "Room B")
        let effects = h.engine.show(second)
        let matchesBroadcast = elapsed == 300
        #expect(visibleIDs() == (matchesBroadcast ? [] : [first.id, second.id]))
        if mode == .banner {
            #expect(presented(effects) == (matchesBroadcast ? [] : [second.id]))
            #expect(effects.contains(.dismissBanner(first.id)) == matchesBroadcast)
        }
    }

    @Test(arguments: DisplayMode.allCases, ["same room", "distinct ID", "unverified title"])
    func broadcastLearningRequiresRoomIdentity(mode: DisplayMode, scenario: String) throws {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        let resolver = StubDeepLinkResolver(apiHost: "alpha.example")
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: mode, filterMode: .humanOnly),
            deepLinkResolver: resolver,
            readSyncWatcher: watcher
        )
        let title = "일반채널A"
        let body = "커스텀알람"
        let knownRoom = scenario != "unverified title"
        var first = makeNotif(recId: 530, title: title, body: body, deliveredDate: h.clock.now(),
                              channelId: knownRoom ? "9101" : nil)
        first.tenantHost = resolver.apiHost
        h.engine.show(first, bypassFilter: false)
        try #require(h.engine.visibleCount == 1)
        try #require(h.engine.snapshot.recentNotifications.first?.priority == .dm)

        watcher.titleToChannelId[title] = "9101"
        h.engine.backfillChannelId(title: title, channelId: "9101", tenantHost: resolver.apiHost)
        try #require(h.engine.snapshot.recentNotifications.first?.channelId == (knownRoom ? "9101" : nil))

        h.clock.advance(by: 2)
        // Distinct rooms teach broadcast classification only when both room IDs are verified.
        let distinctRoom = scenario == "distinct ID"
        var second = makeNotif(recId: 531, title: title, body: body, deliveredDate: h.clock.now(),
                               channelId: scenario == "same room" ? "9101" : "9102")
        second.tenantHost = resolver.apiHost
        let effects = h.engine.show(second, bypassFilter: false)
        let expectedPriority: PriorityTier = distinctRoom ? .bot : .dm
        let expectedVisibleIDs: Set<UUID> = distinctRoom ? [] : [first.id, second.id]
        #expect(h.engine.snapshot.recentNotifications.first(where: { $0.id == first.id })?.priority == expectedPriority)
        if mode == .banner {
            #expect(presented(effects) == (distinctRoom ? [] : [second.id]))
            #expect(effects.contains(.dismissBanner(first.id)) == distinctRoom)
            #expect(Set(h.engine.bannerNotifications.map(\.id)) == expectedVisibleIDs)
        } else {
            #expect(Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)) == expectedVisibleIDs)
        }
    }

    @Test(arguments: [false, true])
    func vipBannerBroadcastDowngradeUpdatesWithoutReplay(stackHidden: Bool) throws {
        let room = "Deploy room"
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .banner, filterMode: .humanOnly, vipChannelTitles: [room]
        ))
        let first = makeNotif(recId: 1, title: room, body: "커스텀알람",
                              deliveredDate: h.clock.now(), channelId: "9101")
        h.engine.show(first)
        try #require(h.engine.bannerNotifications.map(\.priority) == [.dm])
        if stackHidden { h.engine.setBannerStackHidden(true) }

        h.clock.advance(by: 2)
        let second = makeNotif(recId: 2, title: "Build room", body: first.cleanBody,
                               deliveredDate: h.clock.now(), channelId: "9102")
        let effects = h.engine.show(second)
        #expect(h.engine.bannerNotifications.map(\.id) == [first.id])
        #expect(h.engine.bannerNotifications.map(\.priority) == [.bot])
        let updates = effects.compactMap { effect -> DoorayNotification? in
            if case let .updateBanner(message) = effect { return message }
            return nil
        }
        #expect(updates.map(\.id) == (stackHidden ? [] : [first.id]))
        #expect(updates.map(\.priority) == (stackHidden ? [] : [.bot]))
        #expect(presented(effects).isEmpty)
        #expect(!effects.contains(.dismissBanner(first.id)))
        #expect(h.engine.snapshot.isBannerStackHidden == stackHidden)
    }

    @Test(arguments: [true, false])
    func undoRetainsCorrelatedPhotoFilename(correlateBeforeDismissal: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: now, channelId: thread.channelId)
        let server = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] report.png", sender: "Sender",
            deliveredDate: now.addingTimeInterval(-0.2), isTest: false, channelId: thread.channelId,
            thread: thread, channelLogId: "900", channelSeq: 3
        )

        engine.show(os)
        let cardID = try #require(engine.snapshot.cards.first?.id)
        if correlateBeforeDismissal { _ = engine.correlateReply(server, with: os.id) }
        engine.dismissCard(cardId: cardID)
        if !correlateBeforeDismissal { _ = engine.correlateReply(server, with: os.id) }

        #expect(engine.snapshot.cards.isEmpty)
        let recent = try #require(engine.recentHistory().first)
        #expect(recent.id == os.id && recent.snippet == "[사진] report.png")

        #expect(engine.restoreLastDismissed().restoredTitle != nil)
        let restored = try #require(engine.snapshot.cards.first?.messages.first)
        #expect(restored.id == os.id && restored.deliveredDate == now)
        #expect(restored.cleanBody == "[사진] report.png")
    }

    @Test(arguments: ["matched ID", "inferred", "server first"])
    func sameTitleDeliveriesSplitByVerifiedThread(order: String) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let title = "Ops | Status"
        let threads = ["9101", "9102"].map { ThreadIdentity(channelId: $0, parentRoom: "Ops", topic: "Status") }
        let os = ["Deploy complete", "Rollback ready"].enumerated().map { index, body in
            makeNotif(recId: Int64(index + 1), title: title, body: body,
                      deliveredDate: now.addingTimeInterval(Double(index)))
        }
        let replies = zip(os, threads).map { item, thread in
            DoorayNotification(recId: 0, title: title, subtitle: nil, body: item.cleanBody,
                               deliveredDate: item.deliveredDate.addingTimeInterval(-0.1), isTest: false,
                               channelId: thread.channelId, thread: thread, channelSeq: 5)
        }
        if order == "server first" {
            engine.showBatch(replies + os)
        } else {
            engine.showBatch(os)
            #expect(engine.snapshot.cards.count == 1)
            for (item, reply) in zip(os, replies) {
                if order == "matched ID" { _ = engine.correlateReply(reply, with: item.id) }
                else { engine.show(reply) }
            }
        }
        engine.confirmThreads(threads)

        let firstDeliveries = order == "server first" ? replies : os
        let groups = engine.snapshot.cards.map { $0.messages.map { $0.thread?.channelId } }
        #expect(groups.count == 2 && Set(groups) == Set([["9102"], ["9101"]]))
        for (first, thread) in zip(firstDeliveries, threads) {
            let item = engine.snapshot.cards.flatMap(\.messages).first { $0.thread == thread }
            #expect(item?.id == first.id)
            #expect(item?.deliveredDate == first.deliveredDate)
            #expect(item?.channelSeq == 5)
        }
        engine.markThreadRead(channelId: "9101", through: 5)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [firstDeliveries[1].id])
        #expect(engine.snapshot.dailyHandledCount == 1)
    }

    @Test func dismissedSameTitleDeliveriesUndoAsVerifiedThreads() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let title = "Ops | Status"
        let threads = ["9101", "9102"].map { ThreadIdentity(channelId: $0, parentRoom: "Ops", topic: "Status") }
        let os = ["Deploy complete", "Rollback ready"].enumerated().map { index, body in
            makeNotif(recId: Int64(index + 1), title: title, body: body,
                      deliveredDate: h.clock.now().addingTimeInterval(Double(index)))
        }
        engine.showBatch(os)
        try #require(engine.snapshot.cards.count == 1)
        let card = try #require(engine.snapshot.cards.first)
        engine.dismissCard(cardId: card.id)

        for (item, thread) in zip(os, threads) {
            let reply = DoorayNotification(
                recId: 0, title: title, subtitle: nil, body: item.cleanBody,
                deliveredDate: item.deliveredDate.addingTimeInterval(-0.1), isTest: false,
                channelId: thread.channelId, thread: thread, channelSeq: 5
            )
            _ = engine.correlateReply(reply, with: item.id)
        }
        engine.confirmThreads(threads)
        #expect(engine.snapshot.cards.isEmpty)
        try #require(engine.restoreLastDismissed().restoredTitle == title)
        #expect(engine.snapshot.dismissedHistory.isEmpty)

        let cards = engine.snapshot.cards
        let groups = cards.map { $0.messages.compactMap { $0.thread?.channelId }.sorted() }
            .sorted { $0.lexicographicallyPrecedes($1) }
        #expect(groups == [["9101"], ["9102"]])
        let restored = cards.flatMap(\.messages)
        for (item, thread) in zip(os, threads) {
            let matched = try #require(restored.first { $0.id == item.id })
            #expect(matched.thread == thread && matched.channelSeq == 5)
            #expect(matched.deliveredDate == item.deliveredDate)
        }
    }

    @Test(arguments: [false, true])
    func undoRestoresLateHiddenThreadReplies(correlateBoth: Bool) throws {
        let parent = "Ops"
        let thread = ThreadIdentity(channelId: "9101", parentRoom: parent, topic: "Status")
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let items = (1...2).map { index in
            makeNotif(recId: Int64(index), title: "Ops | Status", body: "Sender: Reply \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index)))
        }

        engine.hideChannel(title: parent)
        engine.showBatch(items)
        try #require(engine.snapshot.cards.count == 1)
        try #require(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == Set(items.map(\.id)))
        for item in items.prefix(correlateBoth ? 2 : 1) {
            let reply = DoorayNotification(
                recId: 0, title: item.title, subtitle: nil, body: item.body, sender: item.sender,
                deliveredDate: item.deliveredDate, isTest: false, channelId: thread.channelId,
                thread: thread, channelSeq: item.recId
            )
            _ = engine.correlateReply(reply, with: item.id)
        }
        let survivingDeliveryIDs = correlateBoth ? [] : [items[1].id]
        try #require(engine.snapshot.cards.flatMap(\.messages).map(\.id) == survivingDeliveryIDs)

        engine.undoMuteChannel(title: parent)

        let cards = engine.snapshot.cards
        let restored = try #require(cards.first { $0.thread == thread })
        let restoredReceiptIDs = restored.messages.map(\.recId).sorted()
        let expectedReceiptIDs: [Int64] = correlateBoth ? [1, 2] : [1]
        #expect(restoredReceiptIDs == expectedReceiptIDs)
        if !correlateBoth {
            let unresolved = try #require(cards.first { $0.thread == nil })
            #expect(unresolved.messages.map(\.id) == [items[1].id])
            #expect(restored.id != unresolved.id)
        }
    }

    @Test(arguments: [true, false], [true, false])
    func latestVerifiedReplyFollowsSequenceAtEqualDates(equalDates: Bool, ascendingArrival: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "Ops", topic: "Status")
        let now = h.clock.now()
        let sequences: [Int64] = ascendingArrival ? [5, 6] : [6, 5]
        for seq in sequences {
            let reply = DoorayNotification(
                recId: 0, title: "Ops | Status", subtitle: nil, body: "Reply \(seq)", sender: "Sender",
                deliveredDate: equalDates || seq == 5 ? now : now.addingTimeInterval(1),
                isTest: false, channelId: thread.channelId, thread: thread, channelSeq: seq
            )
            h.engine.show(reply)
        }
        try #require(h.engine.snapshot.cards.count == 1)
        let messages = try #require(h.engine.snapshot.cards.first?.messages)
        #expect(messages.compactMap(\.channelSeq) == [6, 5])
    }

    @Test(arguments: ["manual", "timer"])
    func snoozedSameTitleDeliveriesWakeAsVerifiedThreads(wake: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let title = "Ops | Status"
        let threads = ["9101", "9102"].map { ThreadIdentity(channelId: $0, parentRoom: "Ops", topic: "Status") }
        let os = ["Deploy complete", "Rollback ready"].enumerated().map { index, body in
            makeNotif(recId: Int64(index + 1), title: title, body: body,
                      deliveredDate: now.addingTimeInterval(Double(index)))
        }

        engine.showBatch(os)
        try #require(engine.snapshot.cards.count == 1)
        let card = try #require(engine.snapshot.cards.first)
        engine.snoozeCard(cardId: card.id, duration: 60)
        for (item, thread) in zip(os, threads) {
            let reply = DoorayNotification(
                recId: 0, title: title, subtitle: nil, body: item.cleanBody,
                deliveredDate: item.deliveredDate.addingTimeInterval(-0.1), isTest: false,
                channelId: thread.channelId, thread: thread, channelSeq: 5
            )
            _ = engine.correlateReply(reply, with: item.id)
        }
        engine.confirmThreads(threads)

        try #require(engine.snapshot.cards.isEmpty)
        let snoozed = engine.snapshot.snoozedCards.flatMap(\.card.messages)
        for (item, thread) in zip(os, threads) {
            let retained = try #require(snoozed.first { $0.id == item.id })
            try #require(retained.thread == thread && retained.channelSeq == 5)
        }

        if wake == "manual" {
            engine.wakeAllSnoozedCards()
        } else {
            h.scheduler.advance(by: 60)
        }

        #expect(engine.snapshot.snoozedCards.isEmpty)
        let groups = engine.snapshot.cards.map { $0.messages.compactMap { $0.thread?.channelId } }
            .sorted { $0.lexicographicallyPrecedes($1) }
        #expect(groups == [["9101"], ["9102"]])
        #expect(Set(engine.snapshot.cards.flatMap(\.messages).map(\.id)) == Set(os.map(\.id)))
    }

    @Test(arguments: [false, true])
    func snoozedBroadcastDowngradeHonorsHumanFilterAtWake(isVIP: Bool) throws {
        let room = "Deploy room"
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .humanOnly, vipChannelTitles: isVIP ? [room] : []
        ))
        let engine = h.engine
        let now = h.clock.now()
        let first = makeNotif(recId: 1, title: room, body: "커스텀알람", deliveredDate: now, channelId: "9101")
        let second = makeNotif(recId: 2, title: "Build room", body: first.cleanBody,
                               deliveredDate: now.addingTimeInterval(1), channelId: "9102")

        engine.show(first)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.highestPriority == .dm)
        engine.snoozeCard(cardId: card.id, duration: 60)
        try #require(engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == [first.id])

        engine.show(second)
        try #require(engine.snapshot.recentNotifications.first { $0.id == first.id }?.priority == .bot)
        try #require(engine.snapshot.cards.isEmpty)

        h.scheduler.advance(by: 60)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        let visible = engine.snapshot.cards.flatMap(\.messages)
        let expectedIDs = isVIP ? [first.id] : []
        #expect(visible.map(\.id) == expectedIDs, "Visible priorities: \(visible.map(\.priority))")
    }

    @Test(arguments: [true, false])
    func lateCorrelatedMentionReordersBoard(explicitCorrelation: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"]))
        let now = h.clock.now()
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let dm = makeNotif(recId: 46, title: "이디자인", body: "문서 검토 부탁해요", deliveredDate: now, channelId: "789")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: now, channelId: thread.channelId)
        let server = NotificationClassifier.makeNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] example.png",
            deliveredDate: now.addingTimeInterval(-0.2), isTest: false, channelId: thread.channelId,
            attachment: NotificationAttachment(title: nil, text: "@김개발 검토 요청", titleLink: nil, colorHex: nil),
            rule: MentionRule(keywords: ["@김개발"]), explicitSender: "Sender",
            thread: thread, channelLogId: "900", channelSeq: 3
        )
        h.engine.showBatch([dm, os])
        try #require(h.engine.snapshot.cards.map(\.highestPriority) == [.dm, .group])
        try #require(server.priority == .mention)

        let effects = explicitCorrelation ? h.engine.correlateReply(server, with: os.id) : h.engine.show(server)
        let merged = try #require(h.engine.snapshot.cards.flatMap(\.messages).first { $0.id == os.id })
        #expect(merged.priority == .mention && merged.attachment == server.attachment)
        #expect(merged.channelSeq == 3 && merged.deliveredDate == os.deliveredDate)
        #expect(h.engine.snapshot.cards.flatMap(\.messages).count == 2)
        #expect(!effects.contains(.playHighPrioritySound))
        #expect(h.engine.snapshot.cards.map(\.highestPriority) == [.mention, .dm])
    }

    @Test(arguments: [false, true])
    func temporaryMuteUndoPreservesPhotoPreview(completesWhileMuted: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let item = makeNotif(recId: 1, title: "테스트", body: "사진을 보냈습니다.", deliveredDate: h.clock.now(), channelId: "123")
        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
        try #require(h.engine.show(item).contains(.requestAttachmentEnrichment(notification: item, channelId: "123")))

        if !completesWhileMuted {
            h.engine.applyAttachment(notificationId: item.id, channelId: item.channelId, attachment: preview)
        }
        h.engine.muteChannelTemporarily(title: item.title, duration: 600)
        #expect(h.engine.snapshot.cards.isEmpty)
        if completesWhileMuted {
            h.engine.applyAttachment(notificationId: item.id, channelId: item.channelId, attachment: preview)
            #expect(h.engine.snapshot.cards.isEmpty)
        }

        h.engine.undoTemporaryMuteChannel(title: item.title)
        let restored = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(restored.id == item.id)
        #expect(restored.attachment == preview)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func dismissedPhotoPreviewIsAvailableOnExplicitRestore(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let item = makeNotif(recId: 1, title: "테스트", body: "사진을 보냈습니다.", deliveredDate: h.clock.now(), channelId: "123")
        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
        try #require(h.engine.show(item).contains(.requestAttachmentEnrichment(notification: item, channelId: "123")))

        if mode == .dedicatedBoard {
            h.engine.dismissCard(cardId: try #require(h.engine.snapshot.cards.first?.id))
        } else {
            h.engine.dismissBanner(notificationId: item.id)
        }
        let completion = h.engine.applyAttachment(notificationId: item.id, channelId: item.channelId, attachment: preview)
        #expect(h.engine.snapshot.cards.isEmpty)
        #expect(presented(completion.effects).isEmpty)
        #expect(!completion.effects.contains { if case .updateBanner = $0 { return true }; return false })

        if mode == .dedicatedBoard {
            #expect(h.engine.restoreLastDismissed().restoredTitle == item.title)
            let restored = try #require(h.engine.snapshot.cards.first?.messages.first)
            #expect(restored.id == item.id)
            #expect(restored.attachment == preview)
        } else {
            var restored = item
            restored.attachment = preview
            #expect(h.engine.replayLatest().contains(.showBanner(restored)))
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func delayedPreviewPreservesCanonicalAttachment(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: h.clock.now(), channelId: thread.channelId)
        let metadata = NotificationAttachment(title: "Report", text: "Review the chart",
                                              titleLink: "https://example.com/report", colorHex: nil)
        let reply = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] report.png", sender: "Sender",
            deliveredDate: os.deliveredDate.addingTimeInterval(-0.2), isTest: false, channelId: thread.channelId,
            attachment: metadata, thread: thread, channelLogId: "900", channelSeq: 3
        )
        func visible() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        try #require(engine.show(os).contains(.requestAttachmentEnrichment(notification: os, channelId: thread.channelId)))
        let correlation = engine.correlateReply(reply, with: os.id)
        #expect(presented(correlation).isEmpty)
        try #require(visible().first?.attachment == metadata)

        let preview = Data([1, 2, 3])
        let result = engine.applyAttachment(notificationId: os.id, channelId: os.channelId, attachment: NotificationAttachment(
            title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: preview
        ))
        #expect(result.applied)
        #expect(presented(result.effects).isEmpty)
        #expect(visible().map(\.id) == [os.id])
        let actual = try #require(visible().first)
        let expected = NotificationAttachment(title: "Report", text: "Review the chart",
                                              titleLink: "https://example.com/report", colorHex: nil, previewData: preview)
        #expect(actual.cleanBody == reply.cleanBody && actual.channelSeq == 3)
        #expect(actual.attachment == expected)
        #expect(engine.snapshot.recentNotifications.first?.attachment == expected)
        if mode == .banner {
            var updated = actual
            updated.attachment = expected
            #expect(result.effects.contains(.updateBanner(updated)))
        }
    }

    @Test(arguments: [true, false])
    func pausedCatchUpRejectsStaleInferredRoomAttachment(stale: Bool) throws {
        let title = "Example | Topic"
        let roomA = "123"
        let roomB = "456"
        let watcher = StubReadSyncWatcher()
        watcher.titleToChannelId[title] = roomA
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: ["@담당"]), readSyncWatcher: watcher)
        h.store.update { $0.isPaused = true }
        let os = makeNotif(recId: 47, title: title, body: "Sender: 사진을 보냈습니다.", deliveredDate: h.clock.now())
        let request = try #require(h.engine.show(os).compactMap { effect -> DoorayNotification? in
            guard case let .requestAttachmentEnrichment(item, channel) = effect, channel == roomA else { return nil }
            return item
        }.first)
        try #require(request.id == os.id && request.channelIdInferredFromTitle)
        try #require(h.engine.snapshot.pausedArrivalCount == 0)

        h.store.update { $0.filterMode = .priorityAll }
        h.engine.applyFilterChanges()
        h.engine.show(os)
        try #require(h.engine.snapshot.pausedArrivalCount == 1 && h.engine.snapshot.cards.isEmpty)
        let thread = ThreadIdentity(channelId: roomB, parentRoom: "Example", topic: "Topic")
        let reply = DoorayNotification(recId: 0, title: title, subtitle: nil, body: "[사진] actual.png",
                                       sender: "Sender", deliveredDate: os.deliveredDate, isTest: false,
                                       channelId: roomB, thread: thread, channelLogId: "900", channelSeq: 3)
        _ = h.engine.correlateReply(reply, with: os.id)
        try #require(h.engine.snapshot.recentNotifications.first?.channelId == roomB)
        try #require(h.engine.snapshot.pausedArrivalCount == 1 && h.engine.snapshot.cards.isEmpty)

        let preview = NotificationAttachment(title: stale ? "other-room.png" : "actual.png", text: nil,
                                             titleLink: nil, colorHex: nil, previewData: Data([1, 2, 3]))
        let result = h.engine.applyAttachment(notificationId: request.id, channelId: stale ? roomA : roomB,
                                              attachment: preview)
        #expect(result.applied == !stale)
        h.store.update { $0.isPaused = false }
        h.engine.openPausedArrivals()

        try #require(h.engine.snapshot.pausedArrivalCount == 0)
        let restored = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(restored.id == os.id && restored.channelId == roomB && restored.cleanBody == reply.cleanBody)
        #expect(restored.attachment == (stale ? nil : preview))
    }

    enum FilteredPhotoDisposition: CaseIterable {
        case board, banner, pausedBoard, pausedBanner, lockedBanner
    }

    @Test(arguments: FilteredPhotoDisposition.allCases, [false, true])
    func filteredPhotoHonorsReadCutoffBeforeRequestingAttachment(
        disposition: FilteredPhotoDisposition, alreadyRead: Bool
    ) throws {
        let mode: DisplayMode = disposition == .board || disposition == .pausedBoard ? .dedicatedBoard : .banner
        let paused = disposition == .pausedBoard || disposition == .pausedBanner
        let locked = disposition == .lockedBanner
        let rule = MentionRule(keywords: ["@담당"])
        let watcher = StubReadSyncWatcher()
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: rule.keywords, isPaused: paused),
                            readSyncWatcher: watcher)
        let engine = h.engine
        let item = makeNotif(recId: 47, title: "Example", body: "Sender: 사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: "123", rule: rule)
        let cutoff = item.deliveredDate.addingTimeInterval(alreadyRead ? 0 : -1)
        watcher.alreadyReadHandler = { channel, _, date in channel == item.channelId && date <= cutoff }
        try #require(item.priority == .group && item.mediaKind != nil)
        func attachmentRequests(_ effects: [BoardEffect]) -> [BoardEffect] {
            effects.filter { if case .requestAttachmentEnrichment = $0 { return true }; return false }
        }
        func visible() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        let request = BoardEffect.requestAttachmentEnrichment(notification: item, channelId: "123")
        if locked { engine.setScreenLocked(true) }
        let requests = attachmentRequests(engine.show(item))
        #expect(requests == (alreadyRead || locked ? [] : [request]))
        #expect(visible().isEmpty)
        #expect(engine.snapshot.pausedArrivalCount == 0)
        #expect(engine.snapshot.recentNotifications.map(\.id) == (alreadyRead ? [item.id] : []))
        guard !locked else { return }

        if alreadyRead {
            #expect(attachmentRequests(engine.show(item)).isEmpty)
            #expect(visible().isEmpty)
            let replay = engine.replayNotification(id: item.id)
            #expect(attachmentRequests(replay) == [request])
            #expect(visible().map(\.id) == [item.id])
        } else {
            let attachment = NotificationAttachment(title: nil, text: "@담당 확인", titleLink: nil, colorHex: nil)
            let result = engine.applyAttachment(notificationId: item.id, channelId: item.channelId,
                                                attachment: attachment)
            #expect(attachmentRequests(result.effects).isEmpty)
            if paused {
                #expect(presented(result.effects).isEmpty)
                #expect(visible().isEmpty)
                #expect(engine.snapshot.pausedArrivalCount == 1)
                #expect(engine.snapshot.pausedCatchUpSummary?.contains("중요 1건") == true)
                engine.openPausedArrivals()
            } else {
                #expect(result.applied)
                #expect(result.effects.contains(.notifyPromotedToMention))
            }
            #expect(visible().map(\.id) == [item.id])
            #expect(visible().first?.priority == .mention)
            #expect(visible().first?.attachment == attachment)
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func correlatedUnreadMentionPromotesPendingPhoto(mode: DisplayMode) throws {
        let rule = MentionRule(keywords: ["@담당"])
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: rule.keywords))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: h.clock.now(), channelId: thread.channelId, rule: rule)
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] @담당 검토.png",
            deliveredDate: os.deliveredDate.addingTimeInterval(-0.2), isTest: false, channelId: thread.channelId,
            rule: rule, explicitSender: "Sender", inferSenderFromBody: false, thread: thread,
            channelLogId: "900", channelSeq: 3
        )
        func visible() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        try #require(os.priority == .group && reply.priority == .mention)
        try #require(reply.deliverySelection(in: [os], batch: [reply], within: 5, diagnose: true).index == 0)
        try #require(engine.show(os).contains(.requestAttachmentEnrichment(notification: os, channelId: thread.channelId)))
        try #require(visible().isEmpty)

        let correlation = engine.correlateReply(reply, with: os.id)
        if mode == .banner { #expect(presented(correlation) == [os.id]) }
        #expect(visible().map(\.id) == [os.id])
        #expect(visible().first?.priority == .mention)
        #expect(visible().first?.cleanBody == reply.cleanBody)
        #expect(visible().first?.channelSeq == 3)
        #expect(visible().first?.deliveredDate == os.deliveredDate)

        let preview = Data([1, 2, 3])
        let result = engine.applyAttachment(notificationId: os.id, channelId: os.channelId, attachment: NotificationAttachment(
            title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: preview
        ))
        #expect(result.applied)
        #expect(presented(result.effects).isEmpty)
        #expect(visible().map(\.id) == [os.id])
        #expect(visible().first?.attachment?.previewData == preview)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], ["unread", "read", "blocked", "locked arrival"])
    func correlatedPendingAttachmentWakesSameThreadSnooze(mode: DisplayMode, outcome: String) throws {
        let rule = MentionRule(keywords: ["@담당"])
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: rule.keywords))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let first = NotificationClassifier.makeNotification(
            recId: 46, title: "Example | Topic", subtitle: nil, body: "@담당 이전 답글",
            deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
            rule: rule, explicitSender: "Sender", inferSenderFromBody: false, thread: thread
        )
        engine.show(first)
        let cardID = mode == .banner ? first.id : try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: cardID, duration: 60)
        let original = try #require(engine.snapshot.snoozedCards.first)

        h.clock.advance(by: 1)
        let os = makeNotif(recId: 47, title: first.title, body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: h.clock.now(), channelId: thread.channelId, rule: rule)
        let attachment = NotificationAttachment(title: "검토.png", text: "@담당 확인",
                                                titleLink: nil, colorHex: nil)
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] 검토.png",
            deliveredDate: os.deliveredDate.addingTimeInterval(-0.2), isTest: false, channelId: thread.channelId,
            attachment: attachment, rule: rule, explicitSender: "Sender", inferSenderFromBody: false, thread: thread,
            channelLogId: "900", channelSeq: 3
        )
        func visible() -> [DoorayNotification] {
            (mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages))
                .filter { $0.thread == thread }
        }
        try #require(os.priority == .group && reply.priority == .mention)
        try #require(reply.deliverySelection(in: [os], batch: [reply], within: 5, diagnose: true).index == 0)
        if outcome == "locked arrival" {
            engine.setScreenLocked(true)
            for index in 0...engine.maxPendingFiltered {
                let recId = Int64(1000 + index)
                engine.show(makeNotif(recId: recId, title: "Room \(recId)", body: "Sender: 일반 알림",
                                      deliveredDate: h.clock.now(), channelId: String(recId), rule: rule))
            }
        }
        let arrival = engine.show(os)
        #expect(presented(arrival).isEmpty)
        #expect(!arrival.contains(.playHighPrioritySound))
        if outcome == "locked arrival" {
            #expect(arrival.contains(.requestAttachmentEnrichment(notification: os, channelId: thread.channelId))
                    == (mode == .dedicatedBoard))
            #expect(engine.pendingFilteredForEnrichment.count == engine.maxPendingFiltered)
            #expect(engine.pendingFilteredOrder.count == engine.maxPendingFiltered)
            #expect(engine.pendingFilteredOrder.last == os.id)
        } else {
            try #require(arrival.contains(.requestAttachmentEnrichment(notification: os, channelId: thread.channelId)))
        }
        try #require(visible().isEmpty)

        var blocker: UUID?
        if outcome == "read" {
            engine.markThreadRead(channelId: thread.channelId, through: 3)
        } else if outcome == "blocked" {
            if mode == .banner {
                engine.setScreenLocked(true)
            } else {
                for i in 1...30 {
                    let filler = makeNotif(recId: Int64(100 + i), title: "Room \(i)", body: "@담당 알림",
                                           deliveredDate: h.clock.now(), channelId: String(1000 + i), rule: rule)
                    engine.show(filler)
                    let card = try #require(engine.snapshot.cards.first { $0.channelId == filler.channelId })
                    engine.togglePin(cardId: card.id)
                    blocker = card.id
                }
                try #require(engine.snapshot.cards.count == 30 && engine.snapshot.cards.allSatisfy(\.isPinned))
            }
        }

        let effects = engine.correlateReply(reply, with: os.id)
        let wakesNow = outcome == "unread"
        #expect(effects.filter { $0 == .notifyPromotedToMention }.count == (wakesNow ? 1 : 0))
        #expect(Set(presented(effects)) == (mode == .banner && wakesNow ? [first.id, os.id] : []))
        if !wakesNow {
            #expect(visible().isEmpty)
            let retained = try #require(engine.snapshot.snoozedCards.first)
            #expect(retained.id == original.id)
            #expect(retained.wakeAt == original.wakeAt)
            if outcome == "read" {
                #expect(retained.card.messages.map(\.id) == [first.id])
            } else {
                #expect(retained.card.messages.map(\.id) == [os.id, first.id])
                if let blocker { engine.dismissCard(cardId: blocker) }
                else { engine.setScreenLocked(false) }
            }
        }
        let repeated = engine.correlateReply(reply, with: os.id)
        #expect(!repeated.contains(.notifyPromotedToMention))
        #expect(presented(repeated).isEmpty)
        if !wakesNow {
            #expect(visible().isEmpty)
            #expect(engine.snapshot.snoozedCards.first?.wakeAt == original.wakeAt)
            h.clock.advance(by: 59)
            let wake = engine.wakeDueSnoozedCards()
            if mode == .banner && outcome == "locked arrival" {
                #expect(Set(presented(wake)) == [first.id, os.id])
                #expect(presented(wake).count == 2)
                #expect(presented(engine.wakeDueSnoozedCards()).isEmpty)
                #expect(presented(engine.correlateReply(reply, with: os.id)).isEmpty)
            }
        }
        #expect(engine.snapshot.snoozedCards.isEmpty)
        let rows = visible()
        #expect(rows.count == (outcome == "read" ? 1 : 2))
        #expect(Set(rows.map(\.id)) == (outcome == "read" ? [first.id] : [first.id, os.id]))
        if outcome != "read" {
            let promoted = try #require(rows.first { $0.id == os.id })
            #expect(promoted.deliveredDate == os.deliveredDate)
            #expect(promoted.recId == os.recId)
            #expect(promoted.channelSeq == 3)
            #expect(promoted.attachment == attachment && promoted.priority == .mention)
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func textualAttachmentRevisionReplacesTitleAndText(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let engine = h.engine
        let old = NotificationAttachment(title: "승인 검토", text: "승인 요청",
                                         titleLink: "https://example.com/approve", colorHex: nil)
        let item = makeNotif(recId: 47, title: "Example", body: "Sender: 배포 상태",
                             deliveredDate: h.clock.now(), channelId: "123", attachment: old)
        engine.show(item)
        let revision = NotificationAttachment(title: "취소 검토", text: "취소 요청",
                                              titleLink: "https://example.com/cancel", colorHex: nil)
        let result = engine.applyAttachment(notificationId: item.id, channelId: item.channelId, attachment: revision)
        #expect(result.applied)
        let visible = mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.id) == [item.id])
        #expect(visible.first?.attachment == revision)
        #expect(engine.snapshot.recentNotifications.first?.attachment == revision)
    }

    @Test(arguments: ["notVIP", "hidden", "read", "threadRead", "roomRead", "allRead", "dismissed"])
    func lateVIPCorrelationDoesNotResurrectSuppressedReplies(reason: String) {
        let parent = "개발팀"
        let thread = ThreadIdentity(channelId: "9101", parentRoom: parent, topic: "운영")
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .banner,
            filterMode: reason == "dismissed" ? .priorityAll : .dmAndMentionOnly,
            hiddenChannelTitles: reason == "hidden" ? [parent] : [],
            vipChannelTitles: reason == "notVIP" ? [] : [parent]
        ))
        let os = makeNotif(recId: 1, title: "개발팀 | 운영", body: "김개발: 배포 결과를 공유합니다.",
                           deliveredDate: h.clock.now(), channelId: thread.channelId)
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: os.title, subtitle: nil, body: "배포 결과를 공유합니다.",
            deliveredDate: os.deliveredDate, isTest: false, channelId: thread.channelId,
            rule: MentionRule(), explicitSender: "김개발", inferSenderFromBody: false, thread: thread, channelSeq: 1
        )

        let initial = h.engine.show(os)
        if reason == "dismissed" {
            #expect(presented(initial) == [os.id])
            h.engine.dismissBanner(notificationId: os.id)
        } else {
            #expect(presented(initial).isEmpty)
        }
        switch reason {
        case "read": h.engine.markThreadRead(channelId: thread.channelId, through: 1)
        case "threadRead": h.engine.markThreadRead(channelId: thread.channelId, through: 1, unsequencedThrough: os.deliveredDate)
        case "roomRead": h.engine.markChannelRead(channelId: thread.channelId, knownTitles: [os.title], before: os.deliveredDate)
        case "allRead": h.engine.markAllRead(before: os.deliveredDate)
        default: break
        }

        let effects = h.engine.confirmThreads([thread]) + h.engine.correlateReply(reply, with: os.id)
        #expect(presented(effects).isEmpty)
        #expect(h.engine.visibleCount == 0)
        if reason != "dismissed" {
            #expect(h.engine.snapshot.recentNotifications.isEmpty)
        }
    }

    @Test func lateVIPCorrelationAdmitsReplyBeyondPartialRead() {
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "개발팀", topic: "운영")
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .banner, filterMode: .dmAndMentionOnly, vipChannelTitles: [thread.parentRoom]
        ))
        let os = makeNotif(recId: 1, title: "개발팀 | 운영", body: "김개발: 배포 결과를 공유합니다.",
                           deliveredDate: h.clock.now(), channelId: thread.channelId)
        #expect(presented(h.engine.show(os)).isEmpty)
        h.engine.markThreadRead(channelId: thread.channelId, through: 1)
        #expect(presented(h.engine.confirmThreads([thread])).isEmpty)
        #expect(h.engine.snapshot.recentNotifications.isEmpty)

        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: os.title, subtitle: nil, body: "배포 결과를 공유합니다.",
            deliveredDate: os.deliveredDate, isTest: false, channelId: thread.channelId,
            rule: MentionRule(), explicitSender: "김개발", inferSenderFromBody: false, thread: thread, channelSeq: 2
        )
        #expect(presented(h.engine.correlateReply(reply, with: os.id)) == [os.id])
        #expect(h.engine.snapshot.recentNotifications.map(\.channelSeq) == [2])
        #expect(h.engine.visibleCount == 1)
    }

    @Test(arguments: ["스티커를 전송했습니다.", "이테스트: 이미지를 전송했습니다.", "사진을 보냈습니다."])
    func mediaEnrichmentUpdatesVisibleNotification(body: String) {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
            let item = makeNotif(recId: 1, title: "테스트", body: body, deliveredDate: h.clock.now(), channelId: "123")
            let effects = h.engine.show(item)
            #expect(effects.contains(.requestAttachmentEnrichment(notification: item, channelId: "123")))
            let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
            let result = h.engine.applyAttachment(notificationId: item.id, channelId: item.channelId, attachment: preview)
            #expect(result.applied)
            if mode == .banner {
                var updated = item
                updated.attachment = preview
                #expect(result.effects.contains(.updateBanner(updated)))
            } else {
                #expect(h.engine.snapshot.cards.first?.messages.first?.attachment == preview)
            }
        }
    }

    @Test(arguments: [false, true])
    func migratedBotAttachmentLinks(sameLink: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let links = ["https://example.invalid/first", "https://example.invalid/\(sameLink ? "first" : "second")"]
        var ids: [UUID] = []
        for (index, link) in links.enumerated() {
            let item = makeNotif(recId: Int64(index + 1), title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                                 deliveredDate: h.clock.now(), channelId: "123")
            try #require(item.priority == .bot)
            let request = try #require(h.engine.show(item).compactMap { effect -> (UUID, String)? in
                guard case let .requestAttachmentEnrichment(notification, channel) = effect else { return nil }
                return (notification.id, channel)
            }.first)
            let attachment = NotificationAttachment(title: "Incident", text: "Investigate", titleLink: link, colorHex: nil)
            try #require(h.engine.applyAttachment(notificationId: request.0, channelId: request.1, attachment: attachment).applied)
            ids.append(item.id)
            h.clock.advance(by: 1)
        }
        try #require(h.engine.bannerNotifications.map(\.id) == ids)
        try #require(h.engine.bannerNotifications.compactMap { $0.attachment?.titleLink } == links)
        h.engine.switchDisplayMode()
        let rows = h.engine.snapshot.cards.flatMap(\.messages)
        #expect(rows.compactMap { $0.attachment?.titleLink } == (sameLink ? [links[0]] : links.reversed().map { $0 }))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func stickerOnlyDoesNotRequestBoardSummary(mode: DisplayMode, substantive: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, enableOnDeviceSummary: true))
        let items = (1...3).map { index in
            makeNotif(recId: Int64(index), title: "Example",
                      body: substantive ? "Sender: Compare report \(index)" : "Sender: 스티커를 보냈습니다.",
                      deliveredDate: h.clock.now().addingTimeInterval(Double(index)), channelId: "123")
        }
        try #require(items.allSatisfy { ($0.mediaKind == .sticker) == !substantive })
        let effects = h.engine.showBatch(items)
        let requests = effects.filter {
            if case .requestCardSummary = $0 { return true }
            return false
        }
        #expect(requests.count == (mode == .dedicatedBoard && substantive ? 1 : 0))
    }

    @Test(arguments: ["free slot", "dismiss", "read", "manual", "early manual", "mode", "lock", "pause",
                      "attachment", "attachment with board copy"])
    func snoozedBotWakeAtCapacity(trigger: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mutedKeywords: ["[ad]"]))
        let bot = makeNotif(recId: 1, title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                            deliveredDate: h.clock.now(), channelId: "123")
        try #require(bot.priority == .bot)
        h.engine.show(bot)
        h.engine.snoozeCard(cardId: bot.id, duration: 60)
        let snooze = try #require(h.engine.snapshot.snoozedCards.first)
        let usesAttachment = trigger.hasPrefix("attachment")
        let dmCount = trigger == "free slot" ? 3 : 4
        let dms = (1...dmCount).map { index -> DoorayNotification in
            let body = index == 1 && usesAttachment ? "사진을 보냈습니다." : "Direct message \(index)"
            return makeNotif(recId: Int64(10 + index), title: "Person \(index)", body: body,
                             deliveredDate: h.clock.now(), channelId: String(index))
        }
        let firstDM = dms[0]
        if trigger == "attachment with board copy" {
            let delivery = h.engine.show(firstDM)
            try #require(delivery.contains(.requestAttachmentEnrichment(notification: firstDM, channelId: "1")))
            h.engine.snoozeCard(cardId: firstDM.id, duration: 120)
            let dmSnooze = try #require(h.engine.snapshot.snoozedCards.last)
            try #require(presented(h.engine.wakeSnoozedCard(cardId: dmSnooze.id)) == [firstDM.id])
            try #require(h.engine.snapshot.cards.flatMap(\.messages).contains { $0.id == firstDM.id })
            h.engine.showBatch(Array(dms.dropFirst()))
        } else {
            let delivery = h.engine.showBatch(dms)
            if trigger == "attachment" {
                try #require(delivery.contains(.requestAttachmentEnrichment(notification: firstDM, channelId: "1")))
            }
        }
        try #require(h.engine.bannerNotifications.map(\.id) == dms.map(\.id))
        h.scheduler.advance(by: 59)
        try #require(h.engine.snapshot.snoozedCards.map(\.id) == [snooze.id])
        if trigger == "lock" { h.engine.setScreenLocked(true) }
        if trigger == "pause" { h.store.update { $0.isPaused = true } }
        if trigger == "early manual" {
            #expect(h.engine.wakeSnoozedCard(cardId: snooze.id).filter { $0 == .showBanner(bot) }.count == 1)
        }

        h.scheduler.advance(by: 1)
        if trigger != "free slot" && trigger != "early manual" {
            #expect(h.engine.snapshot.snoozedCards == [snooze])
            #expect(h.engine.bannerNotifications.map(\.id) == (trigger == "lock" ? [] : dms.map(\.id)))
            #expect(h.scheduler.pendingCount == 0)
            h.scheduler.advance(by: 60)
        }

        let effects: [BoardEffect]
        switch trigger {
        case "dismiss":
            effects = h.engine.dismissBanner(notificationId: dms[0].id)
        case "read":
            effects = h.engine.markChannelRead(channelId: "1", knownTitles: [])
        case "attachment", "attachment with board copy":
            let attachment = NotificationAttachment(title: "[ad] Notice", text: nil, titleLink: nil, colorHex: nil)
            let result = h.engine.applyAttachment(notificationId: firstDM.id, channelId: "1", attachment: attachment)
            #expect(result.applied)
            #expect(result.effects.contains(.dismissBanner(firstDM.id)))
            #expect(h.engine.bannerNotifications.map(\.id) == Array(dms.dropFirst()).map(\.id) + [bot.id])
            #expect(!h.engine.snapshot.cards.flatMap(\.messages).contains { $0.id == firstDM.id })
            #expect(presented(h.engine.applyAttachment(notificationId: firstDM.id, channelId: "1", attachment: attachment).effects).isEmpty)
            effects = result.effects
        case "mode":
            h.engine.switchDisplayMode()
            #expect(h.engine.snapshot.snoozedCards.isEmpty)
            #expect(h.engine.snapshot.cards.flatMap(\.messages).filter { $0.id == bot.id }.count == 1)
            #expect(h.engine.wakeDueSnoozedCards().isEmpty)
            #expect(h.scheduler.pendingCount == 0)
            return
        case "manual":
            effects = h.engine.wakeSnoozedCard(cardId: snooze.id)
        case "lock":
            #expect(h.engine.wakeSnoozedCard(cardId: snooze.id).isEmpty)
            #expect(h.engine.snapshot.snoozedCards == [snooze])
            effects = h.engine.setScreenLocked(false)
        case "pause":
            #expect(!h.engine.dismissBanner(notificationId: dms[0].id).contains(.showBanner(bot)))
            #expect(h.engine.snapshot.snoozedCards == [snooze])
            #expect(!h.engine.bannerNotifications.contains { $0.id == bot.id })
            h.store.update { $0.isPaused = false }
            effects = h.engine.wakeDueSnoozedCards()
        default:
            effects = []
        }
        if trigger != "free slot" && trigger != "early manual" {
            #expect(effects.filter { $0 == .showBanner(bot) }.count == 1)
        }
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.bannerNotifications.filter { $0.id == bot.id }.count == 1)
        #expect(!h.engine.wakeDueSnoozedCards().contains(.showBanner(bot)))
        #expect(h.scheduler.pendingCount == 0)
        #expect(h.engine.bannerNotifications.filter { $0.id == bot.id }.count == 1)
    }

    enum CorrelationBannerChange: CaseIterable {
        case alreadyRead, mutedByAttachment, joinedConversation, readWithSibling, unchangedGroup, replacedInBatch
    }

    @Test(arguments: CorrelationBannerChange.allCases, [true, false])
    func correlationResumesDueSnoozeWhenBannerSlotOpens(
        change: CorrelationBannerChange, explicit: Bool
    ) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mutedKeywords: ["[ad]"]))
        let engine = h.engine
        let bot = makeNotif(recId: 1, title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                            deliveredDate: h.clock.now(), channelId: "99")
        try #require(bot.priority == .bot)
        engine.show(bot)
        engine.snoozeCard(cardId: bot.id, duration: 60)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        h.scheduler.advance(by: 59)
        let now = h.clock.now()
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Direct message",
                           deliveredDate: now, channelId: change == .joinedConversation ? nil : thread.channelId)
        let sibling = makeNotif(recId: 48, title: change == .joinedConversation ? "Different alias" : os.title,
                                body: "Another direct message", deliveredDate: now, channelId: thread.channelId)
        let dms = (1...(change == .joinedConversation ? 2 : 3)).map { index in
            makeNotif(recId: Int64(index + 50), title: "Person \(index)", body: "Direct message \(index)",
                      deliveredDate: now, channelId: String(index))
        }
        let matching = [os] + (change == .joinedConversation || change == .readWithSibling ? [sibling] : [])
        try #require((matching + dms).allSatisfy { $0.priority < bot.priority })
        engine.showBatch(matching + dms)
        try #require(engine.visibleCount == 4)
        if change == .alreadyRead || change == .readWithSibling || change == .replacedInBatch {
            #expect(engine.markThreadRead(channelId: thread.channelId, through: 3).isEmpty)
        }
        h.scheduler.advance(by: 1)
        try #require(engine.snapshot.snoozedCards == [snooze])
        try #require(engine.visibleCount == 4)
        try #require(h.scheduler.pendingCount == 0)

        let reply = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: os.cleanBody, sender: "Sender",
            priority: os.priority, deliveredDate: os.deliveredDate, isTest: false, channelId: thread.channelId,
            attachment: change == .mutedByAttachment
                ? NotificationAttachment(title: "[ad] Notice", text: nil, titleLink: nil, colorHex: nil) : nil,
            thread: thread, channelSeq: 3
        )
        try #require(reply.matchesDelivery(of: os))
        let replacement = makeNotif(recId: 100, title: "Another room | Topic", body: "Sender: Another group message",
                                    deliveredDate: now, channelId: "100")
        try #require(replacement.priority == .group)
        func correlate() -> [BoardEffect] {
            explicit ? engine.correlateReply(reply, with: os.id) : engine.show(reply)
        }
        // A new delivery in the same batch gets the vacancy before background recovery.
        let replaced = !explicit && change == .replacedInBatch
        let effects = replaced ? engine.showBatch([reply, replacement]) : correlate()
        let retired = change == .alreadyRead || change == .readWithSibling || change == .mutedByAttachment
            || change == .replacedInBatch
        let woke = !replaced && change != .readWithSibling && change != .unchangedGroup
        #expect(effects.contains(.dismissBanner(os.id)) == retired)
        #expect(presented(effects) == (woke ? [bot.id] : (replaced ? [replacement.id] : [])))
        #expect(!effects.contains(.playHighPrioritySound))
        #expect(engine.snapshot.recentNotifications.first { $0.id == os.id }?.channelSeq == 3)
        #expect(engine.snapshot.snoozedCards == (woke ? [] : [snooze]))
        #expect(engine.visibleCount == 4)
        let expected = (matching + dms).map(\.id).filter { !retired || $0 != os.id }
            + (woke ? [bot.id] : (replaced ? [replacement.id] : []))
        #expect(engine.bannerNotifications.map(\.id) == expected)

        #expect(presented(correlate()).isEmpty)
        #expect(engine.wakeDueSnoozedCards().isEmpty)
        #expect(h.scheduler.pendingCount == 0)
        #expect(engine.bannerNotifications.map(\.id) == expected)
    }

    @Test(arguments: ["attachment", "explicit reply", "automatic reply"], ["unlocked", "early unlock", "late unlock"])
    func boardAttachmentPromotionRespectsScreenLock(source: String, timing: String) throws {
        let rule = MentionRule(keywords: ["@Demo"])
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: rule.keywords,
                                                       playSoundOnHighPriority: true))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let item = makeNotif(recId: 1, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: thread.channelId, rule: rule)
        try #require(engine.show(item).contains(.requestAttachmentEnrichment(notification: item, channelId: thread.channelId)))
        let cardID = try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: cardID, duration: 60)
        let original = try #require(engine.snapshot.snoozedCards.first)
        let attachment = NotificationAttachment(title: "example.png", text: "@Demo Review", titleLink: nil, colorHex: nil)
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: item.title, subtitle: nil, body: "[사진] example.png",
            deliveredDate: item.deliveredDate, isTest: false, channelId: thread.channelId,
            attachment: attachment, rule: rule, explicitSender: "Sender", thread: thread, channelLogId: "900", channelSeq: 3
        )
        func completeEnrichment() throws -> [BoardEffect] {
            switch source {
            case "attachment":
                let result = engine.applyAttachment(notificationId: item.id, channelId: thread.channelId, attachment: attachment)
                try #require(result.applied)
                return result.effects
            case "explicit reply":
                return engine.correlateReply(reply, with: item.id)
            default:
                return engine.show(reply)
            }
        }

        let locked = timing != "unlocked"
        if locked {
            #expect(engine.setScreenLocked(true).contains { if case .renderBoard(let snapshot) = $0 { return snapshot.isScreenLocked }; return false })
        }
        h.scheduler.advance(by: 1)
        let effects = try completeEnrichment()
        #expect(effects.filter { $0 == .playHighPrioritySound }.count == (locked ? 0 : 1))
        #expect(effects.filter { $0 == .notifyPromotedToMention }.count == (locked ? 0 : 1))
        #expect(presented(effects).isEmpty)

        if locked {
            #expect(!effects.contains { if case .renderBoard = $0 { return true }; return false })
            #expect(engine.snapshot.cards.isEmpty)
            let retained = try #require(engine.snapshot.snoozedCards.first)
            #expect(retained.id == original.id && retained.wakeAt == original.wakeAt)
            #expect(retained.card.messages.map(\.id) == [item.id])
            #expect(retained.card.messages.first?.attachment == attachment)
            #expect(retained.card.messages.first?.priority == .mention)
            #expect(h.scheduler.pendingCount == 1)

            if timing == "late unlock" {
                h.scheduler.advance(by: 59)
                #expect(engine.snapshot.cards.isEmpty)
                #expect(engine.snapshot.snoozedCards == [retained])
            }
            let unlock = engine.setScreenLocked(false)
            #expect(!unlock.contains(.playHighPrioritySound))
            #expect(!unlock.contains(.notifyPromotedToMention))
            if timing == "early unlock" {
                #expect(engine.snapshot.cards.isEmpty)
                #expect(engine.snapshot.snoozedCards == [retained])
                h.scheduler.advance(by: 58)
                #expect(engine.snapshot.cards.isEmpty)
                h.scheduler.advance(by: 1)
            }
        }

        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(h.scheduler.pendingCount == 0)
        let active = engine.snapshot.cards.flatMap(\.messages)
        #expect(active.map(\.id) == [item.id])
        #expect(active.first?.deliveredDate == item.deliveredDate)
        #expect(active.first?.attachment == attachment)
        #expect(active.first?.priority == .mention)
        #expect(active.first?.channelSeq == (source == "attachment" ? nil : 3))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], ["locked", "unlocked", "no mention", "no snooze"])
    func deferredAttachmentPromotionRespectsScreenLock(mode: DisplayMode, scenario: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: ["@담당"], playSoundOnHighPriority: true))
        let engine = h.engine
        let rule = MentionRule(keywords: ["@담당"])
        func message(_ id: Int64, _ body: String, room: String = "123") -> DoorayNotification {
            makeNotif(recId: id, title: "Room \(room)", body: body, deliveredDate: h.clock.now(), channelId: room, rule: rule)
        }
        func active() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }

        let first = message(1, "Sender: @담당 Original")
        let initial = engine.show(first)
        #expect(initial.contains(.playHighPrioritySound))
        var original: SnoozedCard?
        if scenario != "no snooze" {
            let firstID = mode == .banner ? first.id : try #require(engine.snapshot.cards.first?.id)
            engine.snoozeCard(cardId: firstID, duration: 60)
            let snooze = try #require(engine.snapshot.snoozedCards.first)
            original = snooze
        }

        h.scheduler.advance(by: 3)
        let pending = message(2, "Sender: 사진을 보냈습니다.", room: scenario == "no snooze" ? "456" : "123")
        try #require(pending.priority == .group)
        let delivery = engine.show(pending)
        #expect(delivery.contains(.requestAttachmentEnrichment(notification: pending, channelId: pending.channelId!)))
        #expect(!delivery.contains(.playHighPrioritySound))
        try #require(!active().contains { $0.id == pending.id })

        let locked = scenario == "locked" || scenario == "no snooze"
        if locked { engine.setScreenLocked(true) }
        let attachment = NotificationAttachment(title: scenario == "no mention" ? "Review" : "@담당 Review",
                                                text: nil, titleLink: nil, colorHex: nil)
        let result = engine.applyAttachment(notificationId: pending.id, channelId: pending.channelId, attachment: attachment)
        #expect(result.applied == (scenario != "no mention"))
        #expect(result.effects.contains(.playHighPrioritySound) == (scenario == "unlocked"))
        if locked {
            #expect(presented(result.effects).isEmpty)
            #expect(!result.effects.contains { if case .renderBoard = $0 { return true }; return false })
        }

        if let original, scenario != "unlocked" {
            let retained = try #require(engine.snapshot.snoozedCards.first)
            #expect(retained.id == original.id && retained.wakeAt == original.wakeAt)
            #expect(Set(retained.card.messages.map(\.id)) == (locked ? [first.id, pending.id] : [first.id]))
            #expect(active().isEmpty)
            #expect(h.scheduler.pendingCount == 1)
        }
        if locked {
            let unlock = engine.setScreenLocked(false)
            #expect(!unlock.contains(.playHighPrioritySound))
            if original != nil {
                #expect(active().isEmpty)
                h.scheduler.advance(by: 56)
                #expect(active().isEmpty)
                h.clock.advance(by: 1)
                #expect(!engine.wakeDueSnoozedCards().contains(.playHighPrioritySound))
            }
            // Neither the locked callback nor unlock should use up the sound cooldown.
            let next = message(3, "Sender: @담당 Next", room: "789")
            #expect(engine.show(next).contains(.playHighPrioritySound))
        }

        if scenario != "no mention" {
            let promoted = try #require(active().first { $0.id == pending.id })
            #expect(promoted.priority == .mention && promoted.attachment == attachment)
            #expect(promoted.deliveredDate == pending.deliveredDate)
            #expect(engine.snapshot.snoozedCards.isEmpty)
            let duplicate = engine.applyAttachment(notificationId: pending.id, channelId: pending.channelId, attachment: attachment)
            #expect(!duplicate.effects.contains(.playHighPrioritySound))
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func lockedDeliveryDoesNotUseSoundCooldown(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, mentionKeywords: ["@담당"],
                                                       playSoundOnHighPriority: true))
        let engine = h.engine
        let rule = MentionRule(keywords: ["@담당"])
        func message(_ id: Int64) -> DoorayNotification {
            makeNotif(recId: id, title: "Room \(id)", body: "Sender: @담당 Notice",
                      deliveredDate: h.clock.now(), channelId: String(id), rule: rule)
        }
        let lockedArrival = message(1)
        engine.setScreenLocked(true)
        let arrival = engine.show(lockedArrival)
        #expect(!arrival.contains(.playHighPrioritySound))
        #expect(presented(arrival).isEmpty)
        #expect(!engine.setScreenLocked(false).contains(.playHighPrioritySound))
        #expect(engine.snapshot.recentNotifications.first?.id == lockedArrival.id)
        if mode == .dedicatedBoard {
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [lockedArrival.id])
        }
        #expect(engine.show(message(2)).contains(.playHighPrioritySound))
        #expect(!engine.show(message(3)).contains(.playHighPrioritySound))
    }

    @Test(arguments: [false, true])
    func lockedAttachmentPromotionPreservesBannerSnooze(unlockAfterDeadline: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@Demo"]))
        let item = makeNotif(recId: 1, title: "Dooray! News", body: "사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: "1")
        let delivery = h.engine.show(item)
        try #require(delivery.contains(.requestAttachmentEnrichment(notification: item, channelId: "1")))
        h.engine.snoozeCard(cardId: item.id, duration: 60)
        let original = try #require(h.engine.snapshot.snoozedCards.first)
        h.engine.setScreenLocked(true)
        let attachment = NotificationAttachment(title: "@Demo Review", text: nil, titleLink: nil, colorHex: nil)

        let result = h.engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
        #expect(result.applied)
        #expect(presented(result.effects).isEmpty)
        #expect(!result.effects.contains(.notifyPromotedToMention))
        #expect(h.engine.snapshot.cards.isEmpty)
        let queued = try #require(h.engine.snapshot.snoozedCards.first)
        #expect(queued.id == original.id)
        #expect(queued.wakeAt == original.wakeAt)
        #expect(queued.card.messages.first?.priority == .mention)
        #expect(queued.card.messages.first?.attachment == attachment)
        #expect(h.scheduler.pendingCount == 1)

        if unlockAfterDeadline { h.scheduler.advance(by: 60) }
        let unlock = h.engine.setScreenLocked(false)
        if unlockAfterDeadline {
            #expect(presented(unlock) == [item.id])
        } else {
            #expect(presented(unlock).isEmpty)
            #expect(h.engine.snapshot.snoozedCards == [queued])
            h.scheduler.advance(by: 60)
        }

        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.bannerNotifications.map(\.id) == [item.id])
        #expect(h.engine.bannerNotifications.first?.priority == .mention)
        #expect(h.engine.bannerNotifications.first?.attachment == attachment)
        #expect(h.scheduler.pendingCount == 0)
        #expect(h.engine.wakeDueSnoozedCards().isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func wakeAllKeepsOverflowInSnooze(hidden: Bool, overdue: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let items = (1...5).map { index in
            makeNotif(recId: Int64(index), title: "Grafana Alerts \(index)", body: "Grafana: [FIRING:1] Alert",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        for (index, item) in items.enumerated() {
            h.engine.show(item)
            h.engine.snoozeCard(cardId: item.id, duration: Double(60 + index))
        }
        let all = h.engine.snapshot.snoozedCards
        try #require(all.flatMap(\.card.messages).map(\.id) == items.map(\.id))
        let dms = (10...13).map { index in
            makeNotif(recId: Int64(index), title: "Person \(index)", body: "Direct message \(index)",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        h.engine.showBatch(dms)
        if overdue {
            h.scheduler.advance(by: 64)
            try #require(h.engine.snapshot.snoozedCards == all)
            try #require(h.scheduler.pendingCount == 0)
        }
        if hidden { h.engine.setBannerStackHidden(true) }
        try #require(h.engine.snapshot.isBannerStackHidden == hidden)

        let effects = h.engine.wakeAllSnoozedCards()
        let firstFour = items.prefix(4).map(\.id)
        #expect(presented(effects) == (hidden ? [] : firstFour))
        #expect(h.engine.bannerNotifications.map(\.id) == firstFour)
        #expect(h.engine.snapshot.snoozedCards == Array(all.suffix(1)))
        #expect(h.scheduler.pendingCount == (overdue ? 0 : 1))
        if hidden { #expect(presented(h.engine.setBannerStackHidden(false)) == firstFour) }

        let fifth = items[4]
        let dismiss = h.engine.dismissBanner(notificationId: items[0].id)
        #expect(presented(dismiss) == (overdue ? [fifth.id] : []))
        if !overdue { h.scheduler.advance(by: 64) }
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.bannerNotifications.map(\.id) == items.dropFirst().map(\.id))
        #expect(h.engine.wakeDueSnoozedCards().isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test func wakeAllWhileLockedPreservesSnoozeUntilDue() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let item = makeNotif(recId: 1, title: "Person", body: "Direct message",
                             deliveredDate: h.clock.now(), channelId: "1")
        h.engine.show(item)
        h.engine.snoozeCard(cardId: item.id, duration: 60)
        let snooze = try #require(h.engine.snapshot.snoozedCards.first)
        h.engine.setScreenLocked(true)

        #expect(h.engine.wakeAllSnoozedCards().isEmpty)
        #expect(h.engine.snapshot.snoozedCards == [snooze])
        #expect(h.engine.snapshot.cards.isEmpty)
        #expect(h.scheduler.pendingCount == 1)
        h.scheduler.advance(by: 60)

        #expect(presented(h.engine.setScreenLocked(false)) == [item.id])
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.bannerNotifications.map(\.id) == [item.id])
        #expect(h.engine.wakeDueSnoozedCards().isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test
    func blockedSnoozeDoesNotDelayLaterWake() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let bot = makeNotif(recId: 1, title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                            deliveredDate: h.clock.now(), channelId: "123")
        let later = makeNotif(recId: 2, title: "Later", body: "Direct message",
                              deliveredDate: h.clock.now(), channelId: "124")
        try #require(bot.priority == .bot && later.priority == .dm)
        h.engine.showBatch([bot, later])
        h.engine.snoozeCard(cardId: bot.id, duration: 60)
        h.engine.snoozeCard(cardId: later.id, duration: 90)
        let dms = (1...4).map { index in
            makeNotif(recId: Int64(10 + index), title: "Person \(index)", body: "Direct message \(index)",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        h.engine.showBatch(dms)
        try #require(h.engine.bannerNotifications.map(\.id) == dms.map(\.id))

        h.scheduler.advance(by: 89)
        #expect(h.engine.snapshot.snoozedCards.flatMap(\.card.messages).map(\.id) == [bot.id, later.id])
        #expect(h.engine.bannerNotifications.map(\.id) == dms.map(\.id))
        #expect(h.scheduler.pendingCount == 1)
        h.scheduler.advance(by: 1)
        #expect(h.engine.snapshot.snoozedCards.flatMap(\.card.messages).map(\.id) == [bot.id])
        #expect(h.engine.bannerNotifications.map(\.id) == Array(dms.dropFirst()).map(\.id) + [later.id])
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: ["last", "selected pinned"])
    func undoOnPinnedBoardRetainsHistoryUntilRoomOpens(action: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(recId: 1, title: "Dismissed", body: "Direct message",
                             deliveredDate: h.clock.now(), channelId: "1")
        engine.show(item)
        let card = try #require(engine.snapshot.cards.first)
        if action == "selected pinned" { engine.togglePin(cardId: card.id) }
        engine.dismissCard(cardId: card.id)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now())
        func undo() -> (restoredTitle: String?, effects: [BoardEffect]) {
            action == "last" ? engine.restoreLastDismissed() : engine.restoreDismissed(cardId: card.id)
        }

        let blocked = undo()
        #expect(blocked.restoredTitle == nil)
        #expect(blocked.effects.isEmpty)
        #expect(engine.snapshot.dismissedHistory.map(\.id) == [card.id])
        #expect(Set(engine.snapshot.cards.map(\.id)) == pinned)
        #expect(engine.snapshot.highlightedCardId == nil)

        let toRead = try #require(engine.snapshot.cards.first?.channelId)
        engine.markChannelRead(channelId: toRead, knownTitles: [])
        #expect(undo().restoredTitle == item.title)
        #expect(engine.snapshot.highlightedCardId == card.id)
        #expect(engine.snapshot.cards.flatMap(\.messages).filter { $0.id == item.id }.count == 1)
        #expect(!engine.snapshot.dismissedHistory.contains { $0.id == card.id })
    }

    @Test(arguments: [false, true], ["unread", "read", "muted again"])
    func muteUndoRetriesWhenPinnedBoardOpens(temporary: Bool, stateBeforeOpening: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(recId: 1, title: "Muted room", body: "Sender: Pending work",
                             deliveredDate: h.clock.now(), channelId: "1")
        engine.show(item)
        let card = try #require(engine.snapshot.cards.first)
        let target = try #require(engine.roomMuteTarget(for: item))
        _ = engine.muteRoom(target, duration: temporary ? 600 : nil)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now())

        _ = engine.undoRoomMute(target, temporarily: temporary)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pinned)
        #expect(engine.snapshot.highlightedCardId == nil)
        #expect(h.scheduler.pendingCount == 0)
        if stateBeforeOpening == "read" { engine.markChannelRead(channelId: "1", knownTitles: []) }
        if stateBeforeOpening == "muted again" {
            _ = engine.muteRoom(target, duration: 60)
            h.scheduler.advance(by: 61)
        }

        let first = try #require(engine.snapshot.cards.first)
        engine.dismissCard(cardId: first.id)
        if stateBeforeOpening == "unread" {
            #expect(engine.snapshot.cards.first { $0.id == card.id }?.messages.map(\.id) == [item.id])
        } else {
            #expect(!engine.snapshot.cards.contains { $0.id == card.id })
        }
        let second = try #require(engine.snapshot.cards.first { $0.isPinned })
        engine.dismissCard(cardId: second.id)
        #expect(engine.snapshot.cards.flatMap(\.messages).filter { $0.id == item.id }.count == (stateBeforeOpening == "unread" ? 1 : 0))
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test func overdueSnoozeDoesNotDisplaceMuteUndoFromSameOpening() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let muted = makeNotif(recId: 1, title: "Muted room", body: "Sender: An ordinary message",
                              deliveredDate: h.clock.now(), channelId: "1")
        let snoozed = makeNotif(recId: 2, title: "Deferred", body: "Direct message",
                                deliveredDate: h.clock.now(), channelId: "2")
        engine.show(muted)
        let target = try #require(engine.roomMuteTarget(for: muted))
        _ = engine.muteRoom(target)
        engine.show(snoozed)
        engine.snoozeCard(cardId: try #require(engine.snapshot.cards.first?.id), duration: 60)
        _ = try fillPinnedBoard(engine, now: h.clock.now())
        _ = engine.undoRoomMute(target, temporarily: false)
        h.scheduler.advance(by: 60)

        engine.dismissCard(cardId: try #require(engine.snapshot.cards.first?.id))
        #expect(engine.snapshot.cards.flatMap(\.messages).filter { $0.id == muted.id }.count == 1)
        #expect(engine.snapshot.snoozedCards.flatMap(\.card.messages).map(\.id) == [snoozed.id])
        #expect(h.scheduler.pendingCount == 0)

        engine.dismissCard(cardId: try #require(engine.snapshot.cards.first { $0.isPinned }?.id))
        #expect(engine.snapshot.cards.flatMap(\.messages).filter { $0.id == muted.id || $0.id == snoozed.id }.count == 2)
        #expect(engine.snapshot.snoozedCards.isEmpty)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func remoteClearRetriesCapacityBlockedSnooze(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let engine = h.engine
        let now = h.clock.now()
        let due = makeNotif(recId: 1, title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                            deliveredDate: now, channelId: "1001")
        let future = makeNotif(recId: 2, title: "Later", body: "Later reminder",
                               deliveredDate: now, channelId: "1002")
        try #require(due.priority == .bot)
        for (item, duration) in [(due, 60.0), (future, 120.0)] {
            engine.show(item)
            let cardID = mode == .banner
                ? item.id
                : try #require(engine.snapshot.cards.first { $0.messages.contains(item) }?.id)
            engine.snoozeCard(cardId: cardID, duration: duration)
        }
        let deferred = engine.snapshot.snoozedCards
        try #require(deferred.flatMap(\.card.messages).map(\.id) == [due.id, future.id])
        let futureEntry = try #require(deferred.last)

        let capacity = mode == .banner ? 4 : 30
        if mode == .banner {
            engine.showBatch((1...capacity).map { index in
                makeNotif(recId: Int64(10 + index), title: "Person \(index)", body: "Direct message \(index)",
                          deliveredDate: now, channelId: String(index))
            })
        } else {
            _ = try fillPinnedBoard(engine, now: now)
        }
        try #require(engine.visibleCount == capacity)
        h.scheduler.advance(by: 60)
        try #require(engine.snapshot.snoozedCards == deferred)
        try #require(engine.visibleCount == capacity)
        try #require(h.scheduler.pendingCount == 1)

        let effects = engine.dismissActiveNotifications()

        func activeIDs() -> [UUID] {
            mode == .banner ? engine.bannerNotifications.map(\.id) : engine.snapshot.cards.flatMap(\.messages).map(\.id)
        }

        #expect(activeIDs() == [due.id])
        #expect(engine.snapshot.snoozedCards == [futureEntry])
        #expect(effects.last { if case .notifyActiveCountChanged = $0 { return true }; return false }
                == .notifyActiveCountChanged(1))
        if mode == .banner {
            let clearIndex = try #require(effects.firstIndex(of: .dismissAllBanners))
            #expect(presented(effects) == [due.id])
            #expect(presented(Array(effects.suffix(from: clearIndex))) == [due.id])
        } else {
            #expect(effects.last { if case .renderBoard = $0 { return true }; return false } == .renderBoard(engine.snapshot))
        }

        h.scheduler.advance(by: 60)
        #expect(Set(activeIDs()) == Set([due.id, future.id]))
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: [true, false])
    func verifiedRoomCorrelationRetriesBannerSnoozeAfterRetirementOrDowngrade(retire: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"], toastDuration: 0))
        let engine = h.engine
        let due = makeNotif(recId: 1, title: "Deferred", body: "Sender: Earlier note",
                            deliveredDate: h.clock.now(), channelId: "101")
        try #require(due.priority == .group)
        engine.show(due)
        engine.snoozeCard(cardId: due.id, duration: 60)
        let waiting = try #require(engine.snapshot.snoozedCards.first)

        var receipt = makeNotif(recId: 2, title: "Room", body: "Sender: Ordinary message",
                                deliveredDate: h.clock.now(), channelId: retire ? nil : "102",
                                attachment: NotificationAttachment(title: "@김개발", text: nil, titleLink: nil, colorHex: nil))
        receipt.channelIdInferredFromTitle = !retire
        receipt.roomReadAccountGeneration = 0
        let others = (3...5).map { n in
            makeNotif(recId: Int64(n), title: "Person \(n)", body: "Direct message \(n)",
                      deliveredDate: h.clock.now(), channelId: String(n))
        }
        engine.showBatch([receipt] + others)
        try #require(engine.visibleCount == 4)
        try #require(engine.bannerNotifications.first?.priority == .mention)
        #expect(engine.markRoomsRead([RoomReadReceipt(channelId: "103", through: 1, unsequencedThrough: nil)],
                                    tenantHost: nil, accountGeneration: 0).isEmpty)
        h.scheduler.advance(by: 60)
        try #require(engine.snapshot.snoozedCards == [waiting])

        var verified = DoorayNotification(
            recId: 0, title: receipt.title, subtitle: nil, body: receipt.cleanBody, sender: receipt.sender,
            priority: .group, deliveredDate: receipt.deliveredDate, isTest: false,
            channelId: "103", channelSeq: retire ? 1 : 2
        )
        verified.roomReadAccountGeneration = 0
        let effects = engine.correlateReply(verified, with: receipt.id)
        #expect(effects.contains(.dismissBanner(receipt.id)))
        #expect(presented(effects) == [due.id])
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(Set(engine.bannerNotifications.map(\.id)) == Set(others.map(\.id) + [due.id]))
        #expect(presented(engine.correlateReply(verified, with: receipt.id)).isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    enum PartialReadAdmission: CaseIterable {
        case dropsPriority, dropsLatestDate, retainsMention, pinnedSurvivor
    }

    @Test(arguments: PartialReadAdmission.allCases,
          ["known", "explicit", "automatic", "verified room"].flatMap { sequence in
              [false, true].map { (sequence, $0) }
          })
    func partialReadRetriesBoardRecovery(change: PartialReadAdmission, scenario: (sequence: String, muteUndo: Bool)) throws {
        let (sequence, muteUndo) = scenario
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"]))
        let engine = h.engine
        let now = h.clock.now()
        let deferred = makeNotif(recId: 1, title: "Deferred | Topic", body: "Sender: Earlier note",
                                 deliveredDate: now.addingTimeInterval(-10), channelId: "1")
        try #require(deferred.priority == .group)
        engine.show(deferred)
        let deferredID = try #require(engine.snapshot.cards.first?.id)
        let muteTarget = try #require(engine.roomMuteTarget(for: deferred))
        if muteUndo {
            _ = engine.muteRoom(muteTarget)
        } else {
            engine.snoozeCard(cardId: deferredID, duration: 60)
            let strongerDeferred = makeNotif(recId: 4, title: "Another deferred | Topic", body: "Sender: Later note",
                                             deliveredDate: now.addingTimeInterval(-5), channelId: "3")
            try #require(strongerDeferred.priority == .group)
            engine.show(strongerDeferred)
            engine.snoozeCard(cardId: try #require(engine.snapshot.cards.first?.id), duration: 61)
            try #require(engine.snapshot.snoozedCards.flatMap(\.card.messages).map(\.id) == [deferred.id, strongerDeferred.id])
        }
        let waiting = engine.snapshot.snoozedCards

        let pins = try fillPinnedBoard(engine, now: now, count: 29)
        let thread = ThreadIdentity(channelId: "2", parentRoom: "Room", topic: "Topic")
        func reply(_ seq: Int64, body: String, date: Date) -> DoorayNotification {
            var item = makeNotif(recId: seq + 1, title: "Room | Topic", body: body, deliveredDate: date, channelId: thread.channelId)
            item.thread = thread
            item.channelSeq = seq
            return item
        }
        var read = reply(1, body: change == .dropsLatestDate ? "Sender: Read this" : "Sender: @김개발 Read this",
                         date: now)
        var survivor = reply(2, body: change == .retainsMention ? "Sender: @김개발 Keep this" : "Sender: Keep this",
                             date: now.addingTimeInterval(-20))
        if sequence != "known" { read.channelSeq = nil }
        if sequence == "verified room" {
            read.thread = nil
            survivor.thread = nil
            read.roomReadAccountGeneration = 0
            survivor.roomReadAccountGeneration = 0
        }
        func resolve(_ item: DoorayNotification, through seq: Int64) -> DoorayNotification {
            var result = DoorayNotification(
                recId: 0, title: item.title, subtitle: nil, body: item.cleanBody, sender: item.sender,
                priority: item.priority, deliveredDate: item.deliveredDate, isTest: false, channelId: item.channelId,
                thread: item.thread, channelSeq: seq
            )
            result.roomReadAccountGeneration = item.roomReadAccountGeneration
            return result
        }
        let resolved = resolve(read, through: 1)
        try #require(read.priority == (change == .dropsLatestDate ? .group : .mention))
        try #require(survivor.priority == (change == .retainsMention ? .mention : .group))
        engine.showBatch([read, survivor])
        let resident = try #require(engine.snapshot.cards.first { !$0.isPinned })
        try #require(Set(resident.messages.map(\.id)) == Set([read.id, survivor.id]))
        if change == .pinnedSurvivor { engine.togglePin(cardId: resident.id) }

        if muteUndo {
            _ = engine.undoRoomMute(muteTarget, temporarily: false)
            try #require(Set(engine.snapshot.cards.map(\.id)) == pins.union([resident.id]))
        } else {
            h.scheduler.advance(by: 61)
        }
        try #require(engine.snapshot.snoozedCards == waiting)
        try #require(h.scheduler.pendingCount == 0)
        try #require(engine.snapshot.cards.count == 30)

        func markRead(through: Int64) -> [BoardEffect] {
            if sequence == "verified room" {
                return engine.markRoomsRead([RoomReadReceipt(channelId: thread.channelId, through: through, unsequencedThrough: nil)],
                                            tenantHost: nil, accountGeneration: 0)
            }
            return engine.markThreadRead(channelId: thread.channelId, through: through)
        }
        func correlate(_ item: DoorayNotification, with id: UUID) -> [BoardEffect] {
            sequence == "automatic" ? engine.show(item) : engine.correlateReply(item, with: id)
        }
        let readEffects = markRead(through: 1)
        if sequence != "known" {
            #expect(readEffects.isEmpty)
            _ = correlate(resolve(survivor, through: 2), with: survivor.id)
            #expect(Set(engine.snapshot.cards.map(\.id)) == pins.union([resident.id]))
            #expect(engine.snapshot.snoozedCards == waiting)
        }
        let effects = sequence == "known" ? readEffects : correlate(resolved, with: read.id)
        let admitted = change == .dropsPriority || change == .dropsLatestDate
        let expectedActive = admitted ? deferredID : resident.id
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins.union([expectedActive]))
        #expect(engine.snapshot.cards.first { $0.id == expectedActive }?.messages.map(\.id)
                == [admitted ? deferred.id : survivor.id])
        #expect(engine.snapshot.snoozedCards == (admitted ? Array(waiting.dropFirst()) : waiting))
        #expect(effects.filter { $0 == .scheduleNextSnoozeWake(at: nil) }.count == (admitted && !muteUndo ? 1 : 0))
        #expect(effects.last == .renderBoard(engine.snapshot))
        #expect(markRead(through: 1).isEmpty)
        if sequence != "known" {
            let afterRead = engine.snapshot.cards
            _ = correlate(resolved, with: read.id)
            #expect(engine.snapshot.cards == afterRead)
        }
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: [true, false])
    func partialReadRetriesOverdueBannerSnoozeOnlyWhenGroupLosesItsPriority(retainsMention: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"]))
        let engine = h.engine
        let now = h.clock.now()
        let deferred = makeNotif(recId: 1, title: "Deferred | Topic", body: "Sender: Earlier note",
                                 deliveredDate: now, channelId: "101")
        try #require(deferred.priority == .group)
        engine.show(deferred)
        engine.snoozeCard(cardId: deferred.id, duration: 60)
        let waiting = try #require(engine.snapshot.snoozedCards.first)

        let thread = ThreadIdentity(channelId: "102", parentRoom: "Room", topic: "Topic")
        func reply(_ seq: Int64, body: String) -> DoorayNotification {
            var item = makeNotif(recId: seq + 1, title: "Room | Topic", body: body, deliveredDate: now, channelId: thread.channelId)
            item.thread = thread
            item.channelSeq = seq
            return item
        }
        let read = reply(1, body: "Sender: @김개발 Read this")
        let survivor = reply(2, body: retainsMention ? "Sender: @김개발 Keep this" : "Sender: Keep this")
        let otherGroups = (3...5).map { index in
            makeNotif(recId: Int64(index + 1), title: "Person \(index)", body: "Direct message \(index)",
                      deliveredDate: now, channelId: String(index))
        }
        try #require(read.priority == .mention && otherGroups.allSatisfy { $0.priority < deferred.priority })
        engine.showBatch([read, survivor] + otherGroups)
        try #require(engine.visibleCount == 4)
        try #require(engine.bannerNotifications.map(\.id) == ([read, survivor] + otherGroups).map(\.id))

        h.scheduler.advance(by: 60)
        try #require(engine.snapshot.snoozedCards == [waiting])
        try #require(h.scheduler.pendingCount == 0)

        let effects = engine.markThreadRead(channelId: thread.channelId, through: 1)
        #expect(presented(effects) == (retainsMention ? [] : [deferred.id]))
        #expect(Set(engine.bannerNotifications.map(\.id)) == Set(otherGroups.map(\.id) + [retainsMention ? survivor.id : deferred.id]))
        #expect(engine.snapshot.snoozedCards == (retainsMention ? [waiting] : []))
        #expect(engine.markThreadRead(channelId: thread.channelId, through: 1).isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: ["attachment", "confirmed thread", "correlated reply", "partial attachment"])
    func overdueBoardSnoozeRetriesWhenLateFilteringOpensSlot(change: String) throws {
        let title = "Room | Topic"
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mutedKeywords: ["private marker"]))
        let engine = h.engine
        let deferred = makeNotif(recId: 1, title: "Deferred", body: "Sender: Earlier note",
                                 deliveredDate: h.clock.now().addingTimeInterval(-10), channelId: "1")
        engine.show(deferred)
        engine.snoozeCard(cardId: try #require(engine.snapshot.cards.first?.id), duration: 60)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now(), count: 29)
        let late = makeNotif(recId: 2, title: title, body: "Sender: Photo",
                             deliveredDate: h.clock.now(), channelId: change == "correlated reply" ? nil : "2")
        let survivor = makeNotif(recId: 3, title: title, body: "Other: Keep this message",
                                 deliveredDate: h.clock.now(), channelId: "2")
        if change == "confirmed thread" || change == "correlated reply" { engine.hideChannel(title: "Room") }
        engine.show(late)
        if change == "partial attachment" { engine.show(survivor) }
        try #require(engine.snapshot.cards.count == 30)
        h.scheduler.advance(by: 60)
        try #require(engine.snapshot.snoozedCards.count == 1)
        #expect(h.scheduler.pendingCount == 0)

        let effects: [BoardEffect]
        switch change {
        case "confirmed thread":
            effects = engine.confirmThreads([ThreadIdentity(channelId: "2", parentRoom: "Room", topic: "Topic")])
        case "correlated reply":
            let thread = ThreadIdentity(channelId: "2", parentRoom: "Room", topic: "Topic")
            let reply = DoorayNotification(recId: 0, title: title, subtitle: nil, body: late.cleanBody,
                                           sender: "Sender", deliveredDate: late.deliveredDate, isTest: false,
                                           channelId: "2", thread: thread, channelSeq: 5)
            effects = engine.correlateReply(reply, with: late.id)
        default:
            let attachment = NotificationAttachment(title: "private marker", text: nil, titleLink: nil, colorHex: nil)
            let result = engine.applyAttachment(notificationId: late.id, channelId: "2", attachment: attachment)
            #expect(result.applied)
            effects = result.effects
        }
        #expect(engine.snapshot.cards.count == 30)
        #expect(pinned.isSubset(of: Set(engine.snapshot.cards.map(\.id))))
        let active = engine.snapshot.cards.flatMap(\.messages).map(\.id)
        #expect(!active.contains(late.id))
        if change == "partial attachment" {
            #expect(active.contains(survivor.id))
            #expect(!active.contains(deferred.id))
            #expect(engine.snapshot.snoozedCards.count == 1)
        } else {
            #expect(active.filter { $0 == deferred.id }.count == 1)
            #expect(engine.snapshot.snoozedCards.isEmpty)
            #expect(effects.contains(.scheduleNextSnoozeWake(at: nil)))
        }
        h.scheduler.advance(by: 120)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == active)
        #expect(h.scheduler.pendingCount == 0)
    }

    enum BoardRankCorrection: CaseIterable {
        case attachmentExclusion, attachmentMentionRetraction, keywordFilter, mentionRule, vipRule
        case threadConfirmation, roomMute, autoExpiry, learnedBroadcast, batchReplacement
    }

    @Test(arguments: BoardRankCorrection.allCases, [false, true])
    func weakerBoardSurvivorRetriesRecovery(change: BoardRankCorrection, muteUndo: Bool) throws {
        let title = "Resident | Topic"
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"],
            autoExpireOption: change == .autoExpiry ? .minutes30 : .off,
            vipChannelTitles: change == .vipRule ? [title] : [],
            mutedKeywords: change == .attachmentExclusion ? ["private marker"] : []
        ))
        let engine = h.engine
        let now = h.clock.now()
        let deferred = makeNotif(recId: 1, title: change == .autoExpiry ? "Deferred" : "Deferred | Topic",
                                 body: change == .autoExpiry ? "Earlier note" : "Sender: Earlier note",
                                 deliveredDate: now.addingTimeInterval(-10), channelId: "1")
        try #require(deferred.priority == (change == .autoExpiry ? .dm : .group))
        engine.show(deferred)
        let deferredID = try #require(engine.snapshot.cards.first?.id)
        let muteTarget = try #require(engine.roomMuteTarget(for: deferred))
        if muteUndo {
            _ = engine.muteRoom(muteTarget)
        } else {
            engine.snoozeCard(cardId: deferredID, duration: 60)
        }

        let pins = try fillPinnedBoard(engine, now: now, count: 29)
        var old = makeNotif(recId: 2, title: change == .autoExpiry ? "Resident" : title,
                            body: change == .autoExpiry ? "Surviving message" : "Sender: Surviving message",
                            deliveredDate: now.addingTimeInterval(-20), channelId: "2")
        try #require(old.priority == (change == .autoExpiry ? .dm : .group))
        if change == .roomMute { old.channelIdInferredFromTitle = true }
        let laterBody: String
        switch change {
        case .mentionRule: laterBody = "Sender: @김개발 Read this"
        case .keywordFilter: laterBody = "Sender: private marker"
        case .threadConfirmation: laterBody = "Sender: Ordinary reply"
        case .learnedBroadcast, .batchReplacement: laterBody = "커스텀알람"
        default: laterBody = "Sender: Later message"
        }
        let losesPriorityOrVIP = [.vipRule, .mentionRule, .threadConfirmation, .attachmentMentionRetraction,
                                 .learnedBroadcast, .batchReplacement].contains(change)
        let isBroadcast = change == .learnedBroadcast || change == .batchReplacement
        var later = makeNotif(recId: 3, title: isBroadcast ? "Resident" : title, body: laterBody,
                              deliveredDate: losesPriorityOrVIP ? now.addingTimeInterval(-15) : now,
                              channelId: "2")
        if change == .threadConfirmation {
            // Thread identity supersedes the earlier direct-opponent evidence, not the delivered body.
            later.hasVerifiedDirectOpponent = true
            later.priority = NotificationClassifier.priority(for: later, rule: h.store.load().mentionRule)
            try #require(later.priority == .dm)
        }
        if isBroadcast { try #require(later.priority == .dm) }
        if change == .autoExpiry { try #require(later.priority == .group) }
        engine.showBatch([old, later])
        if change == .attachmentMentionRetraction {
            let mention = NotificationAttachment(title: "@김개발", text: nil, titleLink: nil, colorHex: nil)
            try #require(engine.applyAttachment(notificationId: later.id, channelId: "2", attachment: mention).applied)
        }
        let resident = try #require(engine.snapshot.cards.first { !$0.isPinned })
        try #require(resident.messages.map(\.id) == [later.id, old.id])
        if muteUndo {
            _ = engine.undoRoomMute(muteTarget, temporarily: false)
        } else {
            h.scheduler.advance(by: 60)
            try #require(engine.snapshot.snoozedCards.count == 1)
        }
        try #require(Set(engine.snapshot.cards.map(\.id)) == pins.union([resident.id]))
        try #require(h.scheduler.pendingCount == 0)

        let effects: [BoardEffect]
        switch change {
        case .attachmentExclusion, .attachmentMentionRetraction:
            let attachment = NotificationAttachment(title: change == .attachmentExclusion ? "private marker" : "ordinary",
                                                    text: nil, titleLink: nil, colorHex: nil)
            let result = engine.applyAttachment(notificationId: later.id, channelId: "2", attachment: attachment)
            #expect(result.applied)
            effects = result.effects
        case .keywordFilter:
            h.store.update { $0.mutedKeywords = ["private marker"] }
            effects = engine.applyFilterChanges()
        case .mentionRule:
            h.store.update { $0.mentionKeywords = [] }
            effects = engine.reclassifyAll()
        case .vipRule:
            effects = engine.removeVIPRule(title: title)
        case .threadConfirmation:
            effects = engine.confirmThreads([ThreadIdentity(channelId: "2", parentRoom: "Resident", topic: "Topic")])
        case .roomMute:
            effects = engine.muteRoom(.conversation("2"))
        case .autoExpiry:
            h.clock.set(now.addingTimeInterval(1_801))
            effects = engine.pruneExpiredNotifications()
        case .learnedBroadcast, .batchReplacement:
            let broadcast = makeNotif(recId: 4, title: "Another room", body: laterBody, deliveredDate: now, channelId: "3")
            if change == .batchReplacement {
                let replacement = makeNotif(recId: 5, title: "New | Topic", body: "Sender: A new note",
                                            deliveredDate: now, channelId: "4")
                effects = engine.showBatch([broadcast, replacement])
                let active = engine.snapshot.cards.filter { !$0.isPinned }
                #expect(active.flatMap(\.messages).map(\.id) == [replacement.id])
                #expect(Set(engine.snapshot.cards.filter(\.isPinned).map(\.id)) == pins)
                #expect(engine.snapshot.snoozedCards.count == (muteUndo ? 0 : 1))
                #expect(effects.last == .renderBoard(engine.snapshot))
                #expect(h.scheduler.pendingCount == 0)
                engine.dismissCard(cardId: try #require(active.first?.id))
                #expect(Set(engine.snapshot.cards.map(\.id)) == pins.union([deferredID]))
                return
            }
            effects = engine.show(broadcast)
        }
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins.union([deferredID]))
        let restored = engine.snapshot.cards.first { $0.id == deferredID }
        #expect(restored?.messages.map(\.id) == [deferred.id])
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(effects.filter { $0 == .scheduleNextSnoozeWake(at: nil) }.count == (muteUndo ? 0 : 1))
        #expect(effects.last == .renderBoard(engine.snapshot))
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: ["manual", "due", "bulk", "mention", "new delivery"])
    func wakeOnPinnedBoardRetainsSnoozeUntilRoomOpens(action: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@Demo"]))
        let engine = h.engine
        let item = makeNotif(recId: 1, title: "Deferred", body: "Photo: 사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: "1")
        engine.show(item)
        let id = try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: id, duration: 60)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now())

        switch action {
        case "manual":
            #expect(engine.wakeSnoozedCard(cardId: snooze.id).isEmpty)
        case "bulk":
            #expect(engine.wakeAllSnoozedCards().isEmpty)
        case "due":
            h.scheduler.advance(by: 60)
        case "mention":
            let attachment = NotificationAttachment(title: "@Demo review", text: nil, titleLink: nil, colorHex: nil)
            let result = engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
            #expect(result.applied)
            #expect(!result.effects.contains(.notifyPromotedToMention))
            #expect(engine.snapshot.snoozedCards.first?.card.messages.first?.attachment == attachment)
        case "new delivery":
            let later = makeNotif(recId: 2, title: item.title, body: "Sender: Another message",
                                  deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "1")
            engine.show(later)
        default: return
        }

        #expect(engine.snapshot.snoozedCards.map(\.id) == [snooze.id])
        #expect(engine.snapshot.snoozedCards.map(\.wakeAt) == [snooze.wakeAt])
        #expect(Set(engine.snapshot.cards.map(\.id)) == pinned)
        #expect(engine.snapshot.highlightedCardId == nil)
        #expect(h.scheduler.pendingCount == (action == "due" ? 0 : 1))
        h.scheduler.advance(by: 120)
        #expect(h.scheduler.pendingCount == 0)
        #expect(engine.snapshot.snoozedCards.map(\.id) == [snooze.id])

        let admitted = try #require(engine.snapshot.cards.first)
        switch action {
        case "manual": engine.togglePin(cardId: admitted.id)
        case "due": engine.markChannelRead(channelId: try #require(admitted.channelId), knownTitles: [])
        case "bulk": engine.snoozeCard(cardId: admitted.id, duration: 180)
        default: engine.dismissCard(cardId: admitted.id)
        }
        #expect(!engine.snapshot.snoozedCards.contains { $0.id == snooze.id })
        #expect(engine.snapshot.cards.flatMap(\.messages).filter { $0.id == item.id }.count == 1)
        #expect(engine.wakeDueSnoozedCards().isEmpty)
        #expect(h.scheduler.pendingCount == (action == "bulk" ? 1 : 0))
    }

    @Test(arguments: ["available", "future", "locked", "paused", "full", "eviction", "pinned", "muted"])
    func modeSwitchRetriesDueSnoozeOnlyWhenAdmitted(state: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(recId: 1, title: "Grafana Alerts",
                             body: "Grafana: [FIRING:1] Alert", deliveredDate: h.clock.now(), channelId: "1")
        let future = makeNotif(recId: 2, title: "Later", body: "Direct message",
                               deliveredDate: h.clock.now(), channelId: "2")
        try #require(item.priority == .bot)
        engine.show(item)
        let original = try #require(engine.snapshot.cards.first)
        if state == "pinned" { engine.togglePin(cardId: original.id) }
        engine.snoozeCard(cardId: original.id, duration: 60)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        engine.show(future)
        engine.snoozeCard(cardId: try #require(engine.snapshot.cards.first?.id), duration: 180)
        let later = try #require(engine.snapshot.snoozedCards.last)
        let pins = try fillPinnedBoard(engine, now: h.clock.now())

        let fillsBannerStack = state == "full" || state == "eviction"
        let residents: [DoorayNotification]
        if fillsBannerStack {
            residents = (3...6).map { index in
                let isBot = state == "eviction" && index == 3
                return makeNotif(recId: Int64(index), title: isBot ? "Grafana Other" : "Person \(index)",
                                 body: isBot ? "Grafana: [FIRING:2] Other" : "Direct message \(index)",
                                 deliveredDate: h.clock.now(), channelId: String(index))
            }
            engine.setDisplayMode(.banner)
            engine.showBatch(residents)
            engine.setDisplayMode(.dedicatedBoard)
            try #require(engine.bannerNotifications.map(\.id) == residents.map(\.id))
        } else {
            residents = []
        }

        h.scheduler.advance(by: state == "future" ? 59 : 60)
        try #require(engine.snapshot.snoozedCards == [snooze, later])
        try #require(h.scheduler.pendingCount == 1)
        if state == "locked" { engine.setScreenLocked(true) }
        if state == "paused" { h.store.update { $0.isPaused = true } }
        if state == "muted" { _ = engine.muteRoom(try #require(engine.roomMuteTarget(for: item)), duration: nil) }

        let effects = engine.switchDisplayMode()
        let wokeOnSwitch = state == "available" || state == "eviction"
        let visibleOnSwitch = (state == "eviction" ? Array(residents.dropFirst()) : residents).map(\.id)
            + (wokeOnSwitch ? [item.id] : [])
        #expect(presented(effects) == visibleOnSwitch)
        #expect(engine.bannerNotifications.map(\.id) == visibleOnSwitch)
        #expect(engine.snapshot.snoozedCards == (wokeOnSwitch || state == "muted" ? [later] : [snooze, later]))
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
        #expect(engine.snapshot.cards.allSatisfy { $0.isPinned })
        #expect(h.scheduler.pendingCount == 1)

        switch state {
        case "future":
            h.scheduler.advance(by: 1)
        case "locked":
            #expect(presented(engine.setScreenLocked(false)) == [item.id])
        case "paused":
            h.store.update { $0.isPaused = false }
            #expect(presented(engine.wakeDueSnoozedCards()) == [item.id])
        case "full":
            #expect(presented(engine.dismissBanner(notificationId: try #require(residents.first?.id))) == [item.id])
        case "pinned":
            let opening = try #require(engine.snapshot.cards.first?.channelId)
            #expect(presented(engine.markChannelRead(channelId: opening, knownTitles: [])) == [item.id])
            #expect(engine.snapshot.cards.first { $0.id == original.id }?.isPinned == true)
        default: break
        }
        #expect(engine.snapshot.snoozedCards == [later])
        #expect(engine.bannerNotifications.filter { $0.id == item.id }.count == (state == "muted" ? 0 : 1))
        #expect(h.scheduler.pendingCount == 1)
        h.scheduler.advance(by: 120)
        #expect(engine.bannerNotifications.filter { $0.id == future.id }.count == 1)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: ["@Demo review", "excluded-marker @Demo", "excluded-marker"])
    func lateAttachmentUpdatesPinnedSnoozeAndReplayedBanner(attachmentTitle: String) throws {
        let excluded = attachmentTitle == "excluded-marker"
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, mentionKeywords: ["@Demo"],
            playSoundOnHighPriority: true, mutedKeywords: ["excluded-marker"]
        ))
        let engine = h.engine
        let existingPins = try fillPinnedBoard(engine, now: h.clock.now(), count: 29)
        let item = makeNotif(recId: 1, title: "Deferred", body: "Sender: 사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: "1")
        try #require(item.priority == .group)
        try #require(engine.show(item).contains(.requestAttachmentEnrichment(notification: item, channelId: "1")))
        let original = try #require(engine.snapshot.cards.first { $0.messages.contains { $0.id == item.id } })
        engine.togglePin(cardId: original.id)
        engine.snoozeCard(cardId: original.id, duration: 60)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        try #require(snooze.card.isPinned && snooze.card.id == original.id)
        let last = makeNotif(recId: 130, title: "Last pin", body: "Sender: Last message",
                             deliveredDate: h.clock.now(), channelId: "130")
        engine.show(last)
        let lastCard = try #require(engine.snapshot.cards.first { $0.messages.contains { $0.id == last.id } })
        engine.togglePin(cardId: lastCard.id)
        let pins = existingPins.union([lastCard.id])
        try #require(Set(engine.snapshot.cards.map(\.id)) == pins)
        engine.setDisplayMode(.banner)
        h.clock.advance(by: 3)

        let replay = engine.replayNotification(id: item.id)
        try #require(presented(replay) == [item.id])
        #expect(!replay.contains(.playHighPrioritySound))
        #expect(!replay.contains(.notifyPromotedToMention))
        try #require(engine.snapshot.snoozedCards == [snooze])
        try #require(engine.bannerNotifications.map(\.id) == [item.id])

        let attachment = NotificationAttachment(title: attachmentTitle, text: nil, titleLink: nil,
                                                colorHex: nil, previewData: Data([1]))
        let completion = engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
        #expect(completion.applied)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
        #expect(engine.snapshot.cards.allSatisfy { $0.isPinned })
        let retained = try #require(engine.snapshot.snoozedCards.first)
        #expect(engine.snapshot.snoozedCards.count == 1)
        #expect(retained.id == snooze.id && retained.wakeAt == snooze.wakeAt && retained.card.isPinned)
        #expect(retained.card.messages.first?.attachment == attachment)
        #expect(retained.card.messages.first?.priority == (excluded ? .group : .mention))
        #expect(presented(completion.effects).isEmpty)

        if excluded {
            #expect(engine.bannerNotifications.isEmpty)
            #expect(completion.effects.filter { $0 == .dismissBanner(item.id) }.count == 1)
        } else {
            let banner = try #require(engine.bannerNotifications.first)
            #expect(engine.bannerNotifications.map(\.id) == [item.id])
            #expect(banner.attachment == attachment && banner.priority == .mention)
            #expect(completion.effects.filter { $0 == .updateBanner(banner) }.count == 1)
        }
        #expect(completion.effects.filter { $0 == .notifyPromotedToMention }.count == (excluded ? 0 : 1))
        #expect(completion.effects.filter { $0 == .playHighPrioritySound }.count == (excluded ? 0 : 1))

        h.clock.advance(by: 3)
        let duplicate = engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
        #expect(!duplicate.effects.contains(.notifyPromotedToMention))
        #expect(!duplicate.effects.contains(.playHighPrioritySound))
        #expect(presented(duplicate.effects).isEmpty)
        #expect(engine.snapshot.snoozedCards.map(\.wakeAt) == [snooze.wakeAt])
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
    }

    @Test(arguments: BannerWake.allCases)
    func pinnedBannerWakeProtectsFullBoard(wake: BannerWake) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(recId: 1, title: "Deferred", body: "Sender: @김개발 please review",
                             deliveredDate: h.clock.now(), channelId: "1")
        try #require(item.priority == .mention)
        engine.show(item)
        let original = try #require(engine.snapshot.cards.first)
        engine.togglePin(cardId: original.id)
        engine.snoozeCard(cardId: original.id, duration: 60)
        let entry = try #require(engine.snapshot.snoozedCards.first)
        let pins = try fillPinnedBoard(engine, now: h.clock.now())
        engine.setDisplayMode(.banner)

        switch wake {
        case .selected: #expect(engine.wakeSnoozedCard(cardId: entry.id).isEmpty)
        case .all: #expect(engine.wakeAllSnoozedCards().isEmpty)
        case .due: h.scheduler.advance(by: 60)
        }
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
        #expect(engine.snapshot.snoozedCards.map(\.id) == [entry.id])
        #expect(engine.snapshot.snoozedCards.map(\.wakeAt) == [entry.wakeAt])
        #expect(engine.visibleCount == 0)

        h.scheduler.advance(by: 120)
        #expect(h.scheduler.pendingCount == 0)
        #expect(engine.wakeDueSnoozedCards().isEmpty)
        let opening = try #require(engine.snapshot.cards.first)
        engine.markChannelRead(channelId: try #require(opening.channelId), knownTitles: [])
        #expect(engine.visibleCount == 1)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        engine.setDisplayMode(.dedicatedBoard)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins.subtracting([opening.id]).union([original.id]))
        #expect(engine.snapshot.cards.allSatisfy { $0.isPinned })
        #expect(engine.snapshot.cards.first { $0.id == original.id }?.messages.map(\.id) == [item.id])
        #expect(engine.snapshot.dismissedHistory.isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: [false, true])
    func incomingBannerWakeKeepsOriginalPin(fullBoard: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let older = makeNotif(recId: 1, title: "Deferred", body: "Sender: @김개발 please review",
                              deliveredDate: h.clock.now(), channelId: "1")
        engine.show(older)
        let original = try #require(engine.snapshot.cards.first)
        engine.togglePin(cardId: original.id)
        engine.snoozeCard(cardId: original.id, duration: 60)
        let entry = try #require(engine.snapshot.snoozedCards.first)
        let pins = try fillPinnedBoard(engine, now: h.clock.now(), count: fullBoard ? 30 : 29)
        engine.setDisplayMode(.banner)
        h.clock.advance(by: 1)
        let newer = makeNotif(recId: 2, title: older.title, body: "Sender: Follow-up",
                              deliveredDate: h.clock.now(), channelId: older.channelId)
        let effects = engine.show(newer)

        var remainingPins = pins
        if fullBoard {
            #expect(presented(effects) == [newer.id])
            #expect(engine.snapshot.snoozedCards.map(\.id) == [entry.id])
            #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
            h.scheduler.advance(by: 60)
            #expect(h.scheduler.pendingCount == 0)
            let opening = try #require(engine.snapshot.cards.first)
            remainingPins.remove(opening.id)
            engine.markChannelRead(channelId: try #require(opening.channelId), knownTitles: [])
        } else {
            #expect(presented(effects) == [older.id, newer.id])
        }

        #expect(engine.visibleCount == 1)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        engine.setDisplayMode(.dedicatedBoard)
        #expect(Set(engine.snapshot.cards.map(\.id)) == remainingPins.union([original.id]))
        #expect(engine.snapshot.cards.allSatisfy { $0.isPinned })
        #expect(engine.snapshot.cards.first { $0.id == original.id }?.messages.map(\.id) == [newer.id, older.id])
        #expect(engine.snapshot.dismissedHistory.isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test func resnoozingWokenPinnedBannerKeepsPinButDismissUndoDoesNotRepin() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(recId: 1, title: "Deferred", body: "Sender: Earlier message",
                             deliveredDate: h.clock.now(), channelId: "1")
        engine.show(item)
        let original = try #require(engine.snapshot.cards.first)
        engine.togglePin(cardId: original.id)
        engine.snoozeCard(cardId: original.id, duration: 60)
        engine.setDisplayMode(.banner)
        engine.wakeSnoozedCard(cardId: original.id)
        try #require(engine.visibleCount == 1)

        engine.snoozeCard(cardId: item.id, duration: 90)
        #expect(engine.visibleCount == 0)
        let pending = try #require(engine.snapshot.snoozedCards.first)
        #expect(engine.snapshot.snoozedCards.count == 1)
        #expect(pending.card.isPinned)
        #expect(pending.card.id == original.id)
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.snapshot.dismissedHistory.isEmpty)

        engine.setDisplayMode(.dedicatedBoard)
        h.scheduler.advance(by: 90)
        let woken = try #require(engine.snapshot.cards.first)
        #expect(woken.id == original.id)
        #expect(woken.isPinned)
        #expect(woken.messages.map(\.id) == [item.id])
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(h.scheduler.pendingCount == 0)

        engine.dismissCard(cardId: woken.id)
        #expect(engine.restoreLastDismissed().restoredTitle == item.title)
        #expect(engine.snapshot.cards.map(\.id) == [woken.id])
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [item.id])
        #expect(engine.snapshot.cards.first?.isPinned == false)
        #expect(engine.snapshot.dismissedHistory.isEmpty)
    }

    @Test func undoMergesIntoPinnedConversationEvenAtCapacity() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(recId: 1, title: "Pinned 101", body: "Sender: Earlier message",
                             deliveredDate: h.clock.now().addingTimeInterval(-1), channelId: "101")
        engine.show(item)
        let previous = try #require(engine.snapshot.cards.first)
        engine.dismissCard(cardId: previous.id)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now())
        let matching = try #require(engine.snapshot.cards.first { $0.channelId == "101" })

        #expect(engine.restoreLastDismissed().restoredTitle == item.title)
        #expect(engine.snapshot.dismissedHistory.isEmpty)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pinned)
        #expect(engine.snapshot.highlightedCardId == matching.id)
        #expect(engine.snapshot.cards.first { $0.id == matching.id }?.messages.map(\.recId) == [101, 1])
    }

    @Test(arguments: [false, true])
    func boardSnoozeBatchKeepsOverflowWithOneSlot(due: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let items = (1...2).map { index in
            makeNotif(recId: Int64(index), title: "Deferred \(index)", body: "Direct message",
                      deliveredDate: h.clock.now().addingTimeInterval(Double(index)), channelId: String(index))
        }
        for item in items {
            engine.show(item)
            let card = try #require(engine.snapshot.cards.first)
            engine.snoozeCard(cardId: card.id, duration: 60)
        }
        let queued = engine.snapshot.snoozedCards
        let pinned = try fillPinnedBoard(engine, now: h.clock.now(), count: 29)
        if due { h.scheduler.advance(by: 60) } else { engine.wakeAllSnoozedCards() }

        let active = Set(engine.snapshot.cards.flatMap(\.messages).map(\.id))
        let remaining = engine.snapshot.snoozedCards
        #expect(pinned.isSubset(of: Set(engine.snapshot.cards.map(\.id))))
        #expect(active.intersection(items.map(\.id)).count == 1)
        #expect(remaining.count == 1)
        #expect(remaining.allSatisfy { queued.contains($0) })
        #expect(Set(remaining.flatMap(\.card.messages).map(\.id)).union(active).isSuperset(of: items.map(\.id)))
        #expect(h.scheduler.pendingCount == (due ? 0 : 1))
    }

    @Test func bannerHandoffUsesReleasedSlotsWithoutDisplacingCards() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let pins = try fillPinnedBoard(engine, now: h.clock.now(), count: 29)
        let older = makeNotif(recId: 1, title: "Waiting", body: "Direct message",
                              deliveredDate: h.clock.now(), channelId: "1")
        let newer = makeNotif(recId: 2, title: "Admitted", body: "Direct message",
                              deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "2")
        engine.setDisplayMode(.banner)
        #expect(presented(engine.showBatch([older, newer])) == [older.id, newer.id])

        engine.setDisplayMode(.dedicatedBoard)
        let admitted = try #require(engine.snapshot.cards.first { $0.messages.contains { $0.id == newer.id } })
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins.union([admitted.id]))
        let opening = try #require(engine.snapshot.cards.first { $0.isPinned })
        engine.togglePin(cardId: opening.id)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins.union([admitted.id]))
        engine.dismissCard(cardId: opening.id)
        #expect(engine.snapshot.cards.count == 30)
        #expect(engine.snapshot.cards.contains { $0.messages.map(\.id) == [older.id] })
        #expect(engine.snapshot.cards.contains { $0.id == admitted.id })
        #expect(presented(engine.setDisplayMode(.banner)).isEmpty)
    }

    @Test func bannerHandoffPreservesUnpinnedCardsAndFillsVacanciesByPriority() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let bots = (101...130).map { index in
            makeNotif(recId: Int64(index), title: "Dooray! News", body: "Bot \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index)), channelId: String(index))
        }
        engine.showBatch(bots)
        let residents = engine.snapshot.cards
        try #require(residents.count == 30)
        try #require(residents.allSatisfy { !$0.isPinned && $0.highestPriority == .bot })
        let residentIDs = Set(residents.map(\.id))
        let dm = makeNotif(recId: 1, title: "Person", body: "Direct message",
                           deliveredDate: now, channelId: "1")
        let laterBot = makeNotif(recId: 2, title: "Dooray! News", body: "Later bot",
                                 deliveredDate: now.addingTimeInterval(140), channelId: "2")
        try #require(dm.priority == .dm && laterBot.priority == .bot)

        engine.setDisplayMode(.banner)
        #expect(presented(engine.showBatch([dm, laterBot])) == [dm.id, laterBot.id])
        engine.setDisplayMode(.dedicatedBoard)
        #expect(Set(engine.snapshot.cards.map(\.id)) == residentIDs)
        #expect(presented(engine.setDisplayMode(.banner)) == [dm.id, laterBot.id])
        engine.setDisplayMode(.dedicatedBoard)

        let removed = try #require(residents.first)
        engine.dismissCard(cardId: removed.id)
        let admitted = try #require(engine.snapshot.cards.first { $0.messages.map(\.id) == [dm.id] })
        #expect(Set(engine.snapshot.cards.map(\.id)) == residentIDs.subtracting([removed.id]).union([admitted.id]))
        #expect(presented(engine.setDisplayMode(.banner)) == [laterBot.id])
        engine.setDisplayMode(.dedicatedBoard)

        let newDM = makeNotif(recId: 3, title: "Another Person", body: "New delivery",
                              deliveredDate: now.addingTimeInterval(150), channelId: "3")
        engine.show(newDM)
        #expect(engine.snapshot.cards.count == 30)
        #expect(engine.snapshot.cards.contains { $0.messages.map(\.id) == [newDM.id] })
        #expect(engine.snapshot.cards.contains { $0.id == admitted.id })
        #expect(presented(engine.setDisplayMode(.banner)) == [laterBot.id])
    }

    @Test func fullBoardMergesMatchingBannerAndShowsOnlyOverflowOnReversal() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let pins = try fillPinnedBoard(engine, now: h.clock.now())
        let matching = try #require(engine.snapshot.cards.first { $0.channelId == "101" })
        let sameRoom = makeNotif(recId: 1, title: matching.title, body: "Sender: Follow-up",
                                 deliveredDate: h.clock.now().addingTimeInterval(1), channelId: matching.channelId)
        let waiting = makeNotif(recId: 2, title: "Waiting", body: "Direct message",
                                deliveredDate: h.clock.now(), channelId: "2")
        let unrelated = makeNotif(recId: 3, title: "Unrelated", body: "Direct message",
                                  deliveredDate: h.clock.now(), channelId: "3")

        engine.setDisplayMode(.banner)
        #expect(presented(engine.showBatch([sameRoom, waiting])) == [sameRoom.id, waiting.id])
        engine.setDisplayMode(.dedicatedBoard)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
        #expect(engine.snapshot.cards.first { $0.id == matching.id }?.messages.first?.id == sameRoom.id)
        engine.show(unrelated)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
        #expect(presented(engine.setDisplayMode(.banner)) == [waiting.id])
        #expect(engine.visibleCount == 1)
        engine.setDisplayMode(.dedicatedBoard)
        #expect(presented(engine.setDisplayMode(.banner)) == [waiting.id])
    }

    enum HandoffRoomVerification: CaseIterable {
        case waitingBanner, residentCard, alreadyRead
    }

    @Test(arguments: HandoffRoomVerification.allCases)
    func fullBoardMergesUnreadBannerAfterRoomVerification(verification: HandoffRoomVerification) throws {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.ambiguousTitles = ["Shared room"]
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll),
                            readSyncWatcher: watcher)
        let engine = h.engine
        let now = h.clock.now()
        let pins = try fillPinnedBoard(engine, now: now, count: 29)
        func message(_ record: Int64, channel: String? = nil, sequence: Int64? = nil) -> DoorayNotification {
            var item = makeNotif(recId: record, title: "Shared room", body: "Sender: Message \(record)",
                                 deliveredDate: now.addingTimeInterval(Double(record)), channelId: channel)
            item.roomReadAccountGeneration = 0
            item.channelSeq = sequence
            return item
        }
        let resolvesResident = verification == .residentCard
        let existing = resolvesResident ? message(1) : message(1, channel: "1", sequence: 12)
        engine.show(existing)
        let resident = try #require(engine.snapshot.cards.first { !$0.isPinned })
        let residentIDs = pins.union([resident.id])
        let matching = resolvesResident ? message(2, channel: "1", sequence: 11) : message(2)
        let unrelated = message(3)

        engine.setDisplayMode(.banner)
        #expect(Set(presented(engine.showBatch([matching, unrelated]))) == [matching.id, unrelated.id])
        engine.setDisplayMode(.dedicatedBoard)
        try #require(Set(engine.snapshot.cards.map(\.id)) == residentIDs)
        try #require(engine.snapshot.cards.first { $0.id == resident.id }?.messages.map(\.id) == [existing.id])

        let alreadyRead = verification == .alreadyRead
        if alreadyRead {
            engine.markRoomsRead([RoomReadReceipt(channelId: "1", through: 11, unsequencedThrough: nil)],
                                 tenantHost: nil, accountGeneration: 0)
        }
        _ = engine.correlateReply(message(0, channel: "2", sequence: 11), with: unrelated.id)
        let verified = message(0, channel: "1", sequence: resolvesResident ? 12 : 11)
        let resolvingID = resolvesResident ? existing.id : matching.id
        let effects = engine.correlateReply(verified, with: resolvingID)
        _ = engine.correlateReply(verified, with: resolvingID)
        #expect(Set(engine.snapshot.cards.map(\.id)) == residentIDs)
        #expect(Set(engine.snapshot.cards.filter(\.isPinned).map(\.id)) == pins)
        let rows = try #require(engine.snapshot.cards.first { $0.id == resident.id }?.messages)
        #expect(rows.map(\.id) == (alreadyRead ? [existing.id] : [matching.id, existing.id]))
        #expect(effects.contains(.renderBoard(engine.snapshot)))
        #expect(presented(engine.setDisplayMode(.banner)) == [unrelated.id])
    }

    @Test func lockedModeReversalPresentsWaitingBannersOnlyAfterUnlock() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let pins = try fillPinnedBoard(engine, now: h.clock.now())
        let waiting = makeNotif(recId: 1, title: "Waiting", body: "Direct message",
                                deliveredDate: h.clock.now(), channelId: "1")
        engine.setDisplayMode(.banner)
        #expect(presented(engine.show(waiting)) == [waiting.id])
        engine.setDisplayMode(.dedicatedBoard)

        #expect(presented(engine.setScreenLocked(true)).isEmpty)
        #expect(presented(engine.setDisplayMode(.banner)).isEmpty)
        #expect(presented(engine.setScreenLocked(false)) == [waiting.id])
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
    }

    @Test(arguments: ["read", "clear", "clearIncludingPins", "mute"])
    func boardHandoffOverflowHonorsRemoval(operation: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let pins = try fillPinnedBoard(engine, now: h.clock.now())
        let waiting = makeNotif(recId: 1, title: "Waiting", body: "Direct message",
                                deliveredDate: h.clock.now(), channelId: "1")
        let survivor = makeNotif(recId: 2, title: "Survivor", body: "Direct message",
                                 deliveredDate: h.clock.now(), channelId: "2")
        engine.setDisplayMode(.banner)
        #expect(presented(engine.showBatch([waiting, survivor])) == [waiting.id, survivor.id])
        engine.setDisplayMode(.dedicatedBoard)
        switch operation {
        case "read":
            engine.markChannelRead(channelId: "1", knownTitles: [])
        case "clear":
            engine.dismissVisible()
        case "clearIncludingPins":
            engine.clearBoard(includePinned: true)
        default:
            _ = engine.muteRoom(try #require(engine.roomMuteTarget(for: waiting)), duration: 60)
        }
        if operation == "clearIncludingPins" {
            #expect(engine.snapshot.cards.isEmpty)
        } else {
            #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
            engine.dismissCard(cardId: try #require(engine.snapshot.cards.first).id)
        }
        let admitted = engine.snapshot.cards.flatMap(\.messages).map(\.id)
        #expect(!admitted.contains(waiting.id))
        #expect(admitted.contains(survivor.id) == (operation == "read" || operation == "mute"))
        #expect(presented(engine.setDisplayMode(.banner)).isEmpty)
    }

    private func fillPinnedBoard(_ engine: BoardEngine, now: Date, count: Int = 30) throws -> Set<UUID> {
        for index in 101..<(101 + count) {
            let item = makeNotif(recId: Int64(index), title: "Pinned \(index)", body: "Sender: Message \(index)",
                                 deliveredDate: now, channelId: String(index))
            engine.show(item)
            let card = try #require(engine.snapshot.cards.first { $0.messages.contains { $0.id == item.id } })
            engine.togglePin(cardId: card.id)
        }
        let cards = engine.snapshot.cards
        try #require(cards.count == count && cards.allSatisfy(\.isPinned))
        return Set(cards.map(\.id))
    }

    private func makeHarness(
        settings: SettingsSnapshot = SettingsSnapshot(mentionKeywords: ["@김개발"]),
        deepLinkResolver: (any DeepLinkResolverPort)? = StubDeepLinkResolver(),
        workspace: StubWorkspace? = StubWorkspace(),
        readSyncWatcher: StubReadSyncWatcher? = StubReadSyncWatcher()
    ) -> (
        engine: BoardEngine,
        clock: FakeClock,
        calendar: FakeCalendar,
        store: InMemorySettingsStore,
        scheduler: FakeScheduler,
        logger: StubLogger
    ) {
        let clock = FakeClock()
        let cal = FakeCalendar()
        let store = InMemorySettingsStore(initial: settings)
        let scheduler = FakeScheduler(clock: clock)
        let logger = StubLogger()
        let engine = BoardEngine(
            clock: clock,
            calendar: cal,
            settingsStore: store,
            scheduler: scheduler,
            deepLinkResolver: deepLinkResolver,
            workspace: workspace,
            readSyncWatcher: readSyncWatcher,
            logger: logger,
            elapsedTime: clock.elapsedTime
        )
        return (engine, clock, cal, store, scheduler, logger)
    }

    private func makeNotif(
        id: UUID = UUID(),
        recId: Int64,
        title: String,
        body: String,
        deliveredDate: Date,
        isTest: Bool = false,
        channelId: String? = nil,
        attachment: NotificationAttachment? = nil,
        rule: MentionRule = MentionRule(keywords: ["@김개발"])
    ) -> DoorayNotification {
        NotificationClassifier.makeNotification(
            id: id,
            recId: recId,
            title: title,
            subtitle: nil,
            body: body,
            deliveredDate: deliveredDate,
            isTest: isTest,
            channelId: channelId,
            attachment: attachment,
            rule: rule
        )
    }

    private func presented(_ effects: [BoardEffect]) -> [UUID] {
        effects.compactMap { if case let .showBanner(item) = $0 { return item.id }; return nil }
    }

    @Test func coreReviewMentionAtCapacityRestoresSnoozedGroup() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"]))
        let engine = h.engine
        let now = h.clock.now()
        let older = (1...2).map { index in
            makeNotif(recId: Int64(index), title: "Example", body: "Sender: Message \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index)), channelId: "123")
        }
        engine.showBatch(older)
        engine.snoozeCard(cardId: older[1].id, duration: 60)
        try #require(engine.snapshot.snoozedCards.first?.card.messages.map(\.recId) == [2, 1])
        for index in 3...6 {
            let dm = makeNotif(recId: Int64(index), title: "Person \(index)", body: "Direct message \(index)",
                               deliveredDate: now, channelId: String(index))
            try #require(dm.priority == .dm)
            engine.show(dm)
        }
        try #require(engine.visibleCount == 4)

        let mention = makeNotif(recId: 7, title: "Example", body: "Sender: @김개발 check",
                                deliveredDate: now.addingTimeInterval(7), channelId: "123")
        try #require(mention.priority == .mention)
        engine.show(mention)

        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(engine.bannerNotifications.filter { $0.channelId == "123" }.map(\.recId) == [1, 2, 7])
        #expect(engine.visibleCount == 4)
    }

    @Test(arguments: [3, 4])
    func incomingBotPreservesSnoozedGroupAtBannerCapacity(activeDMCount: Int) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let engine = h.engine
        let now = h.clock.now()
        func bot(_ number: Int) -> DoorayNotification {
            makeNotif(recId: Int64(number), title: "Grafana Alerts",
                      body: "Grafana: [FIRING:1] Alert \(number)",
                      deliveredDate: now.addingTimeInterval(Double(number)), channelId: "123")
        }
        let older = [bot(1), bot(2)]
        let incoming = bot(7)
        try #require((older + [incoming]).allSatisfy { $0.priority == .bot })
        engine.showBatch(older)
        engine.snoozeCard(cardId: older[1].id, duration: 60)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        try #require(snooze.card.messages.map(\.recId) == [2, 1])
        let dms = (3..<(3 + activeDMCount)).map { number in
            makeNotif(recId: Int64(number), title: "Person \(number)", body: "Direct message \(number)",
                      deliveredDate: now, channelId: String(number))
        }
        try #require(dms.allSatisfy { $0.priority == .dm })
        engine.showBatch(dms)
        try #require(engine.visibleCount == activeDMCount)

        let effects = engine.show(incoming)
        #expect(engine.bannerNotifications.filter { $0.priority == .dm }.map(\.id) == dms.map(\.id))
        if activeDMCount == 4 {
            #expect(presented(effects).isEmpty)
            #expect(engine.bannerNotifications.map(\.id) == dms.map(\.id))
            let pending = try #require(engine.snapshot.snoozedCards.first)
            #expect(pending.wakeAt == snooze.wakeAt)
            #expect(Set(older.map(\.id)).isSubset(of: Set(pending.card.messages.map(\.id))))
        } else {
            #expect(presented(effects) == (older + [incoming]).map(\.id))
            #expect(engine.snapshot.snoozedCards.isEmpty)
            #expect(engine.visibleCount == 4)
        }
    }

    enum ColdTitleMapping: CaseIterable {
        case conflictingIDs, conflictingIDsWithExactAlias, persistedAliasConflict, persistedTitleOnly
        case qualifiedTitle, matchingIDs
    }

    @Test(arguments: ColdTitleMapping.allCases, [false, true])
    func coldTitleMappingDoesNotGuessRoomOrConsumeItsUnreadDelivery(scenario: ColdTitleMapping, threadRead: Bool) throws {
        let title = scenario == .qualifiedTitle ? "[A] Shared Room" : "Shared Room"
        var cached: [String: String] = [:]
        var ambiguous: Set<String> = []
        switch scenario {
        case .conflictingIDs, .conflictingIDsWithExactAlias, .qualifiedTitle:
            cached = ["[A] Shared Room": "101", "[B] Shared Room": "202"]
            if scenario == .conflictingIDsWithExactAlias { cached[title] = "101" }
        case .persistedAliasConflict:
            cached = ["[A] Shared Room": "101"]
            ambiguous = ["[B] Shared  Room"]
        case .persistedTitleOnly:
            ambiguous = [title]
        case .matchingIDs:
            cached = ["[A] Shared Room": "101", "Shared  Room": "101"]
        }
        let unique = scenario == .qualifiedTitle || scenario == .matchingIDs

        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, cachedTitleToChannelId: cached, cachedAmbiguousTitles: ambiguous,
            doorayMemberId: "300", useDeepLinkOnCardClick: true
        ), readSyncWatcher: StubReadSyncWatcher()) // No mappings have been seeded yet.
        let unresolved = makeNotif(recId: 1, title: title, body: "Alex: Unread delivery", deliveredDate: h.clock.now())
        let explicit = makeNotif(recId: 2, title: title, body: "Blair: Explicit delivery",
                                 deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "101")

        h.engine.show(unresolved)
        let card = try #require(h.engine.snapshot.cards.first)
        let delivery = try #require(card.messages.first)
        #expect(delivery.channelId == (unique ? "101" : nil))
        #expect(delivery.hasAmbiguousConversationTitle == !unique)
        let roomURL = try #require(StubDeepLinkResolver().buildChannelURL(channelId: "101", memberId: "300"))
        #expect(h.engine.activateCard(cardId: card.id)
                == [.executeActivation(unique ? .openDeepLink(roomURL) : .activateMessenger)])

        h.engine.show(explicit)
        let explicitCard = try #require(h.engine.snapshot.cards.first { $0.messages.contains { $0.id == explicit.id } })
        #expect(explicitCard.messages.first(where: { $0.id == explicit.id })?.channelId == "101")
        #expect(h.engine.activateCard(cardId: explicitCard.id) == [.executeActivation(.openDeepLink(roomURL))])

        if threadRead {
            h.engine.markThreadRead(channelId: "101", through: 1, knownTitles: [title],
                                    unsequencedThrough: explicit.deliveredDate)
        } else {
            h.engine.markChannelRead(channelId: "101", knownTitles: [title])
        }
        #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == (unique ? [] : [unresolved.id]))
    }

    @Test(arguments: [true, false])
    func idlessBoardGroupingRespectsKnownTitleAmbiguity(knownAmbiguous: Bool) throws {
        let title = "Weekly Updates"
        let watcher = StubReadSyncWatcher()
        if knownAmbiguous { watcher.ambiguousTitles.insert(title) }
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard), readSyncWatcher: watcher)
        let first = makeNotif(recId: 1, title: title, body: "Alex: Schedule posted", deliveredDate: h.clock.now())
        let second = makeNotif(recId: 2, title: title, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1))
        h.engine.showBatch([first, second])

        let cards = h.engine.snapshot.cards
        try #require(cards.flatMap(\.messages).map(\.recId).sorted() == [1, 2])
        try #require(cards.flatMap(\.messages).allSatisfy { $0.channelId == nil && $0.thread == nil })
        #expect(cards.map { $0.messages.count } == (knownAmbiguous ? [1, 1] : [2]))
    }

    @Test(arguments: [true, false])
    func idlessBannerDismissalRespectsKnownTitleAmbiguity(knownAmbiguous: Bool) {
        let title = "Weekly Updates"
        let watcher = StubReadSyncWatcher()
        if knownAmbiguous { watcher.ambiguousTitles.insert(title) }
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner), readSyncWatcher: watcher)
        let first = makeNotif(recId: 1, title: title, body: "Alex: Schedule posted", deliveredDate: h.clock.now())
        let second = makeNotif(recId: 2, title: title, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1))

        h.engine.showBatch([first, second])
        #expect(h.engine.bannerNotifications.map(\.recId) == [1, 2])
        #expect(h.engine.bannerNotifications.allSatisfy { $0.channelId == nil && $0.thread == nil })
        #expect(h.engine.visibleCount == (knownAmbiguous ? 2 : 1))
        #expect(BoardEngine.groupBanners(h.engine.bannerNotifications).map { $0.map(\.recId) }
                == (knownAmbiguous ? [[1], [2]] : [[1, 2]]))

        h.engine.dismissBanner(notificationId: second.id)
        #expect(h.engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id) == (knownAmbiguous ? [first.id] : []))
        #expect(h.engine.snapshot.dailyHandledCount == (knownAmbiguous ? 1 : 2))
    }

    @Test(arguments: [true, false], [DisplayMode.banner, .dedicatedBoard])
    func importantBannerShortcutsRespectTitleAmbiguity(knownAmbiguous: Bool, mode: DisplayMode) throws {
        let title = "Weekly Updates"
        let watcher = StubReadSyncWatcher()
        if knownAmbiguous { watcher.ambiguousTitles.insert(title) }
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode), readSyncWatcher: watcher)
        if mode == .dedicatedBoard {
            _ = try fillPinnedBoard(h.engine, now: h.clock.now())
            h.engine.setDisplayMode(.banner)
        }
        let first = DoorayNotification(recId: 1, title: title, subtitle: nil, body: "Schedule posted", priority: .dm,
                                       deliveredDate: h.clock.now(), isTest: false)
        let second = DoorayNotification(recId: 2, title: title, subtitle: nil, body: "Notes published", priority: .dm,
                                        deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false)

        h.engine.showBatch([first, second])

        let banners = h.engine.bannerNotifications
        try #require(banners.map(\.id) == [first.id, second.id])
        try #require(banners.allSatisfy { $0.channelId == nil && $0.priority.isHighPriority })
        try #require(h.engine.visibleCount == (knownAmbiguous ? 2 : 1))
        if mode == .dedicatedBoard {
            h.engine.setDisplayMode(.dedicatedBoard)
            try #require(h.engine.bannerNotifications.map(\.id) == [first.id, second.id])
        }
        #expect(h.engine.activeHighPriorityItems.map(\.id) == (knownAmbiguous ? [second.id, first.id] : [second.id]))
        #expect(h.engine.totalHighPriorityRoomCount == (knownAmbiguous ? 2 : 1))
    }

    @Test(arguments: [true, false], [DisplayMode.banner, .dedicatedBoard])
    func bannerAndRetainedCardShortcutsRespectChannelTenant(sameTenant: Bool, mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        if mode == .dedicatedBoard { _ = try fillPinnedBoard(h.engine, now: h.clock.now(), count: 29) }
        let title = "Weekly Updates"
        var earlier = DoorayNotification(recId: 1, title: title, subtitle: nil, body: "Schedule posted", priority: .dm,
                                         deliveredDate: h.clock.now(), isTest: false, channelId: "901")
        earlier.tenantHost = "a.example.com"
        h.engine.show(earlier)
        let card = try #require(h.engine.snapshot.cards.first { $0.channelId == earlier.channelId })
        try #require(card.highestPriority.isHighPriority)
        h.engine.togglePin(cardId: card.id)
        h.engine.setDisplayMode(.banner)
        var later = DoorayNotification(recId: 2, title: title, subtitle: nil, body: "Notes published", priority: .dm,
                                       deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false, channelId: "901")
        later.tenantHost = sameTenant ? earlier.tenantHost : "b.example.com"
        h.engine.show(later)

        try #require(h.engine.snapshot.cards.filter { $0.highestPriority.isHighPriority }.map(\.id) == [card.id])
        try #require(h.engine.bannerNotifications.map(\.id) == [later.id])
        if mode == .dedicatedBoard {
            h.engine.setDisplayMode(.dedicatedBoard)
            try #require(h.engine.bannerNotifications.map(\.id) == (sameTenant ? [] : [later.id]))
        }
        let sameRoomTarget = mode == .dedicatedBoard ? card.id : later.id
        #expect(h.engine.activeHighPriorityItems.map(\.id) == (sameTenant ? [sameRoomTarget] : [later.id, card.id]))
        #expect(h.engine.totalHighPriorityRoomCount == (sameTenant ? 1 : 2))
    }

    @Test(arguments: [false, true])
    func lateTitleAmbiguitySeparatesBanners(conflictingMapping: Bool) throws {
        let title = "Weekly Updates"
        let watcher = StubReadSyncWatcher()
        watcher.titleToChannelId[title] = "101"
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner), readSyncWatcher: watcher)
        let first = makeNotif(recId: 1, title: title, body: "Alex: Schedule posted", deliveredDate: h.clock.now())
        let second = makeNotif(recId: 2, title: title, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1))
        h.engine.showBatch([first, second])
        try #require(h.engine.visibleCount == 1)
        try #require(h.engine.bannerNotifications.map(\.channelId) == ["101", "101"])

        if conflictingMapping {
            watcher.titleToChannelId.removeValue(forKey: title)
            watcher.ambiguousTitles.insert(title)
        }
        h.engine.backfillChannelId(title: title, channelId: conflictingMapping ? "202" : "101")

        #expect(h.engine.bannerNotifications.map(\.channelId) == (conflictingMapping ? [nil, nil] : ["101", "101"]))
        #expect(BoardEngine.groupBanners(h.engine.bannerNotifications).map { $0.map(\.recId) }
                == (conflictingMapping ? [[1], [2]] : [[1, 2]]))
        h.engine.dismissBanner(notificationId: second.id)
        #expect(h.engine.bannerNotifications.map(\.recId) == (conflictingMapping ? [1] : []))
        #expect(h.engine.snapshot.dailyHandledCount == (conflictingMapping ? 1 : 2))
    }

    @Test(arguments: DisplayMode.allCases, [false, true])
    func pausedReplayLeavesOnlyUnselectedCatchUp(mode: DisplayMode, hidden: Bool) throws {
        for action in ["all", "individual", "latest"] {
            let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
            let seed = makeNotif(recId: 1, title: "Seed room", body: "Alex: Earlier notice",
                                 deliveredDate: h.clock.now(), channelId: "101")
            h.engine.show(seed)
            if hidden {
                if mode == .banner {
                    h.engine.setBannerStackHidden(true)
                    try #require(h.engine.snapshot.isBannerStackHidden)
                } else {
                    h.engine.setBoardHidden(true)
                    try #require(h.engine.snapshot.isBoardHidden)
                }
            }

            h.store.update { $0.isPaused = true }
            let older = makeNotif(recId: 2, title: "Older room", body: "Blair: First paused notice",
                                  deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "202")
            let newer = makeNotif(recId: 3, title: "Newer room", body: "Dana: Second paused notice",
                                  deliveredDate: h.clock.now().addingTimeInterval(2), channelId: "303")
            h.engine.showBatch([older, newer])
            try #require(h.engine.snapshot.pausedArrivalCount == 2)
            h.store.update { $0.isPaused = false }

            let replay: [BoardEffect]
            if action == "all" {
                replay = h.engine.replayAllDisappeared(maxCount: 1)
            } else if action == "individual" {
                replay = h.engine.replayNotification(id: newer.id)
            } else {
                replay = h.engine.replayLatest()
            }
            if mode == .banner {
                #expect(presented(replay) == (hidden ? [seed.id, newer.id] : [newer.id]), "replay: \(action)")
                #expect(!h.engine.snapshot.isBannerStackHidden, "replay: \(action)")
            } else {
                #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.recId).sorted() == [1, 3], "replay: \(action)")
                #expect(!h.engine.snapshot.isBoardHidden, "replay: \(action)")
                #expect(replay.compactMap {
                    if case let .renderBoard(snapshot) = $0 { return snapshot.pausedArrivalCount }
                    return nil
                }.last == 1, "replay: \(action)")
            }
            #expect(h.engine.snapshot.pausedArrivalCount == 1, "replay: \(action)")
            let catchUp = h.engine.openPausedArrivals()
            if mode == .banner {
                #expect(presented(catchUp) == [older.id], "replay: \(action)")
            } else {
                #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.recId).sorted() == [1, 2, 3], "replay: \(action)")
            }
            #expect(h.engine.snapshot.pausedArrivalCount == 0, "replay: \(action)")
        }
    }

    @Test(arguments: [1, 2, 3, 10], [false, true])
    func pausedBoardReplayReservesRowsPerEligibleRoom(pausedCount: Int, separateRoom: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, isPaused: true))
        func note(_ index: Int, room: String = "101") -> DoorayNotification {
            makeNotif(recId: Int64(index), title: "Room \(room)", body: "Alex: Message \(index)",
                      deliveredDate: h.clock.now().addingTimeInterval(Double(index)), channelId: room)
        }

        let paused = (1...pausedCount).map { note($0) }
        let other = separateRoom ? [note(21, room: "202"), note(22, room: "202")] : []
        let muted = note(23, room: "303")
        h.engine.showBatch(paused + other + [muted])
        try #require(h.engine.snapshot.pausedArrivalCount == pausedCount + other.count + 1)
        h.store.update {
            $0.isPaused = false
            $0.hiddenChannelIds = ["303"]
        }
        let newer = (31...38).map { note($0) }
        let otherNewer = separateRoom ? (41...48).map { note($0, room: "202") } : []
        h.engine.showBatch(newer + otherNewer)
        let beforeReplay = try #require(h.engine.snapshot.cards.first { $0.channelId == "101" })

        let effects = h.engine.openPausedArrivals()
        let card = try #require(h.engine.snapshot.cards.first { $0.channelId == "101" })
        #expect(CardSummaryPolicy.promptMessages(for: card).map(\.recId) == [38, 37, 36, 35, 34, 33])
        #expect(CardSummaryPolicy.fingerprint(for: card) == CardSummaryPolicy.fingerprint(for: beforeReplay))
        let selected = paused.suffix(8)
        let survivingNewerIDs = newer.suffix(8 - selected.count).reversed().map(\.id)
        let selectedIDs = selected.reversed().map(\.id)
        #expect(card.messages.map(\.id) == survivingNewerIDs + selectedIDs)
        #expect(card.messages.count == 8)
        #expect(card.overflowMessageCount == pausedCount)
        #expect(card.messages.last?.deliveredDate == selected.first?.deliveredDate)
        #expect(!h.engine.snapshot.isNotificationVisible(muted))
        if separateRoom {
            let otherCard = try #require(h.engine.snapshot.cards.first { $0.channelId == "202" })
            let survivingOtherIDs = otherNewer.suffix(6).reversed().map(\.id)
            let selectedOtherIDs = other.reversed().map(\.id)
            #expect(otherCard.messages.map(\.id) == survivingOtherIDs + selectedOtherIDs)
            #expect(otherCard.overflowMessageCount == 2)
        }
        let remaining = max(0, pausedCount - 8)
        #expect(h.engine.snapshot.pausedArrivalCount == remaining)
        #expect(effects.compactMap {
            if case let .renderBoard(snapshot) = $0 { return snapshot.pausedArrivalCount }
            return nil
        }.last == remaining)

        if remaining > 0 {
            h.engine.openPausedArrivals()
            let next = try #require(h.engine.snapshot.cards.first { $0.channelId == "101" })
            #expect(next.messages.count == 8)
            let remainingIDs = paused.prefix(remaining).reversed().map(\.id)
            #expect(next.messages.suffix(remaining).map(\.id) == remainingIDs)
            #expect(h.engine.snapshot.pausedArrivalCount == 0)
        }
    }

    @Test func replayAllUsesRecentWindowWithoutConsumingOlderPausedArrivals() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, isPaused: true))
        let now = h.clock.now()
        let notes = (1...51).map { i in
            makeNotif(recId: Int64(i), title: "Room", body: "Alex: Message \(i)",
                      deliveredDate: now.addingTimeInterval(Double(i)), channelId: "101")
        }
        h.engine.showBatch(notes)
        #expect(h.engine.snapshot.pausedArrivalCount == 50)
        let expectedRecentIDs = Array((Int64(32)...51).reversed())
        #expect(h.engine.snapshot.recentNotifications.map(\.recId) == expectedRecentIDs)
        h.store.update { $0.isPaused = false }

        let limited = h.engine.replayAllDisappeared(maxCount: 1)
        #expect(presented(limited) == [notes[50].id])
        #expect(h.engine.snapshot.pausedArrivalCount == 49)

        let remainingRecent = h.engine.replayAllDisappeared()
        #expect(presented(remainingRecent) == notes[31..<50].map(\.id))
        #expect(h.engine.snapshot.pausedArrivalCount == 30)
        #expect(h.engine.visibleCount == 1)

        let catchUp = h.engine.openPausedArrivals()
        #expect(presented(catchUp) == notes[1..<31].map(\.id))
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(h.engine.visibleCount == 1)
    }

    @Test func hiddenStackOnlyRevealsSurvivingDeliveries() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let e = h.engine
        func note(_ id: Int64, room: String? = nil, test: Bool = false) -> DoorayNotification {
            makeNotif(recId: id, title: room ?? "Room \(id)", body: "예시: 알림 \(id)", deliveredDate: h.clock.now(),
                      isTest: test, channelId: room ?? String(id))
        }
        #expect(e.setBannerStackHidden(true).isEmpty)
        let a = note(1), b = note(2)
        e.showBatch([a, b])
        let before = e.snapshot
        #expect(e.setBannerStackHidden(true) == [.dismissAllBanners])
        #expect(e.setBannerStackHidden(true).isEmpty)
        #expect(e.visibleCount == 2)
        #expect(e.snapshot.dailyHandledCount == before.dailyHandledCount)
        #expect(e.snapshot.recentNotifications == before.recentNotifications)
        e.markChannelRead(channelId: "1", knownTitles: [])
        #expect(presented(e.show(a)).isEmpty)
        #expect(presented(e.show(b)).isEmpty)
        let attachment = NotificationAttachment(title: "문서", text: nil, titleLink: nil, colorHex: nil)
        #expect(presented(e.applyAttachment(notificationId: b.id, channelId: b.channelId, attachment: attachment).effects).isEmpty)
        #expect(e.snapshot.isBannerStackHidden)
        let same = note(3, room: "2")
        #expect(presented(e.show(same)) == [b.id, same.id])
        #expect(!e.snapshot.isBannerStackHidden)
        #expect(e.setBannerStackHidden(false).isEmpty)
        e.setBannerStackHidden(true)
        let batch = (4...9).map { note(Int64($0)) }
        #expect(presented(e.showBatch(batch)) == batch.suffix(4).map(\.id))
        e.setBannerStackHidden(true)
        #expect(presented(e.show(note(10, test: true), bypassFilter: true)).isEmpty)
        #expect(e.snapshot.isBannerStackHidden)
        e.dismissVisible()
        #expect(!e.snapshot.isBannerStackHidden)
    }

    @Test(arguments: ["manual", "read", "lock", "mode", "clear", "replay", "wake"])
    func hiddenStackTransitions(action: String) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let e = h.engine
        let a = makeNotif(recId: 1, title: "A", body: "확인", deliveredDate: h.clock.now(), channelId: "1")
        let b = makeNotif(recId: 2, title: "B", body: "안내", deliveredDate: h.clock.now(), channelId: "2")
        e.showBatch([a, b])
        if action == "wake" { e.snoozeCard(cardId: a.id, duration: 60) }
        e.setBannerStackHidden(true)
        switch action {
        case "lock": e.setScreenLocked(true)
        case "mode":
            e.setDisplayMode(.dedicatedBoard)
            #expect(e.snapshot.cards.count == 2)
            #expect(e.setBannerStackHidden(true).isEmpty)
        case "clear": e.dismissAll()
        case "read":
            e.markAllRead()
            #expect(e.setBannerStackHidden(false).isEmpty)
        case "replay":
            e.markChannelRead(channelId: "1", knownTitles: [])
            #expect(presented(e.replayNotification(id: a.id)).count == 2)
        case "wake":
            let snoozedID = e.snapshot.snoozedCards[0].card.id
            #expect(presented(e.wakeSnoozedCard(cardId: snoozedID)).isEmpty)
            #expect(presented(e.setBannerStackHidden(false)) == [b.id, a.id])
        default: #expect(presented(e.setBannerStackHidden(false)) == [a.id, b.id])
        }
        #expect(!e.snapshot.isBannerStackHidden)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [true, false])
    func ambiguousTitleMappingRevokesOnlyInferredThread(mode: DisplayMode, explicitID: Bool) throws {
        let watcher = StubReadSyncWatcher()
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode), readSyncWatcher: watcher)
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let title = "Example | Topic"
        let raw = "Sender: Example reply"
        let item = makeNotif(recId: 1, title: title, body: raw, deliveredDate: h.clock.now(),
                             channelId: explicitID ? thread.channelId : nil)
        func visible(_ id: UUID) -> DoorayNotification? {
            let messages = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
            return messages.first { $0.id == id }
        }

        h.engine.show(item)
        try #require(visible(item.id)?.thread == nil)
        watcher.titleToChannelId[title] = thread.channelId
        h.engine.backfillChannelId(title: title, channelId: thread.channelId)
        h.engine.confirmThreads([thread])
        try #require(visible(item.id)?.thread == thread)

        watcher.titleToChannelId.removeValue(forKey: title)
        watcher.ambiguousTitles.insert(title)
        h.engine.backfillChannelId(title: title, channelId: "456")

        let display = try #require(visible(item.id))
        let recent = try #require(h.engine.snapshot.recentNotifications.first { $0.id == item.id })
        for copy in [display, recent] {
            #expect(copy.channelId == (explicitID ? thread.channelId : nil))
            #expect(copy.thread == (explicitID ? thread : nil))
            #expect(copy.body == raw && copy.cleanBody == "Example reply")
            #expect(copy.sender == "Sender")
        }

        let ambiguous = makeNotif(recId: 2, title: title, body: raw,
                                  deliveredDate: h.clock.now().addingTimeInterval(10))
        h.engine.show(ambiguous)
        let neverConfirmed = try #require(visible(ambiguous.id))
        #expect(neverConfirmed.thread == nil && neverConfirmed.cleanBody == "Example reply")
    }

    @Test func losingAnInferredRoomCancelsOnlyTheChangedSummary() throws {
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.enableOnDeviceSummary = true
        let watcher = StubReadSyncWatcher()
        let h = makeHarness(settings: settings, readSyncWatcher: watcher)
        let title = "Example room"
        watcher.titleToChannelId[title] = "123"
        let body = String(repeating: "Confirm the release checklist before deployment. ", count: 3)
        let item = makeNotif(recId: 1, title: title, body: "Sender: " + body, deliveredDate: h.clock.now())
        h.engine.show(item)
        func requests(_ effects: [BoardEffect]) -> [String] {
            effects.compactMap { if case .requestCardSummary(_, let fingerprint) = $0 { fingerprint } else { nil } }
        }
        let attached = h.engine.applyAttachment(
            notificationId: item.id, channelId: "123",
            attachment: NotificationAttachment(title: "Report", text: "Release details", titleLink: nil, colorHex: nil)
        )
        try #require(attached.applied)
        let card = try #require(h.engine.snapshot.cards.first)
        let original = CardSummaryPolicy.fingerprint(for: card)

        watcher.titleToChannelId.removeValue(forKey: title)
        watcher.ambiguousTitles.insert(title)
        let effects = h.engine.backfillChannelId(title: title, channelId: "456").effects
        #expect(h.engine.snapshot.cards.first?.messages.first?.attachment == nil)
        #expect(effects.filter { $0 == .cancelCardSummary(cardId: card.id) }.count == 1)
        let replacement = try #require(requests(effects).first)
        #expect(replacement != original)
        h.engine.applyCardSummary(cardId: card.id, fingerprint: original, summary: "Expired response",
                                  actionTag: nil, isTransientFailure: false)
        #expect(h.engine.snapshot.cards.first?.summaryText == nil)
    }

    @Test(arguments: [true, false])
    func plainOSAndWrappedServerKeepBodyAfterReclassification(osFirst: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let raw = "Sender: 확인했습니다."
        let os = makeNotif(recId: 47, title: "Example | Topic", body: raw,
                           deliveredDate: h.clock.now(), channelId: "123")
        let server = NotificationClassifier.makeNotification(
            recId: 0, title: os.title, subtitle: nil, body: raw, deliveredDate: os.deliveredDate,
            isTest: false, channelId: "123", rule: MentionRule(),
            thread: ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic"),
            channelSeq: 3, originalBody: #"{"type":0,"text":"Sender: 확인했습니다."}"#
        )
        h.engine.show(osFirst ? os : server)
        h.engine.show(osFirst ? server : os)
        #expect(h.engine.snapshot.recentNotifications.map(\.cleanBody) == ["확인했습니다."])
        h.engine.reclassifyAll()
        let merged = try #require(h.engine.snapshot.recentNotifications.first)
        #expect(merged.recId == os.recId && merged.channelSeq == 3)
        #expect(merged.body == raw)
        #expect(merged.sender == "Sender")
        #expect(merged.cleanBody == "확인했습니다.")
    }

    @Test("A macOS notification shows JSON that a person typed even without a server row", arguments: [true, false])
    func typedJSONStaysLiteralWithoutServerRow(late: Bool) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let typed = #"{"type":0,"text":"예시 요청"}"#
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        if !late { h.engine.confirmThreads([thread]) }
        h.engine.show(makeNotif(recId: 47, title: "Example | Topic", body: "Sender: " + typed,
                                deliveredDate: h.clock.now(), channelId: "123"))
        if late { h.engine.confirmThreads([thread]) }
        #expect(h.engine.snapshot.recentNotifications.map(\.thread) == [thread])
        #expect(h.engine.snapshot.recentNotifications.map(\.cleanBody) == [typed])
        #expect(!h.logger.messages.contains { $0.contains("event=messageAnomaly") })
    }

    @Test("JSON that a person typed stays literal and merges in either order", arguments: [true, false], [true, false])
    func typedJSONMergesWithServerRow(osFirst: Bool, late: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let typed = #"{"type":0,"text":"예시 요청"}"#
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: " + typed,
                           deliveredDate: h.clock.now(), channelId: "123")
        let server = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: typed, sender: "Sender", deliveredDate: os.deliveredDate,
            isTest: false, channelId: "123", thread: thread, channelLogId: "900", channelSeq: 3
        )
        if !late { h.engine.confirmThreads([thread]) }
        h.engine.show(osFirst ? os : server)
        h.engine.show(osFirst ? server : os)
        if late { h.engine.confirmThreads([thread]) }
        h.engine.reclassifyAll()
        let recent = h.engine.snapshot.recentNotifications
        #expect(recent.map(\.cleanBody) == [typed])
        let merged = try #require(recent.first)
        #expect(merged.id == (osFirst ? os.id : server.id))
        #expect(merged.body == os.body)
        #expect(merged.recId == os.recId && merged.channelSeq == 3 && merged.channelLogId == "900")
    }

    // MARK: Server messages from ordinary rooms

    private func serverRoomMessage(
        _ body: String, seq: Int64 = 12, title: String = "배포 알림", sender: String = "홍길동", at date: Date,
        isDirect: Bool = false, mentionsMember: Bool = false, attachment: NotificationAttachment? = nil
    ) -> DoorayNotification {
        var item = NotificationClassifier.makeNotification(
            recId: 0, title: title, subtitle: nil, body: body, deliveredDate: date, isTest: false, channelId: "101",
            attachment: attachment, rule: MentionRule(), explicitSender: sender, inferSenderFromBody: false,
            channelLogId: "9012", channelSeq: seq
        )
        item.hasVerifiedDirectOpponent = isDirect
        item.hasDirectMemberMention = mentionsMember
        item.queuedMentionClassification = .init(rule: MentionRule())
        item.roomReadAccountGeneration = 0
        return item
    }

    private func osCopy(_ server: DoorayNotification, recId: Int64 = 47, identified: Bool) -> DoorayNotification {
        var item = makeNotif(
            recId: recId, title: server.title, body: server.hasVerifiedDirectOpponent ? server.cleanBody : "\(server.sender ?? ""): \(server.cleanBody)",
            deliveredDate: server.deliveredDate.addingTimeInterval(0.4)
        )
        item.tenantHost = server.tenantHost
        item.roomReadAccountGeneration = 0
        if identified {
            item.channelId = server.channelId
            item.channelSeq = server.channelSeq
            item.channelLogId = server.channelLogId
        }
        return item
    }

    private func visibleRows(_ engine: BoardEngine, _ mode: DisplayMode) -> [DoorayNotification] {
        mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
    }

    @Test("A room message from the server is shown once, whichever way its macOS notification is recognized",
          arguments: DisplayMode.allCases, [true, false])
    func serverRoomMessageAbsorbsItsOSDelivery(mode: DisplayMode, identified: Bool) throws {
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.accountGeneration = 0
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: mode, mentionKeywords: ["@김개발"], doorayMemberId: "300", playSoundOnHighPriority: true,
            useDeepLinkOnCardClick: true
        ), readSyncWatcher: watcher)
        var server = serverRoomMessage("@김개발 확인 부탁드립니다", at: h.clock.now())
        server.tenantHost = "example.dooray.com"
        let shown = h.engine.showBatch([server])
        #expect(shown.contains(.playHighPrioritySound))
        #expect(visibleRows(h.engine, mode).map(\.id) == [server.id])
        #expect(String(describing: h.engine.activateNotification(notificationId: server.id)).contains("/channel/101"))

        h.clock.advance(by: 5)
        let effects = h.engine.showBatch([osCopy(server, identified: identified)])
        let rows = visibleRows(h.engine, mode)
        #expect(rows.map(\.id) == [server.id] && rows.first?.recId == 47)
        #expect(rows.first?.channelId == "101" && rows.first?.channelSeq == 12)
        #expect(h.engine.snapshot.recentNotifications.map(\.id) == [server.id])
        #expect(presented(effects).isEmpty && !effects.contains(.playHighPrioritySound))
    }

    @Test("A repeated bot message keeps one receipt per server message when its notifications arrive", arguments: DisplayMode.allCases)
    func foldedServerRoomMessagesAbsorbIdentifiedDeliveries(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let first = serverRoomMessage("서버 점검 중", seq: 12, title: "Deploy Alerts", sender: "Deploy Bot", at: h.clock.now())
        let second = serverRoomMessage("서버 점검 중", seq: 13, title: "Deploy Alerts", sender: "Deploy Bot",
                                       at: h.clock.now().addingTimeInterval(20))
        h.engine.showBatch([first])
        h.clock.advance(by: 20)
        h.engine.showBatch([second])
        let count = visibleRows(h.engine, mode).reduce(0) { $0 + $1.repeatCount }
        h.clock.advance(by: 5)
        let effects = h.engine.showBatch([osCopy(first, recId: 47, identified: true), osCopy(second, recId: 48, identified: true)])
        #expect(visibleRows(h.engine, mode).reduce(0) { $0 + $1.repeatCount } == count)
        #expect(presented(effects).isEmpty)
    }

    @Test("A room read retires a server message only once it reaches its sequence", arguments: DisplayMode.allCases)
    func roomReadRetiresServerMessageBySequence(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let server = serverRoomMessage("확인했습니다", at: h.clock.now())
        h.engine.showBatch([server])
        func read(_ seq: Int64) {
            h.engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: seq, unsequencedThrough: nil)],
                                   tenantHost: nil, accountGeneration: 0)
        }
        read(11)
        #expect(visibleRows(h.engine, mode).map(\.id) == [server.id])
        read(12)
        #expect(visibleRows(h.engine, mode).isEmpty)
        // The notification that macOS stored for it does not bring it back.
        h.engine.showBatch([osCopy(server, identified: true)])
        #expect(visibleRows(h.engine, mode).isEmpty)
    }

    @Test("Server messages are classified by the user's rule, not by the feed's")
    func serverRoomMessagePriority() {
        func priority(_ item: (Date) -> DoorayNotification) -> PriorityTier? {
            let h = makeHarness()
            h.engine.showBatch([item(h.clock.now())])
            return h.engine.snapshot.recentNotifications.first?.priority
        }
        #expect(priority { serverRoomMessage("확인했습니다", at: $0) } == .group)
        #expect(priority { serverRoomMessage("확인했습니다", title: "홍길동", at: $0, isDirect: true) } == .dm)
        #expect(priority { serverRoomMessage("@동명이인 확인", at: $0, mentionsMember: true) } == .mention)
        #expect(priority { serverRoomMessage("@김개발 확인", at: $0) } == .mention)
        let attachment = NotificationAttachment(title: nil, text: "@김개발 확인", titleLink: nil, colorHex: nil)
        #expect(priority { serverRoomMessage("알림", at: $0, attachment: attachment) } == .mention)
    }

    @Test("A server message asks for a preview image but not for attachments it already carries",
          arguments: DisplayMode.allCases, [false, true])
    func serverRoomMessageEnrichment(mode: DisplayMode, isPaused: Bool) {
        func requests(_ body: String, sender: String) -> Int {
            let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, isPaused: isPaused))
            let item = serverRoomMessage(body, title: "Deploy Alerts", sender: sender, at: h.clock.now())
            return h.engine.showBatch([item]).filter { if case .requestAttachmentEnrichment = $0 { return true }; return false }.count
        }
        #expect(requests("배포 완료", sender: "Deploy Bot") == 0)
        #expect(requests("[사진] example.png", sender: "홍길동") == 1 || isPaused)
    }

    @Test("While paused, a server message and its notification wait as one arrival", arguments: DisplayMode.allCases)
    func pausedServerRoomMessageCountsOnce(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, isPaused: true))
        let server = serverRoomMessage("확인했습니다", at: h.clock.now())
        h.engine.showBatch([server])
        h.engine.showBatch([osCopy(server, identified: true)])
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        h.store.update { $0.isPaused = false }
        h.engine.openPausedArrivals()
        #expect(visibleRows(h.engine, mode).map(\.id) == [server.id])
    }

    @Test func dismissedServerReplyDoesNotReappearOnOSDelivery() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let e = h.engine
        let title = "Example | Topic"
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let server = DoorayNotification(
            recId: 0, title: title, subtitle: nil, body: "[파일] example.csv", sender: "Example Sender",
            priority: .mention, deliveredDate: h.clock.now(), isTest: false,
            channelId: "123", thread: thread, channelLogId: "900", channelSeq: 3
        )
        e.confirmThreads([thread])
        try #require(presented(e.show(server)) == [server.id])
        e.dismissBanner(notificationId: server.id)
        try #require(e.bannerNotifications.isEmpty)

        h.clock.advance(by: 1)
        let os = makeNotif(recId: 47, title: title, body: "Example  Sender: 파일을 보냈습니다.",
                           deliveredDate: h.clock.now(), channelId: "123")
        e.show(os)

        #expect(e.snapshot.recentNotifications.map(\.id) == [server.id])
        #expect(e.snapshot.recentNotifications.first?.recId == 47)
        #expect(e.snapshot.recentNotifications.first?.cleanBody == "[파일] example.csv")
        #expect(e.snapshot.recentNotifications.first?.channelSeq == 3)
        #expect(e.bannerNotifications.isEmpty)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], ["plain", "literal JSON", "photo", "file", "sticker"])
    func deliveryTransitions(mode: DisplayMode, kind: String) throws {
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let osText: String
        let expected: String
        switch kind {
        case "plain": osText = "검토: 완료"; expected = osText
        case "literal JSON": osText = #"{"type":0,"text":"검토: 완료"}"#; expected = osText
        case "photo": osText = "사진을 보냈습니다."; expected = "[사진] example.png"
        case "file": osText = "파일을 보냈습니다."; expected = "[파일] example.csv"
        default: osText = "스티커를 보냈습니다."; expected = "[스티커]"
        }
        for osFirst in [true, false] {
            for late in [true, false] {
                for action in ["reclassify", "snooze", "switch", "read"] {
                    let context = "\(kind), \(mode), osFirst=\(osFirst), late=\(late), \(action)"
                    let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, playSoundOnHighPriority: true))
                    let engine = h.engine
                    let os = makeNotif(recId: 47, title: "Example | Topic", body: "Example  Sender: \(osText)",
                                       deliveredDate: h.clock.now(), channelId: "123")
                    let server = DoorayNotification(
                        recId: 0, title: os.title, subtitle: nil, body: expected, sender: "Example Sender",
                        priority: .mention, deliveredDate: os.deliveredDate.addingTimeInterval(-0.2),
                        isTest: false, channelId: "123", thread: thread, channelLogId: "900", channelSeq: 3
                    )
                    if !late { engine.confirmThreads([thread]) }
                    let first = osFirst ? os : server
                    engine.show(first)
                    h.clock.advance(by: 4)
                    var effects = engine.show(osFirst ? server : os)
                    if late { effects += engine.confirmThreads([thread]) }
                    let once = engine.snapshot.recentNotifications
                    effects += engine.show(server)
                    effects += engine.show(os)
                    #expect(engine.snapshot.recentNotifications == once, "\(context)")
                    #expect(!effects.contains(.playHighPrioritySound), "\(context)")
                    #expect(presented(effects).isEmpty, "\(context)")
                    let merged = try #require(engine.snapshot.recentNotifications.first)
                    #expect(engine.snapshot.recentNotifications.count == 1, "\(context)")
                    #expect(merged.id == first.id && merged.deliveredDate == first.deliveredDate, "\(context)")
                    #expect(merged.body == os.body && merged.cleanBody == expected, "\(context)")
                    #expect(merged.sender == server.sender, "\(context)")
                    #expect(merged.thread == thread && merged.channelSeq == 3 && merged.channelLogId == "900", "\(context)")
                    let cardID = try #require(mode == .banner ? first.id : engine.snapshot.cards.first?.id)
                    switch action {
                    case "reclassify":
                        h.store.update { $0.mentionKeywords = [expected] }
                        #expect(!engine.reclassifyAll().contains(.playHighPrioritySound), "\(context)")
                    case "snooze", "read":
                        engine.snoozeCard(cardId: cardID, duration: 60)
                        let pending = try #require(engine.snapshot.snoozedCards.first)
                        #expect(pending.card.messages.map(\.cleanBody) == [expected], "\(context)")
                        engine.reclassifyAll()
                        if action == "read" { engine.markThreadRead(channelId: "123", through: 3) }
                        let wake = engine.wakeSnoozedCard(cardId: pending.id)
                        #expect(engine.snapshot.snoozedCards.isEmpty, "\(context)")
                        if action == "read" {
                            #expect(presented(wake).isEmpty && engine.bannerNotifications.isEmpty && engine.snapshot.cards.isEmpty, "\(context)")
                            let duplicate = engine.show(server) + engine.show(os)
                            #expect(presented(duplicate).isEmpty && !duplicate.contains(.playHighPrioritySound), "\(context)")
                            #expect(engine.bannerNotifications.isEmpty && engine.snapshot.cards.isEmpty, "\(context)")
                            engine.replayNotification(id: first.id)
                            let replay = mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
                            #expect(replay.map(\.cleanBody) == [expected], "\(context)")
                            continue
                        }
                    default:
                        // Switching to banners retains board history without replaying notifications.
                        if mode == .dedicatedBoard {
                            #expect(presented(engine.setDisplayMode(.banner)).isEmpty, "\(context)")
                        }
                        engine.setDisplayMode(.dedicatedBoard)
                        #expect(engine.bannerNotifications.isEmpty, "\(context)")
                    }
                    let visible = engine.snapshot.displayMode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
                    #expect(visible.map(\.cleanBody) == [expected], "\(context)")
                    #expect(visible.first?.id == first.id && visible.first?.channelSeq == 3, "\(context)")
                    #expect(engine.snapshot.recentNotifications.map(\.cleanBody) == [expected], "\(context)")
                }
            }
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [true, false])
    func readBetweenSourcesKeepsOlderPhotoRetiredAndNewerReplySnoozed(mode: DisplayMode, explicitCorrelation: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, playSoundOnHighPriority: true))
        let engine = h.engine
        let now = h.clock.now()
        let thread = ThreadIdentity(channelId: "123", parentChannelId: "456", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: now, channelId: thread.channelId)
        let photo = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] example.png", sender: "Sender",
            deliveredDate: now.addingTimeInterval(-0.2), isTest: false, channelId: thread.channelId,
            attachment: NotificationAttachment(title: "Report", text: nil, titleLink: "https://example.com/report", colorHex: nil),
            thread: thread, channelLogId: "900", channelSeq: 3
        )
        let newer = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "확인", sender: "Sender",
            deliveredDate: now.addingTimeInterval(0.5), isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 4
        )
        engine.showBatch([os, newer])
        let cardID = try #require(mode == .banner ? os.id : engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: cardID, duration: 120)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        let preview = Data([1, 2, 3])
        #expect(engine.applyAttachment(
            notificationId: os.id,
            channelId: os.channelId,
            attachment: NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: preview)
        ).applied)
        engine.markThreadRead(channelId: thread.channelId, through: 3)
        engine.markThreadRead(channelId: thread.channelId, through: 2)
        #expect(engine.snapshot.snoozedCards.first?.card.messages.contains { $0.id == os.id } == true)
        #expect(engine.snapshot.dailyHandledCount == 0)

        let mergedEffects = explicitCorrelation ? engine.correlateReply(photo, with: os.id) : engine.show(photo)
        engine.confirmThreads([thread])
        engine.reclassifyAll()
        #expect(presented(mergedEffects).isEmpty && !mergedEffects.contains(.playHighPrioritySound))
        #expect(engine.snapshot.snoozedCards.first?.wakeAt == snooze.wakeAt)
        #expect(engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == [newer.id])
        #expect(engine.snapshot.dailyHandledCount == 1)
        let history = try #require(engine.snapshot.recentNotifications.first { $0.id == os.id })
        #expect(history.deliveredDate == os.deliveredDate && history.body == os.body)
        #expect(history.cleanBody == photo.cleanBody && history.channelSeq == 3 && history.channelLogId == "900")
        #expect(history.attachment?.previewData == preview && history.attachment?.titleLink == photo.attachment?.titleLink)
        engine.show(photo)
        engine.show(os)
        #expect(engine.snapshot.dailyHandledCount == 1)
        #expect(engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == [newer.id])
        #expect(engine.snapshot.cards.isEmpty && engine.bannerNotifications.isEmpty)

        engine.wakeSnoozedCard(cardId: snooze.id)
        engine.replayNotification(id: os.id)
        engine.show(photo)
        let replay = mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        #expect(Set(replay.map(\.id)) == [os.id, newer.id])
        #expect(replay.first { $0.id == os.id }?.attachment == history.attachment)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func overlappingMentionPassesPriorityFilter(mode: DisplayMode) {
        let settings = SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                        includeChannelMention: true, mentionKeywords: ["OPS OPS", "@dev"])
        let h = makeHarness(settings: settings)
        let examples: [(body: String, priority: PriorityTier)] = [
            ("OPS OPS", .mention),
            ("🧪 xOPS OPS OPS", .mention),
            ("xOPS OPS", .group),
            ("dev@all.com", .group),
            ("@developer", .group),
        ]
        var expectedIDs: [UUID] = []
        for (index, example) in examples.enumerated() {
            let note = makeNotif(recId: Int64(index + 1), title: "Team room \(index)", body: "Sender: \(example.body)",
                                 deliveredDate: h.clock.now(), channelId: "\(index + 100)", rule: settings.mentionRule)
            #expect(note.priority == example.priority)
            let effects = h.engine.show(note)
            if mode == .banner {
                #expect(presented(effects) == (example.priority == .mention ? [note.id] : []))
            }
            if example.priority == .mention { expectedIDs.append(note.id) }
        }
        let deliveries = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(Set(deliveries.map(\.id)) == Set(expectedIDs))
    }

    @Test(arguments: [true, false])
    func readBetweenSourcesPreventsLateAttachmentFromRevivingFilteredReply(explicitCorrelation: Bool) {
        let h = makeHarness(settings: SettingsSnapshot(filterMode: .dmAndMentionOnly, mentionKeywords: ["@담당"]))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: h.clock.now(), channelId: thread.channelId)
        let photo = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] example.png", sender: "Sender",
            deliveredDate: os.deliveredDate, isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 3
        )
        #expect(engine.show(os).contains(.requestAttachmentEnrichment(notification: os, channelId: thread.channelId)))
        engine.markThreadRead(channelId: thread.channelId, through: 3)
        _ = explicitCorrelation ? engine.correlateReply(photo, with: os.id) : engine.show(photo)
        let lateMention = NotificationAttachment(title: "@담당 확인", text: nil, titleLink: nil, colorHex: nil)
        #expect(!engine.applyAttachment(notificationId: os.id, channelId: os.channelId, attachment: lateMention).applied)
        #expect(!engine.applyAttachment(notificationId: photo.id, channelId: photo.channelId, attachment: lateMention).applied)
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func ambiguousPhotosAndRepeatedTextStaySeparateAcrossSnoozeAndRead(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let now = h.clock.now()
        let os = makeNotif(recId: 47, title: "Example | Topic", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: now, channelId: thread.channelId)
        func reply(_ seq: Int64, _ text: String) -> DoorayNotification {
            DoorayNotification(recId: 0, title: os.title, subtitle: nil, body: text, sender: "Sender",
                               deliveredDate: now, isTest: false, channelId: thread.channelId,
                               thread: thread, channelLogId: String(seq), channelSeq: seq)
        }
        let replies = [reply(1, "[사진] first.png"), reply(2, "[사진] second.png"), reply(3, "확인"), reply(4, "확인")]
        engine.show(os)
        let cardID = try #require(mode == .banner ? os.id : engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: cardID, duration: 60)
        engine.showBatch(replies)
        engine.confirmThreads([thread])
        engine.show(reply(4, "확인"))
        engine.markThreadRead(channelId: thread.channelId, through: 3)
        let visible = mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        #expect(Set(visible.map(\.id)) == [os.id, replies[3].id])
        #expect(engine.snapshot.recentNotifications.count == 5)
        #expect(engine.snapshot.dailyHandledCount == 3)
        for reply in replies.prefix(2) {
            let cases = [true, false].map {
                reply.deliverySelection(in: [os], batch: replies, within: 5, diagnose: $0)
            }
            #expect(cases.map(\.index) == [nil, nil])
            #expect(cases.map(\.reason) == [.ambiguous, .ambiguous])
        }
    }

    @Test(arguments: [true, false])
    func mergedDeliveryRetainsPreviewAndServerMetadata(osFirst: Bool) throws {
        let h = makeHarness()
        let preview = Data([1, 2, 3])
        let os = makeNotif(recId: 71, title: "Example", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: h.clock.now(), channelId: "123",
                           attachment: NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: preview))
        let server = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] example.png", sender: "Sender",
            deliveredDate: os.deliveredDate, isTest: false, channelId: "123",
            attachment: NotificationAttachment(title: "Report", text: nil, titleLink: "https://example.com/report", colorHex: nil),
            thread: ThreadIdentity(channelId: "123", parentChannelId: "456", parentRoom: "Example", topic: "Topic"),
            channelSeq: 3
        )
        h.engine.show(osFirst ? os : server)
        h.engine.show(osFirst ? server : os)
        h.engine.reclassifyAll()
        let merged = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(merged.attachment?.previewData == preview)
        #expect(merged.attachment?.titleLink == server.attachment?.titleLink)
        #expect(merged.attachment?.title == "Report")
        #expect(merged.thread?.parentChannelId == "456")
    }

    @Test func uploadSelectionRequiresUniqueMatchWithAndWithoutDiagnostics() {
        let h = makeHarness()
        let os = makeNotif(recId: 1, title: "Example", body: "Sender: 사진을 보냈습니다.",
                           deliveredDate: h.clock.now(), channelId: "123")
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let replies = [1, 2].map { index in
            DoorayNotification(recId: 0, title: os.title, subtitle: nil, body: "[사진] \(index).png",
                               sender: "Sender", deliveredDate: os.deliveredDate, isTest: false,
                               channelId: "123", thread: thread, channelSeq: Int64(index))
        }
        for diagnose in [true, false] {
            let forward = os.deliverySelection(in: replies, batch: [os], within: 5, diagnose: diagnose)
            #expect(forward.index == nil && forward.reason == .ambiguous)
            for reply in replies {
                let reverse = reply.deliverySelection(in: [os], batch: replies, within: 5, diagnose: diagnose)
                #expect(reverse.index == nil && reverse.reason == .ambiguous)
                let unique = reply.deliverySelection(in: [os], batch: [reply], within: 5, diagnose: diagnose)
                #expect(unique.index == 0 && unique.reason == nil)
            }
        }
    }

    @Test(arguments: [
        ("```swift\n```", ""),
        ("```swift\n \n```", ""),
        ("```swift\nlet x = 1\n```", "let x = 1"),
        ("```SELECT *```", "```SELECT *```"),
    ])
    func fencesAreRemovedFromTheDisplayBody(text: String, display: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let raw = "예시: " + text
        h.engine.show(makeNotif(recId: 47, title: "개발 | 공유", body: raw,
                                deliveredDate: h.clock.now(), channelId: "123"))
        let shown = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(shown.body == raw)
        #expect(shown.cleanBody == display)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [true, false])
    func attachmentDeliveryKeepsServerNameAndOneIdentity(mode: DisplayMode, osFirst: Bool) throws {
        for (label, placeholder) in [("[사진] a.png", "사진을 보냈습니다."), ("[파일] b.csv", "파일을 전송했습니다.")] {
            let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
            let now = h.clock.now()
            let thread = ThreadIdentity(channelId: "123", parentRoom: "개발", topic: "공유")
            let os = makeNotif(recId: 47, title: "개발 | 공유", body: "김개발: \(placeholder)",
                               deliveredDate: now.addingTimeInterval(0.3), channelId: "123")
            let reply = DoorayNotification(recId: 0, title: os.title, subtitle: nil, body: label, sender: "김개발",
                                           deliveredDate: now, isTest: false, channelId: "123", thread: thread,
                                           channelLogId: "300", channelSeq: 3)
            h.engine.show(osFirst ? os : reply)
            let effects = h.engine.show(osFirst ? reply : os)
            let recent = h.engine.snapshot.recentNotifications
            #expect(recent.count == 1)
            let merged = try #require(recent.first)
            #expect(merged.id == (osFirst ? os.id : reply.id))
            #expect(merged.cleanBody == label)
            #expect(merged.channelSeq == 3 && merged.recId == 47)
            if mode == .banner {
                #expect(effects.contains(.updateBanner(merged)))
                #expect(!effects.contains { if case .showBanner = $0 { return true }; return false })
            } else {
                #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.cleanBody) == [label])
            }
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [true, false])
    func ambiguousBatchPreservesServerIdentities(mode: DisplayMode, osFirst: Bool) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let now = h.clock.now()
        let thread = ThreadIdentity(channelId: "123", parentRoom: "개발", topic: "공유")
        let os = makeNotif(recId: 47, title: "개발 | 공유", body: "김개발: 사진을 보냈습니다.",
                           deliveredDate: now, channelId: "123")
        let replies = [1, 2].map { seq in
            DoorayNotification(recId: 0, title: os.title, subtitle: nil, body: "[사진] \(seq).png", sender: "김개발",
                               deliveredDate: now.addingTimeInterval(Double(seq)), isTest: false,
                               channelId: "123", thread: thread, channelSeq: Int64(seq))
        }
        if osFirst { h.engine.show(os) }
        h.engine.showBatch(replies)
        if !osFirst { h.engine.show(os) }
        let recent = h.engine.snapshot.recentNotifications
        let expectedReplyIDs = Set(replies.map(\.id))
        let recentReplyIDs = recent.filter { $0.recId == 0 }.map(\.id)
        #expect(recent.first { $0.id == os.id }?.channelSeq == nil)
        #expect(Set(recentReplyIDs) == expectedReplyIDs)
        #expect(!h.logger.messages.contains { $0.contains("event=deliveryMerged") })
        if mode == .dedicatedBoard {
            let boardMessages = h.engine.snapshot.cards.flatMap(\.messages)
            let boardReplyIDs = boardMessages.filter { $0.recId == 0 }.map(\.id)
            #expect(Set(boardReplyIDs) == expectedReplyIDs)
        }
    }

    @Test(arguments: ["[사진] a.png", "[파일] a.csv"])
    func consecutiveUploadsKeepBothSequencesEvenWhenNamesRepeat(_ label: String) {
        let h = makeHarness()
        let thread = ThreadIdentity(channelId: "123", parentRoom: "개발", topic: "공유")
        let replies = [1, 2].map { seq in
            DoorayNotification(recId: 0, title: "개발 | 공유", subtitle: nil, body: label, sender: "김개발",
                               deliveredDate: h.clock.now().addingTimeInterval(Double(seq)), isTest: false,
                               channelId: "123", thread: thread, channelLogId: String(seq), channelSeq: Int64(seq))
        }
        h.engine.showBatch(replies)
        #expect(Set(h.engine.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq)) == [1, 2])
        #expect(!replies[0].hasSameDeliveryIdentity(as: replies[1]))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func lifecycleLogsCorrelateThreadWithoutNotificationContent(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, mutedKeywords: ["private-muted-keyword"]))
        let thread = ThreadIdentity(channelId: "900123", parentRoom: "private-room", topic: "private-topic")
        let now = h.clock.now()
        let server = DoorayNotification(
            recId: 0, title: "private-title", subtitle: "private-subtitle", body: "private-body",
            sender: "private-sender", deliveredDate: now, isTest: false, channelId: "900999",
            thread: thread, channelSeq: 42
        )
        let os = DoorayNotification(
            recId: 123, title: server.title, subtitle: server.subtitle, body: server.body,
            sender: server.sender, deliveredDate: now, isTest: false
        )
        let muted = DoorayNotification(
            recId: 0, title: server.title, subtitle: nil, body: "private-muted-keyword",
            deliveredDate: now, isTest: false, thread: thread, channelSeq: 43
        )
        let newer = DoorayNotification(
            recId: 0, title: server.title, subtitle: nil, body: "private-newer-body",
            deliveredDate: now, isTest: false, thread: thread, channelSeq: 44
        )

        h.engine.showBatch([server, os, muted, newer])
        h.engine.markThreadRead(channelId: thread.channelId, through: 42)
        let messages = h.logger.messages
        let surface = mode == .dedicatedBoard ? "board" : "toast"
        let accepted = messages.filter { $0.hasPrefix("[\(surface)] level=info event=accepted ") }
        #expect(accepted.count == 2)
        #expect(accepted.contains { $0.contains("seq=42 source=server threadId=900123") })
        #expect(messages.contains("[app] level=info event=deliveryMerged reason=duplicateDelivery seq=42 source=os threadId=900123"))
        #expect(messages.contains("[\(surface)] level=info event=filtered reason=mutedKeyword seq=43 source=server threadId=900123"))
        let readRemovals = messages.filter { $0.contains(" event=readRemoved ") }
        #expect(readRemovals == ["[\(surface)] level=info event=readRemoved reason=threadRead seq=42 source=os threadId=900123"])
        for marker in [
            "private-title", "private-subtitle", "private-body", "private-sender",
            "private-room", "private-topic", "private-muted-keyword", "private-newer-body", "channelId=900999",
        ] {
            #expect(!messages.contains { $0.contains(marker) })
        }
    }

    @Test
    func snoozeAndDismissLogsKeepCorrelatedThreadIdentity() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let now = h.clock.now()
        let os = DoorayNotification(
            recId: 321, title: "private-room", subtitle: nil, body: "private-body",
            deliveredDate: now, isTest: false
        )
        let reply = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: os.body,
            deliveredDate: now, isTest: false,
            thread: ThreadIdentity(channelId: "900123", parentRoom: "private-room", topic: "private-topic"),
            channelLogId: "900888", channelSeq: 77
        )
        h.engine.show(os)
        _ = h.engine.correlateReply(reply, with: os.id)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.snoozeCard(cardId: cardID, duration: 60)
        h.engine.wakeSnoozedCard(cardId: cardID)
        let wokenID = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.dismissCard(cardId: wokenID)

        let messages = h.logger.messages
        #expect(messages.contains("[app] level=info event=deliveryMerged reason=explicitCorrelation seq=77 source=os threadId=900123"))
        #expect(messages.contains("[board] level=info event=snoozed reason=user seq=77 source=os threadId=900123"))
        #expect(messages.contains("[board] level=info event=snoozeWoke reason=user seq=77 source=os threadId=900123"))
        #expect(messages.contains("[board] level=info event=dismissed reason=user seq=77 source=os threadId=900123"))
        #expect(!messages.contains { $0.contains("private-") || $0.contains("900888") })
    }

    @Test("showBatch coalesces, sorts by priority, and supports pin/clear/undo order")
    func batchingPinClearAndUndoOrder() {
        let h = makeHarness()
        let now = h.clock.now()
        let dmNotif = makeNotif(recId: 1, title: "이디자인", body: "DM 확인 부탁해요", deliveredDate: now.addingTimeInterval(-30), channelId: "1001")
        let groupNotif = makeNotif(recId: 2, title: "백엔드 채널", body: "최백엔드: PR 머지 완료", deliveredDate: now.addingTimeInterval(-20), channelId: "1002")
        let botNotif = makeNotif(recId: 3, title: "Dooray! News", body: "Comment", deliveredDate: now.addingTimeInterval(-10), channelId: nil)

        let effects = h.engine.showBatch([botNotif, groupNotif, dmNotif], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 3)
        #expect(h.engine.snapshot.cards[0].highestPriority == .dm)
        #expect(h.engine.snapshot.cards[1].highestPriority == .group)
        #expect(h.engine.snapshot.cards[2].highestPriority == .bot)
        #expect(effects.contains(.notifyActiveCountChanged(3)))

        let groupId = h.engine.snapshot.cards[1].id
        h.engine.togglePin(cardId: h.engine.snapshot.cards[0].id)
        h.engine.clearBoard(includePinned: false)

        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.dismissedHistory.first?.title == "백엔드 채널")

        _ = h.engine.restoreLastDismissed()
        _ = h.engine.restoreLastDismissed()
        #expect(h.engine.snapshot.cards.count == 3)
        #expect(h.engine.snapshot.cards[1].id == groupId)
    }

    @Test(arguments: [false, true])
    func unpinReappliesHumanOnlyFilter(isVIP: Bool) throws {
        let room = "Dooray! News"
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, vipChannelTitles: isVIP ? [room] : []
        ))
        let engine = h.engine
        let bot = makeNotif(recId: 1, title: room, body: "Comment", deliveredDate: h.clock.now())

        engine.show(bot)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.highestPriority == .bot)
        engine.togglePin(cardId: card.id)
        h.store.update { $0.filterMode = .humanOnly }
        engine.applyFilterChanges()
        try #require(engine.snapshot.cards.first?.isPinned == true)

        engine.togglePin(cardId: card.id)

        let expectedReceiptIDs: [Int64] = isVIP ? [1] : []
        let visibleReceiptIDs = engine.snapshot.cards.flatMap(\.messages).map(\.recId)
        #expect(visibleReceiptIDs == expectedReceiptIDs)
        #expect(!engine.snapshot.cards.contains { $0.isPinned })
    }

    @Test("Snooze, backfillChannelId, cachedAttachment, and mention-promotion auto-wake")
    func snoozeBackfillAttachmentPromotion() {
        let h = makeHarness()
        let now = h.clock.now()
        let dmNotif = makeNotif(recId: 1, title: "이디자인", body: "DM 확인", deliveredDate: now.addingTimeInterval(-30), channelId: "1001")
        let groupNotif = makeNotif(recId: 2, title: "백엔드 채널", body: "최백엔드: PR 머지 완료", deliveredDate: now.addingTimeInterval(-20), channelId: "1002")
        let botNotif = makeNotif(recId: 3, title: "Dooray! News", body: "Comment", deliveredDate: now.addingTimeInterval(-10), channelId: nil)
        h.engine.showBatch([botNotif, groupNotif, dmNotif], bypassFilter: false)

        let botCardId = h.engine.snapshot.cards.first(where: { $0.title == "Dooray! News" })!.id
        let snoozeEffects = h.engine.snoozeCard(cardId: botCardId, duration: 1800)
        #expect(h.engine.snapshot.cards.count == 2)
        #expect(h.engine.snapshot.snoozedCards.count == 1)
        #expect(snoozeEffects.contains(.scheduleNextSnoozeWake(at: now.addingTimeInterval(1800))))

        let (backfilled, _) = h.engine.backfillChannelId(title: "Dooray! News", channelId: "9999")
        #expect(backfilled.count == 1)
        #expect(h.engine.snapshot.snoozedCards.first?.card.channelId == "9999")

        let attWithMention = NotificationAttachment(
            title: "플랫폼개발팀/101: 배포 승인 요청",
            text: "@김개발 프로덕션 반영 승인 부탁드립니다.",
            titleLink: "https://example.dooray.com/task/101",
            colorHex: "#6a7dd0"
        )
        let (applied, applyEffects) = h.engine.applyAttachment(notificationId: botNotif.id, channelId: "9999", attachment: attWithMention)
        #expect(applied)
        #expect(h.engine.cachedAttachment(forNotificationId: botNotif.id) != nil)
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.snapshot.cards.contains(where: { $0.title == "Dooray! News" && $0.highestPriority == .mention }))
        #expect(applyEffects.contains(.notifyPromotedToMention))
    }

    @Test("applyFilterChanges strips non-P1 snoozed cards in dmAndMentionOnly")
    func applyFilterChangesStripsSnoozedNonP1() {
        let h = makeHarness()
        let now = h.clock.now()
        let dmNotif = makeNotif(recId: 1, title: "이디자인", body: "DM", deliveredDate: now, channelId: "1001")
        let groupNotif = makeNotif(recId: 2, title: "백엔드 채널", body: "최백엔드: PR 머지 완료", deliveredDate: now, channelId: "1002")
        h.engine.showBatch([dmNotif, groupNotif], bypassFilter: false)

        let beId = h.engine.snapshot.cards.first(where: { $0.title == "백엔드 채널" })!.id
        h.engine.snoozeCard(cardId: beId, duration: 1800)
        #expect(h.engine.snapshot.snoozedCards.count == 1)

        h.store.update { $0.filterMode = .dmAndMentionOnly }
        h.engine.applyFilterChanges()
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
    }

    @Test("Duplicate snooze merges by channelId and markChannelRead clears snoozed cards without undo archive")
    func duplicateSnoozeMergeAndReadSync() {
        let h = makeHarness()
        let now = h.clock.now()
        let group2a = makeNotif(recId: 10, title: "모바일팀", body: "김모바일: 첫 메시지", deliveredDate: now.addingTimeInterval(-10), channelId: "2002")
        let group2b = makeNotif(recId: 11, title: "모바일팀", body: "김모바일: 두번째 메시지", deliveredDate: now, channelId: "2002")

        h.engine.showBatch([group2a], bypassFilter: false)
        let group2aId = h.engine.snapshot.cards.first(where: { $0.channelId == "2002" })!.id
        h.engine.clearBoard(includePinned: true)
        h.engine.show(group2b)

        let mId2 = h.engine.snapshot.cards.first(where: { $0.channelId == "2002" })!.id
        h.engine.snoozeCard(cardId: mId2, duration: 1800)
        _ = h.engine.restoreDismissed(cardId: group2aId)
        let mId1 = h.engine.snapshot.cards.first(where: { $0.channelId == "2002" })!.id
        h.engine.snoozeCard(cardId: mId1, duration: 1800)

        #expect(h.engine.snapshot.snoozedCards.count == 1)
        #expect(h.engine.snapshot.snoozedCards.first?.card.messages.count == 2)

        let historyCountBeforeRead = h.engine.snapshot.dismissedHistory.count
        h.engine.markChannelRead(channelId: "2002", knownTitles: [])
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.snapshot.dismissedHistory.count == historyCountBeforeRead)
        #expect(h.engine.snapshot.dailyHandledCount == 2)
        #expect(h.engine.snapshot.lastHandledAt == now)
    }

    @Test("New incoming message auto-wakes snoozed card while preserving prior snoozed messages")
    func incomingMessageWakesSnoozedAndPreservesMessages() {
        let h = makeHarness()
        let now = h.clock.now()
        let group3a = makeNotif(recId: 12, title: "QA팀", body: "최QA: 기존 알림", deliveredDate: now.addingTimeInterval(-15), channelId: "2004")
        let group3b = makeNotif(recId: 13, title: "QA팀", body: "최QA: 신규 알림", deliveredDate: now, channelId: "2004")

        h.engine.showBatch([group3a], bypassFilter: false)
        let qaId = h.engine.snapshot.cards.first(where: { $0.channelId == "2004" })!.id
        h.engine.snoozeCard(cardId: qaId, duration: 1800)
        h.engine.show(group3b)

        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "2004" })?.messages.count == 2)
    }

    @Test("shouldUseDeepLink covers all 7 policy matrix cases")
    func shouldUseDeepLinkMatrix() {
        #expect(BoardEngine.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: true, optionPressed: false))
        #expect(!BoardEngine.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: true, optionPressed: true))
        #expect(!BoardEngine.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: false, optionPressed: false))
        #expect(BoardEngine.shouldUseDeepLink(channelId: "5001", activeChannelId: "9999", isDoorayRunning: true, preferDeepLink: false, optionPressed: true))
        #expect(!BoardEngine.shouldUseDeepLink(channelId: "5001", activeChannelId: "5001", isDoorayRunning: true, preferDeepLink: true, optionPressed: false))
        #expect(BoardEngine.shouldUseDeepLink(channelId: "5001", activeChannelId: nil, isDoorayRunning: false, preferDeepLink: false, optionPressed: false))
        #expect(!BoardEngine.shouldUseDeepLink(channelId: "demo-dm", activeChannelId: nil, isDoorayRunning: false, preferDeepLink: true, optionPressed: true))
    }

    @Test("Card activation, top-priority open, and attachment link retain unread cards until markChannelRead")
    func activationRetainsUnreadCardsUntilRead() {
        let workspace = StubWorkspace()
        workspace.isRunning = true
        let readSync = StubReadSyncWatcher()
        readSync.activeChannelId = "9999"
        let h = makeHarness(
            settings: SettingsSnapshot(mentionKeywords: ["@김개발"], doorayMemberId: "123456", useDeepLinkOnCardClick: true),
            workspace: workspace,
            readSyncWatcher: readSync
        )
        let now = h.clock.now()
        let httpAtt = NotificationAttachment(title: "t", text: nil, titleLink: "https://example.dooray.com/task/1", colorHex: "#6a7dd0")
        let unreadDM = makeNotif(recId: 30, title: "김리뷰", body: "PR 확인 부탁해요", deliveredDate: now, channelId: "5001")
        let unreadNews = makeNotif(recId: 31, title: "Dooray! News", body: "Comment", deliveredDate: now.addingTimeInterval(-5), channelId: "5002", attachment: httpAtt)

        h.engine.showBatch([unreadDM, unreadNews], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)

        let dmGroupId = h.engine.snapshot.cards.first(where: { $0.channelId == "5001" })!.id
        let dismissedBeforeClick = h.engine.snapshot.dismissedHistory.count

        let optEffects = h.engine.activateCard(cardId: dmGroupId, optionPressed: true)
        #expect(optEffects == [.executeActivation(.activateMessenger)])
        #expect(h.engine.snapshot.cards.count == 2)

        let defaultEffects = h.engine.activateCard(cardId: dmGroupId, optionPressed: false)
        let expectedURL = URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/5001?memberId=123456")!
        #expect(defaultEffects == [.executeActivation(.openDeepLink(expectedURL))])
        #expect(h.engine.snapshot.cards.count == 2)

        h.store.update { $0.useDeepLinkOnCardClick = false }
        let disabledEffects = h.engine.activateCard(cardId: dmGroupId, optionPressed: false)
        #expect(disabledEffects == [.executeActivation(.activateMessenger)])
        #expect(h.engine.snapshot.cards.count == 2)

        let (activated, topEffects) = h.engine.openTopPriorityCard(optionPressed: false)
        #expect(activated)
        #expect(topEffects == [.executeActivation(.activateMessenger)])
        #expect(h.engine.snapshot.cards.count == 2)

        #expect(h.engine.snapshot.dismissedHistory.count == dismissedBeforeClick)

        h.engine.markChannelRead(channelId: "5001", knownTitles: [])
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.channelId == "5002")
    }

    @Test("Waking snoozed card in banner mode emits .showBanner instead of silent drop")
    func wakeSnoozedCardInBannerModeEmitsShowBanner() {
        let h = makeHarness()
        let notif = makeNotif(recId: 12, title: "기획팀", body: "검토 완료", deliveredDate: h.clock.now(), isTest: true, channelId: "3003")
        h.engine.show(notif)
        let cardId = h.engine.snapshot.cards.first(where: { $0.channelId == "3003" })!.id
        h.engine.snoozeCard(cardId: cardId, duration: 1800)

        h.engine.switchDisplayMode()
        #expect(h.engine.snapshot.displayMode == .banner)

        let wakeEffects = h.engine.wakeSnoozedCard(cardId: cardId)
        #expect(wakeEffects.contains(.showBanner(notif)))
    }

    enum BannerWake: CaseIterable {
        case selected, all, due
    }

    @Test(arguments: BannerWake.allCases)
    func wakingNineGroupedBannersCapsBoardRows(wake: BannerWake) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let items = (1...9).map { sequence in
            makeNotif(
                recId: Int64(sequence), title: "Demo", body: "Sender: Notice \(sequence)",
                deliveredDate: h.clock.now().addingTimeInterval(Double(sequence)), channelId: "201"
            )
        }

        h.engine.showBatch(items)
        h.engine.snoozeCard(cardId: items[0].id, duration: 60)
        let snoozed = try #require(h.engine.snapshot.snoozedCards.first)
        try #require(snoozed.card.retainedMessages.map(\.id) == items.reversed().map(\.id))
        #expect(snoozed.card.messages.map(\.id) == items.reversed().prefix(8).map(\.id))
        #expect(snoozed.card.overflowMessageCount == 1)
        h.engine.setDisplayMode(.dedicatedBoard)
        try #require(h.engine.snapshot.cards.isEmpty)

        switch wake {
        case .selected: h.engine.wakeSnoozedCard(cardId: snoozed.id)
        case .all: h.engine.wakeAllSnoozedCards()
        case .due:
            h.clock.advance(by: 60)
            h.engine.wakeDueSnoozedCards()
        }

        let snapshot = h.engine.snapshot
        try #require(snapshot.cards.count == 1)
        let card = snapshot.cards[0]
        #expect(snapshot.snoozedCards.isEmpty)
        #expect(card.totalMessageCount == 9)
        #expect(card.messages.map(\.recId) == [9, 8, 7, 6, 5, 4, 3, 2])
        #expect(card.overflowMessageCount == 1)
    }

    @Test("FakeScheduler deterministically wakes snoozed card when time advances")
    func deterministicSnoozeWakeWithFakeScheduler() {
        let h = makeHarness()
        let notif = makeNotif(recId: 40, title: "인프라팀", body: "김인프라: 점검 시작", deliveredDate: h.clock.now(), channelId: "4001")
        h.engine.show(notif)
        let cardId = h.engine.snapshot.cards.first!.id

        h.engine.snoozeCard(cardId: cardId, duration: 1800)
        #expect(h.scheduler.pendingCount == 1)
        #expect(h.engine.snapshot.cards.isEmpty)

        h.scheduler.advance(by: 1799)
        #expect(h.engine.snapshot.snoozedCards.count == 1)

        h.scheduler.advance(by: 1)
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.snapshot.cards.count == 1)
    }

    @Test("showBatch enforces pause, hidden channels, read suppression, dedup, enrichment, and sound")
    func showBatchFiltersDedupEnrichmentAndSound() {
        let readSync = StubReadSyncWatcher()
        readSync.alreadyReadHandler = { chId, _, _ in chId == "read-room" }

        let h = makeHarness(
            settings: SettingsSnapshot(
                mentionKeywords: ["@김개발"],
                hiddenChannelTitles: ["숨김방"],
                isPaused: true,
                playSoundOnHighPriority: true
            ),
            readSyncWatcher: readSync
        )
        let now = h.clock.now()
        let dm = makeNotif(recId: 1, title: "이디자인", body: "DM", deliveredDate: now, channelId: "100")
        #expect(h.engine.showBatch([dm], bypassFilter: false).isEmpty)

        h.store.update { $0.isPaused = false }
        let hidden = makeNotif(recId: 2, title: "숨김방", body: "무시됨", deliveredDate: now, channelId: "101")
        let alreadyRead = makeNotif(recId: 3, title: "읽은방", body: "지연알림", deliveredDate: now, channelId: "read-room")
        let bot = makeNotif(recId: 4, title: "Dooray! News", body: "Comment", deliveredDate: now, channelId: "9001")

        let effects = h.engine.showBatch([dm, dm, hidden, alreadyRead, bot], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)
        #expect(h.engine.snapshot.cards.first?.messages.count == 1) // deduped by UUID
        #expect(effects.contains(.playHighPrioritySound))
        #expect(effects.contains(.requestAttachmentEnrichment(notification: bot, channelId: "9001")))
    }

    @Test("High-priority sound waits two elapsed seconds regardless of system clock changes",
          arguments: [-3600.0, 0.0, 3600.0])
    func highPrioritySoundUsesElapsedTime(wallAdjustment: TimeInterval) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, playSoundOnHighPriority: true))

        func presentsWithSound(_ recId: Int64) -> Bool {
            let notification = makeNotif(recId: recId, title: "사용자\(recId)", body: "DM",
                                         deliveredDate: h.clock.now(), channelId: "\(recId)")
            let effects = h.engine.show(notification)
            #expect(effects.contains { if case .showBanner = $0 { return true }; return false })
            return effects.contains(.playHighPrioritySound)
        }

        #expect(presentsWithSound(1))
        h.clock.advance(by: 1.75)
        h.clock.set(h.clock.now().addingTimeInterval(wallAdjustment))
        #expect(!presentsWithSound(2))
        h.clock.advance(by: 0.25)
        #expect(presentsWithSound(3))
    }

    @Test("FIFO 2000 countedHandledMessageOrder deduplicates daily count and caps at 2000")
    func fifo2000HandledCountAndMemoryPressure() {
        let h = makeHarness()
        let baseDate = h.clock.now()
        var batch: [DoorayNotification] = []
        for i in 0..<2050 {
            let n = makeNotif(
                recId: Int64(i + 1),
                title: "채널\(i % 10)",
                body: "메시지 \(i)",
                deliveredDate: baseDate.addingTimeInterval(Double(i)),
                channelId: "ch-\(i % 10)"
            )
            batch.append(n)
            if batch.count == 50 {
                h.engine.showBatch(batch, bypassFilter: false)
                h.engine.clearBoard(includePinned: true)
                batch.removeAll()
            }
        }
        #expect(h.engine.snapshot.dailyHandledCount == 2050)
        #expect(h.engine.snapshot.dismissedHistory.count == 15)

        h.engine.purgeCachesOnMemoryPressure(critical: true)
        #expect(h.engine.snapshot.dismissedHistory.count == 5)
    }

    @Test("autoExpire prunes expired non-P1 messages while preserving P1 when configured")
    func autoExpirePrunesCorrectly() {
        let h = makeHarness(
            settings: SettingsSnapshot(
                autoExpireOption: .minutes30,
                keepHighPriorityOnAutoExpire: true
            )
        )
        let t0 = h.clock.now()
        let oldGroup = makeNotif(recId: 1, title: "일반방", body: "박리드: 오래된 메시지", deliveredDate: t0, channelId: "11")
        let oldDM = makeNotif(recId: 2, title: "이디자인", body: "오래된 DM", deliveredDate: t0, channelId: "12")
        h.engine.showBatch([oldGroup, oldDM], bypassFilter: false)

        h.clock.advance(by: 31 * 60)
        let effects = h.engine.pruneExpiredNotifications()
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.channelId == "12")
        #expect(effects.contains(.notifyActiveCountChanged(1)))
    }

    @Test(arguments: [true, false], [1, 9])
    func expiryHonorsP1WhetherVisibleOrOverflowed(keepP1: Bool, mentionIndex: Int) throws {
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard,
            mentionKeywords: ["@Alex"],
            autoExpireOption: .minutes30,
            keepHighPriorityOnAutoExpire: keepP1
        ))
        let now = h.clock.now()
        let items = (1...9).map { index in
            makeNotif(recId: Int64(index), title: "Example",
                      body: index == mentionIndex ? "Sender: @Alex Decision needed" : "Sender: Update \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index)), channelId: "123",
                      rule: MentionRule(keywords: ["@Alex"]))
        }
        let important = items[mentionIndex - 1]
        try #require(important.priority == .mention)
        h.engine.showBatch(items)
        let before = try #require(h.engine.snapshot.cards.first)
        try #require(before.totalMessageCount == 9 && before.overflowMessageCount == 1)
        try #require(before.messages.contains { $0.id == important.id } == (mentionIndex == 9))

        h.clock.advance(by: 31 * 60)
        h.engine.pruneExpiredNotifications()

        #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == (keepP1 ? [important.id] : []))
        #expect(h.engine.snapshot.cards.map(\.totalMessageCount) == (keepP1 ? [1] : []))
    }

    @Test("replayLatest preserves attachment and mention classification")
    func replayLatestPreservesAttachmentAndMention() {
        let h = makeHarness()
        let bot = makeNotif(recId: 50, title: "Dooray! News", body: "Comment", deliveredDate: h.clock.now(), channelId: "8888")
        h.engine.show(bot)
        let att = NotificationAttachment(title: "태스크", text: "@김개발 확인", titleLink: "https://example.dooray.com/1", colorHex: "#6a7dd0")
        _ = h.engine.applyAttachment(notificationId: bot.id, channelId: bot.channelId, attachment: att)

        h.engine.markChannelRead(channelId: "8888", knownTitles: [])
        #expect(h.engine.snapshot.cards.isEmpty)

        h.engine.replayLatest()
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.highestPriority == .mention)
        #expect(h.engine.snapshot.cards.first?.messages.first?.attachment == att)
    }

    @Test("reclassifyAll, hideChannel, markAllRead, setBoardHidden, setScreenLocked, setDisplaySleeping")
    func remainingStateTransitions() {
        let h = makeHarness(settings: SettingsSnapshot(mentionKeywords: []))
        let now = h.clock.now()
        let msg = makeNotif(recId: 60, title: "알림방", body: "홍길동: @김개발 확인", deliveredDate: now, channelId: "7001", rule: MentionRule())
        let testMsg = makeNotif(recId: 61, title: "테스트", body: "테스트 본문", deliveredDate: now, isTest: true, channelId: "7002")
        h.engine.showBatch([msg, testMsg], bypassFilter: false)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "7001" })?.highestPriority == .group)

        h.store.update { $0.mentionKeywords = ["@김개발"] }
        h.engine.reclassifyAll()
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "7001" })?.highestPriority == .mention)

        h.engine.markAllRead(includeTest: false)
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.channelId == "7002")

        h.engine.hideChannel(title: "테스트")
        #expect(h.engine.snapshot.cards.isEmpty)
        #expect(h.store.load().hiddenChannelTitles.contains("테스트"))

        h.engine.setBoardHidden(true)
        #expect(h.engine.snapshot.isBoardHidden)
        h.engine.setDisplaySleeping(true)
        #expect(h.engine.snapshot.isDisplaySleeping)
        let lockEffects = h.engine.setScreenLocked(true)
        #expect(h.engine.snapshot.isScreenLocked)
        #expect(lockEffects.contains(.dismissAllBanners))
    }

    @Test("FIFO 2000 evicts oldest handled UUID and day rollover resets dailyHandledCount")
    func fifo2000EvictionAndDayRollover() {
        let h = makeHarness()
        let baseDate = h.clock.now()
        var firstMsg: DoorayNotification?
        var secondMsg: DoorayNotification?

        for i in 0..<2001 {
            let n = makeNotif(
                recId: Int64(i + 1),
                title: "채널\(i % 5)",
                body: "본문 \(i)",
                deliveredDate: baseDate.addingTimeInterval(Double(i)),
                channelId: "fifo-\(i % 5)"
            )
            if i == 0 { firstMsg = n }
            if i == 1 { secondMsg = n }
            h.engine.show(n)
            h.engine.clearBoard(includePinned: true)
        }
        #expect(h.engine.snapshot.dailyHandledCount == 2001)

        // secondMsg is still within the 2000 FIFO window -> deduplicated
        if let secondMsg {
            h.engine.show(secondMsg)
            h.engine.clearBoard(includePinned: true)
            #expect(h.engine.snapshot.dailyHandledCount == 2001)
        }

        // firstMsg was evicted from the 2000 FIFO window -> counted again
        if let firstMsg {
            h.engine.show(firstMsg)
            h.engine.clearBoard(includePinned: true)
            #expect(h.engine.snapshot.dailyHandledCount == 2002)
        }

        // Advance clock to next day -> resets dailyHandledCount
        h.clock.advance(by: 24 * 3600)
        let nextDayMsg = makeNotif(recId: 9999, title: "새날", body: "내일 알림", deliveredDate: h.clock.now(), channelId: "next-day")
        h.engine.show(nextDayMsg)
        h.engine.clearBoard(includePinned: true)
        #expect(h.engine.snapshot.dailyHandledCount == 1)
    }

    @Test("backfillChannelId merges cards sharing newly discovered channelId and wakeAllSnoozedCards wakes all")
    func backfillMergesCardsAndWakeAll() {
        let h = makeHarness()
        let now = h.clock.now()
        let withId = makeNotif(recId: 1, title: "개편전이름", body: "박리드: 기존", deliveredDate: now.addingTimeInterval(-10), channelId: "6001")
        let withoutId = makeNotif(recId: 2, title: "개편후이름", body: "박리드: 신규", deliveredDate: now, channelId: nil)
        h.engine.showBatch([withId, withoutId], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)

        _ = h.engine.backfillChannelId(title: "개편후이름", channelId: "6001")
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.messages.count == 2)

        let cardId = h.engine.snapshot.cards.first!.id
        h.engine.snoozeCard(cardId: cardId, duration: 1800)
        #expect(h.engine.snapshot.cards.isEmpty)
        #expect(h.engine.snapshot.snoozedCards.count == 1)

        let wakeEffects = h.engine.wakeAllSnoozedCards()
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(wakeEffects.contains(.scheduleNextSnoozeWake(at: nil)))
    }

    @Test("Accepted banner activation dismisses the group and records handled count")
    func bannerModeActivationParity() {
        let workspace = StubWorkspace()
        workspace.isRunning = true
        let readSync = StubReadSyncWatcher()
        readSync.activeChannelId = "9999"
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: .banner,
                mentionKeywords: ["@김개발"],
                doorayMemberId: "123456",
                useDeepLinkOnCardClick: true
            ),
            workspace: workspace,
            readSyncWatcher: readSync
        )
        let now = h.clock.now()
        let bot = makeNotif(recId: 70, title: "GitHub Actions", body: "GitHub Bot: build ok", deliveredDate: now, channelId: "7100")
        let dm = makeNotif(recId: 71, title: "이디자인", body: "확인 부탁해요", deliveredDate: now.addingTimeInterval(1), channelId: "7200")
        let batchEffects = h.engine.showBatch([bot, dm], bypassFilter: false)
        #expect(batchEffects.contains(.showBanner(bot)))
        #expect(batchEffects.contains(.showBanner(dm)))

        let (activated, topEffects) = h.engine.openTopPriorityCard(topmostBannerId: bot.id)
        #expect(activated)
        let expectedDMURL = URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/7200?memberId=123456")!
        #expect(topEffects == [.executeBannerActivation(.openDeepLink(expectedDMURL), notificationId: dm.id)])
        #expect(h.engine.snapshot.dailyHandledCount == 0)
        let dmSuccess = h.engine.bannerActivationDidSucceed(notificationId: dm.id)
        #expect(dmSuccess.contains(.notifyActiveCountChanged(1)))
        #expect(h.engine.snapshot.dailyHandledCount == 1)

        let optEffects = h.engine.activateCard(cardId: bot.id, optionPressed: true)
        #expect(optEffects == [.executeBannerActivation(.activateMessenger, notificationId: bot.id)])
        let botSuccess = h.engine.bannerActivationDidSucceed(notificationId: bot.id)
        #expect(botSuccess.contains(.notifyActiveCountChanged(0)))
        #expect(h.engine.snapshot.dailyHandledCount == 2)
    }

    @Test("Truncated thread title resolves thread channelId, supports backfill/read-sync, and avoids parent navigation until confirmed")
    func threadTitleResolutionBackfillReadAndParentFallback() {
        let fullThreadTitle = "서버 배포 도구 (DEPLOY/CI) | [릴리즈 작업 TASK-412](https://example.dooray.com/task/412)에서 배포 전 검증이 정상적으로 완료되었는지 담당자 확인 요청드립니다. 추가 세부 내역이 이어지는 매우 긴 글타래 제목입니다."
        let truncatedTitle = String(fullThreadTitle.prefix(128))
        let parentRoomTitle = "서버 배포 도구 (DEPLOY/CI)"

        // 1. Cached full thread title resolves truncated 128-char notification at ingestion + click
        let workspace = StubWorkspace()
        workspace.isRunning = true
        let readSync = StubReadSyncWatcher()
        readSync.activeChannelId = "9999"
        let cachedSettings = SettingsSnapshot(
            mentionKeywords: ["@김개발"],
            cachedTitleToChannelId: [
                parentRoomTitle: "100100",
                fullThreadTitle: "200200",
            ],
            doorayMemberId: "123456",
            useDeepLinkOnCardClick: true
        )
        let h = makeHarness(settings: cachedSettings, workspace: workspace, readSyncWatcher: readSync)
        let now = h.clock.now()
        let threadNotif = makeNotif(recId: 80, title: truncatedTitle, body: "박리드: 확인했습니다", deliveredDate: now, channelId: nil)
        h.engine.showBatch([threadNotif], bypassFilter: false)

        let card1 = h.engine.snapshot.cards.first!
        #expect(card1.channelId == "200200")
        let clickEffects1 = h.engine.activateCard(cardId: card1.id, optionPressed: false)
        let expectedThreadURL = URL(string: "dooray-messenger-pubo://example.dooray.com/messenger/channel/200200?memberId=123456")!
        #expect(clickEffects1 == [.executeActivation(.openDeepLink(expectedThreadURL))])

        // 2. Unknown thread at ingestion: backfillChannelId & markChannelRead match truncated card title
        let h2 = makeHarness(
            settings: SettingsSnapshot(
                mentionKeywords: ["@김개발"],
                cachedTitleToChannelId: [parentRoomTitle: "100100"],
                doorayMemberId: "123456",
                useDeepLinkOnCardClick: true
            ),
            workspace: workspace,
            readSyncWatcher: readSync
        )
        let unmappedThread = makeNotif(recId: 81, title: truncatedTitle, body: "박리드: 아직 캐시 전", deliveredDate: now, channelId: nil)
        h2.engine.showBatch([unmappedThread], bypassFilter: false)
        let card2 = h2.engine.snapshot.cards.first!
        #expect(card2.channelId == nil)

        // A delimiter alone does not authorize navigation to another room.
        let fallbackEffects = h2.engine.activateCard(cardId: card2.id, optionPressed: false)
        #expect(fallbackEffects == [.executeActivation(.activateMessenger)])
        #expect(h2.engine.snapshot.cards.first?.channelId == nil)

        // Reading parent room must NOT dismiss unmapped thread card
        h2.engine.markChannelRead(channelId: "100100", knownTitles: [parentRoomTitle])
        #expect(h2.engine.snapshot.cards.count == 1)

        // Backfill with full 220-char title attaches real thread channelId, and markChannelRead dismisses it
        let (backfilled, _) = h2.engine.backfillChannelId(title: fullThreadTitle, channelId: "200200")
        #expect(backfilled.count == 1)
        #expect(h2.engine.snapshot.cards.first?.channelId == "200200")
        let postBackfillEffects = h2.engine.activateCard(cardId: card2.id, optionPressed: false)
        #expect(postBackfillEffects == [.executeActivation(.openDeepLink(expectedThreadURL))])

        h2.engine.markChannelRead(channelId: "200200", knownTitles: [fullThreadTitle])
        #expect(h2.engine.snapshot.cards.isEmpty)

        // 3. Late-populated readSyncWatcher lookup on click without backfill
        let readSync3 = StubReadSyncWatcher()
        readSync3.activeChannelId = "9999"
        let h3 = makeHarness(
            settings: SettingsSnapshot(doorayMemberId: "123456", useDeepLinkOnCardClick: true),
            workspace: workspace,
            readSyncWatcher: readSync3
        )
        let lateThread = makeNotif(recId: 82, title: truncatedTitle, body: "박리드: 지연 매핑", deliveredDate: now, channelId: nil)
        h3.engine.showBatch([lateThread], bypassFilter: false)
        let card3 = h3.engine.snapshot.cards.first!
        #expect(card3.channelId == nil)

        readSync3.titleToChannelId[fullThreadTitle] = "200200"
        let lateClickEffects = h3.engine.activateCard(cardId: card3.id, optionPressed: false)
        #expect(lateClickEffects == [.executeActivation(.openDeepLink(expectedThreadURL))])
        #expect(h3.engine.snapshot.cards.first?.channelId == "200200")
    }

    @Test("Step 1 audit: snooze wake skipped while locked, grace prevents immediate expire, nil channelId merges & empty channelId guarded")
    func snoozeLockWakeGraceAndChannelIdHygiene() {
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: .banner,
                mentionKeywords: ["@김개발"],
                autoExpireOption: .minutes30,
                keepHighPriorityOnAutoExpire: false,
                playSoundOnHighPriority: true
            )
        )
        let notif = makeNotif(recId: 90, title: "일반방", body: "박리드: 리마인드", deliveredDate: h.clock.now(), channelId: "901")
        h.engine.show(notif)

        // Switch to board temporarily so we have a board card to snooze, then switch back to banner
        h.engine.setDisplayMode(.dedicatedBoard)
        h.engine.show(notif)
        let cardId = h.engine.snapshot.cards.first!.id
        h.engine.snoozeCard(cardId: cardId, duration: 3600)
        h.engine.setDisplayMode(.banner)

        // Lock screen, advance past snooze & autoExpire, fire scheduler: snoozed card must stay snoozed!
        _ = h.engine.setScreenLocked(true)
        h.scheduler.advance(by: 3600)
        #expect(h.engine.snapshot.snoozedCards.count == 1)

        // Incoming banner batch while screen locked must not emit sound or wake snoozed card
        let lockedBanner = makeNotif(recId: 91, title: "이디자인", body: "잠금중 DM", deliveredDate: h.clock.now(), channelId: "902")
        let lockedEffects = h.engine.show(lockedBanner)
        #expect(lockedEffects.isEmpty)
        #expect(h.engine.snapshot.snoozedCards.count == 1)

        // Unlocking wakes the due snoozed card in banner mode without auto-expiring it
        let unlockEffects = h.engine.setScreenLocked(false)
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(unlockEffects.contains(.showBanner(notif)))
        #expect(h.engine.visibleCount == 1)

        // Subsequent pruneExpiredNotifications immediately after wake must keep the woken card under grace
        h.clock.advance(by: 60)
        _ = h.engine.pruneExpiredNotifications()
        #expect(h.engine.snapshot.cards.count == 1)

        // Empty channelId must be ignored by backfillChannelId
        let (emptyBackfilled, _) = h.engine.backfillChannelId(title: "일반방", channelId: "")
        #expect(emptyBackfilled.isEmpty)
    }

    @Test("Step 1 audit: watcher status watching->watching avoids board re-render, rollover clears lastHandledAt, snooze promotion shows promoted message")
    func watcherStatusRolloverAndSnoozePromotion() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"])
        )
        // Watching status transition with same appId must not emit .renderBoard
        let firstWatch = h.engine.updateWatcherStatus(.watching(appId: 10, lastRecId: 100))
        #expect(firstWatch.count == 1)
        let nextWatch = h.engine.updateWatcherStatus(.watching(appId: 10, lastRecId: 105))
        #expect(nextWatch.isEmpty)

        // Midnight rollover via setDisplaySleeping(false) resets dailyHandledCount and lastHandledAt
        let n1 = makeNotif(recId: 1, title: "이디자인", body: "안녕", deliveredDate: h.clock.now(), channelId: "1")
        h.engine.show(n1)
        h.engine.dismissCard(cardId: h.engine.snapshot.cards.first!.id)
        #expect(h.engine.snapshot.dailyHandledCount == 1)
        #expect(h.engine.snapshot.lastHandledAt != nil)

        h.clock.advance(by: 24 * 3600)
        _ = h.engine.setDisplaySleeping(true)
        _ = h.engine.setDisplaySleeping(false)
        #expect(h.engine.snapshot.dailyHandledCount == 0)
        #expect(h.engine.snapshot.lastHandledAt == nil)

        // Snoozed multi-message card promoted via older message shows the promoted message in banner mode
        let botOld = makeNotif(recId: 2, title: "Dooray! News", body: "Comment 1", deliveredDate: h.clock.now(), channelId: "2")
        let botNew = makeNotif(recId: 3, title: "Dooray! News", body: "Comment 2", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "2")
        h.engine.showBatch([botOld, botNew], bypassFilter: false)
        let cardId = h.engine.snapshot.cards.first!.id
        h.engine.snoozeCard(cardId: cardId, duration: 1800)
        h.engine.setDisplayMode(.banner)

        let attWithMention = NotificationAttachment(title: "태스크", text: "@김개발 확인 요청", titleLink: "https://example.dooray.com/1", colorHex: nil)
        let (applied, promoEffects) = h.engine.applyAttachment(notificationId: botOld.id, channelId: botOld.channelId, attachment: attWithMention)
        #expect(applied)
        #expect(promoEffects.contains(where: {
            if case .showBanner(let shown) = $0 { return shown.id == botOld.id }
            return false
        }))

        // Filtered empty attachment cleans pendingFiltered and pauses prevent .notifyPromotedToMention
        let hFiltered = makeHarness(
            settings: SettingsSnapshot(filterMode: .dmAndMentionOnly, mentionKeywords: ["@김개발"], isPaused: false)
        )
        let pendingBot = makeNotif(recId: 4, title: "Dooray! News", body: "Comment", deliveredDate: hFiltered.clock.now(), channelId: "44")
        _ = hFiltered.engine.show(pendingBot)
        hFiltered.store.update { $0.isPaused = true }
        let (promoAccepted, promoWhilePausedEffects) = hFiltered.engine.applyAttachment(notificationId: pendingBot.id, channelId: pendingBot.channelId, attachment: attWithMention)
        #expect(!promoAccepted)
        #expect(!promoWhilePausedEffects.contains(.notifyPromotedToMention))
    }

    @Test("Step 2 audit: banner mode emits .dismissBanner(id), lock emits activeCount 0, reclassifyAll updates history and active banners")
    func bannerDismissEffectsLockZeroAndReclassify() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: [])
        )
        let now = h.clock.now()
        let b1 = makeNotif(recId: 101, title: "일반방1", body: "박리드: 일반 메시지 @김개발", deliveredDate: now, channelId: "c1", rule: MentionRule())
        let b2 = makeNotif(recId: 102, title: "이디자인", body: "DM 메시지", deliveredDate: now.addingTimeInterval(1), channelId: "c2", rule: MentionRule())
        _ = h.engine.showBatch([b1, b2], bypassFilter: false)
        #expect(h.engine.visibleCount == 2)

        // reclassifyAll with new keyword updates b1 and emits .showBanner(updated b1)
        h.store.update { $0.mentionKeywords = ["@김개발"] }
        let reclassEffects = h.engine.reclassifyAll()
        #expect(reclassEffects.contains(where: {
            if case .showBanner(let shown) = $0 { return shown.id == b1.id && shown.priority == .mention }
            return false
        }))

        // markChannelRead emits .dismissBanner(b1.id)
        let readEffects = h.engine.markChannelRead(channelId: "c1", knownTitles: [])
        #expect(readEffects.contains(.dismissBanner(b1.id)))
        #expect(h.engine.visibleCount == 1)

        // A hotkey activation dismisses the banner only after the workspace accepts it.
        let (activated, topEffects) = h.engine.openTopPriorityCard(optionPressed: false)
        #expect(activated)
        #expect(topEffects == [.executeBannerActivation(.activateMessenger, notificationId: b2.id)])
        let openEffects = h.engine.bannerActivationDidSucceed(notificationId: b2.id)
        #expect(openEffects.contains(.dismissBanner(b2.id)))
        #expect(h.engine.visibleCount == 0)

        // Lock clears banner and emits .notifyActiveCountChanged(0)
        let b3 = makeNotif(recId: 103, title: "이디자인", body: "잠금전 DM", deliveredDate: now.addingTimeInterval(2), channelId: "c3")
        _ = h.engine.show(b3)
        #expect(h.engine.visibleCount == 1)
        let lockEffects = h.engine.setScreenLocked(true)
        #expect(lockEffects.contains(.dismissAllBanners))
        #expect(lockEffects.contains(.notifyActiveCountChanged(0)))
        #expect(h.engine.visibleCount == 0)
    }

    @Test("Step 4: CardSummaryPolicy thresholds, sanitization, fingerprint invalidation, and BoardEngine summary cache")
    func cardSummaryPolicyAndEngineCaching() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(SettingsSnapshot().enableOnDeviceSummary == true)

        let shortMsg1 = makeNotif(recId: 201, title: "기획 논의방", body: "안녕하세요", deliveredDate: now, channelId: "sum1")
        let shortMsg2 = makeNotif(recId: 202, title: "기획 논의방", body: "잠시만요", deliveredDate: now.addingTimeInterval(1), channelId: "sum1")
        let shortCard = ChannelCard(channelId: "sum1", title: "기획 논의방", messages: [shortMsg2, shortMsg1])
        #expect(!CardSummaryPolicy.shouldSummarize(shortCard))

        let medMsg1 = makeNotif(recId: 211, title: "배포 협의방", body: String(repeating: "가", count: 35), deliveredDate: now, channelId: "sum-2msg")
        let medMsg2 = makeNotif(recId: 212, title: "배포 협의방", body: String(repeating: "나", count: 35), deliveredDate: now.addingTimeInterval(1), channelId: "sum-2msg")
        let twoMsgRichCard = ChannelCard(channelId: "sum-2msg", title: "배포 협의방", messages: [medMsg2, medMsg1])
        #expect(CardSummaryPolicy.shouldSummarize(twoMsgRichCard))

        let shortMsg3 = makeNotif(recId: 203, title: "기획 논의방", body: "배포 일정 확정", deliveredDate: now.addingTimeInterval(2), channelId: "sum1")
        let threeMsgCard = ChannelCard(channelId: "sum1", title: "기획 논의방", messages: [shortMsg3, shortMsg2, shortMsg1])
        #expect(CardSummaryPolicy.shouldSummarize(threeMsgCard))

        let longBody = String(repeating: "가", count: 130)
        let longMsg = makeNotif(recId: 204, title: "장문 공지", body: longBody, deliveredDate: now, channelId: "sum2")
        let longCard = ChannelCard(channelId: "sum2", title: "장문 공지", messages: [longMsg])
        #expect(CardSummaryPolicy.shouldSummarize(longCard))

        let testCard = ChannelCard(channelId: nil, title: "테스트", messages: [
            makeNotif(recId: 0, title: "테스트", body: longBody, deliveredDate: now, isTest: true)
        ])
        #expect(!CardSummaryPolicy.shouldSummarize(testCard))

        #expect(CardSummaryPolicy.sanitizeSummary("   ") == nil)
        #expect(CardSummaryPolicy.sanitizeSummary("✨ 요약:   배포 PR  승인\n필요  ") == "배포 PR 승인 필요")
        let overlong = String(repeating: "한", count: CardSummaryPolicy.maxSummaryLength + 20)
        let sanitized = CardSummaryPolicy.sanitizeSummary(overlong)
        #expect(sanitized?.count == CardSummaryPolicy.maxSummaryLength)
        #expect(sanitized?.hasSuffix("…") == true)

        // Engine opt-in guard: off -> never requests summary
        let hOff = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: false))
        let offEffects = hOff.engine.showBatch([shortMsg1, shortMsg2, shortMsg3], bypassFilter: false)
        #expect(!offEffects.contains(where: {
            if case .requestCardSummary = $0 { return true }
            return false
        }))

        // Engine opt-in on -> emits .requestCardSummary once (deduped), applies matching fingerprint, rejects stale
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let batchEffects = h.engine.showBatch([shortMsg1, shortMsg2, shortMsg3], bypassFilter: false)
        var requestedFP: String?
        var requestedCardId: UUID?
        var requestCount = 0
        for effect in batchEffects {
            if case .requestCardSummary(let card, let fp) = effect {
                requestedCardId = card.id
                requestedFP = fp
                requestCount += 1
            }
        }
        #expect(requestCount == 1)
        let cardId = requestedCardId!
        let fp1 = requestedFP!

        // Refresh while in-flight must not duplicate request
        let dupeRefresh = h.engine.refreshSummariesForSettingsChange()
        #expect(!dupeRefresh.contains(where: {
            if case .requestCardSummary = $0 { return true }
            return false
        }))

        // Mark summarizing sets loading state and emits renderBoard; stale/nil apply clears loading cleanly
        let markEffects = h.engine.markCardSummarizing(cardId: cardId, fingerprint: fp1)
        #expect(markEffects.contains(where: {
            if case .renderBoard(let snap) = $0 { return snap.cards.first?.isSummarizing == true }
            return false
        }))
        #expect(h.engine.snapshot.cards.first?.isSummarizing == true)

        // Stale fingerprint does not attach to card
        let staleEffects = h.engine.applyCardSummary(cardId: cardId, fingerprint: "stale-fp", summary: "오래된 요약")
        #expect(staleEffects.isEmpty)
        #expect(h.engine.snapshot.cards.first?.summaryText == nil)

        // Matching fingerprint renders summary and clears isSummarizing
        let applyEffects = h.engine.applyCardSummary(cardId: cardId, fingerprint: fp1, summary: "요약: 배포 일정 오늘 17시 확정")
        #expect(applyEffects.contains(where: {
            if case .renderBoard(let snap) = $0 {
                return snap.cards.first?.summaryText == "배포 일정 오늘 17시 확정"
                    && snap.cards.first?.isSummarizing == false
            }
            return false
        }))

        // Toggling off clears summaryText & isSummarizing; toggling back on restores from summaryCache without re-requesting
        h.store.update { $0.enableOnDeviceSummary = false }
        let disableEffects = h.engine.refreshSummariesForSettingsChange()
        #expect(disableEffects.contains(where: {
            if case .renderBoard(let snap) = $0 {
                return snap.cards.first?.summaryText == nil && snap.cards.first?.isSummarizing == false
            }
            return false
        }))

        h.store.update { $0.enableOnDeviceSummary = true }
        let reenableEffects = h.engine.refreshSummariesForSettingsChange()
        #expect(!reenableEffects.contains(where: {
            if case .requestCardSummary = $0 { return true }
            return false
        }))
        #expect(h.engine.snapshot.cards.first?.summaryText == "배포 일정 오늘 17시 확정")

        // New message invalidates old fingerprint and retains stale summary until new summary arrives
        let msg4 = makeNotif(recId: 204, title: "기획 논의방", body: "QA 완료", deliveredDate: now.addingTimeInterval(10), channelId: "sum1")
        let nextEffects = h.engine.show(msg4)
        #expect(h.engine.snapshot.cards.first?.summaryText == "배포 일정 오늘 17시 확정")
        var nextFP: String?
        for effect in nextEffects {
            if case .requestCardSummary(_, let fp2) = effect, fp2 != fp1 {
                nextFP = fp2
            }
        }
        let fp2 = try! #require(nextFP)
        _ = h.engine.markCardSummarizing(cardId: cardId, fingerprint: fp2)
        #expect(h.engine.snapshot.cards.first?.isSummarizing == true)
        let nilApplyEffects = h.engine.applyCardSummary(cardId: cardId, fingerprint: fp2, summary: nil)
        #expect(h.engine.snapshot.cards.first?.isSummarizing == false)
        #expect(nilApplyEffects.contains(where: {
            if case .renderBoard(let snap) = $0 { return snap.cards.first?.isSummarizing == false }
            return false
        }))
    }

    @Test("Learned non-DM channel memory downgrades custom bots in multi-sender/bot rooms without poisoning 1:1 DMs")
    func learnedNonDMChannelMemoryAndAttachmentBotPromotion() {
        let h = makeHarness()
        let now = h.clock.now()

        // 1. Generically-named room learns group identity once 2 distinct senders appear
        let m1 = makeNotif(recId: 301, title: "프로젝트 알파", body: "김개발: 안녕하세요", deliveredDate: now, channelId: "9100")
        let m2 = makeNotif(recId: 302, title: "프로젝트 알파", body: "박리드: 확인", deliveredDate: now.addingTimeInterval(1), channelId: "9100")
        h.engine.showBatch([m1, m2], bypassFilter: false)

        let customBotNoKeyword = makeNotif(recId: 303, title: "프로젝트 알파", body: "Release Helper", deliveredDate: now.addingTimeInterval(2), channelId: "9100")
        h.engine.show(customBotNoKeyword)
        let alphaCard = h.engine.snapshot.cards.first(where: { $0.channelId == "9100" })
        #expect(alphaCard?.messages.first(where: { $0.id == customBotNoKeyword.id })?.priority == .group)

        // 2. 1:1 DM with a single quoted sender prefix is NOT poisoned into a group room
        let dmQuote = makeNotif(recId: 304, title: "이디자인", body: "박리드: 이렇게?", deliveredDate: now.addingTimeInterval(3), channelId: "9200")
        h.engine.show(dmQuote)
        let dmFollowup = makeNotif(recId: 305, title: "이디자인", body: "네 맞아요", deliveredDate: now.addingTimeInterval(4), channelId: "9200")
        h.engine.show(dmFollowup)
        let dmCard = h.engine.snapshot.cards.first(where: { $0.channelId == "9200" })
        #expect(dmCard?.messages.first(where: { $0.id == dmFollowup.id })?.priority == .dm)

        // 3. Room that received a .bot notification downgrades subsequent no-colon non-keyword message to .group
        let botFirst = makeNotif(recId: 306, title: "운영 현황", body: "Alert Monitor", deliveredDate: now.addingTimeInterval(5), channelId: "9300")
        h.engine.show(botFirst)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "9300" })?.highestPriority == .bot)
        let customAfterBot = makeNotif(recId: 307, title: "운영 현황", body: "Custom Reporter", deliveredDate: now.addingTimeInterval(6), channelId: "9300")
        h.engine.show(customAfterBot)
        let opsCard = h.engine.snapshot.cards.first(where: { $0.channelId == "9300" })
        #expect(opsCard?.messages.first(where: { $0.id == customAfterBot.id })?.priority == .group)

        // 4. applyAttachment on a single-room .dm notification without mention promotes/demotes it to .bot
        let misclassifiedDM = makeNotif(recId: 308, title: "신규 룸", body: "Custom Feed", deliveredDate: now.addingTimeInterval(7), channelId: "9400")
        h.engine.show(misclassifiedDM)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "9400" })?.highestPriority == .dm)
        let richAtt = NotificationAttachment(title: "리포트 요약", text: "상태 정상", titleLink: "https://example.dooray.com/report/1", colorHex: "#6a7dd0")
        let (applied, _) = h.engine.applyAttachment(notificationId: misclassifiedDM.id, channelId: misclassifiedDM.channelId, attachment: richAtt)
        #expect(applied)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "9400" })?.highestPriority == .bot)
    }

    @Test("Learned bot room identity does not hide a DM from another tenant",
          arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func learnedBotRoomIsTenantScoped(mode: DisplayMode, mapped: Bool) throws {
        var settings = SettingsSnapshot(displayMode: mode)
        settings.filterMode = .dmAndMentionOnly
        let h = makeHarness(settings: settings)
        let now = h.clock.now()
        let title = "이디자인"
        var bot = makeNotif(recId: 310, title: title, body: "Alert Monitor", deliveredDate: now, channelId: "9300")
        bot.tenantHost = "alpha.example"
        try #require(bot.priority == .bot)
        h.engine.show(bot)

        let channelId = mapped ? bot.channelId : nil
        func isDisplayed(_ notification: DoorayNotification) -> Bool {
            let effects = h.engine.show(notification)
            return mode == .banner ? presented(effects).contains(notification.id) :
                h.engine.snapshot.cards.contains { $0.messages.contains { $0.id == notification.id } }
        }

        var sameTenant = makeNotif(recId: 311, title: title, body: "다시 볼게요",
                                   deliveredDate: now.addingTimeInterval(1), channelId: channelId)
        sameTenant.tenantHost = bot.tenantHost
        var otherTenant = makeNotif(recId: 312, title: title, body: "네 맞아요",
                                    deliveredDate: now.addingTimeInterval(2), channelId: channelId)
        otherTenant.tenantHost = "beta.example"
        try #require(sameTenant.priority == .dm && otherTenant.priority == .dm)
        #expect(isDisplayed(sameTenant) == false)
        #expect(isDisplayed(otherTenant))
    }

    @Test("Different tenants' senders do not establish a shared group room",
          arguments: [false, true])
    func senderBasedRoomLearningIsTenantScoped(mapped: Bool) throws {
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.filterMode = .dmAndMentionOnly
        let h = makeHarness(settings: settings)
        let now = h.clock.now()
        let title = "이디자인"
        let channelId = mapped ? "9300" : nil
        var first = makeNotif(recId: 314, title: title, body: "김개발: 회의 시작", deliveredDate: now, channelId: channelId)
        first.tenantHost = "alpha.example"
        var second = makeNotif(recId: 315, title: title, body: "박리드: 일정 변경", deliveredDate: now.addingTimeInterval(1),
                               channelId: channelId)
        second.tenantHost = "beta.example"
        try #require(first.sender != nil && second.sender != nil && first.sender != second.sender)
        h.engine.showBatch([first, second], bypassFilter: false)

        var dm = makeNotif(recId: 316, title: title, body: "네 맞아요", deliveredDate: now.addingTimeInterval(2),
                           channelId: channelId)
        dm.tenantHost = second.tenantHost
        try #require(dm.priority == .dm)
        h.engine.show(dm)
        #expect(h.engine.snapshot.cards.flatMap(\.messages).contains { $0.id == dm.id && $0.priority == .dm })
    }

    @Test("Identical standalone text in different tenants is not a cross-room broadcast")
    func broadcastLearningIsTenantScoped() throws {
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.filterMode = .dmAndMentionOnly
        let h = makeHarness(settings: settings)
        let now = h.clock.now()
        let body = "커스텀알람"
        var first = makeNotif(recId: 317, title: "첫 대화", body: body, deliveredDate: now, channelId: "9300")
        first.tenantHost = "alpha.example"
        var second = makeNotif(recId: 318, title: "다른 대화", body: body, deliveredDate: now.addingTimeInterval(1), channelId: "9400")
        second.tenantHost = "beta.example"
        try #require(first.priority == .dm && second.priority == .dm)
        h.engine.show(first)
        h.engine.show(second)
        let displayedDMs = h.engine.snapshot.cards.flatMap(\.messages).filter { $0.priority == .dm }.map(\.id)
        #expect(Set(displayedDMs) == Set([first.id, second.id]))
    }

    @Test("A bot room title does not hide a DM from a different known channel",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func sameTitleBotRoomDoesNotHideDM(mode: DisplayMode) {
        var settings = SettingsSnapshot(displayMode: mode)
        settings.filterMode = .dmAndMentionOnly
        let h = makeHarness(settings: settings)
        let now = h.clock.now()
        let title = "이디자인"
        let bot = makeNotif(recId: 306, title: title, body: "Alert Monitor", deliveredDate: now, channelId: "9300")
        #expect(bot.priority == .bot)
        h.engine.show(bot)

        func displayedPriorities(for notification: DoorayNotification) -> [PriorityTier] {
            let effects = h.engine.show(notification)
            if mode == .banner {
                return effects.compactMap {
                    if case .showBanner(let item) = $0, item.id == notification.id { return item.priority }
                    return nil
                }
            }
            return h.engine.snapshot.cards.flatMap(\.messages)
                .filter { $0.id == notification.id }.map(\.priority)
        }

        let sameRoom = makeNotif(recId: 307, title: title, body: "알겠습니다", deliveredDate: now.addingTimeInterval(1), channelId: "9300")
        let unknownRoom = makeNotif(recId: 308, title: title, body: "다시 볼게요", deliveredDate: now.addingTimeInterval(2))
        let dm = makeNotif(recId: 309, title: title, body: "네 맞아요", deliveredDate: now.addingTimeInterval(3), channelId: "9200")
        #expect([sameRoom.priority, unknownRoom.priority, dm.priority] == [.dm, .dm, .dm])
        #expect(displayedPriorities(for: sameRoom).isEmpty)
        #expect(displayedPriorities(for: unknownRoom).isEmpty)
        #expect(displayedPriorities(for: dm) == [.dm])
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func distinctGrafanaPhotosRequestSeparatePreviews(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let channelId = "400"
        let now = h.clock.now()
        let first = makeNotif(recId: 400, title: "Monitoring", body: "Grafana: 사진을 보냈습니다.",
                              deliveredDate: now, channelId: channelId)
        let second = makeNotif(recId: 401, title: first.title, body: first.body,
                               deliveredDate: now.addingTimeInterval(30), channelId: channelId)
        for photo in [first, second] {
            try #require(photo.sender == "Grafana" && photo.priority == .bot && photo.mediaKind == .photo)
        }

        let firstEffects = h.engine.show(first)
        let secondEffects = h.engine.show(second)
        #expect(firstEffects.filter {
            if case .requestAttachmentEnrichment = $0 { return true }
            return false
        } == [.requestAttachmentEnrichment(notification: first, channelId: channelId)])
        #expect(secondEffects.filter {
            if case .requestAttachmentEnrichment = $0 { return true }
            return false
        } == [.requestAttachmentEnrichment(notification: second, channelId: channelId)])

        let visible = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.recId).sorted() == [400, 401])
    }

    @Test(arguments: ["board", "snoozed", "banner"])
    func foldedWebhookReceiptsKeepTheirOwnLateAttachments(surface: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let engine = h.engine
        let first = makeNotif(recId: 400, title: "Builds", body: "GitHub Bot: Build completed.",
                              deliveredDate: h.clock.now(), channelId: "400")
        let second = makeNotif(recId: 401, title: first.title, body: first.body,
                               deliveredDate: first.deliveredDate.addingTimeInterval(30), channelId: first.channelId)
        try #require(first.priority == .bot && second.priority == .bot)
        try #require(NotificationClassifier.shouldEnrich(first) && NotificationClassifier.shouldEnrich(second))
        let initialEffects = engine.show(first) + engine.show(second)
        let requests = initialEffects.compactMap { effect -> UUID? in
            guard case let .requestAttachmentEnrichment(item, channelId) = effect, channelId == "400" else { return nil }
            return item.id
        }
        #expect(requests == [first.id, second.id])
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.messages.map(\.repeatCount) == [2])
        if surface != "board" {
            engine.snoozeCard(cardId: card.id, duration: 60)
            if surface == "banner" {
                let id = try #require(engine.snapshot.snoozedCards.first?.id)
                engine.setDisplayMode(.banner)
                try #require(presented(engine.wakeSnoozedCard(cardId: id)) == [first.id])
            }
        }

        let firstAttachment = NotificationAttachment(title: "Build 400", text: "Passed", titleLink: nil, colorHex: nil)
        let secondAttachment = NotificationAttachment(title: "Build 401", text: "Failed", titleLink: nil, colorHex: nil)
        let updated = engine.applyAttachment(notificationId: second.id, channelId: second.channelId, attachment: secondAttachment)
        #expect(updated.applied)
        if surface == "banner" {
            #expect(presented(updated.effects).isEmpty)
            #expect(updated.effects.contains(.replaceBannerReceiptRow(first.id, with: engine.bannerNotifications)))
            #expect(engine.bannerNotifications.map(\.id) == [first.id, second.id])
        }
        #expect(engine.applyAttachment(notificationId: first.id, channelId: first.channelId, attachment: firstAttachment).applied)

        func messages() -> [DoorayNotification] {
            switch surface {
            case "snoozed": engine.snapshot.snoozedCards.flatMap(\.card.messages)
            case "banner": engine.bannerNotifications
            default: engine.snapshot.cards.flatMap(\.messages)
            }
        }
        #expect(messages().count == 2)
        #expect(messages().first(where: { $0.id == first.id })?.attachment == firstAttachment)
        #expect(messages().first(where: { $0.id == second.id })?.attachment == secondAttachment)

        engine.markChannelRead(channelId: "400", knownTitles: [], before: first.deliveredDate)
        #expect(messages().map(\.id) == [second.id])
        #expect(messages().first?.attachment == secondAttachment)
    }

    @Test(arguments: ["board", "snoozed", "banner"], ["correlated later", "server first", "read first"])
    func lateThreadSequenceRetiresOnlyItsFoldedReceipt(surface: String, order: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "400", parentRoom: "Builds", topic: "Deploy")
        let first = makeNotif(recId: 400, title: "Builds | Deploy", body: "GitHub Bot: Build completed.",
                              deliveredDate: h.clock.now(), channelId: thread.channelId)
        let second = makeNotif(recId: 401, title: first.title, body: first.body,
                               deliveredDate: first.deliveredDate.addingTimeInterval(30), channelId: thread.channelId)
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: second.title, subtitle: nil, body: second.cleanBody,
            deliveredDate: second.deliveredDate, isTest: false, channelId: thread.channelId,
            rule: MentionRule(), explicitSender: second.sender, inferSenderFromBody: false, thread: thread,
            channelLogId: "501", channelSeq: 5
        )
        try #require(first.priority == .bot && second.priority == .bot)
        try #require(reply.deliverySelection(in: [first, second], batch: [reply], within: 5, diagnose: false).index == 1)
        if order == "server first" { engine.show(reply) }
        engine.showBatch([first, second], bypassFilter: false)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.messages.reduce(0) { $0 + $1.repeatCount } == 2)
        if order != "server first" { try #require(card.messages.map(\.repeatCount) == [2]) }
        if surface != "board" {
            engine.snoozeCard(cardId: card.id, duration: 60)
            if surface == "banner" {
                let id = try #require(engine.snapshot.snoozedCards.first?.id)
                engine.setDisplayMode(.banner)
                engine.wakeSnoozedCard(cardId: id)
            }
        }
        if order == "read first" { engine.markThreadRead(channelId: thread.channelId, through: 5) }
        if order != "server first" { _ = engine.correlateReply(reply, with: second.id) }
        if order != "read first" { engine.markThreadRead(channelId: thread.channelId, through: 5) }

        let remaining: [DoorayNotification]
        switch surface {
        case "snoozed": remaining = engine.snapshot.snoozedCards.flatMap(\.card.messages)
        case "banner": remaining = engine.bannerNotifications
        default: remaining = engine.snapshot.cards.flatMap(\.messages)
        }
        #expect(remaining.map(\.id) == [first.id])
        #expect(remaining.map(\.repeatCount) == [1])
        #expect(remaining.map(\.deliveredDate) == [first.deliveredDate])
        #expect(engine.snapshot.dailyHandledCount == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func summariesFollowResolvedBotReceipts(snoozed: Bool, sameAttachment: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let engine = h.engine
        let body = "GitHub Bot: Build completed. " + String(repeating: "Review the generated report. ", count: 5)
        let first = makeNotif(recId: 400, title: "Builds", body: body, deliveredDate: h.clock.now(), channelId: "400")
        let second = makeNotif(recId: 401, title: first.title, body: first.body,
                               deliveredDate: first.deliveredDate.addingTimeInterval(30), channelId: first.channelId)
        let effects = engine.showBatch([first, second], bypassFilter: false)
        let request = try #require(effects.compactMap { effect -> (ChannelCard, String)? in
            if case let .requestCardSummary(card, fingerprint) = effect { return (card, fingerprint) }
            return nil
        }.first)
        let (card, fingerprint) = request
        try #require(card.messages.map(\.repeatCount) == [2])
        if snoozed { engine.snoozeCard(cardId: card.id, duration: 60) }

        let firstAttachment = NotificationAttachment(title: "Server report", text: "Passed", titleLink: nil, colorHex: nil)
        let secondAttachment = sameAttachment ? firstAttachment
            : NotificationAttachment(title: "Server report", text: "Failed", titleLink: nil, colorHex: nil)
        // Complete the anchor first to cover reidentifying the remainder.
        let firstResult = engine.applyAttachment(notificationId: first.id, channelId: first.channelId, attachment: firstAttachment)
        #expect(firstResult.applied)
        if !snoozed { #expect(firstResult.effects.contains(.cancelCardSummary(cardId: card.id))) }
        let secondResult = engine.applyAttachment(notificationId: second.id, channelId: second.channelId, attachment: secondAttachment)
        #expect(secondResult.applied)
        let finalEffects: [BoardEffect]
        if snoozed {
            let entry = try #require(engine.snapshot.snoozedCards.first)
            #expect(entry.wakeAt == h.clock.now().addingTimeInterval(60))
            finalEffects = engine.wakeSnoozedCard(cardId: entry.id)
        } else {
            finalEffects = secondResult.effects
        }
        let revised = try #require(finalEffects.compactMap { effect -> ChannelCard? in
            if case let .requestCardSummary(card, key) = effect, key != fingerprint { return card }
            return nil
        }.first)
        #expect(revised.messages.map(\.repeatCount) == (sameAttachment ? [2] : [1, 1]))
        #expect(revised.messages.map(\.attachment?.text) == (sameAttachment ? ["Passed"] : ["Failed", "Passed"]))
        engine.applyCardSummary(cardId: card.id, fingerprint: fingerprint, summary: "Old report")
        #expect(engine.snapshot.cards.first?.summaryText == nil)
    }

    @Test func lateWebhookAttachmentUpdatesOnlyABoundedRetainedReceipt() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let burst = (0...256).map { index in
            makeNotif(recId: Int64(index + 1), title: "Builds", body: "GitHub Bot: Build completed.",
                      deliveredDate: now.addingTimeInterval(Double(index)), channelId: "400")
        }
        engine.showBatch(burst, bypassFilter: false)
        engine.showBatch((1...10).map { index in
            makeNotif(recId: Int64(index + 300), title: "Builds", body: "Alex: Deployment step \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index + 270)), channelId: "400")
        }, bypassFilter: false)
        let before = try #require(engine.snapshot.cards.first)
        try #require(before.retainedMessages.last?.repeatCount == 256 && before.overflowMessageCount == 3)
        let dropped = burst[0]
        let kept = burst[1]
        try #require(engine.snapshot.recentNotifications.allSatisfy { $0.id != kept.id })
        let attachment = NotificationAttachment(title: "Server report", text: "Failed", titleLink: nil, colorHex: nil)
        #expect(!engine.applyAttachment(notificationId: dropped.id, channelId: "400", attachment: attachment).applied)
        #expect(engine.applyAttachment(notificationId: kept.id, channelId: "400", attachment: attachment).applied)
        let updated = try #require(engine.snapshot.cards.first)
        #expect(updated.overflowMessageCount == 4)
        #expect(updated.retainedMessages.last?.id == kept.id)
        #expect(updated.retainedMessages.last?.attachment == attachment)
        #expect(updated.retainedMessages.dropLast().last?.repeatCount == 255)
        engine.markChannelRead(channelId: "400", knownTitles: [], before: kept.deliveredDate)
        #expect(engine.snapshot.cards.first?.retainedMessages.last?.repeatCount == 255)
        #expect(engine.snapshot.dailyHandledCount == 1)
    }

    @Test(arguments: [true, false])
    func globalReadCutoffKeepsOnlyNewerBotReceipt(folded: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let cutoff = h.clock.now()
        let old = makeNotif(recId: 400, title: "Grafana Alerts", body: "Grafana: [FIRING:1] High CPU Usage on api-node-01",
                            deliveredDate: cutoff, channelId: "400")
        let newerBody = folded ? old.body : "Grafana: [FIRING:1] High memory usage on api-node-01"
        let newer = makeNotif(recId: 401, title: old.title, body: newerBody,
                              deliveredDate: cutoff.addingTimeInterval(30), channelId: old.channelId)
        h.engine.show(old)
        h.engine.show(newer)
        let before = try #require(h.engine.snapshot.cards.first?.messages)
        try #require(before.map(\.repeatCount) == (folded ? [2] : [1, 1]))

        h.engine.markAllRead(before: cutoff)

        let after = try #require(h.engine.snapshot.cards.first?.messages)
        #expect(after.map(\.deliveredDate) == [newer.deliveredDate])
        #expect(after.map(\.repeatCount) == [1])
        h.engine.markAllRead(before: newer.deliveredDate)
        #expect(h.engine.snapshot.cards.isEmpty)
    }

    @Test(arguments: ["dismiss", "clear", "open", "snooze"], [false, true])
    func wokenFoldedBannerRemovalRetiresItsBoardCopies(action: String, partialRead: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let (older, newer) = try snoozeFoldedBotBurst(engine, now: h.clock.now())
        let snoozedID = try #require(engine.snapshot.snoozedCards.first?.id)
        engine.setDisplayMode(.banner)
        if partialRead { engine.markChannelRead(channelId: "400", knownTitles: [], before: older.deliveredDate) }
        let wake = engine.wakeSnoozedCard(cardId: snoozedID)
        try #require(presented(wake) == [older.id])
        try #require(engine.bannerNotifications.map(\.repeatCount) == [partialRead ? 1 : 2])

        switch action {
        case "dismiss": engine.dismissBanner(notificationId: older.id)
        case "clear": engine.dismissVisible()
        case "open": engine.bannerActivationDidSucceed(notificationId: older.id)
        default: engine.snoozeCard(cardId: older.id, duration: 60)
        }

        engine.setDisplayMode(.dedicatedBoard)
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.visibleCount == 0)
        let snoozed = engine.snapshot.snoozedCards.flatMap(\.card.messages)
        #expect(snoozed.map(\.repeatCount) == (action == "snooze" ? [partialRead ? 1 : 2] : []))
        #expect(engine.snapshot.dailyHandledCount == (action == "snooze" ? (partialRead ? 1 : 0) : 2))
        if action != "snooze" {
            engine.show(newer)
            #expect(engine.snapshot.cards.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func partialReadOnWokenFoldedBannerPreservesOnlyUnreadReceipt(stackHidden: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let (older, newer) = try snoozeFoldedBotBurst(engine, now: h.clock.now())
        let snoozedID = try #require(engine.snapshot.snoozedCards.first?.id)
        engine.setDisplayMode(.banner)
        let wake = engine.wakeSnoozedCard(cardId: snoozedID)
        try #require(presented(wake) == [older.id])
        try #require(engine.bannerNotifications.map(\.repeatCount) == [2])
        #expect(engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id) == [newer.id, older.id])
        #expect(engine.recentHistory(presentedBanners: engine.bannerNotifications)
            .filter(\.isCurrentlyVisible).map(\.id) == [newer.id, older.id])
        #expect(engine.nextDisappearedReplayCandidate() == nil)
        if stackHidden { engine.setBannerStackHidden(true) }

        let effects = engine.markAllRead(before: older.deliveredDate)
        let remaining = try #require(engine.bannerNotifications.first)
        #expect(remaining.id == older.id)
        #expect(remaining.repeatCount == 1)
        #expect(remaining.deliveredDate == newer.deliveredDate)
        #expect(presented(effects).isEmpty)
        #expect(effects.contains(.updateBanner(remaining)) == !stackHidden)
        #expect(!effects.contains(.dismissBanner(older.id)))
        #expect(engine.snapshot.isBannerStackHidden == stackHidden)
        #expect(engine.snapshot.dailyHandledCount == 1)
        #expect(engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id) == [newer.id])
        #expect(engine.recentHistory(presentedBanners: engine.bannerNotifications)
            .filter(\.isCurrentlyVisible).map(\.id) == [newer.id])
        #expect(engine.nextDisappearedReplayCandidate()?.id == older.id)
        if stackHidden {
            #expect(engine.setBannerStackHidden(false) == [.showBanner(remaining)])
        }

        engine.setDisplayMode(.dedicatedBoard)
        #expect(engine.snapshot.cards.flatMap(\.messages) == [remaining])
        #expect(engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id) == [newer.id])
        engine.show(older)
        #expect(engine.snapshot.cards.flatMap(\.messages) == [remaining])
        engine.markAllRead(before: newer.deliveredDate)
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.snapshot.dailyHandledCount == 2)
        #expect(engine.snapshot.recentNotifications.map(\.id) == [newer.id, older.id])
    }

    @Test func openingRecentFoldedReceiptDismissesItsWokenBanner() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let (older, newer) = try snoozeFoldedBotBurst(engine, now: h.clock.now())
        let snoozedID = try #require(engine.snapshot.snoozedCards.first?.id)
        engine.setDisplayMode(.banner)
        try #require(presented(engine.wakeSnoozedCard(cardId: snoozedID)) == [older.id])

        let activation = engine.activateNotification(notificationId: newer.id)
        let openedBannerIDs = activation.compactMap { effect in
            if case let .executeBannerActivation(_, id) = effect { return id }
            return nil
        }
        #expect(openedBannerIDs == [older.id])
        for id in openedBannerIDs { engine.bannerActivationDidSucceed(notificationId: id) }
        engine.setDisplayMode(.dedicatedBoard)
        #expect(engine.snapshot.cards.isEmpty)
        #expect(engine.snapshot.dailyHandledCount == 2)
    }

    @Test(arguments: [false, true])
    func replayOfReadFoldedAnchorDoesNotReplaceUnreadReceipt(switchBackBeforeReplay: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let (older, newer) = try snoozeFoldedBotBurst(engine, now: h.clock.now())
        let snoozedID = try #require(engine.snapshot.snoozedCards.first?.id)
        engine.setDisplayMode(.banner)
        engine.markAllRead(before: older.deliveredDate)
        try #require(presented(engine.wakeSnoozedCard(cardId: snoozedID)) == [older.id])
        if switchBackBeforeReplay { engine.setDisplayMode(.dedicatedBoard) }

        engine.replayNotification(id: older.id)

        if !switchBackBeforeReplay {
            #expect(engine.bannerNotifications.map(\.repeatCount) == [2])
            #expect(engine.bannerNotifications.map(\.deliveredDate) == [newer.deliveredDate])
            engine.setDisplayMode(.dedicatedBoard)
        }
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount) == [2])
        engine.markAllRead(before: older.deliveredDate)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount) == [1])
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.deliveredDate) == [newer.deliveredDate])
    }

    @Test(arguments: [false, true])
    func switchBackAfterTimedFoldedBannerWakeDoesNotDuplicateReceipts(readAll: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let (older, newer) = try snoozeFoldedBotBurst(engine, now: h.clock.now())
        engine.setDisplayMode(.banner)
        h.clock.advance(by: 60)
        try #require(presented(engine.wakeDueSnoozedCards()) == [older.id])
        let banner = try #require(engine.bannerNotifications.first)
        try #require(banner.repeatCount == 2)
        if readAll {
            let effects = engine.markChannelRead(channelId: "400", knownTitles: [])
            #expect(effects.contains(.dismissBanner(older.id)))
        }

        engine.setDisplayMode(.dedicatedBoard)
        #expect(engine.snapshot.cards.flatMap(\.messages) == (readAll ? [] : [banner]))
        #expect(engine.snapshot.dailyHandledCount == (readAll ? 2 : 0))
        #expect(engine.snapshot.recentNotifications.map(\.id) == [newer.id, older.id])
    }

    private func snoozeFoldedBotBurst(_ engine: BoardEngine, now: Date) throws -> (DoorayNotification, DoorayNotification) {
        let older = makeNotif(recId: 400, title: "Grafana Alerts", body: "Grafana: [FIRING:1] High CPU Usage on api-node-01",
                              deliveredDate: now.addingTimeInterval(-30), channelId: "400")
        let newer = makeNotif(recId: 401, title: older.title, body: older.body, deliveredDate: now, channelId: older.channelId)
        engine.show(older)
        engine.show(newer)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.messages.map(\.repeatCount) == [2])
        engine.snoozeCard(cardId: card.id, duration: 60)
        return (older, newer)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func recentReplayOfFoldedReceiptWakesExactlyOnce(mode: DisplayMode, resnooze: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let (older, newer) = try snoozeFoldedBotBurst(engine, now: h.clock.now())
        engine.setDisplayMode(mode)
        let original = try #require(engine.snapshot.snoozedCards.first)
        func visible() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }

        engine.replayNotification(id: newer.id)
        #expect(visible().map(\.id) == [newer.id])
        #expect(engine.snapshot.snoozedCards == [original])
        if resnooze {
            let visibleID = mode == .banner ? newer.id : try #require(engine.snapshot.cards.first?.id)
            engine.snoozeCard(cardId: visibleID, duration: 120)
            #expect(visible().isEmpty)
            #expect(engine.snapshot.snoozedCards.map(\.wakeAt) == [h.clock.now().addingTimeInterval(120)])
        }

        let pending = try #require(engine.snapshot.snoozedCards.first)
        engine.wakeSnoozedCard(cardId: pending.id)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        var receipts: [UUID] = []
        for row in visible() {
            row.forEachReceipt { receipts.append($0.id) }
        }
        #expect(receipts.count == 2)
        #expect(Set(receipts) == [older.id, newer.id])
        #expect(visible().map(\.repeatCount) == [2])
    }

    @Test("Replay and redelivery do not inflate a visible bot burst", arguments: [true, false])
    func foldedBotAlertIsNotCountedAgain(replay: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let now = h.clock.now()
        let alerts = (0..<3).map { i -> DoorayNotification in
            let recID = Int64(400 + i)
            let date = now.addingTimeInterval(TimeInterval(i * 30))
            return makeNotif(
                recId: recID, title: "Grafana Alerts",
                body: "Grafana: [FIRING:1] High CPU Usage on api-node-01",
                deliveredDate: date, channelId: "400"
            )
        }
        for alert in [alerts[0], alerts[2], alerts[1]] { h.engine.show(alert) }
        let messages = try #require(h.engine.snapshot.cards.first?.messages)
        try #require(messages.map(\.repeatCount) == [3])
        try #require(h.engine.snapshot.recentNotifications.map(\.recId) == [402, 401, 400])

        if replay {
            #expect(h.engine.recentHistory().filter { !$0.isCurrentlyVisible }.map(\.id) == [])
            #expect(h.engine.nextDisappearedReplayCandidate()?.recId == nil)
        }

        var counts: [Int] = []
        for index in 0..<2 {
            if replay {
                if index == 0 {
                    h.engine.replayLatest()
                } else {
                    h.engine.replayNotification(id: alerts[1].id)
                }
            } else {
                h.engine.show(alerts[1])
            }
            let folded = try #require(h.engine.snapshot.cards.first?.messages.first)
            #expect(folded.deliveredDate == alerts[2].deliveredDate)
            counts.append(folded.repeatCount)
        }
        #expect(counts == [3, 3])
    }

    @Test("Repeated replayLatest cycles disappeared alerts, supports banner cursor, fallback candidates, read-skipped capture, and selective replay")
    func repeatedReplayAndRecentHistory() {
        // 1. Dedicated board: Room A (A1), Room B (B1, B2), Room C (C1)
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, autoExpireOption: .minutes30))
        let t0 = h.clock.now()
        let a1 = makeNotif(recId: 1, title: "방 A", body: "김개발: A1", deliveredDate: t0, channelId: "chA")
        let b1 = makeNotif(recId: 2, title: "방 B", body: "김개발: B1", deliveredDate: t0.addingTimeInterval(10), channelId: "chB")
        let b2 = makeNotif(recId: 3, title: "방 B", body: "박리드: B2", deliveredDate: t0.addingTimeInterval(20), channelId: "chB")
        let c1 = makeNotif(recId: 4, title: "방 C", body: "이디자인", deliveredDate: t0.addingTimeInterval(30), channelId: "chC")
        h.engine.showBatch([a1, b1, b2, c1], bypassFilter: false)
        h.engine.markAllRead(includeTest: false)
        #expect(h.engine.snapshot.cards.isEmpty)

        // Call 1 -> C1 (Room C)
        h.engine.replayLatest()
        #expect(h.engine.snapshot.cards.map(\.channelId) == ["chC"])

        // Call 2 -> B2 (disappeared Room B prioritized before older B1)
        h.engine.replayLatest()
        #expect(Set(h.engine.snapshot.cards.compactMap(\.channelId)) == ["chC", "chB"])
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "chB" })?.messages.map(\.id) == [b2.id])

        // Call 3 -> A1 (disappeared Room A prioritized before already-visible Room B's older B1)
        h.engine.replayLatest()
        #expect(Set(h.engine.snapshot.cards.compactMap(\.channelId)) == ["chC", "chB", "chA"])

        // Call 4 -> B1 (disappeared older message in already-visible Room B)
        h.engine.replayLatest()
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "chB" })?.messages.map(\.id) == [b2.id, b1.id])

        // Call 5 -> all visible; safely replays latest without duplicating messages
        h.engine.replayLatest()
        #expect(h.engine.snapshot.cards.count == 3)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "chC" })?.messages.count == 1)
        #expect(h.engine.snapshot.recentNotifications.first?.id == c1.id)

        // 2. Banner mode cursor steps sequentially through [C1, B1, A1] and resets on new arrival
        let hb = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let ba = makeNotif(recId: 11, title: "배너 A", body: "김개발: 1", deliveredDate: t0, channelId: "bA")
        let bb = makeNotif(recId: 12, title: "배너 B", body: "김개발: 2", deliveredDate: t0.addingTimeInterval(1), channelId: "bB")
        let bc = makeNotif(recId: 13, title: "배너 C", body: "김개발: 3", deliveredDate: t0.addingTimeInterval(2), channelId: "bC")
        hb.engine.showBatch([ba, bb, bc], bypassFilter: false)
        hb.engine.dismissVisible()

        let r1 = hb.engine.replayLatest()
        #expect(r1.contains(.showBanner(bc)))
        hb.engine.dismissVisible()

        let r2 = hb.engine.replayLatest()
        #expect(r2.contains(.showBanner(bb)))
        hb.engine.dismissVisible()

        let r3 = hb.engine.replayLatest()
        #expect(r3.contains(.showBanner(ba)))
        hb.engine.dismissVisible()

        let bd = makeNotif(recId: 14, title: "배너 D", body: "김개발: 4", deliveredDate: t0.addingTimeInterval(3), channelId: "bD")
        hb.engine.show(bd)
        hb.engine.dismissVisible()
        let r4 = hb.engine.replayLatest()
        #expect(r4.contains(.showBanner(bd)))

        // 3. Cold-start fallback candidates step sequentially and deduplicate
        let hCold = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let n1 = makeNotif(recId: 21, title: "콜드 1", body: "김개발: 1", deliveredDate: t0, channelId: "c1")
        let n2 = makeNotif(recId: 22, title: "콜드 2", body: "김개발: 2", deliveredDate: t0.addingTimeInterval(1), channelId: "c2")
        let n3 = makeNotif(recId: 23, title: "콜드 3", body: "김개발: 3", deliveredDate: t0.addingTimeInterval(2), channelId: "c3")
        hCold.engine.replayLatest(fallbackCandidates: [n3, n2, n1])
        #expect(hCold.engine.snapshot.cards.map(\.channelId) == ["c3"])
        hCold.engine.replayLatest(fallbackCandidates: [n3, n2, n1])
        #expect(Set(hCold.engine.snapshot.cards.compactMap(\.channelId)) == ["c3", "c2"])
        hCold.engine.replayLatest(fallbackCandidates: [n3, n2, n1])
        #expect(Set(hCold.engine.snapshot.cards.compactMap(\.channelId)) == ["c3", "c2", "c1"])

        // 4. Delayed alert skipped by isAlreadyRead is still captured in recentNotifications, whereas muted rooms are excluded
        let readSyncStub = StubReadSyncWatcher()
        readSyncStub.alreadyReadHandler = { chId, _, _ in chId == "skip-ch" }
        let hReadSkip = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, hiddenChannelTitles: ["숨긴방"]),
            readSyncWatcher: readSyncStub
        )
        let skippedRead = makeNotif(recId: 31, title: "스킵된방", body: "박리드: 놓친 메시지", deliveredDate: t0, channelId: "skip-ch")
        let mutedNotif = makeNotif(recId: 32, title: "숨긴방", body: "박리드: 숨김", deliveredDate: t0.addingTimeInterval(1), channelId: "mute-ch")
        hReadSkip.engine.showBatch([skippedRead, mutedNotif], bypassFilter: false)
        #expect(hReadSkip.engine.snapshot.cards.isEmpty)
        #expect(hReadSkip.engine.snapshot.recentNotifications.map(\.id) == [skippedRead.id])
        hReadSkip.engine.replayLatest()
        #expect(hReadSkip.engine.snapshot.cards.first?.channelId == "skip-ch")

        // hideChannel purges from recentNotifications
        hReadSkip.engine.hideChannel(title: "스킵된방")
        #expect(hReadSkip.engine.snapshot.recentNotifications.isEmpty)

        // 5. replayNotification(id:) preserves attachment/mention, unhides board, and resists immediate auto-expire
        let hSel = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"], autoExpireOption: .minutes30, isBoardHidden: true))
        let oldDelivered = hSel.clock.now().addingTimeInterval(-3600)
        let att = NotificationAttachment(title: "이슈 #1", text: "@김개발 확인", titleLink: "https://example.dooray.com/1", colorHex: "#6a7dd0")
        let botOld = makeNotif(recId: 41, title: "Dooray! News", body: "Comment", deliveredDate: oldDelivered, channelId: "8888")
        hSel.engine.show(botOld)
        _ = hSel.engine.applyAttachment(notificationId: botOld.id, channelId: botOld.channelId, attachment: att)
        hSel.engine.markChannelRead(channelId: "8888", knownTitles: [])
        #expect(hSel.engine.snapshot.cards.isEmpty)

        hSel.engine.replayNotification(id: botOld.id)
        #expect(!hSel.engine.snapshot.isBoardHidden)
        #expect(hSel.engine.snapshot.cards.first?.highestPriority == .mention)
        #expect(hSel.engine.snapshot.cards.first?.messages.first?.attachment == att)
        hSel.engine.pruneExpiredNotifications()
        #expect(hSel.engine.snapshot.cards.count == 1)

        // 6. replayAllDisappeared restores up to maxCount disappeared rooms at once, and critical memory pressure trims to 5
        let hAll = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        for i in 1...7 {
            let item = makeNotif(recId: Int64(100 + i), title: "방-\(i)", body: "김개발: \(i)", deliveredDate: t0.addingTimeInterval(Double(i)), channelId: "all-\(i)")
            hAll.engine.show(item)
        }
        hAll.engine.markAllRead(includeTest: false)
        #expect(hAll.engine.snapshot.cards.isEmpty)
        hAll.engine.replayAllDisappeared(maxCount: 5)
        #expect(hAll.engine.snapshot.cards.count == 5)
        hAll.engine.purgeCachesOnMemoryPressure(critical: true)
        #expect(hAll.engine.snapshot.recentNotifications.count == 5)
    }

    private final class ScheduledEffects: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [BoardEffect] = []
        func append(_ effects: [BoardEffect]) { lock.withLock { stored += effects } }
        var elements: [BoardEffect] { lock.withLock { stored } }
    }

    private func summaryRequests(_ effects: [BoardEffect]) -> [(cardId: UUID, fingerprint: String)] {
        effects.compactMap { if case .requestCardSummary(let card, let fingerprint) = $0 { (card.id, fingerprint) } else { nil } }
    }

    @Test("A summary that timed out is requested once more after a minute, then given up until the card changes")
    func timedOutSummaryIsRetriedOnce() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let scheduled = ScheduledEffects()
        h.engine.onScheduledEffects = { scheduled.append($0) }
        func arrive(_ recId: Int64, _ title: String) -> [BoardEffect] {
            h.engine.show(makeNotif(recId: recId, title: title, body: String(repeating: "긴 업무 보고 내용입니다. ", count: 12),
                                    deliveredDate: h.clock.now(), channelId: title))
        }
        func fail(_ request: (cardId: UUID, fingerprint: String), timedOut: Bool) {
            h.engine.applyCardSummary(cardId: request.cardId, fingerprint: request.fingerprint, summary: nil,
                                      isTransientFailure: false, timedOut: timedOut)
        }

        let first = try #require(summaryRequests(arrive(1, "방A")).first)
        fail(first, timedOut: true)
        h.scheduler.advance(by: 30)
        // A second card times out later, so it is due later too.
        let second = try #require(summaryRequests(arrive(2, "방B")).first)
        #expect(second.cardId != first.cardId)
        fail(second, timedOut: true)
        // Unrelated arrivals must not bring the retry forward.
        #expect(summaryRequests(h.engine.show(makeNotif(recId: 3, title: "방C", body: "짧은 인사", deliveredDate: h.clock.now(), channelId: "방C"))).isEmpty)
        #expect(scheduled.elements.isEmpty)

        h.scheduler.advance(by: 30)
        #expect(summaryRequests(scheduled.elements).map(\.fingerprint) == [first.fingerprint])
        h.scheduler.advance(by: 30)
        #expect(summaryRequests(scheduled.elements).map(\.fingerprint) == [first.fingerprint, second.fingerprint])

        fail(first, timedOut: true)
        fail(second, timedOut: false)
        h.scheduler.advance(by: 600)
        #expect(summaryRequests(scheduled.elements).count == 2)
        #expect(summaryRequests(arrive(4, "방A")).count == 1, "new content starts over")
    }

    @Test("A retry that falls due while the board is hidden waits for it to be shown")
    func timedOutSummaryRetryWaitsForVisibleBoard() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let scheduled = ScheduledEffects()
        h.engine.onScheduledEffects = { scheduled.append($0) }
        let request = try #require(summaryRequests(h.engine.show(makeNotif(
            recId: 1, title: "방A", body: String(repeating: "긴 업무 보고 내용입니다. ", count: 12), deliveredDate: h.clock.now(), channelId: "방A"
        ))).first)
        h.engine.applyCardSummary(cardId: request.cardId, fingerprint: request.fingerprint, summary: nil, isTransientFailure: false, timedOut: true)
        h.engine.setBoardHidden(true)
        h.scheduler.advance(by: 120)
        #expect(scheduled.elements.isEmpty)
        #expect(summaryRequests(h.engine.setBoardHidden(false)).map(\.fingerprint) == [request.fingerprint])
    }

    @Test("Step 1: attachment.title invalidates summary fingerprint, unhide triggers summary, failure backs off, and activateCard merge renders")
    func step1SummaryAndStateInvariants() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 1. Fingerprint changes when title-only attachment is added
        let baseMsg = makeNotif(recId: 501, title: "Dooray! News", body: String(repeating: "가", count: 130), deliveredDate: now, channelId: "fp-ch")
        let cardWithoutAtt = ChannelCard(channelId: "fp-ch", title: "Dooray! News", messages: [baseMsg])
        var msgWithTitleAtt = baseMsg
        msgWithTitleAtt.attachment = NotificationAttachment(title: "업무 제목 #1", text: nil, titleLink: nil, colorHex: nil)
        let cardWithTitleAtt = ChannelCard(channelId: "fp-ch", title: "Dooray! News", messages: [msgWithTitleAtt])
        #expect(CardSummaryPolicy.fingerprint(for: cardWithoutAtt) != CardSummaryPolicy.fingerprint(for: cardWithTitleAtt))

        // 2. Hidden board suppresses summary request until setBoardHidden(false)
        let hHidden = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, isBoardHidden: true, enableOnDeviceSummary: true))
        let hiddenEffects = hHidden.engine.showBatch([baseMsg], bypassFilter: false)
        #expect(!hiddenEffects.contains(where: { if case .requestCardSummary = $0 { return true }; return false }))
        let unhideEffects = hHidden.engine.setBoardHidden(false)
        #expect(unhideEffects.contains(where: { if case .requestCardSummary = $0 { return true }; return false }))

        // 3. Failed summary backs off instead of retrying on every unrelated arrival
        if case .requestCardSummary(let card, let fp) = unhideEffects.first(where: { if case .requestCardSummary = $0 { return true }; return false }) {
            _ = hHidden.engine.applyCardSummary(cardId: card.id, fingerprint: fp, summary: nil)
        }
        let unrelated = makeNotif(recId: 502, title: "이디자인", body: "짧은 인사", deliveredDate: now.addingTimeInterval(1), channelId: "other-ch")
        let nextEffects = hHidden.engine.show(unrelated)
        #expect(!nextEffects.contains(where: { if case .requestCardSummary = $0 { return true }; return false }))

        // 4. activateCard merging backfilled nil-channelId card emits .renderBoard
        let readSync = StubReadSyncWatcher()
        let hMerge = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard), readSyncWatcher: readSync)
        let c1 = makeNotif(recId: 510, title: "머지 테스트방", body: "김개발: 첫 메시지", deliveredDate: now, channelId: "7001")
        let c2 = makeNotif(recId: 511, title: "머지 테스트방 (별칭)", body: "박리드: 둘째 메시지", deliveredDate: now.addingTimeInterval(1), channelId: nil)
        hMerge.engine.showBatch([c1, c2], bypassFilter: false)
        #expect(hMerge.engine.snapshot.cards.count == 2)
        let unmappedId = hMerge.engine.snapshot.cards.first(where: { $0.channelId == nil })!.id
        readSync.titleToChannelId["머지 테스트방 (별칭)"] = "7001"
        let actEffects = hMerge.engine.activateCard(cardId: unmappedId, optionPressed: false)
        #expect(hMerge.engine.snapshot.cards.count == 1)
        #expect(actEffects.contains(where: { if case .renderBoard = $0 { return true }; return false }))

        // 5. hideChannel uses ChannelTitleMatcher across multi-tenant prefix
        let hMute = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let tenantRoom = makeNotif(recId: 520, title: "[CORP] 공지방", body: "김개발: 공지", deliveredDate: now, channelId: "8001")
        hMute.engine.show(tenantRoom)
        #expect(hMute.engine.snapshot.cards.count == 1)
        hMute.engine.hideChannel(title: "공지방")
        #expect(hMute.engine.snapshot.cards.isEmpty)

        // 6. Cross-room broadcast custom webhook downgrades first card from .dm -> .bot and learns non-DM
        let hBroadcast = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let hook1 = makeNotif(recId: 530, title: "일반채널A", body: "커스텀알람", deliveredDate: now, channelId: "9101")
        _ = hBroadcast.engine.show(hook1)
        #expect(hBroadcast.engine.snapshot.cards.first?.highestPriority == .dm)

        let hook2 = makeNotif(recId: 531, title: "일반채널B", body: "커스텀알람", deliveredDate: now.addingTimeInterval(2), channelId: "9102")
        let broadcastEffects = hBroadcast.engine.show(hook2)
        #expect(hBroadcast.engine.snapshot.cards.count == 2)
        #expect(hBroadcast.engine.snapshot.cards.allSatisfy { $0.highestPriority == .bot })
        #expect(broadcastEffects.contains(where: {
            if case .requestAttachmentEnrichment(let n, _) = $0 { return n.id == hook1.id }
            return false
        }))
        // Learned non-DM ensures follow-up message in 일반채널A without sender stays .group (not .dm)
        let followUp = makeNotif(recId: 532, title: "일반채널A", body: "다들 확인 부탁", deliveredDate: now.addingTimeInterval(10), channelId: "9101")
        _ = hBroadcast.engine.show(followUp)
        let cardA = hBroadcast.engine.snapshot.cards.first { $0.channelId == "9101" }
        #expect(cardA?.highestPriority == .group)
    }

    private enum ReadSuppressionStage: Sendable, CaseIterable {
        case live, pausedArrival, catchUp
    }

    @Test(arguments: DisplayMode.allCases, ReadSuppressionStage.allCases)
    private func tenantReadCutoffLeavesUnverifiedAlerts(
        displayMode: DisplayMode, stage: ReadSuppressionStage
    ) {
        let resolver = StubDeepLinkResolver(apiHost: "beta.example")
        let watcher = StubReadSyncWatcher()
        watcher.ownsTitleMappingCache = true
        watcher.titleToChannelId = ["Shared title": "201"]
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: displayMode, isPaused: stage != .live),
            deepLinkResolver: resolver, readSyncWatcher: watcher
        )
        let now = h.clock.now()
        var unverified = makeNotif(recId: 1, title: "Shared title", body: "Prior message", deliveredDate: now)
        unverified.hasUnverifiedTenantOrigin = true
        var verified = makeNotif(recId: 2, title: "Shared title", body: "Current message", deliveredDate: now)
        verified.tenantHost = resolver.apiHost
        let suppress: (String?, String, Date) -> Bool = { channelId, title, date in
            (channelId == "201" || title == "Shared title") && date <= now
        }

        if stage != .catchUp { watcher.alreadyReadHandler = suppress }
        h.engine.showBatch([unverified, verified], bypassFilter: false)

        if stage != .live {
            #expect(h.engine.snapshot.pausedArrivalCount == (stage == .catchUp ? 2 : 1))
            watcher.alreadyReadHandler = suppress
            h.store.update { $0.isPaused = false }
            h.engine.openPausedArrivals()
        }

        let rows = h.engine.recentHistory()
        #expect(rows.first { $0.id == unverified.id }?.isCurrentlyVisible == true)
        #expect(rows.first { $0.id == verified.id }?.isCurrentlyVisible == false)

        h.engine.markAllRead(includeTest: true)
        #expect(h.engine.recentHistory().first { $0.id == unverified.id }?.isCurrentlyVisible == false)
    }

    @Test(arguments: DisplayMode.allCases, [false, true])
    func replayedUnverifiedHistoryDoesNotTeachBotClassification(displayMode: DisplayMode, activeTenant: Bool) throws {
        let resolver = StubDeepLinkResolver(apiHost: "beta.example")
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: displayMode, filterMode: .humanOnly),
            deepLinkResolver: resolver
        )
        let body = "커스텀알람"
        var historical = makeNotif(recId: 1, title: "Archived room", body: body, deliveredDate: h.clock.now())
        historical.hasUnverifiedTenantOrigin = true
        h.engine.replayNotification(id: historical.id, fallbackCandidates: [historical])

        var fresh = makeNotif(recId: 2, title: "Current room", body: body,
                              deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "42")
        fresh.tenantHost = activeTenant ? resolver.apiHost : nil
        h.engine.show(fresh, bypassFilter: false)

        let menu = h.engine.recentHistory(fallbackCandidates: [historical])
        let liveRow = try #require(menu.first { $0.id == fresh.id })
        #expect(liveRow.priority == .dm)
        #expect(liveRow.isCurrentlyVisible)
    }

    @Test func summaryAcknowledgmentIgnoresHeartPresentationSelectors() {
        #expect(CardSummaryPolicy.isTrivialAcknowledgment("❤"))
        #expect(CardSummaryPolicy.isTrivialAcknowledgment("❤\u{FE0E}"))
        #expect(CardSummaryPolicy.isTrivialAcknowledgment("❤️"))
        #expect(!CardSummaryPolicy.isTrivialAcknowledgment("❤️ Release blocked"))
    }

    @Test("Step 2: ack-noise filter, summary links, cancelCardSummary, and P1 daily digest metric")
    func step2SummaryTriageCancelAndDigest() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. Ack-only messages (확인, 넵, 👍) do not trigger AI summary on 3 short ack messages
        let ack1 = makeNotif(recId: 601, title: "팀방", body: "김개발: 확인", deliveredDate: now, channelId: "ack-ch")
        let ack2 = makeNotif(recId: 602, title: "팀방", body: "박리드: 넵", deliveredDate: now.addingTimeInterval(1), channelId: "ack-ch")
        let ack3 = makeNotif(recId: 603, title: "팀방", body: "이디자인: 👍", deliveredDate: now.addingTimeInterval(2), channelId: "ack-ch")
        let ackCard = ChannelCard(channelId: "ack-ch", title: "팀방", messages: [ack3, ack2, ack1])
        #expect(CardSummaryPolicy.isTrivialAcknowledgment("확인"))
        #expect(CardSummaryPolicy.isTrivialAcknowledgment("👍"))
        #expect(!CardSummaryPolicy.shouldSummarize(ackCard))

        // 2. Markdown image markup is not prose; a URL in the summary is.
        let sanitized = CardSummaryPolicy.sanitizeSummary("배포 완료 ![img](https://example.dooray.com/a.png) 상세 https://example.dooray.com/task/99 확인")
        #expect(sanitized == "배포 완료 상세 https://example.dooray.com/task/99 확인")
        let address = "https://localhost"
        #expect(CardSummaryPolicy.sanitizeActionTag(address) == String(address.prefix(14)))

        // 3. Dismissing or snoozing card with active/in-flight summary emits .cancelCardSummary(cardId:)
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let longText = String(repeating: "가", count: 130)
        let m1 = makeNotif(recId: 610, title: "요약방1", body: "김개발: \(longText)", deliveredDate: now, channelId: "sum-c1")
        let m2 = makeNotif(recId: 611, title: "김개발", body: "DM 메시지", deliveredDate: now.addingTimeInterval(1), channelId: "dm-c2", rule: MentionRule())
        _ = h.engine.showBatch([m1, m2], bypassFilter: false)
        let sumCard = h.engine.snapshot.cards.first { $0.channelId == "sum-c1" }!
        let dmCard = h.engine.snapshot.cards.first { $0.channelId == "dm-c2" }!
        let cancelDismissEffects = h.engine.dismissCard(cardId: sumCard.id)
        #expect(cancelDismissEffects.contains(.cancelCardSummary(cardId: sumCard.id)))

        // 4. dailyHandledHighPriorityCount increments for P1 messages and resets on midnight rollover
        #expect(h.engine.snapshot.dailyHandledCount == 1)
        #expect(h.engine.snapshot.dailyHandledHighPriorityCount == 0)
        _ = h.engine.dismissCard(cardId: dmCard.id)
        #expect(h.engine.snapshot.dailyHandledCount == 2)
        #expect(h.engine.snapshot.dailyHandledHighPriorityCount == 1)

        h.clock.advance(by: 24 * 3600)
        _ = h.engine.setDisplaySleeping(true)
        _ = h.engine.setDisplaySleeping(false)
        #expect(h.engine.snapshot.dailyHandledHighPriorityCount == 0)
    }

    @Test(arguments: [false, true])
    func weakerArrivalDoesNotReplaceOrRevealFullPriorityStack(hidden: Bool) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let engine = h.engine
        let mentions = (1...4).map { index in
            makeNotif(recId: Int64(index), title: "Room \(index)", body: "예시: @김개발 확인",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        let bot = makeNotif(recId: 5, title: "Dooray! News", body: "새 소식",
                            deliveredDate: h.clock.now(), channelId: "5")
        engine.showBatch(mentions)
        if hidden { engine.setBannerStackHidden(true) }

        #expect(presented(engine.show(bot)).isEmpty)
        #expect(engine.bannerNotifications.map(\.id) == mentions.map(\.id))
        #expect(engine.snapshot.isBannerStackHidden == hidden)
        #expect(engine.snapshot.recentNotifications.contains { $0.id == bot.id })

        let replay = engine.replayNotification(id: bot.id)
        #expect(presented(replay).contains(bot.id))
        if !hidden { #expect(replay.contains(.dismissBanner(mentions[0].id))) }
        #expect(engine.bannerNotifications.map(\.id) == Array(mentions.dropFirst()).map(\.id) + [bot.id])

        let group = makeNotif(recId: 6, title: "Another", body: "예시: 새 소식",
                              deliveredDate: h.clock.now(), channelId: "6")
        let promoted = makeNotif(recId: 7, title: bot.title, body: "@김개발 확인",
                                 deliveredDate: h.clock.now(), channelId: bot.channelId)
        // The temporary group evicts the bot before its room reappears as a mention.
        #expect(presented(engine.showBatch([group, promoted])) == [promoted.id])
        #expect(engine.bannerNotifications.map(\.id) == Array(mentions.dropFirst()).map(\.id) + [promoted.id])
    }

    @Test func rejectedBannerCanBecomeEligibleAfterEnrichmentWithoutRevealingHiddenStack() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"]))
        let engine = h.engine
        let rooms = (1...4).map { index in
            makeNotif(recId: Int64(index), title: "Room \(index)", body: "예시: 확인 \(index)",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        let bot = makeNotif(recId: 5, title: "Dooray! News", body: "새 소식",
                            deliveredDate: h.clock.now(), channelId: "5")
        engine.showBatch(rooms)
        engine.setBannerStackHidden(true)
        #expect(presented(engine.show(bot)).isEmpty)
        #expect(engine.snapshot.isBannerStackHidden)

        let attachment = NotificationAttachment(title: "@김개발 확인", text: nil, titleLink: nil, colorHex: nil)
        let update = engine.applyAttachment(notificationId: bot.id, channelId: bot.channelId, attachment: attachment)
        #expect(update.applied)
        #expect(presented(update.effects).isEmpty)
        #expect(engine.snapshot.isBannerStackHidden)
        #expect(presented(engine.setBannerStackHidden(false)) == Array(rooms.dropFirst()).map(\.id) + [bot.id])
        #expect(engine.bannerNotifications.last?.priority == .mention)
    }

    @Test func wakingMixedPriorityBannerPreservesItsWholeGroup() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let engine = h.engine
        let group = makeNotif(recId: 1, title: "Mixed", body: "예시: 예고",
                              deliveredDate: h.clock.now(), channelId: "1")
        let mention = makeNotif(recId: 2, title: "Mixed", body: "예시: @김개발 확인",
                                deliveredDate: h.clock.now(), channelId: "1")
        engine.showBatch([group, mention])
        engine.snoozeCard(cardId: mention.id, duration: 60)
        let others = (3...6).map { index in
            makeNotif(recId: Int64(index), title: "Room \(index)", body: "예시: @김개발 확인",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        engine.showBatch(others)
        h.clock.advance(by: 60)

        let wakeEffects = engine.wakeDueSnoozedCards()
        #expect(wakeEffects.contains(.dismissBanner(others[0].id)))
        #expect(presented(wakeEffects) == [group.id, mention.id])
        #expect(engine.bannerNotifications.map(\.id) == Array(others.dropFirst()).map(\.id) + [group.id, mention.id])
    }

    @Test("Step 4: priority-aware banner eviction preserves P1 over older bot banners and supports banner snooze")
    func step4PriorityAwareBannerEvictionAndSnooze() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let p1 = makeNotif(recId: 701, title: "이디자인", body: "중요 DM", deliveredDate: now, channelId: "b-p1", rule: MentionRule())
        let bot1 = makeNotif(recId: 702, title: "Dooray! News", body: "봇 1", deliveredDate: now.addingTimeInterval(1), channelId: "b-bot1")
        let bot2 = makeNotif(recId: 703, title: "Dooray! News", body: "봇 2", deliveredDate: now.addingTimeInterval(2), channelId: "b-bot2")
        let grp1 = makeNotif(recId: 704, title: "일반방", body: "김개발: 안녕", deliveredDate: now.addingTimeInterval(3), channelId: "b-grp1")
        let grp2 = makeNotif(recId: 705, title: "일반방2", body: "박리드: 확인", deliveredDate: now.addingTimeInterval(4), channelId: "b-grp2")

        _ = h.engine.showBatch([p1, bot1, bot2, grp1, grp2], bypassFilter: false)
        // Visible banners cap at 4, and P1 must survive while oldest .bot (bot1) is evicted first
        #expect(h.engine.visibleCount == 4)
        #expect(h.engine.activeHighPriorityItems.contains(where: { $0.id == p1.id }))

        // Banner notification can also be snoozed cleanly
        let snoozeEffects = h.engine.snoozeCard(cardId: p1.id, duration: 30 * 60)
        #expect(snoozeEffects.contains(.dismissBanner(p1.id)))
        #expect(h.engine.visibleCount == 3)
        #expect(h.engine.snapshot.snoozedCards.count == 1)
    }

    @Test("Milestone 1: hideChannel clears dismissedHistory, markCardsSummarizing batches render, transient summary fails do not blacklist, and non-DM cache evicts gradually")
    func milestone1EngineCorrectnessAndBatching() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))

        // 1. hideChannel removes matching cards from dismissedHistory so Undo never resurrects muted rooms
        let nMute = makeNotif(
            recId: 801,
            title: "조용히할방",
            body: "김개발: 테스트",
            deliveredDate: h.clock.now(),
            channelId: "ch-mute"
        )
        _ = h.engine.show(nMute)
        let cardToDismiss = h.engine.snapshot.cards.first!
        _ = h.engine.dismissCard(cardId: cardToDismiss.id)
        #expect(h.engine.snapshot.dismissedHistory.count == 1)
        _ = h.engine.hideChannel(title: "조용히할방")
        #expect(h.engine.snapshot.dismissedHistory.isEmpty)

        // 2. markCardsSummarizing batches multiple summary loading states into a single .renderBoard
        let makeLongMsg: (Int64, String, String) -> DoorayNotification = { recId, title, chId in
            makeNotif(
                recId: recId,
                title: title,
                body: "박리드: " + String(repeating: "긴 업무 보고 내용입니다. ", count: 12),
                deliveredDate: h.clock.now().addingTimeInterval(TimeInterval(recId)),
                channelId: chId
            )
        }
        let showEffects = h.engine.showBatch([
            makeLongMsg(811, "방A", "ch-a"),
            makeLongMsg(812, "방B", "ch-b"),
        ])
        let summaryRequests = showEffects.compactMap { eff -> (UUID, String)? in
            if case .requestCardSummary(let card, let fp) = eff {
                return (card.id, fp)
            }
            return nil
        }
        #expect(summaryRequests.count == 2)

        let markEffects = h.engine.markCardsSummarizing(summaryRequests)
        let renderCount = markEffects.filter {
            if case .renderBoard = $0 { return true }
            return false
        }.count
        #expect(renderCount == 1)
        #expect(h.engine.snapshot.cards.allSatisfy { $0.isSummarizing })

        // 3. Transient failure clears isSummarizing WITHOUT permanently blacklisting fingerprint
        let (cardIdA, fpA) = summaryRequests[0]
        _ = h.engine.applyCardSummary(cardId: cardIdA, fingerprint: fpA, summary: nil, isTransientFailure: true)
        #expect(h.engine.snapshot.cards.first(where: { $0.id == cardIdA })?.isSummarizing == false)

        let retryEffects = h.engine.refreshSummariesForSettingsChange()
        let hasRetryForA = retryEffects.contains { eff in
            if case .requestCardSummary(let c, _) = eff { return c.id == cardIdA }
            return false
        }
        #expect(hasRetryForA)

        // 4. Disabling on-device summary emits .cancelCardSummary for in-flight cards
        _ = h.store.update { $0.enableOnDeviceSummary = false }
        let cancelEffects = h.engine.refreshSummariesForSettingsChange()
        let cancelledIds = cancelEffects.compactMap { eff -> UUID? in
            if case .cancelCardSummary(let id) = eff { return id }
            return nil
        }
        #expect(!cancelledIds.isEmpty)

        // 5. Known non-DM cache trims FIFO gradually instead of wiping all 500 entries
        for i in 0..<520 {
            let bot = makeNotif(
                recId: Int64(1000 + i),
                title: "알람방-\(i)",
                body: "Deploy Bot: ok",
                deliveredDate: h.clock.now(),
                channelId: "bot-\(i)"
            )
            _ = h.engine.show(bot)
        }
        let laterProbe = makeNotif(
            recId: 2000,
            title: "알람방-519",
            body: "서버 정상 복구",
            deliveredDate: h.clock.now(),
            channelId: "bot-519"
        )
        let probeEffects = h.engine.show(laterProbe)
        let renderedCard = probeEffects.compactMap { eff -> ChannelCard? in
            if case .renderBoard(let snap) = eff {
                return snap.cards.first(where: { $0.channelId == "bot-519" })
            }
            return nil
        }.first
        #expect(renderedCard?.highestPriority != .dm)
    }

    @Test("Milestone 2: humanOnly filter, temporary room mute + expiry, paused catch-up recording, and summary actionTag")
    func milestone2HumanOnlyTempMutePausedCatchUpAndActionTag() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly, enableOnDeviceSummary: true))

        // 1. humanOnly filters out .bot while keeping .group, .dm, .mention
        let botMsg = makeNotif(recId: 2001, title: "CI Alerts", body: "GitHub Bot: passed", deliveredDate: h.clock.now(), channelId: "ch-bot")
        let grpMsg = makeNotif(recId: 2002, title: "개발팀", body: "박리드: 배포 완료", deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "ch-grp")
        let dmMsg = makeNotif(recId: 2003, title: "이디자인", body: "잠시 확인 부탁", deliveredDate: h.clock.now().addingTimeInterval(2), channelId: "ch-dm")
        _ = h.engine.showBatch([botMsg, grpMsg, dmMsg])
        #expect(h.engine.snapshot.cards.map(\.title) == ["이디자인", "개발팀"])

        // 2. Temporary mute removes card & blocks arrivals until expiry
        _ = h.engine.muteChannelTemporarily(title: "개발팀", duration: 3600)
        #expect(h.engine.snapshot.cards.map(\.title) == ["이디자인"])
        let mutedArrival = makeNotif(recId: 2004, title: "개발팀", body: "박리드: 추가 알림", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "ch-grp")
        _ = h.engine.show(mutedArrival)
        #expect(h.engine.snapshot.cards.map(\.title) == ["이디자인"])

        h.clock.advance(by: 3601)
        _ = h.engine.pruneExpiredNotifications()
        #expect(h.store.load().mutedUntilByTitle.isEmpty)
        let unmutedArrival = makeNotif(recId: 2005, title: "개발팀", body: "박리드: 다시 알림", deliveredDate: h.clock.now(), channelId: "ch-grp")
        _ = h.engine.show(unmutedArrival)
        #expect(h.engine.snapshot.cards.contains(where: { $0.title == "개발팀" }))

        // 3. Paused state records non-muted notifications in recentNotifications & increments pausedArrivalCount
        _ = h.store.update { $0.isPaused = true }
        let pausedMsg = makeNotif(recId: 2006, title: "긴급방", body: "김개발: 장애 발생", deliveredDate: h.clock.now().addingTimeInterval(10), channelId: "ch-p")
        let pausedEffects = h.engine.show(pausedMsg)
        #expect(pausedEffects.isEmpty)
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        #expect(h.engine.snapshot.recentNotifications.contains(where: { $0.id == pausedMsg.id }))

        // 4. summaryActionTag is stored & sanitized onto ChannelCard
        _ = h.store.update { $0.isPaused = false }
        let longBody = "김개발: " + String(repeating: "API 응답 지연 원인 분석 및 핫픽스 배포 승인 요청드립니다. ", count: 5)
        let longNotif = makeNotif(recId: 2007, title: "장애대응방", body: longBody, deliveredDate: h.clock.now().addingTimeInterval(20), channelId: "ch-sum")
        let sumEffects = h.engine.show(longNotif)
        let req = sumEffects.compactMap { eff -> (UUID, String)? in
            if case .requestCardSummary(let c, let fp) = eff { return (c.id, fp) }
            return nil
        }.first!
        _ = h.engine.applyCardSummary(cardId: req.0, fingerprint: req.1, summary: "API 지연 핫픽스 승인 필요", actionTag: "승인 요청", isTransientFailure: false)
        let sumCard = h.engine.snapshot.cards.first(where: { $0.id == req.0 })
        #expect(sumCard?.summaryText == "API 지연 핫픽스 승인 필요")
        #expect(sumCard?.summaryActionTag == "승인 요청")
    }

    @Test
    func milestone7PausedCatchUpUndoMuteAndSummaryCorrectness() {
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: .dedicatedBoard,
                filterMode: .priorityAll,
                enableOnDeviceSummary: true
            )
        )

        // 1. Paused arrivals are tracked by ID, pruned on read/hide, and replayed via openPausedArrivals
        _ = h.store.update { $0.isPaused = true }
        let msgA = makeNotif(recId: 3001, title: "알림방A", body: "김개발: 안건 공유", deliveredDate: h.clock.now(), channelId: "ch-a")
        let msgB = makeNotif(recId: 3002, title: "알림방B", body: "박리드: 검토 요청", deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "ch-b")
        _ = h.engine.showBatch([msgA, msgB])
        #expect(h.engine.snapshot.pausedArrivalCount == 2)
        #expect(h.engine.snapshot.cards.isEmpty)

        _ = h.engine.markChannelRead(channelId: "ch-a", knownTitles: ["알림방A"])
        #expect(h.engine.snapshot.pausedArrivalCount == 1)

        _ = h.store.update { $0.isPaused = false }
        let replayEffects = h.engine.openPausedArrivals()
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.title == "알림방B")
        #expect(replayEffects.contains(where: {
            if case .renderBoard(let snap) = $0 { return snap.cards.count == 1 }
            return false
        }))

        // Banner mode openPausedArrivals emits .showBanner
        _ = h.store.update { $0.displayMode = .banner; $0.isPaused = true }
        let msgC = makeNotif(recId: 3003, title: "배너방", body: "이디자인: 확인", deliveredDate: h.clock.now().addingTimeInterval(2), channelId: "ch-c")
        _ = h.engine.show(msgC)
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        _ = h.store.update { $0.isPaused = false }
        let bannerReplay = h.engine.openPausedArrivals()
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(bannerReplay.contains(where: {
            if case .showBanner(let n) = $0 { return n.title == "배너방" }
            return false
        }))

        // 2. undoMuteChannel & undoTemporaryMuteChannel normalize tenant prefix via titlesMatch & restore cards
        _ = h.store.update { $0.displayMode = .dedicatedBoard }
        let prefixedMsg = makeNotif(recId: 3004, title: "개발팀", body: "김개발: PR 리뷰", deliveredDate: h.clock.now().addingTimeInterval(3), channelId: "ch-prefixed")
        _ = h.engine.show(prefixedMsg)
        _ = h.engine.hideChannel(title: "[TENANT] 개발팀")
        #expect(!h.engine.snapshot.cards.contains(where: { $0.title == "개발팀" }))
        _ = h.engine.undoMuteChannel(title: "개발팀")
        #expect(h.store.load().hiddenChannelTitles.isEmpty)
        #expect(h.engine.snapshot.cards.contains(where: { $0.title == "개발팀" }))

        _ = h.engine.muteChannelTemporarily(title: "[TENANT] 개발팀", duration: 3600)
        #expect(!h.engine.snapshot.cards.contains(where: { $0.title == "개발팀" }))
        _ = h.engine.undoTemporaryMuteChannel(title: "개발팀")
        #expect(h.store.load().mutedUntilByTitle.isEmpty)
        #expect(h.engine.snapshot.cards.contains(where: { $0.title == "개발팀" }))

        // 3. Broadcast-bot downgrade in humanOnly filter keeps valid human card summary requests intact
        _ = h.store.update { $0.filterMode = .humanOnly }
        let longHuman = makeNotif(
            recId: 3005,
            title: "휴먼긴방",
            body: "김개발: " + String(repeating: "배포 일정 조율 및 QA 테스트 확인 요청합니다. ", count: 5),
            deliveredDate: h.clock.now().addingTimeInterval(4),
            channelId: "ch-human"
        )
        let firstHook = makeNotif(recId: 3006, title: "웹훅방", body: "시스템 알림: 빌드 시작", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "ch-hook")
        _ = h.engine.show(firstHook)
        let secondHook = makeNotif(recId: 3007, title: "웹훅방", body: "시스템 알림: 빌드 성공", deliveredDate: h.clock.now().addingTimeInterval(6), channelId: "ch-hook")
        let mixedEffects = h.engine.showBatch([secondHook, longHuman])
        #expect(mixedEffects.contains(where: {
            if case .requestCardSummary(let card, _) = $0 { return card.channelId == "ch-human" }
            return false
        }))

        // 4. Fingerprint includes bot/human priority, sanitizeActionTag rejects placeholders, dismissCard cancels summary
        let botMsg = NotificationClassifier.makeNotification(
            recId: 3008, title: "봇카드", subtitle: nil, body: "GitHub: " + String(repeating: "deploy log ", count: 12),
            deliveredDate: h.clock.now().addingTimeInterval(7), isTest: false, channelId: "ch-fp", rule: MentionRule()
        )
        var groupMsg = botMsg
        groupMsg = DoorayNotification(
            id: botMsg.id, recId: botMsg.recId, title: botMsg.title, subtitle: botMsg.subtitle,
            body: botMsg.body, sender: botMsg.sender, cleanBody: botMsg.cleanBody, priority: .group,
            deliveredDate: botMsg.deliveredDate, isTest: false, channelId: botMsg.channelId, attachment: botMsg.attachment
        )
        let botCard = ChannelCard(id: UUID(), channelId: "ch-fp", title: "봇카드", messages: [botMsg], isPinned: false)
        let groupCard = ChannelCard(id: botCard.id, channelId: "ch-fp", title: "봇카드", messages: [groupMsg], isPinned: false)
        #expect(CardSummaryPolicy.fingerprint(for: botCard) != CardSummaryPolicy.fingerprint(for: groupCard))
        #expect(CardSummaryPolicy.sanitizeActionTag("해당 없음") == nil)
        #expect(CardSummaryPolicy.sanitizeActionTag("빈 문자열") == nil)

        if let humanCard = h.engine.snapshot.cards.first(where: { $0.channelId == "ch-human" }) {
            let dismissEffects = h.engine.dismissCard(cardId: humanCard.id)
            #expect(dismissEffects.contains(where: {
                if case .cancelCardSummary(let id) = $0 { return id == humanCard.id }
                return false
            }))
        }
    }

    @Test(arguments: [false, true])
    func coldStartFallbackKeepsConfirmedRepliesToHiddenParentsOutOfRecall(serverFirst: Bool) {
        let parent = "Release Team"
        let hidden = SettingsSnapshot(displayMode: .dedicatedBoard, hiddenChannelTitles: [parent])
        let thread = ThreadIdentity(channelId: "9101", parentRoom: parent, topic: "Rollout")
        let history = makeHarness(settings: hidden)
        let os = makeNotif(recId: 501, title: "\(parent) | Rollout", body: "Sam: Ready to deploy.",
                           deliveredDate: history.clock.now())
        let reply = NotificationClassifier.makeNotification(
            recId: 0, title: os.title, subtitle: nil, body: "Ready to deploy.",
            deliveredDate: os.deliveredDate, isTest: false, channelId: thread.channelId,
            rule: MentionRule(), explicitSender: "Sam", inferSenderFromBody: false,
            thread: thread, channelSeq: 42
        )
        let fallback = serverFirst ? [reply, os] : [os, reply]

        let visible = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let visibleHistory = visible.engine.recentHistory(fallbackCandidates: fallback)
        #expect(visibleHistory.map(\.thread) == [thread])

        let serverOnly = makeHarness(settings: hidden)
        #expect(serverOnly.engine.recentHistory(fallbackCandidates: [reply]).isEmpty)

        for _ in 0..<2 {
            #expect(history.engine.recentHistory(fallbackCandidates: fallback).isEmpty)
        }

        let replay = makeHarness(settings: hidden)
        replay.engine.replayLatest(fallbackCandidates: fallback)
        #expect(replay.engine.snapshot.cards.map(\.channelId).isEmpty)
    }

    @Test func delayedThreadDeliveryKeepsNewerMenuHistory() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let base = h.clock.now().addingTimeInterval(-600)
        let osItems = (1...20).map { index in
            makeNotif(
                recId: Int64(index),
                title: "일반방 \(index)",
                body: "김개발: 메시지 \(index)",
                deliveredDate: base.addingTimeInterval(Double(index * 10)),
                channelId: "room-\(index)"
            )
        }
        let reply = NotificationClassifier.makeNotification(
            recId: 0,
            title: "배포 | 점검",
            subtitle: nil,
            body: "점검 결과입니다.",
            deliveredDate: base,
            isTest: false,
            channelId: "thread-42",
            rule: MentionRule(),
            explicitSender: "박개발",
            thread: ThreadIdentity(channelId: "thread-42", parentRoom: "배포", topic: "점검"),
            channelSeq: 42
        )
        let fallback = osItems + [reply]
        let expected = osItems.reversed().map(\.title)
        _ = h.engine.showBatch(osItems)
        #expect(h.engine.recentHistory(fallbackCandidates: fallback).map(\.title) == expected)

        _ = h.engine.show(reply)
        #expect(h.engine.snapshot.cards.contains { $0.channelId == "thread-42" })
        #expect(h.engine.recentHistory(fallbackCandidates: fallback).map(\.title) == expected)
    }

    @Test("mergedRecentCandidatesLocked interleaves newer fallback thread replies even when 20 recent items exist and deduplicates safely")
    func recentHistoryInterleavesNewerThreadFallbacksAtCapacity() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let base = h.clock.now().addingTimeInterval(-600)

        var twentyRooms: [DoorayNotification] = []
        for idx in 1...20 {
            twentyRooms.append(
                makeNotif(
                    recId: Int64(idx),
                    title: "일반방 \(idx)",
                    body: "김개발: 메시지 \(idx)",
                    deliveredDate: base.addingTimeInterval(Double(idx * 10)),
                    channelId: "room-\(idx)"
                )
            )
        }
        _ = h.engine.showBatch(twentyRooms, bypassFilter: false)
        _ = h.engine.markAllRead(includeTest: false)
        #expect(h.engine.snapshot.recentNotifications.count == 20)

        // Thread reply delivered AFTER all 20 rooms arrives via fallbackCandidates (recId=0)
        let threadReply = NotificationClassifier.makeNotification(
            recId: 0,
            title: "[팀] 서비스 배포 | repo 서버 반영 확인",
            subtitle: nil,
            body: "굿",
            deliveredDate: base.addingTimeInterval(250),
            isTest: false,
            channelId: "thread-7001",
            rule: MentionRule(),
            explicitSender: "박리드",
            thread: ThreadIdentity(channelId: "thread-7001", parentRoom: "[팀] 서비스 배포", topic: "repo 서버 반영 확인"),
            channelSeq: 42
        )
        let duplicateThreadCopy = NotificationClassifier.makeNotification(
            id: UUID(),
            recId: 0,
            title: "[팀] 서비스 배포 | repo 서버 반영 확인",
            subtitle: nil,
            body: "굿",
            deliveredDate: base.addingTimeInterval(250.5),
            isTest: false,
            channelId: "thread-7001",
            rule: MentionRule(),
            explicitSender: "박리드",
            thread: ThreadIdentity(channelId: "thread-7001", parentRoom: "[팀] 서비스 배포", topic: "repo 서버 반영 확인"),
            channelSeq: 42
        )

        let history = h.engine.recentHistory(fallbackCandidates: [threadReply, duplicateThreadCopy])
        #expect(history.count == 20)
        #expect(history.first?.title == "[팀] 서비스 배포 | repo 서버 반영 확인")
        #expect(history.first?.sender == "박리드")
        #expect(history.filter { $0.title == "[팀] 서비스 배포 | repo 서버 반영 확인" }.count == 1)

        // Calling replayLatest reproduces the interleaved thread card cleanly
        _ = h.engine.replayLatest(fallbackCandidates: [threadReply])
        #expect(h.engine.snapshot.cards.first?.channelId == "thread-7001")
        #expect(h.engine.snapshot.cards.first?.messages.first?.sender == "박리드")
    }

    @Test("Switching from hidden dedicatedBoard to banner resets isBoardHidden to false")
    func setDisplayModeBannerResetsBoardHidden() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, isBoardHidden: true)
        )
        #expect(h.store.load().isBoardHidden == true)

        let effects = h.engine.setDisplayMode(.banner)
        #expect(h.store.load().displayMode == .banner)
        #expect(h.store.load().isBoardHidden == false)
        #expect(h.engine.snapshot.displayMode == .banner)
        #expect(h.engine.snapshot.isBoardHidden == false)
        #expect(effects.contains(where: {
            if case .renderBoard(let snap) = $0 {
                return snap.displayMode == .banner && !snap.isBoardHidden
            }
            return false
        }))
    }

    @Test("Switching from banner to dedicatedBoard migrates active banners into board cards")
    func setDisplayModeDedicatedBoardMigratesActiveBanners() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"])
        )
        let n1 = makeNotif(recId: 11, title: "이디자인", body: "DM 배너", deliveredDate: h.clock.now(), channelId: "1011")
        let n2 = makeNotif(recId: 12, title: "일반방", body: "박리드: 일반 배너", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "1012")
        h.engine.showBatch([n1, n2], bypassFilter: false)
        #expect(h.engine.visibleCount == 2)

        let effects = h.engine.setDisplayMode(.dedicatedBoard)
        #expect(h.engine.snapshot.displayMode == .dedicatedBoard)
        #expect(h.engine.snapshot.cards.count == 2)
        #expect(h.engine.snapshot.cards.contains(where: { $0.channelId == "1011" }))
        #expect(h.engine.snapshot.cards.contains(where: { $0.channelId == "1012" }))
        #expect(effects.contains(.dismissAllBanners))
        #expect(effects.contains(where: {
            if case .renderBoard(let snap) = $0 {
                return snap.displayMode == .dedicatedBoard && snap.cards.count == 2
            }
            return false
        }))
    }

    @Test("Banner mode preserves unread board P1 items in activeHighPriorityItems and openTopPriorityCard")
    func bannerModePreservesUnreadBoardP1InHighPriorityItemsAndOpenTopPriority() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, doorayMemberId: "123456", useDeepLinkOnCardClick: true)
        )
        let dm = makeNotif(recId: 21, title: "이디자인", body: "안 읽은 DM", deliveredDate: h.clock.now(), channelId: "2021")
        h.engine.show(dm)
        #expect(h.engine.activeHighPriorityItems.count == 1)

        // Switch to banner mode with no banners shown yet -> board P1 remains reachable
        _ = h.engine.setDisplayMode(.banner)
        #expect(h.engine.activeHighPriorityItems.contains(where: { $0.title == "이디자인" }))
        #expect(h.engine.totalHighPriorityRoomCount == 1)

        // Same channel arrives as a banner -> deduplicated without duplicate P1 entry
        let dmBanner = makeNotif(recId: 22, title: "이디자인", body: "후속 DM", deliveredDate: h.clock.now().addingTimeInterval(10), channelId: "2021")
        h.engine.show(dmBanner)
        #expect(h.engine.activeHighPriorityItems.filter { $0.title == "이디자인" }.count == 1)
        #expect(h.engine.totalHighPriorityRoomCount == 1)

        // Clear active banner -> openTopPriorityCard falls back to remaining unread board P1 card
        _ = h.engine.dismissBanner(notificationId: dmBanner.id)
        let (activated, effects) = h.engine.openTopPriorityCard(optionPressed: false)
        #expect(activated)
        #expect(effects.contains(where: {
            if case .executeActivation(.openDeepLink(let url)) = $0 {
                return url.absoluteString.contains("2021")
            }
            return false
        }))
    }

    @Test func importantDestinationTotalIncludesRoomsBeyondTheShortcutLimit() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let now = h.clock.now()
        func item(_ receipt: Int64, room: Int64, priority: PriorityTier = .dm) -> DoorayNotification {
            var notification = DoorayNotification(
                recId: receipt, title: "Room \(room)", subtitle: nil, body: "Message \(receipt)",
                priority: priority, deliveredDate: now.addingTimeInterval(TimeInterval(receipt)),
                isTest: false, channelId: "\(room)"
            )
            notification.tenantHost = "example.dooray.com"
            notification.roomReadAccountGeneration = 1
            return notification
        }
        for room in Int64(1)...9 { h.engine.show(item(room, room: room)) }
        h.engine.show(item(10, room: 10, priority: .group))
        let retained = h.engine.snapshot.cards.filter { $0.highestPriority.isHighPriority }
        try #require(retained.count == 9)
        #expect(h.engine.totalHighPriorityRoomCount == 9)
        #expect(h.engine.activeHighPriorityItems.map(\.id) == retained.prefix(8).map(\.id))

        h.engine.setDisplayMode(.banner)
        #expect(h.engine.totalHighPriorityRoomCount == 9)
        #expect(h.engine.activeHighPriorityItems.map(\.id) == retained.prefix(8).map(\.id))

        let overlap = item(11, room: 9)
        var otherAccount = item(12, room: 9)
        otherAccount.roomReadAccountGeneration = 2
        var unverified = DoorayNotification(
            recId: 13, title: "Room 9", subtitle: nil, body: "Unverified message",
            priority: .dm, deliveredDate: now.addingTimeInterval(13), isTest: false
        )
        unverified.hasUnverifiedTenantOrigin = true
        h.engine.showBatch([overlap, otherAccount, unverified])
        try #require(h.engine.bannerNotifications.map(\.id) == [overlap.id, otherAccount.id, unverified.id])

        let expectedCandidates = [unverified.id, otherAccount.id, overlap.id]
            + retained.lazy.filter { $0.channelId != "9" }.prefix(5).map(\.id)
        #expect(h.engine.totalHighPriorityRoomCount == 11)
        #expect(h.engine.activeHighPriorityItems.map(\.id) == expectedCandidates)
    }

    @Test("activateNotification matches board message ID, active banner ID, and disappeared recent history")
    func activateNotificationMatchesBoardMessageIdBannerIdAndRecentHistory() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, doorayMemberId: "123456", useDeepLinkOnCardClick: true)
        )
        let msg = makeNotif(recId: 31, title: "플랫폼팀", body: "박리드: 확인", deliveredDate: h.clock.now(), channelId: "3031")
        h.engine.show(msg)

        // 1) Board message ID (distinct from ChannelCard.id)
        let boardEffects = h.engine.activateNotification(notificationId: msg.id)
        #expect(boardEffects.contains(where: {
            if case .executeActivation(.openDeepLink(let url)) = $0 {
                return url.absoluteString.contains("3031")
            }
            return false
        }))

        // 2) Disappeared recent history ID (even after card dismissed)
        let cardId = h.engine.snapshot.cards.first!.id
        _ = h.engine.dismissCard(cardId: cardId)
        #expect(h.engine.snapshot.cards.isEmpty)
        let recentEffects = h.engine.activateNotification(notificationId: msg.id)
        #expect(recentEffects.contains(where: {
            if case .executeActivation(.openDeepLink(let url)) = $0 {
                return url.absoluteString.contains("3031")
            }
            return false
        }))

        // 3) Active banner ID
        _ = h.engine.setDisplayMode(.banner)
        let banner = makeNotif(recId: 32, title: "김개발", body: "배너 DM", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "3032")
        h.engine.show(banner)
        let bannerEffects = h.engine.activateNotification(notificationId: banner.id)
        #expect(bannerEffects.contains(where: {
            if case .executeBannerActivation(.openDeepLink(let url), banner.id) = $0 {
                return url.path == "/messenger/channel/3032"
            }
            return false
        }))
        #expect(h.engine.bannerActivationDidSucceed(notificationId: banner.id).contains(.dismissBanner(banner.id)))
    }

    private func dismissedBannerIds(_ effects: [BoardEffect]) -> Set<UUID> {
        Set(effects.compactMap { effect -> UUID? in
            if case .dismissBanner(let id) = effect { return id }
            return nil
        })
    }

    private static let threadTitle = "질문방 | 공지 첫 줄\n둘째 줄 안내\n☞ https://example.com"

    @Test(arguments: [false, true])
    func bannerDismissalKeepsOtherTenantRoomWhenTitlesOverlap(hasUnresolvedAnchor: Bool) throws {
        let watcher = StubReadSyncWatcher()
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner), readSyncWatcher: watcher)
        let now = h.clock.now()
        let unresolved = makeNotif(recId: 1, title: "Ops", body: "Alice: First", deliveredDate: now)
        let roomA = makeNotif(recId: 2, title: "[A] Ops", body: "Bob: Second", deliveredDate: now.addingTimeInterval(1))
        let roomB = makeNotif(recId: 3, title: "[B] Ops", body: "Carol: Third", deliveredDate: now.addingTimeInterval(2))
        if hasUnresolvedAnchor {
            h.engine.show(unresolved)
        }
        watcher.titleToChannelId = [roomA.title: "101", roomB.title: "102"]
        h.engine.show(roomA)
        h.engine.show(roomB)

        let live = h.engine.bannerNotifications
        try #require(live.count == (hasUnresolvedAnchor ? 3 : 2))
        if hasUnresolvedAnchor {
            #expect(live.first?.id == unresolved.id)
            #expect(live.first?.channelId == nil)
        }
        try #require(live.first { $0.id == roomA.id }?.channelId == "101")
        try #require(live.first { $0.id == roomB.id }?.channelId == "102")
        #expect(h.engine.visibleCount >= 2)

        let dismissed = dismissedBannerIds(h.engine.dismissBanner(notificationId: roomB.id))
        #expect(!dismissed.contains(roomA.id))
        let remainingKnownRooms = h.engine.bannerNotifications.compactMap(\.channelId)
        #expect(remainingKnownRooms == ["101"])
    }

    @Test("banner mode counts one banner per conversation; a thread is separate from its parent room")
    func bannerConversationsCoalesce() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"]))
        let now = h.clock.now()
        let t1 = makeNotif(recId: 1, title: Self.threadTitle, body: "이원경: 조금만 더 찾아볼게요", deliveredDate: now)
        let t2 = makeNotif(recId: 2, title: Self.threadTitle, body: "이원경: 지금 껐는데 아직 안되네요", deliveredDate: now.addingTimeInterval(1))
        let room = makeNotif(recId: 3, title: "질문방", body: "신우영: 기안", deliveredDate: now.addingTimeInterval(2), channelId: "ch-room")
        _ = h.engine.showBatch([t1, t2], bypassFilter: false)
        let lateEffects = h.engine.show(makeNotif(recId: 4, title: Self.threadTitle, body: "이원경: 좋습니당", deliveredDate: now.addingTimeInterval(19)))
        #expect(lateEffects.contains { if case .showBanner(let n) = $0 { return n.recId == 4 }; return false })
        #expect(h.engine.visibleCount == 1)
        _ = h.engine.show(room)
        #expect(h.engine.visibleCount == 2)

        // Filling the remaining slots with other rooms and adding to an existing conversation never evicts it.
        for idx in 0..<2 {
            _ = h.engine.show(makeNotif(recId: Int64(10 + idx), title: "다른방 \(idx)", body: "김: 안녕", deliveredDate: now.addingTimeInterval(30), channelId: "ch-\(idx)"))
        }
        _ = h.engine.show(makeNotif(recId: 20, title: "질문방", body: "신우영: 추가", deliveredDate: now.addingTimeInterval(40), channelId: "ch-room"))
        #expect(h.engine.visibleCount == 4)
        #expect(dismissedBannerIds(h.engine.dismissBanner(notificationId: room.id)).count == 1)
        #expect(h.engine.visibleCount == 3)
    }

    @Test("Snoozing a banner bounds stored rows without losing the visible prefix or independent replay",
          arguments: [false, true])
    func bannerSnoozeRetentionLimits(useLargeAttachments: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let engine = h.engine
        let now = h.clock.now()
        let count = useLargeAttachments ? 13 : 257
        let text = useLargeAttachments ? String(repeating: "x", count: 128 * 1024) : "Review"
        let preview = Data([1, 2, 3])
        let items = (1...count).map { index -> DoorayNotification in
            var item = makeNotif(
                recId: Int64(index), title: "Review room", body: "Sender: Message \(index)",
                deliveredDate: now.addingTimeInterval(Double(index - count)), channelId: "101",
                attachment: NotificationAttachment(title: nil, text: text, titleLink: nil, colorHex: nil, previewData: preview)
            )
            item.channelSeq = Int64(index)
            return item
        }
        let unrelated = makeNotif(recId: 500, title: "Review room", body: "Sender: Other room",
                                  deliveredDate: now, channelId: "102")
        let arrivals = engine.showBatch(items + [unrelated], bypassFilter: false)
        try #require(Set(presented(arrivals)) == Set((items + [unrelated]).map(\.id)))
        try #require(engine.visibleCount == 2)

        let snoozeEffects = engine.snoozeCard(cardId: items[count - 1].id, duration: 600)
        #expect(dismissedBannerIds(snoozeEffects) == Set(items.map(\.id)))
        #expect(engine.visibleCount == 1)
        let entry = try #require(engine.snapshot.snoozedCards.first)
        let expected = Array(items.suffix(useLargeAttachments ? 11 : 256))
        #expect(entry.card.totalMessageCount == expected.count)
        #expect(entry.card.overflowMessageCount == expected.count - 8)
        #expect(entry.card.messages.map(\.id) == items.suffix(8).reversed().map(\.id))

        let wake = engine.wakeSnoozedCard(cardId: entry.id)
        let woken = wake.compactMap { effect -> DoorayNotification? in
            if case .showBanner(let item) = effect { return item }
            return nil
        }
        #expect(woken.map(\.id) == expected.map(\.id))
        #expect(woken.dropLast(8).allSatisfy { $0.attachment?.previewData == nil && $0.attachment?.text == text })
        let latestPreviews = woken.suffix(8).map { $0.attachment?.previewData }
        let expectedPreviews = [Data?](repeating: preview, count: 8)
        #expect(latestPreviews == expectedPreviews)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(engine.visibleCount == 2)

        if useLargeAttachments {
            // A separate recent-history entry remains explicitly replayable.
            let oldest = try #require(items.first)
            #expect(presented(engine.replayNotification(id: oldest.id)) == [oldest.id])
            #expect(engine.visibleCount == 2)
        }
    }

    @Test("dismissing, opening, reading or snoozing a coalesced banner clears every merged notification")
    func bannerCoalescedBookkeeping() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func threadBurst() -> [DoorayNotification] {
            (0..<3).map { idx in
                makeNotif(recId: Int64(100 + idx), title: Self.threadTitle, body: "이원경: 메시지 \(idx)", deliveredDate: now.addingTimeInterval(Double(idx)), channelId: "thread-1")
            }
        }
        let room = makeNotif(recId: 200, title: "질문방", body: "신우영: 기안", deliveredDate: now, channelId: "ch-room")

        let dismissHarness = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let dismissBurst = threadBurst()
        _ = dismissHarness.engine.showBatch(dismissBurst + [room], bypassFilter: false)
        let dismissEffects = dismissHarness.engine.dismissBanner(notificationId: dismissBurst[2].id)
        #expect(dismissedBannerIds(dismissEffects) == Set(dismissBurst.prefix(2).map(\.id)))
        #expect(dismissHarness.engine.visibleCount == 1)

        let activateHarness = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let activateBurst = threadBurst()
        _ = activateHarness.engine.showBatch(activateBurst, bypassFilter: false)
        let activateId = activateBurst[2].id
        let activateEffects = activateHarness.engine.activateCard(cardId: activateId)
        #expect(activateEffects.contains { if case .executeBannerActivation(_, activateId) = $0 { return true }; return false })
        let openEffects = activateHarness.engine.bannerActivationDidSucceed(notificationId: activateId)
        #expect(dismissedBannerIds(openEffects) == Set(activateBurst.map(\.id)))
        #expect(activateHarness.engine.visibleCount == 0)

        let readHarness = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let readBurst = threadBurst()
        _ = readHarness.engine.showBatch(readBurst + [room], bypassFilter: false)
        let readEffects = readHarness.engine.markChannelRead(channelId: "thread-1", knownTitles: [])
        #expect(dismissedBannerIds(readEffects) == Set(readBurst.map(\.id)))
        #expect(readHarness.engine.visibleCount == 1)

        let snoozeHarness = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let snoozeBurst = threadBurst()
        _ = snoozeHarness.engine.showBatch(snoozeBurst, bypassFilter: false)
        let snoozeEffects = snoozeHarness.engine.snoozeCard(cardId: snoozeBurst[2].id, duration: 1800)
        #expect(dismissedBannerIds(snoozeEffects) == Set(snoozeBurst.map(\.id)))
        #expect(snoozeHarness.engine.visibleCount == 0)
        #expect(snoozeHarness.engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == snoozeBurst.reversed().map(\.id))
    }

    @Test("F-09: attachment promotion while paused emits notifyActiveCountChanged without sound or promotion banner alert")
    func attachmentPromotionWhilePausedNotifiesCountChanged() {
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .banner,
            filterMode: .dmAndMentionOnly,
            mentionKeywords: ["@김개발"],
            isPaused: false,
            playSoundOnHighPriority: true
        ))
        let now = h.clock.now()
        let botNote = makeNotif(
            recId: 700,
            title: "모니터링방",
            body: "Jenkins: [배포] 빌드 알림",
            deliveredDate: now,
            channelId: "101"
        )
        #expect(botNote.priority == .bot)
        _ = h.engine.show(botNote)
        #expect(h.engine.pendingFilteredForEnrichment[botNote.id]?.awaitingAttachment == true)

        _ = h.store.update { $0.isPaused = true }
        let result = h.engine.applyAttachment(
            notificationId: botNote.id,
            channelId: "101",
            attachment: NotificationAttachment(
                title: "확인 요청",
                text: "@김개발 확인 부탁드립니다",
                titleLink: nil,
                colorHex: nil
            )
        )
        #expect(result.applied == false)
        #expect(result.effects.contains(.notifyActiveCountChanged(0)))
        #expect(!result.effects.contains(.notifyPromotedToMention))
        #expect(!result.effects.contains { if case .playHighPrioritySound = $0 { return true }; return false })
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
    }

    @Test("F-10: snoozing a coalesced banner uses latest title/VIP and preserves any known channelId")
    func snoozingCoalescedBannerUsesLatestMetadataAndPreservesChannelId() throws {
        // 1. Renamed room sharing channelId: snoozing older banner uses latest title.
        let h1 = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let now = h1.clock.now()
        let b1 = makeNotif(recId: 1, title: "Old Title", body: "김: 첫 번째", deliveredDate: now, channelId: "100")
        let b2 = makeNotif(recId: 2, title: "New Title", body: "박: 두 번째", deliveredDate: now.addingTimeInterval(5), channelId: "100")
        _ = h1.engine.showBatch([b1, b2], bypassFilter: false)
        _ = h1.engine.snoozeCard(cardId: b1.id, duration: 600)
        let snoozed1 = try #require(h1.engine.snapshot.snoozedCards.first?.card)
        #expect(snoozed1.title == "New Title")
        #expect(snoozed1.channelId == "100")

        // 2. Title-coalesced room: snoozing older nil-channelId banner preserves newer channelId.
        let h2 = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let a1 = makeNotif(recId: 3, title: "방 이름", body: "김: 첫 번째", deliveredDate: now, channelId: nil)
        let a2 = makeNotif(recId: 4, title: "방 이름", body: "박: 두 번째", deliveredDate: now.addingTimeInterval(5), channelId: "100")
        _ = h2.engine.showBatch([a1, a2], bypassFilter: false)
        _ = h2.engine.snoozeCard(cardId: a1.id, duration: 600)
        let snoozed2 = try #require(h2.engine.snapshot.snoozedCards.first?.card)
        #expect(snoozed2.channelId == "100")

        // 3. Title-coalesced room: snoozing newer nil-channelId banner preserves older channelId.
        let h3 = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let r1 = makeNotif(recId: 11, title: "방 이름", body: "김: 첫 번째", deliveredDate: now, channelId: "100")
        let r2 = makeNotif(recId: 12, title: "방 이름", body: "박: 두 번째", deliveredDate: now.addingTimeInterval(5), channelId: nil)
        _ = h3.engine.showBatch([r1, r2], bypassFilter: false)
        _ = h3.engine.snoozeCard(cardId: r2.id, duration: 600)
        let snoozed3 = try #require(h3.engine.snapshot.snoozedCards.first?.card)
        #expect(snoozed3.channelId == "100")
    }

    @Test("F-11: hidden banner stack suppresses updateBanner on backfill and preview attachment")
    func hiddenBannerStackSuppressesUpdateBanner() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let now = h.clock.now()
        let unknownBanner = makeNotif(recId: 101, title: "미확인방", body: "김: 안녕", deliveredDate: now, channelId: nil)
        let knownBanner = makeNotif(recId: 102, title: "확인방", body: "박: 첨부", deliveredDate: now.addingTimeInterval(1), channelId: "202")
        _ = h.engine.showBatch([unknownBanner, knownBanner], bypassFilter: false)
        _ = h.engine.setBannerStackHidden(true)

        let backfillEffects = h.engine.backfillChannelId(title: "미확인방", channelId: "101").effects
        #expect(!backfillEffects.contains { if case .updateBanner = $0 { return true }; return false })

        let attachEffects = h.engine.applyAttachment(
            notificationId: knownBanner.id,
            channelId: "202",
            attachment: NotificationAttachment(
                title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1, 2, 3])
            )
        ).effects
        #expect(!attachEffects.contains { if case .updateBanner = $0 { return true }; return false })

        let revealed = h.engine.setBannerStackHidden(false)
        let shownIds = revealed.compactMap { if case .showBanner(let item) = $0 { return (item.id, item.channelId, item.attachment?.previewData) }; return nil }
        #expect(shownIds.contains { $0.0 == unknownBanner.id && $0.1 == "101" })
        #expect(shownIds.contains { $0.0 == knownBanner.id && $0.2 == Data([1, 2, 3]) })
    }
}
