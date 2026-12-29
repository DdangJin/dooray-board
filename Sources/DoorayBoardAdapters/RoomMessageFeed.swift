import DoorayBoardCore
import Foundation

/// Turns the messages of ordinary rooms into notifications under Messenger's own rule.
///
/// `RoomReadSynchronizer` owns the feed and calls it on its queue. The feed is not thread-safe by itself.
final class RoomMessageFeed {
    /// `enqueue` returns to the owner's queue, and drops the work once this connection is no longer current.
    struct Connection {
        let scope: RoomRequestScope
        let enqueue: @Sendable (_ work: @escaping @Sendable (RoomMessageFeed) -> Void) -> Void
    }

    struct Output: Sendable {
        let message: DoorayNotification
        /// The macOS notification that already announced the message, if it came first.
        let delivery: UUID?
    }

    private struct Held {
        let message: DeliveryPairing.ServerMessage
        let channelId: String
        let seq: Int64
        let dueAt: Date
    }

    // Messenger marks a message read within 50 ms if its room is on screen, and shows no notification for it.
    private static let readGrace: TimeInterval = 0.5
    // A message can reach the socket before the room's log.
    private static let entryRetryDelay: TimeInterval = 1
    private static let maxPending = 200
    private static let pendingLifetime: TimeInterval = 60
    private static let maxCatchUpGap: TimeInterval = 4 * 3_600
    private static let maxCatchUpRooms = 30
    private static let catchUpLogs = 100
    // The server and this Mac stamp the start of a gap by different clocks.
    private static let clockTolerance: TimeInterval = 5

    private let fetcher: any RoomDirectoryFetching
    private let clock: any ClockPort
    private let calendar: any CalendarPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let pairing: DeliveryPairing?
    private let deliver: ([Output]) -> Void

    private var connection: Connection?
    private var isReady = false
    private var hasReportedUnavailable = false
    private var account: MessengerNotificationRule.Account?
    private var rooms: [String: DoorayRoomSummary] = [:]
    private var readThrough: [String: Int64] = [:]
    // The highest sequence shown or ruled out. A message still being looked up is only in `receiving`,
    // so that a disconnect leaves it to the next catch-up.
    private var settledThrough: [String: Int64] = [:]
    private var receiving: [String: Set<Int64>] = [:]
    // Messages of rooms that are not known yet, or that are being caught up.
    private var pending: [(channelId: String, seq: Int64, receivedAt: Date)] = []
    private var held: [Held] = []
    private var holdWake: (any SchedulerToken)?
    // When messages may have started to go unseen; `nil` once every room is caught up.
    private var gapBeganAt: Date?
    private var discardsGap = false
    private var catchUpRooms: [String] = []

    init(
        fetcher: any RoomDirectoryFetching, clock: any ClockPort, calendar: any CalendarPort, scheduler: any SchedulerPort,
        logger: (any LoggerPort)?, pairing: DeliveryPairing?, deliver: @escaping ([Output]) -> Void
    ) {
        self.fetcher = fetcher
        self.clock = clock
        self.calendar = calendar
        self.scheduler = scheduler
        self.logger = logger
        self.pairing = pairing
        self.deliver = deliver
        gapBeganAt = clock.now()
    }

    // MARK: Connection

    func disconnect(at date: Date) {
        connection = nil
        isReady = false
        hasReportedUnavailable = false
        receiving.removeAll()
        pending.removeAll()
        held.removeAll()
        holdWake?.cancel()
        holdWake = nil
        catchUpRooms.removeAll()
        gapBeganAt = gapBeganAt ?? date
    }

    func connect(_ connection: Connection) {
        self.connection = connection
    }

    /// Another account's messages from before it connected are not announced.
    func changeAccount(isFirst: Bool) {
        account = nil
        rooms.removeAll()
        readThrough.removeAll()
        settledThrough.removeAll()
        if !isFirst { pairing?.removeAll() }
        discardsGap = !isFirst
    }

