import DoorayBoardCore
import Foundation

public enum RoomSyncSignal: Equatable, Sendable {
    case connected
    case disconnected
    case read(channelId: String, through: Int64)
    /// A room received a message.
    case message(channelId: String)
}

public struct DoorayRoomSummary: Equatable, Sendable {
    public let channelId: String
    public let isDirect: Bool
    public let title: String?
    public let opponentId: String?
    public let seq: Int64
    public let readSeq: Int64
    public let unreadCount: Int64
    public let updatedAt: Date

    public init(
        channelId: String, isDirect: Bool = false, title: String? = nil, opponentId: String? = nil,
        seq: Int64, readSeq: Int64, unreadCount: Int64, updatedAt: Date
    ) {
        self.channelId = channelId
        self.isDirect = isDirect
        self.title = title
        self.opponentId = opponentId
        self.seq = seq
        self.readSeq = readSeq
        self.unreadCount = unreadCount
        self.updatedAt = updatedAt
    }

    private struct Payload: Decodable {
        struct Result: Decodable {
            let contents: [Row]?
            let content: Row?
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
        }

        let result: Result
    }

    static func decode(_ data: Data) -> [DoorayRoomSummary]? {
        guard let result = try? JSONDecoder().decode(Payload.self, from: data).result,
              let rows = result.contents ?? result.content.map({ [$0] }) else { return nil }
        return rows.compactMap { row in
            guard row.type != "thread", DoorayDeepLinkResolver.isStrictAsciiDigits(row.channelId) else { return nil }
            let isDirect = row.type == "direct"
            return DoorayRoomSummary(
                channelId: row.channelId, isDirect: isDirect, title: row.title?.isEmpty == false ? row.title : nil,
                opponentId: isDirect ? row.opponentId : nil,
                seq: row.seq ?? 0, readSeq: row.readSeq ?? 0, unreadCount: row.unreadCount ?? 0,
                updatedAt: Date(timeIntervalSince1970: (row.updatedAt ?? 0) / 1_000)
            )
        }
    }
}

public protocol RoomDirectoryFetching: ChannelLogsFetching {
    /// Fetches every joined room, or one room when `channelId` is set. Threads are omitted; `nil` means the request failed.
    func fetchRooms(
        channelId: String?, expectedHost: String?, completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
    )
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
    var hasTitle: Bool { title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
}

/// Supplies the room IDs and reads that Messenger 4.1.1 stopped writing to its log.
///
/// Each socket connection loads the room list once, which also covers reads missed while disconnected.
/// After that, a read event only prompts a lookup: it cannot show whether a newer message is still unread.
///
/// A delivery whose title cannot name its room is identified by the one room whose log holds the same message.
/// The candidates are the rooms sharing the title or, for a title no room has, those that just received a message.
public final class RoomReadSynchronizer: @unchecked Sendable, RoomResolverPort {
    private static let maxLogs: Int64 = 100
    private static let retryDelay: TimeInterval = 60
    // Protects a new message when the server clock runs slightly ahead of this Mac's.
    private static let clockTolerance: TimeInterval = 1
    private static let maxUnidentified = 40
    private static let maxIdentifyAttempts = 3
    // Beyond this, the title is too common for a few log requests to settle.
    private static let maxCandidates = 5
    private static let arrivalLogs = 20
    // A delivery and the server's record of it are stamped by different clocks.
    private static let matchWindow: TimeInterval = 5
    // Long enough for a notification to be read from the system store after its message arrived.
    private static let messageRetention: TimeInterval = 30
    private static let maxRecentMessages = 256

    private struct Unidentified {
        let delivery: DoorayNotification
        let accountGeneration: UInt64
        var rooms: Set<String> = []
        // Rooms known by the title are the only candidates. Otherwise a later message can add one.
        var hasTitledRooms = false
        var attempts = 0
        var isDue = true
    }

    private let fetcher: any RoomDirectoryFetching
    private let clock: any ClockPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let candidates: @Sendable (_ title: String, _ tenantHost: String?) -> Set<String>
    private let accountGenerationProvider: @Sendable (String?) -> UInt64?
    private let callbackQueue: DispatchQueue?
    private let apply: @Sendable (_ rooms: [ServerRoom], _ isCompleteList: Bool, _ tenantHost: String?, _ accountGeneration: UInt64) -> Void
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.room-read-sync", qos: .utility)
    private let handlerLock = NSLock()
    private var _onResolved: (@Sendable (DoorayNotification, UUID) -> Void)?

