import DoorayBoardCore
import Foundation

/// Turns the messages of ordinary rooms into notifications under Messenger's own rule.
///
/// `RoomReadSynchronizer` owns the feed and calls it on its queue. The feed is not thread-safe by itself.
final class RoomMessageFeed {
    /// `enqueue` returns to the owner's queue, and drops the work once this connection is no longer current.
    struct Connection {
        let scope: RoomRequestScope
        let accountDiscriminator: String?
        let enqueue: @Sendable (_ work: @escaping @Sendable (RoomMessageFeed) -> Void) -> Void
    }

    // Messenger marks a message read within 50 ms if its room is on screen, and shows no notification for it.
    private static let readGrace: TimeInterval = 0.5
    // A message can reach the socket before the room's log.
    private static let entryRetryDelays: [TimeInterval] = [1, 5]
    private static let pageRetryDelays: [TimeInterval] = [5]
    private static let nameRetryDelay: TimeInterval = 1
    private static let maxPending = 200
    private static let pendingLifetime: TimeInterval = 60
    private static let maxCatchUpRooms = 200
    private static let catchUpLogs: ClosedRange<Int64> = 100...1_000
    // The server and this Mac stamp messages by different clocks.
    private static let clockTolerance: TimeInterval = 5
    private static let maxRecent = 20
    private static let recentRooms = 10
    private static let recentLogs = 20

    private let fetcher: any RoomDirectoryFetching
    private let clock: any ClockPort
    private let calendar: any CalendarPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let mentionRuleProvider: @Sendable () -> MentionRule
    /// Delivers new messages, and the latest ones for recall whether or not they are new.
    private let deliver: (_ arrivals: [DoorayNotification]) -> Void
    private let publishRecent: ([DoorayNotification]) -> Void
    /// Asks for the room list again, which starts another catch-up.
    private let requestReload: () -> Void

    private var connection: Connection?
    private var isReady = false
    private var account: MessengerNotificationRule.Account?
    private var confirmedViewerID: String?
    // A lookup must honor restrictions seen since it started, even if settings are now more permissive.
    private var settingsRevision: UInt64 = 0
    private var lastHiddenBody: UInt64?
    private var lastHiddenNames: UInt64?
    private var rooms: [String: DoorayRoomSummary] = [:]
    private var readThrough: [String: Int64] = [:]
    // Every message up to here was shown or ruled out, except those in `receiving` and `unsettled`.
    private var settledThrough: [String: Int64] = [:]
    private var receiving: [String: Set<Int64>] = [:]
    // Messages whose lookup failed or was cut off by a disconnect. The next catch-up looks for them.
    private var unsettled: [String: Set<Int64>] = [:]
    // Messages of rooms that are not known yet, or that are being caught up.
    private var pending: [(channelId: String, seq: Int64, receivedAt: Date)] = []
    private var catchUpRooms: [String] = []
    private var isCatchingUp = false
    private var catchUpSince: Date
    private var hasNewerList = false
    // A room that no list named before has no sequence to continue from, so its messages count from this time.
    private var unlistedSince: Date
    private var discardsMissed = false
    private var recent: [DoorayNotification] = []
    private var needsRecentHistory = true
    private var unknownRoomMessageCount: UInt64 = 0

    init(
        fetcher: any RoomDirectoryFetching, clock: any ClockPort, calendar: any CalendarPort, scheduler: any SchedulerPort,
        logger: (any LoggerPort)?, mentionRuleProvider: @escaping @Sendable () -> MentionRule,
        deliver: @escaping ([DoorayNotification]) -> Void,
        publishRecent: @escaping ([DoorayNotification]) -> Void, requestReload: @escaping () -> Void
    ) {
        self.fetcher = fetcher
        self.clock = clock
        self.calendar = calendar
        self.scheduler = scheduler
        self.logger = logger
        self.mentionRuleProvider = mentionRuleProvider
        self.deliver = deliver
        self.publishRecent = publishRecent
        self.requestReload = requestReload
        unlistedSince = clock.now()
        catchUpSince = unlistedSince
    }

    // MARK: Connection

    func disconnect() {
        connection = nil
        isReady = false
        for (id, sequences) in receiving { unsettled[id, default: []].formUnion(sequences) }
        receiving.removeAll()
        pending.removeAll()
        catchUpRooms.removeAll()
        isCatchingUp = false
        hasNewerList = false
    }

