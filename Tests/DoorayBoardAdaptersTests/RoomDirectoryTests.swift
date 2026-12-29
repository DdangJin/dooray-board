@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Room directory")
struct RoomDirectoryTests {
    private static let host = "directory.example.invalid"

    private struct Delivery: Equatable {
        let receipts: [RoomReadReceipt]
        let tenantHost: String?
        let accountGeneration: UInt64
        let replacesDirectory: Bool
    }

    private struct Fixture {
        let clock = FakeClock()
        let host = LockedBox<String?>(RoomDirectoryTests.host)
        let account = LockedBox(RoomDirectory.AccountScope(generation: 0))
        let delivered = LockedArray<Delivery>()
        let published = LockedArray<Bool>()
        let logger = StubLogger()
        let directory: RoomDirectory

        init(callbackQueue: DispatchQueue? = nil) {
            let (host, account, delivered) = (host, account, delivered)
            directory = RoomDirectory(
                clock: clock, logger: logger, callbackQueue: callbackQueue,
                hostProvider: { host.value }, accountProvider: { _ in account.value }
            )
            directory.onRoomsRead = { receipts, tenantHost, accountGeneration, replacesDirectory in
                delivered.append(Delivery(receipts: receipts, tenantHost: tenantHost,
                                          accountGeneration: accountGeneration, replacesDirectory: replacesDirectory))
            }
        }

        func room(_ id: String, _ title: String?, through: Int64 = 5) -> ServerRoom {
            ServerRoom(title: title, updatedAt: clock.now(), receipt: RoomReadReceipt(channelId: id, through: through))
        }

        /// Records a result for the account that is current when it is called.
        func record(
            _ rooms: [ServerRoom], update: RoomDirectoryUpdate = .complete,
            isCurrent: @escaping @Sendable () -> Bool = { true }
        ) {
            let published = published
            directory.recordServerRooms(
                rooms, tenantHost: host.value, accountGeneration: account.value.generation, update: update,
                isCurrent: isCurrent, published: { published.append($0) }
            )
        }

        func observe(_ id: String) -> Bool {
            directory.observeServerRoomMessage(id, tenantHost: host.value, accountGeneration: account.value.generation)
        }
    }

    enum AccountChange: CaseIterable, Sendable {
        case host, generation, session
    }

    @Test("A different account is never answered from the previous account's rooms", arguments: AccountChange.allCases)
    func accountChangeDiscardsListing(change: AccountChange) throws {
        let f = Fixture()
        f.account.value = .init(generation: 3, session: .confirmed(1))
        f.record([f.room("101", "Ops")])
        try #require(!f.directory.isRoomTitleShared("Ops", besides: "101"))
        try #require(f.directory.isCurrentRoutingAccount(tenantHost: Self.host, accountGeneration: 3))
        try #require(f.observe("303"))

        let previous = f.account.value
        switch change {
        case .host: f.host.value = "other.example.invalid"
        case .generation: f.account.value = .init(generation: 4, session: .confirmed(2))
        case .session: f.account.value = .init(generation: 3, session: .confirmed(2))
        }
        #expect(f.directory.isRoomTitleShared("Ops", besides: "101"))
        if change != .session {
            #expect(!f.directory.isCurrentRoutingAccount(tenantHost: Self.host, accountGeneration: 3))
        }
        #expect(f.directory.isCurrentRoutingAccount(tenantHost: f.host.value, accountGeneration: f.account.value.generation))

        // The previous account's unlisted room does not leave the new account's titles unproven.
        f.record([f.room("202", "Dev")])
        #expect(!f.directory.isRoomTitleShared("Dev", besides: "202"))
        #expect(!f.directory.isRoomTitleShared("Ops", besides: nil))
        #expect(f.directory.unlistedRoomRevision(after: 0) == nil)

        // Nor does the previous account get its rooms back without a list of its own.
        f.host.value = Self.host
        f.account.value = previous
        #expect(f.directory.isRoomTitleShared("Ops", besides: "101"))
        #expect(f.directory.isRoomTitleShared("Dev", besides: "202"))
    }

    enum UnknownOwner: CaseIterable, Sendable {
        case noHost, awaitingProfile
    }

