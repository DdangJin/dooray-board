@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

func threadWatcherSnapshot(
    _ channelId: String, seq: Int64, readSeq: Int64, at date: Date,
    parent: String? = "개발팀", topic: String? = "첫 댓글", entries: [DoorayChannelLogEntry] = [],
    following: Bool = true, viewerId: String? = nil, parentChannelId: String? = nil
) -> DoorayThreadChannelsSnapshot {
    DoorayThreadChannelsSnapshot(threads: [
        DoorayThreadChannelSummary(
            isFollowing: following, viewerId: viewerId,
            channelId: channelId, parentChannelId: parentChannelId, parentChannelTitle: parent,
            parentChannelOpponentId: nil, parentChannelLogId: nil, rootMessageText: nil,
            title: topic, seq: seq, readSeq: readSeq, unreadCount: Int(max(0, seq - readSeq)),
            updatedAt: date, recentEntries: entries
        ),
    ])
}

@Suite("DoorayThreadReplyWatcher Parity & WAPI Integration", .serialized)
struct DoorayThreadReplyWatcherTests {
    private final class StubLogsFetcher: @unchecked Sendable, ChannelLogsFetching {
        private let lock = NSLock()
        private var pagesByChannel: [String: DoorayChannelLogsPage] = [:]
        private var fetchCountByChannel: [String: Int] = [:]
        private var threadSnapshot: DoorayThreadChannelsSnapshot?
        private var threadFeedFetchCount = 0
        private var memberNames: [String: String] = [:]
        private var memberLookupCalls: [Set<String>] = []

        func setThreadSnapshot(_ snapshot: DoorayThreadChannelsSnapshot?) {
            lock.lock()
            threadSnapshot = snapshot
            lock.unlock()
        }

        func setMemberNames(_ names: [String: String]) {
            lock.lock()
            memberNames = names
            lock.unlock()
        }

        func threadFeedCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return threadFeedFetchCount
        }

        func memberLookupRequests() -> [Set<String>] {
            lock.lock()
            defer { lock.unlock() }
            return memberLookupCalls
        }

        func setPage(_ page: DoorayChannelLogsPage?, for channelId: String) {
            lock.lock()
            if let page {
                pagesByChannel[channelId] = page
            } else {
                pagesByChannel.removeValue(forKey: channelId)
            }
            lock.unlock()
        }

        func fetchCount(for channelId: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return fetchCountByChannel[channelId] ?? 0
        }

        func fetchRecentChannelLogs(
            channelId: String,
            limit: Int,
            bypassLogCache: Bool,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            _ = (limit, bypassLogCache)
            lock.lock()
            fetchCountByChannel[channelId, default: 0] += 1
            let page = pagesByChannel[channelId]
            lock.unlock()
            completion(page)
        }

        func fetchThreadChannels(
            channelIds: [String],
            expectedHost: String?,
            completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
        ) {
            lock.lock()
            threadFeedFetchCount += 1
            let snap = threadSnapshot
            lock.unlock()
            completion(snap)
        }

