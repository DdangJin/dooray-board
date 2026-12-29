import DoorayBoardCore
import Foundation

public enum RoomSyncSignal: Equatable, Sendable {
    case connected
    case disconnected
    case read(channelId: String, through: Int64)
    /// A room received a message.
    case message(channelId: String, seq: Int64? = nil)
    case renamed(channelId: String, title: String)
    /// A room's or the account's notification setting changed. The event does not carry the new value reliably.
    case settingsChanged
}

public struct DoorayRoomSummary: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case direct, group, bot, me, other

        init(wireType: String) {
            switch wireType {
            case "direct", "directBot", "directNotice": self = .direct
            case "private": self = .group
            case "bot": self = .bot
            case "me": self = .me
            default: self = .other
            }
        }
    }

    public let channelId: String
    public let kind: Kind
    public let title: String?
    public let opponentId: String?
    public let notification: MessengerNotificationRule.Setting
    /// The account the server answered for.
    public let viewerId: String?
    /// Kept only for an untitled room small enough to be named after its members.
    public let memberIds: [String]?
    public let seq: Int64?
    public let readSeq: Int64?
    public let unreadCount: Int64?
    public let updatedAt: Date

    public var isDirect: Bool { kind == .direct }

    public init(
        channelId: String, kind: Kind = .group, title: String? = nil, opponentId: String? = nil,
        notification: MessengerNotificationRule.Setting = .unknown, viewerId: String? = nil, memberIds: [String]? = nil,
        seq: Int64?, readSeq: Int64?, unreadCount: Int64?, updatedAt: Date
    ) {
        self.channelId = channelId
        self.kind = kind
        self.notification = notification
        self.viewerId = viewerId
        self.memberIds = memberIds
        self.title = title
        self.opponentId = opponentId
        self.seq = seq.flatMap { $0 >= 0 ? $0 : nil }
        self.readSeq = readSeq.flatMap { $0 >= 0 ? $0 : nil }
        self.unreadCount = unreadCount
        self.updatedAt = updatedAt
    }

    private struct Payload: Decodable {
        struct Result: Decodable {
            let contents: [Row]?
            let content: Row?
            let totalCount: Int?
        }

        struct Row: Decodable {
            let channelId: String
            let type: String
            let title: String?
            let opponentId: String?
            let seq: Int64?
            let readSeq: Int64?
            let unreadCount: Int64?
            let updatedAt: Double?
            let memberId: String?
            let memberIds: [String]?
            let notification: String?

            private enum CodingKeys: String, CodingKey {
                case channelId, type, title, opponentId, seq, readSeq, unreadCount, updatedAt, memberId, members, preferences
            }

            private struct Preference: Decodable {
                struct Value: Decodable { let notification: String? }
                let category: String?
                let value: Value?

                private enum CodingKeys: String, CodingKey { case category, value }

                init(from decoder: any Decoder) throws {
                    let row = try decoder.container(keyedBy: CodingKeys.self)
                    category = try? row.decode(String.self, forKey: .category)
                    value = try? row.decode(Value.self, forKey: .value)
                }
            }

            init(from decoder: any Decoder) throws {
                let row = try decoder.container(keyedBy: CodingKeys.self)
                channelId = try row.decode(String.self, forKey: .channelId)
                type = try row.decode(String.self, forKey: .type)
                title = try row.decodeIfPresent(String.self, forKey: .title)
                opponentId = try row.decodeIfPresent(String.self, forKey: .opponentId)
                seq = try row.decodeIfPresent(Int64.self, forKey: .seq)
                readSeq = try row.decodeIfPresent(Int64.self, forKey: .readSeq)
                unreadCount = try row.decodeIfPresent(Int64.self, forKey: .unreadCount)
                updatedAt = try row.decodeIfPresent(Double.self, forKey: .updatedAt)
                // These only refine notifications, so a value of another shape must not cost the whole list.
                memberId = try? row.decode(String.self, forKey: .memberId)
                notification = (try? row.decode([Preference].self, forKey: .preferences))?
                    .first { $0.category == "notification" }?.value?.notification
                let isNamedAfterMembers = title?.isEmpty != false && Kind(wireType: type) != .direct
                let members = isNamedAfterMembers ? try? row.decode([String].self, forKey: .members) : nil
                memberIds = members.flatMap { $0.count <= maxNamedMembers ? $0 : nil }
            }
        }

        let result: Result
    }

    private static let maxNamedMembers = 50

    static func decode(_ data: Data, requestedRoom: String? = nil) -> [DoorayRoomSummary]? {
        guard let result = try? JSONDecoder().decode(Payload.self, from: data).result,
              let rows = result.contents ?? result.content.map({ [$0] }),
              result.contents == nil || result.totalCount.map({ $0 <= rows.count }) != false else { return nil }
        // Verify the response before omitting threads: only a matching thread is an empty detail result.
        if let requestedRoom, rows.count != 1 || rows.first?.channelId != requestedRoom { return nil }
        // A single silent room is off. A list without any setting means that the response no longer carries them.
        let hasSettings = rows.contains { $0.notification != nil }
        var rooms: [DoorayRoomSummary] = []
        rooms.reserveCapacity(rows.count)
        for row in rows where row.type != "thread" {
            // Dropping a malformed room would make competing evidence look complete.
            guard DoorayDeepLinkResolver.isStrictAsciiDigits(row.channelId) else { return nil }
            let kind = Kind(wireType: row.type)
            rooms.append(DoorayRoomSummary(
                channelId: row.channelId, kind: kind, title: row.title?.isEmpty == false ? row.title : nil,
                // The opponent of a direct bot room is not a member whose name can be looked up.
                opponentId: row.type == "direct" ? row.opponentId : nil,
                notification: hasSettings ? .init(wireValue: row.notification) : .unknown,
                viewerId: row.memberId, memberIds: row.memberIds,
                seq: row.seq, readSeq: row.readSeq, unreadCount: row.unreadCount,
                updatedAt: Date(timeIntervalSince1970: (row.updatedAt ?? 0) / 1_000)
            ))
        }
        return rooms
    }
}

/// Ownership of identifiers obtained from a confirmed room directory.
public struct RoomRequestScope: Sendable {
    public let host: String
    public let accountGeneration: UInt64
    let logConnectionID: UUID?

    public init(host: String, accountGeneration: UInt64) {
        self.init(host: host, accountGeneration: accountGeneration, logConnectionID: nil)
    }

    init(host: String, accountGeneration: UInt64, logConnectionID: UUID?) {
        self.host = host
        self.accountGeneration = accountGeneration
        self.logConnectionID = logConnectionID
    }
}

public protocol RoomDirectoryFetching: AnyObject, Sendable {
    /// Fetches every joined room, or one room when `channelId` is set. Threads are omitted.
    /// An empty detail result confirms a matching thread; `nil` means the request failed.
    func fetchRooms(
        channelId: String?, expectedHost: String?, expectedAccountGeneration: UInt64?,
        completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
    )