    @Test("While the account is unknown, nothing is answered or accepted", arguments: UnknownOwner.allCases)
    func unknownAccount(reason: UnknownOwner) throws {
        let f = Fixture()
        let confirmed = RoomDirectory.AccountScope(generation: 3, session: .confirmed(1))
        f.account.value = confirmed
        f.record([f.room("101", "Ops")])
        try #require(!f.directory.isRoomTitleShared("Ops", besides: "101"))
        try #require(f.directory.simulateRead() != nil)
        try #require(f.published.elements == [true])
        try #require(f.delivered.count == 1)

        switch reason {
        case .noHost: f.host.value = nil
        case .awaitingProfile: f.account.value = .init(generation: 3, session: .awaitingProfile)
        }
        for tenantHost in [Self.host, nil] {
            #expect(!f.directory.isCurrentRoutingAccount(tenantHost: tenantHost, accountGeneration: 3))
            #expect(!f.directory.observeServerRoomMessage("303", tenantHost: tenantHost, accountGeneration: 3))
            f.directory.recordServerRooms([f.room("202", "Dev")], tenantHost: tenantHost, accountGeneration: 3, update: .complete,
                                          published: { [published = f.published] in published.append($0) })
        }
        #expect(f.directory.isRoomTitleShared("Ops", besides: "101"))
        #expect(f.directory.simulateRead() == nil)
        #expect(f.published.elements == [true, false, false])
        #expect(f.delivered.count == 1)
        #expect(f.logger.messages.filter { $0.contains("event=serverRoomsIgnored") }.count == 2)

        // Nothing was recorded meanwhile: the same account still has the list it had.
        f.host.value = Self.host
        f.account.value = confirmed
        #expect(!f.directory.isRoomTitleShared("Ops", besides: "101"))
        #expect(!f.directory.isRoomTitleShared("Dev", besides: nil))
        #expect(f.directory.unlistedRoomRevision(after: 0) == nil)
    }

    @Test("A title names one room only when the list rules every other room out")
    func titleIsSharedUnlessTheListRulesItOut() {
        let f = Fixture()
        func isShared(_ title: String, besides id: String?) -> Bool { f.directory.isRoomTitleShared(title, besides: id) }
        #expect(isShared("Ops", besides: "101"))

        f.record([f.room("101", "Ops"), f.room("201", "Dev"), f.room("202", "Dev"), f.room("301", nil), f.room("302", "  ")])
        #expect(!isShared("Ops", besides: "101"))
        #expect(isShared("Ops", besides: "999"))
        #expect(isShared("Ops", besides: nil))
        #expect(isShared("Dev", besides: "201") && isShared("Dev", besides: "202"))
        #expect(!isShared("Unlisted title", besides: nil))

        // A member whose name is unknown could give a room any title.
        f.record([f.room("101", "Ops"), f.room("401", nil)], update: .incompleteNames)
        #expect(isShared("Ops", besides: "101"))
        #expect(isShared("Unlisted title", besides: nil))

        f.record([f.room("101", "Ops")])
        #expect(!isShared("Ops", besides: "101"))
        // A read position says nothing about which rooms exist.
        f.record([f.room("909", "Ops")], update: .read)
        #expect(!isShared("Ops", besides: "101"))

        // So could a room the list does not have.
        #expect(f.observe("909"))
        #expect(isShared("Ops", besides: "101"))
        #expect(isShared("Unlisted title", besides: nil))
        f.record([f.room("909", "Ops")], update: .read)
        #expect(isShared("Ops", besides: "101"))
        f.record([f.room("101", "Ops"), f.room("909", "Late")])
        #expect(!isShared("Ops", besides: "101"))
        #expect(!isShared("Late", besides: "909"))
    }

