@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation

/// The server as the room feed sees it, with every answer held in memory.
final class RoomFeedFetcher: RoomDirectoryFetching, @unchecked Sendable {
    let directory = LockedBox<[DoorayRoomSummary]?>([])
    let pages = LockedBox<[String: DoorayChannelLogsPage]>([:])
    let names = LockedBox<[String: String]>([:])
    let account = LockedBox<MessengerNotificationRule.Account?>(.init(desktopNotifications: .on))
    let directoryRequests = LockedBox(0)
    let logRequests = LockedArray<String>()
    /// While set, log responses wait for `releaseLogs`.
    let holdsLogs = LockedBox(false)
    let heldLogs = LockedArray<@Sendable () -> Void>()
    let nameRequests = LockedArray<Set<String>>()

    func fetchRooms(
        channelId: String?, expectedHost: String?, expectedAccountGeneration: UInt64?,
        completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
    ) {
        if let channelId {
            completion(directory.value.map { $0.filter { $0.channelId == channelId } })
        } else {
            directoryRequests.withLock { $0 += 1 }
            completion(directory.value)
        }
    }

    func fetchRecentChannelLogs(
        channelId: String, limit: Int, roomScope: RoomRequestScope,
        completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
    ) {
        logRequests.append(channelId)
        let page = pages.value[channelId]
        if holdsLogs.value { heldLogs.append { completion(page) } } else { completion(page) }
    }

    func resolveMemberNames(
        memberIds: Set<String>, roomScope: RoomRequestScope, completion: @escaping @Sendable ([String: String]) -> Void
    ) {
        nameRequests.append(memberIds)
        completion(names.value.filter { memberIds.contains($0.key) })
    }

    func fetchNotificationAccount(
        roomScope: RoomRequestScope, completion: @escaping @Sendable (MessengerNotificationRule.Account?) -> Void
    ) {
        completion(account.value)
    }
}

struct RoomFeedHarness {
    static let host = "example.invalid"
    static let viewer = "42"

    let clock = FakeClock()
    let scheduler: FakeScheduler
    let fetcher = RoomFeedFetcher()
    let logger = StubLogger()
    let context = MessengerNotificationContext()
    let accountGeneration = LockedBox(UInt64(1))
    let pairing: DeliveryPairing
    let shown = LockedArray<DoorayNotification>()
    let resolved = LockedArray<(message: DoorayNotification, delivery: UUID)>()
    let sync: RoomReadSynchronizer

    init() {
        scheduler = FakeScheduler(clock: clock)
        pairing = DeliveryPairing(clock: clock, logger: logger)
        sync = RoomReadSynchronizer(
            fetcher: fetcher, clock: clock, scheduler: scheduler, logger: logger, callbackQueue: nil,
            notificationContext: context, pairing: pairing,
            accountGenerationProvider: { [accountGeneration] _ in accountGeneration.value }, readClockGeneration: { 0 }
        ) { _, _, _, _, _, _, published in published(.accepted) }
        sync.onNotifications = { [shown] in shown.append(contentsOf: $0) }
        sync.onResolved = { [resolved] in resolved.append(($0, $1)) }
    }

    /// Connects with one room that notifies and one that is silent.
    func connect() {
        fetcher.directory.value = [room("101", title: "배포 알림"), room("102", title: "잡담", notification: .off)]
        fetcher.names.value = ["7": "홍길동", "8": "김개발", RoomFeedHarness.viewer: "본인"]
        send(.connected)
    }

    /// Records a message in the room's log and reports it on the socket.
    func post(_ entry: DoorayChannelLogEntry) {
        record(entry)
        send(.message(channelId: entry.channelId, seq: entry.seq))
    }

    func record(_ entry: DoorayChannelLogEntry) {
        fetcher.pages.withLock {
            $0[entry.channelId] = DoorayChannelLogsPage(entries: ($0[entry.channelId]?.entries ?? []) + [entry], hasPrev: true)
        }
    }

    /// Messages sent by people name their sender only by ID.
    func entry(
        _ seq: Int64, room: String = "101", type: Int = 0, sender: String = "7", text: String = "확인 부탁드립니다",
        mentions: Set<String> = [], at date: Date? = nil
    ) -> DoorayChannelLogEntry {
        DoorayChannelLogEntry(
            id: "90\(seq)", channelId: room, seq: seq, type: type, senderId: sender, senderName: nil,
            sentAt: date ?? clock.now(), text: text, isBotMessage: false, attachment: nil,
            channelLogId: "90\(seq)", mentionedMemberIds: mentions
        )
    }

    /// A macOS notification as the user's Messenger posted it.
    func delivery(_ recId: Int64, _ title: String, _ body: String, at date: Date? = nil) -> DoorayNotification {
        var item = NotificationClassifier.makeNotification(
            recId: recId, title: title, subtitle: nil, body: body, deliveredDate: date ?? clock.now(), isTest: false, rule: MentionRule()
        )
        item.tenantHost = Self.host
        item.roomReadAccountGeneration = accountGeneration.value
        return item
    }

    func suppressionReasons(near date: Date? = nil) -> [String] {
        pairing.suppressed(near: delivery(1, "", "", at: date)).map(\.reason)
    }

    func send(_ signal: RoomSyncSignal) {
        sync.handle(signal, tenantHost: Self.host, connectedAccountGeneration: accountGeneration.value)
        sync.flushForTesting()
    }

    func resolve(_ delivery: DoorayNotification) {
        sync.resolve(delivery)
        sync.flushForTesting()
    }

    func releaseLogs() {
        fetcher.holdsLogs.value = false
        for respond in fetcher.heldLogs.elements { respond() }
        sync.flushForTesting()
    }

    func advance(by interval: TimeInterval) {
        scheduler.advance(by: interval, drain: sync.flushForTesting)
    }

    func room(
        _ id: String, kind: DoorayRoomSummary.Kind = .group, title: String? = nil, opponent: String? = nil,
        notification: MessengerNotificationRule.Setting = .on, members: [String]? = nil,
        seq: Int64 = 0, read: Int64 = 0, unread: Int64? = nil, updatedAt: Date? = nil
    ) -> DoorayRoomSummary {
        DoorayRoomSummary(
            channelId: id, kind: kind, title: title, opponentId: opponent, notification: notification,
            viewerId: Self.viewer, memberIds: members, seq: seq, readSeq: read,
            unreadCount: unread ?? max(0, seq - read), updatedAt: updatedAt ?? clock.now()
        )
    }

    func roomNotification(_ id: String) -> MessengerNotificationRule.Setting {
        context.roomNotification(id, tenantHost: Self.host, accountGeneration: accountGeneration.value)
    }
}