    func connect(_ connection: Connection) {
        self.connection = connection
    }

    /// Another account's messages from before it connected are not announced.
    func changeAccount(isFirst: Bool) {
        account = nil
        confirmedViewerID = nil
        lastHiddenBody = nil
        lastHiddenNames = nil
        rooms.removeAll()
        readThrough.removeAll()
        settledThrough.removeAll()
        unsettled.removeAll()
        discardsMissed = !isFirst
        needsRecentHistory = true
        recent.removeAll()
        publishRecent(recent)
    }

    func update(rooms list: [DoorayRoomSummary], account: MessengerNotificationRule.Account?, confirmedViewerID: String?) {
        self.account = account
        self.confirmedViewerID = confirmedViewerID
        settingsRevision &+= 1
        if let visibility = account?.contentVisibility, visibility != .everything {
            lastHiddenBody = settingsRevision
            if visibility == .nothing { lastHiddenNames = settingsRevision }
            if recent.contains(where: { $0.contentVisibility != .nothing && ($0.contentVisibility == .everything || visibility == .nothing) }) {
                recent = recent.map { ServerMessageFactory.redacted($0, visibility: visibility) }
                publishRecent(recent)
            }
        }
        rooms = Dictionary(list.lazy.map { ($0.channelId, $0) }, uniquingKeysWith: { $1 })
        // Threads report reads as well, and no list names them.
        readThrough = readThrough.filter { rooms[$0.key] != nil }
        unsettled = unsettled.filter { rooms[$0.key] != nil }
        for room in list {
            if let read = room.readSeq, read > readThrough[room.channelId] ?? 0 { readThrough[room.channelId] = read }
        }
        isReady = true
        startCatchUp()
        loadRecentHistory()
    }

    // MARK: Messages

    func receive(_ channelId: String, seq: Int64?, at receivedAt: Date) {
        guard connection != nil, let seq, isNew(seq, in: channelId) else { return }
        guard isReady, let room = rooms[channelId], !catchUpRooms.contains(channelId) else {
            if pending.count >= Self.maxPending { pending.removeFirst() }
            pending.append((channelId, seq, receivedAt))
            return
        }
        guard seq > readThrough[channelId] ?? 0 else { return settle(seq, in: channelId) }
        guard room.kind != .other else {
            unknownRoomMessageCount &+= 1
            if unknownRoomMessageCount.nonzeroBitCount == 1 {
                logger?.log("read-sync", "unsupportedRoomKind", level: .warning, fields: [
                    "count": .number(unknownRoomMessageCount),
                ])
            }
            return settle(seq, in: channelId)
        }
        // Most traffic is in silent rooms, and the settings alone rule it out without a request.
        // Only the text shows whether a message mentions the viewer, so that condition has to wait for it.
        guard suppression(of: .init(mentionsViewer: true), in: room, at: receivedAt) == nil else { return settle(seq, in: channelId) }
        let skipped = skippedSequences(before: seq, in: channelId)
        guard skipped.isEmpty else {
            logger?.log("read-sync", "sequenceGap", level: .debug, fields: [
                "channelId": .id(channelId), "seq": .number(seq), "count": .number(skipped.count),
            ])
            unsettled[channelId, default: []].formUnion(skipped)
            pending.append((channelId, seq, receivedAt))
            catchUpRooms.append(channelId)
            return runCatchUp()
        }
        receiving[channelId, default: []].insert(seq)
        fetchEntry(channelId, seq: seq, receivedAt: receivedAt, revision: settingsRevision, retries: Self.entryRetryDelays[...])
    }

    func markRead(_ channelId: String, through seq: Int64) {
        guard !isReady || rooms[channelId] != nil, seq > readThrough[channelId] ?? 0 else { return }
        // Messages still waiting are checked against it when they are released.
        readThrough[channelId] = seq
    }

    private func isNew(_ seq: Int64, in channelId: String) -> Bool {
        receiving[channelId]?.contains(seq) != true
            && (seq > settledThrough[channelId] ?? 0 || unsettled[channelId]?.contains(seq) == true)
    }

    /// Sequences the socket should have reported before this one.
    private func skippedSequences(before seq: Int64, in channelId: String) -> Set<Int64> {
        guard let settled = settledThrough[channelId], seq > settled + 1 else { return [] }
        return Set(max(settled + 1, seq - Self.catchUpLogs.lowerBound)..<seq).subtracting(receiving[channelId] ?? [])
    }