    func fetchRecentChannelLogs(
        channelId: String, limit: Int, roomScope: RoomRequestScope,
        completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
    )

    func resolveMemberNames(
        memberIds: Set<String>, roomScope: RoomRequestScope,
        completion: @escaping @Sendable ([String: String]) -> Void
    )

    /// Fetches the account-wide notification settings; `nil` means that they could not be read.
    func fetchNotificationAccount(
        roomScope: RoomRequestScope, completion: @escaping @Sendable (MessengerNotificationRule.Account?) -> Void
    )
}

public extension RoomDirectoryFetching {
    func fetchNotificationAccount(
        roomScope: RoomRequestScope, completion: @escaping @Sendable (MessengerNotificationRule.Account?) -> Void
    ) {
        completion(nil)
    }
}

extension RoomDirectoryFetching {
    private static var receivedEntryLogs: Int { 20 }

    /// Fetches a message the socket reported. The socket's own row is stamped slightly earlier than the room's log,
    /// and misses attachments added by an immediate update.
    func fetchReceivedEntry(
        channelId: String, seq: Int64, roomScope: RoomRequestScope,
        completion: @escaping @Sendable (DoorayChannelLogEntry?) -> Void
    ) {
        fetchRecentChannelLogs(channelId: channelId, limit: Self.receivedEntryLogs, roomScope: roomScope) { page in
            completion(page?.entries.first { $0.channelId == channelId && $0.seq == seq })
        }
    }
}

/// A room's title and read position as confirmed by the server.
public struct ServerRoom: Equatable, Sendable {
    public let title: String?
    public let updatedAt: Date
    public let receipt: RoomReadReceipt

    public init(title: String?, updatedAt: Date, receipt: RoomReadReceipt) {
        self.title = title
        self.updatedAt = updatedAt
        self.receipt = receipt
    }

    /// Without a title, no notification can be matched to this room by name.
    var hasTitle: Bool { trimmedTitle != nil }