    func update(rooms list: [DoorayRoomSummary], account: MessengerNotificationRule.Account?) {
        self.account = account
        rooms = Dictionary(list.lazy.map { ($0.channelId, $0) }, uniquingKeysWith: { $1 })
        // Threads report reads as well, and no list names them.
        readThrough = readThrough.filter { rooms[$0.key] != nil }
        for room in list {
            if let read = room.readSeq, read > readThrough[room.channelId] ?? 0 { readThrough[room.channelId] = read }
        }
        isReady = true
        guard canShowServerMessages else {
            pending.removeAll()
            return
        }
        startCatchUp()
        drainPending()
    }

    /// Server text must not appear where the user hid it from notifications, nor without knowing which rooms are off.
    private var canShowServerMessages: Bool {
        let isUnavailable = !rooms.isEmpty && rooms.values.allSatisfy { $0.notification == .unknown }
        guard isUnavailable || account?.showsContent == false else { return true }
        if !hasReportedUnavailable {
            hasReportedUnavailable = true
            if isUnavailable {
                logger?.log("read-sync", "settingsUnavailable", level: .warning)
            } else {
                logger?.log("read-sync", "serverFirstDisabled")
            }
        }
        return false
    }

    // MARK: Messages

    func receive(_ channelId: String, seq: Int64?, at receivedAt: Date) {
        guard connection != nil, let seq, isNew(seq, in: channelId) else { return }
        guard isReady, let room = rooms[channelId], !catchUpRooms.contains(channelId) else {
            if pending.count >= Self.maxPending { pending.removeFirst() }
            pending.append((channelId, seq, receivedAt))
            return
        }
        guard canShowServerMessages else { return }
        if seq <= readThrough[channelId] ?? 0 {
            return suppress(channelId, seq: seq, at: receivedAt, reason: "read")
        }
        // Most traffic is in silent rooms, and the settings alone rule it out without a request.
        if let reason = suppression(of: .init(), in: room, at: receivedAt) {
            return suppress(channelId, seq: seq, at: receivedAt, reason: reason.rawValue)
        }
        receiving[channelId, default: []].insert(seq)
        fetchEntry(channelId, seq: seq, receivedAt: receivedAt, isRetry: false)
    }

    func markRead(_ channelId: String, through seq: Int64) {
        guard !isReady || rooms[channelId] != nil, seq > readThrough[channelId] ?? 0 else { return }
        // `releaseHeld` checks waiting messages against it.
        readThrough[channelId] = seq
    }

    private func isNew(_ seq: Int64, in channelId: String) -> Bool {
        seq > settledThrough[channelId] ?? 0 && receiving[channelId]?.contains(seq) != true
    }

    private func suppression(
        of message: MessengerNotificationRule.Message, in room: DoorayRoomSummary, at date: Date
    ) -> MessengerNotificationRule.Suppression? {
        MessengerNotificationRule.suppression(
            of: message, in: .room(notification: room.notification), account: account, now: date, calendar: calendar.calendar
        )
    }

    private func fetchEntry(_ channelId: String, seq: Int64, receivedAt: Date, isRetry: Bool) {
        guard let connection else { return }
        fetcher.fetchReceivedEntry(channelId: channelId, seq: seq, roomScope: connection.scope) { [scheduler, enqueue = connection.enqueue] entry in
            enqueue { feed in
                if let entry {
                    feed.accept([entry], in: channelId, dueAt: receivedAt.addingTimeInterval(Self.readGrace))
                } else if isRetry {
                    // Left unsettled: the notification from macOS remains, and a reconnect looks again.
                    feed.receiving[channelId]?.remove(seq)
                    feed.logger?.log("read-sync", "messageUnavailable", level: .warning, fields: [
                        "channelId": .id(channelId), "seq": .number(seq),
                    ])
                } else {
                    _ = scheduler.scheduleOnce(after: Self.entryRetryDelay) {
                        enqueue { $0.fetchEntry(channelId, seq: seq, receivedAt: receivedAt, isRetry: true) }
                    }
                }
            }
        }
    }

