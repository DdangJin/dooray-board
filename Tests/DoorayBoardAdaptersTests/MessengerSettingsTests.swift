@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Messenger notification settings")
struct MessengerSettingsTests {
    private struct Resolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    private final class Stream: ThreadEventStreaming, @unchecked Sendable {
        let receiver = LockedBox<(@Sendable (ThreadSocketEvent) -> Void)?>(nil)
        func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { receiver.value = receive }
        func stop() { receiver.value = nil }
    }

    private final class ThreadFetcher: ChannelLogsFetching, @unchecked Sendable {
        let snapshot = LockedBox<DoorayThreadChannelsSnapshot?>(nil)

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, bypassLogCache: Bool, completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) { completion(nil) }

        func fetchThreadChannels(
            channelIds: [String], expectedHost: String?, completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
        ) { completion(snapshot.value) }
    }

    @Test("The room list supplies each room's setting, and one unusable setting does not discard the list")
    func directorySettings() throws {
        func row(_ id: String, _ type: String, _ fields: String) -> String {
            #"{"channelId":"\#(id)","type":"\#(type)","memberId":"42","seq":1,"readSeq":1,"unreadCount":0,"updatedAt":0,\#(fields)}"#
        }
        func notifies(_ value: String) -> String {
            #""preferences":[{"category":"sound","value":{"sound":"a"}},{"category":"notification","value":{"notification":"\#(value)"}}]"#
        }
        let rows = [
            row("101", "private", #""title":"배포 알림","members":["42","7"],"# + notifies("loud")),
            row("102", "private", #""title":"잡담","# + notifies("never")),
            row("103", "private", #""title":"","members":["42","7","8"],"# + notifies("loud")),
            row("104", "direct", #""title":"","opponentId":"7","members":["42","7"],"preferences":{"broken":true}"#),
            row("105", "directBot", #""title":"봇","opponentId":"9","preferences":[{"category":"notification","value":"loud"}]"#),
            row("106", "me", #""title":"""#),
            row("107", "bot", #""title":"News","# + notifies("loud")),
            row("108", "channel", #""title":"기타","members":[1,2],"# + notifies("loud")),
        ]
        let rooms = try #require(DoorayRoomSummary.decode(Data(#"{"result":{"contents":[\#(rows.joined(separator: ","))]}}"#.utf8)))
        #expect(rooms.map(\.notification) == [.on, .off, .on, .off, .off, .off, .on, .on])
        #expect(rooms.map(\.kind) == [.group, .group, .group, .direct, .directBot, .me, .bot, .other])
        #expect(rooms.map(\.memberIds) == [nil, nil, ["42", "7", "8"], nil, nil, nil, nil, nil])
        #expect(rooms.allSatisfy { $0.viewerId == "42" })
        // A directBot's opponent is not a member whose name the server can look up.
        #expect(rooms.map(\.opponentId) == [nil, nil, nil, "7", nil, nil, nil, nil])
    }

    @Test("A list in which no room carries a setting reports every setting as unknown")
    func directoryWithoutSettings() throws {
        let list = #"{"result":{"contents":[{"channelId":"101","type":"private","title":"배포 알림"},{"channelId":"102","type":"me"}]}}"#
        #expect(try #require(DoorayRoomSummary.decode(Data(list.utf8))).map(\.notification) == [.unknown, .unknown])
    }

    enum AccountResponse: CaseIterable { case complete, noReceiveTime, noPreferences }

    @Test("Account settings need the preferences, and a failed receive-time request allows any time", arguments: AccountResponse.allCases)
    func accountSettings(response: AccountResponse) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "account-settings-\(UUID().uuidString.lowercased()).example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', 'fixture', 100, 100);")
            }
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                var status = 200
                let body: String
                switch url.path {
                case "/messenger/v1/api/members/me":
                    body = #"{"result":{"content":{"id":"42","websocketUrl":"/socket","accessToken":"fixture"}}}"#
                case "/messenger/v1/api/member/preferences":
                    if response == .noPreferences { status = 500 }
                    body = #"{"result":{"contents":[{"category":"lang","value":{"lang":"ko"}},{"category":"notification","value":{"notification":"never","push":"loud"}},{"category":"notificationRange","value":{"notificationRange":"SENDER"}}]}}"#
                case "/v2/wapi/members/me/settings/stream.push.receive-time":
                    if response == .noReceiveTime { status = 500 }
                    body = #"{"result":{"content":{"value":{"enabled":true,"type":"weekday","weekday":{"start":"08:30","end":"20:00"}}}}}"#
                default:
                    Issue.record("Unexpected request")
                    throw URLError(.unsupportedURL)
                }
                return (try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)), Data(body.utf8))
            }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            defer {
                session.invalidateAndCancel()
                StubURLProtocol.unregister(host: host)
            }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: Resolver(apiHost: host), session: session,
                scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            try #require(await enricher.authorizeThreadSocket() != nil)
            let generation = try #require(enricher.confirmedRoomAccountGeneration(forHost: host))
            func fetch(_ generation: UInt64) async -> MessengerNotificationRule.Account? {
                await withCheckedContinuation { done in
                    enricher.fetchNotificationAccount(roomScope: .init(host: host, accountGeneration: generation)) { done.resume(returning: $0) }
                }
            }
            let window = MessengerNotificationRule.ReceiveWindow(schedule: .weekdays(.init(startMinute: 510, endMinute: 1_200)))
            let expected = MessengerNotificationRule.Account(
                desktopNotifications: .off, contentVisibility: .senderOnly, receiveWindow: response == .complete ? window : nil
            )
            #expect(await fetch(generation) == (response == .noPreferences ? nil : expected))
            // Settings belong to the account that asked for them.
            #expect(await fetch(generation &+ 1) == nil)
        }
    }

    @Test("The preferences say how much a notification may reveal, and an unknown restriction reveals nothing",
          arguments: [
              ("ALL", MessengerNotificationRule.ContentVisibility.everything), ("SENDER", .senderOnly), ("NONE", .nothing),
              ("TITLE", .nothing),
          ])
    func contentVisibility(wireValue: String, expected: MessengerNotificationRule.ContentVisibility) throws {
        func account(_ rows: String) throws -> MessengerNotificationRule.Account? {
            let preferences = try JSONSerialization.jsonObject(with: Data(#"{"contents":[\#(rows)]}"#.utf8)) as? [String: Any]
            return MessengerNotificationRule.Account(preferences: try #require(preferences))
        }
        let notification = #"{"category":"notification","value":{"notification":"loud"}}"#
        let range = #"{"category":"notificationRange","value":{"notificationRange":"\#(wireValue)"}}"#
        #expect(try account("\(notification),\(range)") == .init(desktopNotifications: .on, contentVisibility: expected))
        // Messenger shows everything until the user restricts it.
        #expect(try account(notification) == .init(desktopNotifications: .on, contentVisibility: .everything))
    }

    @Test func receiveTimeSettingsKeepOnlyTheActiveSchedule() throws {
        func window(_ value: String) throws -> MessengerNotificationRule.ReceiveWindow? {
            let content = try JSONSerialization.jsonObject(with: Data(#"{"value":\#(value)}"#.utf8)) as? [String: Any]
            return MessengerNotificationRule.ReceiveWindow(setting: try #require(content))
        }
        let hours = #"{"start":"08:00","end":"20:00"}"#
        let span = MessengerNotificationRule.ReceiveWindow.Span(startMinute: 480, endMinute: 1_200)
        #expect(try window(#"{"enabled":false,"type":"daily","daily":\#(hours)}"#) == nil)
        #expect(try window(#"{"enabled":true,"type":"daily","daily":\#(hours)}"#) == .init(schedule: .daily(span)))
        #expect(try window(#"{"enabled":true,"type":"custom","custom":{"sunday":\#(hours),"friday":\#(hours),"monday":null}}"#)
            == .init(schedule: .custom([1: span, 6: span])))
        #expect(try window(#"{"enabled":true,"type":"daily","daily":{"start":"오전","end":"20:00"}}"#) == nil)
    }

    @Test func socketReportsOneSettingsChangePerFrame() {
        func events(_ json: String) -> [ThreadSocketEvent] {
            ThreadSocket.decode(Data(json.utf8), memberId: "42").events
        }
        #expect(events(#"{"type":"channelPreferenceUpdate","contents":[{"channelId":"101"},{"channelId":"102"}]}"#) == [.settingsChanged])
        #expect(events(#"{"type":"memberPreference","action":"update","content":{"category":"notification"}}"#) == [.settingsChanged])
        #expect(events(#"{"type":"channelPreferenceUpdate"}"#) == [.settingsChanged])
    }

    @Test("Rooms and threads share the settings of the connected account until another account connects")
    func contextFollowsTheAccount() {
        let h = RoomFeedHarness()
        #expect(h.roomNotification("101") == .unknown)
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", notification: .off), h.room("102", title: "잡담")]
        h.fetcher.account.value = .init(desktopNotifications: .off)
        h.send(.connected)
        #expect(h.roomNotification("101") == .off && h.roomNotification("102") == .on && h.roomNotification("103") == .unknown)
        #expect(h.context.account(tenantHost: RoomFeedHarness.host, accountGeneration: 1)?.desktopNotifications == .off)
        #expect(h.context.roomNotification("101", tenantHost: "other.invalid", accountGeneration: 1) == .unknown)

        // The setting survives a reconnect, so replies recovered before the list reloads still follow it.
        h.fetcher.directory.value = nil
        h.send(.disconnected)
        h.send(.connected)
        #expect(h.roomNotification("101") == .off)

        h.accountGeneration.value = 2
        h.send(.connected)
        #expect(h.roomNotification("101") == .unknown)
        #expect(h.context.roomNotification("101", tenantHost: RoomFeedHarness.host, accountGeneration: 1) == .unknown)
    }

    @Test("A changed setting reloads the room list")
    func settingsChangeReloadsDirectory() {
        let h = RoomFeedHarness()
        h.fetcher.directory.value = [h.room("101", title: "배포 알림")]
        h.send(.connected)
        #expect(h.fetcher.directoryRequests.value == 1)
        h.fetcher.directory.value = [h.room("101", title: "배포 알림", notification: .off)]
        h.send(.settingsChanged)
        #expect(h.fetcher.directoryRequests.value == 2)
        #expect(h.roomNotification("101") == .off)
    }

    private struct ThreadHarness {
        static let host = "example.invalid"

        let clock = FakeClock()
        let stream = Stream()
        let fetcher = ThreadFetcher()
        let logger = StubLogger()
        let context = MessengerNotificationContext()
        let shown = LockedArray<DoorayNotification>()
        let signals = LockedArray<RoomSyncSignal>()
        let changes = LockedArray<MessageChange>()
        let watcher: DoorayThreadReplyWatcher
        let settings = InMemorySettingsStore()

        init(callbackQueue: DispatchQueue? = nil) {
            watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher, settingsStore: settings, memberIdProvider: { nil },
                clock: clock, monotonicClock: clock, scheduler: FakeScheduler(clock: clock),
                logger: logger, callbackQueue: callbackQueue, eventStream: stream,
                apiHostProvider: { Self.host }, accountGenerationProvider: { 1 }, notificationContext: context
            )
            watcher.onNotifications = { [shown] in shown.append(contentsOf: $0) }
            watcher.onRoomSyncSignal = { [signals] signal, _, _ in signals.append(signal) }
            watcher.onMessageChange = { [changes] change, _, _ in changes.append(change) }
            watcher.start()
            watcher.flushForTesting()
        }

        func replaceSettings(parent: MessengerNotificationRule.Setting, account: MessengerNotificationRule.Account) {
            context.replace(rooms: ["201": parent], account: account, tenantHost: Self.host, accountGeneration: 1)
        }

        func send(_ events: ThreadSocketEvent...) {
            for event in events { stream.receiver.value?(event) }
            watcher.flushForTesting()
        }

        /// Reports a reply in a followed thread of room 201.
        func post(_ entry: DoorayChannelLogEntry) {
            fetcher.snapshot.value = DoorayThreadChannelsSnapshot(threads: [DoorayThreadChannelSummary(
                isFollowing: true, viewerId: "42", channelId: entry.channelId, parentChannelId: "201", parentChannelTitle: "배포 알림",
                parentChannelOpponentId: nil, parentChannelLogId: nil, rootMessageText: nil, title: "주제", seq: entry.seq, readSeq: 0,
                unreadCount: 1, updatedAt: clock.now(), recentEntries: [entry]
            )])
            send(.changed(channelId: entry.channelId, seq: entry.seq))
        }
    }

    @Test(arguments: [false, true])
    func threadDeliveryUsesLatestSettings(disabled: Bool) {
        let queue = DispatchQueue(label: "thread.delivery.test")
        let h = ThreadHarness(callbackQueue: queue)
        defer { h.watcher.stop() }
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: .on))
        h.send(.connected(memberId: "42"))
        h.clock.advance(by: 5)
        queue.suspend()
        h.post(DoorayChannelLogEntry(id: "1", channelId: "301", seq: 1, type: 0, senderId: "7", senderName: "Member",
                                    sentAt: h.clock.now(), text: "Private", isBotMessage: false, attachment: nil))
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: disabled ? .off : .on, contentVisibility: .nothing))
        queue.resume()
        queue.sync {}
        #expect(h.shown.elements.count == (disabled ? 0 : 1))
        #expect(h.shown.elements.first?.cleanBody == (disabled ? nil : "새 댓글이 도착했습니다."))
        #expect(h.shown.elements.first?.thread?.topic == (disabled ? nil : "글타래"))
        #expect(h.watcher.recentNotifications.first?.cleanBody == (disabled ? nil : "새 댓글이 도착했습니다."))
    }

    @Test func queuedHiddenBotLosesRemovedKeyword() {
        let queue = DispatchQueue(label: "thread.keyword.test")
        let h = ThreadHarness(callbackQueue: queue)
        defer { h.watcher.stop() }
        h.settings.update { $0.mentionKeywords = ["deploy"] }
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: .on, contentVisibility: .nothing))
        h.send(.connected(memberId: "42"))
        h.clock.advance(by: 5)
        queue.suspend()
        h.post(DoorayChannelLogEntry(id: "1", channelId: "301", seq: 1, type: 2, senderId: "7", senderName: "BOT",
                                    sentAt: h.clock.now(), text: "deploy", isBotMessage: true, attachment: nil))
        h.settings.update { $0.mentionKeywords = [] }
        queue.resume()
        queue.sync {}
        #expect(h.shown.elements.isEmpty)
        #expect(h.watcher.recentNotifications.isEmpty)
    }

    @Test func stricterVisibilityCoversHeaderReplayAndPendingWork() async throws {
        let queue = DispatchQueue(label: "thread.replay.test")
        let h = ThreadHarness(callbackQueue: queue)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: SystemCalendar(), settingsStore: h.settings,
                                scheduler: FakeScheduler(clock: h.clock))
        let rendered = LockedArray<BoardSnapshot>()
        h.context.bindRestrictions(engine: board, watcher: h.watcher) { effects in
            for case .renderBoard(let snapshot) in effects { rendered.append(snapshot) }
        }
        h.watcher.onNotifications = { board.showBatch($0) }
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: .on))
        h.send(.connected(memberId: "42"))
        h.clock.advance(by: 5)
        h.post(DoorayChannelLogEntry(id: "1", channelId: "301", seq: 1, type: 0, senderId: "7", senderName: "Member",
                                    sentAt: h.clock.now(), text: "Private", isBotMessage: false, attachment: nil,
                                    fileName: "image.png", isImageFile: true))
        queue.sync {}
        let original = try #require(board.snapshot.cards.first?.messages.first)
        #expect(original.sender == "Member")
        queue.suspend()
        h.send(.messageChanged(.init(channelId: "301", seq: 1, kind: .edited("Private edit"))))
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: .on, contentVisibility: .nothing))
        queue.resume()
        queue.sync {}
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(rendered.elements.last?.cards.first?.title == "Dooray! Messenger")
        #expect(h.changes.elements.isEmpty)
        let attachment = NotificationAttachment(title: "Photo", text: nil, titleLink: nil, colorHex: nil)
        #expect(!board.applyAttachment(notificationId: original.id, channelId: "301", attachment: attachment).applied)
        #expect(board.snapshot.cards.first?.title == "Dooray! Messenger")
        board.markThreadRead(channelId: "301", through: 1, tenantHost: ThreadHarness.host, accountGeneration: 1)
        #expect(board.snapshot.cards.isEmpty)
        _ = board.replayBoardHeaderNotification(id: original.id)
        let replay = try #require(board.snapshot.cards.first?.messages.first)
        #expect(replay.cleanBody == "새 댓글이 도착했습니다.")
        #expect(replay.thread?.topic == "글타래")
        #expect(replay.sender == nil && replay.attachment == nil)
    }

    @Test func threadRecallRespectsStricterVisibility() {
        let h = ThreadHarness()
        defer { h.watcher.stop() }
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: .on))
        h.send(.connected(memberId: "42"))
        h.clock.advance(by: 5)
        h.post(DoorayChannelLogEntry(id: "1", channelId: "301", seq: 1, type: 0, senderId: "7", senderName: "Member",
                                    sentAt: h.clock.now(), text: "Private", isBotMessage: false, attachment: nil))
        #expect(h.watcher.recentNotifications.first?.cleanBody == "Private")
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: .on, contentVisibility: .nothing))
        #expect(h.watcher.recentNotifications.first?.thread?.topic == "글타래")
        #expect(h.watcher.recentNotifications.first?.sender == nil)
        #expect(h.watcher.recentNotifications.first?.cleanBody == "새 댓글이 도착했습니다.")
    }

    enum ThreadScenario: CaseIterable { case parentOn, parentOff, parentOffMention, notificationsOff, systemMessage, reasoning }

    @Test("Thread replies follow the parent room's setting", arguments: ThreadScenario.allCases)
    func threadRepliesFollowTheParentRoom(scenario: ThreadScenario) {
        let h = ThreadHarness()
        defer { h.watcher.stop() }
        let parentOff = scenario == .parentOff || scenario == .parentOffMention
        h.replaceSettings(
            parent: parentOff ? .off : .on, account: .init(desktopNotifications: scenario == .notificationsOff ? .off : .on)
        )
        h.send(.connected(memberId: "42"), .settingsChanged)
        #expect(h.signals.elements == [.connected, .settingsChanged])

        h.clock.advance(by: 5)
        var entry = DoorayChannelLogEntry(
            id: "m1", channelId: "301", seq: 1, type: scenario == .systemMessage ? 1 : 0, senderId: "7", senderName: "홍길동",
            sentAt: h.clock.now(), text: "확인 부탁드립니다", isBotMessage: false, attachment: nil,
            mentionedMemberIds: scenario == .parentOffMention ? ["42"] : []
        )
        entry.isReasoning = scenario == .reasoning
        h.post(entry)

        let reason: String? = switch scenario {
        case .parentOn: nil
        case .parentOff, .parentOffMention: "roomOff"
        case .notificationsOff: "notificationsOff"
        case .systemMessage: "systemMessage"
        case .reasoning: "reasoning"
        }
        #expect(h.shown.elements.compactMap(\.channelSeq) == (reason == nil ? [1] : []))
        let filtered = h.logger.messages.filter { $0.contains("event=filtered") }
        #expect(filtered.map { $0.contains("reason=\(reason ?? "-")") } == (reason == nil ? [] : [true]))
    }

    @Test("A reply whose text the user hides arrives without it, and only its deletion is passed on afterwards",
          arguments: [MessengerNotificationRule.ContentVisibility.everything, .senderOnly, .nothing])
    func threadRepliesFollowContentVisibility(visibility: MessengerNotificationRule.ContentVisibility) throws {
        let h = ThreadHarness()
        defer { h.watcher.stop() }
        h.replaceSettings(parent: .on, account: .init(desktopNotifications: .on, contentVisibility: visibility))
        h.send(.connected(memberId: "42"))

        h.clock.advance(by: 5)
        let attachment = NotificationAttachment(title: "비공개 첨부", text: "비공개 설명", titleLink: nil, colorHex: nil)
        h.post(DoorayChannelLogEntry(
            id: "m1", channelId: "301", seq: 1, type: 0, senderId: "7", senderName: "홍길동",
            sentAt: h.clock.now(), text: "비공개 일정입니다", isBotMessage: false, attachment: attachment
        ))

        let reply = try #require(h.shown.elements.first)
        #expect(h.shown.elements.count == 1)
        #expect(reply.channelId == "301" && reply.channelSeq == 1)
        let isHidden = visibility != .everything
        #expect(reply.cleanBody == (isHidden ? "새 댓글이 도착했습니다." : "비공개 일정입니다"))
        #expect(reply.attachment == (isHidden ? nil : attachment))
        #expect(reply.title == (visibility == .nothing ? "Dooray! Messenger" : "배포 알림 | 주제"))
        #expect(reply.sender == (visibility == .nothing ? nil : "홍길동"))

        let edit = MessageChange(channelId: "301", seq: 1, kind: .edited("비공개 일정을 고쳤습니다"))
        let deletion = MessageChange(channelId: "301", seq: 1, kind: .deleted)
        h.send(.messageChanged(edit))
        #expect(h.changes.elements == (isHidden ? [] : [edit]))
        h.send(.messageChanged(deletion))
        #expect(h.changes.elements == (isHidden ? [deletion] : [edit, deletion]))
    }
}