    // A connection owns everything below. Results from an earlier one are dropped.
    private var connection: UInt64 = 0
    private var accountGeneration: UInt64?
    private var tenantHost: String?
    private var isCurrentConnection: Bool {
        guard let accountGeneration else { return false }
        return accountGenerationProvider(tenantHost) == accountGeneration
    }
    private var isLoadingDirectory = false
    private var hasDirectory = false
    private var waitingReads: [(id: String, through: Int64)] = []
    private var isLookingUp = false
    private var retry: (any SchedulerToken)?
    // A room with a title delivers under it, so it is never the source of a title that no room has.
    private var titledRooms: Set<String> = []

    // Deliveries outlive connections only within the same confirmed account.
    private var unidentified: [Unidentified] = []
    private var isIdentifying = false
    private var recentMessages: [(room: String, at: Date)] = []

    public init(
        fetcher: any RoomDirectoryFetching,
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        accountGenerationProvider: @escaping @Sendable (String?) -> UInt64?,
        candidates: @escaping @Sendable (_ title: String, _ tenantHost: String?) -> Set<String> = { _, _ in [] },
        apply: @escaping @Sendable (_ rooms: [ServerRoom], _ isCompleteList: Bool, _ tenantHost: String?, _ accountGeneration: UInt64) -> Void
    ) {
        self.fetcher = fetcher
        self.clock = clock
        self.scheduler = scheduler ?? DispatchScheduler(queue: queue)
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.accountGenerationProvider = accountGenerationProvider
        self.candidates = candidates
        self.apply = apply
    }

    public var onResolved: (@Sendable (DoorayNotification, UUID) -> Void)? {
        get { handlerLock.withLock { _onResolved } }
        set { handlerLock.withLock { _onResolved = newValue } }
    }

    public func resolve(_ delivery: DoorayNotification) {
        guard let generation = accountGenerationProvider(delivery.tenantHost) else { return }
        queue.async { [weak self] in
            guard let self, self.accountGenerationProvider(delivery.tenantHost) == generation,
                  delivery.recId > 0, !delivery.isTest, delivery.thread == nil,
                  !delivery.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            self.retainDeliveries(tenantHost: delivery.tenantHost, accountGeneration: generation)
            guard !self.unidentified.contains(where: { $0.delivery.hasSameLocalDelivery(as: delivery) }) else { return }
            if self.unidentified.count >= Self.maxUnidentified { self.unidentified.removeFirst() }
            var sample = delivery
            sample.attachment = nil
            self.unidentified.append(Unidentified(delivery: sample, accountGeneration: generation))
            self.identifyNext()
        }
    }

    public func handle(_ signal: RoomSyncSignal, tenantHost: String?, connectedAccountGeneration: UInt64? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            switch signal {
            case .connected:
                self.reset(tenantHost: tenantHost, accountGeneration: connectedAccountGeneration)
                guard let connectedAccountGeneration, self.isCurrentConnection else { return }
                self.retainDeliveries(tenantHost: tenantHost, accountGeneration: connectedAccountGeneration)
                self.loadDirectory()
            case .disconnected:
                self.reset(tenantHost: nil, accountGeneration: nil)
            case .read(let id, let through):
                guard self.tenantHost == tenantHost, self.isCurrentConnection else { return }
                if let index = self.waitingReads.firstIndex(where: { $0.id == id }) {
                    self.waitingReads[index].through = max(self.waitingReads[index].through, through)
                } else {
                    self.waitingReads.append((id, through))
                }
                self.lookUpNextRead()
            case .message(let id):
                guard self.tenantHost == tenantHost, self.isCurrentConnection, !self.titledRooms.contains(id) else { return }
                let now = self.clock.now()
                self.recentMessages.removeAll { now.timeIntervalSince($0.at) > Self.messageRetention }
                if self.recentMessages.count >= Self.maxRecentMessages { self.recentMessages.removeFirst() }
                self.recentMessages.append((id, now))
                var isNewCandidate = false
                for index in self.unidentified.indices {
                    let item = self.unidentified[index]
                    guard !item.hasTitledRooms, !item.rooms.contains(id),
                          abs(now.timeIntervalSince(item.delivery.deliveredDate)) <= Self.matchWindow else { continue }
                    self.unidentified[index].isDue = true
                    isNewCandidate = true
                }
                if isNewCandidate { self.identifyNext() }
            }
        }
    }