    private func accept(_ entries: [DoorayChannelLogEntry], in channelId: String, dueAt: Date) {
        guard let connection, let room = rooms[channelId] else { return }
        let accepted = entries.filter { entry in
            if entry.seq <= readThrough[channelId] ?? 0 {
                suppress(channelId, seq: entry.seq, at: entry.sentAt, reason: "read")
                return false
            }
            switch suppression(of: .init(entry, viewerId: room.viewerId), in: room, at: entry.sentAt) {
            case nil:
                receiving[channelId, default: []].insert(entry.seq)
                return true
            case .ownMessage, .systemMessage:
                settle(entry.seq, in: channelId)
            case let reason?:
                suppress(channelId, seq: entry.seq, at: entry.sentAt, reason: reason.rawValue)
            }
            return false
        }
        guard !accepted.isEmpty else { return }
        var ids = Set(accepted.compactMap(\.unnamedSenderId))
        if room.isDirect {
            if let opponent = room.opponentId { ids.insert(opponent) }
        } else if room.title == nil {
            ids.formUnion(otherMembers(of: room))
        }
        guard !ids.isEmpty else { return hold(accepted, in: room, names: [:], dueAt: dueAt) }
        fetcher.resolveMemberNames(memberIds: ids, roomScope: connection.scope) { [enqueue = connection.enqueue] names in
            enqueue { $0.hold(accepted, in: room, names: names, dueAt: dueAt) }
        }
    }

    private func otherMembers(of room: DoorayRoomSummary) -> [String] {
        (room.memberIds ?? []).filter { $0 != room.viewerId }
    }

    /// The room's name as Messenger writes it in a notification.
    private func title(of room: DoorayRoomSummary, sender: String?, names: [String: String]) -> String? {
        if room.isDirect { return room.opponentId.flatMap { names[$0] } ?? room.title ?? sender }
        if let title = room.title { return title }
        let members = otherMembers(of: room)
        let known = members.compactMap { names[$0] }
        return known.isEmpty || known.count < members.count ? nil : known.joined(separator: ", ")
    }

    private func hold(_ entries: [DoorayChannelLogEntry], in room: DoorayRoomSummary, names: [String: String], dueAt: Date) {
        guard let scope = connection?.scope else { return }
        let messageScope = ServerMessageFactory.Scope(
            tenantHost: scope.host, accountGeneration: scope.accountGeneration,
            tenantDiscriminator: DoorayDeepLinkResolver.tenantDiscriminator(for: scope.host)
        )
        for entry in entries {
            let sender = entry.senderName(resolving: names)
            guard let title = title(of: room, sender: sender, names: names) else {
                suppress(room.channelId, seq: entry.seq, at: entry.sentAt, reason: "unknownTitle")
                continue
            }
            // Without a sender, a group message would be classified as a direct one.
            guard sender != nil || room.isDirect || room.kind == .bot || entry.isBotMessage else {
                suppress(room.channelId, seq: entry.seq, at: entry.sentAt, reason: "unknownSender")
                continue
            }
            // The engine classifies the message again if the user's rule differs from this default.
            let rule = MentionRule()
            var notification = ServerMessageFactory.notification(
                for: entry, title: title, thread: nil, isDirect: room.isDirect, viewerId: room.viewerId,
                sender: sender, mentionRule: rule, scope: messageScope
            )
            notification.queuedMentionClassification = .init(rule: rule)
            held.append(Held(
                message: .init(notification: notification, alternateBodies: entry.translations, isDirect: room.isDirect),
                channelId: room.channelId, seq: entry.seq, dueAt: dueAt
            ))
        }
        releaseHeld()
    }