    /// Neither a mention nor the time of day changes this.
    private func isSilent(_ room: DoorayRoomSummary) -> Bool {
        room.kind == .other || room.notification == .off || account?.desktopNotifications == .off
    }

    private func suppression(
        of message: MessengerNotificationRule.Message, in room: DoorayRoomSummary, at date: Date
    ) -> MessengerNotificationRule.Suppression? {
        MessengerNotificationRule.suppression(
            of: message, in: .room(notification: room.notification, isDirect: room.isDirect),
            account: account, now: date, calendar: calendar.calendar
        )
    }

    private func fetchEntry(
        _ channelId: String, seq: Int64, receivedAt: Date, revision: UInt64, retries: ArraySlice<TimeInterval>
    ) {
        guard let connection else { return }
        fetcher.fetchReceivedEntry(channelId: channelId, seq: seq, roomScope: connection.scope) { [scheduler, enqueue = connection.enqueue] entry in
            enqueue { feed in
                if let entry {
                    feed.accept([entry], in: channelId, dueAt: receivedAt.addingTimeInterval(Self.readGrace), revision: revision)
                } else if let delay = retries.first {
                    _ = scheduler.scheduleOnce(after: delay) {
                        enqueue { $0.fetchEntry(channelId, seq: seq, receivedAt: receivedAt, revision: revision, retries: retries.dropFirst()) }
                    }
                } else {
                    feed.logger?.log("read-sync", "messageUnavailable", level: .warning, fields: [
                        "channelId": .id(channelId), "seq": .number(seq),
                    ])
                    feed.postpone([seq], in: channelId)
                }
            }
        }
    }

    /// Leaves messages to the catch-up of the next room list.
    private func postpone(_ sequences: Set<Int64>, in channelId: String) {
        receiving[channelId]?.subtract(sequences)
        unsettled[channelId, default: []].formUnion(sequences)
        requestReload()
    }

    private func viewerID(in room: DoorayRoomSummary) -> String? {
        if let confirmedViewerID { return confirmedViewerID }
        guard DoorayDeepLinkResolver.isStrictAsciiDigits(room.viewerId) else { return nil }
        return room.viewerId
    }

    private func allows(_ entry: DoorayChannelLogEntry, in room: DoorayRoomSummary, viewerID: String) -> Bool {
        entry.hasKnownMessageType && suppression(of: .init(entry, viewerId: viewerID), in: room, at: entry.sentAt) == nil
    }

    private func visibility(since revision: UInt64) -> MessengerNotificationRule.ContentVisibility {
        if let lastHiddenNames, lastHiddenNames >= revision { return .nothing }
        if let lastHiddenBody, lastHiddenBody >= revision { return .senderOnly }
        return .everything
    }

    private func accept(_ entries: [DoorayChannelLogEntry], in channelId: String, dueAt: Date, revision: UInt64) {
        guard let room = rooms[channelId], let viewerID = viewerID(in: room) else {
            for entry in entries { settle(entry.seq, in: channelId) }
            return
        }
        let accepted = entries.filter { $0.seq > readThrough[channelId] ?? 0 && allows($0, in: room, viewerID: viewerID) }
        let shown = Set(accepted.map(\.seq))
        for entry in entries where !shown.contains(entry.seq) { settle(entry.seq, in: channelId) }
        guard !accepted.isEmpty else { return }
        receiving[channelId, default: []].formUnion(shown)
        makeNotifications(for: accepted, in: room, viewerID: viewerID, revision: revision, retriesNames: true) { feed, messages in
            feed.hold(messages, in: channelId, viewerID: viewerID, dueAt: dueAt, revision: revision)
        }
    }