    func flushForTesting() {
        // Each hop between a fetch result and its handling needs one pass.
        for _ in 0..<16 { queue.sync {} }
    }

    private func retainDeliveries(tenantHost: String?, accountGeneration: UInt64) {
        unidentified.removeAll { $0.accountGeneration != accountGeneration || $0.delivery.tenantHost != tenantHost }
    }

    private func reset(tenantHost: String?, accountGeneration: UInt64?) {
        connection &+= 1
        self.accountGeneration = accountGeneration
        self.tenantHost = tenantHost
        isLoadingDirectory = false
        hasDirectory = false
        waitingReads.removeAll()
        isLookingUp = false
        retry?.cancel()
        retry = nil
        titledRooms.removeAll()
        isIdentifying = false
        for index in unidentified.indices { unidentified[index].isDue = true }
        recentMessages.removeAll()
    }

    private func onQueue(for connection: UInt64, _ work: @escaping @Sendable (RoomReadSynchronizer) -> Void) {
        queue.async { [weak self] in
            guard let self, self.connection == connection, self.isCurrentConnection else { return }
            work(self)
        }
    }

    private func scheduleDirectoryReload() {
        guard retry == nil else { return }
        let connection = connection
        retry = scheduler.scheduleOnce(after: Self.retryDelay) { [weak self] in
            self?.onQueue(for: connection) { sync in
                sync.retry = nil
                sync.loadDirectory()
            }
        }
    }

    private func loadDirectory() {
        guard !isLoadingDirectory else { return }
        isLoadingDirectory = true
        let requestedAt = clock.now()
        fetch(nil) { sync, rooms, names in
            sync.isLoadingDirectory = false
            // Retry a member lookup that resolved nothing, but keep rooms without an opponent ID untitled.
            guard let rooms, !names.isEmpty || !rooms.contains(where: { $0.isDirect && $0.opponentId != nil }) else {
                sync.logger?.log("read-sync", "directoryFailed", level: .warning)
                sync.scheduleDirectoryReload()
                return
            }
            sync.hasDirectory = true
            var untitledRooms = 0
            var unnamedDirect = 0
            let served = rooms.map { room in
                let isRead = Self.isFullyRead(room, through: room.readSeq)
                let served = Self.serverRoom(
                    room, names: names, through: isRead ? max(room.seq, room.readSeq) : room.readSeq,
                    cutoff: isRead ? requestedAt : nil
                )
                if !served.hasTitle {
                    if room.isDirect { unnamedDirect += 1 } else { untitledRooms += 1 }
                }
                return served
            }
            sync.titledRooms = Set(served.lazy.filter(\.hasTitle).map(\.receipt.channelId))
            sync.logger?.log("read-sync", "directoryLoaded", fields: [
                "roomCount": .number(rooms.count), "untitledRooms": .number(untitledRooms),
                "unnamedDirect": .number(unnamedDirect),
            ])
            sync.applyRooms(served, isCompleteList: true)
            sync.lookUpNextRead()
            sync.identifyNext()
        }
    }

    // One at a time, so that a burst of reads collapses into the latest state of each room.
    private func lookUpNextRead() {
        guard hasDirectory, !isLookingUp, !waitingReads.isEmpty else { return }
        isLookingUp = true
        let (id, requested) = waitingReads.removeFirst()
        let requestedAt = clock.now()
        fetch(id) { sync, rooms, names in
            guard let rooms else {
                // The next directory result includes this read.
                sync.scheduleDirectoryReload()
                sync.finishLookup()
                return
            }
            // An empty result is a thread; the thread watcher owns its reads.
            guard let room = rooms.first(where: { $0.channelId == id }) else {
                sync.finishLookup()
                return
            }
            let through = max(room.readSeq, requested)
            if Self.isFullyRead(room, through: through) {
                sync.finishLookup(Self.serverRoom(room, names: names, through: max(room.seq, through), cutoff: requestedAt))
                return
            }
            let connection = sync.connection
            let limit = Int(min(Self.maxLogs, room.seq - through + 10))
            sync.fetcher.fetchRecentChannelLogs(channelId: id, limit: limit, bypassLogCache: true) { [weak sync] page in
                sync?.onQueue(for: connection) { sync in
                    let cutoff = page.flatMap { Self.firstUnreadDate(in: $0, after: through) }
                    sync.finishLookup(Self.serverRoom(
                        room, names: names, through: through, cutoff: cutoff?.addingTimeInterval(-Self.clockTolerance)
                    ))
                }
            }
        }
    }

