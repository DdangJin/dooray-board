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
        case direct, group, bot, directBot, directNotice, me, other

        var isAutomated: Bool {
            switch self {
            case .bot, .directBot, .directNotice: true
            default: false
            }
        }

        var isDirect: Bool { self == .direct || self == .directBot || self == .directNotice }

        init(wireType: String) {
            switch wireType {
            case "direct": self = .direct
            case "directBot": self = .directBot
            case "directNotice": self = .directNotice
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

    public var isDirect: Bool { kind.isDirect }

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
                type = (try? row.decode(String.self, forKey: .type)) ?? ""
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
                let isNamedAfterMembers = title?.isEmpty != false && !Kind(wireType: type).isDirect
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
    /// The confirmed owner of this scope, without requesting an account profile.
    func confirmedRoomAccountDiscriminator(for scope: RoomRequestScope) -> String?

    /// The confirmed member ID for this same host and account generation.
    func confirmedRoomViewerID(for scope: RoomRequestScope) -> String?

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

    /// Whether the account has an unread thread. True if the server did not answer. Unlike the thread list, asking has no side effect.
    func fetchHasUnreadThreads(roomScope: RoomRequestScope, completion: @escaping @Sendable (Bool) -> Void)

    /// Fetches the account-wide notification settings; `nil` means that they could not be read.
    func fetchNotificationAccount(
        roomScope: RoomRequestScope, completion: @escaping @Sendable (MessengerNotificationRule.Account?) -> Void
    )
}

public extension RoomDirectoryFetching {
    func confirmedRoomAccountDiscriminator(for scope: RoomRequestScope) -> String? { nil }
    func confirmedRoomViewerID(for scope: RoomRequestScope) -> String? { nil }

    func fetchHasUnreadThreads(roomScope: RoomRequestScope, completion: @escaping @Sendable (Bool) -> Void) {
        completion(false)
    }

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

/// A room's title and read position as the server confirmed them.
public struct ServerRoom: Equatable, Sendable {
    public let title: String?
    public let updatedAt: Date
    public let receipt: RoomReadReceipt

    public init(title: String?, updatedAt: Date, receipt: RoomReadReceipt) {
        self.title = title
        self.updatedAt = updatedAt
        self.receipt = receipt
    }

    var hasTitle: Bool { trimmedTitle != nil }

    var trimmedTitle: String? {
        title.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

public enum RoomDirectoryUpdate: Sendable {
    case complete
    case read
}

/// Supplies the messages, room IDs and reads that Messenger 4.1.1 stopped writing to its log.
///
/// Each socket connection loads the room list, which also covers reads and messages missed while disconnected.
/// Activity from an unlisted room prompts a refresh. A read event applies its position at once, then prompts a lookup:
/// only the room itself shows that nothing is left unread, for example after its last message was deleted.
///
/// `RoomMessageFeed` turns messages into notifications.
public final class RoomReadSynchronizer: @unchecked Sendable, RoomFeedPort {
    private static let maxLogs = 100
    // Threads usually hang from recent messages of rooms still in use.
    private static let threadParentActivity: TimeInterval = 3 * 86_400
    private static let maxThreadParents = 60
    private static let threadClockTolerance: TimeInterval = 5
    private static let retryDelay: TimeInterval = 60
    static let directoryRetryUsesWallClock = false
    private static let maxRoomsCheckedForChanges = 30

    private let fetcher: any RoomDirectoryFetching
    private let clock: any ClockPort
    private let scheduler: any SchedulerPort
    private let directoryRetryScheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let directory: RoomDirectory?
    private let notificationContext: MessengerNotificationContext?
    private let connectionMonitor: ServerConnectionMonitor?
    private let calendar: any CalendarPort
    private let mentionRuleProvider: @Sendable () -> MentionRule
    // Used on `queue` only.
    private lazy var feed = RoomMessageFeed(
        fetcher: fetcher, clock: clock, calendar: calendar, scheduler: scheduler, logger: logger, mentionRuleProvider: mentionRuleProvider,
        deliver: { [weak self] in self?.publish($0) },
        publishRecent: { [weak self] messages in self?.handlerLock.withLock { self?._recentNotifications = messages } },
        requestReload: { [weak self] in self?.scheduleDirectoryReload(for: .recovery) }
    )
    private let accountGenerationProvider: @Sendable (String?) -> UInt64?
    private let callbackQueue: DispatchQueue?
    private let apply: @Sendable (
        [ServerRoom], RoomDirectoryUpdate, String?, UInt64, @escaping @Sendable () -> Bool,
        @escaping @Sendable (_ accepted: Bool) -> Void
    ) -> Void
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.room-read-sync", qos: .utility)
    private let handlerLock = NSLock()
    private var _onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
    private var _recentNotifications: [DoorayNotification] = []
    private var _onMessageChange: (@Sendable (MessageChange, String?, UInt64?) -> Void)?
    private var _retainedMessages: (@Sendable (_ tenantHost: String?, _ accountGeneration: UInt64) -> [String: Set<Int64>])?
    private var _onThreadCandidates: (@Sendable (_ ids: [String], _ tenantHost: String) -> Void)?

    // Invalidate queued publications as soon as the socket changes, without having the
    // delivery queue wait for this queue (which can itself consult the room directory).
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
    private var unlistedRetriedThrough: UInt64 = 0
    private var waitingReads: [(id: String, through: Int64)] = []
    private var isLookingUp = false
    private enum DirectoryReloadReason {
        case unlistedRoom, recovery
    }
    private var directoryReloadDue = false
    private var directoryRecoveryPending = false
    private var retry: (any SchedulerToken)?
    private var titledRooms: [String: String] = [:]
    // Kept across reconnects of the same account when a later request fails.
    private var notificationAccount: MessengerNotificationRule.Account?

    private var directoryHost: String?
    private var directoryGeneration: UInt64?
    // A read reported just before a room list was compiled can be missing from it.
    private var readPositions = RoomReadEvidence<Int64>()

    // Replies from this time on may belong to threads nobody has reported yet.
    private var threadGapBeganAt: Date?

    public init(
        fetcher: any RoomDirectoryFetching,
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        directory: RoomDirectory? = nil,
        notificationContext: MessengerNotificationContext? = nil,
        connectionMonitor: ServerConnectionMonitor? = nil,
        calendar: any CalendarPort = SystemCalendar(),
        mentionRuleProvider: @escaping @Sendable () -> MentionRule = { MentionRule() },
        accountGenerationProvider: @escaping @Sendable (String?) -> UInt64?,
        apply: @escaping @Sendable (
            _ rooms: [ServerRoom], _ update: RoomDirectoryUpdate, _ tenantHost: String?, _ accountGeneration: UInt64,
            _ isCurrent: @escaping @Sendable () -> Bool, _ published: @escaping @Sendable (_ accepted: Bool) -> Void
        ) -> Void
    ) {
        self.fetcher = fetcher
        self.clock = clock
        self.scheduler = scheduler ?? DispatchScheduler(queue: queue)
        directoryRetryScheduler = scheduler ?? DispatchScheduler(queue: queue, longDelaysUseWallClock: Self.directoryRetryUsesWallClock)
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.directory = directory
        self.notificationContext = notificationContext
        self.connectionMonitor = connectionMonitor
        self.calendar = calendar
        self.mentionRuleProvider = mentionRuleProvider
        self.accountGenerationProvider = accountGenerationProvider
        self.apply = apply
        // Catch-up counts messages from here on, not from the first connection.
        threadGapBeganAt = clock.now()
        _ = feed
    }

    public var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? {
        get { handlerLock.withLock { _onNotifications } }
        set { handlerLock.withLock { _onNotifications = newValue } }
    }

    /// The latest messages, including those from before the app started.
    public var recentNotifications: [DoorayNotification] { handlerLock.withLock { _recentNotifications } }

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

    /// Receives threads that changed while the socket was disconnected.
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
                directory?.observeServerRoomMessage(id, tenantHost: tenantHost, accountGeneration: $0) == true
            } ?? false
            queue.async { [weak self] in
                guard let self, self.connection == connection, self.tenantHost == tenantHost,
                      self.directory == nil || self.accountGeneration == connectedAccountGeneration else { return }
                if needsDirectoryRefresh, self.isCurrentConnection, !self.isLoadingDirectory, self.retry == nil,
                   self.directory?.unlistedRoomRevision(after: self.unlistedRetriedThrough) != nil {
                    self.directoryReloadDue = true
                    self.lookUpNextRead()
                }
                if self.isCurrentConnection { self.feed.receive(id, seq: seq, at: receivedAt) }
            }
        case .renamed(let id, let title):
            let connection = connectionLock.withLock { latestConnection }
            queue.async { [weak self] in
                guard let self, self.connection == connection, self.tenantHost == tenantHost, self.isCurrentConnection,
                      self.readPositions.isListed(id), self.titledRooms[id] != title else { return }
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
            // Synchronously, so that a socket stopped on purpose can still withdraw it.
            connectionMonitor?.connecting()
            let connection = connectionLock.withLock {
                latestConnection &+= 1
                logger?.log(ReadSyncReadiness.record(false))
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
                // Threads report reads as well, and the thread watcher owns those.
                // The same position again means that the room was opened once more, which only this event tells.
                if self.isCurrentConnection, self.readPositions.isListed(id), self.readPositions[id] ?? 0 <= through {
                    self.readPositions.record(through, for: id)
                    let receipt = RoomReadReceipt(channelId: id, through: through, isObserved: true)
                    self.publish([ServerRoom(title: nil, updatedAt: .distantPast, receipt: receipt)], update: .read) { _, _ in }
                }
                if let index = self.waitingReads.firstIndex(where: { $0.id == id }) {
                    self.waitingReads[index].through = max(self.waitingReads[index].through, through)
                } else {
                    self.waitingReads.append((id, through))
                }
                if self.isLatestConnection(connection) { self.lookUpNextRead() }
            }
        }
    }

    func flushForTesting() {
        for _ in 0..<32 { queue.sync {} }
    }

    private func reset(connection: UInt64, at receivedAt: Date, tenantHost: String?, accountGeneration: UInt64?) {
        self.connection = connection
        logConnectionID = accountGeneration.map { _ in UUID() }
        self.accountGeneration = accountGeneration
        self.tenantHost = tenantHost
        needsChangeCheck = accountGeneration != nil
        isLoadingDirectory = false
        hasDirectory = false
        unlistedRetriedThrough = 0
        waitingReads.removeAll()
        isLookingUp = false
        directoryReloadDue = false
        directoryRecoveryPending = false
        feed.disconnect()
        threadGapBeganAt = threadGapBeganAt ?? receivedAt
        if let accountGeneration, directoryHost != tenantHost || directoryGeneration != accountGeneration {
            let isFirstAccount = directoryGeneration == nil
            directoryGeneration = accountGeneration
            directoryHost = tenantHost
            readPositions = RoomReadEvidence()
            notificationAccount = nil
            notificationContext?.clear()
            feed.changeAccount(isFirst: isFirstAccount)
        }
        if accountGeneration != nil, let roomScope = roomRequestScope {
            let account = fetcher.confirmedRoomAccountDiscriminator(for: roomScope)
            feed.connect(.init(scope: roomScope, accountDiscriminator: account) { [weak self] work in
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

    private func scheduleUnlistedRoomRecheck() {
        guard let revision = directory?.unlistedRoomRevision(after: unlistedRetriedThrough) else { return }
        // Only observations not already covered by a scheduled recheck can request another.
        unlistedRetriedThrough = revision
        scheduleDirectoryReload(for: .unlistedRoom)
    }

    private func setDirectoryReady(_ ready: Bool) {
        guard hasDirectory != ready else { return }
        hasDirectory = ready
        if !ready { connectionMonitor?.connecting() }
        // Serialize the record with connection invalidation, not just the fetch callback.
        connectionLock.withLock {
            guard latestConnection == connection else { return }
            logger?.log(ReadSyncReadiness.record(ready))
        }
    }

    private func loadDirectory() {
        directoryReloadDue = false
        let retryOnFailure = !hasDirectory || directoryRecoveryPending
        directoryRecoveryPending = false
        isLoadingDirectory = true
        fetch(nil) { sync, rooms, names in
            guard let rooms else {
                sync.isLoadingDirectory = false
                sync.logger?.log("read-sync", "directoryFailed", level: .warning)
                if retryOnFailure { sync.scheduleDirectoryReload(for: .recovery) }
                if sync.hasDirectory { sync.scheduleUnlistedRoomRecheck() }
                sync.lookUpNextRead()
                return
            }
            var untitledRooms = 0
            var unnamedDirect = 0
            var hasMissingNames = false
            let served = rooms.map { room in
                let served = Self.serverRoom(room, names: names, atLeast: sync.readPositions[room.channelId])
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
            let titleCounts: [String: LogValue] = [
                "roomCount": .number(rooms.count), "untitledRooms": .number(untitledRooms),
                "unnamedDirect": .number(unnamedDirect),
            ]
            let retryMissingNames = hasMissingNames
            sync.publish(served, update: .complete) { sync, accepted in
                guard accepted else {
                    sync.isLoadingDirectory = false
                    sync.setDirectoryReady(false)
                    sync.scheduleDirectoryReload(for: .recovery)
                    return
                }
                sync.readPositions.replaceDirectory(with: served.map(\.receipt))
                for room in served {
                    if let through = room.receipt.through {
                        sync.readPositions.record(through, for: room.receipt.channelId)
                        sync.feed.markRead(room.receipt.channelId, through: through)
                    }
                }
                sync.setDirectoryReady(true)
                sync.scheduleUnlistedRoomRecheck()
                sync.titledRooms = served.reduce(into: [:]) { $0[$1.receipt.channelId] = $1.trimmedTitle }
                if retryMissingNames { sync.scheduleDirectoryReload(for: .recovery) }
                sync.updateNotificationSettings(from: rooms)
                sync.logger?.log("read-sync", "directoryLoaded", fields: titleCounts)
            }
        }
    }

    private func publish(_ messages: [DoorayNotification]) {
        guard let notify = onNotifications else { return }
        guard let callbackQueue else { return notify(messages) }
        callbackQueue.async { [notificationContext, calendar] in
            guard let notificationContext else { return notify(messages) }
            let current = messages.compactMap { item -> DoorayNotification? in
                guard let visibility = notificationContext.deliveryVisibility(for: item, calendar: calendar.calendar) else { return nil }
                return ServerMessageFactory.redacted(item, visibility: visibility)
            }
            if !current.isEmpty { notify(current) }
        }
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
                sync.feed.update(
                    rooms: rooms, account: sync.notificationAccount, confirmedViewerID: sync.fetcher.confirmedRoomViewerID(for: roomScope)
                )
                sync.connectionMonitor?.ready(hasRoomSettings: rooms.isEmpty || rooms.contains { $0.notification != .unknown })
                sync.traceMissedThreads(in: rooms)
                sync.isLoadingDirectory = false
                sync.lookUpNextRead()
                sync.findMissedChanges()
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
        fetcher.fetchRecentChannelLogs(channelId: room, limit: Self.maxLogs, roomScope: roomScope) { [weak self] page in
            self?.onQueue(for: connection) { sync in
                let handler = sync.onMessageChange
                let showsText = (sync.notificationAccount?.contentVisibility ?? .everything) == .everything
                for change in page.map({ Self.changes(to: sequences, in: $0) }) ?? [] where showsText || change.kind == .deleted {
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

    private func publish(
        _ rooms: [ServerRoom], update: RoomDirectoryUpdate, completion: @escaping @Sendable (RoomReadSynchronizer, _ accepted: Bool) -> Void
    ) {
        guard let accountGeneration, isCurrentConnection else { return }
        let connection = connection
        let tenantHost = tenantHost
        apply(rooms, update, tenantHost, accountGeneration, { [weak self] in
            guard let self, self.isLatestConnection(connection) else { return false }
            return self.accountGenerationProvider(tenantHost) == accountGeneration && self.isLatestConnection(connection)
        }) { [weak self] accepted in
            self?.onQueue(for: connection) { completion($0, accepted) }
        }
    }

    // One at a time, so that a burst of reads collapses into the latest state of each room.
    private func lookUpNextRead() {
        guard !isLoadingDirectory, !isLookingUp else { return }
        if directoryReloadDue { return loadDirectory() }
        guard hasDirectory, !waitingReads.isEmpty else { return }
        let (id, through) = waitingReads.removeFirst()
        isLookingUp = true
        fetch(id) { sync, rooms, names in
            // An empty result is a thread; the thread watcher owns its reads. After a failure the socket's position stands.
            guard let room = rooms?.first else {
                sync.isLookingUp = false
                sync.lookUpNextRead()
                return
            }
            let served = Self.serverRoom(room, names: names, atLeast: max(through, sync.readPositions[id] ?? through))
            var fields: [String: LogValue] = ["channelId": .id(id), "hasTitle": .bool(served.hasTitle)]
            fields["readSeq"] = served.receipt.through.map { .number($0) }
            sync.logger?.log("read-sync", "roomRead", level: .debug, fields: fields)
            sync.publish([served], update: .read) { sync, accepted in
                if accepted {
                    if let through = served.receipt.through { sync.readPositions.record(through, for: id) }
                }
                sync.isLookingUp = false
                sync.lookUpNextRead()
            }
        }
    }

    // A reply does not change its parent room in the list, and the socket reports only what happens while it is connected.
    // The rooms' logs still link each root message to its thread. Those links only select candidates:
    // the thread watcher verifies the reply and its read position.
    private func traceMissedThreads(in rooms: [DoorayRoomSummary]) {
        guard let began = threadGapBeganAt, let roomScope = roomRequestScope, onThreadCandidates != nil else { return }
        let connection = connection
        fetcher.fetchHasUnreadThreads(roomScope: roomScope) { [weak self] hasUnread in
            self?.onQueue(for: connection) { sync in
                guard hasUnread else { return sync.threadGapBeganAt = nil }
                let active = sync.clock.now().addingTimeInterval(-Self.threadParentActivity)
                let parents = rooms.filter { $0.notification != .off && $0.updatedAt >= active }
                    .sorted { ($0.updatedAt, $0.channelId) > ($1.updatedAt, $1.channelId) }
                    .prefix(Self.maxThreadParents).map(\.channelId)
                sync.traceThreads(through: parents[...], since: began.addingTimeInterval(-Self.threadClockTolerance), found: [], isComplete: true)
            }
        }
    }

    private func traceThreads(through parents: ArraySlice<String>, since: Date, found: Set<String>, isComplete: Bool) {
        guard let parent = parents.first, let roomScope = roomRequestScope else {
            // An unanswered request leaves the gap to the next room list.
            if isComplete { threadGapBeganAt = nil }
            guard !found.isEmpty, let tenantHost else { return }
            logger?.log("read-sync", "threadsTraced", fields: ["count": .number(found.count)])
            onThreadCandidates?(found.sorted(), tenantHost)
            return
        }
        let connection = connection
        fetcher.fetchRecentChannelLogs(channelId: parent, limit: Self.maxLogs, roomScope: roomScope) { [weak self] page in
            self?.onQueue(for: connection) { sync in
                let threads = (page?.entries ?? []).compactMap { entry in
                    entry.threadUpdatedAt.map { $0 >= since } == true ? entry.threadChannelId : nil
                }
                sync.traceThreads(through: parents.dropFirst(), since: since, found: found.union(threads), isComplete: isComplete && page != nil)
            }
        }
    }

    private func fetch(
        _ id: String?,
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
                let opponents = Set((rooms ?? []).compactMap(\.opponentId))
                guard !opponents.isEmpty else { return completion(sync, rooms, [:]) }
                sync.fetcher.resolveMemberNames(memberIds: opponents, roomScope: roomScope) { [weak sync] names in
                    sync?.onQueue(for: connection) { completion($0, rooms, names) }
                }
            }
        }
    }

    private static func serverRoom(_ room: DoorayRoomSummary, names: [String: String], atLeast known: Int64?) -> ServerRoom {
        // `seq` also counts entries that never become unread, so a read room can still trail it.
        let through = [room.readSeq, known, room.unreadCount == 0 ? room.seq : nil].compactMap(\.self).max()
        return ServerRoom(
            title: room.kind == .direct ? room.opponentId.flatMap { names[$0] } : room.title, updatedAt: room.updatedAt,
            receipt: RoomReadReceipt(channelId: room.channelId, through: through)
        )
    }
}