    @Test("Titles are compared without the organization prefix Messenger adds")
    func titleComparisonIgnoresTenantPrefix() {
        let f = Fixture()
        f.record([f.room("101", "Ops"), f.room("201", "[NHN] Dev"), f.room("202", "Dev"), f.room("301", "[NHN] Infra")])
        #expect(!f.directory.isRoomTitleShared("[NHN] Ops", besides: "101"))
        #expect(f.directory.isRoomTitleShared("[NHN] Ops", besides: "999"))
        #expect(f.directory.isRoomTitleShared("Dev", besides: "202"))
        #expect(f.directory.isRoomTitleShared("[NHN] Dev", besides: "201"))
        #expect(!f.directory.isRoomTitleShared("Infra", besides: "301"))
        #expect(f.directory.isRoomTitleShared("Infra", besides: nil))
    }

    @Test("Unlisted rooms are remembered up to a limit, and each asks for the list once")
    func unlistedRoomLimit() {
        let f = Fixture()
        let listed = f.room("101", "Ops")
        f.record([listed])
        #expect(!f.observe("101"))
        #expect(f.directory.unlistedRoomRevision(after: 0) == nil)

        let retained = (1000..<1256).map(String.init)
        #expect(retained.allSatisfy(f.observe))
        #expect(!retained.contains(where: f.observe))
        #expect(f.directory.unlistedRoomRevision(after: 0) == 256)
        #expect(f.directory.unlistedRoomRevision(after: 256) == nil)

        // Past the limit, only the first room asks.
        let dropped = (2000..<2050).map(String.init)
        #expect(dropped.map(f.observe) == [true] + Array(repeating: false, count: 49))
        #expect(!dropped.contains(where: f.observe))
        #expect(f.directory.unlistedRoomRevision(after: 256) == 257)
        #expect(f.directory.unlistedRoomRevision(after: 257) == nil)

        // The list can settle the rooms that were kept, but not the ones that were dropped.
        f.record([listed] + retained.map { f.room($0, "Room \($0)") })
        #expect(f.directory.isRoomTitleShared("Ops", besides: "101"))
        #expect(f.directory.unlistedRoomRevision(after: 256) == 257)
        #expect(!retained.contains(where: f.observe))
    }

    @Test("A room seen before the first list is settled by a list that has it", arguments: [true, false])
    func roomSeenBeforeFirstList(isListed: Bool) {
        let f = Fixture()
        // The first list is already requested, so these do not ask for another.
        #expect(!f.observe("101"))
        #expect(!f.observe("202"))
        #expect(f.directory.unlistedRoomRevision(after: 0) == 2)

        f.record([f.room("101", "Ops")] + (isListed ? [f.room("202", "Dev")] : []))
        #expect(f.directory.isRoomTitleShared("Ops", besides: "101") == !isListed)
        #expect(f.directory.unlistedRoomRevision(after: 0) == (isListed ? nil : 2))
        // Listed, or already counted by the earlier observation.
        #expect(!f.observe("202"))
    }

    enum StaleReason: CaseIterable, Sendable {
        case none, host, account, session, awaitingProfile, connection
    }