    private func makeNotifications(
        for entries: [DoorayChannelLogEntry], in room: DoorayRoomSummary, viewerID: String, revision: UInt64, retriesNames: Bool,
        completion: @escaping @Sendable (RoomMessageFeed, [DoorayNotification]) -> Void
    ) {
        guard let connection else { return }
        let visibility = visibility(since: revision)
        if visibility == .nothing {
            return completion(self, notifications(for: entries, in: room, viewerID: viewerID, names: [:], visibility: visibility))
        }
        var ids = Set(entries.flatMap(\.unnamedMemberIds))
        if room.isDirect {
            if let opponent = room.opponentId { ids.insert(opponent) }
        } else if room.title == nil {
            ids.formUnion(otherMembers(of: room, viewerID: viewerID))
        }
        guard !ids.isEmpty else {
            return completion(self, notifications(for: entries, in: room, viewerID: viewerID, names: [:], visibility: visibility))
        }
        fetcher.resolveMemberNames(memberIds: ids, roomScope: connection.scope) { [ids, scheduler, enqueue = connection.enqueue] names in
            enqueue { feed in
                // A failed request leaves every name out. The message is worth one more try, but not worth holding back.
                let visibility = feed.visibility(since: revision)
                guard retriesNames, visibility != .nothing, names.count < ids.count else {
                    return completion(feed, feed.notifications(for: entries, in: room, viewerID: viewerID, names: names, visibility: visibility))
                }
                _ = scheduler.scheduleOnce(after: Self.nameRetryDelay) {
                    enqueue {
                        $0.makeNotifications(for: entries, in: room, viewerID: viewerID, revision: revision,
                                             retriesNames: false, completion: completion)
                    }
                }
            }
        }
    }

    private func otherMembers(of room: DoorayRoomSummary, viewerID: String) -> [String] {
        (room.memberIds ?? []).filter { $0 != viewerID }
    }

    /// The room's name as Messenger writes it in a notification.
    private func title(of room: DoorayRoomSummary, viewerID: String, sender: String?, names: [String: String]) -> String {
        if room.isDirect { return room.opponentId.flatMap { names[$0] } ?? room.title ?? sender ?? "이름 없는 1:1 대화" }
        if let title = room.title { return title }
        let members = otherMembers(of: room, viewerID: viewerID)
        let known = members.compactMap { names[$0] }
        guard !known.isEmpty else { return "이름 없는 대화방" }
        return known.joined(separator: ", ") + (known.count < members.count ? " 외 \(members.count - known.count)명" : "")
    }

    private func notifications(
        for entries: [DoorayChannelLogEntry], in room: DoorayRoomSummary, viewerID: String, names: [String: String],
        visibility: MessengerNotificationRule.ContentVisibility
    ) -> [DoorayNotification] {
        guard let connection else { return [] }
        let scope = connection.scope
        let messageScope = ServerMessageFactory.Scope(
            tenantHost: scope.host, accountGeneration: scope.accountGeneration,
            accountDiscriminator: connection.accountDiscriminator
        )
        // Hidden messages must be classified against the real text, before it is discarded.
        let rule = mentionRuleProvider()
        return entries.map { entry in
            var entry = entry
            entry.forward?.resolveAuthor(from: names)
            let sender = visibility == .nothing ? nil : entry.senderName(resolving: names)
            var notification = ServerMessageFactory.notification(
                for: entry, title: visibility == .nothing ? "" : title(of: room, viewerID: viewerID, sender: sender, names: names),
                thread: nil, isDirect: room.isDirect, viewerId: viewerID, sender: sender, mentionRule: rule,
                scope: messageScope, visibility: visibility,
                isBotRoom: room.kind.isAutomated
            )
            notification.queuedMentionClassification = .init(rule: rule)
            return notification
        }
    }

    private func hold(_ messages: [DoorayNotification], in channelId: String, viewerID: String, dueAt: Date, revision: UInt64) {
        guard let connection else { return }
        // A clock correction must not stretch the wait.
        let delay = min(Self.readGrace, dueAt.timeIntervalSince(clock.now()))
        guard delay > 0 else { return release(messages, in: channelId, viewerID: viewerID, revision: revision) }
        _ = scheduler.scheduleOnce(after: delay) { [enqueue = connection.enqueue] in
            enqueue { $0.release(messages, in: channelId, viewerID: viewerID, revision: revision) }
        }
    }

    private func stillAllowed(_ message: DoorayNotification, in room: DoorayRoomSummary) -> Bool {
        // The row already passed the message checks. Only settings that may have changed are considered here.
        suppression(of: .init(mentionsViewer: message.hasDirectMemberMention), in: room, at: message.deliveredDate) == nil
    }

