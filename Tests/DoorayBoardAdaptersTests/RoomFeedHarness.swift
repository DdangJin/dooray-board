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
    let logLimits = LockedArray<Int>()
    let nameRequests = LockedArray<Set<String>>()
    let holdsNames = LockedBox(false)
    let heldNames = LockedArray<@Sendable () -> Void>()
    let hasUnreadThreads = LockedBox(false)
    let hasConfirmedViewer = LockedBox(true)

    func confirmedRoomAccountDiscriminator(for scope: RoomRequestScope) -> String? {
        guard scope.host == RoomFeedHarness.host else { return nil }
        return RoomFeedHarness.account(for: scope.accountGeneration)
    }

    func confirmedRoomViewerID(for scope: RoomRequestScope) -> String? {
        guard hasConfirmedViewer.value, scope.host == RoomFeedHarness.host else { return nil }
        return RoomFeedHarness.viewer(for: scope.accountGeneration)
    }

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
        logLimits.append(limit)
        let page = pages.value[channelId]
        if holdsLogs.value { heldLogs.append { completion(page) } } else { completion(page) }
    }

    func resolveMemberNames(
        memberIds: Set<String>, roomScope: RoomRequestScope, completion: @escaping @Sendable ([String: String]) -> Void
    ) {
        nameRequests.append(memberIds)
        let matching = names.value.filter { memberIds.contains($0.key) }
        if holdsNames.value { heldNames.append { completion(matching) } } else { completion(matching) }
    }

    func fetchHasUnreadThreads(roomScope: RoomRequestScope, completion: @escaping @Sendable (Bool) -> Void) {
        completion(hasUnreadThreads.value)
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

    static func viewer(for generation: UInt64) -> String { generation == 1 ? viewer : "43" }

    static func account(for generation: UInt64) -> String {
        DoorayDeepLinkResolver.accountDiscriminator(host: host, memberId: viewer(for: generation))
    }

    let clock = FakeClock()
    let scheduler: FakeScheduler
    let fetcher = RoomFeedFetcher()
    let logger = StubLogger()
    let context = MessengerNotificationContext()
    let accountGeneration = LockedBox(UInt64(1))
    let mentionRule = LockedBox(MentionRule())
    let monitor: ServerConnectionMonitor
    let shown = LockedArray<DoorayNotification>()
    let threadCandidates = LockedArray<String>()
    let sync: RoomReadSynchronizer

    init(callbackQueue: DispatchQueue? = nil) {
        scheduler = FakeScheduler(clock: clock)
        monitor = ServerConnectionMonitor(scheduler: scheduler, logger: logger)
        sync = RoomReadSynchronizer(
            fetcher: fetcher, clock: clock, scheduler: scheduler, logger: logger, callbackQueue: callbackQueue,
            notificationContext: context, connectionMonitor: monitor,
            mentionRuleProvider: { [mentionRule] in mentionRule.value },
            accountGenerationProvider: { [accountGeneration] _ in accountGeneration.value }
        ) { _, _, _, _, _, published in published(true) }
        sync.onNotifications = { [shown] in shown.append(contentsOf: $0) }
        sync.onThreadCandidates = { [threadCandidates] ids, _ in threadCandidates.append(contentsOf: ids) }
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
        mentions: Set<String> = [], at date: Date? = nil, attachment: NotificationAttachment? = nil
    ) -> DoorayChannelLogEntry {
        DoorayChannelLogEntry(
            id: "90\(seq)", channelId: room, seq: seq, type: type, senderId: sender, senderName: nil,
            sentAt: date ?? clock.now(), text: text, isBotMessage: false, attachment: attachment,
            mentionedMemberIds: mentions
        )
    }

    func send(_ signal: RoomSyncSignal) {
        sync.handle(signal, tenantHost: Self.host, connectedAccountGeneration: accountGeneration.value)
        sync.flushForTesting()
    }

    func releaseLogs() {
        fetcher.holdsLogs.value = false
        for respond in fetcher.heldLogs.elements { respond() }
        sync.flushForTesting()
    }

    func releaseNames() {
        fetcher.holdsNames.value = false
        for respond in fetcher.heldNames.elements { respond() }
        sync.flushForTesting()
    }

    func advance(by interval: TimeInterval) {
        scheduler.advance(by: interval, drain: sync.flushForTesting)
    }

    func room(
        _ id: String, kind: DoorayRoomSummary.Kind = .group, title: String? = nil, opponent: String? = nil,
        notification: MessengerNotificationRule.Setting = .on, members: [String]? = nil, viewer: String? = Self.viewer,
        seq: Int64 = 4, read: Int64 = 4, unread: Int64? = nil, updatedAt: Date? = nil
    ) -> DoorayRoomSummary {
        DoorayRoomSummary(
            channelId: id, kind: kind, title: title, opponentId: opponent, notification: notification,
            viewerId: viewer, memberIds: members, seq: seq, readSeq: read,
            unreadCount: unread ?? max(0, seq - read), updatedAt: updatedAt ?? clock.now()
        )
    }

    var shownSequences: [Int64?] { shown.elements.map(\.channelSeq) }

    func roomNotification(_ id: String) -> MessengerNotificationRule.Setting {
        context.roomNotification(id, tenantHost: Self.host, accountGeneration: accountGeneration.value)
    }
}
