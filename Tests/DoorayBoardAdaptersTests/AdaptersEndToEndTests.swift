import Darwin
@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

@Suite("Adapters + BoardEngine End-to-End Integration")
struct AdaptersEndToEndTests {
    @Test(arguments: [false, true])
    func roomMessageUsesMentionRuleAtAdmission(hasKeyword: Bool) throws {
        let keyword = "release"
        let h = RoomFeedHarness()
        let store = InMemorySettingsStore(initial: SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .dmAndMentionOnly, mentionKeywords: hasKeyword ? [] : [keyword]
        ))
        let engine = BoardEngine(clock: h.clock, calendar: FakeCalendar(), settingsStore: store, scheduler: h.scheduler)
        h.connect()
        h.post(h.entry(5, text: "release checklist"))
        h.advance(by: 1)
        let queued = try #require(h.shown.elements.first)
        #expect(h.shown.elements.count == 1)
        #expect(queued.priority == .group)

        store.update { $0.mentionKeywords = hasKeyword ? [keyword] : [] }
        engine.reclassifyAll()
        engine.showBatch([queued])

        let visible = engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.id) == (hasKeyword ? [queued.id] : []))
        #expect(visible.map(\.priority) == (hasKeyword ? [.mention] : []))
    }

    @Test func sameTitleThreadsRetainUnreadReplyAfterOtherThreadRead() {
        let title = "개발 | 동일 주제"
        let clock = FakeClock()
        let engine = BoardEngine(
            clock: clock, calendar: FakeCalendar(),
            settingsStore: InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard)),
            scheduler: FakeScheduler(clock: clock)
        )
        let threads = ["201", "202"].map { ThreadIdentity(channelId: $0, parentRoom: "개발", topic: "동일 주제") }
        _ = engine.confirmThreads(threads)
        let replies = threads.enumerated().map { index, thread in
            DoorayNotification(title: title, subtitle: nil, body: "답글 \(index + 1)", sender: "작성자",
                               deliveredDate: clock.now(), isTest: false, channelId: thread.channelId,
                               thread: thread, channelSeq: 1)
        }
        _ = engine.showBatch(replies)
        #expect(engine.snapshot.cards.flatMap(\.messages).count == 2)

        _ = engine.markThreadRead(channelId: "202", through: 1)
        let unread = engine.snapshot.cards.flatMap(\.messages)
        #expect(unread.map(\.id) == [replies[0].id])
        #expect(unread.map(\.channelId) == ["201"])
    }

    @Test("A photo gets its preview from its own row of the room's log, and the server's read position clears the card")
    func endToEndPreviewAndReadSync() async throws {
        try await withTempDirectoryAsync { dir in
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_173_200))
            let scheduler = FakeScheduler(clock: clock)
            let store = InMemorySettingsStore(initial: SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .priorityAll))
            let logger = StubLogger()

            let host = "e2e-\(UUID().uuidString.lowercased()).dooray.com"
            let configURL = dir.appendingPathComponent("config.json")
            try #"{"currentTenantId":"t-1","tenantDomains":[{"id":"t-1","default":true,"domain":"\#(host)"}]}"#
                .write(to: configURL, atomically: true, encoding: .utf8)
            let cookieDBURL = dir.appendingPathComponent("Cookies")
            withTempSQLiteDB(at: cookieDBURL.path) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('.dooray.com', 'SESSION', 'secret-token-value', 200, 100);")
            }

            let deepLinkResolver = DoorayDeepLinkResolver(configPath: configURL.path)

            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC"))
            let sentAtMs = Int64(clock.now().timeIntervalSince1970 * 1000.0)
            let requestedPaths = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                #expect(request.value(forHTTPHeaderField: "Cookie") == "SESSION=secret-token-value")
                let url = try #require(request.url)
                requestedPaths.append(url.path)
                let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
                if url.path.hasSuffix("/file/91") { return (response, png) }
                // The neighbouring row holds another picture, sent at the same moment.
                let logs: [[String: Any]] = [(6, "90", "other.png"), (7, "91", "shot.png")].map { seq, file, name in
                    ["id": "msg-\(seq)", "seq": seq, "channelId": "55501", "sentAt": sentAtMs, "type": 4, "text": name,
                     "file": ["id": file, "fileName": name, "mimeType": "image/png"]]
                }
                return (response, try JSONSerialization.data(withJSONObject: ["result": ["content": ["logs": logs]]]))
            }
            defer { StubURLProtocol.unregister(host: host) }

            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDBURL.path, deepLinkResolver: deepLinkResolver, session: session,
                clock: clock, scheduler: scheduler, logger: logger, callbackQueue: nil
            )
            let directory = RoomDirectory(
                clock: clock, logger: logger, callbackQueue: nil,
                hostProvider: { deepLinkResolver.apiHost }, accountProvider: { enricher.observedAccount(forHost: $0) }
            )
            let engine = BoardEngine(
                clock: clock, calendar: FakeCalendar(), settingsStore: store, scheduler: scheduler,
                deepLinkResolver: deepLinkResolver, roomDirectory: directory, logger: logger
            )

            var photo = DoorayNotification(
                title: "개발방", subtitle: nil, body: "[사진] shot.png", sender: "김개발",
                deliveredDate: clock.now(), isTest: false, channelId: "55501", channelSeq: 7, mediaKind: .photo
            )
            photo.tenantHost = host
            photo.roomReadAccountGeneration = enricher.observedAccountGeneration
            let requests = engine.show(photo).compactMap { effect -> (DoorayNotification, String)? in
                if case .requestAttachmentEnrichment(let notification, let channelId) = effect { return (notification, channelId) }
                return nil
            }
            try #require(requests.map(\.1) == ["55501"])

            let preview: NotificationAttachment? = await withCheckedContinuation { continuation in
                enricher.enrich(notification: requests[0].0, channelId: requests[0].1) { _, attachment in
                    continuation.resume(returning: attachment)
                }
            }
            let attachment = try #require(preview)
            #expect(attachment.previewData != nil)
            #expect(requestedPaths.elements.last == "/messenger/v2/api/channel/55501/file/91")
            let shown = try #require(engine.snapshot.cards.first?.messages.first)
            #expect(engine.applyAttachment(notificationId: photo.id, channelId: "55501", attachment: attachment).applied)
            let updated = try #require(engine.snapshot.cards.first?.messages.first)
            #expect(updated.attachment == attachment)
            #expect(updated.priority == shown.priority && updated.cleanBody == shown.cleanBody)
            #expect(logger.messages.allSatisfy { !$0.contains("secret-token-value") })

            let reads = LockedArray<RoomReadReceipt>()
            directory.onRoomsRead = { receipts, tenantHost, accountGeneration, replacesDirectory in
                reads.append(contentsOf: receipts)
                _ = engine.markRoomsRead(receipts, tenantHost: tenantHost, accountGeneration: accountGeneration,
                                         replacesDirectory: replacesDirectory)
            }
            func read(through seq: Int64) {
                directory.recordServerRooms(
                    [ServerRoom(title: "개발방", updatedAt: clock.now(), receipt: RoomReadReceipt(channelId: "55501", through: seq))],
                    tenantHost: host, accountGeneration: enricher.observedAccountGeneration
                )
            }
            read(through: 6)
            #expect(engine.snapshot.cards.flatMap(\.messages).map(\.id) == [photo.id])
            read(through: 7)
            #expect(reads.elements.map(\.through) == [6, 7])
            #expect(engine.snapshot.cards.isEmpty)
            #expect(engine.snapshot.dismissedHistory.isEmpty)
        }
    }
}

private struct FakeCalendar: CalendarPort {
    let calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return cal
    }()
}