    private func redactPending(
        _ message: DoorayNotification, visibility: MessengerNotificationRule.ContentVisibility, rule: MentionRule?
    ) -> DoorayNotification {
        guard visibility != .everything else { return message }
        var message = message
        if message.contentVisibility == .everything, let rule, message.queuedMentionClassification != .init(rule: rule) {
            message.priority = NotificationClassifier.priority(for: message, rule: rule)
            message.queuedMentionClassification = .init(rule: rule)
        }
        return ServerMessageFactory.redacted(message, visibility: visibility)
    }

    private func release(_ messages: [DoorayNotification], in channelId: String, viewerID: String, revision: UInt64) {
        let room = rooms[channelId]
        let canDeliver = room.map { !isSilent($0) && self.viewerID(in: $0) == viewerID } == true
        let visibility = visibility(since: revision)
        let rule = canDeliver && visibility != .everything ? mentionRuleProvider() : nil
        let arrivals = messages.compactMap { message -> DoorayNotification? in
            let seq = message.channelSeq ?? 0
            settle(seq, in: channelId)
            guard canDeliver, let room, seq > readThrough[channelId] ?? 0, stillAllowed(message, in: room) else { return nil }
            return redactPending(message, visibility: visibility, rule: rule)
        }
        guard !arrivals.isEmpty else { return }
        for message in arrivals { logger?.log("read-sync", "detected", fields: message.logFields) }
        recordRecent(arrivals)
        deliver(arrivals)
    }