    var trimmedTitle: String? {
        title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

public enum RoomDirectoryUpdate: Sendable {
    case complete
    /// Room membership is known, but a missing member name could match any title.
    case incompleteNames
    case read
}

/// The read evidence accepted at delivery, not just the contents of the lookup result.
public enum RoomReadPublication: Sendable {
    case rejected
    /// The clock changed; sequence evidence was accepted but date cutoffs were not.
    case sequencesOnly
    case accepted
}

/// Supplies the messages, room IDs and reads that Messenger 4.1.1 stopped writing to its log.
///
/// Each socket connection loads the room list, which also covers reads and messages missed while disconnected.
/// Activity from an unlisted room prompts a refresh before titles can open rooms again.
/// After that, a read event only prompts a lookup: it cannot show whether a newer message is still unread.
///
/// `RoomMessageFeed` turns messages into notifications. A delivery that none of them explains is checked against the
/// messages the rule kept back, and one titled after a thread is traced through the thread's parent room.
public final class RoomReadSynchronizer: @unchecked Sendable, RoomFeedPort {
    private static let maxLogs: Int64 = 100
    // A busy room can receive more than a page of messages after the one its thread hangs from.
    private static let maxThreadTraceLogs = 1_000
    private static let directoryCutoffBatchSize = 16
    private static let directoryCutoffBatchDelay: TimeInterval = 1
    private static let maxUnlistedReads = 256
    private static let retryDelay: TimeInterval = 60
    static let directoryRetryUsesWallClock = false
    // Protects a new message when the server clock runs slightly ahead of this Mac's.
    private static let clockTolerance: TimeInterval = 1
    private static let maxUntraced = 40
    private static let traceRetryDelay: TimeInterval = 5
    // Beyond this, the title is too common for a few log requests to settle.
    private static let maxCandidates = 5
    private static let maxRoomsCheckedForChanges = 30

    private struct DirectoryCutoff {
        let room: ServerRoom
        let through: Int64
        let latestSeq: Int64?
        let clockGeneration: UInt64
        let retryOnFailure: Bool
    }

    private enum DirectoryRead {
        case cutoff(DirectoryCutoff)
        case detail(id: String, requested: Int64?, includesTitle: Bool)

        var id: String {
            switch self {
            case .cutoff(let lookup): lookup.room.receipt.channelId
            case .detail(let id, _, _): id
            }
        }
    }

    private struct ReadFailure {
        // A socket hint or a cutoff position that has not yet been accepted.
        var requested: Int64?
        var exhaustedOn: UInt64?
        var revision: UInt64

        mutating func retainProgress(_ position: Int64?) {
            guard let position else { return }
            requested = max(requested ?? position, position)
        }
    }

    private struct DirectOpponent: Equatable {
        let room: String
        let member: String
        let name: String

        init?(room: DoorayRoomSummary, names: [String: String]) {
            guard room.isDirect, let member = room.opponentId,
                  let name = names[member].map(ChannelTitleMatcher.normalize), !name.isEmpty else { return nil }
            self.room = room.channelId
            self.member = member
            self.name = name
        }

    }

    private let fetcher: any RoomDirectoryFetching
    private let clock: any ClockPort
    private let scheduler: any SchedulerPort
    private let directoryRetryScheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let directoryWatcher: DoorayLogWatcher?
    private let notificationContext: MessengerNotificationContext?
    private let pairing: DeliveryPairing?
    private let calendar: any CalendarPort
    // Used on `queue` only.
    private lazy var feed = RoomMessageFeed(
        fetcher: fetcher, clock: clock, calendar: calendar, scheduler: scheduler, logger: logger, pairing: pairing,
        deliver: { [weak self] in self?.publish($0) }
    )
    private let accountGenerationProvider: @Sendable (String?) -> UInt64?
    private let readClockGeneration: @Sendable () -> UInt64
    private let callbackQueue: DispatchQueue?
    private let apply: @Sendable (
        [ServerRoom], RoomDirectoryUpdate, String?, UInt64, UInt64, @escaping @Sendable () -> Bool,
        @escaping @Sendable (RoomReadPublication) -> Void
    ) -> Void
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.room-read-sync", qos: .utility)
    private let handlerLock = NSLock()
    private var _onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
    private var _onResolved: (@Sendable (DoorayNotification, UUID) -> Void)?
    private var _onMessageChange: (@Sendable (MessageChange, String?, UInt64?) -> Void)?
    private var _retainedMessages: (@Sendable (_ tenantHost: String?, _ accountGeneration: UInt64) -> [String: Set<Int64>])?
    private var _onThreadCandidates: (@Sendable (_ ids: [String], _ tenantHost: String) -> Void)?

    // Invalidate queued publications as soon as the socket changes, without having the
    // log or delivery queue wait for this queue (which can itself consult the log watcher).
    private let connectionLock = NSLock()
    private var latestConnection: UInt64 = 0

    // A connection owns everything below. Results from an earlier one are dropped.
    private var connection: UInt64 = 0
    private var logConnectionID: UUID?
    private var accountGeneration: UInt64?
    private var tenantHost: String?
    private var roomRequestScope: RoomRequestScope? {
        guard let tenantHost, let accountGeneration else { return nil }
        return RoomRequestScope(host: tenantHost, accountGeneration: accountGeneration, logConnectionID: logConnectionID)
    }
    private var isCurrentConnection: Bool {
        guard let accountGeneration else { return false }
        return accountGenerationProvider(tenantHost) == accountGeneration && isLatestConnection(connection)
    }

    private func isLatestConnection(_ connection: UInt64) -> Bool {
        connectionLock.withLock { latestConnection == connection }
    }

    private var needsChangeCheck = false
    private var isLoadingDirectory = false
    private var hasDirectory = false
    private var hasCompleteTitles = false
    private var hasReliableTitles: Bool { hasCompleteTitles && directoryWatcher?.hasUsableTitleDirectory != false }
    private var membershipRetriedThrough: UInt64 = 0
    private typealias SocketRead = (id: String, through: Int64)
    private var waitingReads: [SocketRead] = []
    private var activeSocketRead: SocketRead?
    private var waitingDirectoryReads: ArraySlice<DirectoryRead> = []
    private var remainingCutoffBudget = directoryCutoffBatchSize
    private var cutoffBatchPause: (any SchedulerToken)?
    private var isLookingUp = false
    private enum DirectoryReloadReason {
        case membership, recovery
    }
    private var directoryReloadDue = false
    private var directoryRecoveryPending = false
    private var retry: (any SchedulerToken)?
    private var titledRooms: [String: String] = [:]
    // Kept across reconnects of the same account when a later request fails.
    private var notificationAccount: MessengerNotificationRule.Account?
    private var directOpponents: [String: DirectOpponent]?
    private var verifiesAccountOwnedTitles: Bool { directoryWatcher?.ownsTitleMappingCache == true }

    // Previous positions and failures select work only. Every receipt comes from the current connection.
    private var directoryHost: String?
    private var directoryGeneration: UInt64?
    private var directoryReadPositions = RoomReadEvidence<Int64>()
    private var failedReads: [String: ReadFailure] = [:]
    private var readFailureRevision: UInt64 = 0

    // Deliveries that may belong to an unknown thread, until the room list can name the thread's parent.
    private var untraced: [DoorayNotification] = []

    public init(
        fetcher: any RoomDirectoryFetching,
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        directoryWatcher: DoorayLogWatcher? = nil,
        notificationContext: MessengerNotificationContext? = nil,
        pairing: DeliveryPairing? = nil,
        calendar: any CalendarPort = SystemCalendar(),
        accountGenerationProvider: @escaping @Sendable (String?) -> UInt64?,
        readClockGeneration: @escaping @Sendable () -> UInt64,
        apply: @escaping @Sendable (
            _ rooms: [ServerRoom], _ update: RoomDirectoryUpdate, _ tenantHost: String?, _ accountGeneration: UInt64,
            _ clockGeneration: UInt64, _ isCurrent: @escaping @Sendable () -> Bool,
            _ published: @escaping @Sendable (RoomReadPublication) -> Void
        ) -> Void
    ) {
        self.fetcher = fetcher
        self.clock = clock
        self.scheduler = scheduler ?? DispatchScheduler(queue: queue)
        directoryRetryScheduler = scheduler ?? DispatchScheduler(queue: queue, longDelaysUseWallClock: Self.directoryRetryUsesWallClock)
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.directoryWatcher = directoryWatcher
        self.notificationContext = notificationContext
        self.pairing = pairing
        self.calendar = calendar
        self.accountGenerationProvider = accountGenerationProvider
        self.readClockGeneration = readClockGeneration
        self.apply = apply
        // Catch-up counts messages from here on, not from the first connection.
        _ = feed
    }

    public var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? {
        get { handlerLock.withLock { _onNotifications } }
        set { handlerLock.withLock { _onNotifications = newValue } }
    }

    public var onResolved: (@Sendable (DoorayNotification, UUID) -> Void)? {
        get { handlerLock.withLock { _onResolved } }
        set { handlerLock.withLock { _onResolved = newValue } }
    }

    /// Receives edits and deletions that happened while the socket was disconnected.
    public var onMessageChange: (@Sendable (MessageChange, String?, UInt64?) -> Void)? {
        get { handlerLock.withLock { _onMessageChange } }
        set { handlerLock.withLock { _onMessageChange = newValue } }
    }

    /// Supplies the sequences still on display, by room or thread. Only these are checked for missed changes.
    public var retainedMessages: (@Sendable (_ tenantHost: String?, _ accountGeneration: UInt64) -> [String: Set<Int64>])? {
        get { handlerLock.withLock { _retainedMessages } }
        set { handlerLock.withLock { _retainedMessages = newValue } }
    }

    /// Receives threads that may hold a delivery titled after its parent room.
    public var onThreadCandidates: (@Sendable (_ ids: [String], _ tenantHost: String) -> Void)? {
        get { handlerLock.withLock { _onThreadCandidates } }
        set { handlerLock.withLock { _onThreadCandidates = newValue } }
    }

    public func handle(_ signal: RoomSyncSignal, tenantHost: String?, connectedAccountGeneration: UInt64? = nil) {
        switch signal {
        case .message(let id, let seq):
            let connection = connectionLock.withLock { latestConnection }
            let receivedAt = clock.now()
            let needsDirectoryRefresh = connectedAccountGeneration.map {
                directoryWatcher?.observeServerRoomMessage(id, tenantHost: tenantHost, accountGeneration: $0) == true
            } ?? false
            queue.async { [weak self] in
                guard let self, self.connection == connection, self.tenantHost == tenantHost,
                      self.directoryWatcher == nil || self.accountGeneration == connectedAccountGeneration else { return }
                if needsDirectoryRefresh, self.isCurrentConnection, !self.isLoadingDirectory, self.retry == nil,
                   self.directoryWatcher?.unlistedRoomRevision(after: self.membershipRetriedThrough) != nil {
                    self.directoryReloadDue = true
                    self.lookUpNextRead()
                }
                if self.isCurrentConnection { self.feed.receive(id, seq: seq, at: receivedAt) }
            }
        case .renamed(let id, let title):
            let connection = connectionLock.withLock { latestConnection }
            queue.async { [weak self] in
                guard let self, self.connection == connection, self.tenantHost == tenantHost, self.isCurrentConnection,
                      self.directoryReadPositions.isListed(id), self.titledRooms[id] != title else { return }
                // No later event repeats the new name, so a failed reload has to be retried.
                self.directoryRecoveryPending = true
                self.directoryReloadDue = true
                self.lookUpNextRead()
            }
        case .settingsChanged:
            let connection = connectionLock.withLock { latestConnection }
            queue.async { [weak self] in
                guard let self, self.connection == connection, self.tenantHost == tenantHost, self.isCurrentConnection else { return }
                self.directoryRecoveryPending = true
                self.directoryReloadDue = true
                self.lookUpNextRead()
            }
        case .connected, .disconnected:
            let receivedAt = clock.now()
            let connection = connectionLock.withLock {
                latestConnection &+= 1
                logger?.log(ReadSyncReadiness.server.record(false))
                return latestConnection
            }
            queue.async { [weak self] in
                guard let self else { return }
                if case .disconnected = signal {
                    self.reset(connection: connection, at: receivedAt, tenantHost: nil, accountGeneration: nil)
                    return
                }
                self.reset(connection: connection, at: receivedAt, tenantHost: tenantHost, accountGeneration: connectedAccountGeneration)
                guard connectedAccountGeneration != nil, self.isCurrentConnection else { return }
                self.loadDirectory()
            }
        case .read(let id, let through):
            let connection = connectionLock.withLock { latestConnection }
            queue.async { [weak self] in
                guard let self, self.connection == connection, self.tenantHost == tenantHost,
                      let accountGeneration = self.accountGeneration,
                      self.accountGenerationProvider(tenantHost) == accountGeneration else { return }
                self.feed.markRead(id, through: through)
                if let index = self.waitingReads.firstIndex(where: { $0.id == id }) {
                    self.waitingReads[index].through = max(self.waitingReads[index].through, through)
                } else {
                    self.waitingReads.append((id, through))
                }
                // A hint received before disconnect still belongs to this account.
                // Let reset move it to recovery rather than starting work on a closing connection.
                if self.isLatestConnection(connection) { self.lookUpNextRead() }
            }
        }
    }

    func flushForTesting() {
        // Recovery can include detail, names, logs, and publication for each room.
        for _ in 0..<(16 + 4 * Self.directoryCutoffBatchSize) { queue.sync {} }
    }

    private func reset(connection: UInt64, at receivedAt: Date, tenantHost: String?, accountGeneration: UInt64?) {
        directOpponents = nil
        self.connection = connection
        logConnectionID = accountGeneration.map { _ in UUID() }
        self.accountGeneration = accountGeneration
        self.tenantHost = tenantHost
        needsChangeCheck = accountGeneration != nil
        isLoadingDirectory = false
        hasDirectory = false
        hasCompleteTitles = false
        membershipRetriedThrough = 0
        // Retain only the hint needed to choose fresh work, never the old lookup or publication.
        if let activeSocketRead { retainReadFailure(activeSocketRead.id, requested: activeSocketRead.through, exhaustedOn: nil) }
        for hint in waitingReads { retainReadFailure(hint.id, requested: hint.through, exhaustedOn: nil) }
        activeSocketRead = nil
        waitingReads.removeAll()
        waitingDirectoryReads = []
        remainingCutoffBudget = Self.directoryCutoffBatchSize
        cutoffBatchPause?.cancel()
        cutoffBatchPause = nil
        isLookingUp = false
        directoryReloadDue = false
        directoryRecoveryPending = false
        feed.disconnect(at: receivedAt)
        if let accountGeneration, directoryHost != tenantHost || directoryGeneration != accountGeneration {
            let isFirstAccount = directoryGeneration == nil
            directoryGeneration = accountGeneration
            directoryHost = tenantHost
            directoryReadPositions = RoomReadEvidence()
            failedReads.removeAll()
            untraced.removeAll()
            notificationAccount = nil
            notificationContext?.clear()
            feed.changeAccount(isFirst: isFirstAccount)
        }
        if accountGeneration != nil, let roomScope = roomRequestScope {
            feed.connect(.init(scope: roomScope) { [weak self] work in
                self?.onQueue(for: connection) { work($0.feed) }
            })
        }
        retry?.cancel()
        retry = nil
        titledRooms.removeAll()
    }

    private func onQueue(for connection: UInt64, _ work: @escaping @Sendable (RoomReadSynchronizer) -> Void) {
        queue.async { [weak self] in
            guard let self, self.connection == connection, self.isCurrentConnection else { return }
            work(self)
        }
    }

    private func scheduleDirectoryReload(for reason: DirectoryReloadReason) {
        if reason == .recovery { directoryRecoveryPending = true }
        guard retry == nil, !directoryReloadDue else { return }
        let connection = connection
        retry = directoryRetryScheduler.scheduleOnce(after: Self.retryDelay) { [weak self] in
            self?.onQueue(for: connection) { sync in
                sync.retry = nil
                sync.directoryReloadDue = true
                sync.lookUpNextRead()
            }
        }
    }

    private func scheduleMembershipRecheck() {
        guard let revision = directoryWatcher?.unlistedRoomRevision(after: membershipRetriedThrough) else { return }
        // Only observations not already covered by a scheduled recheck can request another.
        membershipRetriedThrough = revision
        scheduleDirectoryReload(for: .membership)
    }

    private func recordFailedRead(_ id: String, requested: Int64? = nil, retryOnFailure: Bool) {
        retainReadFailure(id, requested: requested, exhaustedOn: retryOnFailure ? nil : connection)
        if retryOnFailure { scheduleDirectoryReload(for: .recovery) }
    }

    private func retainReadFailure(_ id: String, requested: Int64?, exhaustedOn: UInt64?) {
        readFailureRevision &+= 1
        var failure = ReadFailure(requested: requested, exhaustedOn: exhaustedOn, revision: readFailureRevision)
        failure.retainProgress(failedReads[id]?.requested)
        failure.retainProgress(directoryReadPositions[id])
        guard failedReads.updateValue(failure, forKey: id) == nil,
              failedReads.count > Self.maxUnlistedReads, !directoryReadPositions.isListed(id) else { return }
        var count = 0
        var oldest = (id: id, revision: failure.revision)
        for (key, pending) in failedReads where !directoryReadPositions.isListed(key) {
            count += 1
            if pending.revision < oldest.revision { oldest = (key, pending.revision) }
        }
        if count > Self.maxUnlistedReads { failedReads.removeValue(forKey: oldest.id) }
    }

    private func advanceReadPosition(_ id: String, through: Int64) {
        guard directoryReadPositions[id].map({ $0 >= through }) != true else { return }
        directoryReadPositions.record(through, for: id)
        failedReads[id]?.retainProgress(through)
    }

    private func pauseDirectoryCutoffs() {
        let connection = connection
        cutoffBatchPause = scheduler.scheduleOnce(after: Self.directoryCutoffBatchDelay) { [weak self] in
            self?.onQueue(for: connection) { sync in
                sync.cutoffBatchPause = nil
                sync.remainingCutoffBudget = Self.directoryCutoffBatchSize
                sync.lookUpNextRead()
            }
        }
    }

    private func setDirectoryReady(_ ready: Bool) {
        guard hasDirectory != ready else { return }
        hasDirectory = ready
        // Serialize the record with connection invalidation, not just the fetch callback.
        connectionLock.withLock {
            guard latestConnection == connection else { return }
            logger?.log(ReadSyncReadiness.server.record(ready))
        }
    }

    private func loadDirectory() {
        directoryReloadDue = false
        let retryOnFailure = !hasDirectory || directoryRecoveryPending
        directoryRecoveryPending = false
        remainingCutoffBudget = Self.directoryCutoffBatchSize
        isLoadingDirectory = true
        let clockGeneration = readClockGeneration()
        let requestedAt = clock.now()
        fetch(nil) { sync, rooms, names in
            guard let rooms else {
                sync.isLoadingDirectory = false
                sync.logger?.log("read-sync", "directoryFailed", level: .warning)
                if retryOnFailure { sync.scheduleDirectoryReload(for: .recovery) }
                if sync.hasDirectory { sync.scheduleMembershipRecheck() }
                sync.lookUpNextRead()
                return
            }
            var untitledRooms = 0
            var unnamedDirect = 0
            var hasMissingNames = false
            var positions: [String: Int64] = [:]
            positions.reserveCapacity(rooms.count)
            var omittedFailures = sync.failedReads
            var directoryReads: [DirectoryRead] = []
            let liveReads = Set(sync.waitingReads.map(\.id))
            let served = rooms.map { room in
                let id = room.channelId
                let previous = sync.directoryReadPositions[id]
                let failure = omittedFailures.removeValue(forKey: id)
                // Recover against both a pending socket hint and already published sequence evidence.
                let minimum = failure.flatMap { failure in
                    failure.requested.map { max(previous ?? $0, $0) } ?? previous
                }
                var through = room.readSeq
                let fullyRead = Self.isFullyRead(room, through: through)
                if fullyRead, let latest = room.seq { through = max(through ?? latest, latest) }
                let needsDetail = minimum.map { minimum in through.map { $0 < minimum } ?? true } ?? false
                let hasCutoff = fullyRead && !needsDetail
                let served = Self.serverRoom(room, names: names, through: through, cutoff: hasCutoff ? requestedAt : nil)

                let recovering = failure != nil && failure?.exhaustedOn != sync.connection
                let hasLiveRead = liveReads.contains(id)
                positions[id] = previous.map { max(through ?? $0, $0) } ?? through
                if needsDetail, let minimum {
                    if recovering && !hasLiveRead {
                        directoryReads.append(.detail(id: id, requested: minimum, includesTitle: true))
                    }
                } else if !hasCutoff, let read = room.readSeq {
                    let advanced = previous.map { $0 < read } ?? false
                    // Keep new work discoverable if disconnected before reaching its batch.
                    if advanced, failure == nil { positions[id] = previous }
                    // An exhausted recovery waits for a new connection, not an unrelated reload.
                    if (recovering || (failure == nil && advanced)), !hasLiveRead {
                        directoryReads.append(.cutoff(DirectoryCutoff(
                            room: served, through: read, latestSeq: room.seq, clockGeneration: clockGeneration,
                            retryOnFailure: !recovering
                        )))
                    }
                }
                if !served.hasTitle {
                    if room.isDirect {
                        unnamedDirect += 1
                        // No opponent ID is a nameless room, not a failed member lookup.
                        hasMissingNames = hasMissingNames || room.opponentId != nil
                    } else {
                        untitledRooms += 1
                    }
                }
                return served
            }
            // An omitted row is neither membership evidence nor a resolution of a pending read.
            let omitted = omittedFailures.sorted { $0.value.revision < $1.value.revision }
            let evicted = omitted.dropLast(Self.maxUnlistedReads)
            for (id, failure) in omitted.suffix(Self.maxUnlistedReads)
            where failure.exhaustedOn != sync.connection && !liveReads.contains(id) {
                directoryReads.append(.detail(id: id, requested: failure.requested, includesTitle: false))
            }
            let titleCounts: [String: LogValue] = [
                "roomCount": .number(rooms.count), "untitledRooms": .number(untitledRooms),
                "unnamedDirect": .number(unnamedDirect),
            ]
            let update: RoomDirectoryUpdate = hasMissingNames ? .incompleteNames : .complete
            if hasMissingNames { sync.hasCompleteTitles = false }
            sync.publish(served, update: update, clockGeneration: clockGeneration) { [positions, directoryReads] sync, publication in
                sync.isLoadingDirectory = false
                guard publication != .rejected else {
                    sync.setDirectoryReady(false)
                    sync.hasCompleteTitles = false
                    sync.scheduleDirectoryReload(for: .recovery)
                    return
                }
                for (id, failure) in evicted where sync.failedReads[id]?.revision == failure.revision {
                    sync.failedReads.removeValue(forKey: id)
                }
                sync.directoryReadPositions.replaceDirectory(with: served.map(\.receipt))
                for (id, through) in positions { sync.advanceReadPosition(id, through: through) }
                sync.waitingDirectoryReads = directoryReads[...]
                for room in served where room.receipt.unsequencedThrough != nil {
                    let id = room.receipt.channelId
                    if publication == .sequencesOnly {
                        sync.retainReadFailure(id, requested: room.receipt.through,
                                               exhaustedOn: sync.failedReads[id] == nil ? nil : sync.connection)
                    } else {
                        sync.failedReads[id] = nil
                    }
                }
                sync.setDirectoryReady(true)
                sync.hasCompleteTitles = update == .complete
                sync.scheduleMembershipRecheck()
                if sync.hasCompleteTitles {
                    sync.titledRooms = served.reduce(into: [:]) { $0[$1.receipt.channelId] = $1.trimmedTitle }
                    if sync.verifiesAccountOwnedTitles {
                        sync.directOpponents = Self.directDirectory(rooms, names: names)
                    }
                } else {
                    sync.titledRooms.removeAll()
                    sync.directOpponents = nil
                    sync.scheduleDirectoryReload(for: .recovery)
                }
                sync.updateNotificationSettings(from: rooms)
                sync.logger?.log("read-sync", "directoryLoaded", fields: titleCounts)
                sync.lookUpNextRead()
                sync.traceWaitingDeliveries()
                sync.findMissedChanges()
            }
        }
    }

    private func publish(_ outputs: [RoomMessageFeed.Output]) {
        let (notify, resolve) = handlerLock.withLock { (_onNotifications, _onResolved) }
        let deliver: @Sendable () -> Void = {
            let arrivals = outputs.filter { $0.delivery == nil }.map(\.message)
            if !arrivals.isEmpty { notify?(arrivals) }
            for output in outputs {
                if let delivery = output.delivery { resolve?(output.message, delivery) }
            }
        }
        if let callbackQueue { callbackQueue.async(execute: deliver) } else { deliver() }
    }

    private func updateNotificationSettings(from rooms: [DoorayRoomSummary]) {
        guard let roomScope = roomRequestScope else { return }
        let connection = connection
        fetcher.fetchNotificationAccount(roomScope: roomScope) { [weak self] account in
            self?.onQueue(for: connection) { sync in
                sync.notificationAccount = account ?? sync.notificationAccount
                sync.notificationContext?.replace(
                    rooms: Dictionary(rooms.lazy.map { ($0.channelId, $0.notification) }, uniquingKeysWith: { $1 }),
                    account: sync.notificationAccount, tenantHost: roomScope.host, accountGeneration: roomScope.accountGeneration
                )
                sync.feed.update(rooms: rooms, account: sync.notificationAccount)
            }
        }
    }

    // The socket does not replay edits and deletions, so compare what is still on display with the logs once per connection.
    private func findMissedChanges() {
        guard needsChangeCheck, let accountGeneration else { return }
        needsChangeCheck = false
        guard onMessageChange != nil, let retained = retainedMessages?(tenantHost, accountGeneration), !retained.isEmpty else { return }
        let recentFirst = retained.sorted { ($0.value.max() ?? 0, $0.key) > ($1.value.max() ?? 0, $1.key) }
        findMissedChanges(in: recentFirst.prefix(Self.maxRoomsCheckedForChanges))
    }

    private func findMissedChanges(in rooms: ArraySlice<(key: String, value: Set<Int64>)>) {
        guard let (room, sequences) = rooms.first, let roomScope = roomRequestScope else { return }
        let connection = connection
        fetcher.fetchRecentChannelLogs(channelId: room, limit: Int(Self.maxLogs), roomScope: roomScope) { [weak self] page in
            self?.onQueue(for: connection) { sync in
                let handler = sync.onMessageChange
                for change in page.map({ Self.changes(to: sequences, in: $0) }) ?? [] {
                    handler?(MessageChange(channelId: room, seq: change.seq, kind: change.kind), roomScope.host, roomScope.accountGeneration)
                }
                sync.findMissedChanges(in: rooms.dropFirst())
            }
        }
    }

    private static func changes(
        to sequences: Set<Int64>, in page: DoorayChannelLogsPage
    ) -> [(seq: Int64, kind: MessageChange.Kind)] {
        let rows = Dictionary(page.entries.lazy.filter { $0.seq > 0 }.map { ($0.seq, $0) }, uniquingKeysWith: { $1 })
        guard let oldest = rows.keys.min() else { return [] }
        return sequences.sorted().compactMap { seq in
            if let row = rows[seq] { return row.change.map { (seq, $0) } }
            // These messages were in the log before. Only a page that reaches back to one can show that it is gone.
            guard !page.hasUndecodableRows, seq > oldest || !page.hasPrev else { return nil }
            return (seq, .deleted)
        }
    }

    // The title index and read receipts live on the log watcher's queue, not this one.
    private func publish(
        _ rooms: [ServerRoom], update: RoomDirectoryUpdate, clockGeneration: UInt64,
        completion: @escaping @Sendable (RoomReadSynchronizer, RoomReadPublication) -> Void
    ) {
        guard let accountGeneration, isCurrentConnection else { return }
        let connection = connection
        let tenantHost = tenantHost
        apply(rooms, update, tenantHost, accountGeneration, clockGeneration, { [weak self] in
            guard let self, self.isLatestConnection(connection) else { return false }
            return self.accountGenerationProvider(tenantHost) == accountGeneration && self.isLatestConnection(connection)
        }) { [weak self] publication in
            self?.onQueue(for: connection) { sync in
                completion(sync, publication)
            }
        }
    }

    // One at a time, so that a burst of reads collapses into the latest state of each room.
    private func lookUpNextRead() {
        guard !isLoadingDirectory, !isLookingUp else { return }
        if directoryReloadDue, waitingDirectoryReads.isEmpty {
            loadDirectory()
            return
        }
        guard hasDirectory else { return }
        if !waitingReads.isEmpty {
            let (id, through) = waitingReads.removeFirst()
            waitingDirectoryReads.removeAll { $0.id == id }
            let requested = max(through, failedReads[id]?.requested ?? through, directoryReadPositions[id] ?? through)
            activeSocketRead = (id, requested)
            lookUpDetail(id, requested: requested, retryOnFailure: true, includesTitle: true)
            return
        }
        guard !waitingDirectoryReads.isEmpty, cutoffBatchPause == nil else { return }
        guard remainingCutoffBudget > 0 else {
            pauseDirectoryCutoffs()
            return
        }
        remainingCutoffBudget -= 1
        let read = waitingDirectoryReads.removeFirst()
        if waitingDirectoryReads.isEmpty { waitingDirectoryReads = [] }
        failedReads[read.id]?.exhaustedOn = connection
        switch read {
        case .detail(let id, let requested, let includesTitle):
            lookUpDetail(id, requested: requested, retryOnFailure: false, includesTitle: includesTitle)
        case .cutoff(let lookup):
            lookUpCutoff(for: lookup.room, through: lookup.through, latestSeq: lookup.latestSeq, clockGeneration: lookup.clockGeneration,
                         fromDirectory: true, retryOnFailure: lookup.retryOnFailure)
        }
    }

    private func lookUpDetail(_ id: String, requested: Int64?, retryOnFailure: Bool, includesTitle: Bool) {
        isLookingUp = true
        let clockGeneration = readClockGeneration()
        let requestedAt = clock.now()
        fetch(id, resolveNames: includesTitle) { sync, rooms, names in
            guard let rooms else {
                sync.recordFailedRead(id, requested: requested, retryOnFailure: retryOnFailure)
                sync.finishLookup()
                return
            }
            let room = rooms.first
            if includesTitle, let opponents = sync.directOpponents,
               opponents[id] != room.flatMap({ DirectOpponent(room: $0, names: names) }) {
                // Individual details can disprove a directory identity, but only a new
                // complete list can establish that the opponent is still unique.
                sync.directOpponents = nil
                sync.scheduleDirectoryReload(for: .recovery)
            }
            // An empty result is a thread; the thread watcher owns its reads.
            guard let room else {
                sync.failedReads[id] = nil
                sync.finishLookup()
                return
            }
            let through = requested.map { max(room.readSeq ?? $0, $0) } ?? room.readSeq
            if Self.isFullyRead(room, through: through) {
                let effective = room.seq.map { max(through ?? $0, $0) } ?? through
                sync.finishLookup(Self.serverRoom(room, names: names, through: effective, cutoff: requestedAt, includesTitle: includesTitle),
                                  clockGeneration: clockGeneration, retryOnFailure: retryOnFailure, includesTitle: includesTitle)
                return
            }
            guard let through else {
                sync.recordFailedRead(id, retryOnFailure: retryOnFailure)
                sync.finishLookup()
                return
            }
            sync.lookUpCutoff(
                for: Self.serverRoom(room, names: names, through: through, cutoff: nil, includesTitle: includesTitle),
                through: through, latestSeq: room.seq, clockGeneration: clockGeneration,
                fromDirectory: false, retryOnFailure: retryOnFailure, includesTitle: includesTitle
            )
        }
    }

    private func lookUpCutoff(
        for room: ServerRoom, through: Int64, latestSeq: Int64?, clockGeneration: UInt64,
        fromDirectory: Bool, retryOnFailure: Bool, includesTitle: Bool = true
    ) {
        isLookingUp = true
        let connection = connection
        let channelId = room.receipt.channelId
        var limit = Int(Self.maxLogs)
        if let latestSeq {
            let (gap, overflow) = latestSeq.subtractingReportingOverflow(through)
            if !overflow { limit = Int(min(Self.maxLogs - 10, gap) + 10) }
        }
        guard let roomScope = roomRequestScope else { return finishLookup() }
        fetcher.fetchRecentChannelLogs(channelId: channelId, limit: limit, roomScope: roomScope) { [weak self] page in
            self?.onQueue(for: connection) { sync in
                guard let firstUnread = page.flatMap({ Self.firstUnreadDate(in: $0, after: through) }) else {
                    if fromDirectory {
                        // The directory already published the sequence, but no date was verified.
                        sync.advanceReadPosition(channelId, through: through)
                        sync.recordFailedRead(channelId, retryOnFailure: retryOnFailure)
                        sync.finishLookup()
                    } else {
                        sync.finishLookup(room, clockGeneration: clockGeneration, retryOnFailure: retryOnFailure, includesTitle: includesTitle)
                    }
                    return
                }
                sync.finishLookup(ServerRoom(
                    title: room.title, updatedAt: room.updatedAt,
                    receipt: RoomReadReceipt(
                        channelId: channelId, through: through,
                        unsequencedThrough: firstUnread.addingTimeInterval(-Self.clockTolerance)
                    )
                ), clockGeneration: clockGeneration, retryOnFailure: retryOnFailure, includesTitle: includesTitle)
            }
        }
    }

    private func finishLookup() {
        activeSocketRead = nil
        isLookingUp = false
        lookUpNextRead()
    }

    private func finishLookup(_ room: ServerRoom, clockGeneration: UInt64, retryOnFailure: Bool, includesTitle: Bool) {
        let id = room.receipt.channelId
        let hasCutoff = room.receipt.unsequencedThrough != nil
        if hasCutoff {
            // A reconnect must recover any cutoff that delivery has not accepted.
            retainReadFailure(id, requested: room.receipt.through, exhaustedOn: retryOnFailure ? nil : connection)
        }
        var fields: [String: LogValue] = [
            "channelId": .id(id),
            "hasCutoff": .bool(hasCutoff), "hasTitle": .bool(room.hasTitle),
        ]
        fields["readSeq"] = room.receipt.through.map { .number($0) }
        logger?.log("read-sync", "roomRead", level: .debug, fields: fields)
        publish([room], update: .read, clockGeneration: clockGeneration) { sync, publication in
            defer {
                sync.activeSocketRead = nil
                sync.isLookingUp = false
                sync.lookUpNextRead()
            }
            guard publication != .rejected else { return }
            if let through = room.receipt.through { sync.advanceReadPosition(id, through: through) }
            if !hasCutoff {
                sync.recordFailedRead(id, retryOnFailure: retryOnFailure)
            } else if publication == .accepted {
                sync.failedReads[id] = nil
            }
            if includesTitle && sync.hasCompleteTitles {
                sync.titledRooms[id] = room.trimmedTitle
            }
        }
    }

    /// Follows up on a delivery that no message shown so far explains.
    public func resolve(_ delivery: DoorayNotification) {
        guard let generation = delivery.roomReadAccountGeneration,
              accountGenerationProvider(delivery.tenantHost) == generation,
              delivery.recId > 0, !delivery.isTest, !delivery.hasUnverifiedTenantOrigin, delivery.thread == nil,
              delivery.channelId == nil || delivery.channelIdInferredFromTitle,
              !delivery.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let suspects = self.isCurrentConnection ? self.pairing?.suppressed(near: delivery) ?? [] : []
            guard !suspects.isEmpty, suspects.count <= Self.maxCandidates else { return self.trace(delivery) }
            self.readSuppressed(suspects[...], into: []) { sync, entries in
                if !sync.identify(delivery, among: entries) { sync.trace(delivery) }
            }
        }
    }

    private typealias SuppressedEntry = (item: DeliveryPairing.Suppressed, entry: DoorayChannelLogEntry, sender: String?)

    private func readSuppressed(
        _ items: ArraySlice<DeliveryPairing.Suppressed>, into entries: [SuppressedEntry],
        completion: @escaping @Sendable (RoomReadSynchronizer, [SuppressedEntry]) -> Void
    ) {
        guard let item = items.first, let roomScope = roomRequestScope else { return completion(self, entries) }
        let connection = connection
        fetcher.fetchReceivedEntry(channelId: item.channelId, seq: item.seq, roomScope: roomScope) { [weak self] entry in
            self?.onQueue(for: connection) { sync in
                guard let entry else { return sync.readSuppressed(items.dropFirst(), into: entries, completion: completion) }
                let proceed: @Sendable (RoomReadSynchronizer, [String: String]) -> Void = { sync, names in
                    sync.readSuppressed(
                        items.dropFirst(), into: entries + [(item, entry, entry.senderName(resolving: names))], completion: completion
                    )
                }
                guard let sender = entry.unnamedSenderId else { return proceed(sync, [:]) }
                sync.fetcher.resolveMemberNames(memberIds: [sender], roomScope: roomScope) { [weak sync] names in
                    sync?.onQueue(for: connection) { proceed($0, names) }
                }
            }
        }
    }

    /// Messenger announced a message that the rule kept off the board, so the card at least gets its room.
    private func identify(_ delivery: DoorayNotification, among entries: [SuppressedEntry]) -> Bool {
        guard let pairing else { return false }
        let matches = entries.compactMap { item, entry, sender -> (reason: String, message: DoorayNotification)? in
            let notification = ServerMessageFactory.notification(
                for: entry, title: delivery.title, thread: item.thread, isDirect: item.isDirect, viewerId: item.viewerId,
                sender: sender, mentionRule: MentionRule(), scope: .init(
                    tenantHost: delivery.tenantHost, accountGeneration: delivery.roomReadAccountGeneration,
                    tenantDiscriminator: delivery.tenantDiscriminator
                )
            )
            let message = DeliveryPairing.ServerMessage(
                notification: notification, alternateBodies: entry.translations, isDirect: item.isDirect
            )
            return pairing.matches(delivery, message) ? (item.reason, message.identifying(delivery)) : nil
        }
        guard matches.count == 1, let match = matches.first else { return false }
        let isRuleMiss = DeliveryPairing.isRuleDecision(match.reason)
        pairing.recordExplained(delivery, isRuleMiss: isRuleMiss)
        logger?.log("read-sync", isRuleMiss ? "ruleMiss" : "roomIdentified", level: isRuleMiss ? .warning : .info,
                    fields: match.message.logFields.merging(["reason": .code(match.reason)]) { $1 })
        publish([.init(message: match.message, delivery: delivery.id)])
        return true
    }

    private func trace(_ delivery: DoorayNotification) {
        guard !untraced.contains(where: { $0.hasSameLocalDelivery(as: delivery) }) else { return }
        if untraced.count >= Self.maxUntraced { untraced.removeFirst() }
        untraced.append(delivery)
        traceWaitingDeliveries()
    }

    // The socket may still report the thread until the matching window closes.
    private func traceWaitingDeliveries() {
        guard hasReliableTitles, !isLoadingDirectory, isCurrentConnection else { return }
        let now = clock.now()
        var waiting: [DoorayNotification] = []
        for delivery in untraced where delivery.tenantHost == tenantHost && delivery.roomReadAccountGeneration == accountGeneration
            && pairing?.isWaiting(delivery) != false {
            let parents = threadParents(of: delivery)
            guard !parents.isEmpty else { continue }
            let delay = min(DeliveryPairing.matchWindow, delivery.deliveredDate.addingTimeInterval(DeliveryPairing.matchWindow).timeIntervalSince(now))
            guard delay > 0 else {
                traceThread(of: delivery, through: parents, limit: Int(Self.maxLogs), isRetry: false)
                continue
            }
            waiting.append(delivery)
            let connection = connection
            _ = scheduler.scheduleOnce(after: delay) { [weak self] in
                self?.onQueue(for: connection) { $0.traceWaitingDeliveries() }
            }
        }
        untraced = waiting
    }

    // Messenger no longer records the threads it notified about, and the socket reports only
    // those that change while connected. The parent room's log still links each root message to its thread.
    // Those links only select candidates: the thread watcher verifies the reply and its read position.
    private func traceThread(of delivery: DoorayNotification, through parents: [String], limit: Int, isRetry: Bool) {
        fetchLogs(of: parents[...], limit: limit, into: [:]) { sync, pages in
            let earliest = delivery.deliveredDate.addingTimeInterval(-DeliveryPairing.matchWindow)
            let threads = Set(pages.values.lazy.flatMap(\.entries).compactMap { entry in
                entry.threadUpdatedAt.map { $0 >= earliest } == true ? entry.threadChannelId : nil
            })
            if !threads.isEmpty, let host = sync.tenantHost {
                sync.logger?.log("read-sync", "threadsTraced", fields: ["count": .number(threads.count)])
                sync.onThreadCandidates?(threads.sorted(), host)
                return
            }
            let failed = pages.count < parents.count
            if failed, !isRetry {
                let connection = sync.connection
                _ = sync.scheduler.scheduleOnce(after: Self.traceRetryDelay) { [weak sync] in
                    sync?.onQueue(for: connection) { $0.traceThread(of: delivery, through: parents, limit: limit, isRetry: true) }
                }
                return
            }
            if !failed, limit < Self.maxThreadTraceLogs, pages.values.contains(where: \.hasPrev) {
                sync.traceThread(of: delivery, through: parents, limit: Self.maxThreadTraceLogs, isRetry: isRetry)
                return
            }
            sync.logger?.log("read-sync", "roomUnidentified", fields: [
                "reason": failed ? "fetchFailed" : "noThread", "candidates": .number(parents.count),
            ])
        }
    }

    private func fetchLogs(
        of rooms: ArraySlice<String>, limit: Int, into pages: [String: DoorayChannelLogsPage],
        completion: @escaping @Sendable (RoomReadSynchronizer, [String: DoorayChannelLogsPage]) -> Void
    ) {
        guard let room = rooms.first, let roomScope = roomRequestScope else { return completion(self, pages) }
        let connection = connection
        fetcher.fetchRecentChannelLogs(channelId: room, limit: limit, roomScope: roomScope) { [weak self] page in
            self?.onQueue(for: connection) { sync in
                var pages = pages
                pages[room] = page
                sync.fetchLogs(of: rooms.dropFirst(), limit: limit, into: pages, completion: completion)
            }
        }
    }

    private func threadParents(of delivery: DoorayNotification) -> [String] {
        guard verifiesAccountOwnedTitles else { return [] }
        for title in ChannelTitleMatcher.possibleParentTitles(fromThreadTitle: delivery.title) {
            let rooms = (directoryWatcher?.candidateChannelIds(forTitle: title, tenantHost: tenantHost) ?? [])
                .union(directOpponents(forTitle: title).keys)
            if !rooms.isEmpty { return rooms.count <= Self.maxCandidates ? rooms.sorted() : [] }
        }
        return []
    }

    private static func directDirectory(_ rooms: [DoorayRoomSummary], names: [String: String]) -> [String: DirectOpponent]? {
        var seen: Set<String> = []
        var opponents: [String: DirectOpponent] = [:]
        for room in rooms {
            guard seen.insert(room.channelId).inserted else { return nil }
            if let opponent = DirectOpponent(room: room, names: names) { opponents[room.channelId] = opponent }
        }
        return opponents
    }

    private func directOpponents(forTitle title: String) -> [String: DirectOpponent] {
        guard let directOpponents else { return [:] }
        let name = ChannelTitleMatcher.normalize(title)
        return directOpponents.filter {
            $0.value.name == name && $0.value.member != "0" && DoorayDeepLinkResolver.isStrictAsciiDigits($0.value.member)
        }
    }

    private func fetch(
        _ id: String?, resolveNames: Bool = true,
        completion: @escaping @Sendable (RoomReadSynchronizer, [DoorayRoomSummary]?, [String: String]) -> Void
    ) {
        guard let roomScope = roomRequestScope else { return completion(self, nil, [:]) }
        let connection = connection
        fetcher.fetchRooms(
            channelId: id, expectedHost: roomScope.host, expectedAccountGeneration: roomScope.accountGeneration
        ) { [weak self] rooms in
            self?.onQueue(for: connection) { sync in
                if let id, let rooms, !rooms.isEmpty,
                   rooms.count != 1 || rooms.first?.channelId != id { return completion(sync, nil, [:]) }
                guard resolveNames else { return completion(sync, rooms, [:]) }
                let opponents = Set((rooms ?? []).compactMap(\.opponentId))
                guard !opponents.isEmpty else { return completion(sync, rooms, [:]) }
                sync.fetcher.resolveMemberNames(memberIds: opponents, roomScope: roomScope) { [weak sync] names in
                    sync?.onQueue(for: connection) { completion($0, rooms, names) }
                }
            }
        }
    }

    // `seq` also counts entries that never become unread, so a read room can still trail it.
    private static func isFullyRead(_ room: DoorayRoomSummary, through: Int64?) -> Bool {
        if room.unreadCount == 0 { return true }
        guard let through, let latest = room.seq else { return false }
        return through >= latest
    }

    private static func firstUnreadDate(in page: DoorayChannelLogsPage, after through: Int64) -> Date? {
        // An unread message may be missing from the decoded entries or precede the page.
        guard !page.hasUndecodableRows,
              !page.hasPrev || page.entries.contains(where: { $0.seq <= through }) else { return nil }
        return page.entries.lazy.filter { $0.seq > through }.min { $0.seq < $1.seq }?.sentAt
    }

    private static func serverRoom(
        _ room: DoorayRoomSummary, names: [String: String], through: Int64?, cutoff: Date?, includesTitle: Bool = true
    ) -> ServerRoom {
        let title = room.isDirect ? room.opponentId.flatMap { names[$0] } : room.title
        return ServerRoom(
            title: includesTitle ? title : nil, updatedAt: room.updatedAt,
            receipt: RoomReadReceipt(channelId: room.channelId, through: through, unsequencedThrough: cutoff)
        )
    }
}
