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

/// Supplies the room IDs and reads that Messenger 4.1.1 stopped writing to its log.
///
/// Each socket connection loads the room list, which also covers reads missed while disconnected.
/// Activity from an unlisted room prompts a refresh before titles can identify deliveries again.
/// After that, a read event only prompts a lookup: it cannot show whether a newer message is still unread.
///
/// For a title-only delivery, verify the message in one room's log rather than trusting the directory title.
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
    private static let maxUnidentified = 40
    private static let maxIdentifyAttempts = 3
    // One timed retry follows a transient failure. Later attempts wait for a read or a reconnect.
    private static let identifyRetryDelay: TimeInterval = 5
    // Beyond this, the title is too common for a few log requests to settle.
    private static let maxCandidates = 5
    private static let arrivalLogs = 20
    private static let maxRoomsCheckedForChanges = 30
    // A delivery and the server's record of it are stamped by different clocks.
    private static let matchWindow: TimeInterval = 5
    // Long enough for a notification to be read from the system store after its message arrived.
    private static let messageRetention: TimeInterval = 30
    private static let maxRecentMessageWindows = 256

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

        func isSender(of entry: DoorayChannelLogEntry) -> Bool {
            // The member ID is the proof. A name on the row can only contradict it.
            entry.channelId == room && entry.seq > 0 && !entry.isBotMessage && !entry.hasUnverifiedMemberSender
                && entry.senderId == member && entry.senderName.map { ChannelTitleMatcher.normalize($0) == name } != false
        }
    }

    private final class Resolution: Sendable {}

    private struct Unidentified {
        let delivery: DoorayNotification
        let accountGeneration: UInt64
        var rooms: Set<String> = []
        var messageRooms: Set<String> = []
        var observedSequences: [String: Int64] = [:]
        var hasIncompleteMessageHistory = false
        var hasCompleteMessageWindow = false
        var attempts = 0
        // Direct rooms the title may name, by room ID. Namesakes are told apart by their member IDs.
        var directOpponents: [String: DirectOpponent] = [:]
        // The delivery as a DM: whatever precedes a colon is part of the message there.
        var directDelivery: DoorayNotification?
        var isDue = true
        var retryAt: Date?
        var recordedReason: String?
        var awaitsReconnection = false
        var queuedResolution: Resolution?

        mutating func recordMessage(in room: String, during window: ClosedRange<Date>, seq: Int64?) -> Bool {
            // Retain one extra room to distinguish an oversized set from one we can check.
            guard messageRooms.count <= RoomReadSynchronizer.maxCandidates,
                  window.contains(delivery.deliveredDate) else { return false }
            let newRoom = messageRooms.insert(room).inserted
            guard let seq, seq > (observedSequences[room] ?? 0) else { return newRoom }
            observedSequences[room] = seq
            return true
        }

        func logsAreCaughtUp(_ sequences: [String: Int64]) -> Bool {
            rooms.allSatisfy { room in
                guard let observed = observedSequences[room] else { return true }
                return (sequences[room] ?? 0) >= observed
            }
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
    private let candidates: @Sendable (_ title: String, _ tenantHost: String?) -> Set<String>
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
    // When the current titles were requested. A message delivered earlier was announced under one of them.
    private var titlesConfirmedAt: Date?
    private var canIdentifyByTitle: Bool { hasCompleteTitles && directoryWatcher?.hasUsableTitleDirectory != false }
    private var membershipRetriedThrough: UInt64 = 0
    private var pendingPublications = 0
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
    // A room with a title delivers under it, so it is never the source of a title that no room has.
    private var titledRooms: [String: String] = [:]
    // Kept across reconnects of the same account when a later request fails.
    private var notificationAccount: MessengerNotificationRule.Account?
    private var smallDirectory: Set<String>?
    private var directOpponents: [String: DirectOpponent]?
    private var observingMessagesSince: Date?
    private var identificationClockGeneration: UInt64?
    private var verifiesAccountOwnedTitles: Bool { directoryWatcher?.ownsTitleMappingCache == true }

    // Previous positions and failures select work only. Every receipt comes from the current connection.
    private var directoryHost: String?
    private var directoryGeneration: UInt64?
    private var directoryReadPositions = RoomReadEvidence<Int64>()
    private var failedReads: [String: ReadFailure] = [:]
    private var readFailureRevision: UInt64 = 0

    // Deliveries and recent socket evidence outlive connections only within the same confirmed account.
    private var unidentified: [Unidentified] = []
    private var isIdentifying = false
    private var deferredIdentification: ((RoomReadSynchronizer) -> Void)?
    // One wake for the earliest matching window that still needs to close.
    private var identifyWake: (at: Date, token: any SchedulerToken)?
    private var recentMessageWindows: [(room: String, window: ClosedRange<Date>, seq: Int64?)] = []
    private var incompleteMessageHistoryThrough: Date?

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
        candidates: @escaping @Sendable (_ title: String, _ tenantHost: String?) -> Set<String> = { _, _ in [] },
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
        self.candidates = candidates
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

    public func resolve(_ delivery: DoorayNotification) {
        guard let generation = delivery.roomReadAccountGeneration,
              accountGenerationProvider(delivery.tenantHost) == generation else { return }
        let received = directoryWatcher?.sampleRoomIdentificationClock()
        queue.async { [weak self] in
            guard let self, self.accountGenerationProvider(delivery.tenantHost) == generation,
                  delivery.recId > 0, !delivery.isTest, !delivery.hasUnverifiedTenantOrigin, delivery.thread == nil,
                  delivery.channelId == nil || delivery.channelIdInferredFromTitle,
                  !delivery.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            let now = self.synchronizeIdentificationClock()?.date ?? self.clock.now()
            guard received?.generation == self.identificationClockGeneration else { return }
            if let received, let boundary = received.generationBeganAt {
                // A delayed record dated outside the current wall-clock era cannot
                // establish which server message it refers to.
                guard (boundary...received.date).contains(delivery.deliveredDate) else { return }
            }
            if self.verifiesAccountOwnedTitles, let sender = delivery.sender,
               ChannelTitleMatcher.normalize(sender).isEmpty { return }
            self.pairing?.recordUnpaired(delivery)
            self.retainDeliveries(tenantHost: delivery.tenantHost, accountGeneration: generation)
            guard !self.unidentified.contains(where: { $0.delivery.hasSameLocalDelivery(as: delivery) }) else { return }
            if self.unidentified.count >= Self.maxUnidentified { self.unidentified.removeFirst() }
            var sample = delivery
            if sample.channelIdInferredFromTitle {
                sample.channelId = nil
                sample.channelIdInferredFromTitle = false
            }
            sample.attachment = nil
            var item = Unidentified(delivery: sample, accountGeneration: generation)
            if sample.tenantHost == self.directoryHost, generation == self.directoryGeneration {
                self.pruneMessageWindows(at: now)
                if let incompleteThrough = self.incompleteMessageHistoryThrough, sample.deliveredDate <= incompleteThrough {
                    item.hasIncompleteMessageHistory = true
                } else {
                    for message in self.recentMessageWindows
                    where self.verifiesAccountOwnedTitles || self.titledRooms[message.room] == nil {
                        _ = item.recordMessage(in: message.room, during: message.window, seq: message.seq)
                    }
                }
            }
            self.unidentified.append(item)
            self.identifyNext()
        }
    }

    public func handle(_ signal: RoomSyncSignal, tenantHost: String?, connectedAccountGeneration: UInt64? = nil) {
        switch signal {
        case .message(let id, let seq):
            let (connection, receivedAt, generation) = connectionLock.withLock { socketTimestamp() }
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
                self.synchronizeIdentificationClock()
                guard generation == self.identificationClockGeneration else { return }
                self.recordMessage(in: id, seq: seq, at: receivedAt)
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
            let (connection, receivedAt, generation) = connectionLock.withLock {
                latestConnection &+= 1
                logger?.log(ReadSyncReadiness.server.record(false))
                return socketTimestamp()
            }
            queue.async { [weak self] in
                guard let self else { return }
                if case .disconnected = signal {
                    self.reset(connection: connection, at: receivedAt, clockGeneration: generation,
                               tenantHost: nil, accountGeneration: nil)
                    return
                }
                self.reset(connection: connection, at: receivedAt, clockGeneration: generation,
                           tenantHost: tenantHost, accountGeneration: connectedAccountGeneration)
                guard let connectedAccountGeneration, self.isCurrentConnection else { return }
                self.retainDeliveries(tenantHost: tenantHost, accountGeneration: connectedAccountGeneration)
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

    // Called with connectionLock held so the date and generation belong to this signal.
    private func socketTimestamp() -> (connection: UInt64, date: Date, generation: UInt64?) {
        let sample = directoryWatcher?.sampleRoomIdentificationClock()
        return (latestConnection, sample?.date ?? clock.now(), sample?.generation)
    }

    private func recordMessage(in id: String, seq: Int64?, at receivedAt: Date) {
        // Signals from the watcher are queued in receive order. Invalidation already
        // prevents publication, but evidence queued before the boundary still belongs
        // to the closing connection and must be counted before reset certifies it.
        guard let accountGeneration, accountGenerationProvider(tenantHost) == accountGeneration,
              verifiesAccountOwnedTitles || pendingPublications > 0 || titledRooms[id] == nil else { return }
        let window = receivedAt.addingTimeInterval(-Self.matchWindow)...receivedAt.addingTimeInterval(Self.matchWindow)
        retainMessageWindow(window, for: id, seq: seq, receivedAt: receivedAt)
        var evidenceChanged = false
        for index in unidentified.indices
        where unidentified[index].delivery.tenantHost == tenantHost && unidentified[index].accountGeneration == accountGeneration {
            if unidentified[index].recordMessage(in: id, during: window, seq: seq) {
                unidentified[index].isDue = true
                evidenceChanged = true
            }
        }
        if evidenceChanged { identifyNext() }
    }

    private func pruneMessageWindows(at now: Date) {
        let expiry = now.addingTimeInterval(Self.matchWindow - Self.messageRetention)
        var incompleteThrough = incompleteMessageHistoryThrough
        recentMessageWindows.removeAll { message in
            let end = message.window.upperBound
            guard end < expiry else { return false }
            incompleteThrough = max(incompleteThrough ?? end, end)
            return true
        }
        incompleteMessageHistoryThrough = incompleteThrough
    }

    private func retainMessageWindow(_ window: ClosedRange<Date>, for room: String, seq: Int64?, receivedAt: Date) {
        pruneMessageWindows(at: receivedAt)

        // Activity without sequences can share overlapping windows. Sequence evidence can
        // share only an identical window, or it would apply outside its message's time range.
        if let index = recentMessageWindows.lastIndex(where: {
            $0.room == room && ($0.window == window || ($0.seq == nil && seq == nil && $0.window.overlaps(window)))
        }) {
            let existing = recentMessageWindows[index].window
            recentMessageWindows[index].window = min(existing.lowerBound, window.lowerBound)...max(existing.upperBound, window.upperBound)
            if let seq, seq > (recentMessageWindows[index].seq ?? 0) { recentMessageWindows[index].seq = seq }
        } else if recentMessageWindows.count < Self.maxRecentMessageWindows {
            recentMessageWindows.append((room, window, seq))
        } else if let oldest = recentMessageWindows.indices.min(by: {
            recentMessageWindows[$0].window.upperBound < recentMessageWindows[$1].window.upperBound
        }) {
            let oldestEnd = recentMessageWindows[oldest].window.upperBound
            if oldestEnd <= window.upperBound { recentMessageWindows[oldest] = (room, window, seq) }
            let discardedEnd = min(oldestEnd, window.upperBound)
            // A delivery reaching back into discarded history might be missing a candidate.
            incompleteMessageHistoryThrough = max(incompleteMessageHistoryThrough ?? discardedEnd, discardedEnd)
        }
    }

    func flushForTesting() {
        // Recovery can include detail, names, logs, and publication for each room.
        for _ in 0..<(16 + 4 * Self.directoryCutoffBatchSize) { queue.sync {} }
    }

    private func retainDeliveries(tenantHost: String?, accountGeneration: UInt64) {
        unidentified.removeAll { $0.accountGeneration != accountGeneration || $0.delivery.tenantHost != tenantHost }
    }

    @discardableResult
    private func synchronizeIdentificationClock() -> ReadClock.Sample? {
        guard let sample = directoryWatcher?.sampleRoomIdentificationClock() else { return nil }
        if sample.generation != identificationClockGeneration {
            if let boundary = sample.generationBeganAt {
                observingMessagesSince = accountGeneration == nil ? nil : boundary
                resetIdentification()
                titlesConfirmedAt = nil
                // Pending deliveries refer to the old dates, even when a
                // correction makes the old and new wall-time ranges overlap.
                unidentified.removeAll()
            }
            identificationClockGeneration = sample.generation
        }
        return sample
    }

    private func resetIdentification(retainingMessageHistory: Bool = false) {
        isIdentifying = false
        deferredIdentification = nil
        identifyWake?.token.cancel()
        identifyWake = nil
        if !retainingMessageHistory {
            recentMessageWindows.removeAll()
            incompleteMessageHistoryThrough = nil
        }
    }

    private func reset(
        connection: UInt64, at receivedAt: Date, clockGeneration: UInt64?, tenantHost: String?, accountGeneration: UInt64?
    ) {
        let sample = synchronizeIdentificationClock()
        let sameClock = clockGeneration == identificationClockGeneration
        // Keep the observed sequence floor, not proof of continuous coverage
        // across a disconnect. Do not reuse any previous connection's log result.
        let retainingMessageHistory = sameClock && verifiesAccountOwnedTitles && directoryGeneration != nil
            && (accountGeneration == nil || (tenantHost == directoryHost && accountGeneration == directoryGeneration))
        if retainingMessageHistory { pruneMessageWindows(at: receivedAt) }
        if sameClock, let previousAccount = self.accountGeneration {
            for index in unidentified.indices
            where unidentified[index].delivery.tenantHost == self.tenantHost && unidentified[index].accountGeneration == previousAccount {
                let item = unidentified[index]
                let date = item.delivery.deliveredDate
                if receivedAt > date.addingTimeInterval(Self.matchWindow), observesStart(ofWindowAt: date),
                   !item.hasIncompleteMessageHistory {
                    unidentified[index].hasCompleteMessageWindow = true
                }
            }
        }
        observingMessagesSince = accountGeneration == nil ? nil : sameClock ? receivedAt : sample?.generationBeganAt
        smallDirectory = nil
        directOpponents = nil
        self.connection = connection
        logConnectionID = accountGeneration.map { _ in UUID() }
        self.accountGeneration = accountGeneration
        self.tenantHost = tenantHost
        needsChangeCheck = accountGeneration != nil
        isLoadingDirectory = false
        hasDirectory = false
        hasCompleteTitles = false
        titlesConfirmedAt = nil
        membershipRetriedThrough = 0
        pendingPublications = 0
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
        resetIdentification(retainingMessageHistory: retainingMessageHistory)
        for index in unidentified.indices {
            // Keep the delivery and bounded evidence, not the previous connection's log result.
            unidentified[index].queuedResolution = nil
            unidentified[index].isDue = true
            unidentified[index].awaitsReconnection = false
        }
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
                sync.identifyNext()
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
                sync.titlesConfirmedAt = sync.hasCompleteTitles && publication == .accepted ? requestedAt : nil
                sync.scheduleMembershipRecheck()
                if sync.hasCompleteTitles {
                    sync.titledRooms = served.reduce(into: [:]) { $0[$1.receipt.channelId] = $1.trimmedTitle }
                    sync.smallDirectory = served.count <= Self.maxCandidates
                        ? Set(served.lazy.map(\.receipt.channelId)) : nil
                    if sync.verifiesAccountOwnedTitles {
                        sync.directOpponents = Self.directDirectory(rooms, names: names)
                    }
                } else {
                    sync.titledRooms.removeAll()
                    sync.smallDirectory = nil
                    sync.directOpponents = nil
                    sync.scheduleDirectoryReload(for: .recovery)
                }
                sync.updateNotificationSettings(from: rooms)
                sync.logger?.log("read-sync", "directoryLoaded", fields: titleCounts)
                for index in sync.unidentified.indices { sync.unidentified[index].isDue = true }
                sync.lookUpNextRead()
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
        pendingPublications += 1
        let connection = connection
        let tenantHost = tenantHost
        apply(rooms, update, tenantHost, accountGeneration, clockGeneration, { [weak self] in
            guard let self, self.isLatestConnection(connection) else { return false }
            return self.accountGenerationProvider(tenantHost) == accountGeneration && self.isLatestConnection(connection)
        }) { [weak self] publication in
            self?.onQueue(for: connection) { sync in
                sync.pendingPublications -= 1
                completion(sync, publication)
                guard sync.pendingPublications == 0 else { return }
                if let resume = sync.deferredIdentification {
                    sync.deferredIdentification = nil
                    resume(sync)
                } else {
                    sync.identifyNext()
                }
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
        identifyNext()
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
                let title = room.trimmedTitle
                sync.titledRooms[id] = title
                for index in sync.unidentified.indices {
                    let item = sync.unidentified[index]
                    if item.rooms.contains(id) || item.delivery.title.trimmingCharacters(in: .whitespacesAndNewlines) == title {
                        sync.unidentified[index].isDue = true
                    }
                }
            }
        }
    }

    // One round at a time, so that deliveries arriving together share one request per room.
    private func identifyNext() {
        let sample = synchronizeIdentificationClock()
        guard canIdentifyByTitle, !isLoadingDirectory, pendingPublications == 0, !isIdentifying,
              isCurrentConnection, let accountGeneration else { return }
        retainDeliveries(tenantHost: tenantHost, accountGeneration: accountGeneration)
        unidentified.removeAll { $0.queuedResolution == nil && $0.attempts >= Self.maxIdentifyAttempts }
        var due: [UUID: Set<String>] = [:]
        var threadLookups: [(id: UUID, parents: [String])] = []
        var wakeAt: Date?
        var isRetry = false
        let now = sample?.date ?? clock.now()
        for index in unidentified.indices
        where !unidentified[index].awaitsReconnection && unidentified[index].queuedResolution == nil {
            if !unidentified[index].isDue {
                guard let retryAt = unidentified[index].retryAt else { continue }
                if now < retryAt {
                    wakeAt = min(wakeAt ?? retryAt, retryAt)
                    continue
                }
            }
            unidentified[index].retryAt = nil
            let opponents = directOpponents(forTitle: unidentified[index].delivery.title)
            unidentified[index].directOpponents = opponents
            if !opponents.isEmpty, unidentified[index].delivery.sender != nil, unidentified[index].directDelivery == nil {
                unidentified[index].directDelivery = Self.withoutSender(unidentified[index].delivery)
            }
            let item = unidentified[index]
            let titled = titleCandidates(for: item)
            if opponents.isEmpty, titled.isEmpty {
                let parents = threadParents(of: item.delivery)
                if !parents.isEmpty {
                    let closesAt = item.delivery.deliveredDate.addingTimeInterval(Self.matchWindow)
                    if now <= closesAt {
                        wakeAt = min(wakeAt ?? closesAt, closesAt)
                    } else {
                        unidentified[index].isDue = false
                        unidentified[index].attempts += 1
                        threadLookups.append((item.delivery.id, parents))
                    }
                    continue
                }
                if requiresDirectOpponent(for: item.delivery) {
                    postponeIdentification(at: index, reason: "noDirectRoom")
                    continue
                }
            }
            let (rooms, closesAt) = candidateRooms(for: item, titled: titled)
            // Activity can still arrive until the matching window closes.
            if rooms.count <= Self.maxCandidates, let closesAt, now <= closesAt {
                wakeAt = min(wakeAt ?? closesAt, closesAt)
                continue
            }
            guard !rooms.isEmpty, rooms.count <= Self.maxCandidates else {
                postponeIdentification(at: index, reason: rooms.isEmpty ? "noCandidate" : "tooManyCandidates", candidates: rooms.count)
                continue
            }
            unidentified[index].isDue = false
            unidentified[index].rooms = rooms
            unidentified[index].attempts += 1
            isRetry = isRetry || unidentified[index].attempts > 1
                || now.timeIntervalSince(item.delivery.deliveredDate) > Self.messageRetention
            due[item.delivery.id] = rooms
        }
        scheduleIdentification(at: wakeAt, now: now)
        for lookup in threadLookups { traceThread(of: lookup.id, through: lookup.parents) }
        guard !due.isEmpty else { return }
        let round = due
        let generation = identificationClockGeneration
        isIdentifying = true
        // A retry or a reconnect may come long after the message, so it looks further back.
        fetchLogs(
            of: round.values.reduce(into: Set<String>()) { $0.formUnion($1) }.sorted(),
            limit: isRetry ? Int(Self.maxLogs) : Self.arrivalLogs, into: [:], clockGeneration: generation
        ) { sync, pages in
            sync.resolveSenders(in: pages, clockGeneration: generation) { sync, names in
                sync.finishIdentifying(round, pages: pages, names: names, clockGeneration: generation)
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

    // Messenger no longer records the threads it notified about, and the socket reports only
    // those that change while connected. The parent room's log still links each root message to its thread.
    // Those links only select candidates: the thread watcher verifies the reply and its read position.
    private func traceThread(of id: UUID, through parents: [String], limit: Int = Int(maxLogs)) {
        let generation = identificationClockGeneration
        fetchLogs(of: parents, limit: limit, into: [:], clockGeneration: generation) { sync, pages in
            guard let index = sync.unidentified.firstIndex(where: { $0.delivery.id == id }) else { return }
            let item = sync.unidentified[index]
            let earliest = item.delivery.deliveredDate.addingTimeInterval(-Self.matchWindow)
            let threads = Set(pages.values.lazy.flatMap(\.entries).compactMap { entry in
                entry.threadUpdatedAt.map { $0 >= earliest } == true ? entry.threadChannelId : nil
            })
            if !threads.isEmpty, let host = sync.tenantHost {
                sync.unidentified.remove(at: index)
                sync.logger?.log("read-sync", "threadsTraced", fields: ["count": .number(threads.count)])
                sync.onThreadCandidates?(threads.sorted(), host)
                return
            }
            let failed = pages.count < parents.count
            if !failed, limit < Self.maxThreadTraceLogs, pages.values.contains(where: \.hasPrev) {
                sync.traceThread(of: id, through: parents, limit: Self.maxThreadTraceLogs)
                return
            }
            sync.postponeIdentification(at: index, reason: failed ? "fetchFailed" : "noThread", candidates: parents.count)
            if failed, item.attempts == 1 {
                sync.unidentified[index].retryAt = sync.clock.now().addingTimeInterval(Self.identifyRetryDelay)
                sync.identifyNext()
            }
        }
    }

    // Recorded only when the reason changes: every directory reload reconsiders the same deliveries.
    private func postponeIdentification(at index: Int, reason: String, candidates: Int = 0) {
        unidentified[index].isDue = false
        guard unidentified[index].recordedReason != reason else { return }
        unidentified[index].recordedReason = reason
        logger?.log("read-sync", "roomUnidentified", fields: [
            "reason": .code(reason), "candidates": .number(candidates), "attempt": .number(unidentified[index].attempts),
        ])
    }

    private static func withoutSender(_ delivery: DoorayNotification) -> DoorayNotification {
        var direct = NotificationClassifier.makeNotification(
            id: delivery.id, recId: delivery.recId, title: delivery.title, subtitle: delivery.subtitle, body: delivery.body,
            deliveredDate: delivery.deliveredDate, isTest: false, rule: MentionRule(), inferSenderFromBody: false
        )
        direct.tenantHost = delivery.tenantHost
        direct.roomReadAccountGeneration = delivery.roomReadAccountGeneration
        direct.tenantDiscriminator = delivery.tenantDiscriminator
        return direct
    }

    private func resolveSenders(
        in pages: [String: DoorayChannelLogsPage], clockGeneration: UInt64?,
        completion: @escaping @Sendable (RoomReadSynchronizer, [String: String]) -> Void
    ) {
        // Only rows that could match a delivery need a name.
        let dates = unidentified.lazy.filter { pages.keys.contains(where: $0.rooms.contains) }.map(\.delivery.deliveredDate)
        var ids: Set<String> = []
        for entry in pages.values.lazy.flatMap(\.entries) {
            guard let id = entry.unnamedSenderId, !ids.contains(id),
                  dates.contains(where: { abs(entry.sentAt.timeIntervalSince($0)) <= Self.matchWindow }) else { continue }
            ids.insert(id)
        }
        guard !ids.isEmpty, let roomScope = roomRequestScope else { return completion(self, [:]) }
        let connection = connection
        fetcher.resolveMemberNames(memberIds: ids, roomScope: roomScope) { [weak self] names in
            self?.onQueue(for: connection) { sync in
                sync.synchronizeIdentificationClock()
                guard clockGeneration == sync.identificationClockGeneration else { return }
                completion(sync, names)
            }
        }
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

    private func requiresDirectOpponent(for delivery: DoorayNotification) -> Bool {
        verifiesAccountOwnedTitles && delivery.sender == nil
    }

    private func directOpponents(forTitle title: String) -> [String: DirectOpponent] {
        guard let directOpponents else { return [:] }
        let name = ChannelTitleMatcher.normalize(title)
        return directOpponents.filter {
            $0.value.name == name && $0.value.member != "0" && DoorayDeepLinkResolver.isStrictAsciiDigits($0.value.member)
        }
    }

    private func titleCandidates(for item: Unidentified) -> Set<String> {
        directoryWatcher?.candidateChannelIds(forTitle: item.delivery.title, tenantHost: tenantHost)
            ?? candidates(item.delivery.title, tenantHost)
    }

    /// Without socket evidence for the whole window, the title together with a matching body, sender and time names the room.
    private func reliesOnTitle(_ item: Unidentified) -> Bool {
        guard verifiesAccountOwnedTitles, smallDirectory == nil || item.hasIncompleteMessageHistory else { return false }
        return item.hasIncompleteMessageHistory || item.messageRooms.isEmpty || item.messageRooms.count > Self.maxCandidates
            || !(item.hasCompleteMessageWindow || observesStart(ofWindowAt: item.delivery.deliveredDate))
    }

    private func observesStart(ofWindowAt date: Date) -> Bool {
        guard let observingMessagesSince else { return false }
        let start = date.addingTimeInterval(-Self.matchWindow)
        return verifiesAccountOwnedTitles ? observingMessagesSince <= start : observingMessagesSince < start
    }

    private func candidateRooms(for item: Unidentified, titled titleCandidates: Set<String>) -> (Set<String>, Date?) {
        let titled = titleCandidates.union(item.directOpponents.keys)
        if !verifiesAccountOwnedTitles, !titled.isEmpty { return (titled, nil) }
        let date = item.delivery.deliveredDate
        let closesAt = date.addingTimeInterval(Self.matchWindow)
        if reliesOnTitle(item) {
            // Rooms seen before the gap still compete, as long as all of them can be checked.
            let rooms = titled.union(item.messageRooms)
            return (titled.isEmpty || rooms.count > Self.maxCandidates ? titled : rooms, closesAt)
        }
        guard !item.hasIncompleteMessageHistory else { return ([], nil) }
        // For a small verified directory we can inspect every room, including at startup
        // when there is not yet a full socket window. Otherwise activity narrows the search.
        if verifiesAccountOwnedTitles, let smallDirectory {
            return (smallDirectory.union(titled).union(item.messageRooms), closesAt)
        }
        guard !item.messageRooms.isEmpty, item.hasCompleteMessageWindow || observesStart(ofWindowAt: date) else {
            return ([], nil)
        }
        if verifiesAccountOwnedTitles { return (titled.union(item.messageRooms), closesAt) }
        // Once full, the retained set cannot prove completeness even if a room now has a title.
        let rooms = item.messageRooms.count > Self.maxCandidates ? item.messageRooms : item.messageRooms.subtracting(titledRooms.keys)
        return (rooms, closesAt)
    }

    private func scheduleIdentification(at: Date?, now: Date) {
        guard identifyWake?.at != at else { return }
        identifyWake?.token.cancel()
        identifyWake = nil
        guard let at else { return }
        let connection = connection
        let generation = identificationClockGeneration
        // Include socket events stamped at the end of the matching window.
        identifyWake = (at, scheduler.scheduleOnce(after: at.timeIntervalSince(now) + 0.001) { [weak self] in
            self?.onQueue(for: connection) { sync in
                sync.synchronizeIdentificationClock()
                guard generation == sync.identificationClockGeneration, sync.identifyWake?.at == at else { return }
                sync.identifyWake = nil
                sync.identifyNext()
            }
        })
    }

    private func fetchLogs(
        of rooms: [String], limit: Int, into pages: [String: DoorayChannelLogsPage], clockGeneration: UInt64?,
        completion: @escaping @Sendable (RoomReadSynchronizer, [String: DoorayChannelLogsPage]) -> Void
    ) {
        guard canIdentifyByTitle, let room = rooms.first, let roomScope = roomRequestScope else { return completion(self, pages) }
        let connection = connection
        fetcher.fetchRecentChannelLogs(channelId: room, limit: limit, roomScope: roomScope) { [weak self] page in
            self?.onQueue(for: connection) { sync in
                sync.synchronizeIdentificationClock()
                guard clockGeneration == sync.identificationClockGeneration else { return }
                var pages = pages
                pages[room] = page
                sync.fetchLogs(of: Array(rooms.dropFirst()), limit: limit, into: pages,
                               clockGeneration: clockGeneration, completion: completion)
            }
        }
    }

    private func finishIdentifying(
        _ round: [UUID: Set<String>], pages: [String: DoorayChannelLogsPage], names: [String: String], clockGeneration: UInt64?
    ) {
        synchronizeIdentificationClock()
        guard clockGeneration == identificationClockGeneration else { return }
        guard pendingPublications == 0 else {
            deferredIdentification = { $0.finishIdentifying(round, pages: pages, names: names, clockGeneration: clockGeneration) }
            return
        }
        guard isCurrentConnection, canIdentifyByTitle else { isIdentifying = false; return }
        let connection = connection
        let pageSequences = pages.reduce(into: [String: Int64]()) { sequences, result in
            let (room, page) = result
            var latest: Int64 = 0
            for entry in page.entries where entry.channelId == room && entry.seq > latest { latest = entry.seq }
            if latest > 0 { sequences[room] = latest }
        }
        let handler = onResolved
        var remaining: [Unidentified] = []
        var needsFreshTitles = false
        for var item in unidentified {
            guard let rooms = round[item.delivery.id] else {
                remaining.append(item)
                continue
            }
            // A newly published mapping can change the candidate set while logs are being fetched.
            // Never decide using only the old set; another bounded round can check the new one.
            let titled = titleCandidates(for: item)
            if !canIdentifyByTitle || !candidatesStillMatch(item, titled: titled) {
                if item.attempts < Self.maxIdentifyAttempts {
                    item.isDue = true
                    remaining.append(item)
                }
                continue
            }
            var matches: [(message: DoorayNotification, isBot: Bool)] = []
            var ambiguousUpload = false
            var unprovenOpponent = false
            for room in rooms {
                guard let page = pages[room] else { continue }
                let opponent = item.directOpponents[room]
                var newest: DoorayNotification?
                var newestIsBot = false
                for entry in page.entries {
                    let isOpponent = opponent?.isSender(of: entry) == true
                    let delivery = isOpponent ? item.directDelivery ?? item.delivery : item.delivery
                    guard var message = Self.message(entry, in: room, matching: delivery, names: names) else { continue }
                    // A senderless DM came from the opponent, so another row in that room is not its source.
                    // In other rooms every body/time match competes, including one from an unknown sender.
                    if opponent != nil, !isOpponent, delivery.sender == nil {
                        unprovenOpponent = true
                        continue
                    }
                    message.hasVerifiedDirectOpponent = isOpponent
                    if let previous = newest {
                        if previous.channelSeq != message.channelSeq,
                           delivery.isUpload(against: previous) || delivery.isUpload(against: message) {
                            ambiguousUpload = true
                            break
                        }
                        // Repeated text stays until its newest match is read.
                        guard entry.seq > (previous.channelSeq ?? 0) else { continue }
                    }
                    newest = message
                    newestIsBot = entry.isBotMessage
                }
                if ambiguousUpload { break }
                if let newest {
                    matches.append((newest, newestIsBot))
                }
            }
            // The same alert can be posted to several rooms, but its title names the one it was announced for.
            // A rename may not have been reported yet, so only titles loaded after the delivery can tell.
            var awaitsTitles = false
            if verifiesAccountOwnedTitles, !ambiguousUpload, matches.count > 1, rooms.allSatisfy({ pages[$0] != nil }) {
                let named = matches.filter { match in
                    match.message.channelId.map { titled.contains($0) || item.directOpponents[$0] != nil } == true
                }
                if named.count == 1 {
                    if let titlesConfirmedAt, titlesConfirmedAt > item.delivery.deliveredDate {
                        matches = named
                    } else {
                        awaitsTitles = item.attempts < Self.maxIdentifyAttempts
                    }
                }
            }
            // A failed, incomplete, or truncated log could hide a second match.
            let earliestMatch = item.delivery.deliveredDate.addingTimeInterval(-Self.matchWindow)
            let match = matches.first?.message
            let matchIsBot = matches.first?.isBot == true
            let hasSender = match?.sender.map { ChannelTitleMatcher.normalize($0).isEmpty } == false
            let titleNamesRoom = match?.channelId.map { titled == [$0] } == true
            // Only a DM or a service room such as Dooray! News notifies without naming the sender.
            let hasVerifiedSender = match?.hasVerifiedDirectOpponent == true || !verifiesAccountOwnedTitles
                || (item.delivery.sender != nil ? hasSender || titleNamesRoom : matchIsBot && titleNamesRoom)
            let reason: String? = ambiguousUpload ? "ambiguousUpload"
                : rooms.contains(where: { pages[$0] == nil }) ? "fetchFailed"
                : matches.count > 1 ? "sharedBody"
                : rooms.contains(where: { pages[$0]?.hasUndecodableRows == true }) ? "incompleteLogs"
                : rooms.contains(where: { pages[$0].map { !Self.coversMatchWindow($0, startingAt: earliestMatch) } == true }) ? "truncatedLogs"
                : !item.logsAreCaughtUp(pageSequences) ? "laggingLogs"
                : matches.isEmpty ? (unprovenOpponent ? "unverifiedSender" : "noMatch")
                : !hasVerifiedSender ? "unverifiedSender"
                : !hasRequiredRoomActivity(match?.channelId, for: item, titled: titled) ? "unobservedRoom" : nil
            guard isLatestConnection(connection) else {
                remaining.append(item)
                continue
            }
            guard let reason else {
                let message = matches[0].message
                let id = item.delivery.id
                let deliver: @Sendable () -> Void = { [logger] in
                    handler?(message, id)
                    logger?.log("read-sync", "roomIdentified", fields: message.logFields.merging(
                        ["candidates": .number(rooms.count)], uniquingKeysWith: { _, value in value }
                    ))
                }
                if let callbackQueue, handler != nil {
                    let resolution = Resolution()
                    item.queuedResolution = resolution
                    remaining.append(item)
                    callbackQueue.async { [weak self] in
                        guard let self else { return }
                        let observedAccount = self.accountGenerationProvider(message.tenantHost)
                        if self.queue.sync(execute: {
                            self.claimResolution(
                                resolution, in: message.channelId, pageSequences: pageSequences,
                                connection: connection, observedAccount: observedAccount
                            )
                        }) {
                            deliver()
                        }
                    }
                } else if isCurrentConnection,
                          claimCurrentEvidence(for: item, in: message.channelId, pageSequences: pageSequences, connection: connection) {
                    deliver()
                } else {
                    item.isDue = true
                    remaining.append(item)
                }
                continue
            }
            logger?.log("read-sync", "roomUnidentified", fields: [
                "reason": .code(reason), "candidates": .number(rooms.count), "attempt": .number(item.attempts),
            ])
            if awaitsTitles {
                needsFreshTitles = true
                remaining.append(item)
                continue
            }
            // Confirmed competing matches cannot become unique by rereading the logs.
            guard !ambiguousUpload, matches.count <= 1, item.attempts < Self.maxIdentifyAttempts else { continue }
            let isTransient = switch reason {
            case "fetchFailed", "truncatedLogs", "laggingLogs": true
            case "unverifiedSender": !matches.isEmpty && item.delivery.sender != nil
            default: false
            }
            if isTransient, item.attempts == 1 { item.retryAt = clock.now().addingTimeInterval(Self.identifyRetryDelay) }
            remaining.append(item)
        }
        unidentified = remaining
        isIdentifying = false
        if needsFreshTitles {
            directoryReloadDue = true
            lookUpNextRead()
        }
        identifyNext()
    }

    private func candidatesStillMatch(_ item: Unidentified, titled: Set<String>) -> Bool {
        guard directOpponents(forTitle: item.delivery.title) == item.directOpponents else { return false }
        let (rooms, closesAt) = candidateRooms(for: item, titled: titled)
        return rooms == item.rooms && closesAt.map { clock.now() > $0 } != false
    }

    private func hasRequiredRoomActivity(_ room: String?, for item: Unidentified, titled: Set<String>) -> Bool {
        guard verifiesAccountOwnedTitles, smallDirectory == nil, let room else { return true }
        return reliesOnTitle(item) ? titled.contains(room) || item.directOpponents[room] != nil : item.messageRooms.contains(room)
    }

    private func claimCurrentEvidence(
        for item: Unidentified, in room: String?, pageSequences: [String: Int64], connection: UInt64
    ) -> Bool {
        guard hasCompleteTitles, item.logsAreCaughtUp(pageSequences) else { return false }
        // The room queue owns socket-window and log evidence. The watcher locks title
        // coverage through the connection check, which linearizes the claim.
        func claim(_ titled: Set<String>) -> Bool {
            candidatesStillMatch(item, titled: titled) && hasRequiredRoomActivity(room, for: item, titled: titled)
                && directoryWatcher?.sampleRoomIdentificationClock()?.generation == identificationClockGeneration
                && isLatestConnection(connection)
        }
        if let directoryWatcher {
            return directoryWatcher.claimWithCurrentRoomCandidates(
                forTitle: item.delivery.title, tenantHost: item.delivery.tenantHost,
                accountGeneration: item.accountGeneration, claim: claim
            )
        }
        return claim(titleCandidates(for: item))
    }

    private func claimResolution(
        _ resolution: Resolution, in room: String?, pageSequences: [String: Int64],
        connection: UInt64, observedAccount: UInt64?
    ) -> Bool {
        synchronizeIdentificationClock()
        guard self.connection == connection, isLatestConnection(connection),
              let index = unidentified.firstIndex(where: { $0.queuedResolution === resolution }) else {
            return false
        }
        let item = unidentified[index]
        let confirmedAccount = observedAccount == item.accountGeneration
            ? accountGenerationProvider(item.delivery.tenantHost) : observedAccount
        guard confirmedAccount == item.accountGeneration else {
            if confirmedAccount == nil, item.attempts < Self.maxIdentifyAttempts {
                // An unconfirmed session doesn't establish an account switch. Retire the proof
                // and wait for a confirmed connection before looking up the original delivery.
                unidentified[index].queuedResolution = nil
                unidentified[index].awaitsReconnection = true
            } else {
                unidentified.remove(at: index)
            }
            return false
        }
        if tenantHost == item.delivery.tenantHost, accountGeneration == item.accountGeneration,
           !isLoadingDirectory, pendingPublications == 0,
           claimCurrentEvidence(for: item, in: room, pageSequences: pageSequences, connection: connection) {
            unidentified.remove(at: index)
            return true
        }
        // Keep the original delivery and its socket evidence for the next bounded round.
        unidentified[index].queuedResolution = nil
        unidentified[index].isDue = true
        identifyNext()
        return false
    }

    private static func coversMatchWindow(_ page: DoorayChannelLogsPage, startingAt lowerBound: Date) -> Bool {
        guard page.hasPrev else { return true }
        // Omitted entries can still share the timestamp of the oldest entry on the page.
        guard let oldest = page.entries.min(by: { $0.seq < $1.seq }) else { return false }
        return oldest.sentAt < lowerBound
    }

    private static func message(
        _ entry: DoorayChannelLogEntry, in room: String, matching delivery: DoorayNotification, names: [String: String]
    ) -> DoorayNotification? {
        guard entry.channelId == room,
              abs(entry.sentAt.timeIntervalSince(delivery.deliveredDate)) <= matchWindow else { return nil }
        func candidate(_ body: String, originalBody: String?) -> DoorayNotification? {
            var message = NotificationClassifier.makeNotification(
                recId: 0, title: delivery.title, subtitle: nil, body: body, deliveredDate: entry.sentAt, isTest: false,
                channelId: room, rule: MentionRule(), explicitSender: entry.senderName(resolving: names), inferSenderFromBody: false,
                channelLogId: entry.channelLogId, channelSeq: entry.seq, originalBody: originalBody
            )
            // The delivery is already classified. Only its room is new.
            message.priority = delivery.priority
            message.tenantHost = delivery.tenantHost
            message.roomReadAccountGeneration = delivery.roomReadAccountGeneration
            message.tenantDiscriminator = delivery.tenantDiscriminator
            message.isCaptionedPhoto = entry.isImageFile && body == entry.text
            return delivery.matchesDelivery(of: message, within: matchWindow) ? message : nil
        }
        return candidate(entry.displayText, originalBody: entry.rawText)
            ?? entry.translations.lazy.compactMap { candidate($0, originalBody: nil) }.first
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