        func resolveMemberNames(
            memberIds: Set<String>,
            completion: @escaping @Sendable ([String: String]) -> Void
        ) {
            lock.lock()
            memberLookupCalls.append(memberIds)
            var result: [String: String] = [:]
            for id in memberIds {
                if let name = memberNames[id] {
                    result[id] = name
                }
            }
            lock.unlock()
            completion(result)
        }
    }

    private final class SocketStub: ThreadEventStreaming, @unchecked Sendable {
        let receiver = LockedBox<(@Sendable (ThreadSocketEvent) -> Void)?>(nil)
        func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { receiver.value = receive }
        func stop() { receiver.value = nil }
    }

    private struct StubDeepLinkResolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    private struct StubCalendar: CalendarPort {
        let calendar: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
            return cal
        }()
    }

    @Test("Server replies keep their full body when the sender lookup misses")
    func unresolvedServerSenderPreservesBody() throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_200_000))
        let scheduler = FakeScheduler(clock: clock)
        let logsFetcher = StubLogsFetcher()
        let threadId = "7101001"
        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(threadId, seq: 1, readSeq: 1, at: clock.now()))
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: logsFetcher,
            settingsStore: InMemorySettingsStore(),
            memberIdProvider: { "1001" },
            clock: clock, monotonicClock: clock,
            calendar: StubCalendar(),
            scheduler: scheduler,
            logger: StubLogger(),
            callbackQueue: nil
        )
        let emitted = LockedArray<DoorayNotification>()
        watcher.onNotifications = { for item in $0 { emitted.append(item) } }
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        clock.advance(by: 5)
        let now = clock.now()
        let wrappedBody = #"{"type":0,"text":"검토: 완료"}"#
        var wrapped = DoorayChannelLogEntry(
            id: "m2", channelId: threadId, seq: 2, type: 0, senderId: "2002", senderName: nil,
            sentAt: now, text: "검토: 완료", isBotMessage: false, attachment: nil
        )
        wrapped.rawText = wrappedBody
        let plain = DoorayChannelLogEntry(
            id: "m3", channelId: threadId, seq: 3, type: 0, senderId: "2002", senderName: nil,
            sentAt: now, text: "테스트: 완료", isBotMessage: false, attachment: nil
        )
        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(
            threadId, seq: 3, readSeq: 1, at: now, entries: [wrapped, plain]
        ))
        scheduler.advance(by: 60, drain: watcher.flushForTesting)

        let wrappedReply = try #require(emitted.elements.first { $0.channelSeq == 2 })
        #expect(wrappedReply.sender == nil)
        #expect(wrappedReply.cleanBody == "검토: 완료")
        #expect(wrappedReply.body == wrappedBody)

        let plainReply = try #require(emitted.elements.first { $0.channelSeq == 3 })
        #expect(plainReply.sender == nil)
        #expect(plainReply.cleanBody == "테스트: 완료")
    }

    @Test("Tracks a muted alert-room thread and emits only the peer's reply to it")
    func tracksMutedThreadEmitsPeerReply() throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_200_000))
        let scheduler = FakeScheduler(clock: clock)
        let settings = InMemorySettingsStore(initial: SettingsSnapshot(mentionKeywords: ["@김개발"]))
        let logsFetcher = StubLogsFetcher()
        let logger = StubLogger()

        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: logsFetcher,
            settingsStore: settings,
            memberIdProvider: { "1001" },
            clock: clock, monotonicClock: clock,
            calendar: StubCalendar(),
            scheduler: scheduler,
            logger: logger,
            callbackQueue: nil,
            minPollCooldown: 8
        )
        let emitted = LockedArray<DoorayNotification>()
        watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
        }
        logsFetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: []))
        watcher.start()
        defer { watcher.stop() }

        let threadId = "44830001"
        let t0 = clock.now()
        let confirmations = LockedArray<ThreadIdentity>()
        watcher.onThreadsConfirmed = { threads, _, _ in
            for thread in threads { confirmations.append(thread) }
        }
        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(
            threadId, seq: 2, readSeq: 2, at: t0, parent: "Monitor Alerts | KR", topic: "메모리 읽기 에러 발생"
        ))
        watcher.seedThreadCandidates([threadId])
        watcher.flushForTesting()
        #expect(confirmations.elements.map(\.parentRoom) == ["Monitor Alerts | KR"])
        #expect(watcher.trackedThreadIdsForTesting == [threadId])
        #expect(emitted.elements.isEmpty)

        // The peer writes seq=3 and the viewer answers with seq=4.
        let replyTime = clock.now().addingTimeInterval(2)
        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(
            threadId, seq: 4, readSeq: 2, at: replyTime, parent: "Monitor Alerts | KR", topic: "메모리 읽기 에러 발생",
            entries: [
                DoorayChannelLogEntry(
                    id: "m2",
                    channelId: threadId,
                    seq: 2,
                    type: 0,
                    senderId: "1001",
                    senderName: "김개발",
                    sentAt: t0.addingTimeInterval(-10),
                    text: "원인 확인 중입니다",
                    isBotMessage: false,
                    attachment: nil
                ),
                DoorayChannelLogEntry(
                    id: "m3",
                    channelId: threadId,
                    seq: 3,
                    type: 10,
                    senderId: "2002",
                    senderName: "박리드",
                    sentAt: replyTime,
                    text: "RE: 정정된 메모리 읽기 에러 1건",
                    isBotMessage: false,
                    attachment: nil
                ),
                DoorayChannelLogEntry(
                    id: "m4",
                    channelId: threadId,
                    seq: 4,
                    type: 0,
                    senderId: "1001",
                    senderName: "김개발",
                    sentAt: replyTime.addingTimeInterval(1),
                    text: "제가 한 번 더 볼게요",
                    isBotMessage: false,
                    attachment: nil
                ),
            ]
        ))
        scheduler.advance(by: 60, drain: watcher.flushForTesting)

        // Only seq=3 from peer is emitted, categorized as .group despite "Monitor Alerts" parent!
        #expect(logsFetcher.fetchCount(for: threadId) == 0)
        #expect(emitted.elements.count == 1)
        let reply = try #require(emitted.elements.first)
        #expect(reply.channelId == threadId)
        #expect(reply.title == "Monitor Alerts | KR | 메모리 읽기 에러 발생")
        #expect(reply.thread?.parentRoom == "Monitor Alerts | KR")
        #expect(reply.channelSeq == 3)
        #expect(reply.sender == "박리드")
        #expect(reply.cleanBody == "RE: 정정된 메모리 읽기 에러 1건")
        #expect(reply.priority == .group)
    }

    @Test("End-to-end DoorayAttachmentEnricher ChannelLogsFetching via StubURLProtocol feeds DoorayThreadReplyWatcher", .timeLimit(.minutes(1)))
    func endToEndWithEnricherAndStubURLProtocol() async throws {
        try await withTempDirectoryAsync { dir in
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, """
                    CREATE TABLE cookies (
                        creation_utc INTEGER,
                        host_key TEXT,
                        name TEXT,
                        value TEXT,
                        last_access_utc INTEGER
                    );
                """)
                execSQLite(db, "INSERT INTO cookies VALUES (1, '.example.dooray.com', 'SESSION', 'stub-thread-session', 100);")
            }

            let host = "stubthread.example.dooray.com"
            let threadId = "44830009"
            let sessionCfg = URLSessionConfiguration.ephemeral
            sessionCfg.protocolClasses = [StubURLProtocol.self]
            let urlSession = URLSession(configuration: sessionCfg)

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_205_000))
            let scheduler = FakeScheduler(clock: clock)
            let sent1Ms = Int64(clock.now().timeIntervalSince1970 * 1000.0)
            let sent2Ms = sent1Ms + 5_000
            let phase = LockedBox(1)

            StubURLProtocol.register(host: host) { req in
                let payload: [String: Any]
                if req.url?.path == "/messenger/v1/api/channel/\(threadId)" {
                    let isBaseline = phase.value == 1
                    payload = [
                        "header": ["isSuccessful": true],
                        "result": [
                            "content": [
                                "type": "thread", "channelId": threadId, "parentChannelId": "32520001", "parentChannelLogId": "9",
                                "memberId": "3507001", "members": ["3507001", "999888"],
                                "title": isBaseline ? "장애 확인 스레드" : #"{"type":"joinMember","joinMember":{"host":"1","members":["2"]}}"#,
                                "seq": isBaseline ? 1 : 5, "readSeq": 1, "updatedAt": isBaseline ? sent1Ms : sent2Ms,
                            ],
                            "references": [
                                "channelMap": ["32520001": ["title": "Monitor Alerts"]],
                                "channelLogMap": [
                                    "9": ["id": "9", "channelId": "32520001", "seq": 1, "type": 0,
                                          "sentAt": sent1Ms, "text": "장애 확인 스레드"],
                                ],
                            ],
                        ],
                    ]
                } else {
                    payload = [
                        "header": ["isSuccessful": true],
                        "result": [
                            "content": [
                                "hasPrev": false,
                                "logs": [
                                    ["id": "10", "channelId": threadId, "seq": 1, "type": 0, "senderId": "3507001", "sentAt": sent1Ms, "text": "장애 확인 스레드"],
                                    ["id": "11", "channelId": threadId, "seq": 2, "type": 10, "senderId": "999888", "senderName": "박리드", "sentAt": sent2Ms, "text": #"{"type":0,"text":"수정 반영되었습니다"}"#],
                                    ["id": "12", "channelId": threadId, "seq": 3, "type": 1, "senderId": "999888", "sentAt": sent2Ms, "text": #"{"type":"joinMember","joinMember":{"host":"999888","members":["41","42"]}}"#],
                                    ["id": "13", "channelId": threadId, "seq": 4, "type": 1, "senderId": "999888", "sentAt": sent2Ms, "text": #"{"type":"createChannel","createChannel":{"host":"999888"}}"#],
                                    ["id": "14", "channelId": threadId, "seq": 5, "type": 0, "senderId": "999888", "senderName": "박리드", "sentAt": sent2Ms, "text": #"{"type":"joinMember","example":true}"#],
                                ],
                            ],
                        ],
                    ]
                }
                let data = try JSONSerialization.data(withJSONObject: payload)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, data)
            }
            defer { StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: urlSession,
                clock: clock,
                scheduler: FakeScheduler(clock: FakeClock()), callbackQueue: nil
            )
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: enricher,
                settingsStore: InMemorySettingsStore(),
                memberIdProvider: { "3507001" },
                clock: clock, monotonicClock: clock,
                calendar: StubCalendar(),
                scheduler: scheduler,
                callbackQueue: nil,
                safetyPollInterval: 60.0
            )
            let emitted = LockedArray<DoorayNotification>()
            let (emittedStream, emittedSink) = AsyncStream<Void>.makeStream()
            defer { emittedSink.finish() }
            watcher.onNotifications = { items in
                for item in items { emitted.append(item) }
                if !items.isEmpty { emittedSink.yield(()) }
            }
            watcher.start()
            defer { watcher.stop() }
            watcher.seedThreadCandidates([threadId])

            let trackDeadline = Date().addingTimeInterval(30)
            while watcher.trackedThreadIdsForTesting.isEmpty && Date() < trackDeadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try #require(watcher.trackedThreadIdsForTesting == [threadId])

            phase.value = 2
            scheduler.advance(by: 60, drain: watcher.flushForTesting)

            var emittedIter = emittedStream.makeAsyncIterator()
            while emitted.elements.count < 2 {
                guard await emittedIter.next() != nil else { break }
            }

            #expect(emitted.elements.map(\.cleanBody) == ["수정 반영되었습니다", #"{"type":"joinMember","example":true}"#])
            let reply = try #require(emitted.elements.first)
            #expect(reply.channelId == threadId)
            #expect(reply.sender == "박리드")
            #expect(reply.cleanBody == "수정 반영되었습니다")
            #expect(reply.priority == .group)
            #expect(reply.thread?.parentChannelId == "32520001")
            #expect(reply.thread?.topic == "장애 확인 스레드")
            #expect(emitted.elements.map(\.channelSeq) == [2, 5])
            #expect(Set(watcher.recentNotifications.map(\.cleanBody)) == Set(emitted.elements.map(\.cleanBody)))
        }
    }

    @Test("Promotes thread attachment mentions and emits a rapid second reply")
    func threadAttachmentMentionAndRapidSecondReply() throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_250_000))
        let scheduler = FakeScheduler(clock: clock)
        let settings = InMemorySettingsStore(initial: SettingsSnapshot(mentionKeywords: ["@김개발"]))
        let logsFetcher = StubLogsFetcher()

        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: logsFetcher,
            settingsStore: settings,
            memberIdProvider: { "1001" },
            clock: clock, monotonicClock: clock,
            calendar: StubCalendar(),
            scheduler: scheduler,
            callbackQueue: nil
        )
        let emitted = LockedArray<DoorayNotification>()
        watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
        }
        let threadId = "44830999"
        let t0 = clock.now()
        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(threadId, seq: 1, readSeq: 1, at: t0, parent: "개발방", topic: "스레드 시작"))
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        // Reply #1 arrives at t0+2s; rapid reply #2 arrives at t0+5s with a different body & attachment mention
        let mentionAtt = NotificationAttachment(title: "릴리즈 태스크", text: "@김개발 리뷰 요청", titleLink: nil, colorHex: nil)
        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(
            threadId, seq: 3, readSeq: 1, at: t0.addingTimeInterval(5), parent: "개발방", topic: "스레드 시작",
            entries: [
                DoorayChannelLogEntry(id: "m2", channelId: threadId, seq: 2, type: 0, senderId: "2002", senderName: "박리드", sentAt: t0.addingTimeInterval(2), text: "첫 번째 답글", isBotMessage: false, attachment: nil),
                DoorayChannelLogEntry(id: "m3", channelId: threadId, seq: 3, type: 0, senderId: "3003", senderName: "이디자인", sentAt: t0.addingTimeInterval(5), text: "두 번째 다른 답글", isBotMessage: false, attachment: mentionAtt),
            ]
        ))
        scheduler.advance(by: 60, drain: watcher.flushForTesting)

        #expect(emitted.elements.map(\.cleanBody) == ["첫 번째 답글", "두 번째 다른 답글"])
        #expect(emitted.elements.map(\.priority) == [.group, .mention])
    }

    @Test("The safety timer is disarmed while no thread is tracked, and again once the last one expires")
    func idleTimerDisarmAndTTLPrune() throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_260_000))
        let scheduler = FakeScheduler(clock: clock)
        let settings = InMemorySettingsStore()
        let logsFetcher = StubLogsFetcher()
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: logsFetcher,
            settingsStore: settings,
            memberIdProvider: { "1001" },
            clock: clock, monotonicClock: clock,
            calendar: StubCalendar(),
            scheduler: scheduler,
            callbackQueue: nil,
            minPollCooldown: 10.0,
            safetyPollInterval: 60.0,
            threadTTL: 300.0
        )
        let emitted = LockedArray<DoorayNotification>()
        watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
        }
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        // No tracked threads -> safety timer is not active
        #expect(scheduler.pendingCount == 0)

        let threadB = "55010002"
        let t0 = clock.now()
        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(threadB, seq: 1, readSeq: 1, at: t0, parent: "방B", topic: "스레드B 시작"))
        watcher.seedThreadCandidates([threadB])
        watcher.flushForTesting()
        #expect(scheduler.pendingCount == 1)

        logsFetcher.setThreadSnapshot(threadWatcherSnapshot(
            threadB, seq: 2, readSeq: 1, at: t0.addingTimeInterval(3), parent: "방B", topic: "스레드B 시작",
            entries: [
                DoorayChannelLogEntry(id: "m2", channelId: threadB, seq: 2, type: 0, senderId: "2002", senderName: "박리드", sentAt: t0.addingTimeInterval(3), text: "확인", isBotMessage: false, attachment: nil),
            ]
        ))
        scheduler.advance(by: 60.0, drain: watcher.flushForTesting)
        #expect(emitted.elements.count == 1)
        logsFetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: []))

        // Advance past threadTTL (300s) -> next safety poll prunes expired threadB and disarms safety timer
        clock.advance(by: 350.0)
        scheduler.advance(by: 60.0, drain: watcher.flushForTesting)
        #expect(watcher.trackedThreadCountForTesting == 0)
        #expect(scheduler.pendingCount == 0)
    }

    @Test("Thread details admit candidates found later, resolve member names, emit file replies, and sync remote reads")
    func candidateDiscoveryAuthorResolutionFileReplyAndRemoteReadSync() throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_796_290_000))
        let scheduler = FakeScheduler(clock: clock)
        let settings = InMemorySettingsStore()
        let logsFetcher = StubLogsFetcher()

        let threadA = "7101001"
        let threadB = "7101002"
        let threadC = "7101003"
        let t0 = clock.now()

        // Existing unread threadA on startup must be baselined WITHOUT replaying
        logsFetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadA,
                    parentChannelId: "5001",
                    parentChannelTitle: "[팀] 서비스 배포",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "6001",
                    rootMessageText: "repo 서버 반영 확인",
                    title: nil,
                    seq: 2,
                    readSeq: 1,
                    unreadCount: 1,
                    updatedAt: t0.addingTimeInterval(-30),
                    recentEntries: [
                        DoorayChannelLogEntry(id: "a2", channelId: threadA, seq: 2, type: 0, senderId: "2002", senderName: nil, sentAt: t0.addingTimeInterval(-30), text: "이전 답글", isBotMessage: false, attachment: nil),
                    ]
                )
            ])
        )
        logsFetcher.setMemberNames([
            "2002": "[외부] 9팀 박리드",
            "3003": "이디자인",
            "4004": "최담당",
        ])

        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: logsFetcher,
            settingsStore: settings,
            memberIdProvider: { "1001" },
            clock: clock, monotonicClock: clock,
            calendar: StubCalendar(),
            scheduler: scheduler,
            callbackQueue: nil,
            minPollCooldown: 2.0,
            safetyPollInterval: 60.0
        )
        let emitted = LockedArray<DoorayNotification>()
        let readSyncs = LockedArray<(String, Int64)>()
        watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
        }
        watcher.onThreadReadThrough = { chId, seq, _, _ in
            readSyncs.append((chId, seq))
        }

        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        #expect(logsFetcher.threadFeedCount() == 1)
        #expect(emitted.elements.isEmpty)
        #expect(watcher.trackedThreadIdsForTesting == [threadA])
        // Baseline populates recentNotifications for on-demand "다시보기" WITHOUT emitting to board
        #expect(watcher.recentNotifications.count == 1)
        #expect(watcher.recentNotifications.first?.channelId == threadA)
        #expect(watcher.recentNotifications.first?.sender == "[외부] 9팀 박리드")
        #expect(watcher.recentNotifications.first?.cleanBody == "이전 답글")

        // 1. Reply in threadA (missing senderName -> resolved via resolveMemberNames, preserving "참고:" body)
        //    AND brand-new threadB, first seen as a candidate, with DM opponentId parent + image file reply
        clock.advance(by: 5.0)
        let t1 = clock.now()
        logsFetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadA,
                    parentChannelId: "5001",
                    parentChannelTitle: "[팀] 서비스 배포",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "6001",
                    rootMessageText: "repo 서버 반영 확인",
                    title: nil,
                    seq: 3,
                    readSeq: 1,
                    unreadCount: 2,
                    updatedAt: t1,
                    recentEntries: [
                        DoorayChannelLogEntry(id: "a3", channelId: threadA, seq: 3, type: 0, senderId: "2002", senderName: nil, sentAt: t1, text: "참고: 굿", isBotMessage: false, attachment: nil),
                    ]
                ),
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadB,
                    parentChannelId: "5002",
                    parentChannelTitle: nil,
                    parentChannelOpponentId: "4004",
                    parentChannelLogId: "6002",
                    rootMessageText: "점검 화면 공유",
                    title: nil,
                    seq: 1,
                    readSeq: 0,
                    unreadCount: 1,
                    updatedAt: t1,
                    recentEntries: [
                        DoorayChannelLogEntry(id: "b1", channelId: threadB, seq: 1, type: 0, senderId: "3003", senderName: nil, sentAt: t1, text: "", isBotMessage: false, attachment: nil, fileName: "screen.png", isImageFile: true),
                    ]
                ),
            ])
        )
        watcher.seedThreadCandidates([threadB])
        watcher.flushForTesting()

        // Zero extra per-channel /logs requests because recentEntries covered all seqs
        #expect(logsFetcher.fetchCount(for: threadA) == 0)
        #expect(logsFetcher.fetchCount(for: threadB) == 0)
        #expect(emitted.elements.count == 2)

        let replyA = try #require(emitted.elements.first(where: { $0.channelId == threadA }))
        #expect(replyA.sender == "[외부] 9팀 박리드")
        #expect(replyA.cleanBody == "참고: 굿")
        #expect(replyA.title == "[팀] 서비스 배포 | repo 서버 반영 확인")

        let replyB = try #require(emitted.elements.first(where: { $0.channelId == threadB }))
        #expect(replyB.sender == "이디자인")
        #expect(replyB.cleanBody == "[사진] screen.png")
        #expect(replyB.title == "최담당 | 점검 화면 공유")

        // 2. Gap backfill when recentEntries misses earlier replies (threadC: prevSeq=1 -> seq=4, recentEntries only has seq=4)
        clock.advance(by: 5.0)
        let t2 = clock.now()
        logsFetcher.setPage(
            DoorayChannelLogsPage(
                entries: [
                    DoorayChannelLogEntry(id: "c2", channelId: threadC, seq: 2, type: 0, senderId: "2002", senderName: nil, sentAt: t2.addingTimeInterval(-1), text: "중간 답글", isBotMessage: false, attachment: nil),
                    DoorayChannelLogEntry(id: "c3", channelId: threadC, seq: 3, type: 0, senderId: "3003", senderName: nil, sentAt: t2, text: "최신 답글", isBotMessage: false, attachment: nil),
                ],
                hasPrev: false
            ),
            for: threadC
        )
        logsFetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadA,
                    parentChannelId: "5001",
                    parentChannelTitle: "[팀] 서비스 배포",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "6001",
                    rootMessageText: "repo 서버 반영 확인",
                    title: nil,
                    seq: 3,
                    readSeq: 3, // Read on another device
                    unreadCount: 0,
                    updatedAt: t2,
                    recentEntries: []
                ),
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadC,
                    parentChannelId: "5001",
                    parentChannelTitle: "[팀] 서비스 배포",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "6003",
                    rootMessageText: "다중 답글 스레드",
                    title: nil,
                    seq: 1,
                    readSeq: 1,
                    unreadCount: 0,
                    updatedAt: t1,
                    recentEntries: []
                ),
            ])
        )
        // Looking up threadC also reports threadA's remote read, and baselines threadC at seq=1
        watcher.seedThreadCandidates([threadC])
        watcher.flushForTesting()

        #expect(readSyncs.elements.count == 1)
        #expect(readSyncs.elements[0].0 == threadA)
        #expect(readSyncs.elements[0].1 == 3)

        // Advance threadC from seq 1 to seq 3 with only seq 3 in recentEntries -> backfills via fetchRecentChannelLogs!
        clock.advance(by: 60.0)
        logsFetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadC,
                    parentChannelId: "5001",
                    parentChannelTitle: "[팀] 서비스 배포",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "6003",
                    rootMessageText: "다중 답글 스레드",
                    title: nil,
                    seq: 3,
                    readSeq: 1,
                    unreadCount: 2,
                    updatedAt: clock.now(),
                    recentEntries: [
                        DoorayChannelLogEntry(id: "c3", channelId: threadC, seq: 3, type: 0, senderId: "3003", senderName: nil, sentAt: t2, text: "최신 답글", isBotMessage: false, attachment: nil),
                    ]
                ),
            ])
        )
        scheduler.advance(by: 60.0)
        watcher.flushForTesting()

        #expect(logsFetcher.fetchCount(for: threadC) == 1)
        let cReplies = emitted.elements.filter { $0.channelId == threadC }.sorted { ($0.channelSeq ?? 0) < ($1.channelSeq ?? 0) }
        #expect(cReplies.count == 2)
        #expect(cReplies[0].sender == "[외부] 9팀 박리드")
        #expect(cReplies[0].cleanBody == "중간 답글")
        #expect(cReplies[1].sender == "이디자인")
        #expect(cReplies[1].cleanBody == "최신 답글")
    }

    enum SessionScenario: CaseIterable { case signedIn, signedOut, noTenant }

    @Test("A failed attempt is reported as signed out only while Messenger has no session", arguments: SessionScenario.allCases)
    func failedAttemptReportsMissingSession(scenario: SessionScenario) {
        let host = "example.invalid"
        let clock = FakeClock()
        let scheduler = FakeScheduler(clock: clock)
        let monitor = ServerConnectionMonitor(scheduler: scheduler)
        let stream = SocketStub()
        let hasSession = LockedBox(scenario == .signedIn)
        let askedHosts = LockedArray<String>()
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: StubLogsFetcher(), settingsStore: InMemorySettingsStore(), memberIdProvider: { nil },
            clock: clock, monotonicClock: clock, scheduler: scheduler, callbackQueue: nil,
            eventStream: stream, apiHostProvider: { scenario == .noTenant ? nil : host }, accountGenerationProvider: { 1 },
            connectionMonitor: monitor,
            hasSession: {
                askedHosts.append($0)
                return hasSession.value
            }
        )
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()
        if scenario == .noTenant {
            // Without a tenant there is no socket to attempt.
            #expect(stream.receiver.value == nil)
            #expect(monitor.currentStatus == .signedOut)
            return
        }
        #expect(monitor.currentStatus == .connecting)

        stream.receiver.value?(.connectFailed)
        watcher.flushForTesting()
        #expect(askedHosts.elements == [host])
        #expect(monitor.currentStatus == (scenario == .signedIn ? .connecting : .signedOut))
        scheduler.advance(by: 10, drain: watcher.flushForTesting)
        #expect(monitor.currentStatus == (scenario == .signedIn ? .reconnecting : .signedOut))

        // The next attempt after the user signs in still fails, but no longer for want of a session.
        hasSession.value = true
        stream.receiver.value?(.connectFailed)
        watcher.flushForTesting()
        #expect(monitor.currentStatus == .reconnecting)
    }

    @Test("A socket stopped while the display sleeps is not reported as a lost connection, a lost one is")
    func displaySleepIsNotReconnecting() {
        let h = RoomFeedHarness()
        let stream = SocketStub()
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: StubLogsFetcher(), settingsStore: InMemorySettingsStore(), memberIdProvider: { nil },
            clock: h.clock, monotonicClock: h.clock, scheduler: h.scheduler, callbackQueue: nil,
            eventStream: stream, apiHostProvider: { RoomFeedHarness.host }, accountGenerationProvider: { 1 },
            connectionMonitor: h.monitor
        )
        // The room list answers for the connection, as in the app.
        watcher.onRoomSyncSignal = { [sync = h.sync] signal, tenantHost, _ in
            sync.handle(signal, tenantHost: tenantHost, connectedAccountGeneration: 1)
        }
        h.fetcher.directory.value = [h.room("101", title: "배포 알림")]
        func settle() {
            watcher.flushForTesting()
            h.sync.flushForTesting()
        }
        func connect() {
            stream.receiver.value?(.connected(memberId: RoomFeedHarness.viewer))
            settle()
        }
        watcher.start()
        defer { watcher.stop() }
        settle()
        connect()
        #expect(h.monitor.currentStatus == .connected)
        let changes = LockedArray<ServerConnectionStatus>()
        h.monitor.onStatusChanged = { changes.append($0) }

        watcher.setDisplaySleeping(true)
        settle()
        #expect(stream.receiver.value == nil)
        h.scheduler.advance(by: 60, drain: settle)
        #expect(changes.elements.isEmpty)

        watcher.setDisplaySleeping(false)
        settle()
        connect()
        h.scheduler.advance(by: 60, drain: settle)
        #expect(changes.elements.isEmpty)

        stream.receiver.value?(.disconnected)
        settle()
        h.scheduler.advance(by: 10, drain: settle)
        #expect(changes.elements == [.reconnecting])
    }
}
