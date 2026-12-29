import DoorayBoardCore
import Foundation

/// The rooms the server last listed for the signed-in account.
public final class RoomDirectory: @unchecked Sendable, RoomDirectoryPort {
    /// The account a result belongs to. A session can end before its replacement is confirmed.
    public struct AccountScope: Equatable, Sendable {
        package enum Session: Equatable, Sendable {
            case unprofiled
            case awaitingProfile
            case confirmed(UInt64)
        }

        let generation: UInt64
        let session: Session
        let discriminator: String?

        public init(generation: UInt64) {
            self.init(generation: generation, session: .unprofiled)
        }

        package init(generation: UInt64, session: Session, discriminator: String? = nil) {
            self.generation = generation
            self.session = session
            if case .confirmed = session {
                self.discriminator = discriminator
            } else {
                self.discriminator = nil
            }
        }
    }

    private struct Owner: Equatable {
        let host: String
        let account: AccountScope
    }

    private struct Listing {
        let ids: Set<String>
        let ruleRooms: [RoomRuleOption]
    }

    private struct UnlistedRooms {
        private static let limit = 256
        private var revisions: [String: UInt64] = [:]
        // An overflow prompts one more refresh without storing every unknown ID.
        private var overflowRevision: UInt64?
        var newestRevision: UInt64 { max(revisions.values.max() ?? 0, overflowRevision ?? 0) }

        mutating func insert(_ id: String, revision: UInt64) -> Bool {
            guard revisions[id] == nil else { return false }
            if revisions.count < Self.limit {
                revisions[id] = revision
            } else {
                guard overflowRevision == nil else { return false }
                overflowRevision = revision
            }
            return true
        }

        mutating func removeListed(_ listed: Set<String>) {
            guard !revisions.isEmpty else { return }
            for id in listed {
                if revisions.removeValue(forKey: id) != nil, revisions.isEmpty { break }
            }
        }
    }

    private let clock: any ClockPort
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?
    private let hostProvider: @Sendable () -> String?
    private let accountProvider: @Sendable (String?) -> AccountScope

    private let lock = NSLock()
    private var owner: Owner?
    private var listing: Listing?
    private var unlisted = UnlistedRooms()
    private var observationRevision: UInt64 = 0
    private var _onRoomsRead: (@Sendable ([RoomReadReceipt], String?, UInt64, Bool) -> Void)?

    public var onRoomsRead: (@Sendable (
        _ receipts: [RoomReadReceipt], _ tenantHost: String?, _ accountGeneration: UInt64, _ replacesDirectory: Bool
    ) -> Void)? {
        get { lock.withLock { _onRoomsRead } }
        set { lock.withLock { _onRoomsRead = newValue } }
    }

    /// The account provider must be passive: queries recheck ownership and must not request a profile.
    public init(
        clock: any ClockPort = SystemClock(), logger: (any LoggerPort)? = nil, callbackQueue: DispatchQueue? = .main,
        hostProvider: @escaping @Sendable () -> String?, accountProvider: @escaping @Sendable (String?) -> AccountScope
    ) {
        self.clock = clock
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.hostProvider = hostProvider
        self.accountProvider = accountProvider
    }

    /// `nil` while no account is known to own new results.
    private func currentOwner() -> Owner? {
        guard let host = hostProvider()?.lowercased() else { return nil }
        let account = accountProvider(host)
        return account.session == .awaitingProfile ? nil : Owner(host: host, account: account)
    }

    private func currentOwner(tenantHost: String?, accountGeneration: UInt64?) -> Owner? {
        currentOwner().flatMap { $0.host == tenantHost && $0.account.generation == accountGeneration ? $0 : nil }
    }

    public func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        currentOwner(tenantHost: tenantHost, accountGeneration: accountGeneration) != nil
    }

    public var currentRoomRuleAccount: String? {
        currentOwner()?.account.discriminator
    }

    public var ruleRooms: [RoomRuleOption] {
        guard let current = currentOwner() else { return [] }
        return lock.withLock { owner == current ? listing?.ruleRooms ?? [] : [] }
    }

    public func simulateRead() -> SimulatedChannelRead? {
        // A generation alone does not identify an owner in a never-profiled tenant.
        guard let owner = currentOwner(), case .confirmed = owner.account.session else { return nil }
        return SimulatedChannelRead(tenantHost: owner.host, accountGeneration: owner.account.generation, observedAt: clock.now())
    }

    private func adoptLocked(_ newOwner: Owner) {
        guard owner != newOwner else { return }
        owner = newOwner
        listing = nil
        unlisted = UnlistedRooms()
    }

    /// Returns whether a previously unlisted room needs a fresh list.
    func observeServerRoomMessage(_ id: String, tenantHost: String?, accountGeneration: UInt64) -> Bool {
        guard let current = currentOwner(tenantHost: tenantHost, accountGeneration: accountGeneration) else { return false }
        return lock.withLock {
            adoptLocked(current)
            let revision = observationRevision &+ 1
            guard listing?.ids.contains(id) != true, unlisted.insert(id, revision: revision) else { return false }
            observationRevision = revision
            // Until the first list arrives, its request is already on its way.
            return listing != nil
        }
    }

    func unlistedRoomRevision(after coveredRevision: UInt64) -> UInt64? {
        lock.withLock {
            let newest = unlisted.newestRevision
            return newest > coveredRevision ? newest : nil
        }
    }

    /// Adopts the rooms, titles and read positions the server confirmed.
    /// Publication finishes after any queued read is delivered, or is rejected with it.
    public func recordServerRooms(
        _ rooms: [ServerRoom], tenantHost: String?, accountGeneration: UInt64, update: RoomDirectoryUpdate = .read,
        isCurrent: @escaping @Sendable () -> Bool = { true }, published: @escaping @Sendable (_ accepted: Bool) -> Void = { _ in }
    ) {
        guard isCurrent() else { return published(false) }
        guard let current = currentOwner(tenantHost: tenantHost, accountGeneration: accountGeneration) else {
            logger?.log("read-sync", "serverRoomsIgnored", level: .warning, fields: ["count": .number(rooms.count)])
            return published(false)
        }
        let listing: Listing?
        if update == .read {
            listing = nil
        } else {
            var ids = Set<String>()
            var ruleRooms: [RoomRuleOption] = []
            for room in rooms {
                let id = room.receipt.channelId
                guard ids.insert(id).inserted, let account = current.account.discriminator,
                      DoorayDeepLinkResolver.isStrictAsciiDigits(id) else { continue }
                ruleRooms.append(.init(key: RoomRuleTarget.accountKey(id, accountDiscriminator: account),
                                       title: room.trimmedTitle ?? id))
            }
            listing = Listing(ids: ids, ruleRooms: ruleRooms)
        }
        let receipts = rooms.map(\.receipt)
        let deliver: @Sendable () -> Void = { [weak self] in
            guard let self, isCurrent(), self.currentOwner() == current else { return published(false) }
            if let listing {
                self.lock.withLock {
                    self.adoptLocked(current)
                    self.listing = listing
                    self.unlisted.removeListed(listing.ids)
                }
            }
            self.onRoomsRead?(receipts, tenantHost, accountGeneration, listing != nil)
            published(true)
        }
        if let callbackQueue { callbackQueue.async(execute: deliver) } else { deliver() }
    }
}