    private func finishLookup(_ room: ServerRoom? = nil) {
        if let room {
            logger?.log("read-sync", "roomRead", level: .debug, fields: [
                "channelId": .id(room.receipt.channelId), "readSeq": .number(room.receipt.through),
                "hasCutoff": .bool(room.receipt.unsequencedThrough != nil), "hasTitle": .bool(room.hasTitle),
            ])
            applyRooms([room], isCompleteList: false)
            if room.hasTitle {
                titledRooms.insert(room.receipt.channelId)
            } else {
                titledRooms.remove(room.receipt.channelId)
            }
            for index in unidentified.indices where unidentified[index].rooms.contains(room.receipt.channelId) {
                unidentified[index].isDue = true
            }
        }
        isLookingUp = false
        lookUpNextRead()
        identifyNext()
    }

    private func applyRooms(_ rooms: [ServerRoom], isCompleteList: Bool) {
        guard let accountGeneration else { return }
        apply(rooms, isCompleteList, tenantHost, accountGeneration)
    }

    // One round at a time, so that deliveries arriving together share one request per room.
    private func identifyNext() {
        guard hasDirectory, !isIdentifying, isCurrentConnection, let accountGeneration else { return }
        retainDeliveries(tenantHost: tenantHost, accountGeneration: accountGeneration)
        var due: [UUID: Set<String>] = [:]
        var isRetry = false
        for index in unidentified.indices where unidentified[index].isDue {
            unidentified[index].isDue = false
            let delivery = unidentified[index].delivery
            let titled = candidates(delivery.title, tenantHost)
            unidentified[index].hasTitledRooms = !titled.isEmpty
            // No room has this title, so any room that received a message at that moment may have sent it.
            // A message recorded before the room list arrived may belong to a room that has a title.
            let rooms = titled.isEmpty ? unidentified[index].rooms.union(recentMessages.lazy.filter {
                abs($0.at.timeIntervalSince(delivery.deliveredDate)) <= Self.matchWindow
                    && !self.titledRooms.contains($0.room)
            }.map(\.room)) : titled
            guard !rooms.isEmpty, rooms.count <= Self.maxCandidates else { continue }
            unidentified[index].rooms = rooms
            unidentified[index].attempts += 1
            isRetry = isRetry || unidentified[index].attempts > 1
            due[unidentified[index].delivery.id] = rooms
        }
        guard !due.isEmpty else { return }
        let round = due
        isIdentifying = true
        // A retry may come long after the message, so it looks further back.
        fetchLogs(
            of: round.values.reduce(into: Set<String>()) { $0.formUnion($1) }.sorted(),
            limit: isRetry ? Int(Self.maxLogs) : Self.arrivalLogs, into: [:]
        ) { sync, pages in
            sync.finishIdentifying(round, pages: pages)
        }
    }

    private func fetchLogs(
        of rooms: [String], limit: Int, into pages: [String: DoorayChannelLogsPage],
        completion: @escaping @Sendable (RoomReadSynchronizer, [String: DoorayChannelLogsPage]) -> Void
    ) {
        guard let room = rooms.first else { return completion(self, pages) }
        let connection = connection
        fetcher.fetchRecentChannelLogs(channelId: room, limit: limit, bypassLogCache: true) { [weak self] page in
            self?.onQueue(for: connection) { sync in
                var pages = pages
                pages[room] = page
                sync.fetchLogs(of: Array(rooms.dropFirst()), limit: limit, into: pages, completion: completion)
            }
        }
    }

