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

private final class StubRoomDirectory: RoomDirectoryPort {
    var onRoomsRead: (@Sendable ([RoomReadReceipt], String?, UInt64, Bool) -> Void)?
    var accountGeneration: UInt64?
    var ruleRooms: [RoomRuleOption] = []

    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        tenantHost == nil || accountGeneration == self.accountGeneration
    }
    func simulateRead() -> SimulatedChannelRead? { nil }
}

/// Server identity for fixtures that do not care which room or sequence they use.
private enum FixtureRoom {
    private static let state = Mutex()

    private final class Mutex: @unchecked Sendable {
        let lock = NSLock()
        var rooms: [String: String] = [:]
        var sequence: Int64 = 0
    }

    /// Default fixture ID for tests that only exercise one room per label.
    static func id(titled title: String) -> String {
        state.lock.withLock {
            if let id = state.rooms[title] { return id }
            let id = String(7_000_000 + state.rooms.count)
            state.rooms[title] = id
            return id
        }
    }

    /// Later messages get larger sequences; a repeated sequence would be the same message.
    static func nextSequence() -> Int64 {
        state.lock.withLock {
            state.sequence += 1
            return state.sequence
        }
    }
}

@Suite("BoardEngine State Machine")
struct BoardEngineTests {
    @Test("A room read retires that account's messages up to its sequence")
    func roomReadRetiresThroughSequence() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let start = h.clock.now()
        func item(_ seq: Int64, room: String) -> DoorayNotification {
            var item = DoorayNotification(
                title: "방 \(room)", subtitle: nil, body: "기록 \(room)-\(seq)", priority: .group,
                deliveredDate: start.addingTimeInterval(TimeInterval(seq)), isTest: false, channelId: room, channelSeq: seq
            )
            item.roomReadAccountGeneration = 0
            return item
        }
        for next in [item(5, room: "101"), item(6, room: "101"), item(5, room: "102"), item(5, room: "103")] {
            h.engine.show(next)
        }
        func visible() -> Set<String> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.body)) }

        h.engine.markRoomsRead([
            RoomReadReceipt(channelId: "101", through: 5),
            // A room listed without a read position proves nothing.
            RoomReadReceipt(channelId: "102", through: nil),
            RoomReadReceipt(channelId: "103", through: 4),
        ], tenantHost: nil, accountGeneration: 0)
        #expect(visible() == ["기록 101-6", "기록 102-5", "기록 103-5"])

        h.engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 6)], tenantHost: "other.invalid", accountGeneration: 0)
        #expect(visible().contains("기록 101-6"))
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: 6)], tenantHost: nil, accountGeneration: 0)
        #expect(visible() == ["기록 102-5", "기록 103-5"])
        #expect(h.logger.messages.contains { $0.contains("event=readRemoved") && $0.contains("reason=roomRead") && $0.contains("seq=6") })
    }

    @Test("Paused arrivals leave the queue once their room is read through them",
          arguments: DisplayMode.allCases, [false, true])
    func pausedCatchUpUsesRoomSequence(mode: DisplayMode, fullRead: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll, isPaused: true))
        let start = h.clock.now()
        func message(_ seq: Int64, room: String = "101") -> DoorayNotification {
            var item = DoorayNotification(
                title: "Room \(room)", subtitle: nil, body: "Message \(room)-\(seq)", priority: .group,
                deliveredDate: start.addingTimeInterval(TimeInterval(seq)), isTest: false, channelId: room, channelSeq: seq
            )
            item.roomReadAccountGeneration = 0
            return item
        }
        let read = message(10)
        let newer = message(11)
        let otherRoom = message(10, room: "102")
        h.engine.showBatch([read, newer, otherRoom])
        try #require(h.engine.snapshot.pausedArrivalCount == 3)

        h.engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: fullRead ? 11 : 10)],
                               tenantHost: nil, accountGeneration: 0)
        try #require(h.engine.snapshot.pausedArrivalCount == (fullRead ? 1 : 2))

        h.store.update { $0.isPaused = false }
        h.engine.openPausedArrivals()
        let visible = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(Set(visible.map(\.id)) == (fullRead ? [otherRoom.id] : [otherRoom.id, newer.id]))
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
    }

    @Test("Rooms that share a title each follow their own reads")
    func sameTitleRoomsFollowTheirOwnReads() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let start = h.clock.now()
        func message(_ n: Int64, room: String, seq: Int64) -> DoorayNotification {
            var item = DoorayNotification(
                title: "홍길동", subtitle: nil, body: "기록 \(n)", priority: .group,
                deliveredDate: start.addingTimeInterval(TimeInterval(n)), isTest: false, channelId: room, channelSeq: seq
            )
            item.roomReadAccountGeneration = 0
            return item
        }
        for next in [message(1, room: "201", seq: 5), message(2, room: "202", seq: 9), message(4, room: "202", seq: 10)] {
            h.engine.show(next)
        }
        func visible() -> Set<String> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.body)) }
        try #require(h.engine.snapshot.cards.count == 2)

        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 6)], tenantHost: nil, accountGeneration: 0)
        #expect(visible() == ["기록 2", "기록 4"])

        // The read above covers this message, which the server delivers afterwards.
        h.engine.show(message(3, room: "201", seq: 6))
        #expect(visible() == ["기록 2", "기록 4"])
        #expect(h.logger.messages.contains { $0.contains("event=filtered") && $0.contains("reason=alreadyRead") && $0.contains("seq=6") })
        #expect(h.engine.snapshot.recentNotifications.contains { $0.body == "기록 3" })
    }

    @Test("A message that arrives after its room was read through it is kept only for replay",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func messageReadBeforeArrivalIsKeptForReplay(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll))
        let now = h.clock.now()
        let tenant = "alpha.example"
        func message(_ n: Int64, room: String, seq: Int64, host: String = tenant) -> DoorayNotification {
            var item = DoorayNotification(
                title: "Shared", subtitle: nil, body: "Message \(n)", priority: .group,
                deliveredDate: now.addingTimeInterval(TimeInterval(n)), isTest: false, channelId: room, channelSeq: seq
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = 0
            return item
        }
        func visible() -> Set<UUID> {
            Set((mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)).map(\.id))
        }
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 5)], tenantHost: tenant, accountGeneration: 0)
        // A stale position does not move the room back.
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 4)], tenantHost: tenant, accountGeneration: 0)

        let read = message(1, room: "201", seq: 5)
        let unread = message(2, room: "201", seq: 6)
        let otherRoom = message(3, room: "202", seq: 5)
        let otherTenant = message(4, room: "201", seq: 5, host: "beta.example")
        let deliveries = [read, unread, otherRoom, otherTenant]
        h.engine.showBatch(deliveries)
        #expect(visible() == [unread.id, otherRoom.id, otherTenant.id])
        #expect(h.engine.snapshot.recentNotifications.contains { $0.id == read.id })

        h.engine.replayNotification(id: read.id)
        #expect(visible() == Set(deliveries.map(\.id)))
        // The same position again does not take back what the user asked to see.
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 5)], tenantHost: tenant, accountGeneration: 0)
        h.engine.show(read)
        #expect(visible() == Set(deliveries.map(\.id)))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func explicitReplaySurvivesRepeatedRead(mode: DisplayMode, threadReply: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll))
        let now = h.clock.now()
        let title = threadReply ? "Room | Topic" : "Room"
        let thread = threadReply ? ThreadIdentity(channelId: "201", parentRoom: "Room", topic: "Topic") : nil
        func item(_ sequence: Int64) -> DoorayNotification {
            var notification = DoorayNotification(
                title: title, subtitle: nil, body: "Message \(sequence)",
                deliveredDate: now.addingTimeInterval(TimeInterval(sequence)), isTest: false,
                channelId: "201", thread: thread, channelSeq: sequence
            )
            notification.roomReadAccountGeneration = 0
            return notification
        }
        func markRead(through sequence: Int64) {
            if threadReply {
                h.engine.markThreadRead(channelId: "201", through: sequence, accountGeneration: 0)
            } else {
                h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: sequence)], tenantHost: nil, accountGeneration: 0)
            }
        }
        func visible() -> [DoorayNotification] {
            mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        }

        let replayed = item(5)
        let readLater = item(6)
        h.engine.showBatch([replayed, readLater])
        h.engine.dismissAll()
        markRead(through: 5)
        h.engine.replayNotification(id: replayed.id)
        h.engine.replayNotification(id: readLater.id)
        try #require(Set(visible().map(\.id)) == [replayed.id, readLater.id])

        markRead(through: 5)
        #expect(Set(visible().map(\.id)) == [replayed.id, readLater.id])

        // An advancing read still applies to what was replayed.
        markRead(through: 6)
        #expect(visible().isEmpty)
    }

    @Test("A room read applies only to the account that received the message", arguments: [DisplayMode.dedicatedBoard, .banner])
    func roomReadKeepsItsAccount(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .priorityAll))
        let host = "tenant.example"
        let now = h.clock.now()
        func message(_ n: Int64, generation: UInt64, room: String = "201", seq: Int64) -> DoorayNotification {
            var item = DoorayNotification(
                title: "Shared", subtitle: nil, body: "Message \(n)", priority: .group,
                deliveredDate: now, isTest: false, channelId: room, channelSeq: seq
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            return item
        }
        func visible() -> Set<UUID> {
            Set((mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)).map(\.id))
        }

        let previous = message(1, generation: 0, seq: 50)
        let currentRead = message(2, generation: 1, seq: 50)
        let currentUnread = message(3, generation: 1, seq: 80)
        let otherRoom = message(4, generation: 1, room: "202", seq: 50)
        h.engine.showBatch([previous, currentRead, currentUnread, otherRoom])
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 50)], tenantHost: host, accountGeneration: 1)
        #expect(visible() == [previous.id, currentUnread.id, otherRoom.id])

        // The account that was replaced can no longer report reads.
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "201", through: 100)], tenantHost: host, accountGeneration: 0)
        #expect(visible() == [previous.id, currentUnread.id, otherRoom.id])
    }

    @Test
    func threadReadDoesNotSuppressAnotherAccountsReply() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let host = "tenant.example"
        let thread = ThreadIdentity(channelId: "400", parentRoom: "Builds", topic: "Deploy")
        h.engine.markThreadRead(channelId: thread.channelId, through: 100, tenantHost: host, accountGeneration: 0)
        func reply(_ seq: Int64, generation: UInt64) -> DoorayNotification {
            var item = DoorayNotification(
                title: "Builds › Deploy", subtitle: nil, body: "Reply \(seq)", priority: .group,
                deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
                thread: thread, channelSeq: seq
            )
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            return item
        }
        func visible() -> Set<UUID> { Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)) }
        let previousUnread = reply(101, generation: 0)
        let currentRead = reply(20, generation: 1)
        let currentUnread = reply(21, generation: 1)
        h.engine.showBatch([reply(20, generation: 0), previousUnread, currentRead, currentUnread])
        #expect(visible() == [previousUnread.id, currentRead.id, currentUnread.id])

        h.engine.markThreadRead(channelId: thread.channelId, through: 20, tenantHost: host, accountGeneration: 1)
        #expect(visible() == [previousUnread.id, currentUnread.id])

        h.engine.replayNotification(id: currentRead.id)
        #expect(visible().contains(currentRead.id))
    }

    enum FoldedRead {
        case room, thread
    }

    @Test(arguments: [FoldedRead.room, .thread])
    func readScopesIndividualFoldedReceipts(kind: FoldedRead) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
        let room = "400"
        let host = "tenant.example"
        var previous = makeNotif(title: "Builds", body: "GitHub Bot: Build completed.",
                                 deliveredDate: h.clock.now(), channelId: room, channelSeq: 4)
        var current = makeNotif(title: previous.title, body: previous.body,
                                deliveredDate: previous.deliveredDate.addingTimeInterval(1), channelId: room, channelSeq: 5)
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
        case .room:
            h.engine.markRoomsRead([RoomReadReceipt(channelId: room, through: 5)], tenantHost: host, accountGeneration: 1)
        case .thread:
            h.engine.markThreadRead(channelId: room, through: 5, tenantHost: host, accountGeneration: 1)
        }

        let remaining = h.engine.snapshot.cards.flatMap(\.messages)
        #expect(remaining.map(\.id) == [previous.id])
        #expect(remaining.map(\.repeatCount) == [1])
        #expect(remaining.map(\.deliveredDate) == [previous.deliveredDate])
    }

    @Test("A message opens its room only for the account that received it",
          arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func roomRoutingStaysWithDeliveryAccount(mode: DisplayMode, sameRoom: Bool) throws {
        let host = "example.dooray.com"
        let previousRoom = "101"
        let currentRoom = sameRoom ? previousRoom : "202"
        let directory = StubRoomDirectory()
        directory.accountGeneration = 0
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: mode, filterMode: .priorityAll, doorayMemberId: "300", useDeepLinkOnCardClick: true
        ), roomDirectory: directory)
        func message(_ seq: Int64, generation: UInt64, channelId: String) -> DoorayNotification {
            var item = makeNotif(title: "Ops", body: "Delivery \(seq)",
                                 deliveredDate: h.clock.now().addingTimeInterval(Double(seq)), channelId: channelId, channelSeq: seq)
            item.tenantHost = host
            item.roomReadAccountGeneration = generation
            return item
        }
        func target(_ id: UUID) throws -> UUID {
            if mode == .banner { return id }
            return try #require(h.engine.snapshot.cards.first { $0.messages.contains { $0.id == id } }).id
        }

        let previous = message(1, generation: 0, channelId: previousRoom)
        h.engine.show(previous)
        let previousTarget = try target(previous.id)
        #expect(h.engine.cardRoomOpening(cardId: previousTarget).click)

        directory.accountGeneration = 1
        let current = message(2, generation: 1, channelId: currentRoom)
        h.engine.show(current)

        #expect(!h.engine.cardRoomOpening(cardId: previousTarget).click)
        let oldAction: BoardEffect = mode == .banner
            ? .executeBannerActivation(.activateMessenger, notificationId: previous.id)
            : .executeActivation(.activateMessenger)
        #expect(h.engine.activateNotification(notificationId: previous.id) == [oldAction])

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
    func recalledMessageOpensOnlyForItsAccount() throws {
        let host = "example.dooray.com"
        let directory = StubRoomDirectory()
        directory.accountGeneration = 1
        let h = makeHarness(settings: SettingsSnapshot(doorayMemberId: "300", useDeepLinkOnCardClick: true),
                            roomDirectory: directory)
        var old = makeNotif(title: "Ops", body: "Archived delivery", deliveredDate: h.clock.now(), channelId: "202")
        old.tenantHost = host
        old.roomReadAccountGeneration = 0
        var current = makeNotif(title: old.title, body: "Current delivery", deliveredDate: h.clock.now(), channelId: "202")
        current.tenantHost = host
        current.roomReadAccountGeneration = 1
        let options = [old, current]
        let url = try #require(StubDeepLinkResolver().buildChannelURL(channelId: "202", memberId: "300"))
        #expect(h.engine.activateNotification(notificationId: old.id, fallbackCandidates: options)
                == [.executeActivation(.activateMessenger)])
        #expect(h.engine.activateNotification(notificationId: current.id, fallbackCandidates: options)
                == [.executeActivation(.openDeepLink(url))])
        h.engine.replayNotification(id: old.id, fallbackCandidates: options)
        #expect(h.engine.snapshot.isNotificationVisible(old))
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

    @Test(arguments: ["board", "banner", "history"], ["selected", "switched", "resolver changed"])
    func notificationActivationUsesOrigin(surface: String, scenario: String) throws {
        let resolver = SwitchingDeepLinkResolver()
        let directory = StubRoomDirectory()
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: surface == "board" ? .dedicatedBoard : .banner,
                doorayMemberId: "123456", useDeepLinkOnCardClick: true
            ),
            deepLinkResolver: resolver, roomDirectory: directory
        )
        var item = makeNotif(title: "Weekly Updates", body: "Alex: Schedule posted",
                             deliveredDate: h.clock.now(), channelId: "901")
        item.tenantHost = "alpha.example"
        h.engine.show(item)
        let target = surface == "board" ? try #require(h.engine.snapshot.cards.first?.id) : item.id
        if surface == "history" { h.engine.dismissBanner(notificationId: item.id) }
        if scenario == "switched" { resolver.apiHost = "beta.example" }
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

    @Test("A notification opens its own room, else its thread's parent room, else only Messenger",
          arguments: ["board", "banner", "history"],
          ["test without a room", "test with a room", "test reply with only a parent room", "server message"])
    func activationOpensTheRoomTheNotificationNames(surface: String, scenario: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: surface == "board" ? .dedicatedBoard : .banner,
            doorayMemberId: "123456", useDeepLinkOnCardClick: true
        ))
        let isTest = scenario != "server message"
        let room: String? = switch scenario {
        case "test with a room": "902"
        case "server message": "901"
        default: nil
        }
        var item = makeNotif(title: "Weekly Updates", body: "Schedule posted",
                             deliveredDate: h.clock.now(), isTest: isTest, channelId: room)
        if scenario == "test reply with only a parent room" {
            item.thread = ThreadIdentity(channelId: "903", parentChannelId: "900", parentRoom: "Weekly Updates", topic: "Notes")
        }
        let destination = room ?? item.thread?.parentChannelId
        h.engine.show(item, bypassFilter: isTest)

        let target = surface == "board" ? try #require(h.engine.snapshot.cards.first?.id) : item.id
        if surface == "history" {
            try #require(h.engine.bannerNotifications.contains { $0.id == item.id })
            h.engine.dismissBanner(notificationId: item.id)
        }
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
          ["same room", "renamed room", "same room number in another tenant", "another room with the same title"])
    func groupingAndDismissalFollowTheRoom(mode: DisplayMode, scenario: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let title = "Weekly Updates"
        var first = makeNotif(title: title, body: "Alex: Schedule posted", deliveredDate: h.clock.now(), channelId: "901")
        var second = makeNotif(title: scenario == "renamed room" ? "Weekly Notes" : title, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1),
                               channelId: scenario == "another room with the same title" ? "902" : "901")
        first.tenantHost = "alpha.example"
        second.tenantHost = scenario == "same room number in another tenant" ? "beta.example" : "alpha.example"
        h.engine.showBatch([first, second])
        let sameOrigin = scenario == "same room" || scenario == "renamed room"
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

    @Test
    func threadConfirmationOnlyUpdatesMessagesFromItsTenant() throws {
        let resolver = SwitchingDeepLinkResolver()
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard), deepLinkResolver: resolver)
        let title = "Weekly Updates | Notes"
        var first = makeNotif(title: title, body: "Alex: Schedule posted", deliveredDate: h.clock.now(), channelId: "901")
        first.tenantHost = "alpha.example"
        h.engine.show(first)

        resolver.apiHost = "beta.example"
        h.engine.confirmThreads([ThreadIdentity(channelId: "901", parentRoom: "Weekly Updates", topic: "Notes")],
                                tenantHost: "beta.example")
        #expect(h.engine.snapshot.cards.first?.thread == nil)

        var second = makeNotif(title: title, body: "Blair: Notes published",
                               deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "901")
        second.tenantHost = "beta.example"
        h.engine.show(second)
        let messages = h.engine.snapshot.cards.flatMap(\.messages)
        let old = try #require(messages.first { $0.id == first.id })
        let current = try #require(messages.first { $0.id == second.id })
        #expect(old.thread == nil)
        #expect(current.isThread)
    }

    @Test(arguments: [true, false])
    func serverStableDeliveryIDsAreTenantScoped(sameOrigin: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let title = "Weekly Updates"
        let body = "Alex: Follow-up"
        var first = makeNotif(title: title, body: body, deliveredDate: h.clock.now(), channelId: "901")
        var second = makeNotif(title: title, body: body,
                               deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "901")
        first.tenantHost = "alpha.example"
        second.tenantHost = sameOrigin ? "alpha.example" : "beta.example"
        first.channelSeq = 42
        second.channelSeq = 42
        h.engine.showBatch([first, second])
        #expect(h.engine.bannerNotifications.count == (sameOrigin ? 1 : 2))
        #expect(h.engine.visibleCount == (sameOrigin ? 1 : 2))
        h.engine.bannerActivationDidSucceed(notificationId: first.id)
        #expect(h.engine.bannerNotifications.map(\.id) == (sameOrigin ? [] : [second.id]))
    }

    @Test("A room without a verified ID cannot be muted", arguments: DisplayMode.allCases)
    func unverifiedRoomCannotBeMuted(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let item = DoorayNotification(title: "Shared Room", subtitle: nil, body: "Current",
                                      deliveredDate: h.clock.now(), isTest: false)
        h.engine.show(item)
        #expect(h.engine.roomMuteTarget(for: item) == nil)
    }

    @Test("Recent room rules keep same-title rooms separate and reject stale account actions",
          arguments: DisplayMode.allCases)
    func roomRulesFollowVerifiedAccount(mode: DisplayMode) throws {
        let resolver = SwitchingDeepLinkResolver()
        let directory = StubRoomDirectory()
        directory.accountGeneration = 1
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode),
                            deepLinkResolver: resolver, roomDirectory: directory)
        let scope = String(repeating: "b", count: 64)
        var item = makeNotif(title: "Shared Room", body: "Alex: Current", deliveredDate: h.clock.now(), channelId: "902")
        item.tenantHost = resolver.apiHost
        item.roomReadAccountGeneration = 1
        item.accountDiscriminator = scope
        h.engine.show(item)
        let target = try #require(h.engine.roomMuteTarget(for: item))
        #expect(target == .conversation("a/\(scope)/902"))

        var other = makeNotif(title: item.title, body: "Another room", deliveredDate: h.clock.now(), channelId: "903")
        other.tenantHost = item.tenantHost
        other.roomReadAccountGeneration = 1
        other.accountDiscriminator = scope
        h.engine.show(other)
        #expect(h.engine.recentRuleRooms.map(\.key) == ["a/\(scope)/903", target.key])

        var renamed = makeNotif(title: "Renamed Room", body: "Same room", deliveredDate: h.clock.now(), channelId: "902")
        renamed.tenantHost = item.tenantHost
        renamed.roomReadAccountGeneration = 1
        renamed.accountDiscriminator = scope
        h.engine.show(renamed)
        #expect(h.engine.recentRuleRooms == [
            RoomRuleOption(key: target.key, title: "Renamed Room"),
            RoomRuleOption(key: "a/\(scope)/903", title: "Shared Room"),
        ])

        h.engine.addVIPChannel(target)
        h.engine.muteRoom(target)
        directory.accountGeneration = 2
        #expect(h.engine.roomMuteTarget(for: item) == nil)
        #expect(h.engine.recentRuleRooms.isEmpty)
        h.engine.removeVIPRule(target)
        h.engine.undoRoomMute(target, temporarily: false)
        h.engine.muteRoom(target)
        h.engine.addVIPChannel(target)
        #expect(h.store.load().hiddenChannelIds.isEmpty)
        #expect(h.store.load().vipChannelIds.isEmpty)
        #expect(h.engine.recentHistory().filter(\.isCurrentlyVisible).map(\.id) == [other.id])
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func explicitRoomMuteOnlyAffectsItsOrigin(mode: DisplayMode, temporary: Bool) throws {
        let resolver = SwitchingDeepLinkResolver()
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode), deepLinkResolver: resolver)
        func item(_ record: Int64, _ host: String, _ title: String, _ channel: String) -> DoorayNotification {
            var notification = makeNotif(title: title, body: "Alex: Note \(record)",
                                         deliveredDate: h.clock.now().addingTimeInterval(Double(record)),
                                         channelId: channel)
            notification.tenantHost = host
            notification.accountDiscriminator = String(repeating: host == "alpha.example" ? "a" : "b", count: 64)
            return notification
        }
        let room = item(1, "alpha.example", "Weekly Updates", "901")
        let alias = item(2, "alpha.example", "Weekly Updates", "902")
        let other = item(3, "beta.example", "Announcements", "901")
        h.engine.showBatch([room, alias, other])

        let target = try #require(h.engine.roomMuteTarget(for: room))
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
            makeNotif(title: "Deployment", body: body,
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
            let unrelated = makeNotif(title: "Other room", body: "Dana: Unrelated note",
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

    @Test(arguments: ["same room", "different room", "different room banner"])
    func arrivalInAnotherRoomWithTheSameTitleLeavesSnoozeAlone(scenario: String) throws {
        let title = "Shared room title"
        let mode: DisplayMode = scenario == "different room banner" ? .banner : .dedicatedBoard
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let existing = makeNotif(title: title, body: "Dana: Earlier note",
                                 deliveredDate: h.clock.now(), channelId: "101")
        h.engine.show(existing)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.snoozeCard(cardId: cardID, duration: 600)
        h.engine.setDisplayMode(mode)
        try #require(h.engine.snapshot.snoozedCards.map(\.card.id) == [cardID])

        let incomingRoom = scenario == "same room" ? "101" : "202"
        let incoming = makeNotif(title: title, body: "Lee: A different note",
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
                title: "Example room", subtitle: nil, body: body,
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

        let attachment = NotificationAttachment(title: "Example photo", text: "Updated detail", titleLink: nil, colorHex: nil)
        #expect(engine.applyAttachment(notificationId: b.id, channelId: "201", attachment: attachment).applied)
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

    enum SnoozedRoomArrival: CaseIterable {
        case unread, renamed, repeated, filtered, paused, otherRoom, otherAccount
    }

    @Test("A new message wakes the snooze of its own room only",
          arguments: [DisplayMode.dedicatedBoard, .banner], SnoozedRoomArrival.allCases)
    func arrivalWakesSnoozeOfItsRoom(mode: DisplayMode, arrival: SnoozedRoomArrival) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, toastDuration: 0, mutedKeywords: ["Exclude this note"]))
        let engine = h.engine
        func notification(_ sequence: Int64, channel: String = "201", generation: UInt64 = 0,
                          title: String = "Example Room", body: String? = nil) -> DoorayNotification {
            var message = DoorayNotification(title: title, subtitle: nil, body: body ?? "Note \(sequence)", sender: "Sender",
                                             priority: .group, deliveredDate: h.clock.now(), isTest: false,
                                             channelId: channel, channelSeq: sequence)
            message.roomReadAccountGeneration = generation
            return message
        }
        func active() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        let first = notification(5)
        engine.show(first)
        let snoozeID = mode == .banner ? first.id : try #require(engine.snapshot.cards.first?.id)
        engine.snoozeCard(cardId: snoozeID, duration: 60)
        let original = try #require(engine.snapshot.snoozedCards.first)
        h.clock.advance(by: 1)
        if arrival == .paused { h.store.update { $0.isPaused = true } }

        let next: DoorayNotification = switch arrival {
        case .unread, .paused: notification(6)
        case .renamed: notification(6, title: "New Room Name")
        case .repeated: notification(5)
        case .filtered: notification(6, body: "Exclude this note")
        case .otherRoom: notification(6, channel: "202")
        case .otherAccount: notification(6, generation: 1)
        }
        let effects = engine.show(next)

        if arrival == .unread || arrival == .renamed {
            #expect(engine.snapshot.snoozedCards.isEmpty)
            #expect(effects.contains(.scheduleNextSnoozeWake(at: nil)))
            #expect(Set(active().map(\.id)) == [first.id, next.id])
            #expect(active().count == 2)
            if mode == .dedicatedBoard { #expect(engine.snapshot.cards.count == 1) }
        } else {
            #expect(engine.snapshot.snoozedCards == [original])
            let isShown = arrival == .otherRoom || arrival == .otherAccount
            #expect(active().map(\.id) == (isShown ? [next.id] : []))
            #expect(presented(effects) == (isShown && mode == .banner ? [next.id] : []))
        }
    }

    @Test(arguments: [false, true])
    func arrivalRestoresPinnedSnoozedBannerOnlyWithBoardCapacity(fullBoard: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, toastDuration: 0))
        let engine = h.engine
        var first = makeNotif(title: "Example Room", body: "Sender: Earlier note",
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
        var receipt = makeNotif(title: first.title, body: "Sender: Later note", deliveredDate: h.clock.now(),
                                channelId: "201", channelSeq: 6)
        receipt.roomReadAccountGeneration = 0

        let effects = engine.show(receipt)
        #expect(Set(presented(effects)) == (fullBoard ? [receipt.id] : [receipt.id, first.id]))
        #expect(Set(engine.bannerNotifications.map(\.id)) == (fullBoard ? [receipt.id] : [receipt.id, first.id]))
        #expect(engine.snapshot.snoozedCards == (fullBoard ? [original] : []))
        #expect(Set(engine.snapshot.cards.map(\.id)) == (fullBoard ? pins : pins.union([firstCard])))
        #expect(engine.snapshot.cards.allSatisfy { $0.isPinned })
    }

    @Test func replayOverflowDoesNotInventReceipts() throws {
        let h = makeHarness()
        let items = (1...9).map { i in
            DoorayNotification(
                title: "Demo", subtitle: nil, body: "Notice \(i)",
                deliveredDate: h.clock.now().addingTimeInterval(Double(i)), isTest: false, channelId: "201",
                channelSeq: Int64(i)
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
        let old = makeNotif(title: "Example", body: "Sender: Old",
                            deliveredDate: initial, channelId: "201")
        h.engine.show(old)
        h.clock.advance(by: 10 * 60)
        let freshCount = scenario == .visibleOnly ? 7 : 8
        let fresh = (1...freshCount).map { index in
            makeNotif(title: old.title, body: "Sender: Fresh \(index)",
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

    @Test("A picture that arrives later changes neither which messages are shown, their order, nor their priority",
          arguments: UnreadCapacityCase.allCases)
    func latePictureLeavesFilterOrderAndPriorityAlone(scenario: UnreadCapacityCase) throws {
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .priorityAll, mentionKeywords: ["@김개발"],
            playSoundOnHighPriority: true, mutedKeywords: ["[ad]"]
        ))
        let initial = h.clock.now()
        let siblingCount = scenario == .visibleOnly ? 7 : 8
        let siblings = (1...siblingCount).map { index in
            makeNotif(title: "Example", body: "Sender: Message \(index)",
                      deliveredDate: initial.addingTimeInterval(Double(index)), channelId: "201")
        }
        let target = makeNotif(title: "Example", body: "사진을 보냈습니다.",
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
            attachment: NotificationAttachment(title: "[ad] Renewal", text: "@김개발 확인", titleLink: nil, colorHex: nil)
        )
        #expect(result.applied)
        #expect(!result.effects.contains(.playHighPrioritySound))
        let after = try #require(h.engine.snapshot.cards.first)
        #expect(after.totalMessageCount == siblingCount + 1)
        #expect(after.messages.map(\.id) == before.messages.map(\.id))
        #expect(after.messages.map(\.priority) == before.messages.map(\.priority))
        #expect(after.messages.first { $0.id == target.id }?.attachment?.title == "[ad] Renewal")
    }

    @Test func partialRoomReadPreservesNewerOverflowAfterReplay() throws {
        let h = makeHarness()
        let items = (1...9).map { index in
            makeNotif(title: "Example", body: "Sender: Message \(index)",
                      deliveredDate: h.clock.now().addingTimeInterval(Double(index)), channelId: "201", account: 0)
        }
        h.engine.showBatch(items)
        h.engine.replayNotification(id: items[0].id)
        let before = try #require(h.engine.snapshot.cards.first)
        try #require(before.totalMessageCount == 9)
        try #require(Set(before.messages.map(\.id)) == Set(([items[0]] + items.dropFirst(2)).map(\.id)))

        readRoom(h.engine, "201", through: items[0].channelSeq)

        let after = try #require(h.engine.snapshot.cards.first)
        #expect(after.messages.allSatisfy { $0.deliveredDate > items[0].deliveredDate })
        #expect(after.totalMessageCount == 8)
        #expect(h.engine.snapshot.recentNotifications.map(\.id) == items.reversed().map(\.id))
        h.engine.markAllRead()
        #expect(h.engine.snapshot.cards.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func bannerRecallOnlyShowsDisappearedAlerts(dismissOlder: Bool, hideStack: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let time = h.clock.now()
        let older = makeNotif(title: "Older", body: "Sender: first", deliveredDate: time, channelId: "100")
        let newer = makeNotif(title: "Newer", body: "Sender: second", deliveredDate: time.addingTimeInterval(1), channelId: "200")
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

    @Test func recentVisibilityFollowsThePresentedBanners() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let now = h.clock.now()
        let older = makeNotif(title: "Older", body: "Sender: first", deliveredDate: now, channelId: "100")
        let newer = makeNotif(title: "Newer", body: "Sender: second", deliveredDate: now.addingTimeInterval(1), channelId: "200")
        h.engine.show(older)
        h.engine.dismissBanner(notificationId: older.id)
        h.engine.show(newer)

        try #require(h.engine.bannerNotifications.map(\.id) == [newer.id])
        let localHistory = h.engine.recentHistory()
        try #require(localHistory.map(\.id) == [newer.id, older.id])
        #expect(localHistory.map(\.isCurrentlyVisible) == [true, false])
        #expect(h.engine.recentHistory(presentedBanners: []).map(\.isCurrentlyVisible) == [false, false])

        #expect(h.engine.recentHistory(presentedBanners: [newer]).map(\.isCurrentlyVisible) == [true, false])
        #expect(h.engine.nextDisappearedReplayCandidate()?.id == older.id)
        #expect(presented(h.engine.replayNotification(id: older.id)) == [older.id])
    }

    @Test(arguments: [true, false])
    func openTopPriorityInBannerModePrefersUnreadBoardDM(retainDM: Bool) throws {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, doorayMemberId: "123456", useDeepLinkOnCardClick: true)
        )
        let now = h.clock.now()
        let dm = makeNotif(title: "이디자인", body: "안 읽은 DM", deliveredDate: now, channelId: "2021")
        h.engine.show(dm)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        _ = h.engine.setDisplayMode(.banner)
        if !retainDM { _ = h.engine.dismissCard(cardId: cardID) }
        let group = makeNotif(title: "일반방", body: "박리드: 새 알림",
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
        let group = DoorayNotification(title: "Project", subtitle: nil, body: "New message", priority: .group,
                                       deliveredDate: h.clock.now(), isTest: false, channelId: "2022", channelSeq: 1)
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
        let message = makeNotif(title: "Example", body: "Sender: Report",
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
        #expect(engine.snapshot.cards.isEmpty)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner],
          ["Run `key: value`", "Run ``key: value``", "Run ```key: value```", "Run ````key: value````"])
    func inlineCodeColonKeepsSenderlessDMVisible(mode: DisplayMode, body: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       includeChannelMention: false, mentionKeywords: []))
        let item = makeNotif(title: "Mina", body: body, deliveredDate: h.clock.now())
        let group = makeNotif(title: "Release Room", body: "Alex: \(body)", deliveredDate: h.clock.now())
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

    @Test("A thread reply passes the mention filter only when its text or attachment mentions the user",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func threadAttachmentMentionPassesTheMentionFilter(mode: DisplayMode) {
        let rule = MentionRule(keywords: ["@담당"])
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: rule.keywords))
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        func reply(_ seq: Int64, attachment: NotificationAttachment?) -> DoorayNotification {
            NotificationClassifier.makeNotification(
                title: "Example | Topic", subtitle: nil, body: "Review the release", deliveredDate: h.clock.now(),
                isTest: false, channelId: thread.channelId, attachment: attachment, rule: rule,
                explicitSender: "Sender", thread: thread, channelSeq: seq
            )
        }
        let plain = reply(1, attachment: nil)
        let mentioning = reply(2, attachment: NotificationAttachment(title: nil, text: "@담당 확인 요청", titleLink: nil, colorHex: nil))
        h.engine.showBatch([plain, mentioning])

        let visible = mode == .banner ? h.engine.bannerNotifications : h.engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.id) == [mentioning.id])
        #expect(visible.first?.priority == .mention)
    }

    enum HandledReply: CaseIterable {
        case dismissed, cleared, threadRead, allRead
    }

    @Test("A reply the user already handled does not come back when the server delivers it again",
          arguments: [DisplayMode.dedicatedBoard, .banner], HandledReply.allCases)
    func repeatedDeliveryDoesNotReviveHandledReply(mode: DisplayMode, handled: HandledReply) throws {
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        func reply() -> DoorayNotification {
            DoorayNotification(
                title: "Example | Topic", subtitle: nil, body: "Review", sender: "Sender", priority: .mention,
                deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 1
            )
        }
        let first = reply()
        h.engine.show(first)
        try #require(h.engine.visibleCount == 1)

        switch handled {
        case .dismissed:
            if mode == .banner {
                h.engine.dismissBanner(notificationId: first.id)
            } else {
                h.engine.dismissCard(cardId: try #require(h.engine.snapshot.cards.first?.id))
            }
        case .cleared:
            h.engine.dismissAll()
        case .threadRead:
            h.engine.markThreadRead(channelId: thread.channelId, through: 1)
        case .allRead:
            h.engine.markAllRead()
        }
        try #require(h.engine.visibleCount == 0)

        let effects = h.engine.show(reply())
        #expect(h.engine.visibleCount == 0)
        #expect(presented(effects).isEmpty)
        #expect(!effects.contains(.playHighPrioritySound))
        #expect(h.engine.snapshot.recentNotifications.map(\.id) == [first.id])
        #expect(h.logger.messages.contains { $0.contains("event=filtered") && $0.contains("reason=repeatedDelivery") })
    }

    @Test(arguments: DisplayMode.allCases, [FilterMode.humanOnly, .priorityAll])
    func pausedCatchUpHonorsBroadcastFilter(mode: DisplayMode, filter: FilterMode) throws {
        try checkPausedCatchUpBroadcast(mode: mode, filter: filter, sameBroadcast: true)
        try checkPausedCatchUpBroadcast(mode: mode, filter: filter, sameBroadcast: false)
    }

    private func checkPausedCatchUpBroadcast(mode: DisplayMode, filter: FilterMode, sameBroadcast: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: filter, isPaused: true))
        let first = makeNotif(
            title: "Room A", body: "커스텀알람", deliveredDate: h.clock.now(), channelId: "9101"
        )
        _ = h.engine.show(first)
        try #require(h.engine.snapshot.pausedArrivalCount == 1)
        h.clock.advance(by: 2)
        let second = makeNotif(
            title: "Room B", body: sameBroadcast ? first.body : "별도알람",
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
            title: "\(thread.parentRoom) | \(thread.topic)", subtitle: nil, body: "I reviewed the draft.",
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
            title: "일반채널A", body: "커스텀알람", deliveredDate: h.clock.now(), channelId: "9101"
        )
        let firstEffects = h.engine.show(first)
        if mode == .banner {
            #expect(presented(firstEffects) == [first.id])
        }
        #expect(h.engine.visibleCount == 1)
        _ = h.store.update { $0.isPaused = paused }
        h.clock.advance(by: 2)
        let second = makeNotif(
            title: "일반채널B", body: "커스텀알람", deliveredDate: h.clock.now(), channelId: "9102"
        )

        let presentation = h.engine.show(second)
        #expect(h.engine.snapshot.recentNotifications.first { $0.id == first.id }?.priority == .bot)
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(h.engine.visibleCount == 0)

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
        let first = makeNotif(title: "Room A", body: "커스텀알람",
                              deliveredDate: h.clock.now(), channelId: "9101")
        _ = h.engine.show(first)
        #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == [first.id])

        h.clock.advance(by: elapsed)
        h.clock.set(h.clock.now().addingTimeInterval(wallAdjustment))
        let second = makeNotif(title: "Room B", body: first.body,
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
                title: "\(room) | \(thread.topic)", subtitle: nil, body: "커스텀알람",
                deliveredDate: h.clock.now(), isTest: false, channelId: channelId, rule: MentionRule(),
                inferSenderFromBody: false, thread: thread, channelSeq: 3
            )
            item.tenantHost = "tenant.example"
            item.accountDiscriminator = String(repeating: "a", count: 64)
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

    @Test("The same text teaches a broadcast only when it arrives in two rooms", arguments: DisplayMode.allCases, [false, true])
    func broadcastLearningRequiresDistinctRooms(mode: DisplayMode, distinctRoom: Bool) throws {
        let resolver = StubDeepLinkResolver(apiHost: "alpha.example")
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: mode, filterMode: .humanOnly),
            deepLinkResolver: resolver
        )
        let title = "일반채널A"
        let body = "커스텀알람"
        var first = makeNotif(title: title, body: body, deliveredDate: h.clock.now(), channelId: "9101")
        first.tenantHost = resolver.apiHost
        first.accountDiscriminator = String(repeating: "a", count: 64)
        h.engine.show(first, bypassFilter: false)
        try #require(h.engine.visibleCount == 1)
        try #require(h.engine.snapshot.recentNotifications.first?.priority == .dm)

        h.clock.advance(by: 2)
        var second = makeNotif(title: title, body: body, deliveredDate: h.clock.now(),
                               channelId: distinctRoom ? "9102" : "9101")
        second.tenantHost = resolver.apiHost
        second.accountDiscriminator = first.accountDiscriminator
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
            displayMode: .banner, filterMode: .humanOnly, vipChannelIds: ["9101"]
        ))
        let first = makeNotif(title: room, body: "커스텀알람",
                              deliveredDate: h.clock.now(), channelId: "9101")
        h.engine.show(first)
        try #require(h.engine.bannerNotifications.map(\.priority) == [.dm])
        if stackHidden { h.engine.setBannerStackHidden(true) }

        h.clock.advance(by: 2)
        let second = makeNotif(title: "Build room", body: first.cleanBody,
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

    @Test("Threads that share a title keep their own cards and reads")
    func sameTitleThreadsKeepSeparateCards() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let threads = ["9101", "9102"].map { ThreadIdentity(channelId: $0, parentRoom: "Ops", topic: "Status") }
        let replies = zip(["Deploy complete", "Rollback ready"], threads).enumerated().map { index, pair in
            DoorayNotification(title: "Ops | Status", subtitle: nil, body: pair.0,
                               deliveredDate: now.addingTimeInterval(Double(index)), isTest: false,
                               channelId: pair.1.channelId, thread: pair.1, channelSeq: 5)
        }
        engine.showBatch(replies)

        let groups = engine.snapshot.cards.map { $0.messages.map { $0.thread?.channelId } }
        #expect(groups.count == 2 && Set(groups) == Set([["9102"], ["9101"]]))
        engine.markThreadRead(channelId: "9101", through: 5)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [replies[1].id])
        #expect(engine.snapshot.dailyHandledCount == 1)
    }

    @Test(arguments: [true, false], [true, false])
    func latestVerifiedReplyFollowsSequenceAtEqualDates(equalDates: Bool, ascendingArrival: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "Ops", topic: "Status")
        let now = h.clock.now()
        let sequences: [Int64] = ascendingArrival ? [5, 6] : [6, 5]
        for seq in sequences {
            let reply = DoorayNotification(
                title: "Ops | Status", subtitle: nil, body: "Reply \(seq)", sender: "Sender",
                deliveredDate: equalDates || seq == 5 ? now : now.addingTimeInterval(1),
                isTest: false, channelId: thread.channelId, thread: thread, channelSeq: seq
            )
            h.engine.show(reply)
        }
        try #require(h.engine.snapshot.cards.count == 1)
        let messages = try #require(h.engine.snapshot.cards.first?.messages)
        #expect(messages.compactMap(\.channelSeq) == [6, 5])
    }

    @Test(arguments: [false, true])
    func snoozedBroadcastDowngradeHonorsHumanFilterAtWake(isVIP: Bool) throws {
        let room = "Deploy room"
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .humanOnly, vipChannelIds: isVIP ? ["9101"] : []
        ))
        let engine = h.engine
        let now = h.clock.now()
        let first = makeNotif(title: room, body: "커스텀알람", deliveredDate: now, channelId: "9101")
        let second = makeNotif(title: "Build room", body: first.cleanBody,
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

    @Test(arguments: DisplayMode.allCases)
    func mutingOneRoomLeavesSameTitleSnoozesIntact(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let first = makeNotif(title: "Shift handover", body: "Alex: Pending",
                              deliveredDate: h.clock.now(), channelId: "9001")
        let second = makeNotif(title: first.title, body: "Blair: Done",
                               deliveredDate: h.clock.now(), channelId: "9002")
        h.engine.showBatch([first, second])
        let firstCardId = try #require(mode == .banner ? first.id : h.engine.snapshot.cards.first {
            $0.channelId == first.channelId
        }?.id)
        let secondCardId = try #require(mode == .banner ? second.id : h.engine.snapshot.cards.first {
            $0.channelId == second.channelId
        }?.id)
        h.engine.snoozeCard(cardId: firstCardId, duration: 60)
        h.engine.snoozeCard(cardId: secondCardId, duration: 60)
        try #require(h.engine.snapshot.snoozedCards.count == 2)

        let target = try #require(h.engine.roomMuteTarget(for: first))
        h.engine.muteRoom(target)
        #expect(h.engine.snapshot.snoozedCards.map(\.card.channelId) == ["9002"])
        let effects = h.engine.wakeAllSnoozedCards()
        if mode == .banner {
            #expect(presented(effects) == [second.id])
        } else {
            #expect(h.engine.snapshot.cards.flatMap(\.messages).map(\.id) == [second.id])
        }
    }

    @Test(arguments: [false, true])
    func temporaryMuteUndoPreservesPhotoPreview(completesWhileMuted: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let item = makeNotif(title: "테스트", body: "사진을 보냈습니다.", deliveredDate: h.clock.now(), channelId: "123")
        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
        try #require(h.engine.show(item).contains(.requestAttachmentEnrichment(notification: item, channelId: "123")))

        if !completesWhileMuted {
            h.engine.applyAttachment(notificationId: item.id, channelId: item.channelId, attachment: preview)
        }
        let target = try #require(h.engine.roomMuteTarget(for: item))
        h.engine.muteRoom(target, duration: 600)
        #expect(h.engine.snapshot.cards.isEmpty)
        if completesWhileMuted {
            h.engine.applyAttachment(notificationId: item.id, channelId: item.channelId, attachment: preview)
            #expect(h.engine.snapshot.cards.isEmpty)
        }

        h.engine.undoRoomMute(target, temporarily: true)
        let restored = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(restored.id == item.id)
        #expect(restored.attachment == preview)
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func dismissedPhotoPreviewIsAvailableOnExplicitRestore(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let item = makeNotif(title: "테스트", body: "사진을 보냈습니다.", deliveredDate: h.clock.now(), channelId: "123")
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

    @Test("A picture is attached only when it names the room of its message", arguments: [true, false])
    func pausedArrivalAcceptsPictureOnlyForItsRoom(wrongRoom: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll, isPaused: true))
        let item = makeNotif(title: "Example", body: "Sender: 사진을 보냈습니다.", deliveredDate: h.clock.now(), channelId: "456")
        try #require(h.engine.show(item).contains(.requestAttachmentEnrichment(notification: item, channelId: "456")))
        try #require(h.engine.snapshot.pausedArrivalCount == 1 && h.engine.snapshot.cards.isEmpty)

        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1, 2, 3]))
        let result = h.engine.applyAttachment(notificationId: item.id, channelId: wrongRoom ? "123" : "456", attachment: preview)
        #expect(result.applied == !wrongRoom)
        h.store.update { $0.isPaused = false }
        h.engine.openPausedArrivals()

        try #require(h.engine.snapshot.pausedArrivalCount == 0)
        let restored = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(restored.id == item.id)
        #expect(restored.attachment == (wrongRoom ? nil : preview))
    }

    enum FilteredPhotoDisposition: CaseIterable {
        case board, banner, pausedBoard, pausedBanner, lockedBanner
    }

    @Test("A picture is requested only once its message is shown", arguments: FilteredPhotoDisposition.allCases, [false, true])
    func filteredPhotoRequestsNoPictureUntilShown(disposition: FilteredPhotoDisposition, alreadyRead: Bool) throws {
        let mode: DisplayMode = disposition == .board || disposition == .pausedBoard ? .dedicatedBoard : .banner
        let paused = disposition == .pausedBoard || disposition == .pausedBanner
        let locked = disposition == .lockedBanner
        let rule = MentionRule(keywords: ["@담당"])
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                       mentionKeywords: rule.keywords, isPaused: paused))
        let engine = h.engine
        var item = makeNotif(title: "Example", body: "Sender: 사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: "123", rule: rule, channelSeq: 7)
        item.roomReadAccountGeneration = 0
        if alreadyRead {
            engine.markRoomsRead([RoomReadReceipt(channelId: "123", through: 7)], tenantHost: nil, accountGeneration: 0)
        }
        try #require(item.priority == .group && item.mediaKind != nil)
        func attachmentRequests(_ effects: [BoardEffect]) -> [BoardEffect] {
            effects.filter { if case .requestAttachmentEnrichment = $0 { return true }; return false }
        }
        func visible() -> [DoorayNotification] {
            mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        }
        let request = BoardEffect.requestAttachmentEnrichment(notification: item, channelId: "123")
        if locked { engine.setScreenLocked(true) }
        #expect(attachmentRequests(engine.show(item)).isEmpty)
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
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func textualAttachmentRevisionReplacesTitleAndText(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let engine = h.engine
        let old = NotificationAttachment(title: "승인 검토", text: "승인 요청",
                                         titleLink: "https://example.com/approve", colorHex: nil)
        let item = makeNotif(title: "Example", body: "Sender: 배포 상태",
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

    @Test("A VIP parent room lets a thread reply past the priority filter unless it is hidden or already read",
          arguments: ["vip", "notVIP", "hidden", "read", "partiallyRead"])
    func vipParentAdmitsUnreadThreadReply(reason: String) {
        let parent = "개발팀"
        let thread = ThreadIdentity(channelId: "9101", parentChannelId: "9100", parentRoom: parent, topic: "운영")
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .banner, filterMode: .dmAndMentionOnly,
            hiddenChannelIds: reason == "hidden" ? ["9100"] : [],
            vipChannelIds: reason == "notVIP" ? [] : ["9100"]
        ))
        let reply = NotificationClassifier.makeNotification(
            title: "개발팀 | 운영", subtitle: nil, body: "배포 결과를 공유합니다.",
            deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
            rule: MentionRule(), explicitSender: "김개발", inferSenderFromBody: false, thread: thread, channelSeq: 2
        )
        if reason == "read" { h.engine.markThreadRead(channelId: thread.channelId, through: 2) }
        if reason == "partiallyRead" { h.engine.markThreadRead(channelId: thread.channelId, through: 1) }

        let isShown = reason == "vip" || reason == "partiallyRead"
        #expect(presented(h.engine.show(reply)) == (isShown ? [reply.id] : []))
        #expect(h.engine.visibleCount == (isShown ? 1 : 0))
        #expect(h.engine.snapshot.recentNotifications.map(\.id) == (isShown || reason == "read" ? [reply.id] : []))
    }

    @Test(arguments: ["스티커를 전송했습니다.", "이테스트: 이미지를 전송했습니다.", "사진을 보냈습니다."])
    func mediaEnrichmentUpdatesVisibleNotification(body: String) {
        for mode in [DisplayMode.dedicatedBoard, .banner] {
            let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
            let item = makeNotif(title: "테스트", body: body, deliveredDate: h.clock.now(), channelId: "123")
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
        for link in links {
            let item = makeNotif(
                title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert", deliveredDate: h.clock.now(), channelId: "123",
                attachment: NotificationAttachment(title: "Incident", text: "Investigate", titleLink: link, colorHex: nil)
            )
            try #require(item.priority == .bot)
            h.engine.show(item)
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
            makeNotif(title: "Example",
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

    @Test(arguments: ["free slot", "dismiss", "read", "manual", "early manual", "mode", "lock", "pause"])
    func snoozedBotWakeAtCapacity(trigger: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let bot = makeNotif(title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                            deliveredDate: h.clock.now(), channelId: "123")
        try #require(bot.priority == .bot)
        h.engine.show(bot)
        h.engine.snoozeCard(cardId: bot.id, duration: 60)
        let snooze = try #require(h.engine.snapshot.snoozedCards.first)
        let dmCount = trigger == "free slot" ? 3 : 4
        let dms = (1...dmCount).map { index in
            makeNotif(title: "Person \(index)", body: "Direct message \(index)",
                      deliveredDate: h.clock.now(), channelId: String(index), account: 0)
        }
        h.engine.showBatch(dms)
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
            effects = readRoom(h.engine, "1")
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

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func lockedDeliveryDoesNotUseSoundCooldown(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, mentionKeywords: ["@담당"],
                                                       playSoundOnHighPriority: true))
        let engine = h.engine
        let rule = MentionRule(keywords: ["@담당"])
        func message(_ id: Int64) -> DoorayNotification {
            makeNotif(title: "Room \(id)", body: "Sender: @담당 Notice",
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
    func lockedPictureArrivalPreservesBannerSnooze(unlockAfterDeadline: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@Demo"]))
        let item = makeNotif(title: "Dooray! News", body: "사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: "1")
        let delivery = h.engine.show(item)
        try #require(delivery.contains(.requestAttachmentEnrichment(notification: item, channelId: "1")))
        h.engine.snoozeCard(cardId: item.id, duration: 60)
        let original = try #require(h.engine.snapshot.snoozedCards.first)
        h.engine.setScreenLocked(true)
        let attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))

        let result = h.engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
        #expect(result.applied)
        #expect(result.effects.isEmpty)
        #expect(h.engine.snapshot.cards.isEmpty)
        let queued = try #require(h.engine.snapshot.snoozedCards.first)
        #expect(queued.id == original.id)
        #expect(queued.wakeAt == original.wakeAt)
        #expect(queued.card.messages.first?.priority == item.priority)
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
        #expect(h.engine.bannerNotifications.first?.attachment == attachment)
        #expect(h.scheduler.pendingCount == 0)
        #expect(h.engine.wakeDueSnoozedCards().isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func wakeAllKeepsOverflowInSnooze(hidden: Bool, overdue: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let items = (1...5).map { index in
            makeNotif(title: "Grafana Alerts \(index)", body: "Grafana: [FIRING:1] Alert",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        for (index, item) in items.enumerated() {
            h.engine.show(item)
            h.engine.snoozeCard(cardId: item.id, duration: Double(60 + index))
        }
        let all = h.engine.snapshot.snoozedCards
        try #require(all.flatMap(\.card.messages).map(\.id) == items.map(\.id))
        let dms = (10...13).map { index in
            makeNotif(title: "Person \(index)", body: "Direct message \(index)",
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
        let item = makeNotif(title: "Person", body: "Direct message",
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
        let bot = makeNotif(title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                            deliveredDate: h.clock.now(), channelId: "123")
        let later = makeNotif(title: "Later", body: "Direct message",
                              deliveredDate: h.clock.now(), channelId: "124")
        try #require(bot.priority == .bot && later.priority == .dm)
        h.engine.showBatch([bot, later])
        h.engine.snoozeCard(cardId: bot.id, duration: 60)
        h.engine.snoozeCard(cardId: later.id, duration: 90)
        let dms = (1...4).map { index in
            makeNotif(title: "Person \(index)", body: "Direct message \(index)",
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
        let item = makeNotif(title: "Dismissed", body: "Direct message",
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
        readRoom(engine, toRead)
        #expect(undo().restoredTitle == item.title)
        #expect(engine.snapshot.highlightedCardId == card.id)
        #expect(engine.snapshot.cards.flatMap(\.messages).filter { $0.id == item.id }.count == 1)
        #expect(!engine.snapshot.dismissedHistory.contains { $0.id == card.id })
    }

    @Test(arguments: [false, true], ["unread", "read", "muted again"])
    func muteUndoRetriesWhenPinnedBoardOpens(temporary: Bool, stateBeforeOpening: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(title: "Muted room", body: "Sender: Pending work",
                             deliveredDate: h.clock.now(), channelId: "1", account: 0)
        engine.show(item)
        let card = try #require(engine.snapshot.cards.first)
        let target = try #require(engine.roomMuteTarget(for: item))
        _ = engine.muteRoom(target, duration: temporary ? 600 : nil)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now())

        _ = engine.undoRoomMute(target, temporarily: temporary)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pinned)
        #expect(engine.snapshot.highlightedCardId == nil)
        #expect(h.scheduler.pendingCount == 0)
        if stateBeforeOpening == "read" { readRoom(engine, "1") }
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
        let muted = makeNotif(title: "Muted room", body: "Sender: An ordinary message",
                              deliveredDate: h.clock.now(), channelId: "1")
        let snoozed = makeNotif(title: "Deferred", body: "Direct message",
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
        let due = makeNotif(title: "Grafana Alerts", body: "Grafana: [FIRING:1] Alert",
                            deliveredDate: now, channelId: "1001")
        let future = makeNotif(title: "Later", body: "Later reminder",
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
                makeNotif(title: "Person \(index)", body: "Direct message \(index)",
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

    enum PartialReadAdmission: CaseIterable {
        case dropsPriority, dropsLatestDate, retainsMention, pinnedSurvivor
    }

    @Test(arguments: PartialReadAdmission.allCases,
          [false, true].flatMap { isThread in [false, true].map { (isThread, $0) } })
    func partialReadRetriesBoardRecovery(change: PartialReadAdmission, scenario: (isThread: Bool, muteUndo: Bool)) throws {
        let (isThread, muteUndo) = scenario
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"]))
        let engine = h.engine
        let now = h.clock.now()
        let deferred = makeNotif(title: "Deferred | Topic", body: "Sender: Earlier note",
                                 deliveredDate: now.addingTimeInterval(-10), channelId: "1")
        try #require(deferred.priority == .group)
        engine.show(deferred)
        let deferredID = try #require(engine.snapshot.cards.first?.id)
        let muteTarget = try #require(engine.roomMuteTarget(for: deferred))
        if muteUndo {
            _ = engine.muteRoom(muteTarget)
        } else {
            engine.snoozeCard(cardId: deferredID, duration: 60)
            let strongerDeferred = makeNotif(title: "Another deferred | Topic", body: "Sender: Later note",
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
            var item = makeNotif(title: "Room | Topic", body: body, deliveredDate: date, channelId: thread.channelId)
            item.thread = thread
            item.channelSeq = seq
            return item
        }
        var read = reply(1, body: change == .dropsLatestDate ? "Sender: Read this" : "Sender: @김개발 Read this",
                         date: now)
        var survivor = reply(2, body: change == .retainsMention ? "Sender: @김개발 Keep this" : "Sender: Keep this",
                             date: now.addingTimeInterval(-20))
        if !isThread {
            read.thread = nil
            survivor.thread = nil
            read.roomReadAccountGeneration = 0
            survivor.roomReadAccountGeneration = 0
        }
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
            if !isThread {
                return engine.markRoomsRead([RoomReadReceipt(channelId: thread.channelId, through: through)],
                                            tenantHost: nil, accountGeneration: 0)
            }
            return engine.markThreadRead(channelId: thread.channelId, through: through)
        }
        let effects = markRead(through: 1)
        let admitted = change == .dropsPriority || change == .dropsLatestDate
        let expectedActive = admitted ? deferredID : resident.id
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins.union([expectedActive]))
        #expect(engine.snapshot.cards.first { $0.id == expectedActive }?.messages.map(\.id)
                == [admitted ? deferred.id : survivor.id])
        #expect(engine.snapshot.snoozedCards == (admitted ? Array(waiting.dropFirst()) : waiting))
        #expect(effects.filter { $0 == .scheduleNextSnoozeWake(at: nil) }.count == (admitted && !muteUndo ? 1 : 0))
        #expect(effects.last == .renderBoard(engine.snapshot))
        #expect(markRead(through: 1).isEmpty)
        #expect(h.scheduler.pendingCount == 0)
    }

    @Test(arguments: [true, false])
    func partialReadRetriesOverdueBannerSnoozeOnlyWhenGroupLosesItsPriority(retainsMention: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"]))
        let engine = h.engine
        let now = h.clock.now()
        let deferred = makeNotif(title: "Deferred | Topic", body: "Sender: Earlier note",
                                 deliveredDate: now, channelId: "101")
        try #require(deferred.priority == .group)
        engine.show(deferred)
        engine.snoozeCard(cardId: deferred.id, duration: 60)
        let waiting = try #require(engine.snapshot.snoozedCards.first)

        let thread = ThreadIdentity(channelId: "102", parentRoom: "Room", topic: "Topic")
        func reply(_ seq: Int64, body: String) -> DoorayNotification {
            var item = makeNotif(title: "Room | Topic", body: body, deliveredDate: now, channelId: thread.channelId)
            item.thread = thread
            item.channelSeq = seq
            return item
        }
        let read = reply(1, body: "Sender: @김개발 Read this")
        let survivor = reply(2, body: retainsMention ? "Sender: @김개발 Keep this" : "Sender: Keep this")
        let otherGroups = (3...5).map { index in
            makeNotif(title: "Person \(index)", body: "Direct message \(index)",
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

    @Test func overdueBoardSnoozeRetriesWhenThreadConfirmationHidesACard() throws {
        let title = "Room | Topic"
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let deferred = makeNotif(title: "Deferred", body: "Sender: Earlier note",
                                 deliveredDate: h.clock.now().addingTimeInterval(-10), channelId: "1")
        engine.show(deferred)
        engine.snoozeCard(cardId: try #require(engine.snapshot.cards.first?.id), duration: 60)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now(), count: 29)
        let late = makeNotif(title: title, body: "Sender: Photo", deliveredDate: h.clock.now(), channelId: "2")
        engine.muteRoom(.conversation("3"))
        engine.show(late)
        try #require(engine.snapshot.cards.count == 30)
        h.scheduler.advance(by: 60)
        try #require(engine.snapshot.snoozedCards.count == 1)
        #expect(h.scheduler.pendingCount == 0)

        let effects = engine.confirmThreads([ThreadIdentity(channelId: "2", parentChannelId: "3", parentRoom: "Room", topic: "Topic")])
        #expect(engine.snapshot.cards.count == 30)
        #expect(pinned.isSubset(of: Set(engine.snapshot.cards.map(\.id))))
        let active = engine.snapshot.cards.flatMap(\.messages).map(\.id)
        #expect(!active.contains(late.id))
        #expect(active.filter { $0 == deferred.id }.count == 1)
        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(effects.contains(.scheduleNextSnoozeWake(at: nil)))
        h.scheduler.advance(by: 120)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == active)
        #expect(h.scheduler.pendingCount == 0)
    }

    enum BoardRankCorrection: CaseIterable {
        case keywordFilter, mentionRule, vipRule
        case threadConfirmation, roomMute, autoExpiry, learnedBroadcast, batchReplacement
    }

    @Test(arguments: BoardRankCorrection.allCases, [false, true])
    func weakerBoardSurvivorRetriesRecovery(change: BoardRankCorrection, muteUndo: Bool) throws {
        let title = "Resident | Topic"
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"],
            autoExpireOption: change == .autoExpiry ? .minutes30 : .off,
            vipChannelIds: change == .vipRule ? ["2"] : []
        ))
        let engine = h.engine
        let now = h.clock.now()
        let deferred = makeNotif(title: change == .autoExpiry ? "Deferred" : "Deferred | Topic",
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
        let old = makeNotif(title: change == .autoExpiry ? "Resident" : title,
                            body: change == .autoExpiry ? "Surviving message" : "Sender: Surviving message",
                            deliveredDate: now.addingTimeInterval(-20), channelId: "2")
        try #require(old.priority == (change == .autoExpiry ? .dm : .group))
        let laterBody: String
        switch change {
        case .mentionRule: laterBody = "Sender: @김개발 Read this"
        case .keywordFilter: laterBody = "Sender: private marker"
        case .threadConfirmation: laterBody = "Sender: Ordinary reply"
        case .learnedBroadcast, .batchReplacement: laterBody = "커스텀알람"
        default: laterBody = "Sender: Later message"
        }
        let losesPriorityOrVIP = [.vipRule, .mentionRule, .threadConfirmation,
                                 .learnedBroadcast, .batchReplacement].contains(change)
        let isBroadcast = change == .learnedBroadcast || change == .batchReplacement
        var later = makeNotif(title: isBroadcast ? "Resident" : title, body: laterBody,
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
        case .keywordFilter:
            h.store.update { $0.mutedKeywords = ["private marker"] }
            effects = engine.applyFilterChanges()
        case .mentionRule:
            h.store.update { $0.mentionKeywords = [] }
            effects = engine.reclassifyAll()
        case .vipRule:
            effects = engine.removeVIPRule(.conversation("2"))
        case .threadConfirmation:
            effects = engine.confirmThreads([ThreadIdentity(channelId: "2", parentRoom: "Resident", topic: "Topic")])
        case .roomMute:
            effects = engine.muteRoom(.conversation("2"))
        case .autoExpiry:
            h.clock.set(now.addingTimeInterval(1_801))
            effects = engine.pruneExpiredNotifications()
        case .learnedBroadcast, .batchReplacement:
            let broadcast = makeNotif(title: "Another room", body: laterBody, deliveredDate: now, channelId: "3")
            if change == .batchReplacement {
                let replacement = makeNotif(title: "New | Topic", body: "Sender: A new note",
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

    @Test(arguments: ["manual", "due", "bulk", "picture", "new delivery"])
    func wakeOnPinnedBoardRetainsSnoozeUntilRoomOpens(action: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@Demo"]))
        let engine = h.engine
        let item = makeNotif(title: "Deferred", body: "Photo: 사진을 보냈습니다.",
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
        case "picture":
            let attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
            let result = engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
            #expect(result.applied)
            #expect(engine.snapshot.snoozedCards.first?.card.messages.first?.attachment == attachment)
        case "new delivery":
            let later = makeNotif(title: item.title, body: "Sender: Another message",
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
        case "due": readRoom(engine, try #require(admitted.channelId))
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
        let item = makeNotif(title: "Grafana Alerts",
                             body: "Grafana: [FIRING:1] Alert", deliveredDate: h.clock.now(), channelId: "1")
        let future = makeNotif(title: "Later", body: "Direct message",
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
                return makeNotif(title: isBot ? "Grafana Other" : "Person \(index)",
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
            #expect(presented(readRoom(engine, opening)) == [item.id])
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

    @Test func latePictureUpdatesPinnedSnoozeAndReplayedBanner() throws {
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: .dedicatedBoard, mentionKeywords: ["@Demo"], playSoundOnHighPriority: true
        ))
        let engine = h.engine
        let existingPins = try fillPinnedBoard(engine, now: h.clock.now(), count: 29)
        let item = makeNotif(title: "Deferred", body: "Sender: 사진을 보냈습니다.",
                             deliveredDate: h.clock.now(), channelId: "1")
        try #require(item.priority == .group)
        try #require(engine.show(item).contains(.requestAttachmentEnrichment(notification: item, channelId: "1")))
        let original = try #require(engine.snapshot.cards.first { $0.messages.contains { $0.id == item.id } })
        engine.togglePin(cardId: original.id)
        engine.snoozeCard(cardId: original.id, duration: 60)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        try #require(snooze.card.isPinned && snooze.card.id == original.id)
        let last = makeNotif(title: "Last pin", body: "Sender: Last message",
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
        try #require(engine.snapshot.snoozedCards == [snooze])
        try #require(engine.bannerNotifications.map(\.id) == [item.id])

        let attachment = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
        let completion = engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
        #expect(completion.applied)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
        #expect(engine.snapshot.cards.allSatisfy { $0.isPinned })
        let retained = try #require(engine.snapshot.snoozedCards.first)
        #expect(engine.snapshot.snoozedCards.count == 1)
        #expect(retained.id == snooze.id && retained.wakeAt == snooze.wakeAt && retained.card.isPinned)
        #expect(retained.card.messages.first?.attachment == attachment)
        #expect(retained.card.messages.first?.priority == .group)

        let banner = try #require(engine.bannerNotifications.first)
        #expect(engine.bannerNotifications.map(\.id) == [item.id])
        #expect(banner.attachment == attachment && banner.priority == .group)
        #expect(completion.effects == [.updateBanner(banner)])

        h.clock.advance(by: 3)
        let duplicate = engine.applyAttachment(notificationId: item.id, channelId: "1", attachment: attachment)
        #expect(duplicate.effects == [.updateBanner(banner)])
        #expect(engine.snapshot.snoozedCards.map(\.wakeAt) == [snooze.wakeAt])
        #expect(Set(engine.snapshot.cards.map(\.id)) == pins)
    }

    @Test(arguments: BannerWake.allCases)
    func pinnedBannerWakeProtectsFullBoard(wake: BannerWake) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let item = makeNotif(title: "Deferred", body: "Sender: @김개발 please review",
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
        readRoom(engine, try #require(opening.channelId))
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
        let older = makeNotif(title: "Deferred", body: "Sender: @김개발 please review",
                              deliveredDate: h.clock.now(), channelId: "1")
        engine.show(older)
        let original = try #require(engine.snapshot.cards.first)
        engine.togglePin(cardId: original.id)
        engine.snoozeCard(cardId: original.id, duration: 60)
        let entry = try #require(engine.snapshot.snoozedCards.first)
        let pins = try fillPinnedBoard(engine, now: h.clock.now(), count: fullBoard ? 30 : 29)
        engine.setDisplayMode(.banner)
        h.clock.advance(by: 1)
        let newer = makeNotif(title: older.title, body: "Sender: Follow-up",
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
            readRoom(engine, try #require(opening.channelId))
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
        let item = makeNotif(title: "Deferred", body: "Sender: Earlier message",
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
        let item = makeNotif(title: "Pinned 101", body: "Sender: Earlier message",
                             deliveredDate: h.clock.now().addingTimeInterval(-1), channelId: "101", account: 0)
        engine.show(item)
        let previous = try #require(engine.snapshot.cards.first)
        engine.dismissCard(cardId: previous.id)
        let pinned = try fillPinnedBoard(engine, now: h.clock.now())
        let matching = try #require(engine.snapshot.cards.first { $0.channelId == "101" })

        #expect(engine.restoreLastDismissed().restoredTitle == item.title)
        #expect(engine.snapshot.dismissedHistory.isEmpty)
        #expect(Set(engine.snapshot.cards.map(\.id)) == pinned)
        #expect(engine.snapshot.highlightedCardId == matching.id)
        #expect(engine.snapshot.cards.first { $0.id == matching.id }?.messages.last?.id == item.id)
        #expect(engine.snapshot.cards.first { $0.id == matching.id }?.totalMessageCount == 2)
    }

    @Test(arguments: [false, true])
    func boardSnoozeBatchKeepsOverflowWithOneSlot(due: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let items = (1...2).map { index in
            makeNotif(title: "Deferred \(index)", body: "Direct message",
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
        let older = makeNotif(title: "Waiting", body: "Direct message",
                              deliveredDate: h.clock.now(), channelId: "1")
        let newer = makeNotif(title: "Admitted", body: "Direct message",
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
            makeNotif(title: "Dooray! News", body: "Bot \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index)), channelId: String(index))
        }
        engine.showBatch(bots)
        let residents = engine.snapshot.cards
        try #require(residents.count == 30)
        try #require(residents.allSatisfy { !$0.isPinned && $0.highestPriority == .bot })
        let residentIDs = Set(residents.map(\.id))
        let dm = makeNotif(title: "Person", body: "Direct message",
                           deliveredDate: now, channelId: "1")
        let laterBot = makeNotif(title: "Dooray! News", body: "Later bot",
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

        let newDM = makeNotif(title: "Another Person", body: "New delivery",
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
        let sameRoom = makeNotif(title: matching.title, body: "Sender: Follow-up",
                                 deliveredDate: h.clock.now().addingTimeInterval(1), channelId: matching.channelId, account: 0)
        let waiting = makeNotif(title: "Waiting", body: "Direct message",
                                deliveredDate: h.clock.now(), channelId: "2")
        let unrelated = makeNotif(title: "Unrelated", body: "Direct message",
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

    @Test func lockedModeReversalPresentsWaitingBannersOnlyAfterUnlock() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let pins = try fillPinnedBoard(engine, now: h.clock.now())
        let waiting = makeNotif(title: "Waiting", body: "Direct message",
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
        let waiting = makeNotif(title: "Waiting", body: "Direct message",
                                deliveredDate: h.clock.now(), channelId: "1", account: 0)
        let survivor = makeNotif(title: "Survivor", body: "Direct message",
                                 deliveredDate: h.clock.now(), channelId: "2")
        engine.setDisplayMode(.banner)
        #expect(presented(engine.showBatch([waiting, survivor])) == [waiting.id, survivor.id])
        engine.setDisplayMode(.dedicatedBoard)
        switch operation {
        case "read":
            readRoom(engine, "1")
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
            let item = makeNotif(title: "Pinned \(index)", body: "Sender: Message \(index)",
                                 deliveredDate: now, channelId: String(index), account: 0)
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
        roomDirectory: StubRoomDirectory? = StubRoomDirectory()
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
            roomDirectory: roomDirectory,
            logger: logger,
            elapsedTime: clock.elapsedTime
        )
        return (engine, clock, cal, store, scheduler, logger)
    }

    private func makeNotif(
        id: UUID = UUID(),
        title: String,
        body: String,
        deliveredDate: Date,
        isTest: Bool = false,
        channelId: String? = nil,
        attachment: NotificationAttachment? = nil,
        rule: MentionRule = MentionRule(keywords: ["@김개발"]),
        channelSeq: Int64? = nil,
        // The server reports reads per account, so a fixture that `readRoom` retires names its account.
        account: UInt64? = nil
    ) -> DoorayNotification {
        var item = NotificationClassifier.makeNotification(
            id: id,
            title: title,
            subtitle: nil,
            body: body,
            deliveredDate: deliveredDate,
            isTest: isTest,
            channelId: channelId ?? (isTest ? nil : FixtureRoom.id(titled: title)),
            attachment: attachment,
            rule: rule,
            channelSeq: channelSeq ?? (isTest ? nil : FixtureRoom.nextSequence())
        )
        item.roomReadAccountGeneration = account
        return item
    }

    /// The server's report that account 0 read a room, by default through everything delivered so far.
    @discardableResult
    private func readRoom(_ engine: BoardEngine, _ channelId: String, through seq: Int64? = nil) -> [BoardEffect] {
        engine.markRoomsRead([RoomReadReceipt(channelId: channelId, through: seq ?? FixtureRoom.nextSequence())],
                             tenantHost: nil, accountGeneration: 0)
    }

    private func presented(_ effects: [BoardEffect]) -> [UUID] {
        effects.compactMap { if case let .showBanner(item) = $0 { return item.id }; return nil }
    }

    @Test func coreReviewMentionAtCapacityRestoresSnoozedGroup() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"]))
        let engine = h.engine
        let now = h.clock.now()
        let older = (1...2).map { index in
            makeNotif(title: "Example", body: "Sender: Message \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index)), channelId: "123")
        }
        engine.showBatch(older)
        engine.snoozeCard(cardId: older[1].id, duration: 60)
        try #require(engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == older.reversed().map(\.id))
        for index in 3...6 {
            let dm = makeNotif(title: "Person \(index)", body: "Direct message \(index)",
                               deliveredDate: now, channelId: String(index))
            try #require(dm.priority == .dm)
            engine.show(dm)
        }
        try #require(engine.visibleCount == 4)

        let mention = makeNotif(title: "Example", body: "Sender: @김개발 check",
                                deliveredDate: now.addingTimeInterval(7), channelId: "123")
        try #require(mention.priority == .mention)
        engine.show(mention)

        #expect(engine.snapshot.snoozedCards.isEmpty)
        #expect(engine.bannerNotifications.filter { $0.channelId == "123" }.map(\.id) == (older + [mention]).map(\.id))
        #expect(engine.visibleCount == 4)
    }

    @Test(arguments: [3, 4])
    func incomingBotPreservesSnoozedGroupAtBannerCapacity(activeDMCount: Int) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let engine = h.engine
        let now = h.clock.now()
        func bot(_ number: Int) -> DoorayNotification {
            makeNotif(title: "Grafana Alerts",
                      body: "Grafana: [FIRING:1] Alert \(number)",
                      deliveredDate: now.addingTimeInterval(Double(number)), channelId: "123")
        }
        let older = [bot(1), bot(2)]
        let incoming = bot(7)
        try #require((older + [incoming]).allSatisfy { $0.priority == .bot })
        engine.showBatch(older)
        engine.snoozeCard(cardId: older[1].id, duration: 60)
        let snooze = try #require(engine.snapshot.snoozedCards.first)
        try #require(snooze.card.messages.map(\.id) == older.reversed().map(\.id))
        let dms = (3..<(3 + activeDMCount)).map { number in
            makeNotif(title: "Person \(number)", body: "Direct message \(number)",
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

    @Test("Test notifications group by their explicit fixture room, never by title",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func testNotificationsGroupById(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let now = h.clock.now()
        let first = makeNotif(title: "Weekly Updates", body: "Alex: Schedule posted",
                              deliveredDate: now, isTest: true, channelId: "901")
        let second = makeNotif(title: "Renamed", body: "Blair: Notes published",
                               deliveredDate: now.addingTimeInterval(1), isTest: true, channelId: "901")
        let other = makeNotif(title: first.title, body: "Blair: Notes published",
                              deliveredDate: now.addingTimeInterval(2), isTest: true)
        let server = makeNotif(title: first.title, body: "Dana: Real message",
                               deliveredDate: now.addingTimeInterval(3), channelId: "901")
        h.engine.showBatch([first, second, other], bypassFilter: true)
        h.engine.show(server)

        let groups = mode == .banner
            ? BoardEngine.groupBanners(h.engine.bannerNotifications).map { Set($0.map(\.id)) }
            : h.engine.snapshot.cards.map { Set($0.messages.map(\.id)) }
        #expect(Set(groups) == [[first.id, second.id], [other.id], [server.id]])
    }

    @Test("Important shortcuts list each room once, even when rooms share a title",
          arguments: [true, false], [DisplayMode.banner, .dedicatedBoard])
    func importantBannerShortcutsCountRooms(sameRoom: Bool, mode: DisplayMode) throws {
        let title = "Weekly Updates"
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        if mode == .dedicatedBoard {
            _ = try fillPinnedBoard(h.engine, now: h.clock.now())
            h.engine.setDisplayMode(.banner)
        }
        let first = DoorayNotification(title: title, subtitle: nil, body: "Schedule posted", priority: .dm,
                                       deliveredDate: h.clock.now(), isTest: false, channelId: "901", channelSeq: 1)
        let second = DoorayNotification(title: title, subtitle: nil, body: "Notes published", priority: .dm,
                                        deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false,
                                        channelId: sameRoom ? "901" : "902", channelSeq: 2)

        h.engine.showBatch([first, second])

        let banners = h.engine.bannerNotifications
        try #require(banners.map(\.id) == [first.id, second.id])
        try #require(h.engine.visibleCount == (sameRoom ? 1 : 2))
        if mode == .dedicatedBoard {
            h.engine.setDisplayMode(.dedicatedBoard)
            try #require(h.engine.bannerNotifications.map(\.id) == [first.id, second.id])
        }
        #expect(h.engine.activeHighPriorityItems.map(\.id) == (sameRoom ? [second.id] : [second.id, first.id]))
        #expect(h.engine.totalHighPriorityRoomCount == (sameRoom ? 1 : 2))
    }

    @Test(arguments: [true, false], [DisplayMode.banner, .dedicatedBoard])
    func bannerAndRetainedCardShortcutsRespectChannelTenant(sameTenant: Bool, mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        if mode == .dedicatedBoard { _ = try fillPinnedBoard(h.engine, now: h.clock.now(), count: 29) }
        let title = "Weekly Updates"
        var earlier = DoorayNotification(title: title, subtitle: nil, body: "Schedule posted", priority: .dm,
                                         deliveredDate: h.clock.now(), isTest: false, channelId: "901", channelSeq: 1)
        earlier.tenantHost = "a.example.com"
        h.engine.show(earlier)
        let card = try #require(h.engine.snapshot.cards.first { $0.channelId == earlier.channelId })
        try #require(card.highestPriority.isHighPriority)
        h.engine.togglePin(cardId: card.id)
        h.engine.setDisplayMode(.banner)
        var later = DoorayNotification(title: title, subtitle: nil, body: "Notes published", priority: .dm,
                                       deliveredDate: h.clock.now().addingTimeInterval(1), isTest: false,
                                       channelId: "901", channelSeq: 2)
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

    @Test(arguments: DisplayMode.allCases, [false, true])
    func pausedReplayLeavesOnlyUnselectedCatchUp(mode: DisplayMode, hidden: Bool) throws {
        for action in ["all", "individual", "latest"] {
            let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
            let seed = makeNotif(title: "Seed room", body: "Alex: Earlier notice",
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
            let older = makeNotif(title: "Older room", body: "Blair: First paused notice",
                                  deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "202")
            let newer = makeNotif(title: "Newer room", body: "Dana: Second paused notice",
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
                #expect(Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)) == [seed.id, newer.id], "replay: \(action)")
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
                #expect(Set(h.engine.snapshot.cards.flatMap(\.messages).map(\.id)) == [seed.id, older.id, newer.id],
                        "replay: \(action)")
            }
            #expect(h.engine.snapshot.pausedArrivalCount == 0, "replay: \(action)")
        }
    }

    @Test(arguments: [1, 2, 3, 10], [false, true])
    func pausedBoardReplayReservesRowsPerEligibleRoom(pausedCount: Int, separateRoom: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, isPaused: true))
        func note(_ index: Int, room: String = "101") -> DoorayNotification {
            makeNotif(title: "Room \(room)", body: "Alex: Message \(index)",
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
        #expect(CardSummaryPolicy.promptMessages(for: card).map(\.id) == newer.suffix(6).reversed().map(\.id))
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
            makeNotif(title: "Room", body: "Alex: Message \(i)",
                      deliveredDate: now.addingTimeInterval(Double(i)), channelId: "101")
        }
        h.engine.showBatch(notes)
        #expect(h.engine.snapshot.pausedArrivalCount == 50)
        #expect(h.engine.snapshot.recentNotifications.map(\.id) == notes.suffix(20).reversed().map(\.id))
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
            makeNotif(title: room ?? "Room \(id)", body: "예시: 알림 \(id)", deliveredDate: h.clock.now(),
                      isTest: test, channelId: room ?? String(id), account: test ? nil : 0)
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
        readRoom(e, "1")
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
        let a = makeNotif(title: "A", body: "확인", deliveredDate: h.clock.now(), channelId: "1", account: 0)
        let b = makeNotif(title: "B", body: "안내", deliveredDate: h.clock.now(), channelId: "2")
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
            readRoom(e, "1")
            #expect(presented(e.replayNotification(id: a.id)).count == 2)
        case "wake":
            let snoozedID = e.snapshot.snoozedCards[0].card.id
            #expect(presented(e.wakeSnoozedCard(cardId: snoozedID)).isEmpty)
            #expect(presented(e.setBannerStackHidden(false)) == [b.id, a.id])
        default: #expect(presented(e.setBannerStackHidden(false)) == [a.id, b.id])
        }
        #expect(!e.snapshot.isBannerStackHidden)
    }

    @Test func wrappedServerBodySurvivesReclassification() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let wrapped = #"{"type":0,"text":"Sender: 확인했습니다."}"#
        let server = NotificationClassifier.makeNotification(
            title: "Example | Topic", subtitle: nil, body: "Sender: 확인했습니다.", deliveredDate: h.clock.now(),
            isTest: false, channelId: "123", rule: MentionRule(),
            thread: ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic"),
            channelSeq: 3, originalBody: wrapped
        )
        h.engine.show(server)
        h.engine.reclassifyAll()
        let shown = try #require(h.engine.snapshot.recentNotifications.first)
        #expect(shown.body == wrapped)
        #expect(shown.sender == "Sender")
        #expect(shown.cleanBody == "확인했습니다.")
    }

    @Test("JSON that a person typed is shown as typed", arguments: [true, false])
    func typedJSONStaysLiteral(late: Bool) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let typed = #"{"type":0,"text":"예시 요청"}"#
        let thread = ThreadIdentity(channelId: "123", parentRoom: "Example", topic: "Topic")
        if !late { h.engine.confirmThreads([thread]) }
        h.engine.show(makeNotif(title: "Example | Topic", body: "Sender: " + typed,
                                deliveredDate: h.clock.now(), channelId: "123"))
        if late { h.engine.confirmThreads([thread]) }
        #expect(h.engine.snapshot.recentNotifications.map(\.thread) == [thread])
        #expect(h.engine.snapshot.recentNotifications.map(\.cleanBody) == [typed])
        #expect(!h.logger.messages.contains { $0.contains("event=messageAnomaly") })
    }

    // MARK: Server messages from ordinary rooms

    private func serverRoomMessage(
        _ body: String, seq: Int64 = 12, title: String = "배포 알림", sender: String = "홍길동", at date: Date,
        isDirect: Bool = false, mentionsMember: Bool = false, attachment: NotificationAttachment? = nil
    ) -> DoorayNotification {
        var item = NotificationClassifier.makeNotification(
            title: title, subtitle: nil, body: body, deliveredDate: date, isTest: false, channelId: "101",
            attachment: attachment, rule: MentionRule(), explicitSender: sender, inferSenderFromBody: false,
            channelSeq: seq
        )
        item.hasVerifiedDirectOpponent = isDirect
        item.hasDirectMemberMention = mentionsMember
        item.queuedMentionClassification = .init(rule: MentionRule())
        item.roomReadAccountGeneration = 0
        return item
    }

    /// The same message as the server sends it again, for example after a reconnect.
    private func redelivered(_ message: DoorayNotification) -> DoorayNotification {
        var copy = DoorayNotification(
            title: message.title, subtitle: message.subtitle, body: message.body, sender: message.sender,
            cleanBody: message.cleanBody, priority: message.priority, deliveredDate: message.deliveredDate,
            isTest: false, channelId: message.channelId, attachment: message.attachment, thread: message.thread,
            channelSeq: message.channelSeq
        )
        copy.tenantHost = message.tenantHost
        copy.roomReadAccountGeneration = message.roomReadAccountGeneration
        return copy
    }

    private func visibleRows(_ engine: BoardEngine, _ mode: DisplayMode) -> [DoorayNotification] {
        mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
    }

    @Test("A room message is shown once, however often the server delivers it", arguments: DisplayMode.allCases)
    func serverRoomMessageIsShownOnce(mode: DisplayMode) throws {
        let directory = StubRoomDirectory()
        directory.accountGeneration = 0
        let h = makeHarness(settings: SettingsSnapshot(
            displayMode: mode, mentionKeywords: ["@김개발"], doorayMemberId: "300", playSoundOnHighPriority: true,
            useDeepLinkOnCardClick: true
        ), roomDirectory: directory)
        var server = serverRoomMessage("@김개발 확인 부탁드립니다", at: h.clock.now())
        server.tenantHost = "example.dooray.com"
        let shown = h.engine.showBatch([server])
        #expect(shown.contains(.playHighPrioritySound))
        #expect(visibleRows(h.engine, mode).map(\.id) == [server.id])
        #expect(String(describing: h.engine.activateNotification(notificationId: server.id)).contains("/channel/101"))

        h.clock.advance(by: 5)
        let effects = h.engine.showBatch([redelivered(server)])
        let rows = visibleRows(h.engine, mode)
        #expect(rows.map(\.id) == [server.id])
        #expect(rows.first?.channelId == "101" && rows.first?.channelSeq == 12)
        #expect(h.engine.snapshot.recentNotifications.map(\.id) == [server.id])
        #expect(presented(effects).isEmpty && !effects.contains(.playHighPrioritySound))
    }

    @Test("A repeated bot message keeps one receipt per server message when they are delivered again", arguments: DisplayMode.allCases)
    func foldedServerRoomMessagesCountRedeliveryOnce(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let first = serverRoomMessage("서버 점검 중", seq: 12, title: "Deploy Alerts", sender: "Deploy Bot", at: h.clock.now())
        let second = serverRoomMessage("서버 점검 중", seq: 13, title: "Deploy Alerts", sender: "Deploy Bot",
                                       at: h.clock.now().addingTimeInterval(20))
        h.engine.showBatch([first])
        h.clock.advance(by: 20)
        h.engine.showBatch([second])
        let count = visibleRows(h.engine, mode).reduce(0) { $0 + $1.repeatCount }
        h.clock.advance(by: 5)
        let effects = h.engine.showBatch([redelivered(first), redelivered(second)])
        #expect(visibleRows(h.engine, mode).reduce(0) { $0 + $1.repeatCount } == count)
        #expect(presented(effects).isEmpty)
    }

    @Test("A room read retires a server message only once it reaches its sequence", arguments: DisplayMode.allCases)
    func roomReadRetiresServerMessageBySequence(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let server = serverRoomMessage("확인했습니다", at: h.clock.now())
        h.engine.showBatch([server])
        func read(_ seq: Int64) {
            h.engine.markRoomsRead([RoomReadReceipt(channelId: "101", through: seq)], tenantHost: nil, accountGeneration: 0)
        }
        read(11)
        #expect(visibleRows(h.engine, mode).map(\.id) == [server.id])
        read(12)
        #expect(visibleRows(h.engine, mode).isEmpty)
        // Another delivery of it does not bring it back.
        h.engine.showBatch([redelivered(server)])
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

    @Test("While paused, a message delivered twice waits as one arrival", arguments: DisplayMode.allCases)
    func pausedServerRoomMessageCountsOnce(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, isPaused: true))
        let server = serverRoomMessage("확인했습니다", at: h.clock.now())
        h.engine.showBatch([server])
        h.engine.showBatch([redelivered(server)])
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        h.store.update { $0.isPaused = false }
        h.engine.openPausedArrivals()
        #expect(visibleRows(h.engine, mode).map(\.id) == [server.id])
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
            let note = makeNotif(title: "Team room \(index)", body: "Sender: \(example.body)",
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

    @Test(arguments: [
        ("```swift\n```", ""),
        ("```swift\n \n```", ""),
        ("```swift\nlet x = 1\n```", "let x = 1"),
        ("```SELECT *```", "```SELECT *```"),
    ])
    func fencesAreRemovedFromTheDisplayBody(text: String, display: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let raw = "예시: " + text
        h.engine.show(makeNotif(title: "개발 | 공유", body: raw,
                                deliveredDate: h.clock.now(), channelId: "123"))
        let shown = try #require(h.engine.snapshot.cards.first?.messages.first)
        #expect(shown.body == raw)
        #expect(shown.cleanBody == display)
    }

    @Test(arguments: ["[사진] a.png", "[파일] a.csv"])
    func consecutiveUploadsKeepBothSequencesEvenWhenNamesRepeat(_ label: String) {
        let h = makeHarness()
        let thread = ThreadIdentity(channelId: "123", parentRoom: "개발", topic: "공유")
        let replies = [1, 2].map { seq in
            DoorayNotification(title: "개발 | 공유", subtitle: nil, body: label, sender: "김개발",
                               deliveredDate: h.clock.now().addingTimeInterval(Double(seq)), isTest: false,
                               channelId: "123", thread: thread, channelSeq: Int64(seq))
        }
        h.engine.showBatch(replies)
        #expect(Set(h.engine.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq)) == [1, 2])
        #expect(!replies[0].isSameMessage(as: replies[1]))
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func lifecycleLogsCorrelateThreadWithoutNotificationContent(mode: DisplayMode) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode, mutedKeywords: ["private-muted-keyword"]))
        let thread = ThreadIdentity(channelId: "900123", parentRoom: "private-room", topic: "private-topic")
        let now = h.clock.now()
        func reply(_ seq: Int64, body: String) -> DoorayNotification {
            DoorayNotification(
                title: "private-title", subtitle: "private-subtitle", body: body, sender: "private-sender",
                deliveredDate: now, isTest: false, channelId: thread.channelId, thread: thread, channelSeq: seq
            )
        }
        let server = reply(42, body: "private-body")
        let muted = reply(43, body: "private-muted-keyword")
        let newer = reply(44, body: "private-newer-body")

        h.engine.showBatch([server, reply(42, body: "private-body"), muted, newer])
        h.engine.markThreadRead(channelId: thread.channelId, through: 42)
        let messages = h.logger.messages
        let surface = mode == .dedicatedBoard ? "board" : "toast"
        let accepted = messages.filter { $0.hasPrefix("[\(surface)] level=info event=accepted ") }
        #expect(accepted.count == 2)
        #expect(accepted.contains { $0.contains("seq=42 source=server threadId=900123") })
        #expect(messages.contains("[app] level=info event=filtered reason=repeatedDelivery seq=42 source=server threadId=900123"))
        #expect(messages.contains("[\(surface)] level=info event=filtered reason=mutedKeyword seq=43 source=server threadId=900123"))
        let readRemovals = messages.filter { $0.contains(" event=readRemoved ") }
        #expect(readRemovals == ["[\(surface)] level=info event=readRemoved reason=threadRead seq=42 source=server threadId=900123"])
        for marker in [
            "private-title", "private-subtitle", "private-body", "private-sender",
            "private-room", "private-topic", "private-muted-keyword", "private-newer-body", "channelId=",
        ] {
            #expect(!messages.contains { $0.contains(marker) })
        }
    }

    @Test
    func snoozeAndDismissLogsKeepThreadIdentity() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let thread = ThreadIdentity(channelId: "900123", parentRoom: "private-room", topic: "private-topic")
        let reply = DoorayNotification(
            title: "private-room", subtitle: nil, body: "private-body",
            deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId, thread: thread, channelSeq: 77
        )
        h.engine.show(reply)
        let cardID = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.snoozeCard(cardId: cardID, duration: 60)
        h.engine.wakeSnoozedCard(cardId: cardID)
        let wokenID = try #require(h.engine.snapshot.cards.first?.id)
        h.engine.dismissCard(cardId: wokenID)

        let messages = h.logger.messages
        #expect(messages.contains("[board] level=info event=snoozed reason=user seq=77 source=server threadId=900123"))
        #expect(messages.contains("[board] level=info event=snoozeWoke reason=user seq=77 source=server threadId=900123"))
        #expect(messages.contains("[board] level=info event=dismissed reason=user seq=77 source=server threadId=900123"))
        #expect(!messages.contains { $0.contains("private-") })
    }

    @Test("showBatch coalesces, sorts by priority, and supports pin/clear/undo order")
    func batchingPinClearAndUndoOrder() {
        let h = makeHarness()
        let now = h.clock.now()
        let dmNotif = makeNotif(title: "이디자인", body: "DM 확인 부탁해요", deliveredDate: now.addingTimeInterval(-30), channelId: "1001")
        let groupNotif = makeNotif(title: "백엔드 채널", body: "최백엔드: PR 머지 완료", deliveredDate: now.addingTimeInterval(-20), channelId: "1002")
        let botNotif = makeNotif(title: "Dooray! News", body: "Comment", deliveredDate: now.addingTimeInterval(-10), channelId: nil)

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
            displayMode: .dedicatedBoard, vipChannelIds: isVIP ? ["333"] : []
        ))
        let engine = h.engine
        let bot = makeNotif(title: room, body: "Comment", deliveredDate: h.clock.now(), channelId: "333")

        engine.show(bot)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.highestPriority == .bot)
        engine.togglePin(cardId: card.id)
        h.store.update { $0.filterMode = .humanOnly }
        engine.applyFilterChanges()
        try #require(engine.snapshot.cards.first?.isPinned == true)

        engine.togglePin(cardId: card.id)

        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == (isVIP ? [bot.id] : []))
        #expect(!engine.snapshot.cards.contains { $0.isPinned })
    }

    @Test("Snoozing a card removes it from the board and schedules its wake")
    func snoozeSchedulesItsWake() {
        let h = makeHarness()
        let now = h.clock.now()
        let dmNotif = makeNotif(title: "이디자인", body: "DM 확인", deliveredDate: now.addingTimeInterval(-30), channelId: "1001")
        let groupNotif = makeNotif(title: "백엔드 채널", body: "최백엔드: PR 머지 완료", deliveredDate: now.addingTimeInterval(-20), channelId: "1002")
        let botNotif = makeNotif(title: "Dooray! News", body: "Comment", deliveredDate: now.addingTimeInterval(-10), channelId: nil)
        h.engine.showBatch([botNotif, groupNotif, dmNotif], bypassFilter: false)

        let botCardId = h.engine.snapshot.cards.first(where: { $0.title == "Dooray! News" })!.id
        let snoozeEffects = h.engine.snoozeCard(cardId: botCardId, duration: 1800)
        #expect(h.engine.snapshot.cards.count == 2)
        #expect(h.engine.snapshot.snoozedCards.count == 1)
        #expect(snoozeEffects.contains(.scheduleNextSnoozeWake(at: now.addingTimeInterval(1800))))
        #expect(h.engine.snapshot.snoozedCards.first?.card.messages.map(\.id) == [botNotif.id])
    }

    @Test("applyFilterChanges strips non-P1 snoozed cards in dmAndMentionOnly")
    func applyFilterChangesStripsSnoozedNonP1() {
        let h = makeHarness()
        let now = h.clock.now()
        let dmNotif = makeNotif(title: "이디자인", body: "DM", deliveredDate: now, channelId: "1001")
        let groupNotif = makeNotif(title: "백엔드 채널", body: "최백엔드: PR 머지 완료", deliveredDate: now, channelId: "1002")
        h.engine.showBatch([dmNotif, groupNotif], bypassFilter: false)

        let beId = h.engine.snapshot.cards.first(where: { $0.title == "백엔드 채널" })!.id
        h.engine.snoozeCard(cardId: beId, duration: 1800)
        #expect(h.engine.snapshot.snoozedCards.count == 1)

        h.store.update { $0.filterMode = .dmAndMentionOnly }
        h.engine.applyFilterChanges()
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
    }

    @Test("Duplicate snooze merges by channelId and a room read clears snoozed cards without undo archive")
    func duplicateSnoozeMergeAndReadSync() {
        let h = makeHarness()
        let now = h.clock.now()
        let group2a = makeNotif(title: "모바일팀", body: "김모바일: 첫 메시지", deliveredDate: now.addingTimeInterval(-10), channelId: "2002", account: 0)
        let group2b = makeNotif(title: "모바일팀", body: "김모바일: 두번째 메시지", deliveredDate: now, channelId: "2002", account: 0)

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
        readRoom(h.engine, "2002")
        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.snapshot.dismissedHistory.count == historyCountBeforeRead)
        #expect(h.engine.snapshot.dailyHandledCount == 2)
        #expect(h.engine.snapshot.lastHandledAt == now)
    }

    @Test("New incoming message auto-wakes snoozed card while preserving prior snoozed messages")
    func incomingMessageWakesSnoozedAndPreservesMessages() {
        let h = makeHarness()
        let now = h.clock.now()
        let group3a = makeNotif(title: "QA팀", body: "최QA: 기존 알림", deliveredDate: now.addingTimeInterval(-15), channelId: "2004")
        let group3b = makeNotif(title: "QA팀", body: "최QA: 신규 알림", deliveredDate: now, channelId: "2004")

        h.engine.showBatch([group3a], bypassFilter: false)
        let qaId = h.engine.snapshot.cards.first(where: { $0.channelId == "2004" })!.id
        h.engine.snoozeCard(cardId: qaId, duration: 1800)
        h.engine.show(group3b)

        #expect(h.engine.snapshot.snoozedCards.isEmpty)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "2004" })?.messages.count == 2)
    }

    @Test("shouldUseDeepLink covers all 6 policy matrix cases")
    func shouldUseDeepLinkMatrix() {
        #expect(BoardEngine.shouldUseDeepLink(channelId: "5001", isDoorayRunning: true, preferDeepLink: true, optionPressed: false))
        #expect(!BoardEngine.shouldUseDeepLink(channelId: "5001", isDoorayRunning: true, preferDeepLink: true, optionPressed: true))
        #expect(!BoardEngine.shouldUseDeepLink(channelId: "5001", isDoorayRunning: true, preferDeepLink: false, optionPressed: false))
        #expect(BoardEngine.shouldUseDeepLink(channelId: "5001", isDoorayRunning: true, preferDeepLink: false, optionPressed: true))
        #expect(BoardEngine.shouldUseDeepLink(channelId: "5001", isDoorayRunning: false, preferDeepLink: false, optionPressed: false))
        #expect(!BoardEngine.shouldUseDeepLink(channelId: "demo-dm", isDoorayRunning: false, preferDeepLink: true, optionPressed: true))
    }

    @Test("Card activation, top-priority open, and attachment link retain unread cards until the room is read")
    func activationRetainsUnreadCardsUntilRead() {
        let workspace = StubWorkspace()
        workspace.isRunning = true
        let h = makeHarness(
            settings: SettingsSnapshot(mentionKeywords: ["@김개발"], doorayMemberId: "123456", useDeepLinkOnCardClick: true),
            workspace: workspace
        )
        let now = h.clock.now()
        let httpAtt = NotificationAttachment(title: "t", text: nil, titleLink: "https://example.dooray.com/task/1", colorHex: "#6a7dd0")
        let unreadDM = makeNotif(title: "김리뷰", body: "PR 확인 부탁해요", deliveredDate: now, channelId: "5001", account: 0)
        let unreadNews = makeNotif(title: "Dooray! News", body: "Comment", deliveredDate: now.addingTimeInterval(-5), channelId: "5002", attachment: httpAtt)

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

        readRoom(h.engine, "5001")
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.channelId == "5002")
    }

    @Test("Waking snoozed card in banner mode emits .showBanner instead of silent drop")
    func wakeSnoozedCardInBannerModeEmitsShowBanner() {
        let h = makeHarness()
        let notif = makeNotif(title: "기획팀", body: "검토 완료", deliveredDate: h.clock.now(), isTest: true, channelId: "3003")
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
                title: "Demo", body: "Sender: Notice \(sequence)",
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
        #expect(card.messages.map(\.id) == items.reversed().prefix(8).map(\.id))
        #expect(card.overflowMessageCount == 1)
    }

    @Test("FakeScheduler deterministically wakes snoozed card when time advances")
    func deterministicSnoozeWakeWithFakeScheduler() {
        let h = makeHarness()
        let notif = makeNotif(title: "인프라팀", body: "김인프라: 점검 시작", deliveredDate: h.clock.now(), channelId: "4001")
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
        let h = makeHarness(
            settings: SettingsSnapshot(
                mentionKeywords: ["@김개발"],
                hiddenChannelIds: ["101"],
                isPaused: true,
                playSoundOnHighPriority: true
            )
        )
        let now = h.clock.now()
        let dm = makeNotif(title: "이디자인", body: "DM", deliveredDate: now, channelId: "100")
        #expect(h.engine.showBatch([dm], bypassFilter: false).isEmpty)

        h.store.update { $0.isPaused = false }
        let hidden = makeNotif(title: "숨김방", body: "무시됨", deliveredDate: now, channelId: "101")
        var alreadyRead = makeNotif(title: "읽은방", body: "지연알림", deliveredDate: now, channelId: "102", channelSeq: 5)
        alreadyRead.roomReadAccountGeneration = 0
        h.engine.markRoomsRead([RoomReadReceipt(channelId: "102", through: 5)], tenantHost: nil, accountGeneration: 0)
        let photo = makeNotif(title: "사진방", body: "박사진: 사진을 보냈습니다.", deliveredDate: now, channelId: "9001")

        let effects = h.engine.showBatch([dm, dm, hidden, alreadyRead, photo], bypassFilter: false)
        #expect(h.engine.snapshot.cards.count == 2)
        #expect(h.engine.snapshot.cards.first?.messages.count == 1) // the same message twice
        #expect(effects.contains(.playHighPrioritySound))
        #expect(effects.contains(.requestAttachmentEnrichment(notification: photo, channelId: "9001")))
    }

    @Test("High-priority sound waits two elapsed seconds regardless of system clock changes",
          arguments: [-3600.0, 0.0, 3600.0])
    func highPrioritySoundUsesElapsedTime(wallAdjustment: TimeInterval) {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, playSoundOnHighPriority: true))

        func presentsWithSound(_ number: Int64) -> Bool {
            let notification = makeNotif(title: "사용자\(number)", body: "DM",
                                         deliveredDate: h.clock.now(), channelId: "\(number)")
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
        let oldGroup = makeNotif(title: "일반방", body: "박리드: 오래된 메시지", deliveredDate: t0, channelId: "11")
        let oldDM = makeNotif(title: "이디자인", body: "오래된 DM", deliveredDate: t0, channelId: "12")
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
            makeNotif(title: "Example",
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
        let att = NotificationAttachment(title: "태스크", text: "@김개발 확인", titleLink: "https://example.dooray.com/1", colorHex: "#6a7dd0")
        let bot = makeNotif(title: "Dooray! News", body: "Comment", deliveredDate: h.clock.now(), channelId: "8888", attachment: att, account: 0)
        h.engine.show(bot)

        readRoom(h.engine, "8888")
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
        let msg = makeNotif(title: "알림방", body: "홍길동: @김개발 확인", deliveredDate: now, channelId: "7001", rule: MentionRule())
        let testMsg = makeNotif(title: "테스트", body: "테스트 본문", deliveredDate: now, isTest: true, channelId: "7002")
        h.engine.showBatch([msg, testMsg], bypassFilter: false)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "7001" })?.highestPriority == .group)

        h.store.update { $0.mentionKeywords = ["@김개발"] }
        h.engine.reclassifyAll()
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "7001" })?.highestPriority == .mention)

        h.engine.markAllRead(includeTest: false)
        #expect(h.engine.snapshot.cards.count == 1)
        #expect(h.engine.snapshot.cards.first?.channelId == "7002")

        #expect(h.engine.roomMuteTarget(for: testMsg) == nil)
        h.engine.muteRoom(.conversation("7002"))
        #expect(h.engine.snapshot.cards.first?.messages.first?.id == testMsg.id)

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
        let nextDayMsg = makeNotif(title: "새날", body: "내일 알림", deliveredDate: h.clock.now(), channelId: "next-day")
        h.engine.show(nextDayMsg)
        h.engine.clearBoard(includePinned: true)
        #expect(h.engine.snapshot.dailyHandledCount == 1)
    }

    @Test("A renamed room keeps one card, and wakeAllSnoozedCards wakes it")
    func renamedRoomSharesCardAndWakeAll() {
        let h = makeHarness()
        let now = h.clock.now()
        let before = makeNotif(title: "개편전이름", body: "박리드: 기존", deliveredDate: now.addingTimeInterval(-10), channelId: "6001")
        let after = makeNotif(title: "개편후이름", body: "박리드: 신규", deliveredDate: now, channelId: "6001")
        h.engine.showBatch([before, after], bypassFilter: false)
        #expect(h.engine.snapshot.cards.map(\.title) == ["개편후이름"])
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
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: .banner,
                mentionKeywords: ["@김개발"],
                doorayMemberId: "123456",
                useDeepLinkOnCardClick: true
            ),
            workspace: workspace
        )
        let now = h.clock.now()
        let bot = makeNotif(title: "GitHub Actions", body: "GitHub Bot: build ok", deliveredDate: now, channelId: "7100")
        let dm = makeNotif(title: "이디자인", body: "확인 부탁해요", deliveredDate: now.addingTimeInterval(1), channelId: "7200")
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

    @Test("Step 1 audit: snooze wake skipped while locked, grace prevents immediate expire")
    func snoozeLockWakeAndGrace() {
        let h = makeHarness(
            settings: SettingsSnapshot(
                displayMode: .banner,
                mentionKeywords: ["@김개발"],
                autoExpireOption: .minutes30,
                keepHighPriorityOnAutoExpire: false,
                playSoundOnHighPriority: true
            )
        )
        let notif = makeNotif(title: "일반방", body: "박리드: 리마인드", deliveredDate: h.clock.now(), channelId: "901")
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
        let lockedBanner = makeNotif(title: "이디자인", body: "잠금중 DM", deliveredDate: h.clock.now(), channelId: "902")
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
    }

    @Test("Step 1 audit: watcher status watching->watching avoids board re-render, rollover clears lastHandledAt")
    func watcherStatusAndRollover() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"])
        )
        // Watching status transition with same appId must not emit .renderBoard
        let firstWatch = h.engine.updateConnectionStatus(.connected)
        #expect(firstWatch.count == 1)
        let nextWatch = h.engine.updateConnectionStatus(.connected)
        #expect(nextWatch.isEmpty)

        // Midnight rollover via setDisplaySleeping(false) resets dailyHandledCount and lastHandledAt
        let n1 = makeNotif(title: "이디자인", body: "안녕", deliveredDate: h.clock.now(), channelId: "1")
        h.engine.show(n1)
        h.engine.dismissCard(cardId: h.engine.snapshot.cards.first!.id)
        #expect(h.engine.snapshot.dailyHandledCount == 1)
        #expect(h.engine.snapshot.lastHandledAt != nil)

        h.clock.advance(by: 24 * 3600)
        _ = h.engine.setDisplaySleeping(true)
        _ = h.engine.setDisplaySleeping(false)
        #expect(h.engine.snapshot.dailyHandledCount == 0)
        #expect(h.engine.snapshot.lastHandledAt == nil)
    }

    @Test("Step 2 audit: banner mode emits .dismissBanner(id), lock emits activeCount 0, reclassifyAll updates history and active banners")
    func bannerDismissEffectsLockZeroAndReclassify() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: [])
        )
        let now = h.clock.now()
        let b1 = makeNotif(title: "일반방1", body: "박리드: 일반 메시지 @김개발", deliveredDate: now, channelId: "c1", rule: MentionRule(), account: 0)
        let b2 = makeNotif(title: "이디자인", body: "DM 메시지", deliveredDate: now.addingTimeInterval(1), channelId: "c2", rule: MentionRule())
        _ = h.engine.showBatch([b1, b2], bypassFilter: false)
        #expect(h.engine.visibleCount == 2)

        // reclassifyAll with new keyword updates b1 and emits .showBanner(updated b1)
        h.store.update { $0.mentionKeywords = ["@김개발"] }
        let reclassEffects = h.engine.reclassifyAll()
        #expect(reclassEffects.contains(where: {
            if case .showBanner(let shown) = $0 { return shown.id == b1.id && shown.priority == .mention }
            return false
        }))

        // A room read emits .dismissBanner(b1.id)
        let readEffects = readRoom(h.engine, "c1")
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
        let b3 = makeNotif(title: "이디자인", body: "잠금전 DM", deliveredDate: now.addingTimeInterval(2), channelId: "c3")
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

        let shortMsg1 = makeNotif(title: "기획 논의방", body: "안녕하세요", deliveredDate: now, channelId: "sum1")
        let shortMsg2 = makeNotif(title: "기획 논의방", body: "잠시만요", deliveredDate: now.addingTimeInterval(1), channelId: "sum1")
        let shortCard = ChannelCard(channelId: "sum1", title: "기획 논의방", messages: [shortMsg2, shortMsg1])
        #expect(!CardSummaryPolicy.shouldSummarize(shortCard))

        let medMsg1 = makeNotif(title: "배포 협의방", body: String(repeating: "가", count: 35), deliveredDate: now, channelId: "sum-2msg")
        let medMsg2 = makeNotif(title: "배포 협의방", body: String(repeating: "나", count: 35), deliveredDate: now.addingTimeInterval(1), channelId: "sum-2msg")
        let twoMsgRichCard = ChannelCard(channelId: "sum-2msg", title: "배포 협의방", messages: [medMsg2, medMsg1])
        #expect(CardSummaryPolicy.shouldSummarize(twoMsgRichCard))

        let shortMsg3 = makeNotif(title: "기획 논의방", body: "배포 일정 확정", deliveredDate: now.addingTimeInterval(2), channelId: "sum1")
        let threeMsgCard = ChannelCard(channelId: "sum1", title: "기획 논의방", messages: [shortMsg3, shortMsg2, shortMsg1])
        #expect(CardSummaryPolicy.shouldSummarize(threeMsgCard))

        let longBody = String(repeating: "가", count: 130)
        let longMsg = makeNotif(title: "장문 공지", body: longBody, deliveredDate: now, channelId: "sum2")
        let longCard = ChannelCard(channelId: "sum2", title: "장문 공지", messages: [longMsg])
        #expect(CardSummaryPolicy.shouldSummarize(longCard))

        let testCard = ChannelCard(channelId: nil, title: "테스트", messages: [
            makeNotif(title: "테스트", body: longBody, deliveredDate: now, isTest: true)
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
        let msg4 = makeNotif(title: "기획 논의방", body: "QA 완료", deliveredDate: now.addingTimeInterval(10), channelId: "sum1")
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
    func learnedNonDMChannelMemoryAndAttachmentBots() {
        let h = makeHarness()
        let now = h.clock.now()

        // 1. Generically-named room learns group identity once 2 distinct senders appear
        let m1 = makeNotif(title: "프로젝트 알파", body: "김개발: 안녕하세요", deliveredDate: now, channelId: "9100")
        let m2 = makeNotif(title: "프로젝트 알파", body: "박리드: 확인", deliveredDate: now.addingTimeInterval(1), channelId: "9100")
        h.engine.showBatch([m1, m2], bypassFilter: false)

        let customBotNoKeyword = makeNotif(title: "프로젝트 알파", body: "Release Helper", deliveredDate: now.addingTimeInterval(2), channelId: "9100")
        h.engine.show(customBotNoKeyword)
        let alphaCard = h.engine.snapshot.cards.first(where: { $0.channelId == "9100" })
        #expect(alphaCard?.messages.first(where: { $0.id == customBotNoKeyword.id })?.priority == .group)

        // 2. 1:1 DM with a single quoted sender prefix is NOT poisoned into a group room
        let dmQuote = makeNotif(title: "이디자인", body: "박리드: 이렇게?", deliveredDate: now.addingTimeInterval(3), channelId: "9200")
        h.engine.show(dmQuote)
        let dmFollowup = makeNotif(title: "이디자인", body: "네 맞아요", deliveredDate: now.addingTimeInterval(4), channelId: "9200")
        h.engine.show(dmFollowup)
        let dmCard = h.engine.snapshot.cards.first(where: { $0.channelId == "9200" })
        #expect(dmCard?.messages.first(where: { $0.id == dmFollowup.id })?.priority == .dm)

        // 3. Room that received a .bot notification downgrades subsequent no-colon non-keyword message to .group
        let botFirst = makeNotif(title: "운영 현황", body: "Alert Monitor", deliveredDate: now.addingTimeInterval(5), channelId: "9300")
        h.engine.show(botFirst)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "9300" })?.highestPriority == .bot)
        let customAfterBot = makeNotif(title: "운영 현황", body: "Custom Reporter", deliveredDate: now.addingTimeInterval(6), channelId: "9300")
        h.engine.show(customAfterBot)
        let opsCard = h.engine.snapshot.cards.first(where: { $0.channelId == "9300" })
        #expect(opsCard?.messages.first(where: { $0.id == customAfterBot.id })?.priority == .group)

        // 4. A senderless message that carries an attachment is a bot's, not a DM
        let richAtt = NotificationAttachment(title: "리포트 요약", text: "상태 정상", titleLink: "https://example.dooray.com/report/1", colorHex: "#6a7dd0")
        let plain = makeNotif(title: "신규 룸", body: "Custom Feed", deliveredDate: now.addingTimeInterval(7), channelId: "9400")
        let withAttachment = makeNotif(title: "신규 피드", body: "Status Feed", deliveredDate: now.addingTimeInterval(8),
                                       channelId: "9500", attachment: richAtt)
        h.engine.showBatch([plain, withAttachment])
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "9400" })?.highestPriority == .dm)
        #expect(h.engine.snapshot.cards.first(where: { $0.channelId == "9500" })?.highestPriority == .bot)
    }

    @Test("Learned bot room identity does not hide a DM from another account",
          arguments: [DisplayMode.dedicatedBoard, .banner], [true, false])
    func learnedBotRoomIsAccountScoped(mode: DisplayMode, sameHost: Bool) throws {
        var settings = SettingsSnapshot(displayMode: mode)
        settings.filterMode = .dmAndMentionOnly
        let h = makeHarness(settings: settings)
        let now = h.clock.now()
        let title = "이디자인"
        var bot = makeNotif(title: title, body: "Alert Monitor", deliveredDate: now, channelId: "9300")
        bot.tenantHost = "alpha.example"
        bot.accountDiscriminator = String(repeating: "a", count: 64)
        try #require(bot.priority == .bot)
        h.engine.show(bot)

        let channelId = bot.channelId
        func isDisplayed(_ notification: DoorayNotification) -> Bool {
            let effects = h.engine.show(notification)
            return mode == .banner ? presented(effects).contains(notification.id) :
                h.engine.snapshot.cards.contains { $0.messages.contains { $0.id == notification.id } }
        }

        var sameAccount = makeNotif(title: "Renamed", body: "다시 볼게요",
                                    deliveredDate: now.addingTimeInterval(1), channelId: channelId)
        sameAccount.tenantHost = bot.tenantHost
        sameAccount.accountDiscriminator = bot.accountDiscriminator
        var otherAccount = makeNotif(title: title, body: "네 맞아요",
                                     deliveredDate: now.addingTimeInterval(2), channelId: channelId)
        otherAccount.tenantHost = sameHost ? bot.tenantHost : "beta.example"
        otherAccount.accountDiscriminator = String(repeating: "b", count: 64)
        try #require(sameAccount.priority == .dm && otherAccount.priority == .dm)
        #expect(isDisplayed(sameAccount) == false)
        #expect(isDisplayed(otherAccount))
    }

    @Test("Different tenants' senders do not establish a shared group room")
    func senderBasedRoomLearningIsTenantScoped() throws {
        var settings = SettingsSnapshot(displayMode: .dedicatedBoard)
        settings.filterMode = .dmAndMentionOnly
        let h = makeHarness(settings: settings)
        let now = h.clock.now()
        let title = "이디자인"
        let channelId = "9300"
        var first = makeNotif(title: title, body: "김개발: 회의 시작", deliveredDate: now, channelId: channelId)
        first.tenantHost = "alpha.example"
        first.accountDiscriminator = String(repeating: "a", count: 64)
        var second = makeNotif(title: title, body: "박리드: 일정 변경", deliveredDate: now.addingTimeInterval(1),
                               channelId: channelId)
        second.tenantHost = "beta.example"
        second.accountDiscriminator = String(repeating: "b", count: 64)
        try #require(first.sender != nil && second.sender != nil && first.sender != second.sender)
        h.engine.showBatch([first, second], bypassFilter: false)

        var dm = makeNotif(title: title, body: "네 맞아요", deliveredDate: now.addingTimeInterval(2),
                           channelId: channelId)
        dm.tenantHost = second.tenantHost
        dm.accountDiscriminator = second.accountDiscriminator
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
        var first = makeNotif(title: "첫 대화", body: body, deliveredDate: now, channelId: "9300")
        first.tenantHost = "alpha.example"
        first.accountDiscriminator = String(repeating: "a", count: 64)
        var second = makeNotif(title: "다른 대화", body: body, deliveredDate: now.addingTimeInterval(1), channelId: "9400")
        second.tenantHost = "beta.example"
        second.accountDiscriminator = String(repeating: "b", count: 64)
        try #require(first.priority == .dm && second.priority == .dm)
        h.engine.show(first)
        h.engine.show(second)
        let displayedDMs = h.engine.snapshot.cards.flatMap(\.messages).filter { $0.priority == .dm }.map(\.id)
        #expect(Set(displayedDMs) == Set([first.id, second.id]))
    }

    @Test("A bot room does not hide a DM from another room with the same title",
          arguments: [DisplayMode.dedicatedBoard, .banner])
    func sameTitleBotRoomDoesNotHideDM(mode: DisplayMode) {
        var settings = SettingsSnapshot(displayMode: mode)
        settings.filterMode = .dmAndMentionOnly
        let h = makeHarness(settings: settings)
        let now = h.clock.now()
        let title = "이디자인"
        let bot = makeNotif(title: title, body: "Alert Monitor", deliveredDate: now, channelId: "9300")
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

        let sameRoom = makeNotif(title: title, body: "알겠습니다", deliveredDate: now.addingTimeInterval(1), channelId: "9300")
        let dm = makeNotif(title: title, body: "네 맞아요", deliveredDate: now.addingTimeInterval(3), channelId: "9200")
        #expect([sameRoom.priority, dm.priority] == [.dm, .dm])
        #expect(displayedPriorities(for: sameRoom).isEmpty)
        #expect(displayedPriorities(for: dm) == [.dm])
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner])
    func distinctGrafanaPhotosRequestSeparatePreviews(mode: DisplayMode) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: mode))
        let channelId = "400"
        let now = h.clock.now()
        let first = makeNotif(title: "Monitoring", body: "Grafana: 사진을 보냈습니다.",
                              deliveredDate: now, channelId: channelId)
        let second = makeNotif(title: first.title, body: first.body,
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
        #expect(Set(visible.map(\.id)) == [first.id, second.id])
    }

    @Test("A thread read retires folded bot replies one sequence at a time", arguments: ["board", "snoozed", "banner"])
    func threadReadRetiresFoldedRepliesBySequence(surface: String) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let thread = ThreadIdentity(channelId: "400", parentRoom: "Builds", topic: "Deploy")
        func reply(_ seq: Int64, after seconds: TimeInterval) -> DoorayNotification {
            DoorayNotification(
                title: "Builds | Deploy", subtitle: nil, body: "Build completed.", sender: "GitHub Bot", priority: .bot,
                deliveredDate: h.clock.now().addingTimeInterval(seconds), isTest: false,
                channelId: thread.channelId, thread: thread, channelSeq: seq
            )
        }
        let first = reply(4, after: 0)
        let second = reply(5, after: 30)
        engine.showBatch([first, second], bypassFilter: false)
        let card = try #require(engine.snapshot.cards.first)
        try #require(card.messages.map(\.repeatCount) == [2])
        if surface != "board" {
            engine.snoozeCard(cardId: card.id, duration: 60)
            if surface == "banner" {
                let id = try #require(engine.snapshot.snoozedCards.first?.id)
                engine.setDisplayMode(.banner)
                engine.wakeSnoozedCard(cardId: id)
            }
        }
        func remaining() -> [DoorayNotification] {
            switch surface {
            case "snoozed": engine.snapshot.snoozedCards.flatMap(\.card.messages)
            case "banner": engine.bannerNotifications
            default: engine.snapshot.cards.flatMap(\.messages)
            }
        }

        engine.markThreadRead(channelId: thread.channelId, through: 4)
        #expect(remaining().map(\.repeatCount) == [1])
        #expect(remaining().map(\.channelSeq) == [5])
        #expect(remaining().map(\.deliveredDate) == [second.deliveredDate])
        #expect(engine.snapshot.dailyHandledCount == 1)

        engine.markThreadRead(channelId: thread.channelId, through: 5)
        #expect(remaining().isEmpty)
        #expect(engine.snapshot.dailyHandledCount == 2)
    }

    @Test func foldedBurstRetainsABoundedNumberOfReceipts() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let now = h.clock.now()
        let burst = (0...256).map { index in
            makeNotif(title: "Builds", body: "GitHub Bot: Build completed.",
                      deliveredDate: now.addingTimeInterval(Double(index)), channelId: "400", account: 0)
        }
        engine.showBatch(burst, bypassFilter: false)
        engine.showBatch((1...10).map { index in
            makeNotif(title: "Builds", body: "Alex: Deployment step \(index)",
                      deliveredDate: now.addingTimeInterval(Double(index + 270)), channelId: "400", account: 0)
        }, bypassFilter: false)
        let before = try #require(engine.snapshot.cards.first)
        try #require(before.retainedMessages.last?.repeatCount == 256 && before.overflowMessageCount == 3)
        // The oldest receipt was dropped, so this read has only the second left to retire.
        readRoom(engine, "400", through: burst[1].channelSeq)
        #expect(engine.snapshot.cards.first?.retainedMessages.last?.repeatCount == 255)
        #expect(engine.snapshot.dailyHandledCount == 1)
    }

    @Test(arguments: [true, false])
    func partialRoomReadKeepsOnlyNewerBotReceipt(folded: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let now = h.clock.now()
        let old = makeNotif(title: "Grafana Alerts", body: "Grafana: [FIRING:1] High CPU Usage on api-node-01",
                            deliveredDate: now, channelId: "400", account: 0)
        let newerBody = folded ? old.body : "Grafana: [FIRING:1] High memory usage on api-node-01"
        let newer = makeNotif(title: old.title, body: newerBody,
                              deliveredDate: now.addingTimeInterval(30), channelId: old.channelId, account: 0)
        h.engine.show(old)
        h.engine.show(newer)
        let before = try #require(h.engine.snapshot.cards.first?.messages)
        try #require(before.map(\.repeatCount) == (folded ? [2] : [1, 1]))

        readRoom(h.engine, "400", through: old.channelSeq)

        let after = try #require(h.engine.snapshot.cards.first?.messages)
        #expect(after.map(\.deliveredDate) == [newer.deliveredDate])
        #expect(after.map(\.repeatCount) == [1])
        readRoom(h.engine, "400", through: newer.channelSeq)
        #expect(h.engine.snapshot.cards.isEmpty)
    }

    @Test(arguments: ["dismiss", "clear", "open", "snooze"], [false, true])
    func wokenFoldedBannerRemovalRetiresItsBoardCopies(action: String, partialRead: Bool) throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let engine = h.engine
        let (older, newer) = try snoozeFoldedBotBurst(engine, now: h.clock.now())
        let snoozedID = try #require(engine.snapshot.snoozedCards.first?.id)
        engine.setDisplayMode(.banner)
        if partialRead { readRoom(engine, "400", through: older.channelSeq) }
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

        let effects = readRoom(engine, "400", through: older.channelSeq)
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
        readRoom(engine, "400", through: newer.channelSeq)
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
        readRoom(engine, "400", through: older.channelSeq)
        try #require(presented(engine.wakeSnoozedCard(cardId: snoozedID)) == [older.id])
        if switchBackBeforeReplay { engine.setDisplayMode(.dedicatedBoard) }

        engine.replayNotification(id: older.id)

        if !switchBackBeforeReplay {
            #expect(engine.bannerNotifications.map(\.repeatCount) == [2])
            #expect(engine.bannerNotifications.map(\.deliveredDate) == [newer.deliveredDate])
            engine.setDisplayMode(.dedicatedBoard)
        }
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount) == [2])
        // The position the server already reported does not take the replay back.
        readRoom(engine, "400", through: older.channelSeq)
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.repeatCount) == [2])
        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.deliveredDate) == [newer.deliveredDate])
        readRoom(engine, "400", through: newer.channelSeq)
        #expect(engine.snapshot.cards.isEmpty)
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
            let effects = readRoom(engine, "400")
            #expect(effects.contains(.dismissBanner(older.id)))
        }

        engine.setDisplayMode(.dedicatedBoard)
        #expect(engine.snapshot.cards.flatMap(\.messages) == (readAll ? [] : [banner]))
        #expect(engine.snapshot.dailyHandledCount == (readAll ? 2 : 0))
        #expect(engine.snapshot.recentNotifications.map(\.id) == [newer.id, older.id])
    }

    private func snoozeFoldedBotBurst(_ engine: BoardEngine, now: Date) throws -> (DoorayNotification, DoorayNotification) {
        let older = makeNotif(title: "Grafana Alerts", body: "Grafana: [FIRING:1] High CPU Usage on api-node-01",
                              deliveredDate: now.addingTimeInterval(-30), channelId: "400", account: 0)
        let newer = makeNotif(title: older.title, body: older.body, deliveredDate: now, channelId: older.channelId, account: 0)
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
        let alerts = (0..<3).map { i in
            makeNotif(
                title: "Grafana Alerts",
                body: "Grafana: [FIRING:1] High CPU Usage on api-node-01",
                deliveredDate: now.addingTimeInterval(TimeInterval(i * 30)), channelId: "400"
            )
        }
        for alert in [alerts[0], alerts[2], alerts[1]] { h.engine.show(alert) }
        let messages = try #require(h.engine.snapshot.cards.first?.messages)
        try #require(messages.map(\.repeatCount) == [3])
        try #require(h.engine.snapshot.recentNotifications.map(\.id) == alerts.reversed().map(\.id))

        if replay {
            #expect(h.engine.recentHistory().filter { !$0.isCurrentlyVisible }.map(\.id) == [])
            #expect(h.engine.nextDisappearedReplayCandidate() == nil)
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
        let a1 = makeNotif(title: "방 A", body: "김개발: A1", deliveredDate: t0, channelId: "chA")
        let b1 = makeNotif(title: "방 B", body: "김개발: B1", deliveredDate: t0.addingTimeInterval(10), channelId: "chB")
        let b2 = makeNotif(title: "방 B", body: "박리드: B2", deliveredDate: t0.addingTimeInterval(20), channelId: "chB")
        let c1 = makeNotif(title: "방 C", body: "이디자인", deliveredDate: t0.addingTimeInterval(30), channelId: "chC")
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
        let ba = makeNotif(title: "배너 A", body: "김개발: 1", deliveredDate: t0, channelId: "bA")
        let bb = makeNotif(title: "배너 B", body: "김개발: 2", deliveredDate: t0.addingTimeInterval(1), channelId: "bB")
        let bc = makeNotif(title: "배너 C", body: "김개발: 3", deliveredDate: t0.addingTimeInterval(2), channelId: "bC")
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

        let bd = makeNotif(title: "배너 D", body: "김개발: 4", deliveredDate: t0.addingTimeInterval(3), channelId: "bD")
        hb.engine.show(bd)
        hb.engine.dismissVisible()
        let r4 = hb.engine.replayLatest()
        #expect(r4.contains(.showBanner(bd)))

        // 3. Cold-start fallback candidates step sequentially and deduplicate
        let hCold = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let n1 = makeNotif(title: "콜드 1", body: "김개발: 1", deliveredDate: t0, channelId: "c1")
        let n2 = makeNotif(title: "콜드 2", body: "김개발: 2", deliveredDate: t0.addingTimeInterval(1), channelId: "c2")
        let n3 = makeNotif(title: "콜드 3", body: "김개발: 3", deliveredDate: t0.addingTimeInterval(2), channelId: "c3")
        hCold.engine.replayLatest(fallbackCandidates: [n3, n2, n1])
        #expect(hCold.engine.snapshot.cards.map(\.channelId) == ["c3"])
        hCold.engine.replayLatest(fallbackCandidates: [n3, n2, n1])
        #expect(Set(hCold.engine.snapshot.cards.compactMap(\.channelId)) == ["c3", "c2"])
        hCold.engine.replayLatest(fallbackCandidates: [n3, n2, n1])
        #expect(Set(hCold.engine.snapshot.cards.compactMap(\.channelId)) == ["c3", "c2", "c1"])

        // 4. A message that was read before it arrived is still captured in recentNotifications, whereas muted rooms are excluded
        let hReadSkip = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, hiddenChannelIds: ["7002"]))
        var skippedRead = makeNotif(title: "스킵된방", body: "박리드: 놓친 메시지", deliveredDate: t0, channelId: "7001", channelSeq: 3)
        skippedRead.roomReadAccountGeneration = 0
        hReadSkip.engine.markRoomsRead([RoomReadReceipt(channelId: "7001", through: 3)], tenantHost: nil, accountGeneration: 0)
        let mutedNotif = makeNotif(title: "숨긴방", body: "박리드: 숨김", deliveredDate: t0.addingTimeInterval(1), channelId: "7002")
        hReadSkip.engine.showBatch([skippedRead, mutedNotif], bypassFilter: false)
        #expect(hReadSkip.engine.snapshot.cards.isEmpty)
        #expect(hReadSkip.engine.snapshot.recentNotifications.map(\.id) == [skippedRead.id])
        hReadSkip.engine.replayLatest()
        #expect(hReadSkip.engine.snapshot.cards.first?.channelId == "7001")

        // Hiding a room also removes its notifications from recent history.
        hReadSkip.engine.muteRoom(.conversation("7001"))
        #expect(hReadSkip.engine.snapshot.recentNotifications.isEmpty)

        // 5. replayNotification(id:) preserves attachment/mention, unhides board, and resists immediate auto-expire
        let hSel = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, mentionKeywords: ["@김개발"], autoExpireOption: .minutes30, isBoardHidden: true))
        let oldDelivered = hSel.clock.now().addingTimeInterval(-3600)
        let att = NotificationAttachment(title: "이슈 #1", text: "@김개발 확인", titleLink: "https://example.dooray.com/1", colorHex: "#6a7dd0")
        let botOld = makeNotif(title: "Dooray! News", body: "Comment", deliveredDate: oldDelivered, channelId: "8888", attachment: att, account: 0)
        hSel.engine.show(botOld)
        readRoom(hSel.engine, "8888")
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
            let item = makeNotif(title: "방-\(i)", body: "김개발: \(i)", deliveredDate: t0.addingTimeInterval(Double(i)), channelId: "all-\(i)")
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
        func arrive(_ title: String) -> [BoardEffect] {
            h.engine.show(makeNotif(title: title, body: String(repeating: "긴 업무 보고 내용입니다. ", count: 12),
                                    deliveredDate: h.clock.now(), channelId: title))
        }
        func fail(_ request: (cardId: UUID, fingerprint: String), timedOut: Bool) {
            h.engine.applyCardSummary(cardId: request.cardId, fingerprint: request.fingerprint, summary: nil,
                                      isTransientFailure: false, timedOut: timedOut)
        }

        let first = try #require(summaryRequests(arrive("방A")).first)
        fail(first, timedOut: true)
        h.scheduler.advance(by: 30)
        // A second card times out later, so it is due later too.
        let second = try #require(summaryRequests(arrive("방B")).first)
        #expect(second.cardId != first.cardId)
        fail(second, timedOut: true)
        // Unrelated arrivals must not bring the retry forward.
        #expect(summaryRequests(h.engine.show(makeNotif(title: "방C", body: "짧은 인사", deliveredDate: h.clock.now(), channelId: "방C"))).isEmpty)
        #expect(scheduled.elements.isEmpty)

        h.scheduler.advance(by: 30)
        #expect(summaryRequests(scheduled.elements).map(\.fingerprint) == [first.fingerprint])
        h.scheduler.advance(by: 30)
        #expect(summaryRequests(scheduled.elements).map(\.fingerprint) == [first.fingerprint, second.fingerprint])

        fail(first, timedOut: true)
        fail(second, timedOut: false)
        h.scheduler.advance(by: 600)
        #expect(summaryRequests(scheduled.elements).count == 2)
        #expect(summaryRequests(arrive("방A")).count == 1, "new content starts over")
    }

    @Test("A retry that falls due while the board is hidden waits for it to be shown")
    func timedOutSummaryRetryWaitsForVisibleBoard() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, enableOnDeviceSummary: true))
        let scheduled = ScheduledEffects()
        h.engine.onScheduledEffects = { scheduled.append($0) }
        let request = try #require(summaryRequests(h.engine.show(makeNotif(
            title: "방A", body: String(repeating: "긴 업무 보고 내용입니다. ", count: 12), deliveredDate: h.clock.now(), channelId: "방A"
        ))).first)
        h.engine.applyCardSummary(cardId: request.cardId, fingerprint: request.fingerprint, summary: nil, isTransientFailure: false, timedOut: true)
        h.engine.setBoardHidden(true)
        h.scheduler.advance(by: 120)
        #expect(scheduled.elements.isEmpty)
        #expect(summaryRequests(h.engine.setBoardHidden(false)).map(\.fingerprint) == [request.fingerprint])
    }

    @Test("Step 1: attachment.title invalidates summary fingerprint, unhide triggers summary, and failure backs off")
    func step1SummaryAndStateInvariants() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 1. Fingerprint changes when title-only attachment is added
        let baseMsg = makeNotif(title: "Dooray! News", body: String(repeating: "가", count: 130), deliveredDate: now, channelId: "fp-ch")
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
        let unrelated = makeNotif(title: "이디자인", body: "짧은 인사", deliveredDate: now.addingTimeInterval(1), channelId: "other-ch")
        let nextEffects = hHidden.engine.show(unrelated)
        #expect(!nextEffects.contains(where: { if case .requestCardSummary = $0 { return true }; return false }))

        // 5. Cross-room broadcast custom webhook downgrades first card from .dm -> .bot and learns non-DM
        let hBroadcast = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let hook1 = makeNotif(title: "일반채널A", body: "커스텀알람", deliveredDate: now, channelId: "9101")
        _ = hBroadcast.engine.show(hook1)
        #expect(hBroadcast.engine.snapshot.cards.first?.highestPriority == .dm)

        let hook2 = makeNotif(title: "일반채널B", body: "커스텀알람", deliveredDate: now.addingTimeInterval(2), channelId: "9102")
        _ = hBroadcast.engine.show(hook2)
        #expect(hBroadcast.engine.snapshot.cards.count == 2)
        #expect(hBroadcast.engine.snapshot.cards.allSatisfy { $0.highestPriority == .bot })
        // Learned non-DM ensures follow-up message in 일반채널A without sender stays .group (not .dm)
        let followUp = makeNotif(title: "일반채널A", body: "다들 확인 부탁", deliveredDate: now.addingTimeInterval(10), channelId: "9101")
        _ = hBroadcast.engine.show(followUp)
        let cardA = hBroadcast.engine.snapshot.cards.first { $0.channelId == "9101" }
        #expect(cardA?.highestPriority == .group)
    }

    @Test(arguments: DisplayMode.allCases, [false, true])
    func replayedHistoryDoesNotTeachBotClassification(displayMode: DisplayMode, activeTenant: Bool) throws {
        let resolver = StubDeepLinkResolver(apiHost: "beta.example")
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: displayMode, filterMode: .humanOnly),
            deepLinkResolver: resolver
        )
        let body = "커스텀알람"
        var historical = makeNotif(title: "Archived room", body: body, deliveredDate: h.clock.now(), channelId: "41")
        historical.tenantHost = activeTenant ? resolver.apiHost : nil
        h.engine.replayNotification(id: historical.id, fallbackCandidates: [historical])

        var fresh = makeNotif(title: "Current room", body: body,
                              deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "42")
        fresh.tenantHost = historical.tenantHost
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
        let ack1 = makeNotif(title: "팀방", body: "김개발: 확인", deliveredDate: now, channelId: "ack-ch")
        let ack2 = makeNotif(title: "팀방", body: "박리드: 넵", deliveredDate: now.addingTimeInterval(1), channelId: "ack-ch")
        let ack3 = makeNotif(title: "팀방", body: "이디자인: 👍", deliveredDate: now.addingTimeInterval(2), channelId: "ack-ch")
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
        let m1 = makeNotif(title: "요약방1", body: "김개발: \(longText)", deliveredDate: now, channelId: "sum-c1")
        let m2 = makeNotif(title: "김개발", body: "DM 메시지", deliveredDate: now.addingTimeInterval(1), channelId: "dm-c2", rule: MentionRule())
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
            makeNotif(title: "Room \(index)", body: "예시: @김개발 확인",
                      deliveredDate: h.clock.now(), channelId: String(index))
        }
        let bot = makeNotif(title: "Dooray! News", body: "새 소식",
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

        let group = makeNotif(title: "Another", body: "예시: 새 소식",
                              deliveredDate: h.clock.now(), channelId: "6")
        let promoted = makeNotif(title: bot.title, body: "@김개발 확인",
                                 deliveredDate: h.clock.now(), channelId: bot.channelId)
        // The temporary group evicts the bot before its room reappears as a mention.
        #expect(presented(engine.showBatch([group, promoted])) == [promoted.id])
        #expect(engine.bannerNotifications.map(\.id) == Array(mentions.dropFirst()).map(\.id) + [promoted.id])
    }

    @Test func wakingMixedPriorityBannerPreservesItsWholeGroup() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let engine = h.engine
        let group = makeNotif(title: "Mixed", body: "예시: 예고",
                              deliveredDate: h.clock.now(), channelId: "1")
        let mention = makeNotif(title: "Mixed", body: "예시: @김개발 확인",
                                deliveredDate: h.clock.now(), channelId: "1")
        engine.showBatch([group, mention])
        engine.snoozeCard(cardId: mention.id, duration: 60)
        let others = (3...6).map { index in
            makeNotif(title: "Room \(index)", body: "예시: @김개발 확인",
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
        let p1 = makeNotif(title: "이디자인", body: "중요 DM", deliveredDate: now, channelId: "b-p1", rule: MentionRule())
        let bot1 = makeNotif(title: "Dooray! News", body: "봇 1", deliveredDate: now.addingTimeInterval(1), channelId: "b-bot1")
        let bot2 = makeNotif(title: "Dooray! News", body: "봇 2", deliveredDate: now.addingTimeInterval(2), channelId: "b-bot2")
        let grp1 = makeNotif(title: "일반방", body: "김개발: 안녕", deliveredDate: now.addingTimeInterval(3), channelId: "b-grp1")
        let grp2 = makeNotif(title: "일반방2", body: "박리드: 확인", deliveredDate: now.addingTimeInterval(4), channelId: "b-grp2")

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
            title: "조용히할방",
            body: "김개발: 테스트",
            deliveredDate: h.clock.now(),
            channelId: "8901"
        )
        _ = h.engine.show(nMute)
        let cardToDismiss = h.engine.snapshot.cards.first!
        _ = h.engine.dismissCard(cardId: cardToDismiss.id)
        #expect(h.engine.snapshot.dismissedHistory.count == 1)
        h.engine.muteRoom(.conversation("8901"))
        #expect(h.engine.snapshot.dismissedHistory.isEmpty)

        // 2. markCardsSummarizing batches multiple summary loading states into a single .renderBoard
        let makeLongMsg: (TimeInterval, String, String) -> DoorayNotification = { offset, title, chId in
            makeNotif(
                title: title,
                body: "박리드: " + String(repeating: "긴 업무 보고 내용입니다. ", count: 12),
                deliveredDate: h.clock.now().addingTimeInterval(offset),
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
                title: "알람방-\(i)",
                body: "Deploy Bot: ok",
                deliveredDate: h.clock.now(),
                channelId: "\(9500 + i)"
            )
            _ = h.engine.show(bot)
        }
        let laterProbe = makeNotif(
            title: "알람방-519",
            body: "서버 정상 복구",
            deliveredDate: h.clock.now(),
            channelId: "10019"
        )
        let probeEffects = h.engine.show(laterProbe)
        let renderedCard = probeEffects.compactMap { eff -> ChannelCard? in
            if case .renderBoard(let snap) = eff {
                return snap.cards.first(where: { $0.channelId == "10019" })
            }
            return nil
        }.first
        #expect(renderedCard?.highestPriority != .dm)
    }

    @Test("Milestone 2: humanOnly filter, temporary room mute + expiry, paused catch-up recording, and summary actionTag")
    func milestone2HumanOnlyTempMutePausedCatchUpAndActionTag() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .humanOnly, enableOnDeviceSummary: true))

        // 1. humanOnly filters out .bot while keeping .group, .dm, .mention
        let botMsg = makeNotif(title: "CI Alerts", body: "GitHub Bot: passed", deliveredDate: h.clock.now(), channelId: "ch-bot")
        let grpMsg = makeNotif(title: "개발팀", body: "박리드: 배포 완료", deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "8001")
        let dmMsg = makeNotif(title: "이디자인", body: "잠시 확인 부탁", deliveredDate: h.clock.now().addingTimeInterval(2), channelId: "ch-dm")
        _ = h.engine.showBatch([botMsg, grpMsg, dmMsg])
        #expect(h.engine.snapshot.cards.map(\.title) == ["이디자인", "개발팀"])

        // 2. Temporary mute removes card & blocks arrivals until expiry
        h.engine.muteRoom(.conversation("8001"), duration: 3600)
        #expect(h.engine.snapshot.cards.map(\.title) == ["이디자인"])
        let mutedArrival = makeNotif(title: "개발팀", body: "박리드: 추가 알림", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "8001")
        _ = h.engine.show(mutedArrival)
        #expect(h.engine.snapshot.cards.map(\.title) == ["이디자인"])

        h.clock.advance(by: 3601)
        _ = h.engine.pruneExpiredNotifications()
        #expect(h.store.load().mutedUntilByChannelId.isEmpty)
        let unmutedArrival = makeNotif(title: "개발팀", body: "박리드: 다시 알림", deliveredDate: h.clock.now(), channelId: "8001")
        _ = h.engine.show(unmutedArrival)
        #expect(h.engine.snapshot.cards.contains(where: { $0.title == "개발팀" }))

        // 3. Paused state records non-muted notifications in recentNotifications & increments pausedArrivalCount
        _ = h.store.update { $0.isPaused = true }
        let pausedMsg = makeNotif(title: "긴급방", body: "김개발: 장애 발생", deliveredDate: h.clock.now().addingTimeInterval(10), channelId: "ch-p")
        let pausedEffects = h.engine.show(pausedMsg)
        #expect(pausedEffects.isEmpty)
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        #expect(h.engine.snapshot.recentNotifications.contains(where: { $0.id == pausedMsg.id }))

        // 4. summaryActionTag is stored & sanitized onto ChannelCard
        _ = h.store.update { $0.isPaused = false }
        let longBody = "김개발: " + String(repeating: "API 응답 지연 원인 분석 및 핫픽스 배포 승인 요청드립니다. ", count: 5)
        let longNotif = makeNotif(title: "장애대응방", body: longBody, deliveredDate: h.clock.now().addingTimeInterval(20), channelId: "ch-sum")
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
        let msgA = makeNotif(title: "알림방A", body: "김개발: 안건 공유", deliveredDate: h.clock.now(), channelId: "ch-a", account: 0)
        let msgB = makeNotif(title: "알림방B", body: "박리드: 검토 요청", deliveredDate: h.clock.now().addingTimeInterval(1), channelId: "ch-b")
        _ = h.engine.showBatch([msgA, msgB])
        #expect(h.engine.snapshot.pausedArrivalCount == 2)
        #expect(h.engine.snapshot.cards.isEmpty)

        readRoom(h.engine, "ch-a")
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
        let msgC = makeNotif(title: "배너방", body: "이디자인: 확인", deliveredDate: h.clock.now().addingTimeInterval(2), channelId: "ch-c")
        _ = h.engine.show(msgC)
        #expect(h.engine.snapshot.pausedArrivalCount == 1)
        _ = h.store.update { $0.isPaused = false }
        let bannerReplay = h.engine.openPausedArrivals()
        #expect(h.engine.snapshot.pausedArrivalCount == 0)
        #expect(bannerReplay.contains(where: {
            if case .showBanner(let n) = $0 { return n.title == "배너방" }
            return false
        }))

        // 2. Undo a permanent or temporary room rule and restore the matching card.
        _ = h.store.update { $0.displayMode = .dedicatedBoard }
        let prefixedMsg = makeNotif(title: "[TENANT] 개발팀", body: "김개발: PR 리뷰",
                                    deliveredDate: h.clock.now().addingTimeInterval(3), channelId: "8002")
        _ = h.engine.show(prefixedMsg)
        let target = RoomMuteTarget.conversation("8002")
        for temporary in [false, true] {
            h.engine.muteRoom(target, duration: temporary ? 3600 : nil)
            #expect(!h.engine.snapshot.cards.flatMap(\.messages).contains { $0.id == prefixedMsg.id })
            h.engine.undoRoomMute(target, temporarily: temporary)
            #expect(h.store.load().hiddenChannelIds.isEmpty && h.store.load().mutedUntilByChannelId.isEmpty)
            #expect(h.engine.snapshot.cards.flatMap(\.messages).contains { $0.id == prefixedMsg.id })
        }

        // 3. Broadcast-bot downgrade in humanOnly filter keeps valid human card summary requests intact
        _ = h.store.update { $0.filterMode = .humanOnly }
        let longHuman = makeNotif(
            title: "휴먼긴방",
            body: "김개발: " + String(repeating: "배포 일정 조율 및 QA 테스트 확인 요청합니다. ", count: 5),
            deliveredDate: h.clock.now().addingTimeInterval(4),
            channelId: "ch-human"
        )
        let firstHook = makeNotif(title: "웹훅방", body: "시스템 알림: 빌드 시작", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "ch-hook")
        _ = h.engine.show(firstHook)
        let secondHook = makeNotif(title: "웹훅방", body: "시스템 알림: 빌드 성공", deliveredDate: h.clock.now().addingTimeInterval(6), channelId: "ch-hook")
        let mixedEffects = h.engine.showBatch([secondHook, longHuman])
        #expect(mixedEffects.contains(where: {
            if case .requestCardSummary(let card, _) = $0 { return card.channelId == "ch-human" }
            return false
        }))

        // 4. Fingerprint includes bot/human priority, sanitizeActionTag rejects placeholders, dismissCard cancels summary
        let botMsg = NotificationClassifier.makeNotification(
            title: "봇카드", subtitle: nil, body: "GitHub: " + String(repeating: "deploy log ", count: 12),
            deliveredDate: h.clock.now().addingTimeInterval(7), isTest: false, channelId: "ch-fp", rule: MentionRule(),
            channelSeq: 1
        )
        var groupMsg = botMsg
        groupMsg = DoorayNotification(
            id: botMsg.id, title: botMsg.title, subtitle: botMsg.subtitle,
            body: botMsg.body, sender: botMsg.sender, cleanBody: botMsg.cleanBody, priority: .group,
            deliveredDate: botMsg.deliveredDate, isTest: false, channelId: botMsg.channelId, attachment: botMsg.attachment,
            channelSeq: botMsg.channelSeq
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

    @Test func coldStartFallbackKeepsRepliesToHiddenParentsOutOfRecall() {
        let parent = "Release Team"
        let hidden = SettingsSnapshot(displayMode: .dedicatedBoard, hiddenChannelIds: ["9100"])
        let thread = ThreadIdentity(channelId: "9101", parentChannelId: "9100", parentRoom: parent, topic: "Rollout")
        let history = makeHarness(settings: hidden)
        let reply = NotificationClassifier.makeNotification(
            title: "\(parent) | Rollout", subtitle: nil, body: "Ready to deploy.",
            deliveredDate: history.clock.now(), isTest: false, channelId: thread.channelId,
            rule: MentionRule(), explicitSender: "Sam", inferSenderFromBody: false,
            thread: thread, channelSeq: 42
        )
        let fallback = [reply]

        let visible = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let visibleHistory = visible.engine.recentHistory(fallbackCandidates: fallback)
        #expect(visibleHistory.map(\.thread) == [thread])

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
                title: "일반방 \(index)",
                body: "김개발: 메시지 \(index)",
                deliveredDate: base.addingTimeInterval(Double(index * 10)),
                channelId: "room-\(index)"
            )
        }
        let reply = NotificationClassifier.makeNotification(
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

        // Thread reply delivered AFTER all 20 rooms arrives via fallbackCandidates
        let threadReply = NotificationClassifier.makeNotification(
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

    @Test("A replay candidate for a message that is already kept adds only what the kept copy lacks")
    func replayCandidateFillsOnlyMissingFields() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .dedicatedBoard))
        let kept = DoorayNotification(
            title: "Room", subtitle: nil, body: "Kept text", priority: .group,
            deliveredDate: h.clock.now(), isTest: false, channelId: "101", channelSeq: 7
        )
        h.engine.show(kept)
        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1]))
        let candidate = DoorayNotification(
            title: "Room", subtitle: nil, body: "Other text", sender: "Sender", priority: .group,
            deliveredDate: h.clock.now().addingTimeInterval(5), isTest: false, channelId: "101",
            attachment: preview, channelSeq: 7
        )

        #expect(h.engine.recentHistory(fallbackCandidates: [candidate]).map(\.id) == [kept.id])
        let merged = try #require(h.engine.snapshot.recentNotifications.first)
        #expect(merged.cleanBody == "Kept text" && merged.deliveredDate == kept.deliveredDate)
        #expect(merged.sender == "Sender" && merged.attachment == preview)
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
        let n1 = makeNotif(title: "이디자인", body: "DM 배너", deliveredDate: h.clock.now(), channelId: "1011")
        let n2 = makeNotif(title: "일반방", body: "박리드: 일반 배너", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "1012")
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
        let dm = makeNotif(title: "이디자인", body: "안 읽은 DM", deliveredDate: h.clock.now(), channelId: "2021")
        h.engine.show(dm)
        #expect(h.engine.activeHighPriorityItems.count == 1)

        // Switch to banner mode with no banners shown yet -> board P1 remains reachable
        _ = h.engine.setDisplayMode(.banner)
        #expect(h.engine.activeHighPriorityItems.contains(where: { $0.title == "이디자인" }))
        #expect(h.engine.totalHighPriorityRoomCount == 1)

        // Same channel arrives as a banner -> deduplicated without duplicate P1 entry
        let dmBanner = makeNotif(title: "이디자인", body: "후속 DM", deliveredDate: h.clock.now().addingTimeInterval(10), channelId: "2021")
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
                title: "Room \(room)", subtitle: nil, body: "Message \(receipt)",
                priority: priority, deliveredDate: now.addingTimeInterval(TimeInterval(receipt)),
                isTest: false, channelId: "\(room)", channelSeq: receipt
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
        h.engine.showBatch([overlap, otherAccount])
        try #require(h.engine.bannerNotifications.map(\.id) == [overlap.id, otherAccount.id])

        let expectedCandidates = [otherAccount.id, overlap.id]
            + retained.lazy.filter { $0.channelId != "9" }.prefix(6).map(\.id)
        #expect(h.engine.totalHighPriorityRoomCount == 10)
        #expect(h.engine.activeHighPriorityItems.map(\.id) == expectedCandidates)
    }

    @Test("activateNotification matches board message ID, active banner ID, and disappeared recent history")
    func activateNotificationMatchesBoardMessageIdBannerIdAndRecentHistory() {
        let h = makeHarness(
            settings: SettingsSnapshot(displayMode: .dedicatedBoard, doorayMemberId: "123456", useDeepLinkOnCardClick: true)
        )
        let msg = makeNotif(title: "플랫폼팀", body: "박리드: 확인", deliveredDate: h.clock.now(), channelId: "3031")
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
        let banner = makeNotif(title: "김개발", body: "배너 DM", deliveredDate: h.clock.now().addingTimeInterval(5), channelId: "3032")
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

    @Test func bannerDismissalKeepsAnotherRoomWhenTitlesOverlap() throws {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner))
        let now = h.clock.now()
        let roomA = makeNotif(title: "[A] Ops", body: "Bob: Second", deliveredDate: now.addingTimeInterval(1), channelId: "101")
        let roomB = makeNotif(title: "[B] Ops", body: "Carol: Third", deliveredDate: now.addingTimeInterval(2), channelId: "102")
        h.engine.show(roomA)
        h.engine.show(roomB)
        try #require(h.engine.visibleCount == 2)

        let dismissed = dismissedBannerIds(h.engine.dismissBanner(notificationId: roomB.id))
        #expect(!dismissed.contains(roomA.id))
        let remainingKnownRooms = h.engine.bannerNotifications.compactMap(\.channelId)
        #expect(remainingKnownRooms == ["101"])
    }

    @Test("banner mode counts one banner per conversation; a thread is separate from its parent room")
    func bannerConversationsCoalesce() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, mentionKeywords: ["@김개발"]))
        let now = h.clock.now()
        let t1 = makeNotif(title: Self.threadTitle, body: "이원경: 조금만 더 찾아볼게요", deliveredDate: now)
        let t2 = makeNotif(title: Self.threadTitle, body: "이원경: 지금 껐는데 아직 안되네요", deliveredDate: now.addingTimeInterval(1))
        let room = makeNotif(title: "질문방", body: "신우영: 기안", deliveredDate: now.addingTimeInterval(2), channelId: "ch-room")
        _ = h.engine.showBatch([t1, t2], bypassFilter: false)
        let late = makeNotif(title: Self.threadTitle, body: "이원경: 좋습니당", deliveredDate: now.addingTimeInterval(19))
        #expect(presented(h.engine.show(late)) == [late.id])
        #expect(h.engine.visibleCount == 1)
        _ = h.engine.show(room)
        #expect(h.engine.visibleCount == 2)

        // Filling the remaining slots with other rooms and adding to an existing conversation never evicts it.
        for idx in 0..<2 {
            _ = h.engine.show(makeNotif(title: "다른방 \(idx)", body: "김: 안녕", deliveredDate: now.addingTimeInterval(30), channelId: "ch-\(idx)"))
        }
        _ = h.engine.show(makeNotif(title: "질문방", body: "신우영: 추가", deliveredDate: now.addingTimeInterval(40), channelId: "ch-room"))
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
                title: "Review room", body: "Sender: Message \(index)",
                deliveredDate: now.addingTimeInterval(Double(index - count)), channelId: "101",
                attachment: NotificationAttachment(title: nil, text: text, titleLink: nil, colorHex: nil, previewData: preview)
            )
            item.channelSeq = Int64(index)
            return item
        }
        let unrelated = makeNotif(title: "Review room", body: "Sender: Other room",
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
                makeNotif(title: Self.threadTitle, body: "이원경: 메시지 \(idx)", deliveredDate: now.addingTimeInterval(Double(idx)), channelId: "thread-1", account: 0)
            }
        }
        let room = makeNotif(title: "질문방", body: "신우영: 기안", deliveredDate: now, channelId: "ch-room")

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
        let readEffects = readRoom(readHarness.engine, "thread-1")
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

    @Test("F-10: snoozing a banner of a renamed room uses the latest title")
    func snoozingCoalescedBannerUsesLatestTitle() throws {
        let h1 = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let now = h1.clock.now()
        let b1 = makeNotif(title: "Old Title", body: "김: 첫 번째", deliveredDate: now, channelId: "100")
        let b2 = makeNotif(title: "New Title", body: "박: 두 번째", deliveredDate: now.addingTimeInterval(5), channelId: "100")
        _ = h1.engine.showBatch([b1, b2], bypassFilter: false)
        _ = h1.engine.snoozeCard(cardId: b1.id, duration: 600)
        let snoozed1 = try #require(h1.engine.snapshot.snoozedCards.first?.card)
        #expect(snoozed1.title == "New Title")
        #expect(snoozed1.channelId == "100")
    }

    @Test("F-11: hidden banner stack suppresses updateBanner on preview attachment")
    func hiddenBannerStackSuppressesUpdateBanner() {
        let h = makeHarness(settings: SettingsSnapshot(displayMode: .banner, filterMode: .priorityAll))
        let now = h.clock.now()
        let knownBanner = makeNotif(title: "확인방", body: "박: 첨부", deliveredDate: now.addingTimeInterval(1), channelId: "202")
        _ = h.engine.showBatch([knownBanner], bypassFilter: false)
        _ = h.engine.setBannerStackHidden(true)

        let attachEffects = h.engine.applyAttachment(
            notificationId: knownBanner.id,
            channelId: "202",
            attachment: NotificationAttachment(
                title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: Data([1, 2, 3])
            )
        ).effects
        #expect(!attachEffects.contains { if case .updateBanner = $0 { return true }; return false })

        let revealed = h.engine.setBannerStackHidden(false)
        let shownIds = revealed.compactMap { if case .showBanner(let item) = $0 { return (item.id, item.attachment?.previewData) }; return nil }
        #expect(shownIds.contains { $0.0 == knownBanner.id && $0.1 == Data([1, 2, 3]) })
    }
}
