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
        completion(pages.value[channelId])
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
    let sync: RoomReadSynchronizer

    init() {
        scheduler = FakeScheduler(clock: clock)
        sync = RoomReadSynchronizer(
            fetcher: fetcher, clock: clock, scheduler: scheduler, logger: logger, callbackQueue: nil,
            notificationContext: context,
            accountGenerationProvider: { [accountGeneration] _ in accountGeneration.value }, readClockGeneration: { 0 }
        ) { _, _, _, _, _, _, published in published(.accepted) }
    }

    func send(_ signal: RoomSyncSignal) {
        sync.handle(signal, tenantHost: Self.host, connectedAccountGeneration: accountGeneration.value)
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