    private func finishIdentifying(_ round: [UUID: Set<String>], pages: [String: DoorayChannelLogsPage]) {
        let handler = onResolved
        var remaining: [Unidentified] = []
        for item in unidentified {
            guard let rooms = round[item.delivery.id] else {
                remaining.append(item)
                continue
            }
            let matches = rooms.sorted().compactMap { room in
                // Of identical messages in one room, the newest keeps the delivery until all of them are read.
                pages[room]?.entries.lazy.compactMap { Self.message($0, in: room, matching: item.delivery) }
                    .max { ($0.channelSeq ?? 0) < ($1.channelSeq ?? 0) }
            }
            // An unread log could hold the same message, so one match elsewhere proves nothing.
            let reason: LogValue? = rooms.contains(where: { pages[$0] == nil }) ? "fetchFailed"
                : matches.count > 1 ? "sharedBody" : matches.isEmpty ? "noMatch" : nil
            guard let reason else {
                logger?.log("read-sync", "roomIdentified", fields: matches[0].logFields.merging(
                    ["candidates": .number(rooms.count)], uniquingKeysWith: { _, value in value }
                ))
                if let handler {
                    let message = matches[0]
                    let id = item.delivery.id
                    let generation = item.accountGeneration
                    let deliver: @Sendable () -> Void = { [accountGenerationProvider] in
                        guard accountGenerationProvider(message.tenantHost) == generation else { return }
                        handler(message, id)
                    }
                    if let callbackQueue { callbackQueue.async(execute: deliver) } else { deliver() }
                }
                continue
            }
            logger?.log("read-sync", "roomUnidentified", fields: [
                "reason": reason, "candidates": .number(rooms.count), "attempt": .number(item.attempts),
            ])
            // The same words in two rooms stay the same however often the logs are read.
            if matches.count <= 1, item.attempts < Self.maxIdentifyAttempts { remaining.append(item) }
        }
        unidentified = remaining
        isIdentifying = false
        identifyNext()
    }

    private static func message(
        _ entry: DoorayChannelLogEntry, in room: String, matching delivery: DoorayNotification
    ) -> DoorayNotification? {
        guard entry.channelId == room,
              abs(entry.sentAt.timeIntervalSince(delivery.deliveredDate)) <= matchWindow else { return nil }
        let body = entry.displayText
        var message = NotificationClassifier.makeNotification(
            recId: 0, title: delivery.title, subtitle: nil, body: body, deliveredDate: entry.sentAt, isTest: false,
            channelId: room, rule: MentionRule(), explicitSender: entry.senderName, inferSenderFromBody: false,
            channelLogId: entry.channelLogId, channelSeq: entry.seq, originalBody: entry.rawText
        )
        // The delivery is already classified. Only its room is new.
        message.priority = delivery.priority
        message.tenantHost = delivery.tenantHost
        message.tenantDiscriminator = delivery.tenantDiscriminator
        message.isCaptionedPhoto = entry.isImageFile && body == entry.text
        return delivery.matchesDelivery(of: message, within: matchWindow) ? message : nil
    }

    private func fetch(
        _ id: String?,
        completion: @escaping @Sendable (RoomReadSynchronizer, [DoorayRoomSummary]?, [String: String]) -> Void
    ) {
        let connection = connection
        fetcher.fetchRooms(channelId: id, expectedHost: tenantHost) { [weak self] rooms in
            self?.onQueue(for: connection) { sync in
                let opponents = Set((rooms ?? []).compactMap(\.opponentId))
                guard !opponents.isEmpty else { return completion(sync, rooms, [:]) }
                sync.fetcher.resolveMemberNames(memberIds: opponents) { [weak sync] names in
                    sync?.onQueue(for: connection) { completion($0, rooms, names) }
                }
            }
        }
    }

    // `seq` also counts entries that never become unread, so a read room can still trail it.
    private static func isFullyRead(_ room: DoorayRoomSummary, through: Int64) -> Bool {
        room.unreadCount == 0 || through >= room.seq
    }

    private static func firstUnreadDate(in page: DoorayChannelLogsPage, after through: Int64) -> Date? {
        // Otherwise an older unread message may precede this page.
        guard !page.hasPrev || page.entries.contains(where: { $0.seq <= through }) else { return nil }
        return page.entries.filter { $0.seq > through }.min { $0.seq < $1.seq }?.sentAt
    }

    private static func serverRoom(
        _ room: DoorayRoomSummary, names: [String: String], through: Int64, cutoff: Date?
    ) -> ServerRoom {
        ServerRoom(
            title: room.isDirect ? room.opponentId.flatMap { names[$0] } : room.title, updatedAt: room.updatedAt,
            receipt: RoomReadReceipt(channelId: room.channelId, through: through, unsequencedThrough: cutoff)
        )
    }
}