    private func settle(_ seq: Int64, in channelId: String) {
        settledThrough[channelId] = max(settledThrough[channelId] ?? 0, seq)
        if receiving[channelId]?.remove(seq) != nil, receiving[channelId]?.isEmpty == true { receiving[channelId] = nil }
        if unsettled[channelId]?.remove(seq) != nil, unsettled[channelId]?.isEmpty == true { unsettled[channelId] = nil }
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

    /// The socket does not replay messages, so every room list is compared with what was received.
    private func startCatchUp() {
        hasNewerList = isCatchingUp
        guard !isCatchingUp else { return }
        let since = unlistedSince.addingTimeInterval(-Self.clockTolerance)
        catchUpSince = since
        unlistedSince = clock.now()
        let missed = discardsMissed ? [] : rooms.values.filter { hasMissedMessages($0, since: since) }
            .sorted { ($0.updatedAt, $0.channelId) > ($1.updatedAt, $1.channelId) }
        discardsMissed = false
        if missed.count > Self.maxCatchUpRooms {
            logger?.log("read-sync", "catchUpTruncated", level: .warning, fields: ["roomCount": .number(missed.count)])
        }
        catchUpRooms = missed.prefix(Self.maxCatchUpRooms).map(\.channelId)
        // Live messages of the other rooms come first, so that the list does not settle them unseen.
        drainPending()
        let waiting = Set(catchUpRooms)
        for room in rooms.values where !waiting.contains(room.channelId) { settleListed(room) }
        runCatchUp()
    }

    private func runCatchUp() {
        guard !isCatchingUp else { return }
        isCatchingUp = true
        catchUpNextRoom(retries: Self.pageRetryDelays[...])
    }

    private func hasMissedMessages(_ room: DoorayRoomSummary, since: Date) -> Bool {
        let id = room.channelId
        guard room.unreadCount != 0, !isSilent(room),
              let latest = room.seq, latest > readThrough[id] ?? 0 else { return false }
        if unsettled[id]?.isEmpty == false { return true }
        guard let settled = settledThrough[id] else { return room.updatedAt >= since }
        return latest > max(settled, receiving[id]?.max() ?? 0)
    }

    private func settleListed(_ room: DoorayRoomSummary) {
        let id = room.channelId
        if let seq = room.seq { settledThrough[id] = max(settledThrough[id] ?? 0, seq, unsettled[id]?.max() ?? 0) }
        unsettled[id] = nil
    }

    private func catchUpNextRoom(retries: ArraySlice<TimeInterval>) {
        guard let connection, let channelId = catchUpRooms.first else {
            isCatchingUp = false
            if hasNewerList { startCatchUp() }
            return
        }
        guard let room = rooms[channelId] else {
            finishCatchUp(of: channelId)
            return catchUpNextRoom(retries: Self.pageRetryDelays[...])
        }
        let settled = settledThrough[channelId]
        let latest = max(room.seq ?? 0, unsettled[channelId]?.max() ?? 0)
        let oldest = min((settled ?? 0) + 1, unsettled[channelId]?.min() ?? .max)
        let first = max(oldest, (readThrough[channelId] ?? 0) + 1, latest - Self.catchUpLogs.upperBound + 1)
        let limit = Int(max(latest - first + 1, Self.catchUpLogs.lowerBound))
        let revision = settingsRevision
        fetcher.fetchRecentChannelLogs(
            channelId: channelId, limit: limit, roomScope: connection.scope
        ) { [scheduler, enqueue = connection.enqueue] page in
            enqueue { feed in
                if let page {
                    let missed = page.entries.filter { entry in
                        entry.channelId == channelId && feed.isNew(entry.seq, in: channelId) && (settled != nil || entry.sentAt >= feed.catchUpSince)
                    }
                    // A message that is arriving right now may still be read on screen.
                    let live = feed.pending.last { $0.channelId == channelId }?.receivedAt
                    feed.accept(missed.sorted { $0.seq < $1.seq }, in: channelId,
                                dueAt: live?.addingTimeInterval(Self.readGrace) ?? feed.clock.now(), revision: revision)
                    // A message that a complete answer does not contain was deleted.
                    feed.settleListed(room)
                } else if let delay = retries.first {
                    _ = scheduler.scheduleOnce(after: delay) {
                        enqueue { $0.catchUpNextRoom(retries: retries.dropFirst()) }
                    }
                    return
                } else {
                    feed.logger?.log("read-sync", "catchUpFailed", level: .warning, fields: ["channelId": .id(channelId)])
                    if first <= latest { feed.postpone(Set(first...latest), in: channelId) }
                }
                feed.finishCatchUp(of: channelId)
                feed.catchUpNextRoom(retries: Self.pageRetryDelays[...])
            }
        }
    }

    private func finishCatchUp(of channelId: String) {
        catchUpRooms.removeAll { $0 == channelId }
        drainPending()
    }

    // MARK: Recall

    /// Offers what arrived before the app started for recall, without announcing it.
    private func loadRecentHistory() {
        guard needsRecentHistory else { return }
        needsRecentHistory = false
        let latest = rooms.values.filter { !isSilent($0) && ($0.seq ?? 0) > 0 }
            .sorted { ($0.updatedAt, $0.channelId) > ($1.updatedAt, $1.channelId) }
            .prefix(Self.recentRooms).map(\.channelId)
        loadRecentHistory(of: latest[...])
    }

    private func loadRecentHistory(of channels: ArraySlice<String>) {
        guard let connection, let channelId = channels.first else { return }
        let revision = settingsRevision
        fetcher.fetchRecentChannelLogs(
            channelId: channelId, limit: Self.recentLogs, roomScope: connection.scope
        ) { [enqueue = connection.enqueue] page in
            enqueue { feed in
                defer { feed.loadRecentHistory(of: channels.dropFirst()) }
                guard let room = feed.rooms[channelId], let viewerID = feed.viewerID(in: room), let page else { return }
                let past = page.entries.filter { entry in
                    entry.channelId == channelId && entry.seq <= room.seq ?? 0 && feed.allows(entry, in: room, viewerID: viewerID)
                }
                guard !past.isEmpty else { return }
                feed.makeNotifications(for: past, in: room, viewerID: viewerID, revision: revision, retriesNames: false) { feed, messages in
                    guard let current = feed.rooms[channelId], !feed.isSilent(current), feed.viewerID(in: current) == viewerID else { return }
                    let visibility = feed.visibility(since: revision)
                    feed.recordRecent(messages.compactMap { message in
                        feed.stillAllowed(message, in: current) ? ServerMessageFactory.redacted(message, visibility: visibility) : nil
                    })
                }
            }
        }
    }

    private func recordRecent(_ messages: [DoorayNotification]) {
        guard !messages.isEmpty else { return }
        for var message in messages {
            message.queuedMentionClassification = nil
            if let index = recent.firstIndex(where: { $0.channelId == message.channelId && $0.channelSeq == message.channelSeq }) {
                message.restrictContent(to: recent[index].contentVisibility)
                recent[index] = message
            } else {
                recent.append(message)
            }
        }
        recent.sort { ($0.deliveredDate, $0.channelSeq ?? 0) > ($1.deliveredDate, $1.channelSeq ?? 0) }
        if recent.count > Self.maxRecent { recent.removeLast(recent.count - Self.maxRecent) }
        publishRecent(recent)
    }
}