    @Test("A result whose account or connection changed while it waited is rejected, and its reads are not delivered",
          arguments: StaleReason.allCases, [false, true])
    func staleResultIsRejected(reason: StaleReason, isQueuedForDelivery: Bool) {
        let callbacks = DispatchQueue(label: "Room directory deliveries")
        let f = Fixture(callbackQueue: callbacks)
        f.account.value = .init(generation: 3, session: .confirmed(1))
        let isConnected = LockedBox(true)
        let room = f.room("101", "Ops")
        func record() {
            f.directory.recordServerRooms([room], tenantHost: Self.host, accountGeneration: 3, update: .complete,
                                          isCurrent: { isConnected.value },
                                          published: { [published = f.published] in published.append($0) })
        }
        func change() {
            switch reason {
            case .none: break
            case .host: f.host.value = "other.example.invalid"
            case .account: f.account.value = .init(generation: 4, session: .confirmed(2))
            case .session: f.account.value = .init(generation: 3, session: .confirmed(2))
            case .awaitingProfile: f.account.value = .init(generation: 3, session: .awaitingProfile)
            case .connection: isConnected.value = false
            }
        }

        if isQueuedForDelivery {
            callbacks.suspend()
            record()
            #expect(f.published.isEmpty)
            change()
            callbacks.resume()
        } else {
            change()
            record()
        }
        callbacks.sync {}

        // A new session of the same generation owns a result recorded after it began.
        let accepted = reason == .none || (reason == .session && !isQueuedForDelivery)
        #expect(f.published.elements == [accepted])
        #expect(f.delivered.elements == (accepted ? [
            Delivery(receipts: [room.receipt], tenantHost: Self.host, accountGeneration: 3, replacesDirectory: true),
        ] : []))
        #expect(f.directory.isRoomTitleShared("Ops", besides: "101") == !accepted)
    }

    @Test("Reads are delivered with their owner, and only a list replaces the directory")
    func deliversReadsWithTheirOwner() {
        let f = Fixture()
        f.host.value = "Directory.Example.Invalid" // Hosts are compared in lower case.
        f.account.value = .init(generation: 3)
        let listed = f.room("101", "Ops", through: 4)
        let read = f.room("101", nil, through: 5)
        f.directory.recordServerRooms([listed], tenantHost: Self.host, accountGeneration: 3, update: .incompleteNames)
        f.directory.recordServerRooms([read], tenantHost: Self.host, accountGeneration: 3)
        #expect(f.delivered.elements == [
            Delivery(receipts: [listed.receipt], tenantHost: Self.host, accountGeneration: 3, replacesDirectory: true),
            Delivery(receipts: [read.receipt], tenantHost: Self.host, accountGeneration: 3, replacesDirectory: false),
        ])
        #expect(f.directory.isCurrentRoutingAccount(tenantHost: Self.host, accountGeneration: 3))
        #expect(!f.directory.isCurrentRoutingAccount(tenantHost: Self.host, accountGeneration: nil))
    }

    @Test("A simulated read belongs to the account confirmed at that moment")
    func simulatedReadRequiresConfirmedAccount() throws {
        let f = Fixture()
        #expect(f.directory.simulateRead() == nil)

        f.account.value = .init(generation: 6, session: .confirmed(1))
        f.clock.advance(by: 30)
        var read = try #require(f.directory.simulateRead())
        #expect(read.tenantHost == Self.host)
        #expect(read.accountGeneration == 6)
        #expect(read.observedAt == f.clock.now())

        f.account.value = .init(generation: 7, session: .awaitingProfile)
        #expect(f.directory.simulateRead() == nil)
        f.account.value = .init(generation: 7, session: .confirmed(2))
        f.clock.advance(by: 30)
        read = try #require(f.directory.simulateRead())
        #expect(read.accountGeneration == 7)
        #expect(read.observedAt == f.clock.now())

        f.host.value = nil
        #expect(f.directory.simulateRead() == nil)
    }

    @Test("A read queued before the clock moved back retires what its sequence covers, and nothing newer")
    func queuedReadAcrossClockRollbackKeepsSequenceEvidence() {
        let callbacks = DispatchQueue(label: "Clock rollback server receipts")
        let f = Fixture(callbackQueue: callbacks)
        let scheduler = FakeScheduler(clock: f.clock)
        let engine = BoardEngine(
            clock: f.clock, calendar: SystemCalendar(),
            settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
            scheduler: scheduler, roomDirectory: f.directory
        )
        f.directory.onRoomsRead = { receipts, tenantHost, accountGeneration, replacesDirectory in
            engine.markRoomsRead(receipts, tenantHost: tenantHost, accountGeneration: accountGeneration,
                                 replacesDirectory: replacesDirectory)
        }
        func delivery(_ body: String, sequence: Int64) -> DoorayNotification {
            var item = DoorayNotification(title: "Room", subtitle: nil, body: body, deliveredDate: f.clock.now(),
                                          isTest: false, channelId: "201", channelSeq: sequence)
            item.tenantHost = Self.host
            item.roomReadAccountGeneration = 0
            return item
        }

        callbacks.suspend()
        f.record([f.room("201", "Room", through: 5)], update: .read)
        f.clock.advance(by: -3_600)
        let fresh = delivery("Fresh unread", sequence: 6)
        let read = delivery("Known read", sequence: 5)
        engine.showBatch([fresh, read], bypassFilter: true)
        callbacks.resume()
        callbacks.sync {}

        #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [fresh.id])
    }
}
