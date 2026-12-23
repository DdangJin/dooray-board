import DoorayBoardCore
import Foundation

public enum RoomSyncSignal: Equatable, Sendable {
    case connected
    case disconnected
    case read(channelId: String, through: Int64)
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
}

/// Supplies the room IDs and reads that Messenger 4.1.1 stopped writing to its log.
///
/// Each socket connection loads the room list once, which also covers reads missed while disconnected.
/// After that, a read event only prompts a lookup: it cannot show whether a newer message is still unread.
public final class RoomReadSynchronizer: @unchecked Sendable {
    private static let maxLogs: Int64 = 100
    private static let retryDelay: TimeInterval = 60
    // Protects a new message when the server clock runs slightly ahead of this Mac's.
    private static let clockTolerance: TimeInterval = 1

    private let fetcher: any RoomDirectoryFetching
    private let clock: any ClockPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let apply: @Sendable ([ServerRoom], String?) -> Void
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.room-read-sync", qos: .utility)

    // A connection owns everything below. Results from an earlier one are dropped.
    private var connection: UInt64 = 0
    private var isConnected = false
    private var tenantHost: String?
    private var isLoadingDirectory = false
    private var hasDirectory = false
    private var waitingReads: [(id: String, through: Int64)] = []
    private var isLookingUp = false
    private var retry: (any SchedulerToken)?

    public init(
        fetcher: any RoomDirectoryFetching,
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        apply: @escaping @Sendable ([ServerRoom], String?) -> Void
    ) {
        self.fetcher = fetcher
        self.clock = clock
        self.scheduler = scheduler ?? DispatchScheduler(queue: queue)
        self.logger = logger
        self.apply = apply
    }

    public func handle(_ signal: RoomSyncSignal, tenantHost: String?) {
        queue.async { [weak self] in
            guard let self else { return }
            switch signal {
            case .connected:
                self.reset(connected: true, tenantHost: tenantHost)
                self.loadDirectory()
            case .disconnected:
                self.reset(connected: false, tenantHost: nil)
            case .read(let id, let through):
                guard self.isConnected, self.tenantHost == tenantHost else { return }
                if let index = self.waitingReads.firstIndex(where: { $0.id == id }) {
                    self.waitingReads[index].through = max(self.waitingReads[index].through, through)
                } else {
                    self.waitingReads.append((id, through))
                }
                self.lookUpNextRead()
            }
        }
    }

    func flushForTesting() {
        // Each hop between a fetch result and its handling needs one pass.
        for _ in 0..<8 { queue.sync {} }
    }

    private func reset(connected: Bool, tenantHost: String?) {
        connection &+= 1
        isConnected = connected
        self.tenantHost = tenantHost
        isLoadingDirectory = false
        hasDirectory = false
        waitingReads.removeAll()
        isLookingUp = false
        retry?.cancel()
        retry = nil
    }

    private func onQueue(for connection: UInt64, _ work: @escaping @Sendable (RoomReadSynchronizer) -> Void) {
        queue.async { [weak self] in
            guard let self, self.connection == connection else { return }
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
            // Without names, a direct message could match another room of the same title.
            guard let rooms, !names.isEmpty || !rooms.contains(where: \.isDirect) else {
                sync.logger?.log("read-sync", "directoryFailed", level: .warning)
                sync.scheduleDirectoryReload()
                return
            }
            sync.hasDirectory = true
            sync.logger?.log("read-sync", "directoryLoaded", fields: ["roomCount": .number(rooms.count)])
            sync.apply(rooms.map { room in
                let isRead = Self.isFullyRead(room, through: room.readSeq)
                return Self.serverRoom(room, names: names, through: isRead ? max(room.seq, room.readSeq) : room.readSeq,
                                       cutoff: isRead ? requestedAt : nil)
            }, sync.tenantHost)
            sync.lookUpNextRead()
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
                "hasCutoff": .bool(room.receipt.unsequencedThrough != nil),
            ])
            apply([room], tenantHost)
        }
        isLookingUp = false
        lookUpNextRead()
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