    private func releaseHeld() {
        let now = clock.now()
        let due = held.filter { item in
            guard item.dueAt <= now else { return false }
            guard item.seq > readThrough[item.channelId] ?? 0 else {
                suppress(item.channelId, seq: item.seq, at: item.message.notification.deliveredDate, reason: "read")
                return false
            }
            return true
        }
        held.removeAll { $0.dueAt <= now }
        holdWake?.cancel()
        holdWake = nil
        if let next = held.lazy.map(\.dueAt).min(), let enqueue = connection?.enqueue {
            holdWake = scheduler.scheduleOnce(after: next.timeIntervalSince(now)) { enqueue { $0.releaseHeld() } }
        }
        guard !due.isEmpty else { return }
        deliver(due.map { item in
            settle(item.seq, in: item.channelId)
            let delivery = pairing?.claimDelivery(for: item.message)
            pairing?.recordEmitted(item.message, pairedWith: delivery)
            logger?.log("read-sync", "detected", fields: item.message.notification.logFields)
            return Output(message: item.message.notification, delivery: delivery?.id)
        })
    }

    private func settle(_ seq: Int64, in channelId: String) {
        settledThrough[channelId] = max(settledThrough[channelId] ?? 0, seq)
        if receiving[channelId]?.remove(seq) != nil, receiving[channelId]?.isEmpty == true { receiving[channelId] = nil }
    }

    private func suppress(_ channelId: String, seq: Int64, at date: Date, reason: String) {
        settle(seq, in: channelId)
        guard let scope = connection?.scope else { return }
        pairing?.recordSuppressed(.init(
            channelId: channelId, seq: seq, at: date, reason: reason,
            tenantHost: scope.host, accountGeneration: scope.accountGeneration
        ))
    }

    private func drainPending() {
        guard !pending.isEmpty else { return }
        let waiting = pending
        pending.removeAll()
        let expiry = clock.now().addingTimeInterval(-Self.pendingLifetime)
        for item in waiting where item.receivedAt >= expiry {
            receive(item.channelId, seq: item.seq, at: item.receivedAt)
        }
    }

    // MARK: Catch-up

    /// The socket does not replay messages, so look for unread ones sent since the last connection.
    private func startCatchUp() {
        guard let gapBeganAt, catchUpRooms.isEmpty else { return }
        let now = clock.now()
        guard !discardsGap, now.timeIntervalSince(gapBeganAt) <= Self.maxCatchUpGap else {
            drainPending()
            for room in rooms.values {
                if let seq = room.seq { settledThrough[room.channelId] = max(settledThrough[room.channelId] ?? 0, seq) }
            }
            discardsGap = false
            self.gapBeganAt = nil
            return
        }
        let start = gapBeganAt.addingTimeInterval(-Self.clockTolerance)
        catchUpRooms = rooms.values.filter { room in
            room.notification != .off && account?.desktopNotifications != .off && room.unreadCount != 0
                && room.updatedAt >= start && (room.seq ?? 0) > settledThrough[room.channelId] ?? 0
        }
        .sorted { ($0.updatedAt, $0.channelId) > ($1.updatedAt, $1.channelId) }
        .prefix(Self.maxCatchUpRooms).map(\.channelId)
        catchUpNextRoom(since: start)
    }

    private func catchUpNextRoom(since start: Date) {
        guard let connection, let channelId = catchUpRooms.first else {
            gapBeganAt = nil
            return
        }
        fetcher.fetchRecentChannelLogs(
            channelId: channelId, limit: Self.catchUpLogs, roomScope: connection.scope
        ) { [enqueue = connection.enqueue] page in
            enqueue { feed in
                let missed = (page?.entries ?? []).filter { entry in
                    entry.channelId == channelId && entry.seq > feed.readThrough[channelId] ?? 0 && entry.sentAt >= start
                        && feed.isNew(entry.seq, in: channelId)
                }
                feed.accept(missed.sorted { $0.seq < $1.seq }, in: channelId, dueAt: feed.clock.now())
                feed.catchUpRooms.removeFirst()
                feed.drainPending()
                feed.catchUpNextRoom(since: start)
            }
        }
    }
}
