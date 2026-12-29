@testable import DoorayBoardAdapters
@testable import DoorayBoardCore
import Foundation
import SQLite3
import Testing

@Suite("Thread & Adapter Resilience Contract Tests", .serialized)
struct ThreadAndAdapterResilienceTests {

    @Test("Confirmation of the same read retires unsequenced deliveries but preserves explicit replay")
    func confirmedReadPreservesExplicitReplay() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let title = "개발팀 | 첫 댓글"
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "개발팀", topic: "첫 댓글")
        let known = DoorayNotification(recId: 0, title: title, subtitle: nil, body: "Sequenced reply",
                                       deliveredDate: h.clock.now(), isTest: false,
                                       channelId: thread.channelId, thread: thread, channelSeq: 5)
        let unknown = threadWatcherOSNotification(thread.channelId, title: title, body: "OS only", at: h.clock.now())
        board.showBatch([known, unknown], bypassFilter: false)
        let partial = LockedArray<Int64>()
        let confirmed = LockedArray<Int64>()
        h.watcher.onThreadReadThrough = { id, seq, host, _ in
            partial.append(seq)
            board.markThreadRead(channelId: id, through: seq, tenantHost: host)
        }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
            confirmed.append(seq)
            board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
        }
        h.setFeed(5, read: 3)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        h.fetcher.deferFeed(true)
        h.setFeed(5, read: 5)
        stream.send(.read(channelId: thread.channelId, through: 5))
        h.watcher.flushForTesting()
        #expect(partial.elements == [5])
        #expect(confirmed.elements.isEmpty)
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [unknown.id])
        board.show(known)
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [unknown.id])

        board.replayNotification(id: known.id)
        #expect(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) == [known.id, unknown.id])
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(confirmed.elements == [5])
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [known.id])
        #expect(board.snapshot.dailyHandledCount == 2)

        // Exercise the advancing receipt even if the same-sequence assertion failed.
        board.replayNotification(id: known.id)
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [known.id])
        stream.send(.read(channelId: thread.channelId, through: 6))
        h.watcher.flushForTesting()
        #expect(partial.elements == [5, 6])
        #expect(board.snapshot.cards.isEmpty)
    }

    enum LateVIPFilter: CaseIterable {
        case priority, keyword, hiddenParent, read, notVIP
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], LateVIPFilter.allCases)
    func lateVIPConfirmationRecoversMatchedUnreadReply(mode: DisplayMode, filter: LateVIPFilter) throws {
        let stream = Events()
        let settings = MemSettings(SettingsSnapshot(
            displayMode: mode, filterMode: .dmAndMentionOnly,
            hiddenChannelTitles: filter == .hiddenParent ? ["개발팀"] : [],
            vipChannelTitles: filter == .notVIP ? [] : ["개발팀"],
            mutedKeywords: filter == .priority ? [] : ["배포"]
        ))
        let h = WatcherHarness(stream: stream, settings: settings)
        defer { h.watcher.stop() }
        let engine = BoardEngine(
            clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler
        )
        let events = LockedArray<String>()
        let shownBanners = LockedArray<UUID>()
        h.watcher.onThreadsConfirmed = { threads, tenantHost, accountGeneration in
            for case .showBanner(let item) in engine.confirmThreads(
                threads, tenantHost: tenantHost, accountGeneration: accountGeneration
            ) {
                shownBanners.append(item.id)
            }
            if threads.contains(where: { $0.channelId == "9101" && $0.parentRoom == "개발팀" && $0.topic == "운영" }) {
                events.append("confirmed")
            }
        }
        h.watcher.onDeliveryMatched = { reply, id in
            events.append("matched \(reply.channelSeq ?? 0) to \(id)")
            for case .showBanner(let item) in engine.correlateReply(reply, with: id) {
                shownBanners.append(item.id)
            }
        }
        let emitted = h.emitted
        h.watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
            engine.showBatch(items)
        }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        h.clock.advance(by: 1)
        let now = h.clock.now()
        let os = threadWatcherOSNotification(
            "9101", title: "개발팀 | 운영", body: "김개발: 배포 결과를 공유합니다.", at: now
        )
        engine.show(os)
        try #require(engine.visibleCount == 0 && engine.snapshot.recentNotifications.isEmpty)
        h.watcher.recordOSNotificationDelivered(os)
        if filter == .read {
            engine.markThreadRead(channelId: "9101", through: 1)
        }
        let reply = h.entry(1, body: "배포 결과를 공유합니다.", at: now.addingTimeInterval(-0.1))
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9101", seq: 1, readSeq: 0, at: now, topic: "운영", entries: [reply]))
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()

        try #require(events.elements == ["confirmed", "matched 1 to \(os.id)"])
        #expect(emitted.elements.isEmpty)
        let admitted = filter == .priority || filter == .keyword
        let expectedIDs = admitted ? [os.id] : []
        let visible = mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.id) == expectedIDs)
        #expect(shownBanners.elements == (mode == .banner ? expectedIDs : []))
        let history = engine.snapshot.recentNotifications
        #expect(history.map(\.id) == expectedIDs)
        if admitted {
            let delivered = try #require(history.first)
            #expect(!delivered.hasDirectMemberMention)
            #expect(delivered.deliveredDate == now)
            #expect(delivered.thread?.parentRoom == "개발팀")
            #expect(delivered.channelSeq == 1)
        }
    }

    enum KeywordMuteDelivery: CaseIterable {
        case osFirstDirect, serverFirstDirect, osFirstOtherMember, serverFirstOtherMember
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], KeywordMuteDelivery.allCases)
    func confirmedDirectMentionBypassesKeywordMuteInEitherDeliveryOrder(
        mode: DisplayMode, delivery: KeywordMuteDelivery
    ) throws {
        let osFirst = delivery == .osFirstDirect || delivery == .osFirstOtherMember
        let mentionsViewer = delivery == .osFirstDirect || delivery == .serverFirstDirect
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let settings = MemSettings(SettingsSnapshot(displayMode: mode, mutedKeywords: ["draft"]))
        let engine = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler)
        let matches = LockedArray<UUID>()
        let emissions = h.emitted
        h.watcher.onThreadsConfirmed = { _ = engine.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
        h.watcher.onDeliveryMatched = { reply, id in
            matches.append(id)
            _ = engine.correlateReply(reply, with: id)
        }
        h.watcher.onNotifications = { items in
            for item in items { emissions.append(item) }
            engine.showBatch(items)
        }

        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.clock.advance(by: 1)
        let now = h.clock.now()
        let os = threadWatcherOSNotification("9101", title: "개발팀 | 첫 댓글", body: "Sender: draft review", at: now)
        let serverDate = now.addingTimeInterval(-0.1)
        let reply = DoorayChannelLogEntry(
            id: "80", channelId: "9101", seq: 1, type: 0, senderId: "12", senderName: "Sender",
            sentAt: serverDate, text: "draft review", isBotMessage: false, attachment: nil,
            channelLogId: "80", mentionedMemberIds: mentionsViewer ? ["42"] : ["43"]
        )
        if osFirst {
            engine.show(os)
            try #require(engine.visibleCount == 0 && engine.snapshot.recentNotifications.isEmpty)
            h.watcher.recordOSNotificationDelivered(os)
        }
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9101", seq: 1, readSeq: 0, at: now, entries: [reply],
                                                         following: !mentionsViewer, viewerId: "42"))
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        if !osFirst {
            try #require(emissions.elements.count == 1)
            engine.show(os)
        } else {
            try #require(matches.elements == [os.id] && emissions.elements.isEmpty)
        }

        let visible = mode == .banner ? engine.bannerNotifications : engine.snapshot.cards.flatMap(\.messages)
        #expect(visible.map(\.priority) == (mentionsViewer ? [.mention] : []))
        #expect(engine.snapshot.recentNotifications.map(\.id) == visible.map(\.id))
        if mentionsViewer {
            let message = try #require(visible.first)
            #expect(message.id == (osFirst ? os.id : emissions.elements.first?.id))
            #expect(message.deliveredDate == (osFirst ? now : serverDate))
            #expect(message.channelLogId == "80" && message.channelSeq == 1)
        }
    }

    @Test(arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func vipParentConfirmationRespectsReadWithoutServerMatch(mode: DisplayMode, alreadyRead: Bool) throws {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let engine = BoardEngine(
            clock: h.clock, calendar: StubCal(),
            settingsStore: MemSettings(SettingsSnapshot(
                displayMode: mode, filterMode: .dmAndMentionOnly, vipChannelTitles: ["개발팀"]
            )),
            scheduler: h.scheduler
        )
        let confirmations = LockedArray<ThreadIdentity>()
        let matches = LockedArray<UUID>()
        let shownBanners = LockedArray<UUID>()
        let confirmedVisibleCounts = LockedArray<Int>()
        h.watcher.onThreadsConfirmed = { threads, host, _ in
            for thread in threads { confirmations.append(thread) }
            for case .showBanner(let item) in engine.confirmThreads(threads, tenantHost: host) {
                shownBanners.append(item.id)
            }
            confirmedVisibleCounts.append(engine.visibleCount)
        }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
            engine.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
        }
        h.watcher.onDeliveryMatched = { reply, id in
            matches.append(id)
            for case .showBanner(let item) in engine.correlateReply(reply, with: id) {
                shownBanners.append(item.id)
            }
        }
        let emitted = h.emitted
        h.watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
            engine.showBatch(items)
        }

        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        let now = h.clock.now()
        let os = threadWatcherOSNotification(
            "9101", title: "개발팀 | 운영", body: "김개발: 배포 결과를 공유합니다.", at: now
        )
        engine.show(os)
        h.watcher.recordOSNotificationDelivered(os)
        try #require(engine.visibleCount == 0 && engine.snapshot.recentNotifications.isEmpty)

        // A verified detail can identify the parent without returning any reply to match.
        let readSeq: Int64 = alreadyRead ? 1 : 0
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9101", seq: readSeq, readSeq: readSeq, at: now, topic: "운영"))
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        let identity = ThreadIdentity(channelId: "9101", parentRoom: "개발팀", topic: "운영")
        try #require(confirmations.elements == [identity])
        try #require(matches.elements.isEmpty && emitted.elements.isEmpty)
        if alreadyRead {
            #expect(confirmedVisibleCounts.elements == [0])
            #expect(shownBanners.elements.isEmpty)
            #expect(engine.snapshot.recentNotifications.isEmpty)
            #expect(engine.visibleCount == 0)
            return
        }
        #expect(engine.visibleCount == 1)
        #expect(engine.snapshot.recentNotifications.map(\.id) == [os.id])
        #expect(engine.snapshot.recentNotifications.first?.thread == identity)
        if mode == .banner {
            #expect(shownBanners.elements == [os.id])
        } else {
            #expect(engine.snapshot.cards.first?.isVIP == true)
        }

        // A later correlation must update history without reopening a dismissed notification.
        engine.dismissVisible()
        let reply = h.entry(1, body: "배포 결과를 공유합니다.", at: now)
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9101", seq: 1, readSeq: 0, at: now, topic: "운영", entries: [reply]))
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        try #require(matches.elements == [os.id] && emitted.elements.isEmpty)
        #expect(engine.visibleCount == 0)
        #expect(engine.snapshot.recentNotifications.map(\.id) == [os.id])
        #expect(engine.snapshot.recentNotifications.first?.deliveredDate == now)
        #expect(engine.snapshot.recentNotifications.first?.channelSeq == 1)
        #expect(shownBanners.elements == (mode == .banner ? [os.id] : []))
    }

    private struct StubCal: CalendarPort {
        let calendar: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
            return cal
        }()
    }

    private struct StubResolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    private final class MemSettings: @unchecked Sendable, SettingsStorePort {
        private let lock = NSLock()
        private var current: SettingsSnapshot
        init(_ initial: SettingsSnapshot = SettingsSnapshot()) { self.current = initial }
        func load() -> SettingsSnapshot { lock.withLock { current } }
        func save(_ snapshot: SettingsSnapshot) { lock.withLock { current = snapshot } }
        @discardableResult
        func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
            lock.withLock {
                mutate(&current)
                return current
            }
        }
    }

    private final class MockLogsFetcher: @unchecked Sendable, ChannelLogsFetching {
        private let lock = NSLock()
        private var pagesByChannel: [String: DoorayChannelLogsPage] = [:]
        private var threadSnapshot: DoorayThreadChannelsSnapshot?
        private var failThreadFeed = false
        private var threadFeedCount = 0
        private var memberNames: [String: String] = [:]
        private var holdPages = false
        private var holdNames = false
        private var feeds: [@Sendable (DoorayThreadChannelsSnapshot?) -> Void] = []
        private var holdFeed = false

        func deferFeed(_ enabled: Bool) {
            lock.withLock { holdFeed = enabled }
        }

        func resolveFeed() {
            let (completion, snapshot) = lock.withLock {
                (feeds.isEmpty ? nil : feeds.removeFirst(), threadSnapshot)
            }
            completion?(snapshot)
        }
        private var pages: [(String, Int, @Sendable (DoorayChannelLogsPage?) -> Void)] = []
        private var names: [@Sendable ([String: String]) -> Void] = []

        func deferLookups(logs: Bool = false, members: Bool = false) {
            lock.withLock {
                holdPages = logs
                holdNames = members
            }
        }

        func pendingPages() -> [(String, Int)] { lock.withLock { pages.map { ($0.0, $0.1) } } }

        func resolvePage(_ page: DoorayChannelLogsPage?, for channelId: String) {
            let completion = lock.withLock {
                pages.firstIndex(where: { $0.0 == channelId }).map { pages.remove(at: $0).2 }
            }
            completion?(page)
        }

        func resolveNames(_ names: [String: String]) {
            let completions = lock.withLock {
                let completions = self.names
                self.names.removeAll()
                return completions
            }
            for completion in completions { completion(names) }
        }

        func setThreadSnapshot(_ snap: DoorayThreadChannelsSnapshot?, fail: Bool = false) {
            lock.withLock {
                threadSnapshot = snap
                failThreadFeed = fail
            }
        }

        func setPage(_ page: DoorayChannelLogsPage?, for channelId: String) {
            lock.withLock {
                if let page { pagesByChannel[channelId] = page }
                else { pagesByChannel.removeValue(forKey: channelId) }
            }
        }

        func setMemberNames(_ names: [String: String]) {
            lock.withLock { memberNames = names }
        }

        func feedPollCount() -> Int { lock.withLock { threadFeedCount } }

        func fetchRecentChannelLogs(
            channelId: String,
            limit: Int,
            bypassLogCache: Bool,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            requestedLogChannels.append(channelId)
            let deferred = lock.withLock {
                guard holdPages else { return false }
                pages.append((channelId, limit, completion))
                return true
            }
            if !deferred {
                completion(lock.withLock { pagesByChannel[channelId] })
            }
        }

        let requestedLogChannels = LockedArray<String>()
        let requestedChannels = LockedArray<[String]>()
        let requestedDetailHosts = LockedArray<String?>()
        func fetchThreadChannels(
            channelIds: [String], expectedHost: String?,
            completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
        ) {
            requestedChannels.append(channelIds)
            if !channelIds.isEmpty { requestedDetailHosts.append(expectedHost) }
            let (deferred, result) = lock.withLock {
                threadFeedCount += 1
                if holdFeed { feeds.append(completion) }
                return (holdFeed, failThreadFeed ? nil : threadSnapshot)
            }
            if !deferred { completion(result) }
        }

        func resolveMemberNames(memberIds: Set<String>, completion: @escaping @Sendable ([String: String]) -> Void) {
            let deferred = lock.withLock {
                guard holdNames else { return false }
                names.append(completion)
                return true
            }
            if !deferred {
                completion(lock.withLock { memberNames.filter { memberIds.contains($0.key) } })
            }
        }
    }

    private struct WatcherHarness {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler: FakeScheduler
        let readClock: ReadClock
        let fetcher = MockLogsFetcher()
        let watcher: DoorayThreadReplyWatcher
        let emitted = LockedArray<DoorayNotification>()
        let reads = LockedArray<String>()
        let partialReads = LockedArray<Int64>()
        let logger = StubLogger()

        init(
            lowPower: Bool = false, stream: (any ThreadEventStreaming)? = nil, settings: MemSettings = MemSettings(),
            apiHostProvider: (@Sendable () -> String?)? = nil,
            accountGenerationProvider: (@Sendable () -> UInt64)? = nil,
            callbackQueue: DispatchQueue? = nil,
            activeChannelIdProvider: @escaping @Sendable () -> String? = { nil },
            clockNotifications: NotificationCenter = NotificationCenter(),
            schedulerClock: FakeClock? = nil, minPollCooldown: TimeInterval = 0
        ) {
            scheduler = FakeScheduler(clock: schedulerClock ?? clock)
            readClock = ReadClock(clock: clock, notificationCenter: clockNotifications, elapsed: clock.elapsed)
            watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher, settingsStore: settings, memberIdProvider: { nil },
                activeChannelIdProvider: activeChannelIdProvider, clock: clock, monotonicClock: clock, readClock: readClock,
                calendar: StubCal(), scheduler: scheduler,
                logger: logger, callbackQueue: callbackQueue, minPollCooldown: minPollCooldown, initialLowPowerMode: lowPower,
                eventStream: stream, apiHostProvider: apiHostProvider, accountGenerationProvider: accountGenerationProvider
            )
            let emitted = self.emitted
            let reads = self.reads
            let partialReads = self.partialReads
            watcher.onNotifications = { for item in $0 { emitted.append(item) } }
            watcher.onThreadRead = { id, _, _, _, _, _ in reads.append(id) }
            watcher.onThreadReadThrough = { _, seq, _, _ in partialReads.append(seq) }
        }

        func entry(_ seq: Int64, channel: String = "9101", sender: String? = "김개발", body: String? = nil, at: Date? = nil) -> DoorayChannelLogEntry {
            DoorayChannelLogEntry(
                id: "m\(seq)", channelId: channel, seq: seq, type: 0, senderId: "12", senderName: sender,
                sentAt: at ?? clock.now(), text: body ?? "답글 \(seq)", isBotMessage: false, attachment: nil
            )
        }

        func setFeed(_ seq: Int64, read: Int64, entries: [DoorayChannelLogEntry] = [], viewerId: String? = nil) {
            fetcher.setThreadSnapshot(
                threadWatcherSnapshot("9101", seq: seq, readSeq: read, at: clock.now(), entries: entries, viewerId: viewerId)
            )
        }

        func start() {
            watcher.start()
            watcher.flushForTesting()
        }

        func poll() {
            watcher.recordThreadsOverviewUnreadDecreased()
            watcher.flushForTesting()
            scheduler.advance(by: 1.5)
            watcher.flushForTesting()
        }
    }

    private final class Events: ThreadEventStreaming, @unchecked Sendable {
        let sinks = LockedArray<@Sendable (ThreadSocketEvent) -> Void>()
        let stops = LockedArray<Bool>()
        func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) { sinks.append(receive) }
        func stop() { stops.append(true) }
        func send(_ event: ThreadSocketEvent) { sinks.elements.last?(event) }
    }

    @Test(arguments: [1, 6])
    func summaryRequestIncludesQualifyingMessagesBehindAcknowledgments(ackCount: Int) async throws {
        let h = WatcherHarness()
        let board = BoardEngine(clock: h.clock, calendar: StubCal(),
                                settingsStore: MemSettings(SettingsSnapshot(displayMode: .dedicatedBoard,
                                                                           enableOnDeviceSummary: true)),
                                scheduler: h.scheduler)
        let substantive = ["Reserve the release slot for Thursday at noon.",
                           "Send the migration checklist to the release reviewer."]
        let bodies = substantive + Array(repeating: "확인", count: ackCount)
        let messages = bodies.enumerated().map { index, body in
            DoorayNotification(recId: Int64(index + 1), title: "Release Planning", subtitle: nil,
                               body: body, sender: "Sender", cleanBody: body, priority: .group,
                               deliveredDate: h.clock.now().addingTimeInterval(TimeInterval(index)),
                               isTest: false, channelId: "9101")
        }
        let requests = board.showBatch(messages).compactMap { effect -> (ChannelCard, String)? in
            if case let .requestCardSummary(card, fingerprint) = effect { return (card, fingerprint) }
            return nil
        }
        let (card, fingerprint) = try #require(requests.last)
        try #require(CardSummaryPolicy.shouldSummarize(card))
        try #require(card.messages.count == bodies.count)

        let captured = LockedArray<AppleIntelligenceSummarizer.InferenceRequest>()
        let summarizer = AppleIntelligenceSummarizer(availabilityOverride: .available, structuredInferencer: { request, _ in
            captured.append(request)
            return CardSummaryResult(text: "Review the release plan")
        })
        await withCheckedContinuation { continuation in
            summarizer.summarizeWithOutcome(card: card, fingerprint: fingerprint) { _, _, _ in
                continuation.resume()
            }
        }
        let inference = try #require(captured.elements.first)
        let full = inference.prompt.split(separator: "\n").filter { $0.hasPrefix("- ") }
        let compact = inference.compactPrompt.split(separator: "\n").filter { $0.hasPrefix("- ") }
        let expected = substantive.map { "- Sender: \($0)" }
        #expect(full.map(String.init) == expected)
        #expect(compact.map(String.init) == expected)

        var revised = card
        revised.messages[0].cleanBody = "감사"
        #expect(CardSummaryPolicy.fingerprint(for: revised) == fingerprint)
        revised.messages[revised.messages.count - 1].cleanBody = "Cancel the reserved release slot."
        #expect(CardSummaryPolicy.fingerprint(for: revised) != fingerprint)
        for compactMode in [false, true] {
            #expect(AppleIntelligenceSummarizer.buildPrompt(for: revised, compact: compactMode)
                .contains("- Sender: Cancel the reserved release slot."))
        }
    }

    @Test("Both board summary prompts keep URLs in topic, sender, body, and attachment text")
    func r6BoardSummaryPreservesThreadURLs() throws {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()

        let link = "https://example.invalid/a"
        h.fetcher.setThreadSnapshot(.init(threads: [
            .init(isFollowing: true, viewerId: nil, channelId: "9101", parentChannelId: "9100",
                  parentChannelTitle: "개발팀", parentChannelOpponentId: nil, parentChannelLogId: "800",
                  rootMessageText: link, title: nil, seq: 3, readSeq: 0, unreadCount: 3, updatedAt: h.clock.now(),
                  recentEntries: [
                      h.entry(1, body: "Inspect the report."),
                      h.entry(2, body: "Compare the weekly totals."),
                      h.entry(3, sender: "Editor \(link)", body: "Send revisions to \(link)"),
                  ]),
        ]))
        h.poll()

        var settings = SettingsSnapshot()
        settings.enableOnDeviceSummary = true
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(settings), scheduler: h.scheduler)
        let summaries = board.showBatch(h.emitted.elements).compactMap { effect -> ChannelCard? in
            if case let .requestCardSummary(card, _) = effect { return card }
            return nil
        }
        let card = try #require(summaries.first)
        #expect(card.title == "개발팀 | \(link)")
        let fingerprint = CardSummaryPolicy.fingerprint(for: card)
        let alternateLink = "https://example.invalid/error"
        var changedTitle = card
        changedTitle.title = "개발팀 | \(alternateLink)"
        var changedSender = card
        let latest = try #require(changedSender.messages.firstIndex { $0.cleanBody == "Send revisions to \(link)" })
        changedSender.messages[latest].sender = "Editor \(alternateLink)"
        var changedBody = card
        changedBody.messages[latest].cleanBody = "Send revisions to \(alternateLink)"
        func attachment(textLink: String) -> NotificationAttachment {
            NotificationAttachment(title: "Draft \(link)", text: "Read \(textLink)",
                                   titleLink: "https://example.invalid/metadata", colorHex: nil)
        }
        var withAttachment = card
        withAttachment.messages = [card.messages[latest]]
        withAttachment.messages[0].attachment = attachment(textLink: link)
        var changedAttachment = withAttachment
        changedAttachment.messages[0].attachment = attachment(textLink: alternateLink)
        for compact in [false, true] {
            let prompt = AppleIntelligenceSummarizer.buildPrompt(for: card, compact: compact)
            let lines = prompt.split(separator: "\n")
            #expect(lines.first == "대화방: 개발팀 | \(link)")
            #expect(lines.contains("- Editor \(link): Send revisions to \(link)"))
            #expect(AppleIntelligenceSummarizer.buildPrompt(for: changedTitle, compact: compact) != prompt)
            #expect(AppleIntelligenceSummarizer.buildPrompt(for: changedSender, compact: compact) != prompt)
            let changedBodyPrompt = AppleIntelligenceSummarizer.buildPrompt(for: changedBody, compact: compact)
            #expect(changedBodyPrompt.split(separator: "\n").contains("- Editor \(link): Send revisions to \(alternateLink)"))
            let attachmentPrompt = AppleIntelligenceSummarizer.buildPrompt(for: withAttachment, compact: compact)
            #expect(attachmentPrompt.contains("[첨부: Draft \(link) / Read \(link)]"))
            #expect(!attachmentPrompt.contains("https://example.invalid/metadata"))
            #expect(AppleIntelligenceSummarizer.buildPrompt(for: changedAttachment, compact: compact) != attachmentPrompt)
        }
        #expect(CardSummaryPolicy.fingerprint(for: changedTitle) != fingerprint)
        #expect(CardSummaryPolicy.fingerprint(for: changedSender) != fingerprint)
        #expect(CardSummaryPolicy.fingerprint(for: changedBody) != fingerprint)
        #expect(CardSummaryPolicy.fingerprint(for: changedAttachment) != CardSummaryPolicy.fingerprint(for: withAttachment))
    }

    @Test("Same-millisecond thread stickers are enriched by log identity in either response order")
    func r6ThreadStickerPreviewUsesLogIdentity() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()

        let entries = (1...2).map { seq in
            DoorayChannelLogEntry(
                id: "80\(seq)", channelId: "9101", seq: Int64(seq), type: 5, senderId: "12",
                senderName: "김개발", sentAt: h.clock.now(), text: "[스티커]", isBotMessage: false,
                attachment: nil, channelLogId: "80\(seq)"
            )
        }
        h.setFeed(2, read: 0, entries: entries)
        h.poll()

        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let requests = board.showBatch(h.emitted.elements).compactMap { effect -> DoorayNotification? in
            guard case let .requestAttachmentEnrichment(item, channel) = effect, channel == "9101" else { return nil }
            return item
        }.sorted { ($0.channelSeq ?? 0) < ($1.channelSeq ?? 0) }
        #expect(requests.compactMap(\.channelLogId) == ["801", "802"])
        let logs: [[String: Any]] = (1...2).map { seq in
            ["id": "80\(seq)", "channelId": "9101", "seq": seq, "senderName": "김개발",
             "sentAt": 1_800_000_000_000, "type": 5,
             "text": #"{"stickerPackId":16,"stickerId":"0\#(seq)"}"#]
        }
        for response in [logs, Array(logs.reversed())] {
            let paths = requests.map { MediaPreview.path(in: response, for: $0, channelId: "9101") }
            #expect(paths == ["/messenger/v1/api/stickers/16/01?size=large", "/messenger/v1/api/stickers/16/02?size=large"])
            if var ambiguous = requests.first {
                ambiguous.channelLogId = nil
                ambiguous.channelSeq = nil
                #expect(MediaPreview.path(in: response, for: ambiguous, channelId: "9101") == nil)
            }
        }
    }

    @Test("Thread-only image uploads keep their captions and request their own photo previews")
    func r6CaptionedThreadPhotoRequestsPreview() throws {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()

        func photo(_ seq: Int64, name: String, text: String) -> DoorayChannelLogEntry {
            DoorayChannelLogEntry(
                id: "80\(seq)", channelId: "9101", seq: seq, type: 4, senderId: "12",
                senderName: "김개발", sentAt: h.clock.now(), text: text, isBotMessage: false,
                attachment: nil, fileName: name, isImageFile: true, channelLogId: "80\(seq)"
            )
        }
        let caption = "Review this chart"
        h.setFeed(3, read: 0, entries: [
            photo(1, name: "chart.png", text: caption),
            photo(2, name: "other.png", text: "other.png"),
            h.entry(3, body: caption),
        ])
        h.poll()

        let items = h.emitted.elements
        let captioned = try #require(items.first { $0.channelSeq == 1 })
        #expect(captioned.cleanBody == caption)
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let requests = board.showBatch(items).compactMap { effect -> DoorayNotification? in
            guard case let .requestAttachmentEnrichment(item, channel) = effect, channel == "9101" else { return nil }
            return item
        }.sorted { ($0.channelSeq ?? 0) < ($1.channelSeq ?? 0) }
        #expect(requests.compactMap(\.channelLogId) == ["801", "802"])

        let logs: [[String: Any]] = [
            ["id": "801", "seq": 1, "channelId": "9101", "sentAt": 1_800_000_000_000,
             "type": 4, "text": caption, "file": ["id": "91", "fileName": "chart.png", "mimeType": "image/png"]],
            ["id": "802", "seq": 2, "channelId": "9101", "sentAt": 1_800_000_000_000,
             "type": 4, "text": "other.png", "file": ["id": "92", "fileName": "other.png", "mimeType": "image/png"]],
        ]
        #expect(MediaPreview.path(in: logs, for: captioned, channelId: "9101") == "/messenger/v2/api/channel/9101/file/91")
    }

    enum PreviewSurface: CaseIterable { case board, banner, snoozed, dismissed }

    @Test("An inferred-room photo preview cannot survive verified thread correlation",
          arguments: PreviewSurface.allCases, [false, true])
    func delayedPreviewAfterInferredChannelCorrection(surface: PreviewSurface, alreadyCompleted: Bool) throws {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()

        let board = BoardEngine(clock: h.clock, calendar: StubCal(),
                                settingsStore: MemSettings(SettingsSnapshot(displayMode: surface == .banner ? .banner : .dedicatedBoard)),
                                scheduler: h.scheduler)
        func deliveredCopy() -> DoorayNotification? {
            switch surface {
            case .board: board.snapshot.cards.first?.messages.first
            case .banner: board.bannerNotifications.first
            case .snoozed: board.snapshot.snoozedCards.first?.card.messages.first
            case .dismissed: board.snapshot.dismissedHistory.first?.messages.first
            }
        }
        let os = threadWatcherOSNotification(nil, title: "개발팀 | 첫 댓글",
                                             body: "김개발: 사진을 보냈습니다.", at: h.clock.now())
        let initial = board.showBatch([os])
        try #require(!initial.contains { if case .requestAttachmentEnrichment = $0 { return true }; return false })
        h.watcher.recordOSNotificationDelivered(os)

        // A read-sync title mapping can arrive after the OS sample was registered.
        let roomA = "9102"
        let effects = board.backfillChannelId(title: os.title, channelId: roomA).effects
        let request = try #require(effects.compactMap { effect -> DoorayNotification? in
            guard case let .requestAttachmentEnrichment(item, channel) = effect, channel == roomA else { return nil }
            return item
        }.first)
        try #require(request.id == os.id && request.channelId == roomA && request.channelIdInferredFromTitle)
        let logsA: [[String: Any]] = [
            ["id": "70", "seq": 8, "channelId": roomA, "sentAt": 1_800_000_000_000,
             "senderName": "김개발", "type": 4,
             "file": ["id": "75", "fileName": "other-room.png", "mimeType": "image/png"]],
        ]
        try #require(MediaPreview.path(in: logsA, for: request, channelId: roomA)
                     == "/messenger/v2/api/channel/9102/file/75")

        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABAAQAAAACCEkxzAAAAEklEQVR4nGP4DwUMo4xRBukMAOPT/hD4qL4fAAAAAElFTkSuQmCC"))
        let bytes = try #require(MediaPreview.validatedImage(png))
        let preview = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: bytes)
        if alreadyCompleted {
            let metadata = NotificationAttachment(title: "other-room.png", text: nil, titleLink: nil, colorHex: nil)
            try #require(board.applyAttachment(notificationId: request.id, channelId: roomA, attachment: metadata).applied)
            try #require(board.applyAttachment(notificationId: request.id, channelId: roomA, attachment: preview).applied)
            try #require(board.cachedAttachment(forNotificationId: os.id) == metadata)
        }
        switch surface {
        case .snoozed:
            board.snoozeCard(cardId: try #require(board.snapshot.cards.first?.id), duration: 120)
        case .dismissed:
            board.dismissCard(cardId: try #require(board.snapshot.cards.first?.id))
        case .board, .banner: break
        }

        let matchedIDs = LockedArray<UUID>()
        let correctedRequests = LockedArray<DoorayNotification>()
        let roomB = "9101"
        h.watcher.onThreadsConfirmed = { _ = board.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
        h.watcher.onDeliveryMatched = { reply, id in
            for case let .requestAttachmentEnrichment(item, channel) in board.correlateReply(reply, with: id)
                where channel == roomB {
                correctedRequests.append(item)
            }
            matchedIDs.append(id)
        }
        let photo = DoorayChannelLogEntry(
            id: "80", channelId: roomB, seq: 1, type: 4, senderId: "12", senderName: "김개발",
            sentAt: h.clock.now(), text: "actual.png", isBotMessage: false,
            attachment: nil, fileName: "actual.png", isImageFile: true, channelLogId: "80"
        )
        h.setFeed(1, read: 0, entries: [photo])
        h.poll()
        try #require(matchedIDs.elements == [os.id])
        try #require(h.emitted.elements.isEmpty)
        let corrected = try #require(deliveredCopy())
        try #require(corrected.id == os.id && corrected.channelId == roomB && corrected.thread?.channelId == roomB)
        try #require(corrected.channelSeq == 1 && corrected.cleanBody == "[사진] actual.png")
        #expect(MediaPreview.path(in: logsA, for: corrected, channelId: roomB) == nil)

        if !alreadyCompleted {
            let result = board.applyAttachment(notificationId: request.id, channelId: roomA, attachment: preview)
            #expect(!result.applied)
            #expect(result.effects.isEmpty)
        }
        #expect(deliveredCopy()?.attachment == nil)
        #expect(board.snapshot.recentNotifications.first?.attachment == nil)
        #expect(board.cachedAttachment(forNotificationId: os.id) == nil)

        if surface == .dismissed {
            #expect(correctedRequests.elements.isEmpty)
            #expect(board.restoreLastDismissed().restoredTitle == os.title)
            #expect(board.snapshot.cards.first?.messages.first?.attachment == nil)
        } else {
            try #require(correctedRequests.elements.map(\.id) == [os.id])
            let actual = NotificationAttachment(title: "actual.png", text: nil, titleLink: nil, colorHex: nil, previewData: bytes)
            #expect(board.applyAttachment(notificationId: os.id, channelId: roomB, attachment: actual).applied)
            #expect(deliveredCopy()?.attachment == actual)
            #expect(board.snapshot.recentNotifications.first?.attachment == actual)
            #expect(board.cachedAttachment(forNotificationId: os.id) == actual)
        }
    }

    @Test("An empty inferred-room completion cannot consume the verified room's pending promotion")
    func staleEmptyAttachmentDoesNotConsumeCorrectedPromotion() throws {
        let h = WatcherHarness()
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(
            SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: .dmAndMentionOnly, mentionKeywords: ["@담당"])
        ), scheduler: h.scheduler)
        let os = threadWatcherOSNotification(nil, title: "개발팀 | 첫 댓글",
                                             body: "김개발: 사진을 보냈습니다.", at: h.clock.now())
        board.showBatch([os])
        let roomA = "9102"
        let first = try #require(board.backfillChannelId(title: os.title, channelId: roomA).backfilled.first)
        try #require(first.id == os.id && first.channelId == roomA && first.channelIdInferredFromTitle)
        let roomB = "9101"
        let reply = DoorayNotification(
            recId: 0, title: os.title, subtitle: nil, body: "[사진] actual.png", sender: "김개발",
            deliveredDate: os.deliveredDate, isTest: false, channelId: roomB,
            thread: ThreadIdentity(channelId: roomB, parentRoom: "개발팀", topic: "첫 댓글"), channelSeq: 1
        )
        let requests = board.correlateReply(reply, with: os.id).compactMap { effect -> UUID? in
            guard case let .requestAttachmentEnrichment(item, channel) = effect, channel == roomB else { return nil }
            return item.id
        }
        try #require(requests == [os.id])
        #expect(board.snapshot.cards.isEmpty)

        let empty = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil)
        let stale = board.applyAttachment(notificationId: os.id, channelId: roomA, attachment: empty)
        #expect(!stale.applied && stale.effects.isEmpty)

        let mention = NotificationAttachment(title: nil, text: "@담당 확인", titleLink: nil, colorHex: nil)
        let verified = board.applyAttachment(notificationId: os.id, channelId: roomB, attachment: mention)
        #expect(verified.applied && verified.effects.contains(.notifyPromotedToMention))
        #expect(board.snapshot.cards.first?.messages.first?.id == os.id)
        #expect(board.snapshot.cards.first?.messages.first?.attachment == mention)
    }

    enum CorrectedMentionEvidence: CaseIterable { case inferredAttachmentOnly, directMember, body, verifiedAttachment }

    @Test(arguments: CorrectedMentionEvidence.allCases, [DisplayMode.dedicatedBoard, .banner])
    func inferredRoomCorrectionRetainsOnlyValidMentionEvidence(evidence: CorrectedMentionEvidence, mode: DisplayMode) throws {
        for filter in [FilterMode.priorityAll, .dmAndMentionOnly] {
            try checkInferredRoomMentionCorrection(evidence: evidence, mode: mode, filter: filter)
        }
    }

    private func checkInferredRoomMentionCorrection(
        evidence: CorrectedMentionEvidence, mode: DisplayMode, filter: FilterMode
    ) throws {
        let settings = MemSettings(SettingsSnapshot(displayMode: mode, filterMode: filter, mentionKeywords: ["@담당"]))
        let h = WatcherHarness(settings: settings)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler)
        let roomA = "9102"
        let roomB = "9101"
        let following = evidence != .directMember
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot(roomB, seq: 0, readSeq: 0, at: h.clock.now(),
                                                         following: following, viewerId: "42"))
        h.start()

        let os = threadWatcherOSNotification(nil, title: "개발팀 | 첫 댓글",
                                             body: "김개발: 사진을 보냈습니다.", at: h.clock.now())
        func visible() -> [DoorayNotification] {
            mode == .banner ? board.bannerNotifications : board.snapshot.cards.flatMap(\.messages)
        }
        board.show(os)
        try #require(os.priority == .group)
        try #require(visible().map(\.id) == (filter == .dmAndMentionOnly ? [] : [os.id]))
        h.watcher.recordOSNotificationDelivered(os)
        let backfill = board.backfillChannelId(title: os.title, channelId: roomA)
        let request = try #require(backfill.backfilled.first)
        try #require(request.id == os.id && request.channelId == roomA && request.channelIdInferredFromTitle)

        let stale = NotificationAttachment(title: "Other room", text: nil, titleLink: nil, colorHex: nil,
                                           extraSearchableText: "@담당 other room")
        let promotion = board.applyAttachment(notificationId: os.id, channelId: roomA, attachment: stale)
        try #require(promotion.applied && promotion.effects.contains(.notifyPromotedToMention))
        try #require(visible().map(\.priority) == [.mention])

        let matched = LockedArray<UUID>()
        let effects = LockedArray<BoardEffect>()
        h.watcher.onThreadsConfirmed = { _ = board.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
        h.watcher.onDeliveryMatched = { reply, id in
            for effect in board.correlateReply(reply, with: id) { effects.append(effect) }
            matched.append(id)
        }
        let file = evidence == .body ? "@담당 actual.png" : "actual.png"
        let verified = evidence == .verifiedAttachment
            ? NotificationAttachment(title: nil, text: "@담당 verified room", titleLink: nil, colorHex: nil)
            : nil
        let photo = DoorayChannelLogEntry(
            id: "80", channelId: roomB, seq: 1, type: 4, senderId: "12", senderName: "김개발",
            sentAt: h.clock.now(), text: file, isBotMessage: false, attachment: verified,
            fileName: file, isImageFile: true, channelLogId: "80",
            mentionedMemberIds: evidence == .directMember ? ["42"] : []
        )
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot(roomB, seq: 1, readSeq: 0, at: h.clock.now(),
                                                         entries: [photo], following: following, viewerId: "42"))
        h.poll()
        try #require(matched.elements == [os.id])
        try #require(h.emitted.elements.isEmpty)

        let corrected = try #require(board.snapshot.recentNotifications.first)
        let expectedPriority: PriorityTier = evidence == .inferredAttachmentOnly ? .group : .mention
        #expect(corrected.id == os.id && corrected.channelId == roomB && corrected.channelSeq == 1)
        #expect(corrected.cleanBody == "[사진] \(file)")
        #expect(corrected.attachment == verified)
        #expect(board.cachedAttachment(forNotificationId: os.id) == verified)
        #expect(corrected.priority == expectedPriority)
        let allowed = filter.allows(expectedPriority)
        #expect(visible().map(\.id) == (allowed ? [os.id] : []))
        #expect(visible().map(\.priority) == (allowed ? [expectedPriority] : []))
        if mode == .banner {
            #expect(effects.elements.contains(.dismissBanner(os.id)) == !allowed)
        }
        #expect(!effects.elements.contains(.notifyPromotedToMention))
    }

    @Test("Unfollowed threads only admit exact direct mentions, never self, unrelated names, or history")
    func nonFollowerMentionsOnly() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        func snapshot(_ seq: Int64, _ entries: [DoorayChannelLogEntry], following: Bool = false) {
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9101", seq: seq, readSeq: 0, at: h.clock.now(),
                                                             entries: entries, following: following, viewerId: "42"))
        }
        snapshot(1, [h.entry(1)])
        h.start()
        #expect(h.watcher.recentNotifications.isEmpty)
        func mention(_ seq: Int64, _ id: String, from sender: String = "12") -> DoorayChannelLogEntry {
            DoorayChannelLogEntry(id: "m\(seq)", channelId: "9101", seq: seq, type: 0, senderId: sender,
                                  senderName: "발신자", sentAt: h.clock.now(), text: "@동명이인", isBotMessage: false,
                                  attachment: nil, mentionedMemberIds: [id])
        }
        snapshot(5, [h.entry(2, body: "@동명이인"), mention(3, "420"), mention(4, "42"), mention(5, "42", from: "42")])
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [4])
        snapshot(6, [h.entry(6)], following: true)
        h.poll()
        snapshot(7, [h.entry(7)])
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [4, 6])
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq).sorted() == [4, 6])
        let decisions = h.logger.messages.filter { $0.contains("event=filtered") || $0.contains("event=detected") }
        #expect(decisions.contains { $0.contains("reason=notFollowing") && $0.contains("seq=3 threadId=9101") })
        #expect(decisions.contains { $0.contains("reason=ownMessage") && $0.contains("seq=5 threadId=9101") })
        #expect(decisions.contains { $0.contains("event=detected") && $0.contains("seq=4 ") && $0.contains("threadId=9101") })
        #expect(!decisions.contains { $0.contains("동명이인") || $0.contains("발신자") || $0.contains("memberId") })
    }

    @Test("Only prose member links admit replies to an unfollowed thread")
    func unfollowedThreadIgnoresFencedMemberLinks() async throws {
        try await withTempDirectoryAsync { dir in
            let host = "fenced-mention-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies").path
            Self.makeValidCookiesSQLite(at: db, host: host, cookieValue: "synthetic")
            let settings = MemSettings(SettingsSnapshot(includeChannelMention: false, mentionKeywords: []))
            let h = WatcherHarness(settings: settings)
            let session = Self.makeMockSession()
            defer { h.watcher.stop(); session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }

            let channel = "9101"
            let link = "[@Example](dooray://123/members/42)"
            let fenced = "```\n\(link)\n```"
            let bodies = [
                fenced,
                "  ```json\r\n  \(link)\r\n  ```",
                "```text\n\(link)",
                "```text\n\(link)\n```\n[@Example](dooray://123/members/420)",
                "```text\n[@Example](dooray://123/members/420)\n```\n"
                    + "[@Example](dooray://123/members/42 \"member\")\n\(fenced)",
                "[@Example](dooray://123/channels/42)",
                "  ````markdown\r\n```\r\n\(link)\r\n````\r\nprose [@Other](dooray://123/members/420)",
                "````text\n```\n\(link)\n````\n[@Example](dooray://123/members/42 \"member\")",
                "````bad`info\n[@Other](dooray://123/members/420)",
                "````sample````\n[@Other](dooray://123/members/420)",
                "````\n\(link)\n````",
                link,
            ]
            let sent = Int64(h.clock.now().timeIntervalSince1970 * 1000)
            var logs: [[String: Any]] = []
            for (offset, body) in bodies.enumerated() {
                let text: String
                if offset == 1 {
                    let wrapped = try JSONSerialization.data(withJSONObject: ["type": 0, "text": body])
                    text = String(decoding: wrapped, as: UTF8.self)
                } else {
                    text = body
                }
                logs.append([
                    "id": "\(100 + offset)", "seq": offset + 2, "text": text, "sentAt": sent, "type": offset == 1 ? 10 : 0,
                    "senderId": offset == bodies.count - 1 ? "42" : "12", "senderName": "Sender",
                ])
            }
            let response = try JSONSerialization.data(withJSONObject: ["result": ["content": ["logs": logs]]])
            StubURLProtocol.register(host: host) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, response)
            }
            let enricher = DoorayAttachmentEnricher(cookieDBPath: db, deepLinkResolver: StubResolver(apiHost: host),
                                                   session: session, clock: h.clock, scheduler: h.scheduler, callbackQueue: nil)
            let page: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: channel, limit: bodies.count, bypassLogCache: true) {
                    continuation.resume(returning: $0)
                }
            }
            let entries = try #require(page?.entries)
            let latest = Int64(bodies.count) + 1
            try #require(entries.map(\.seq) == Array(Int64(2)...latest))
            #expect(entries.first?.displayText == fenced)
            #expect(entries[6].displayText == "````markdown\n```\n\(link)\n````\nprose @Other")
            #expect(entries.map(\.mentionedMemberIds) == [
                [], [], [], ["420"], ["42"], [], ["420"], ["42"], ["420"], ["420"], [], ["42"],
            ])

            h.fetcher.setThreadSnapshot(threadWatcherSnapshot(channel, seq: 1, readSeq: 0, at: h.clock.now(),
                                                             following: false, viewerId: "42"))
            h.start()
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot(channel, seq: latest, readSeq: 0, at: h.clock.now(),
                                                             entries: entries, following: false, viewerId: "42"))
            h.poll()

            #expect(h.emitted.elements.compactMap(\.channelSeq) == [6, 9])
            #expect(h.emitted.elements.map(\.priority) == [.mention, .mention])
            #expect(h.emitted.elements.map(\.hasDirectMemberMention) == [true, true])
            #expect(h.emitted.elements.last?.cleanBody == "```\n\(link)\n@Example")
        }
    }

    @Test(arguments: [FilterMode.dmAndMentionOnly, .priorityAll], [false, true])
    func directMemberMentionReachesBoard(filter: FilterMode, keyword: Bool) throws {
        let settings = MemSettings(SettingsSnapshot(displayMode: .dedicatedBoard, filterMode: filter,
                                                    mentionKeywords: keyword ? ["@담당"] : []))
        let h = WatcherHarness(settings: settings)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler)
        func snapshot(_ seq: Int64, entries: [DoorayChannelLogEntry] = []) {
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9101", seq: seq, readSeq: 0, at: h.clock.now(),
                                                             entries: entries, following: false, viewerId: "42"))
        }
        snapshot(1)
        h.start()
        func reply(_ seq: Int64, members: Set<String>, sender: String = "12") -> DoorayChannelLogEntry {
            DoorayChannelLogEntry(id: "m\(seq)", channelId: "9101", seq: seq, type: 0, senderId: sender,
                                  senderName: "Sender", sentAt: h.clock.now(), text: "@담당 검토",
                                  isBotMessage: false, attachment: nil, mentionedMemberIds: members)
        }
        snapshot(5, entries: [reply(2, members: []), reply(3, members: ["420"]),
                              reply(4, members: ["42"]), reply(5, members: ["42"], sender: "42")])
        h.poll()
        try #require(h.emitted.elements.compactMap(\.channelSeq) == [4])
        #expect(h.emitted.elements.map(\.priority) == [.mention])
        board.showBatch(h.emitted.elements)
        let rows = board.snapshot.cards.flatMap(\.messages)
        #expect(rows.compactMap(\.channelSeq) == [4])
        #expect(rows.map(\.priority) == [.mention])

        let direct = try #require(h.emitted.elements.first)
        let correlatedBoard = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler)
        let os = NotificationClassifier.makeNotification(
            recId: 47, title: direct.title, subtitle: nil, body: "Sender: \(direct.cleanBody)",
            deliveredDate: direct.deliveredDate, isTest: false, channelId: direct.channelId, rule: settings.load().mentionRule
        )
        correlatedBoard.show(os)
        _ = correlatedBoard.correlateReply(direct, with: os.id)
        #expect(correlatedBoard.snapshot.cards.flatMap(\.messages).map(\.id) == [os.id])
        #expect(correlatedBoard.snapshot.cards.flatMap(\.messages).map(\.priority) == [.mention])

        settings.update { $0.mentionKeywords = [] }
        board.reclassifyAll()
        correlatedBoard.reclassifyAll()
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.priority) == [.mention])
        #expect(correlatedBoard.snapshot.cards.flatMap(\.messages).map(\.priority) == [.mention])

        correlatedBoard.markThreadRead(channelId: "9101", through: 4)
        #expect(correlatedBoard.snapshot.cards.isEmpty)
        correlatedBoard.replayNotification(id: os.id, fallbackCandidates: [direct])
        #expect(correlatedBoard.snapshot.cards.flatMap(\.messages).map(\.id) == [os.id])
        #expect(correlatedBoard.snapshot.cards.flatMap(\.messages).map(\.priority) == [.mention])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [DisplayMode.dedicatedBoard, .banner], [false, true])
    func delayedAttachmentRevisionClearsAttachmentOnlyMention(mode: DisplayMode, bodyMentions: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "attachment-revision-\(UUID().uuidString.lowercased()).example.invalid"
            let db = dir.appendingPathComponent("Cookies").path
            Self.makeValidCookiesSQLite(at: db, host: host, cookieValue: "synthetic")
            let rule = MentionRule(keywords: ["@담당"])
            let settings = MemSettings(SettingsSnapshot(displayMode: mode, filterMode: .dmAndMentionOnly,
                                                        mentionKeywords: rule.keywords))
            let h = WatcherHarness(settings: settings)
            let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler)
            let session = Self.makeMockSession()
            defer { h.watcher.stop(); session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }

            let channel = "9101"
            let title = "개발팀 | 첫 댓글"
            let body = bodyMentions ? "Review the chart @담당" : "Review the chart"
            let sent = h.clock.now()
            let response = try JSONSerialization.data(withJSONObject: ["result": ["content": ["logs": [[
                "id": "900", "seq": 2, "channelId": channel, "text": body, "senderName": "Grafana",
                "sentAt": Int64(sent.timeIntervalSince1970 * 1000),
                "attachments": [["title": "Review", "text": "Check"]]
            ]]]]])
            StubURLProtocol.register(host: host) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, response)
            }
            let enricher = DoorayAttachmentEnricher(cookieDBPath: db, deepLinkResolver: StubResolver(apiHost: host),
                                                   session: session, clock: h.clock, scheduler: h.scheduler, callbackQueue: nil)
            let os = NotificationClassifier.makeNotification(
                recId: 47, title: title, subtitle: nil, body: "Grafana: \(body)", deliveredDate: sent,
                isTest: false, channelId: channel, rule: rule
            )
            try #require(os.mediaKind == nil)
            let matchedReplies = LockedArray<DoorayNotification>()
            h.watcher.onDeliveryMatched = { reply, id in
                matchedReplies.append(reply)
                _ = board.correlateReply(reply, with: id)
            }
            h.setFeed(1, read: 1)
            h.start()
            h.watcher.recordOSNotificationDelivered(os)
            let request = try #require(board.show(os).compactMap { effect -> (DoorayNotification, String)? in
                guard case let .requestAttachmentEnrichment(notification, channel) = effect else { return nil }
                return (notification, channel)
            }.first)
            let (responses, replyToRequest) = AsyncStream<(UUID, NotificationAttachment?)>.makeStream()
            enricher.enrich(notification: request.0, channelId: request.1) { id, attachment in
                replyToRequest.yield((id, attachment))
                replyToRequest.finish()
            }

            let earlier = NotificationAttachment(title: "Review", text: "@담당 Check", titleLink: nil, colorHex: nil)
            h.setFeed(2, read: 1, entries: [DoorayChannelLogEntry(
                id: "900", channelId: channel, seq: 2, type: 2, senderId: nil, senderName: "Grafana",
                sentAt: sent, text: body, isBotMessage: true, attachment: earlier
            )])
            h.poll()
            func visible() -> [DoorayNotification] {
                mode == .banner ? board.bannerNotifications : board.snapshot.cards.flatMap(\.messages)
            }
            let before = try #require(visible().first)
            try #require(before.id == os.id && before.channelSeq == 2 && before.priority == .mention && before.attachment == earlier)
            var iterator = responses.makeAsyncIterator()
            let completion = try #require(await iterator.next())
            let revision = try #require(completion.1)
            try #require(revision.title == "Review" && revision.text == "Check")
            try #require(board.applyAttachment(notificationId: completion.0, channelId: request.1, attachment: revision).applied)
            try #require(board.snapshot.recentNotifications.first?.attachment == revision)
            let expectedPriority: PriorityTier = bodyMentions ? .mention : .bot
            #expect(board.snapshot.recentNotifications.first?.priority == expectedPriority)
            #expect(visible().map(\.id) == (bodyMentions ? [os.id] : []))

            board.markThreadRead(channelId: channel, through: 2)
            #expect(visible().isEmpty)
            board.replayNotification(id: os.id, fallbackCandidates: matchedReplies.elements)
            #expect(visible().map(\.id) == [os.id])
            #expect(visible().first?.attachment == revision)
            #expect(visible().first?.priority == expectedPriority)
        }
    }

    enum QueuedReplyChange: CaseIterable {
        case unchanged, unfollowed, refollowed, disconnected, accountChanged, stopped
    }

    @Test("Queued replies, recall history and OS matches honor follow changes but preserve exact mentions",
          arguments: QueuedReplyChange.allCases)
    func queuedRepliesHonorFollowChanges(change: QueuedReplyChange) {
        let callbacks = DispatchQueue(label: "thread-follow-test")
        let stream = Events()
        let account = LockedBox(UInt64(0))
        let h = WatcherHarness(stream: stream, accountGenerationProvider: { account.value }, callbackQueue: callbacks)
        defer { h.watcher.stop() }
        let matched = LockedArray<Int64>()
        h.watcher.onDeliveryMatched = { reply, _ in
            if let seq = reply.channelSeq { matched.append(seq) }
        }
        h.setFeed(1, read: 1, viewerId: "42")
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.setFeed(2, read: 1, entries: [h.entry(2)], viewerId: "42")
        stream.send(.changed(channelId: "9101", seq: 2))
        h.watcher.flushForTesting()
        callbacks.sync {}
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == [2])

        callbacks.suspend()
        let replies = (3...6).map { (seq: Int64) in
            DoorayChannelLogEntry(id: "m\(seq)", channelId: "9101", seq: seq, type: 0, senderId: "12",
                                  senderName: "Sender", sentAt: h.clock.now(), text: "Reply \(seq)",
                                  isBotMessage: false, attachment: nil, mentionedMemberIds: seq >= 5 ? ["42"] : ["420"])
        }
        for reply in replies where reply.seq == 4 || reply.seq == 6 {
            var receipt = threadWatcherOSNotification(
                "9101", title: "개발팀 | 첫 댓글", body: "Sender: \(reply.text)", at: reply.sentAt, recId: reply.seq
            )
            receipt.roomReadAccountGeneration = account.value
            h.watcher.recordOSNotificationDelivered(receipt)
        }
        h.setFeed(6, read: 1, entries: replies, viewerId: "42")
        stream.send(.changed(channelId: "9101", seq: 6))
        h.watcher.flushForTesting()
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == [2])
        if change == .disconnected { stream.send(.disconnected) }
        if change == .unfollowed || change == .refollowed || change == .disconnected {
            stream.send(.unfollowed(channelId: "9101"))
            h.watcher.flushForTesting()
        }
        if change == .refollowed {
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot(
                "9101", seq: 7, readSeq: 1, at: h.clock.now(), topic: "Updated topic", entries: [h.entry(7)], viewerId: "42"
            ))
            stream.send(.changed(channelId: "9101", seq: 7))
            h.watcher.flushForTesting()
        }
        if change == .accountChanged { account.withLock { $0 += 1 } }
        if change == .stopped { h.watcher.stop() }
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == (change == .accountChanged ? [] : [2]))
        callbacks.resume()
        callbacks.sync {}

        let delivered: [Int64]
        let correlated: [Int64]
        switch change {
        case .unchanged, .disconnected: (delivered, correlated) = ([2, 3, 5], [4, 6])
        case .unfollowed: (delivered, correlated) = ([2, 5], [6])
        case .refollowed: (delivered, correlated) = ([2, 5, 7], [6])
        case .accountChanged, .stopped: (delivered, correlated) = ([2], [])
        }
        #expect(h.emitted.elements.compactMap(\.channelSeq) == delivered)
        #expect(h.emitted.elements.filter(\.hasDirectMemberMention).compactMap(\.channelSeq) ==
                (change == .accountChanged || change == .stopped ? [] : [5]))
        #expect(matched.elements == correlated)
        let history = h.watcher.recentNotifications
        #expect(history.compactMap(\.channelSeq).sorted() == (change == .accountChanged ? [] : delivered))
        if change == .refollowed {
            #expect(history.map { $0.thread?.topic } == ["Updated topic", "Updated topic", "Updated topic"])
        }
    }

    @Test("An unfollow while resolving a name or a missing page suppresses both late deliveries")
    func unfollowDuringLookup() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.fetcher.deferLookups(logs: true, members: true)
        h.setFeed(3, read: 1, entries: [h.entry(3, sender: nil)])
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        #expect(h.fetcher.pendingPages().map(\.0) == ["9101"])
        stream.send(.unfollowed(channelId: "9101"))
        h.watcher.flushForTesting()
        h.fetcher.resolveNames(["12": "발신자"])
        h.fetcher.resolvePage(.init(entries: [h.entry(2)], hasPrev: false), for: "9101")
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.isEmpty)
        #expect(h.watcher.recentNotifications.isEmpty)
    }

    @Test("Unfollow suppresses stale detail but refollow during detail preserves a new reply", arguments: [false, true])
    func refollowDuringDetailFetch(refollow: Bool) throws {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        let before = h.fetcher.feedPollCount()
        h.fetcher.deferFeed(true)
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        try #require(h.fetcher.feedPollCount() == before + 1)
        stream.send(.unfollowed(channelId: "9101"))
        h.watcher.flushForTesting()
        if refollow {
            // The socket maps a join by the viewer to a sequence-less changed event.
            stream.send(.changed(channelId: "9101"))
            h.watcher.flushForTesting()
        }
        h.clock.advance(by: 1)
        h.setFeed(2, read: 1, entries: [h.entry(2)])
        if refollow {
            stream.send(.changed(channelId: "9101", seq: 2))
            h.watcher.flushForTesting()
        }
        try #require(h.fetcher.feedPollCount() == before + 1)
        h.fetcher.deferFeed(false)
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == before + (refollow ? 2 : 1))

        let expected: [Int64] = refollow ? [2] : []
        #expect(h.emitted.elements.compactMap(\.channelSeq) == expected)
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == expected)
    }

    @Test("Socket discovery fetches only the changed ID and never replays duplicate or own messages")
    func liveDetails() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        let own = DoorayChannelLogEntry(id: "9", channelId: "9101", seq: 2, type: 0, senderId: "42",
                                       senderName: "본인", sentAt: h.clock.now(), text: "내 답글", isBotMessage: false, attachment: nil)
        h.setFeed(2, read: 0, entries: [h.entry(1), own])
        stream.send(.changed(channelId: "9101"))
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        #expect(h.fetcher.requestedChannels.elements.last == ["9101"])
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [1])
        stream.send(.read(channelId: "9101", through: 1))
        stream.send(.read(channelId: "9101", through: 1))
        stream.send(.read(channelId: "500", through: 5))
        h.watcher.flushForTesting()
        #expect(h.partialReads.elements == [1])
        #expect(h.reads.elements.isEmpty)
    }

    @Test("New events during detail lookup stay queued and a read raced ahead of the response wins")
    func eventWhileFetching() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.fetcher.deferFeed(true)
        stream.send(.changed(channelId: "9101"))
        stream.send(.read(channelId: "9101", through: 1))
        stream.send(.changed(channelId: "9102"))
        h.watcher.flushForTesting()
        h.setFeed(1, read: 0, entries: [h.entry(1)])
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(h.fetcher.requestedChannels.elements.last == ["9102"])
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9102", seq: 1, readSeq: 0, at: h.clock.now(), entries: [h.entry(1, channel: "9102")]))
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelId) == ["9102"])
    }

    @Test("A socket read suppresses the read prefix when a thread is discovered after reconnect",
          arguments: [true, false], [Int64(4), 5])
    func socketReadAcrossDiscovery(readBeforeDiscovery: Bool, detailReadSeq: Int64) {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        h.watcher.onThreadsConfirmed = { _ = board.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
        h.watcher.onNotifications = { _ = board.showBatch($0, bypassFilter: false) }
        h.watcher.onThreadReadThrough = { id, seq, host, _ in _ = board.markThreadRead(channelId: id, through: seq, tenantHost: host) }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
            _ = board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
        }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        stream.send(.disconnected)
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        func receive(_ frame: String) {
            for event in ThreadSocket.decode(Data(frame.utf8), memberId: "42").events {
                stream.send(event)
            }
            h.watcher.flushForTesting()
        }

        let read = #"{"type":"channelMemberReadSeqUpdate","content":{"channelId":"9101","memberId":"42","readSeq":5}}"#
        h.fetcher.deferFeed(true)
        if readBeforeDiscovery { receive(read) }
        receive(#"{"type":"channelLogCreate","content":{"channelId":"9101","parentChannelId":"100","seq":6}}"#)
        if !readBeforeDiscovery { receive(read) }
        h.setFeed(6, read: detailReadSeq, entries: [h.entry(5), h.entry(6)])
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()

        #expect(board.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted() == [6])
    }

    enum LegacyHintEvidence: CaseIterable {
        case channelHint, allRead, threadReceipt, previousAccount
    }

    @Test("A pending keyword match distinguishes a legacy room hint from an actual read",
          arguments: [false, true], LegacyHintEvidence.allCases)
    func pendingKeywordMatchReadEvidence(osFirst: Bool, evidence: LegacyHintEvidence) throws {
        try withTempDirectory { dir in
            let path = dir.appendingPathComponent("log.log")
            try Data().write(to: path)
            let host = "tenant.example.invalid"
            let stream = Events()
            let account = LockedBox(UInt64(1))
            let activeChannel = LockedBox<String?>(nil)
            let h = WatcherHarness(stream: stream, apiHostProvider: { host },
                                   accountGenerationProvider: { account.value }, activeChannelIdProvider: { activeChannel.value })
            let replies = h.watcher
            defer { replies.stop() }
            let logs = DoorayLogWatcher(logDirPath: dir.path, logFilePath: path.path, clock: h.clock,
                                        readClock: h.readClock, scheduler: h.scheduler, callbackQueue: nil,
                                        apiHostProvider: { host }, accountScopeProvider: { _ in
                let generation = account.value
                return .init(generation: generation, discriminator: "account-\(generation)", session: .confirmed(generation))
            })
            let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(SettingsSnapshot(
                displayMode: osFirst ? .dedicatedBoard : .banner, mutedKeywords: ["draft"]
            )), scheduler: h.scheduler, readSyncWatcher: logs)
            let channel = "9101"
            let title = "개발팀 | 첫 댓글"
            let matches = LockedArray<UUID>()
            let emissions = h.emitted
            let wholeReads = LockedArray<Date>()
            let threadReads = h.reads
            replies.onDeliveryMatched = { reply, id in
                matches.append(id)
                _ = board.correlateReply(reply, with: id)
            }
            replies.onThreadsConfirmed = { board.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
            replies.onNotifications = { items in
                items.forEach(emissions.append)
                board.showBatch(items)
            }
            replies.needsInitialThreadRead = { id, seq, tenant, generation in
                board.needsInitialThreadRead(channelId: id, through: seq, tenantHost: tenant, accountGeneration: generation)
            }
            replies.onThreadRead = { id, seq, titles, cutoff, tenant, generation in
                threadReads.append(id)
                board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff,
                                     tenantHost: tenant, accountGeneration: generation)
            }
            logs.isConfirmedThread = { [weak replies, weak board] id, tenant, generation in
                replies?.isConfirmedThread(channelId: id, tenantHost: tenant) == true
                    || board?.hasRetainedVerifiedThread(channelId: id, tenantHost: tenant, accountGeneration: generation) == true
            }
            logs.onEvent = { [weak replies, weak board] event in
                guard let replies, let board else { return }
                switch event {
                case .channelTransition(let transition):
                    activeChannel.withLock { $0 = transition.toChannelId }
                    replies.recordChannelTransition(transition, activeChannelId: transition.toChannelId)
                case .channelRead(let id, let titles, let date, let tenant, let generation, let clockGeneration):
                    replies.recordChannelRead(channelId: id, at: date, tenantHost: tenant, accountGeneration: generation,
                                              originatingClockGeneration: clockGeneration)
                    board.markObservedChannelRead(channelId: id, knownTitles: titles, observedAt: date,
                                                  tenantHost: tenant, accountGeneration: generation)
                case .allReadBefore(let date, let tenant, let generation, let clockGeneration):
                    wholeReads.append(date)
                    replies.recordAllRead(before: date, tenantHost: tenant, accountGeneration: generation,
                                          originatingClockGeneration: clockGeneration)
                    board.markObservedAllRead(before: date, tenantHost: tenant, accountGeneration: generation)
                default: break
                }
            }

            let file = try FileHandle(forWritingTo: path)
            defer { try? file.close() }
            func appendLog(_ text: String) throws {
                try file.write(contentsOf: Data(text.utf8))
                logs.readIncrementalForTesting()
                replies.flushForTesting()
            }

            logs.seedForTesting()
            h.fetcher.setThreadSnapshot(.init(threads: []))
            h.start()
            stream.send(.connected(memberId: "42"))
            replies.flushForTesting()
            // The first transition after establishing a scope hydrates the active room.
            try appendLog("[info] TenantDataStore.data :: Set\n\"\" -> \"99\"\n")
            h.clock.advance(by: 2)
            let hintAt = h.clock.now()
            let hasChannelHint = evidence != .allRead
            if hasChannelHint {
                try appendLog("[info] TenantDataStore.data :: Set\n\"99\" -> \"\(channel)\"\n")
            }
            let previousChannel = hasChannelHint ? channel : "99"
            try appendLog("[info] TenantDataStore.data :: Set\n\"\(previousChannel)\" -> \"100\"\n")
            let osDate = hintAt.addingTimeInterval(0.3)
            let channelHintApplies = logs.isAlreadyRead(channelId: channel, title: title, deliveredDate: osDate,
                                                       tenantHost: host, accountGeneration: 1)
            try #require(channelHintApplies == hasChannelHint)
            var ordinary = threadWatcherOSNotification("100", title: "Ordinary Room", body: "A room message", at: osDate, recId: 2)
            ordinary.tenantHost = host
            ordinary.roomReadAccountGeneration = 1
            board.show(ordinary)
            try #require(board.visibleCount == 0 && board.snapshot.recentNotifications.map(\.id) == [ordinary.id])

            if evidence == .allRead {
                try appendLog("[info] CountStore.data :: Set\n5 -> 0\n")
                h.scheduler.advance(by: 3.1, drain: logs.syncForTesting)
                replies.flushForTesting()
                try #require(wholeReads.elements == [hintAt])
            } else if evidence == .previousAccount {
                stream.send(.disconnected)
                replies.flushForTesting()
                account.withLock { $0 = 2 }
                logs.readIncrementalForTesting()
                stream.send(.connected(memberId: "43"))
                replies.flushForTesting()
                try #require(!logs.isAlreadyRead(channelId: channel, title: title, deliveredDate: osDate,
                                                 tenantHost: host, accountGeneration: 2))
            }
            if h.clock.now() < osDate { h.clock.advance(by: osDate.timeIntervalSince(h.clock.now())) }
            var os = threadWatcherOSNotification(channel, title: title, body: "Sender: draft review", at: osDate)
            os.tenantHost = host
            os.roomReadAccountGeneration = account.value
            if osFirst {
                board.show(os)
                replies.recordOSNotificationDelivered(os)
                replies.flushForTesting()
                try #require(board.visibleCount == 0 && !board.snapshot.recentNotifications.contains { $0.id == os.id })
            }

            let viewer = account.value == 1 ? "42" : "43"
            // For the OS-first all-read control, the server reply is outside its exact cutoff,
            // but the OS receipt is within the delivery grace window.
            let serverDate = hintAt.addingTimeInterval(evidence == .allRead && !osFirst ? -0.1 : 0.2)
            let reply = DoorayChannelLogEntry(
                id: "80", channelId: channel, seq: 1, type: 0, senderId: "12", senderName: "Sender",
                sentAt: serverDate, text: "draft review", isBotMessage: false, attachment: nil,
                channelLogId: "80", mentionedMemberIds: [viewer]
            )
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot(
                channel, seq: 1, readSeq: evidence == .threadReceipt ? 1 : 0, at: h.clock.now(), entries: [reply],
                following: false, viewerId: viewer
            ))
            stream.send(.changed(channelId: channel))
            replies.flushForTesting()
            if !osFirst { board.show(os) }

            let visible = osFirst ? board.snapshot.cards.flatMap(\.messages) : board.bannerNotifications
            let unread = evidence == .channelHint || evidence == .previousAccount
            #expect(visible.map(\.priority) == (unread ? [.mention] : []))
            #expect(board.snapshot.recentNotifications.filter { $0.conversationChannelId == channel }.map(\.id) == visible.map(\.id))
            if evidence == .threadReceipt {
                #expect(threadReads.elements == (osFirst ? [channel] : []))
            }
            if osFirst && evidence != .threadReceipt {
                #expect(matches.elements == [os.id] && emissions.elements.isEmpty)
            } else {
                #expect(matches.elements.isEmpty && emissions.elements.count == (unread ? 1 : 0))
            }
            if unread, let message = visible.first {
                #expect(message.id == (osFirst ? os.id : emissions.elements.first?.id))
                #expect(message.deliveredDate == (osFirst ? osDate : serverDate))
                #expect(message.channelLogId == "80" && message.channelSeq == 1)
            }

            if evidence == .channelHint || evidence == .allRead {
                var unsequenced = threadWatcherOSNotification(
                    channel, title: title, body: "Sender: another message", at: osDate, recId: 3
                )
                unsequenced.tenantHost = host
                unsequenced.roomReadAccountGeneration = account.value
                board.show(unsequenced)
                let laterVisible = osFirst ? board.snapshot.cards.flatMap(\.messages) : board.bannerNotifications
                #expect(laterVisible.contains { $0.id == unsequenced.id } == (evidence == .channelHint))
                #expect(board.snapshot.recentNotifications.first { $0.id == unsequenced.id }?.thread?.channelId == channel)
            }
            if evidence == .channelHint {
                try #require(logs.recordSimulatedRead(channelId: channel) != nil)
                var simulated = threadWatcherOSNotification(
                    channel, title: title, body: "Sender: simulated read", at: osDate, recId: 4
                )
                simulated.tenantHost = host
                simulated.roomReadAccountGeneration = account.value
                board.show(simulated)
                let laterVisible = osFirst ? board.snapshot.cards.flatMap(\.messages) : board.bannerNotifications
                #expect(!laterVisible.contains { $0.id == simulated.id })
                #expect(board.snapshot.recentNotifications.first { $0.id == simulated.id }?.thread?.channelId == channel)
            }
        }
    }

    enum ThreadLogRetention: CaseIterable {
        case tracked, reload, expiredOnBoard, expiredSnoozed

        var expired: Bool { self == .expiredOnBoard || self == .expiredSnoozed }
    }

    @Test("Opening a confirmed thread and a partial unread decrease are not reply receipts",
          arguments: ThreadLogRetention.allCases)
    func activeThreadCountDecreasePreservesUnreadReplies(retention: ThreadLogRetention) throws {
        try withTempDirectory { dir in
            let path = dir.appendingPathComponent("log.log")
            try Data().write(to: path)
            let stream = Events()
            let activeChannel = LockedBox<String?>(nil)
            let h = WatcherHarness(stream: stream, activeChannelIdProvider: { activeChannel.value })
            defer { h.watcher.stop() }
            let logs = DoorayLogWatcher(logDirPath: dir.path, logFilePath: path.path, clock: h.clock,
                                        readClock: h.readClock, scheduler: h.scheduler, callbackQueue: nil)
            let board = BoardEngine(clock: h.clock, calendar: StubCal(),
                                    settingsStore: MemSettings(SettingsSnapshot(displayMode: .dedicatedBoard)),
                                    scheduler: h.scheduler, readSyncWatcher: logs)
            let replies = h.watcher
            replies.needsInitialThreadRead = { id, seq, host, account in
                board.needsInitialThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: account)
            }
            logs.isConfirmedThread = { [weak replies, weak board] id, host, account in
                replies?.isConfirmedThread(channelId: id, tenantHost: host) == true
                    || board?.hasRetainedVerifiedThread(channelId: id, tenantHost: host, accountGeneration: account) == true
            }
            let threadID = "9101"
            let roomID = "100"
            let readChannels = LockedArray<String>()
            logs.onEvent = { event in
                switch event {
                case .channelTransition(let transition):
                    activeChannel.withLock { $0 = transition.toChannelId }
                    replies.recordChannelTransition(transition, activeChannelId: transition.toChannelId)
                case .channelRead(let id, let titles, let at, let host, let accountGeneration, let clockGeneration):
                    readChannels.append(id)
                    replies.recordChannelRead(channelId: id, at: at, tenantHost: host, accountGeneration: accountGeneration,
                                              originatingClockGeneration: clockGeneration)
                    board.markObservedChannelRead(channelId: id, knownTitles: titles, observedAt: at,
                                                  tenantHost: host, accountGeneration: accountGeneration)
                default: break
                }
            }
            replies.onThreadsConfirmed = { board.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
            replies.onNotifications = { board.showBatch($0, bypassFilter: false) }
            replies.onThreadReadThrough = { board.markThreadRead(channelId: $0, through: $1, tenantHost: $2, accountGeneration: $3) }
            replies.onThreadRead = { id, seq, titles, cutoff, host, _ in
                board.markThreadRead(channelId: id, through: seq, knownTitles: titles,
                                     unsequencedThrough: cutoff, tenantHost: host)
            }

            let file = try FileHandle(forWritingTo: path)
            defer { try? file.close() }
            func appendLog(_ text: String) throws {
                try file.write(contentsOf: Data(text.utf8))
                logs.readIncrementalForTesting()
                replies.flushForTesting()
            }
            func visibleSequences() -> [Int64] {
                let snapshot = board.snapshot
                let cards = retention == .expiredSnoozed ? snapshot.snoozedCards.map(\.card) : snapshot.cards
                return cards.flatMap(\.messages).compactMap(\.channelSeq).sorted()
            }
            func visibleRoomSequences() -> [Int64] {
                board.snapshot.cards.filter { $0.channelId == roomID }.flatMap(\.messages).compactMap(\.channelSeq)
            }

            logs.seedForTesting()
            h.setFeed(3, read: 3)
            h.start()
            stream.send(.connected(memberId: "42"))
            replies.flushForTesting()

            try appendLog("[info] TenantDataStore.data :: Set\n\"\" -> \"\(roomID)\"\n")
            h.clock.advance(by: 2)
            board.show(DoorayNotification(
                recId: 1, title: "Release Room", subtitle: nil, body: "Room message", deliveredDate: h.clock.now(),
                isTest: false, channelId: roomID, channelSeq: 8
            ))
            try #require(visibleRoomSequences() == [8])
            try appendLog("[info] CountStore.data :: Set\n4 -> 3\n")
            #expect(visibleRoomSequences().isEmpty)
            #expect(readChannels.elements == [roomID, roomID])

            h.clock.advance(by: 2)
            h.setFeed(5, read: 3, entries: [h.entry(4), h.entry(5)])
            stream.send(.changed(channelId: threadID))
            replies.flushForTesting()
            let threadCard = try #require(board.snapshot.cards.first)
            try #require(threadCard.messages.compactMap(\.channelSeq).sorted() == [4, 5])
            try #require(threadCard.messages.allSatisfy { $0.thread?.channelId == threadID })

            if retention == .expiredSnoozed {
                board.snoozeCard(cardId: threadCard.id, duration: 8 * 3600)
            }
            if retention.expired {
                h.clock.advance(by: 4 * 3600 + 1)
                replies.purgeCachesOnMemoryPressure(critical: false)
                replies.flushForTesting()
                try #require(!replies.isConfirmedThread(channelId: threadID, tenantHost: nil))
            }
            try #require(visibleSequences() == [4, 5])

            if retention == .reload { try appendLog("[info] ViewUrlStore.data :: Set\n") }
            try appendLog("[info] TenantDataStore.data :: Set\n\"\(roomID)\" -> \"\(threadID)\"\n")
            #expect(logs.activeChannelId == threadID)
            #expect(visibleSequences() == [4, 5])
            #expect(readChannels.elements == [roomID, roomID])
            #expect(!logs.isAlreadyRead(channelId: threadID, title: "개발팀 | 운영", deliveredDate: h.clock.now()))

            try appendLog("[info] CountStore.data :: Set\n3 -> 2\n")
            #expect(visibleSequences() == [4, 5])
            #expect(readChannels.elements == [roomID, roomID])
            #expect(!logs.isAlreadyRead(channelId: threadID, title: "개발팀 | 운영", deliveredDate: h.clock.now()))

            // A queued room hint can precede thread confirmation; application must independently
            // preserve replies even if no publisher was able to classify the channel.
            board.markChannelRead(channelId: threadID, knownTitles: [],
                                  before: h.clock.now().addingTimeInterval(AppConstants.readSuppressionWindowSeconds))
            #expect(visibleSequences() == [4, 5])

            if retention.expired {
                stream.send(.changed(channelId: threadID))
                replies.flushForTesting()
                try #require(replies.isConfirmedThread(channelId: threadID, tenantHost: nil))
                #expect(visibleSequences() == [4, 5])
            }
            stream.send(.read(channelId: threadID, through: 4))
            replies.flushForTesting()
            #expect(visibleSequences() == [5])
            if retention == .expiredSnoozed {
                board.markChannelRead(channelId: threadID, knownTitles: [])
            } else {
                stream.send(.read(channelId: threadID, through: 5))
                replies.flushForTesting()
            }
            #expect(visibleSequences().isEmpty)
        }
    }

    enum ThreadReadClockChange: CaseIterable {
        case unchanged, elapsedRollback, clockChangeEvent, queuedClockChangeEvent
    }

    @Test("A held or queued full thread read drops its timestamp, not its sequence, after clock rollback",
          arguments: ThreadReadClockChange.allCases)
    func heldThreadDetailAcrossClockRollback(change: ThreadReadClockChange) throws {
        let stream = Events()
        let notifications = NotificationCenter()
        let callbackQueue = change == .queuedClockChangeEvent ? DispatchQueue(label: "thread-clock-test-callback") : nil
        let h = WatcherHarness(stream: stream, callbackQueue: callbackQueue, clockNotifications: notifications)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        h.watcher.onThreadReadThrough = { board.markThreadRead(channelId: $0, through: $1, tenantHost: $2, accountGeneration: $3) }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, account in
            board.markThreadRead(channelId: id, through: seq, knownTitles: titles,
                                 unsequencedThrough: cutoff, tenantHost: host, accountGeneration: account)
        }

        h.setFeed(3, read: 3)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        let requestedAt = h.clock.now()
        h.fetcher.deferFeed(true)
        h.setFeed(5, read: 5)
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        let inFlight = h.fetcher.feedPollCount()
        switch change {
        case .unchanged, .queuedClockChangeEvent: break
        case .elapsedRollback:
            h.clock.advance(by: 300)
            h.clock.set(requestedAt)
        case .clockChangeEvent:
            notifications.post(name: .NSSystemClockDidChange, object: nil)
        }

        let os = threadWatcherOSNotification("9101", title: "개발팀 | 운영", body: "새 답글", at: h.clock.now(), recId: 1)
        var verified = threadWatcherOSNotification("9101", title: "개발팀 | 운영", body: "확인된 답글", at: h.clock.now(), recId: 2)
        verified.channelSeq = 5
        board.showBatch([os, verified], bypassFilter: false)
        h.watcher.recordOSNotificationDelivered(os)
        h.watcher.flushForTesting()
        try #require(Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) == [os.id, verified.id])

        callbackQueue?.suspend()
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        if let callbackQueue {
            notifications.post(name: .NSSystemClockDidChange, object: nil)
            callbackQueue.resume()
            callbackQueue.sync {}
        }
        #expect(h.fetcher.feedPollCount() == inFlight)
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == (change == .unchanged ? [] : [os.id]))
    }

    @Test("A remote full read clears an unsequenced OS card only after channel detail catches up")
    func confirmRemoteReadOfOSCard() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let os = threadWatcherOSNotification("9101", title: "개발팀 | 운영", body: "확인 요청", at: h.clock.now())
        board.showBatch([os], bypassFilter: false)
        h.watcher.onThreadReadThrough = { id, seq, host, _ in _ = board.markThreadRead(channelId: id, through: seq, tenantHost: host) }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
            _ = board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
        }
        h.setFeed(5, read: 3)
        h.start()
        stream.send(.connected(memberId: "42"))
        stream.send(.read(channelId: "9101", through: 5))
        h.watcher.flushForTesting()
        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [os.id])
        h.setFeed(5, read: 5)
        h.scheduler.advance(by: 61, drain: h.watcher.flushForTesting)
        #expect(board.snapshot.cards.isEmpty)
        #expect(board.snapshot.dailyHandledCount == 1)
    }

    @Test("A full thread read clears ID-less OS deliveries only when the tracked title is unique",
          arguments: [true, false])
    func fullThreadReadPreservesAmbiguousOSDelivery(sharedTitle: Bool) throws {
        let stream = Events()
        let host = "thread-read.example.dooray.com"
        let h = WatcherHarness(stream: stream, apiHostProvider: { host })
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(),
                                scheduler: h.scheduler, deepLinkResolver: StubResolver(apiHost: host))
        h.watcher.onThreadsConfirmed = { board.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
        h.watcher.onThreadReadThrough = { board.markThreadRead(channelId: $0, through: $1, tenantHost: $2, accountGeneration: $3) }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, tenantHost, _ in
            board.markThreadRead(channelId: id, through: seq, knownTitles: titles,
                                 unsequencedThrough: cutoff, tenantHost: tenantHost)
        }
        h.watcher.onDeliveryMatched = { _ = board.correlateReply($0, with: $1) }
        h.watcher.onNotifications = { board.showBatch($0, bypassFilter: false) }

        let firstID = "9101"
        let secondID = "9102"
        let firstTopic = "운영"
        let secondTopic = sharedTitle ? firstTopic : "점검"
        let title = "개발팀 | \(firstTopic)"
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        for (id, topic) in [(firstID, firstTopic), (secondID, secondTopic)] {
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot(id, seq: 3, readSeq: 3, at: h.clock.now(), topic: topic))
            stream.send(.changed(channelId: id))
            h.watcher.flushForTesting()
            try #require(h.watcher.isConfirmedThread(channelId: id, tenantHost: host))
        }

        h.clock.advance(by: 1)
        let at = h.clock.now()
        let unresolvedBody = "아직 남은 답글"
        func os(_ id: String?, title: String, body: String, recId: Int64) -> DoorayNotification {
            var item = threadWatcherOSNotification(id, title: title, body: body, at: at, recId: recId)
            item.tenantHost = host
            return item
        }
        let unresolved = os(nil, title: title, body: "김개발: \(unresolvedBody)", recId: 1)
        let first = os(firstID, title: title, body: "첫 글타래의 답글", recId: 2)
        let second = os(secondID, title: "개발팀 | \(secondTopic)", body: "둘째 글타래의 답글", recId: 3)
        func visible() -> [DoorayNotification] { board.snapshot.cards.flatMap(\.messages) }
        board.showBatch([unresolved, first, second], bypassFilter: false)
        for item in [unresolved, first, second] { h.watcher.recordOSNotificationDelivered(item) }
        h.watcher.flushForTesting()
        try #require(Set(visible().map(\.id)) == [unresolved.id, first.id, second.id])
        try #require(visible().first(where: { $0.id == unresolved.id })?.channelId == nil)

        h.fetcher.setThreadSnapshot(threadWatcherSnapshot(firstID, seq: 4, readSeq: 4, at: at, topic: firstTopic))
        let read = #"{"type":"channelMemberReadSeqUpdate","content":{"channelId":"\#(firstID)","memberId":"42","readSeq":4}}"#
        for event in ThreadSocket.decode(Data(read.utf8), memberId: "42").events { stream.send(event) }
        h.watcher.flushForTesting()
        #expect(Set(visible().map(\.id)) == (sharedTitle ? [unresolved.id, second.id] : [second.id]))
        #expect(board.snapshot.dailyHandledCount == (sharedTitle ? 1 : 2))

        if sharedTitle {
            let reply = h.entry(4, channel: secondID, body: unresolvedBody, at: at)
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot(secondID, seq: 4, readSeq: 3,
                                                              at: at, topic: secondTopic, entries: [reply]))
            stream.send(.changed(channelId: secondID, seq: 4))
            h.watcher.flushForTesting()
            #expect(visible().first(where: { $0.id == unresolved.id })?.channelId == secondID)
        }
    }

    @Test("First thread detail retires an OS card only if remotely read through the tail",
          arguments: [Int64(4), Int64(5)])
    func firstThreadDetailReconcilesOSRead(readSeq: Int64) {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        h.watcher.onThreadsConfirmed = { _ = board.confirmThreads($0, tenantHost: $1, accountGeneration: $2) }
        h.watcher.onThreadReadThrough = { id, seq, host, _ in _ = board.markThreadRead(channelId: id, through: seq, tenantHost: host) }
        let fullReads = h.reads
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
            fullReads.append(id)
            _ = board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
        }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        let target = threadWatcherOSNotification("9101", title: "개발팀 | 첫 댓글", body: "확인 요청", at: h.clock.now())
        let other = threadWatcherOSNotification("9102", title: "운영팀 | 점검", body: "아직 안 읽은 답글",
                                               at: h.clock.now(), recId: 2)
        board.showBatch([target, other], bypassFilter: false)
        h.watcher.recordOSNotificationDelivered(target)
        h.watcher.recordOSNotificationDelivered(other)
        #expect(board.snapshot.cards.flatMap(\.messages).compactMap(\.channelId).sorted() == ["9101", "9102"])

        let unread = threadWatcherSnapshot("9102", seq: 2, readSeq: 1, at: h.clock.now(), parent: "운영팀", topic: "점검")
        let detail = threadWatcherSnapshot("9101", seq: 5, readSeq: readSeq, at: h.clock.now())
        h.fetcher.setThreadSnapshot(.init(threads: detail.threads + unread.threads))
        let before = h.fetcher.feedPollCount()
        h.poll()
        h.poll()
        #expect(h.fetcher.feedPollCount() == before + 2)
        #expect(fullReads.elements == (readSeq == 5 ? ["9101"] : []))
        #expect(board.snapshot.cards.flatMap(\.messages).compactMap(\.channelId).sorted()
                == (readSeq == 5 ? ["9102"] : ["9101", "9102"]))
    }

    @Test("HTTP thread sequences must be integral before clearing or delivering a reply",
          arguments: ["5.5", "true", "5", "1"])
    func httpThreadSequencesRequireIntegers(wire: String) async throws {
        try await withTempDirectoryAsync { dir in
            let h = WatcherHarness()
            defer { h.watcher.stop() }
            let channel = "9101"
            let tailChannel = "9102"
            let integral = Int64(wire)
            let tail: Int64 = wire == "true" || wire == "1" ? 1 : 5
            let ms = Int64(h.clock.now().timeIntervalSince1970 * 1000)
            let path = "/messenger/v1/api/channel"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            withTempSQLiteDB(at: cookieDB) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies VALUES ('.example.dooray.com', 'SESSION', 'synthetic-sequence-fixture', 100, 100);")
            }
            let host = "sequence-fixture.example.dooray.com"
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let session = URLSession(configuration: config)
            StubURLProtocol.register(host: host) { request in
                let payload: String
                switch request.url?.path {
                case "\(path)/\(channel)":
                    payload = """
                    {"result":{"content":{"type":"thread","channelId":"\(channel)","parentChannelId":"9100",
                    "memberId":"42","members":["42"],"seq":\(tail),"readSeq":\(wire),"updatedAt":\(ms)}}}
                    """
                case "\(path)/\(tailChannel)":
                    payload = """
                    {"result":{"content":{"type":"thread","channelId":"\(tailChannel)","parentChannelId":"9100",
                    "memberId":"42","members":["42"],"seq":\(wire),"readSeq":0,"updatedAt":\(ms)}}}
                    """
                case "\(path)/\(channel)/logs":
                    payload = """
                    {"result":{"content":{"hasPrev":false,"logs":[
                    {"id":"81","seq":\(wire),"sentAt":\(ms + 1),"text":"Candidate reply"},
                    {"id":"82","seq":\(tail + 1),"sentAt":\(ms + 2),"text":"Independent valid reply"}
                    ]}}}
                    """
                default:
                    return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(payload.utf8))
            }
            defer { StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host),
                session: session, clock: h.clock, scheduler: h.scheduler, callbackQueue: nil
            )
            let details: DoorayThreadChannelsSnapshot? = await withCheckedContinuation { continuation in
                enricher.fetchThreadChannels(channelIds: [channel, tailChannel]) { continuation.resume(returning: $0) }
            }
            let readDetail = details?.threads.first { $0.channelId == channel }
            let tailDetail = details?.threads.first { $0.channelId == tailChannel }
            #expect((tailDetail?.seq ?? 0) == (integral ?? 0))

            let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
            let note = DoorayNotification(recId: 1, title: "Development | Thread", subtitle: nil,
                                          body: "Unread reply", deliveredDate: h.clock.now(), isTest: false,
                                          channelId: channel, channelSeq: tail)
            board.showBatch([note], bypassFilter: false)
            try #require(board.snapshot.cards.flatMap(\.messages).map(\.id) == [note.id])
            let fullReads = h.reads
            h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
                fullReads.append(id)
                board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
            }
            h.watcher.onThreadReadThrough = { id, seq, host, _ in board.markThreadRead(channelId: id, through: seq, tenantHost: host) }
            h.setFeed(tail, read: 0)
            h.start()
            h.fetcher.setThreadSnapshot(readDetail.map { .init(threads: [$0]) })
            h.poll()
            #expect(fullReads.elements == (integral == nil ? [] : [channel]))
            #expect(board.snapshot.cards.flatMap(\.messages).map(\.channelSeq) == (integral == nil ? [tail] : []))

            let page: DoorayChannelLogsPage? = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: channel) { continuation.resume(returning: $0) }
            }
            let logHarness = WatcherHarness()
            defer { logHarness.watcher.stop() }
            logHarness.setFeed(tail - 1, read: 0)
            logHarness.start()
            let decodedPage = try #require(page)
            logHarness.fetcher.setPage(decodedPage, for: channel)
            logHarness.setFeed(tail + 1, read: 0)
            logHarness.poll()
            #expect(logHarness.emitted.elements.compactMap(\.channelLogId) == (integral == nil ? ["82"] : ["81", "82"]))
        }
    }

    @Test("A deferred full read cannot retire a newer OS delivery before its socket event")
    func deferredFullReadPreservesNewOSDelivery() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let title = "개발팀 | 운영"
        let old = threadWatcherOSNotification("9101", title: title, body: "이전 답글", at: h.clock.now())
        board.showBatch([old], bypassFilter: false)
        h.watcher.onThreadReadThrough = { id, seq, host, _ in _ = board.markThreadRead(channelId: id, through: seq, tenantHost: host) }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
            _ = board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
        }
        h.setFeed(5, read: 3)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        h.fetcher.deferFeed(true)
        h.setFeed(5, read: 5)
        stream.send(.read(channelId: "9101", through: 5))
        h.watcher.flushForTesting()
        h.scheduler.advance(by: 0.5)
        let new = threadWatcherOSNotification("9101", title: title, body: "새 답글", at: h.clock.now(), recId: 2)
        board.showBatch([new], bypassFilter: false)
        h.watcher.recordOSNotificationDelivered(new)
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()

        #expect(board.snapshot.cards.flatMap(\.messages).map(\.id) == [new.id])
        #expect(board.snapshot.dailyHandledCount == 1)
    }

    @Test("A newer reply prevents full dismissal after a socket read of the previous tail")
    func staleFullRead() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(5, read: 3)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.setFeed(6, read: 5, entries: [h.entry(6)])
        stream.send(.read(channelId: "9101", through: 5))
        h.watcher.flushForTesting()
        #expect(h.partialReads.elements == [5])
        #expect(h.reads.elements.isEmpty)
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [6])
    }

    @Test("A confirmed global read does not consume an unread reply sent after zero was observed")
    func globalReadCutoffDuringAuthorLookup() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        let observedAt = h.clock.now()
        let old = h.entry(2, sender: nil, at: observedAt)
        h.scheduler.advance(by: 0.5)
        let new = h.entry(3, sender: nil)
        h.fetcher.deferLookups(members: true)
        h.setFeed(3, read: 1, entries: [old, new])
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.isEmpty)

        h.scheduler.advance(by: 0.7)
        h.watcher.recordAllRead(before: observedAt)
        h.watcher.flushForTesting()
        h.fetcher.resolveNames(["12": "김개발"])
        h.watcher.flushForTesting()

        #expect(h.emitted.elements.compactMap(\.channelSeq) == [3])
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == [3])
    }

    enum LocalReadClockChange: CaseIterable {
        case unchanged, cachedRollback, queuedClockChangeEvent, staleSource, authorLookupRollback
    }

    @Test("A local read date cannot consume a fresh reply after the clock changes",
          arguments: LocalReadClockChange.allCases, [true, false])
    func localReadCutoffAcrossClockChange(change: LocalReadClockChange, all: Bool) throws {
        let stream = Events()
        let notifications = NotificationCenter()
        let h = WatcherHarness(stream: stream, clockNotifications: notifications)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        let correctedDate = h.clock.now().addingTimeInterval(10)
        h.clock.advance(by: 60)
        func recordLocalRead(originatingClockGeneration: UInt64? = nil) {
            if all {
                h.watcher.recordAllRead(before: h.clock.now(), originatingClockGeneration: originatingClockGeneration)
            } else {
                h.watcher.recordChannelRead(channelId: "9101", at: h.clock.now(), originatingClockGeneration: originatingClockGeneration)
            }
        }
        if change == .queuedClockChangeEvent {
            // Park the watcher in a real synchronous socket-read callback while the local read is queued.
            let entered = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            let reads = h.partialReads
            h.watcher.onThreadReadThrough = { _, seq, _, _ in
                reads.append(seq)
                entered.signal()
                resume.wait()
            }
            stream.send(.read(channelId: "9101", through: 2))
            defer { resume.signal() }
            try #require(entered.wait(timeout: .now() + 30) == .success)
            recordLocalRead()
            // Keep wall time unchanged so comparing the cutoff with now cannot detect this change.
            notifications.post(name: .NSSystemClockDidChange, object: nil)
        } else if change == .staleSource {
            let originatingClockGeneration = h.readClock.sample().generation
            notifications.post(name: .NSSystemClockDidChange, object: nil)
            recordLocalRead(originatingClockGeneration: originatingClockGeneration)
        } else if change != .authorLookupRollback {
            recordLocalRead()
            h.watcher.flushForTesting()
            if change == .cachedRollback { h.clock.set(correctedDate) }
        }
        h.watcher.flushForTesting()
        let waitingForAuthor = change == .authorLookupRollback
        if waitingForAuthor { h.fetcher.deferLookups(members: true) }
        let entries = [h.entry(2), h.entry(3, sender: waitingForAuthor ? nil : "김개발")]
        h.setFeed(3, read: 2, entries: entries)
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        if waitingForAuthor {
            #expect(h.emitted.elements.isEmpty)
            recordLocalRead()
            h.watcher.flushForTesting()
            h.clock.set(correctedDate)
            h.fetcher.resolveNames(["12": "김개발"])
            h.watcher.flushForTesting()
        }

        #expect(h.partialReads.elements == [2])
        #expect(h.emitted.elements.compactMap(\.channelSeq) == (change == .unchanged ? [] : [3]))
    }

    enum InitialSocketReply: CaseIterable {
        case unchangedClock, correctedClock, correctedWithoutNotification, correctedWithDelayedHistory, correctedWithoutSequence, correctedWithoutSocket
    }

    @Test("Initial detail delivers a live socket reply once without replaying pre-start history",
          arguments: InitialSocketReply.allCases)
    func liveSocketReplyDuringInitialDetail(scenario: InitialSocketReply) throws {
        let stream = Events()
        let clockChanges = NotificationCenter()
        let h = WatcherHarness(stream: stream, clockNotifications: clockChanges)
        defer { h.watcher.stop() }
        let actualStart = h.clock.now()
        let old = h.entry(1, at: actualStart.addingTimeInterval(-10))
        let corrected = scenario != .unchangedClock
        if corrected { h.clock.set(actualStart.addingTimeInterval(120)) }
        h.watcher.seedThreadCandidates(["9101"])
        h.fetcher.deferFeed(true)
        h.start()
        try #require(h.fetcher.requestedChannels.elements == [["9101"]])

        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.scheduler.advance(by: 2)
        if corrected {
            h.clock.set(actualStart.addingTimeInterval(2))
            if scenario != .correctedWithoutNotification {
                clockChanges.post(name: .NSSystemClockDidChange, object: nil)
            }
        }
        let isHistory = scenario == .correctedWithDelayedHistory
        let reply = h.entry(2, at: isHistory ? actualStart.addingTimeInterval(-1) : h.clock.now())
        h.setFeed(2, read: 0, entries: [old, reply])
        if scenario != .correctedWithoutSocket {
            stream.send(.changed(channelId: "9101", seq: scenario == .correctedWithoutSequence ? nil : 2))
        }
        h.watcher.flushForTesting()
        try #require(h.emitted.elements.isEmpty)
        h.fetcher.deferFeed(false)
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        let expected: [Int64] = switch scenario {
        case .unchangedClock, .correctedClock, .correctedWithoutNotification: [2]
        case .correctedWithDelayedHistory, .correctedWithoutSequence, .correctedWithoutSocket: []
        }
        #expect(h.emitted.elements.compactMap(\.channelSeq) == expected)
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == (expected.isEmpty ? [2] : [2, 1]))

        stream.send(.changed(channelId: "9101", seq: 2))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == expected)
    }

    @Test("A startup socket hint does not turn pre-start history into a new reply")
    func preStartSocketReplyStaysSilent() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let old = h.entry(1, at: h.clock.now().addingTimeInterval(-10))
        h.watcher.seedThreadCandidates(["9101"])
        h.fetcher.deferFeed(true)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.scheduler.advance(by: 2)
        h.setFeed(1, read: 0, entries: [old])
        stream.send(.changed(channelId: "9101", seq: 1))
        h.watcher.flushForTesting()
        h.fetcher.deferFeed(false)
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.isEmpty)
        #expect(h.reads.elements.isEmpty && h.partialReads.elements.isEmpty)

        h.scheduler.advance(by: 1)
        h.setFeed(2, read: 0, entries: [old, h.entry(2)])
        stream.send(.changed(channelId: "9101", seq: 2))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
    }

    @Test("Delayed local discovery seeds old history without notifying and delivers the first live reply")
    func lateLogSeed() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        let old = h.clock.now().addingTimeInterval(-3)
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9101", seq: 7, readSeq: 0, at: old, entries: [h.entry(7, at: old)]))
        h.watcher.seedThreadCandidates(["9101"])
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.isEmpty)
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == [7])
        h.setFeed(8, read: 0, entries: [h.entry(8)])
        stream.send(.changed(channelId: "9101", seq: 8))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [8])
    }

    @Test("A reply at the startup timestamp remains silent history even when discovered later")
    func startupBoundaryInitialVersusTargeted() throws {
        for offset in [-1.0, 0.0, 1.0] {
            let initial = WatcherHarness()
            defer { initial.watcher.stop() }
            let at = initial.clock.now().addingTimeInterval(offset)
            initial.watcher.seedThreadCandidates(["9101"])
            initial.fetcher.setThreadSnapshot(threadWatcherSnapshot(
                "9101", seq: 1, readSeq: 0, at: at, entries: [initial.entry(1, at: at)]
            ))
            initial.start()
            try #require(initial.fetcher.requestedChannels.elements == [["9101"]])

            let stream = Events()
            let delayed = WatcherHarness(stream: stream)
            defer { delayed.watcher.stop() }
            delayed.fetcher.setThreadSnapshot(.init(threads: []))
            delayed.start()
            stream.send(.connected(memberId: "42"))
            delayed.watcher.flushForTesting()
            delayed.clock.advance(by: 2)
            delayed.fetcher.setThreadSnapshot(threadWatcherSnapshot(
                "9101", seq: 1, readSeq: 0, at: at, entries: [delayed.entry(1, at: at)]
            ))
            delayed.watcher.seedThreadCandidates(["9101"])
            delayed.watcher.flushForTesting()
            try #require(delayed.fetcher.requestedChannels.elements == [[], ["9101"]])
            #expect(initial.watcher.recentNotifications.compactMap(\.channelSeq) == [1])
            #expect(delayed.watcher.recentNotifications.compactMap(\.channelSeq) == [1])

            let expected: [Int64] = offset > 0 ? [1] : []
            #expect(initial.emitted.elements.compactMap(\.channelSeq) == expected, "Initial at offset \(offset)")
            #expect(delayed.emitted.elements.compactMap(\.channelSeq) == expected, "Targeted at offset \(offset)")
        }
    }

    @Test("A socket sequence ahead of channel detail recovers through logs and is emitted once")
    func laggingDetail() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.setFeed(1, read: 1)
        h.fetcher.setPage(.init(entries: [h.entry(2)], hasPrev: false), for: "9101")
        stream.send(.changed(channelId: "9101", seq: 2))
        h.watcher.flushForTesting()
        stream.send(.changed(channelId: "9101", seq: 2))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
    }

    @Test("Partial detail failures retry only missing IDs without another socket event")
    func partialDetails() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.clock.advance(by: 1)
        let first = threadWatcherSnapshot("9101", seq: 1, readSeq: 0, at: h.clock.now(), entries: [h.entry(1)])
        h.fetcher.setThreadSnapshot(.init(threads: first.threads, failedChannelIds: ["9102"]))
        h.watcher.seedThreadCandidates(["9101", "9102"])
        h.watcher.flushForTesting()
        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9102", seq: 1, readSeq: 0, at: h.clock.now(), entries: [h.entry(1, channel: "9102")]))
        h.scheduler.advance(by: 61, drain: h.watcher.flushForTesting)
        #expect(h.fetcher.requestedChannels.elements.last == ["9102"])
        #expect(h.emitted.elements.compactMap(\.channelId) == ["9101", "9102"])
    }

    private final class ObservedDetailFetcher: ChannelLogsFetching, AuthenticatedSessionObserving {
        let enricher: DoorayAttachmentEnricher
        var authenticatedSessionGeneration: UInt64 { enricher.authenticatedSessionGeneration }
        func beginTrackingThreadSession() -> UInt64 { enricher.beginTrackingThreadSession() }
        let completed: AsyncStream<[String]>.Continuation
        private let logFixture: (@Sendable (String) -> DoorayChannelLogsPage?)?
        private let namesCompleted: AsyncStream<Void>.Continuation?

        init(enricher: DoorayAttachmentEnricher, completed: AsyncStream<[String]>.Continuation,
             logFixture: (@Sendable (String) -> DoorayChannelLogsPage?)? = nil,
             namesCompleted: AsyncStream<Void>.Continuation? = nil) {
            self.enricher = enricher
            self.completed = completed
            self.logFixture = logFixture
            self.namesCompleted = namesCompleted
        }

        func resolveMemberNames(
            memberIds: Set<String>, completion: @escaping @Sendable ([String: String]) -> Void
        ) {
            guard let namesCompleted else { completion([:]); return }
            enricher.resolveMemberNames(memberIds: memberIds) { names in
                completion(names)
                namesCompleted.yield()
            }
        }

        func fetchThreadChannels(
            channelIds: [String], expectedHost: String?,
            completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
        ) {
            enricher.fetchThreadChannels(channelIds: channelIds, expectedHost: expectedHost) { [completed] snapshot in
                completion(snapshot)
                completed.yield(channelIds)
            }
        }

        func fetchRecentChannelLogs(
            channelId: String, limit: Int, bypassLogCache: Bool,
            completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
        ) {
            if let logFixture {
                completion(logFixture(channelId))
            } else {
                enricher.fetchRecentChannelLogs(
                    channelId: channelId, limit: limit, bypassLogCache: bypassLogCache, completion: completion
                )
            }
        }
    }

    @Test("Reconnect uses an embedded reply even when detail omits its latest sequence",
          .timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func reconnectWithEmbeddedReply(reportsLatest: Bool, replyAlreadyRead: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "embedded-reply-\(UUID().uuidString.lowercased()).example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            Self.makeValidCookiesSQLite(at: cookieDB, host: host)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let session = Self.makeMockSession()
            let requestedPaths = LockedArray<String>()
            let updated = LockedBox(false)
            let reportLatest = LockedBox(reportsLatest)
            let replyDate = Int64(clock.now().addingTimeInterval(1).timeIntervalSince1970 * 1000)
            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                requestedPaths.append(url.path)
                guard url.path == "/messenger/v1/api/channel/9101" else {
                    throw URLError(.resourceUnavailable)
                }
                let payload: String
                if updated.value {
                    let latest = reportLatest.value ? #""seq":6,"# : ""
                    payload = #"""
                    {"result":{
                      "content":{"type":"thread","channelId":"9101","parentChannelId":"9100",
                        "memberId":"42","members":["42","12"],\#(latest)"readSeq":\#(replyAlreadyRead ? 6 : 5),
                        "unreadCount":\#(replyAlreadyRead ? 0 : 1),"threadLogs":["806","899"]},
                      "references":{"channelLogMap":{
                        "805":{"channelId":"9101","seq":5,"senderId":"12","senderName":"Peer","sentAt":\#(replyDate),"text":"Old reply"},
                        "806":{"seq":6,"senderId":"12","senderName":"Peer","sentAt":\#(replyDate),"text":"New reply"},
                        "899":{"channelId":"9100","seq":99,"senderId":"12","senderName":"Peer","sentAt":\#(replyDate),"text":"Other room"}
                      }}
                    }}
                    """#
                } else {
                    payload = #"{"result":{"content":{"type":"thread","channelId":"9101","parentChannelId":"9100","memberId":"42","members":["42","12"],"seq":5,"readSeq":5}}}"#
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(payload.utf8))
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host),
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let (batches, completed) = AsyncStream<[String]>.makeStream()
            let stream = Events()
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: ObservedDetailFetcher(enricher: enricher, completed: completed),
                settingsStore: MemSettings(), memberIdProvider: { nil }, activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock, scheduler: scheduler, callbackQueue: nil, initialLowPowerMode: false, eventStream: stream
            )
            defer { watcher.stop(); completed.finish() }

            let replies = LockedArray<DoorayNotification>()
            let partial = LockedArray<Int64>()
            let full = LockedArray<Int64>()
            watcher.onNotifications = { $0.forEach { replies.append($0) } }
            watcher.onThreadReadThrough = { _, seq, _, _ in partial.append(seq) }
            watcher.onThreadRead = { _, seq, _, _, _, _ in full.append(seq) }

            var batch = batches.makeAsyncIterator()
            watcher.start()
            try #require(await batch.next() == [])
            watcher.seedThreadCandidates(["9101"])
            try #require(await batch.next() == ["9101"])
            watcher.flushForTesting()
            try #require(watcher.trackedThreadIdsForTesting == ["9101"])
            try #require(replies.elements.isEmpty)

            clock.advance(by: 1)
            updated.value = true
            stream.send(.disconnected)
            stream.send(.connected(memberId: "42"))
            try #require(await batch.next() == ["9101"])
            watcher.flushForTesting()

            #expect(replies.elements.compactMap(\.channelSeq) == (replyAlreadyRead ? [] : [6]))
            #expect(replies.elements.map(\.cleanBody) == (replyAlreadyRead ? [] : ["New reply"]))
            #expect(partial.elements == (replyAlreadyRead && !reportsLatest ? [6] : []))
            #expect(full.elements == (replyAlreadyRead && reportsLatest ? [6] : []))
            #expect(requestedPaths.elements == Array(repeating: "/messenger/v1/api/channel/9101", count: 2))

            if replyAlreadyRead && !reportsLatest {
                reportLatest.value = true
                stream.send(.disconnected)
                stream.send(.connected(memberId: "42"))
                try #require(await batch.next() == ["9101"])
                watcher.flushForTesting()
                #expect(partial.elements == [6])
                #expect(full.elements == [6])
                #expect(replies.elements.isEmpty)
                #expect(requestedPaths.elements == Array(repeating: "/messenger/v1/api/channel/9101", count: 3))
            }
        }
    }

    @Test("Detail recovery retries the failed room, not the room already confirmed ordinary",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func ordinaryRoomDetailRecovery(initialBatch: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "ordinary-room-recovery.example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            Self.makeValidCookiesSQLite(at: cookieDB, host: host)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let session = Self.makeMockSession()
            let requests = LockedArray<String>()
            let recovered = LockedBox(false)
            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                let id = url.lastPathComponent
                requests.append(id)
                let content: String?
                switch id {
                case "9101": content = #"{"type":"direct","channelId":"9101"}"#
                case "9102" where recovered.value:
                    content = #"{"type":"thread","channelId":"9102","parentChannelId":"9100","memberId":"42","members":["42"]}"#
                default: content = nil
                }
                let response = HTTPURLResponse(
                    url: url, statusCode: content == nil ? 500 : 200, httpVersion: nil, headerFields: nil
                )!
                return (response, content.map { Data("{\"result\":{\"content\":\($0)}}".utf8) } ?? Data())
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host),
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let (batches, completed) = AsyncStream<[String]>.makeStream()
            let stream = Events()
            let logger = StubLogger()
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: ObservedDetailFetcher(enricher: enricher, completed: completed),
                settingsStore: MemSettings(), memberIdProvider: { nil }, activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock, scheduler: scheduler, logger: logger, callbackQueue: nil, initialLowPowerMode: false,
                eventStream: stream
            )
            defer { watcher.stop(); completed.finish() }
            var batch = batches.makeAsyncIterator()

            if initialBatch { watcher.seedThreadCandidates(["9101", "9102"]) }
            watcher.start()
            if !initialBatch {
                try #require(await batch.next() == [])
                watcher.flushForTesting()
                stream.send(.connected(memberId: "42"))
                watcher.seedThreadCandidates(["9101", "9102"])
            }
            try #require(await batch.next() == ["9101", "9102"])
            watcher.flushForTesting()
            try #require(requests.elements.sorted() == ["9101", "9102"])
            #expect(watcher.trackedThreadIdsForTesting.isEmpty)
            if initialBatch { #expect(!logger.messages.contains { $0.contains("event=initialized ") }) }

            recovered.withLock { $0 = true }
            scheduler.advance(by: 61, drain: watcher.flushForTesting)
            try #require(await batch.next() == ["9102"])
            watcher.flushForTesting()
            #expect(requests.elements.sorted() == ["9101", "9102", "9102"])
            #expect(watcher.trackedThreadIdsForTesting == ["9102"])
        }
    }

    @Test("Canonical WAPI string sequences identify the same reply, attachment and preview", .timeLimit(.minutes(1)))
    func wapiSequenceRepresentationParity() async throws {
        try await withTempDirectoryAsync { dir in
            let host = "sequence-shapes.example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            Self.makeValidCookiesSQLite(at: cookieDB, host: host)
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let session = Self.makeMockSession()
            let forms: [(literal: String, seq: Int64, matches: Bool)] = [
                ("7", 7, true), (#""7""#, 7, true), ("8", 8, false), ("true", 0, false),
                ("7.5", 0, false), ("-7", 0, false), (#""７""#, 0, false), (#"" 7""#, 0, false),
                (#""9223372036854775808""#, 0, false),
            ]
            let rows = forms.map { form in
                """
                {"channelId":"9101","seq":\(form.literal),"sentAt":1800000000000,
                 "type":4,"text":"Photo caption","attachments":[{"title":"Build result"}],
                 "file":{"id":"81","fileName":"test.png","mimeType":"image/png"}}
                """
            }
            let data = Data("{\"result\":{\"content\":{\"logs\":[\(rows.joined(separator: ","))]}}}".utf8)
            StubURLProtocol.register(host: host) { request in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host),
                session: session, clock: clock, scheduler: FakeScheduler(clock: clock), callbackQueue: nil
            )
            let page = await withCheckedContinuation { continuation in
                enricher.fetchRecentChannelLogs(channelId: "9101") { continuation.resume(returning: $0) }
            }
            let entries = try #require(page?.entries)
            #expect(entries.map(\.seq) == forms.map(\.seq))
            var item = DoorayNotification(recId: 1, title: "Thread", subtitle: nil, body: "Photo caption",
                                          priority: .bot, deliveredDate: clock.now(), isTest: false, channelId: "9101")
            item.channelSeq = 7
            var previewItem = threadWatcherOSNotification(
                "9101", title: "Thread", body: "[사진] test.png", at: clock.now(), recId: 2
            )
            previewItem.channelSeq = 7
            try #require(previewItem.mediaKind == .photo)
            for (form, row) in zip(forms, rows) {
                let log = try #require(JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any])
                #expect(enricher.matchAttachment(in: [log], for: item)?.title == (form.matches ? "Build result" : nil),
                        "Wire sequence \(form.literal)")
                #expect(MediaPreview.path(in: [log], for: previewItem, channelId: "9101")
                        == (form.matches ? "/messenger/v2/api/channel/9101/file/81" : nil),
                        "Wire sequence \(form.literal)")
            }
        }
    }

    @Test("A visited room confirmed ordinary does not produce thread replies",
          .timeLimit(.minutes(1)), arguments: ["direct", "malformed", "thread"])
    func visitedRoomDetailSupersedesStaleMembership(detail: String) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "visited-detail.example.invalid"
            let cookieDB = dir.appendingPathComponent("Cookies").path
            Self.makeValidCookiesSQLite(at: cookieDB, host: host)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let session = Self.makeMockSession()
            let stage = LockedBox("initial")
            let requested = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = request.url!
                requested.append(url.lastPathComponent)
                let content: String
                switch stage.value {
                case "initial":
                    content = #"{"type":"thread","channelId":"9101","parentChannelId":"9100","memberId":"42","members":["42"],"seq":1,"readSeq":1}"#
                case "thread":
                    content = #"{"type":"thread","channelId":"9101","parentChannelId":"9100","memberId":"42","members":["42"],"seq":2,"readSeq":1}"#
                case "direct":
                    content = #"{"type":"direct","channelId":"9101"}"#
                default:
                    content = #"{"channelId":"9101"}"#
                }
                let data = Data("{\"result\":{\"content\":\(content)}}".utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB, deepLinkResolver: StubResolver(apiHost: host),
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let (batches, completed) = AsyncStream<[String]>.makeStream()
            let logRequests = LockedArray<String>()
            let emitted = LockedArray<DoorayNotification>()
            let fetcher = ObservedDetailFetcher(enricher: enricher, completed: completed) { id in
                logRequests.append(id)
                return .init(entries: [
                    .init(id: "m2", channelId: id, seq: 2, type: 0, senderId: "12", senderName: "Sender",
                          sentAt: clock.now(), text: "New message", isBotMessage: false, attachment: nil)
                ], hasPrev: false)
            }
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher, settingsStore: MemSettings(), memberIdProvider: { nil },
                activeChannelIdProvider: { nil }, clock: clock, monotonicClock: clock, calendar: StubCal(), scheduler: scheduler,
                callbackQueue: nil, unreadCheckDelay: 1, minPollCooldown: 0, initialLowPowerMode: false
            )
            defer { watcher.stop(); completed.finish() }
            watcher.onNotifications = { emitted.append(contentsOf: $0) }
            watcher.seedThreadCandidates(["9101"])
            watcher.start()
            var batch = batches.makeAsyncIterator()
            try #require(await batch.next() == ["9101"])
            watcher.flushForTesting()
            try #require(watcher.trackedThreadIdsForTesting == ["9101"])
            try #require(emitted.isEmpty)

            watcher.recordChannelTransition(.init(fromChannelId: "9101", toChannelId: "9200",
                                                  fromTitle: nil, toKnownTitles: []), activeChannelId: "9200")
            stage.withLock { $0 = detail }
            watcher.recordUnreadCountIncreased(activeChannelId: "9200")
            watcher.flushForTesting()
            scheduler.advance(by: 1, drain: watcher.flushForTesting)
            try #require(await batch.next() == ["9101"])
            watcher.flushForTesting()
            try #require(requested.elements == ["9101", "9101"])

            #expect(logRequests.elements == (detail == "thread" ? ["9101"] : []))
            #expect(emitted.elements.compactMap(\.channelSeq) == (detail == "thread" ? [2] : []))
            #expect(watcher.trackedThreadIdsForTesting == (detail == "direct" ? [] : ["9101"]))
        }
    }

    @Test("An unrelated OS delivery does not satisfy disconnected thread polling",
          arguments: ["none", "unrelated", "title-inferred", "matching"])
    func unreadDemandNeedsThreadEvidence(osDelivery: String) {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        h.clock.advance(by: 1)
        h.setFeed(2, read: 1, entries: [h.entry(2, body: "Thread reply")])
        h.watcher.recordUnreadCountIncreased(activeChannelId: nil)
        h.watcher.flushForTesting()
        if osDelivery != "none" {
            let matching = osDelivery == "matching"
            var os = threadWatcherOSNotification(
                matching || osDelivery == "title-inferred" ? "9101" : "9200",
                title: osDelivery == "title-inferred" ? "Ordinary room" : "Thread",
                body: matching || osDelivery == "unrelated" ? "Thread reply" : "Unrelated message", at: h.clock.now()
            )
            if matching { os.channelSeq = 2 }
            os.channelIdInferredFromTitle = osDelivery == "title-inferred"
            h.watcher.recordOSNotificationDelivered(os)
            h.watcher.flushForTesting()
        }
        h.scheduler.advance(by: 8, drain: h.watcher.flushForTesting)
        if osDelivery != "matching" {
            #expect(h.fetcher.feedPollCount() == 2)
            #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
        } else {
            #expect(h.fetcher.feedPollCount() == 1)
            #expect(h.emitted.isEmpty)
        }
    }

    @Test("Disconnected recovery from partial startup detail only delivers post-start replies")
    func disconnectedPartialStartupDetails() throws {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        let startedAt = h.clock.now()
        let earlier = startedAt.addingTimeInterval(-10)
        let seeded = threadWatcherSnapshot("9101", seq: 1, readSeq: 0, at: earlier, entries: [h.entry(1, at: earlier)])
        h.fetcher.setThreadSnapshot(.init(threads: seeded.threads, failedChannelIds: ["9102"]))
        h.watcher.seedThreadCandidates(["9101", "9102"])
        h.start()
        try #require(h.fetcher.requestedChannels.elements == [["9101", "9102"]])
        try #require(h.emitted.isEmpty)

        h.clock.advance(by: 1)
        let recovered = threadWatcherSnapshot("9102", seq: 3, readSeq: 0, at: h.clock.now(), entries: [
            h.entry(1, channel: "9102", at: earlier), h.entry(2, channel: "9102", at: startedAt),
            h.entry(3, channel: "9102"),
        ])
        h.fetcher.setThreadSnapshot(.init(threads: seeded.threads + recovered.threads))
        h.poll()
        try #require(h.fetcher.requestedChannels.elements == [["9101", "9102"], ["9101", "9102"]])
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [3])
        #expect(h.reads.isEmpty && h.partialReads.isEmpty)
    }

    @Test("Queued notification hints are not reused after switching tenants", arguments: [false, true], [false, true])
    func queuedLogHintStaysInItsTenant(fromStartupLog: Bool, beforeWatcherStart: Bool) throws {
        final class GatedSocket: ThreadEventStreaming, @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            private let firstStart = LockedBox(true)

            func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) {
                let shouldWait = firstStart.withLock { first in
                    let result = first
                    first = false
                    return result
                }
                if shouldWait {
                    entered.signal()
                    resume.wait()
                }
            }

            func stop() {}
        }

        try withTempDirectory { dir in
            let alpha = "alpha.dooray.com"
            let beta = "beta.dooray.com"
            let host = LockedBox<String?>(alpha)
            let log = dir.appendingPathComponent("log.log")
            let stream = GatedSocket()
            let h = WatcherHarness(stream: stream, apiHostProvider: { host.value })
            h.fetcher.setThreadSnapshot(.init(threads: []))
            var initial = SettingsSnapshot()
            initial.cachedTitleMappingScope = TitleMappingScope(
                discriminator: DoorayDeepLinkResolver.tenantDiscriminator(for: alpha), historyCutoff: nil
            )
            let settings = MemSettings(initial)
            let logs = DoorayLogWatcher(logDirPath: dir.path, logFilePath: log.path, clock: h.clock,
                                        settingsStore: settings, callbackQueue: nil, apiHostProvider: { host.value })
            let replies = h.watcher
            let hints = LockedArray<String>()
            logs.onThreadCandidates = { ids, tenantHost in
                ids.forEach { hints.append($0) }
                replies.seedThreadCandidates(ids, tenantHost: tenantHost)
            }
            let oldID = "9101"
            let newID = "9102"
            func appendHint(_ id: String) throws {
                let file = try FileHandle(forWritingTo: log)
                defer { try? file.close() }
                try file.seekToEnd()
                try file.write(contentsOf: Data("[info] 노티 :: {\"channelId\":\"\(id)\",\"title\":\"Room | Topic\"}\n".utf8))
            }

            func deliverOldHint() throws {
                if fromStartupLog {
                    try appendHint(oldID)
                    logs.seedForTesting()
                } else {
                    logs.seedForTesting()
                    try appendHint(oldID)
                    logs.readIncrementalForTesting()
                }
                try #require(hints.elements == [oldID])
            }

            try Data().write(to: log)
            defer { h.watcher.stop() }
            if beforeWatcherStart {
                try deliverOldHint()
                h.watcher.flushForTesting()
                host.withLock { $0 = beta }
                stream.resume.signal()
                h.watcher.start()
            } else {
                h.watcher.start()
                defer { stream.resume.signal() }
                try #require(stream.entered.wait(timeout: .now() + 30) == .success)
                try deliverOldHint()
                host.withLock { $0 = beta }
            }
            h.watcher.flushForTesting()
            #expect(!h.fetcher.requestedChannels.elements.flatMap { $0 }.contains(oldID))

            logs.readIncrementalForTesting()
            try appendHint(newID)
            logs.readIncrementalForTesting()
            h.watcher.flushForTesting()
            #expect(hints.elements == [oldID, newID])
            #expect(h.fetcher.requestedChannels.elements.filter { !$0.isEmpty } == [[newID]])
            #expect(h.fetcher.requestedDetailHosts.elements == [beta])
        }
    }

    enum QueuedReadTransition: CaseIterable {
        case connected, disconnected, lowPower, reconnected
    }

    @Test("Only live socket reads and independently verified detail reads retire queued replies",
          arguments: QueuedReadTransition.allCases)
    func queuedSocketReadRequiresCurrentConnection(transition: QueuedReadTransition) {
        let stream = Events()
        let callbacks = DispatchQueue(label: "queued-thread-read")
        let h = WatcherHarness(stream: stream, callbackQueue: callbacks)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "개발팀", topic: "첫 댓글")
        board.showBatch((Int64(4)...6).map { seq in
            DoorayNotification(recId: 0, title: "개발팀 | 첫 댓글", subtitle: nil, body: "Reply \(seq)",
                               deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
                               thread: thread, channelSeq: seq)
        })
        let reads = h.partialReads
        h.watcher.onThreadReadThrough = { id, seq, host, _ in
            reads.append(seq)
            board.markThreadRead(channelId: id, through: seq, tenantHost: host)
        }
        func visibleSequences() -> [Int64] {
            board.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted()
        }

        h.setFeed(6, read: 3)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        callbacks.sync {}
        #expect(visibleSequences() == [4, 5, 6])

        callbacks.suspend()
        stream.send(.read(channelId: thread.channelId, through: 5))
        h.watcher.flushForTesting()
        switch transition {
        case .connected:
            break
        case .lowPower:
            h.watcher.setLowPowerMode(true)
        case .disconnected, .reconnected:
            stream.send(.disconnected)
        }
        h.watcher.flushForTesting()
        if transition != .connected {
            // The server independently confirms only reply 4 while the socket receipt is queued.
            h.setFeed(6, read: 4)
            h.poll()
            if transition == .reconnected {
                stream.send(.connected(memberId: "42"))
                h.watcher.flushForTesting()
            }
        }
        callbacks.resume()
        callbacks.sync {}
        h.watcher.flushForTesting()

        if transition == .connected {
            #expect(reads.elements == [5])
            #expect(visibleSequences() == [6])
        } else {
            #expect(reads.elements == [4])
            #expect(visibleSequences() == [5, 6])

            h.setFeed(6, read: 5)
            if transition == .lowPower {
                h.watcher.setLowPowerMode(false)
                h.watcher.flushForTesting()
            }
            if transition != .reconnected {
                stream.send(.connected(memberId: "42"))
                h.watcher.flushForTesting()
            } else {
                h.poll()
            }
            callbacks.sync {}
            #expect(reads.elements == [4, 5])
            #expect(visibleSequences() == [6])
        }
    }

    enum LateReplyRead: CaseIterable {
        case previousSequence, sameSequence, disconnected
    }

    @Test("A queued reply cannot arrive after a live socket read covers it, even for a direct mention",
          arguments: LateReplyRead.allCases, [false, true])
    func lateReplyHonorsQueuedSocketRead(read: LateReplyRead, directMention: Bool) {
        let stream = Events()
        let callbacks = DispatchQueue(label: "late-thread-reply")
        let host = "thread.example.test"
        let account: UInt64 = 17
        let h = WatcherHarness(stream: stream, apiHostProvider: { host },
                               accountGenerationProvider: { account }, callbackQueue: callbacks)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let thread = ThreadIdentity(channelId: "9101", parentRoom: "개발팀", topic: "첫 댓글")
        var earlier = DoorayNotification(recId: 0, title: "개발팀 | 첫 댓글", subtitle: nil, body: "Earlier reply",
                                         deliveredDate: h.clock.now(), isTest: false, channelId: thread.channelId,
                                         thread: thread, channelSeq: 5)
        earlier.tenantHost = host
        earlier.roomReadAccountGeneration = account
        board.show(earlier)
        let emitted = h.emitted
        let reads = h.partialReads
        h.watcher.onNotifications = { items in
            items.forEach { emitted.append($0) }
            board.showBatch(items, bypassFilter: false)
        }
        h.watcher.onThreadReadThrough = { id, seq, tenantHost, generation in
            reads.append(seq)
            board.markThreadRead(channelId: id, through: seq, tenantHost: tenantHost, accountGeneration: generation)
        }
        func visibleSequences() -> [Int64] {
            board.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted()
        }

        let earlierRead: Int64 = read == .previousSequence ? 4 : 5
        h.setFeed(5, read: earlierRead, viewerId: "42")
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        callbacks.sync {}
        #expect(visibleSequences() == [5])

        h.fetcher.deferFeed(true)
        let requestCount = h.fetcher.feedPollCount()
        callbacks.suspend()
        stream.send(.changed(channelId: thread.channelId, seq: 6))
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == requestCount + 1)
        stream.send(.read(channelId: thread.channelId, through: read == .previousSequence ? 5 : 6))
        h.watcher.flushForTesting()
        // The older detail request finishes after the read arrives but before callbacks can apply it.
        let reply = DoorayChannelLogEntry(id: "m6", channelId: thread.channelId, seq: 6, type: 0, senderId: "12",
                                         senderName: "Sender", sentAt: h.clock.now(), text: "Late reply",
                                         isBotMessage: false, attachment: nil, mentionedMemberIds: directMention ? ["42"] : [])
        h.setFeed(6, read: earlierRead, entries: [reply], viewerId: "42")
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        if read == .disconnected {
            stream.send(.disconnected)
            h.watcher.flushForTesting()
        }
        #expect(emitted.elements.isEmpty)
        #expect(reads.elements.isEmpty)
        callbacks.resume()
        callbacks.sync {}
        h.watcher.flushForTesting()
        callbacks.sync {}

        let covered = read == .sameSequence
        switch read {
        case .previousSequence:
            #expect(reads.elements == [5])
            #expect(visibleSequences() == [6])
        case .sameSequence:
            #expect(reads.elements == [6])
            #expect(visibleSequences().isEmpty)
            board.replayNotification(id: earlier.id)
            #expect(visibleSequences() == [5])
        case .disconnected:
            #expect(reads.elements.isEmpty)
            #expect(visibleSequences() == [5, 6])
        }
        #expect(emitted.elements.compactMap(\.channelSeq) == (covered ? [] : [6]))
        #expect(emitted.elements.filter(\.hasDirectMemberMention).compactMap(\.channelSeq) ==
                (!covered && directMention ? [6] : []))
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == (covered ? [] : [6]))
    }

    @Test("A read for an unconfirmed thread does not override detail progress after disconnect")
    func pendingSocketReadDoesNotSurviveDisconnect() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        h.fetcher.deferFeed(true)
        stream.send(.changed(channelId: "9101", seq: 6))
        stream.send(.read(channelId: "9101", through: 5))
        h.watcher.flushForTesting()
        stream.send(.disconnected)
        h.watcher.flushForTesting()
        h.setFeed(6, read: 4, entries: [h.entry(5), h.entry(6)])
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()

        #expect(h.partialReads.elements == [4])
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [5, 6])
    }

    @Test("Reconnection reconciles known threads; sleeping and stopped sockets cannot deliver stale events")
    func socketResume() throws {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        let oldSink = try #require(stream.sinks.elements.first)
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.setFeed(1, read: 1)
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        stream.send(.disconnected)
        h.setFeed(2, read: 1, entries: [h.entry(2)])
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        #expect(h.fetcher.requestedChannels.elements.last == ["9101"])
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
        h.watcher.setDisplaySleeping(true)
        h.watcher.flushForTesting()
        #expect(stream.stops.elements.count == 1)
        h.watcher.setDisplaySleeping(false)
        h.watcher.flushForTesting()
        #expect(stream.sinks.elements.count == 2)
        oldSink(.changed(channelId: "1234"))
        h.watcher.flushForTesting()
        h.watcher.stop()
        stream.send(.changed(channelId: "9999"))
        h.watcher.flushForTesting()
        #expect(!h.fetcher.requestedChannels.elements.flatMap { $0 }.contains { ["1234", "9999"].contains($0) })
    }

    @Test("A tenant switch discovers thread replies even while the old socket stays healthy")
    func healthySocketTenantSwitch() throws {
        final class TenantStream: ThreadEventStreaming, @unchecked Sendable {
            private typealias Receiver = @Sendable (ThreadSocketEvent) -> Void
            private let resolver: DoorayDeepLinkResolver
            private let lock = NSLock()
            private var connection: (host: String, receive: Receiver)?
            let openedHosts = LockedArray<String>()

            init(resolver: DoorayDeepLinkResolver) { self.resolver = resolver }

            func start(_ receive: @escaping @Sendable (ThreadSocketEvent) -> Void) {
                guard let host = resolver.apiHost else { return }
                lock.withLock { connection = (host, receive) }
                openedHosts.append(host)
                receive(.connected(memberId: host == "alpha.dooray.com" ? "42" : "43"))
            }

            func stop() { lock.withLock { connection = nil } }

            func publish(_ event: ThreadSocketEvent, on host: String) {
                let receiver = lock.withLock { connection?.host == host ? connection?.receive : nil }
                receiver?(event)
            }
        }

        try withTempDirectory { dir in
            let alpha = "alpha.dooray.com"
            let beta = "beta.dooray.com"
            let config = dir.appendingPathComponent("config.json")
            func selectTenant(_ host: String) throws {
                try #"{"tenantDomains":[{"domain":"\#(host)"}]}"#.write(to: config, atomically: true, encoding: .utf8)
            }
            try selectTenant(alpha)
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let stream = TenantStream(resolver: resolver)
            let h = WatcherHarness(stream: stream, apiHostProvider: { resolver.apiHost })
            defer { h.watcher.stop() }
            h.fetcher.setThreadSnapshot(.init(threads: []))
            h.start()
            try #require(stream.openedHosts.elements == [alpha])

            h.scheduler.advance(by: 1)
            h.fetcher.setThreadSnapshot(threadWatcherSnapshot(
                "9101", seq: 1, readSeq: 0, at: h.clock.now(), entries: [h.entry(1)], viewerId: "42"
            ))
            stream.publish(.changed(channelId: "9101", seq: 1), on: alpha)
            h.watcher.flushForTesting()
            try #require(h.emitted.elements.compactMap(\.channelId) == ["9101"])
            try #require(h.scheduler.repeatingIntervals == [60])

            try selectTenant(beta)
            try #require(resolver.apiHost == beta)
            h.scheduler.advance(by: 121, drain: h.watcher.flushForTesting)
            let betaReply = threadWatcherSnapshot(
                "9102", seq: 1, readSeq: 0, at: h.clock.now(),
                entries: [h.entry(1, channel: "9102")], viewerId: "43"
            )
            let betaEvent = ThreadSocketEvent.changed(channelId: "9102", seq: 1)
            h.fetcher.setThreadSnapshot(betaReply)
            stream.publish(betaEvent, on: beta)
            h.watcher.flushForTesting()
            #expect(h.emitted.elements.compactMap(\.channelId) == ["9101", "9102"],
                    "Opened hosts: \(stream.openedHosts.elements); detail requests: \(h.fetcher.requestedChannels.elements)")

            // A deliberate restart is a positive control, not part of the healthy-socket scenario.
            h.fetcher.setThreadSnapshot(.init(threads: []))
            h.watcher.setDisplaySleeping(true)
            h.watcher.flushForTesting()
            h.watcher.setDisplaySleeping(false)
            h.watcher.flushForTesting()
            try #require(stream.openedHosts.elements.last == beta)
            h.fetcher.setThreadSnapshot(betaReply)
            stream.publish(betaEvent, on: beta)
            h.watcher.flushForTesting()
            #expect(h.emitted.elements.compactMap(\.channelId).filter { $0 == "9102" } == ["9102"])
        }
    }

    @Test("Reused thread and reply IDs do not share read receipts across tenants")
    func tenantSwitchIsolatesThreadReads() throws {
        try withTempDirectory { dir in
            let config = dir.appendingPathComponent("config.json")
            func selectTenant(_ host: String) throws {
                try #"{"tenantDomains":[{"domain":"\#(host)"}]}"#.write(to: config, atomically: true, encoding: .utf8)
            }
            try selectTenant("alpha.dooray.com")
            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let stream = Events()
            let h = WatcherHarness(stream: stream, apiHostProvider: { resolver.apiHost })
            defer { h.watcher.stop() }
            let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
            let channel = "9101"
            let emitted = h.emitted
            h.watcher.onNotifications = { items in
                for item in items { emitted.append(item) }
                board.showBatch(items, bypassFilter: false)
            }
            h.watcher.onThreadReadThrough = { id, seq, host, _ in
                board.markThreadRead(channelId: id, through: seq, tenantHost: host)
            }
            h.watcher.onThreadRead = { id, seq, titles, cutoff, host, _ in
                board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff, tenantHost: host)
            }
            let dbPath = dir.appendingPathComponent("db").path
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, "CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier TEXT);")
                execSQLite(db, "CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);")
                execSQLite(db, "INSERT INTO app VALUES (1, 'com.dooray.messenger');")
            }
            let osWatcher = UserNotedWatcher(
                dbDirPath: dir.path, clock: h.clock, scheduler: h.scheduler, callbackQueue: nil,
                apiHostProvider: { resolver.apiHost }
            )
            let osItems = LockedArray<DoorayNotification>()
            osWatcher.onEvent = { [threadWatcher = h.watcher] event in
                guard case .notifications(let items) = event else { return }
                for var item in items {
                    item.channelId = channel
                    board.show(item)
                    threadWatcher.recordOSNotificationDelivered(item)
                    osItems.append(item)
                }
            }
            osWatcher.pollOnceForTesting()
            func publishOS(_ recId: Int64, title: String) throws -> DoorayNotification {
                h.clock.advance(by: 1)
                withTempSQLiteDB(at: dbPath) { db in
                    insertTestRecord(db, recId: recId, appId: 1, deliveredDate: h.clock.now(),
                                     data: makeNotifPlist(title: title, subtitle: "", body: "Sender: OS only"))
                }
                osWatcher.pollOnceForTesting()
                h.watcher.flushForTesting()
                return try #require(osItems.elements.last(where: { $0.recId == recId }))
            }
            func visibleIDs() -> Set<UUID> { Set(board.snapshot.cards.flatMap(\.messages).map(\.id)) }
            func publish(_ seq: Int64, read: Int64, body: String) throws -> DoorayNotification {
                h.clock.advance(by: 1)
                h.setFeed(seq, read: read, entries: [h.entry(seq, body: body)], viewerId: "42")
                stream.send(.changed(channelId: channel, seq: seq))
                h.watcher.flushForTesting()
                return try #require(emitted.elements.last(where: { $0.channelSeq == seq && $0.cleanBody == body }))
            }

            h.fetcher.setThreadSnapshot(.init(threads: []))
            h.start()
            stream.send(.connected(memberId: "42"))
            let alphaRead = try publish(1, read: 0, body: "alpha read")
            h.setFeed(1, read: 1, viewerId: "42")
            stream.send(.read(channelId: channel, through: 1))
            h.watcher.flushForTesting()
            try #require(visibleIDs().isEmpty)
            board.show(alphaRead)
            #expect(visibleIDs().isEmpty, "The same tenant still suppresses a previously read automatic delivery")
            board.replayNotification(id: alphaRead.id)
            #expect(visibleIDs() == [alphaRead.id], "Explicit replay restores a read reply")
            let alphaUnread = try publish(2, read: 1, body: "alpha unread")
            let alphaOS = try publishOS(1, title: alphaUnread.title)

            try selectTenant("beta.dooray.com")
            stream.send(.disconnected) // The old socket callback notices the changed host.
            h.watcher.flushForTesting()
            try #require(stream.sinks.elements.count == 2)
            stream.send(.connected(memberId: "42")) // Member IDs can be reused too.
            let betaFirst = try publish(1, read: 0, body: "beta first")
            #expect(visibleIDs().contains(betaFirst.id), "Alpha's cursor must not suppress a new Beta reply")
            let betaNext = try publish(2, read: 0, body: "beta next")
            // Only receipts arriving after the OS watcher observes the switch are attributable to Beta.
            osWatcher.pollOnceForTesting()
            let betaOS = try publishOS(2, title: betaNext.title)
            #expect(betaOS.tenantHost == "beta.dooray.com")
            #expect(!betaOS.hasUnverifiedTenantOrigin)
            #expect(visibleIDs() == [alphaRead.id, alphaUnread.id, alphaOS.id, betaFirst.id, betaNext.id, betaOS.id],
                    "Reused server message identities must remain distinct")

            h.setFeed(2, read: 2, viewerId: "42")
            stream.send(.read(channelId: channel, through: 2))
            h.watcher.flushForTesting()
            #expect(visibleIDs() == [alphaRead.id, alphaUnread.id, alphaOS.id],
                    "Beta's receipt retires only Beta deliveries, including the OS notification without a sequence")
            board.markAllRead(includeTest: true)
            #expect(visibleIDs().isEmpty, "Explicit read-all still clears the board")
        }
    }

    @Test("Changing the authenticated member rejects a held detail and discards prior read state")
    func accountReconnectRejectsPreviousMemberRead() throws {
        let stream = Events()
        let host = "shared.example.invalid"
        let account = LockedBox(UInt64(0))
        let h = WatcherHarness(stream: stream, apiHostProvider: { host }, accountGenerationProvider: { account.value })
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: h.scheduler)
        let emitted = h.emitted
        let partialReads = h.partialReads
        h.watcher.onNotifications = { items in
            items.forEach { emitted.append($0) }
            board.showBatch(items, bypassFilter: false)
        }
        h.watcher.onThreadReadThrough = { id, seq, host, generation in
            partialReads.append(seq)
            board.markThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: generation)
        }
        let channel = "9101"
        func snapshot(viewer: String, seq: Int64, read: Int64, entries: [DoorayChannelLogEntry] = []) -> DoorayThreadChannelsSnapshot {
            threadWatcherSnapshot(channel, seq: seq, readSeq: read, at: h.clock.now(), entries: entries, viewerId: viewer)
        }

        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        h.fetcher.setThreadSnapshot(snapshot(viewer: "42", seq: 4, read: 4))
        stream.send(.changed(channelId: channel))
        h.watcher.flushForTesting()
        try #require(h.fetcher.requestedChannels.elements.last == [channel])
        stream.send(.read(channelId: channel, through: 100))
        h.watcher.recordChannelRead(channelId: channel, at: h.clock.now(), tenantHost: host, accountGeneration: 0)
        h.watcher.recordAllRead(before: h.clock.now(), tenantHost: host, accountGeneration: 0)
        h.watcher.flushForTesting()
        try #require(partialReads.elements == [100])
        let initialReads = h.reads.elements
        let initialPartialReads = h.partialReads.elements

        h.fetcher.deferFeed(true)
        h.fetcher.setThreadSnapshot(snapshot(viewer: "42", seq: 107, read: 107))
        let requestsBefore = h.fetcher.feedPollCount()
        stream.send(.changed(channelId: channel, seq: 107))
        h.watcher.flushForTesting()
        try #require(h.fetcher.feedPollCount() == requestsBefore + 1)

        stream.send(.disconnected)
        h.watcher.flushForTesting()
        account.withLock { $0 += 1 }
        stream.send(.connected(memberId: "43"))
        h.watcher.flushForTesting()
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()

        #expect(h.reads.elements == initialReads)
        #expect(h.partialReads.elements == initialPartialReads)
        try #require(h.fetcher.feedPollCount() == requestsBefore + 2)
        h.fetcher.deferFeed(false)
        h.clock.advance(by: 1)
        let unread: [Int64] = Array(2...6)
        h.fetcher.setThreadSnapshot(snapshot(
            viewer: "43", seq: 6, read: 1, entries: unread.map { h.entry($0) }
        ))
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(partialReads.elements == [100, 1])
        #expect(h.emitted.elements.compactMap(\.channelSeq) == unread)
        #expect(h.emitted.elements.map(\.roomReadAccountGeneration) == unread.map { _ in 1 })
        #expect(Set(board.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq)) == Set(unread))
        #expect(h.fetcher.requestedLogChannels.isEmpty)
    }

    @Test(arguments: [false, true])
    func queuedThreadCallbacksFollowObservedAccount(changesAccount: Bool) throws {
        let host = "shared.example.invalid"
        let stream = Events()
        let account = LockedBox(UInt64(0))
        let callbacks = DispatchQueue(label: "Queued thread deliveries")
        let h = WatcherHarness(
            stream: stream, apiHostProvider: { host }, accountGenerationProvider: { account.value }, callbackQueue: callbacks
        )
        defer { h.watcher.stop() }
        let confirmed = LockedArray<UInt64?>()
        h.watcher.onThreadsConfirmed = { _, _, generation in confirmed.append(generation) }

        func enqueue() throws {
            callbacks.suspend()
            defer { callbacks.resume() }
            h.start()
            stream.send(.connected(memberId: "42"))
            h.clock.advance(by: 1)
            h.setFeed(2, read: 1, entries: [h.entry(2)], viewerId: "42")
            stream.send(.changed(channelId: "9101", seq: 2))
            h.watcher.flushForTesting()
            try #require(h.watcher.recentNotifications.isEmpty)
            if changesAccount {
                account.withLock { $0 += 1 }
                #expect(h.watcher.recentNotifications.isEmpty)
            }
        }

        try enqueue()
        callbacks.sync {}
        let expected: [Int64?] = changesAccount ? [] : [2]
        #expect(h.emitted.elements.map(\.channelSeq) == expected)
        #expect(h.watcher.recentNotifications.map(\.channelSeq) == expected)
        #expect(h.partialReads.elements == (changesAccount ? [] : [1]))
        #expect(confirmed.elements == (changesAccount ? [] : [0]))
    }

    @Test("A held sender lookup cannot deliver a reply after a same-host account change",
          .timeLimit(.minutes(1)), arguments: ["unchangedAccount", "duringLookup", "beforeCallback", "profileBeforeCallback"])
    func senderLookupAcrossSameHostAccountChange(replacementTiming: String) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "sender-session-\(UUID().uuidString.lowercased()).example.invalid"
            let cookie = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("replacement.sqlite")
            Self.makeValidCookiesSQLite(at: cookie.path, host: host, cookieValue: "fixture-a")
            Self.makeValidCookiesSQLite(at: replacement.path, host: host,
                                        cookieValue: replacementTiming == "unchangedAccount" ? "fixture-a" : "fixture-b")
            let original = StatSnapshot.capture(path: cookie.path)
            let next = StatSnapshot.capture(path: replacement.path)
            try #require(original.exists && next.exists && original.inode != next.inode)

            @Sendable func rotate() throws {
                try FileManager.default.removeItem(at: cookie)
                try FileManager.default.moveItem(at: replacement, to: cookie)
            }

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let resolver = StubResolver(apiHost: host)
            let session = Self.makeMockSession()
            let sentAt = Int64(clock.now().addingTimeInterval(1).timeIntervalSince1970 * 1000)
            let memberRequests = LockedArray<StatSnapshot>()
            let viewer = LockedBox("42")
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                let body: String
                switch url.path {
                case "/messenger/v1/api/channel/9101":
                    let member = viewer.value
                    let sender = member == "42" ? "" : #","senderName":"Fixture Sender""#
                    let text = member == "42" ? "Synthetic older reply" : "Synthetic current reply"
                    body = #"""
                    {"result":{
                      "content":{"type":"thread","channelId":"9101","parentChannelId":"9100",
                        "memberId":"\#(member)","members":["\#(member)","12"],"seq":1,"readSeq":0,"unreadCount":1},
                      "references":{"channelLogMap":{"81":{
                        "id":"81","channelId":"9101","seq":1,"type":0,"senderId":"12"\#(sender),
                        "sentAt":\#(sentAt),"text":"\#(text)"
                      }}}
                    }}
                    """#
                case "/v2/wapi/members":
                    memberRequests.append(StatSnapshot.capture(path: cookie.path))
                    if replacementTiming == "unchangedAccount" || replacementTiming == "duringLookup" { try rotate() }
                    // An empty lookup is valid in the same session; it is not a session identity.
                    body = #"{"result":{"content":[]}}"#
                case "/messenger/v1/api/members/me" where replacementTiming == "profileBeforeCallback":
                    body = #"{"result":{"content":{"id":"43","accessToken":"fixture","websocketUrl":"/socket"}}}"#
                default:
                    throw URLError(.resourceUnavailable)
                }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookie.path, deepLinkResolver: resolver,
                session: session, clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            let (batches, completed) = AsyncStream<[String]>.makeStream()
            let (lookups, namesCompleted) = AsyncStream<Void>.makeStream()
            let stream = Events()
            let callbackQueue = DispatchQueue(label: "sender-session-test")
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: ObservedDetailFetcher(enricher: enricher, completed: completed, namesCompleted: namesCompleted),
                settingsStore: MemSettings(), memberIdProvider: { nil }, activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock, scheduler: scheduler, callbackQueue: callbackQueue, initialLowPowerMode: false,
                eventStream: stream, apiHostProvider: { resolver.apiHost },
                accountGenerationProvider: { enricher.observedAccountGeneration },
                matchesObservedViewer: { enricher.matchesObservedThreadViewer(host: $0, memberId: $1) }
            )
            defer { watcher.stop(); completed.finish(); namesCompleted.finish() }
            let emitted = LockedArray<DoorayNotification>()
            let confirmed = LockedArray<String>()
            watcher.onNotifications = { emitted.append(contentsOf: $0) }
            watcher.onThreadsConfirmed = { items, _, _ in confirmed.append(contentsOf: items.map(\.channelId)) }
            var batch = batches.makeAsyncIterator()
            var lookup = lookups.makeAsyncIterator()
            callbackQueue.suspend()
            var suspended = true
            defer { if suspended { callbackQueue.resume() } }
            watcher.start()
            try #require(await batch.next() == [])
            watcher.flushForTesting()
            stream.send(.connected(memberId: "42"))
            stream.send(.changed(channelId: "9101", seq: 1))
            try #require(await batch.next() == ["9101"])
            try #require(await lookup.next() != nil)
            watcher.flushForTesting()
            if replacementTiming == "beforeCallback" || replacementTiming == "profileBeforeCallback" {
                try #require(watcher.recentNotifications.isEmpty)
                try rotate()
                if replacementTiming == "profileBeforeCallback" {
                    try #require(await enricher.authorizeThreadSocket()?.memberId == "43")
                }
            }
            callbackQueue.resume()
            suspended = false
            callbackQueue.sync {}

            try #require(memberRequests.elements == [original])
            try #require(StatSnapshot.capture(path: cookie.path) == next)
            let expected: [Int64] = replacementTiming == "unchangedAccount" ? [1] : []
            #expect(emitted.elements.compactMap(\.channelSeq) == expected)
            #expect(watcher.recentNotifications.compactMap(\.channelSeq) == expected)
            if replacementTiming == "profileBeforeCallback" { #expect(confirmed.elements.isEmpty) }

            if replacementTiming == "duringLookup" {
                try #require(stream.sinks.count == 2)
                viewer.value = "43"
                stream.send(.connected(memberId: "43"))
                try #require(await batch.next() == ["9101"])
                watcher.flushForTesting()
                callbackQueue.sync {}
                #expect(emitted.elements.map(\.body) == ["Synthetic current reply"])
            }
        }
    }

    enum FirstProfileScenario: CaseIterable {
        case sameSession, replacementBeforeFirstProfile, twoReplacementsBeforeFirstProfile, replacementAfterProfileForSameMember
    }

    @Test("A profile can reconcile retained replies only from its own session or confirmed account",
          .timeLimit(.minutes(1)), arguments: FirstProfileScenario.allCases)
    func firstProfileReconcilesOnlyOwnedReplies(scenario: FirstProfileScenario) async throws {
        try await withTempDirectoryAsync { dir in
            let host = "thread-profile-\(UUID().uuidString.lowercased()).example.invalid"
            let channel = "9101"
            let config = dir.appendingPathComponent("config.json")
            let cookies = dir.appendingPathComponent("Cookies")
            let replacement = dir.appendingPathComponent("Replacement")
            let third = dir.appendingPathComponent("Third")
            try #"{"tenantDomains":[{"id":"1","default":true,"domain":"\#(host)"}]}"#
                .write(to: config, atomically: true, encoding: .utf8)
            Self.makeValidCookiesSQLite(at: cookies.path, host: host, cookieValue: "fixture-a")
            Self.makeValidCookiesSQLite(at: replacement.path, host: host,
                                        cookieValue: scenario == .sameSession ? "fixture-a" : "fixture-b")
            let sequential = scenario == .twoReplacementsBeforeFirstProfile
            if sequential { Self.makeValidCookiesSQLite(at: third.path, host: host, cookieValue: "fixture-c") }

            let resolver = DoorayDeepLinkResolver(configPath: config.path)
            let session = Self.makeMockSession()
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            // A's reply, B's read and next unread reply, then C's first profile.
            let stage = LockedBox(0)
            let sentAt = Int64(clock.now().addingTimeInterval(1).timeIntervalSince1970 * 1000)
            let profilePath = "/messenger/v1/api/members/me"
            let detailPath = "/messenger/v1/api/channel/\(channel)"
            let requests = LockedArray<String>()
            StubURLProtocol.register(host: host) { request in
                let url = try #require(request.url)
                requests.append(url.path)
                let phase = stage.value
                let viewer = sequential ? (phase == 3 ? "44" : phase > 0 ? "43" : "42")
                    : (phase > 0 && scenario == .replacementBeforeFirstProfile ? "43" : "42")
                let status: Int
                let body: String
                switch url.path {
                case profilePath:
                    let permitsProfile = sequential ? phase == 3 : phase > 0 || scenario == .replacementAfterProfileForSameMember
                    status = permitsProfile ? 200 : 503
                    body = #"{"result":{"content":{"id":"\#(viewer)","accessToken":"fixture","websocketUrl":"/socket"}}}"#
                case detailPath:
                    status = 200
                    let seq = phase >= 2 ? 2 : 1
                    let read = phase == 2 ? 1 : phase == 0 ? 0 : seq
                    let unread = seq - read
                    let text = phase == 0 ? "Synthetic earlier reply" : "Synthetic intermediate reply"
                    let entries = unread == 0 ? "{}" : #"""
                        {"81":{"id":"81","channelId":"\#(channel)","seq":\#(seq),"type":0,
                        "senderId":"12","senderName":"Fixture Sender","sentAt":\#(sentAt),"text":"\#(text)"}}
                        """#
                    body = #"""
                    {"result":{
                      "content":{"type":"thread","channelId":"\#(channel)","parentChannelId":"9100",
                        "memberId":"\#(viewer)","members":["\#(viewer)","12"],"seq":\#(seq),"readSeq":\#(read),"unreadCount":\#(unread)},
                      "references":{"channelLogMap":\#(entries)}
                    }}
                    """#
                default:
                    throw URLError(.resourceUnavailable)
                }
                return (try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)),
                        Data(body.utf8))
            }
            defer { session.invalidateAndCancel(); StubURLProtocol.unregister(host: host) }

            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookies.path, deepLinkResolver: resolver, session: session, clock: clock,
                scheduler: scheduler, callbackQueue: nil
            )
            let initialProfile = await enricher.authorizeThreadSocket()
            let profiledInitially = scenario == .replacementAfterProfileForSameMember
            try #require(initialProfile?.memberId == (profiledInitially ? "42" : nil))

            let settings = MemSettings(.init(filterMode: .priorityAll, doorayMemberId: "42", useDeepLinkOnCardClick: true))
            let log = dir.appendingPathComponent("log.log")
            try Data().write(to: log)
            let logWatcher = DoorayLogWatcher(
                logDirPath: dir.path, logFilePath: log.path, clock: clock, scheduler: scheduler,
                settingsStore: settings, callbackQueue: nil, apiHostProvider: { resolver.apiHost },
                accountScopeProvider: { enricher.observedLogAccount(forHost: $0) }
            )
            logWatcher.seedForTesting()
            let board = BoardEngine(
                clock: clock, calendar: StubCal(), settingsStore: settings, scheduler: scheduler, deepLinkResolver: resolver,
                readSyncWatcher: logWatcher, activationAccountGeneration: { enricher.confirmedRoomAccountGeneration(forHost: $0) }
            )
            let (batches, completed) = AsyncStream<[String]>.makeStream()
            let callbacks = DispatchQueue(label: "first-profile-test")
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: ObservedDetailFetcher(enricher: enricher, completed: completed),
                settingsStore: settings, memberIdProvider: { nil }, activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock, scheduler: scheduler, callbackQueue: callbacks, initialLowPowerMode: false,
                eventStream: Events(), apiHostProvider: { resolver.apiHost },
                accountGenerationProvider: { enricher.observedAccountGeneration },
                matchesObservedViewer: { enricher.matchesObservedThreadViewer(host: $0, memberId: $1) }
            )
            defer { watcher.stop(); completed.finish() }
            let reads = LockedArray<Int64>()
            watcher.onNotifications = { board.showBatch($0, bypassFilter: false) }
            watcher.needsInitialThreadRead = { id, seq, host, generation in
                board.needsInitialThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: generation)
            }
            watcher.onThreadReadThrough = { id, seq, host, generation in
                reads.append(seq)
                board.markThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: generation)
            }
            watcher.onThreadRead = { id, seq, titles, cutoff, host, generation in
                reads.append(seq)
                board.markThreadRead(channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff,
                                     tenantHost: host, accountGeneration: generation)
            }

            var batch = batches.makeAsyncIterator()
            watcher.start()
            try #require(await batch.next() == [])
            watcher.flushForTesting()
            clock.advance(by: 1)
            func revisitThread() async throws {
                watcher.seedThreadCandidates([channel], tenantHost: host)
                try #require(await batch.next() == [channel])
                watcher.flushForTesting()
                callbacks.sync {}
            }
            func replies() -> [DoorayNotification] { board.snapshot.cards.flatMap(\.messages) }

            try await revisitThread()
            let reply = try #require(replies().first)
            try #require(reply.channelSeq == 1)
            try #require(reply.body == "Synthetic earlier reply")
            #expect(board.visibleCount == 1)
            if !profiledInitially {
                #expect(board.activateNotification(notificationId: reply.id) == [.executeActivation(.activateMessenger)])
            }

            let originalGeneration = enricher.observedAccountGeneration
            try FileManager.default.removeItem(at: cookies)
            try FileManager.default.moveItem(at: replacement, to: cookies)
            stage.withLock { $0 = 1 }
            let card = try #require(board.snapshot.cards.first)
            // A rewritten file with the same session is not a replacement.
            let isReplaced = scenario != .sameSession
            #expect((enricher.observedLogAccount(forHost: host).session == .awaitingProfile) == isReplaced)
            #expect(board.cardRoomOpening(cardId: card.id).click == !isReplaced)
            #expect((enricher.observedLogAccount(forHost: host).session == .awaitingProfile) == isReplaced
                    && enricher.observedAccountGeneration == originalGeneration,
                    "Render-time route queries must not adopt the replacement credentials")

            let switchedAccount = scenario == .replacementBeforeFirstProfile || sequential
            var retainedIDs = switchedAccount ? Set([reply.id]) : []
            var expectedPaths = [profilePath, detailPath]
            if sequential {
                try await revisitThread()
                #expect(reads.elements.isEmpty)
                #expect(Set(replies().map(\.id)) == retainedIDs)

                stage.withLock { $0 = 2 }
                try await revisitThread()
                let intermediate = try #require(replies().first { $0.body == "Synthetic intermediate reply" })
                retainedIDs.insert(intermediate.id)
                #expect(Set(replies().map(\.id)) == retainedIDs)
                try FileManager.default.removeItem(at: cookies)
                try FileManager.default.moveItem(at: third, to: cookies)
                stage.withLock { $0 = 3 }
                expectedPaths += [detailPath, detailPath]
            }

            let newProfile = await enricher.authorizeThreadSocket()
            try #require(newProfile?.memberId == (sequential ? "44" : switchedAccount ? "43" : "42"))
            logWatcher.readIncrementalForTesting()
            let link = try #require(resolver.buildChannelURL(channelId: channel, memberId: "42"))
            let expectedAction: BoardEffect = switchedAccount ? .executeActivation(.activateMessenger)
                : .executeActivation(.openDeepLink(link))
            for id in retainedIDs.union([reply.id]) {
                #expect(board.activateNotification(notificationId: id) == [expectedAction])
            }
            let priorReads = reads.elements
            try await revisitThread()
            #expect(reads.elements == (switchedAccount ? priorReads : [1]))
            #expect(Set(replies().map(\.id)) == retainedIDs)
            #expect(requests.elements == expectedPaths + [profilePath, detailPath])
        }
    }

    @Test("An explicit REST viewer change reconciles replies against the new viewer's read cursor", arguments: [false, true])
    func restViewerChangeReconcilesReadCursor(afterSocketDisconnect: Bool) throws {
        let stream = afterSocketDisconnect ? Events() : nil
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }

        h.setFeed(4, read: 4, viewerId: "42")
        h.watcher.seedThreadCandidates(["9101"])
        h.start()
        try #require(h.fetcher.requestedChannels.elements.last == ["9101"])
        try #require(h.emitted.elements.isEmpty)
        stream?.send(.connected(memberId: "42"))
        stream?.send(.disconnected)
        h.watcher.flushForTesting()
        h.clock.advance(by: 1)
        let entries = (1...4).map { h.entry(Int64($0)) }
        h.setFeed(4, read: 1, entries: entries, viewerId: "43")
        h.poll()

        let delivered = h.emitted.elements.compactMap(\.channelSeq)
        #expect(delivered == [2, 3, 4])
        #expect(h.fetcher.requestedLogChannels.isEmpty)

        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == delivered)
    }

    @Test("A same or unspecified REST viewer does not rewind a known read cursor",
          arguments: [Optional("42"), nil])
    func restViewerWithoutChangeKeepsReadCursor(viewerId: String?) throws {
        let h = WatcherHarness()
        defer { h.watcher.stop() }

        h.setFeed(4, read: 4, viewerId: "42")
        h.watcher.seedThreadCandidates(["9101"])
        h.start()
        try #require(h.fetcher.requestedChannels.elements.last == ["9101"])
        try #require(h.emitted.elements.isEmpty)
        h.clock.advance(by: 1)
        let entries = (1...5).map { h.entry(Int64($0)) }
        h.setFeed(5, read: 1, entries: entries, viewerId: viewerId)
        h.poll()

        #expect(h.emitted.elements.compactMap(\.channelSeq) == [5])
        #expect(h.fetcher.requestedLogChannels.isEmpty)
    }

    @Test("Rediscovered reads retire the prior sequenced reply without assuming an OS cutoff", arguments: [Int64(5), 6])
    func rediscoveredReadPrefix(readSeq: Int64) throws {
        let account = LockedBox(UInt64(1))
        let h = WatcherHarness(accountGenerationProvider: { account.value })
        defer { h.watcher.stop() }
        let replayBoard = BoardEngine(
            clock: h.clock, calendar: StubCal(), settingsStore: MemSettings(), scheduler: FakeScheduler(clock: h.clock)
        )
        h.watcher.onNotifications = { items in
            h.emitted.append(contentsOf: items)
            replayBoard.showBatch(items)
        }
        h.watcher.onThreadReadThrough = { id, seq, host, generation in
            h.partialReads.append(seq)
            replayBoard.markThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: generation)
        }
        h.watcher.needsInitialThreadRead = { id, seq, host, generation in
            replayBoard.needsInitialThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: generation)
        }
        h.watcher.onThreadRead = { id, seq, titles, cutoff, host, generation in
            h.reads.append(id)
            replayBoard.markThreadRead(
                channelId: id, through: seq, knownTitles: titles, unsequencedThrough: cutoff,
                tenantHost: host, accountGeneration: generation
            )
        }

        h.setFeed(4, read: 4, viewerId: "42")
        h.start()
        #expect(h.partialReads.isEmpty)
        #expect(h.reads.isEmpty)
        h.setFeed(5, read: 4, entries: [h.entry(5)], viewerId: "42")
        h.poll()
        let prior = try #require(h.emitted.elements.first)
        try #require(prior.channelSeq == 5)
        h.clock.advance(by: 14405)
        h.watcher.purgeCachesOnMemoryPressure(critical: false)
        h.watcher.flushForTesting()
        try #require(h.watcher.trackedThreadCountForTesting == 0)
        try #require(replayBoard.snapshot.cards.flatMap(\.messages).map(\.id) == [prior.id])

        // Core can have an OS delivery that is no longer in the watcher's matching history.
        var os = threadWatcherOSNotification("9101", title: prior.title, body: "Unmatched OS delivery", at: h.clock.now())
        os.roomReadAccountGeneration = account.value
        replayBoard.showBatch([os], bypassFilter: false)
        try #require(replayBoard.snapshot.cards.flatMap(\.messages).contains { $0.id == os.id && $0.channelSeq == nil })

        h.fetcher.setThreadSnapshot(threadWatcherSnapshot("9102", seq: 6, readSeq: 6, at: h.clock.now(), viewerId: "42"))
        h.watcher.seedThreadCandidates(["9102"])
        h.watcher.flushForTesting()
        try #require(h.watcher.trackedThreadIdsForTesting == ["9102"])
        #expect(h.partialReads.isEmpty)
        #expect(h.reads.isEmpty)

        h.setFeed(6, read: readSeq, entries: [h.entry(6)], viewerId: "42")
        h.watcher.seedThreadCandidates(["9101"])
        h.watcher.flushForTesting()
        let unread: [Int64] = readSeq == 5 ? [6] : []
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [5] + unread)
        #expect(h.partialReads.elements == [readSeq])
        #expect(h.reads.isEmpty)
        #expect(replayBoard.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq) == unread)
        #expect(replayBoard.snapshot.cards.flatMap(\.messages).contains { $0.id == os.id })
        replayBoard.replayNotification(id: prior.id)
        h.poll()
        #expect(h.partialReads.elements == [readSeq])
        #expect(replayBoard.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted() == [5] + unread)

        // A second rediscovery of the same read must not retire an explicitly replayed reply.
        h.clock.advance(by: 14405)
        h.watcher.purgeCachesOnMemoryPressure(critical: false)
        h.watcher.flushForTesting()
        try #require(h.watcher.trackedThreadCountForTesting == 0)
        h.setFeed(6, read: readSeq, viewerId: "42")
        h.watcher.seedThreadCandidates(["9101"])
        h.watcher.flushForTesting()
        let published = readSeq == 5 ? [readSeq, readSeq] : [readSeq]
        #expect(h.partialReads.elements == published)
        #expect(h.reads.isEmpty)
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [5] + unread)
        #expect(replayBoard.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted() == [5] + unread)

        let pollsBeforeReplacement = h.fetcher.feedPollCount()
        account.value = 2
        h.setFeed(7, read: 7, viewerId: "43")
        h.watcher.seedThreadCandidates(["9101"])
        h.watcher.flushForTesting()
        try #require(h.fetcher.feedPollCount() == pollsBeforeReplacement + 1)
        try #require(h.watcher.trackedThreadIdsForTesting == ["9101"])
        #expect(h.partialReads.elements == published)
        #expect(h.reads.isEmpty)
        #expect(replayBoard.snapshot.cards.flatMap(\.messages).compactMap(\.channelSeq).sorted() == [5] + unread)
    }

    @Test("Critical pressure publishes bounded thread history before the caller can rebuild controls")
    func criticalPressurePublishesTrimmedThreadHistory() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()
        let before = LockedArray<[Int64]>()
        let after = LockedArray<[Int64]>()
        h.watcher.onNotifications = { [weak watcher = h.watcher] _ in
            guard let watcher else { return }
            before.append(watcher.recentNotifications.compactMap(\.channelSeq))
            // Run inside the watch queue callback; queued maintenance cannot run until it returns.
            watcher.purgeCachesOnMemoryPressure(critical: true)
            after.append(watcher.recentNotifications.compactMap(\.channelSeq))
        }
        let now = h.clock.now()
        h.setFeed(8, read: 0, entries: (1...8).map {
            h.entry(Int64($0), at: now.addingTimeInterval(Double($0)))
        })
        h.poll()

        #expect(before.elements == [[8, 7, 6, 5, 4, 3, 2, 1]])
        #expect(after.elements == [[8, 7, 6, 5, 4]])
    }

    @Test("Partial remote read preserves new unread replies and rechecks after author lookup")
    func remoteReadWhileRepliesArrive() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(4, read: 4)
        h.start()
        h.setFeed(5, read: 4, entries: [h.entry(5)])
        h.poll()
        h.setFeed(6, read: 5, entries: [h.entry(6)])
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [5, 6])
        #expect(h.partialReads.elements == [5])
        #expect(h.reads.elements.isEmpty)

        h.fetcher.deferLookups(members: true)
        h.setFeed(7, read: 6, entries: [h.entry(7, sender: nil)])
        h.poll()
        h.setFeed(7, read: 7)
        h.poll()
        h.fetcher.resolveNames(["12": "김개발"])
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [5, 6])
        #expect(h.partialReads.elements == [5, 6])
        #expect(h.reads.elements == ["9101"])
    }

    @Test("Duplicate suppression needs the same sender, full body and conversation, with one near OS sample per reply")
    func dedupOnlyMatchingDelivery() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()
        let time = h.clock.now()
        let body = "긴 본문이어도 다른 대화방 메시지"
        let title = "개발팀 | 첫 댓글"
        let matches = LockedArray<(Int64?, UUID)>()
        h.watcher.onDeliveryMatched = { reply, osID in matches.append((reply.channelSeq, osID)) }
        let os = [
            threadWatcherOSNotification("9101", title: title, body: "김개발: 확인", at: time),
            threadWatcherOSNotification("9101", title: title, body: "김개발: 네", at: time, recId: 2),
            threadWatcherOSNotification(nil, title: "다른 대화방", body: body, at: time, recId: 3),
            threadWatcherOSNotification("9101", title: title, body: "넵", at: time, recId: 4),
        ]
        for item in os { h.watcher.recordOSNotificationDelivered(item) }
        h.setFeed(7, read: 0, entries: [
            h.entry(1, body: "확인"),
            h.entry(2, body: "확인 부탁드립니다"),
            h.entry(3, sender: "이개발", body: "네"),
            h.entry(4, body: "네"),
            h.entry(5, body: body),
            h.entry(6, body: "넵", at: time.addingTimeInterval(1)),
            h.entry(7, sender: "이개발", body: "넵", at: time.addingTimeInterval(2)),
        ])
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2, 3, 5, 7])
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq).sorted() == [2, 3, 5, 7])
        #expect(matches.elements.compactMap(\.0) == [1, 4, 6])
        #expect(matches.elements.map(\.1) == [os[0].id, os[1].id, os[3].id])
    }

    @Test("Rejected OS correlations log only plausible mismatches and contain no notification data")
    func rejectedOSCorrelationDiagnostics() {
        typealias Sample = (channel: String?, body: String, offset: TimeInterval, seq: Int64?)
        typealias Reply = (sender: String, body: String)
        let title = "개발팀 | 첫 댓글"
        let sender = "김개발"
        let text = "Synthetic delivery summary"

        func run(_ samples: [Sample], _ replies: [Reply], emitted: [Int64], anomalyFields: [String]) {
            let h = WatcherHarness()
            defer { h.watcher.stop() }
            h.setFeed(0, read: 0)
            h.start()
            let now = h.clock.now()
            for (index, sample) in samples.enumerated() {
                var os = threadWatcherOSNotification(
                    sample.channel, title: title, body: sample.body, at: now.addingTimeInterval(sample.offset),
                    recId: Int64(index + 1)
                )
                os.channelSeq = sample.seq
                h.watcher.recordOSNotificationDelivered(os)
            }
            h.setFeed(Int64(replies.count), read: 0, entries: replies.enumerated().map { index, reply in
                h.entry(Int64(index + 1), sender: reply.sender, body: reply.body, at: now)
            })
            h.poll()

            #expect(h.emitted.elements.compactMap(\.channelSeq) == emitted)
            let fields = h.logger.messages.compactMap { $0.components(separatedBy: " event=messageAnomaly ").dropFirst().first }
            #expect(fields == anomalyFields)
        }

        run([("9101", "\(sender): \(text)", 0, nil)], (1...5).map { (sender, "\(text) extended \($0)") },
            emitted: [1, 2, 3, 4, 5], anomalyFields: [
                "count=1 reason=bodyMismatch source=correlation",
                "count=2 reason=bodyMismatch source=correlation",
                "count=4 reason=bodyMismatch source=correlation",
            ])
        run([(nil, "이개발: \(text)", 0, nil)], [(sender, text)], emitted: [1], anomalyFields: [
            "count=1 reason=senderMismatch source=correlation",
        ])
        run([("9101", "\(sender): \(text)", -6, nil)], [(sender, text)], emitted: [1], anomalyFields: [
            "count=1 reason=timeMismatch source=correlation",
        ])
        run([("9101", "\(sender): \(text)", 0, 99)], [(sender, text)], emitted: [1], anomalyFields: [
            "count=1 reason=identityMismatch source=correlation",
        ])
        run([("9101", "\(sender): 사진을 보냈습니다.", 0, nil)], [
            (sender, "[사진] first.png"), (sender, "[사진] second.png"),
        ], emitted: [1, 2], anomalyFields: [
            "count=1 reason=ambiguous source=correlation",
            "count=2 reason=ambiguous source=correlation",
        ])
        run([
            ("9101", "\(sender): Ordinary unrelated reply", 0, nil),
            ("9102", "\(sender): \(text)", 0, nil),
            ("9101", "\(sender): \(text)", -60, nil),
        ], [(sender, text)], emitted: [1], anomalyFields: [])
        run([
            ("9101", "이개발: \(text)", 0, nil),
            ("9101", "\(sender): \(text)", 0, nil),
        ], [(sender, text)], emitted: [], anomalyFields: [])
        run([("9101", "\(sender): \(text)", 0, nil)], [
            (sender, "\(text) extended"), (sender, text),
        ], emitted: [1], anomalyFields: [])
    }

    @Test("One anonymous OS photo cannot claim either of two server photos in a single batch")
    func ambiguousOSFirstThreadPhotos() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()
        let time = h.clock.now()
        let matched = LockedArray<UUID>()
        h.watcher.onDeliveryMatched = { _, id in matched.append(id) }
        h.watcher.recordOSNotificationDelivered(threadWatcherOSNotification(
            "9101", title: "개발팀 | 첫 댓글", body: "김개발: 사진을 보냈습니다.", at: time
        ))
        h.setFeed(2, read: 0, entries: [
            h.entry(1, body: "[사진] first.png"),
            h.entry(2, body: "[사진] second.png", at: time.addingTimeInterval(1)),
        ])
        h.poll()
        #expect(matched.elements.isEmpty)
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [1, 2])
    }

    @Test("OS-first file notices match one upload each without swallowing a second nearby upload")
    func attachmentNoticeIsConsumedOnce() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(0, read: 0)
        h.start()
        let time = h.clock.now()
        let matches = LockedArray<Int64?>()
        h.watcher.onDeliveryMatched = { reply, _ in matches.append(reply.channelSeq) }
        let os = threadWatcherOSNotification("9101", title: "개발팀 | 첫 댓글", body: "김개발: [파일] first.csv", at: time)
        h.watcher.recordOSNotificationDelivered(os)
        func file(_ seq: Int64, _ name: String) -> DoorayChannelLogEntry {
            DoorayChannelLogEntry(id: "m\(seq)", channelId: "9101", seq: seq, type: 4, senderId: "12",
                                  senderName: "김개발", sentAt: time.addingTimeInterval(Double(seq) / 10),
                                  text: name, isBotMessage: false, attachment: nil, fileName: name)
        }
        h.setFeed(2, read: 0, entries: [file(1, "second.csv"), file(2, "first.csv")])
        h.poll()
        #expect(matches.elements == [2])
        #expect(h.emitted.elements.map(\.cleanBody) == ["[파일] second.csv"])
    }

    @Test("Low power read-only feeds leave unread ranges for the next normal poll")
    func lowPowerDoesNotAdvanceUnreadCursor() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(5, read: 5, entries: [h.entry(5)])
        h.start()
        #expect(h.emitted.elements.isEmpty)
        h.watcher.setLowPowerMode(true)
        h.setFeed(6, read: 5, entries: [h.entry(6)])
        h.poll()
        #expect(h.emitted.elements.isEmpty)
        h.watcher.setLowPowerMode(false)
        h.watcher.flushForTesting()
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [6])
    }

    @Test("Leaving low power during a read-only request schedules one normal follow-up")
    func lowPowerExitWhileFeedInFlight() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(5, read: 5)
        h.start()
        h.watcher.setLowPowerMode(true)
        h.fetcher.deferFeed(true)
        h.setFeed(6, read: 5, entries: [h.entry(6)])
        h.poll()
        h.poll() // The normal follow-up must also satisfy the pending overview read.
        #expect(h.fetcher.feedPollCount() == 2)
        h.watcher.setLowPowerMode(false)
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == 2)
        h.fetcher.deferFeed(false)
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == 3)
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [6])
    }

    @Test("A pending overview read still clears a read thread when low power ends during pause")
    func overviewReadSurvivesPausedLowPowerExit() throws {
        let settings = MemSettings()
        let h = WatcherHarness(settings: settings)
        defer { h.watcher.stop() }
        h.setFeed(5, read: 4)
        h.start()
        settings.update { $0.isPaused = true }
        h.watcher.setLowPowerMode(true)
        h.fetcher.deferFeed(true)
        h.poll()
        h.poll()
        try #require(h.fetcher.feedPollCount() == 2)

        h.watcher.setLowPowerMode(false)
        h.watcher.flushForTesting()
        // The held request saw the old cursor; only the follow-up can report the read.
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        let requestsAfterOldResponse = h.fetcher.feedPollCount()
        h.setFeed(5, read: 5)
        h.fetcher.deferFeed(false)
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()

        #expect(requestsAfterOldResponse == 3)
        #expect(h.reads.elements == ["9101"])
        #expect(h.emitted.elements.isEmpty)
    }

    @Test("Overlapping overview read demands coalesce without consuming unread replies in low power")
    func overviewReadDemandWhileFeedInFlight() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(5, read: 5)
        h.start()
        h.watcher.setLowPowerMode(true)
        h.fetcher.deferFeed(true)
        h.setFeed(7, read: 5, entries: [h.entry(6), h.entry(7)])
        h.poll()
        h.poll()
        h.poll()
        #expect(h.fetcher.feedPollCount() == 2)

        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == 3)
        #expect(h.partialReads.elements.isEmpty)
        #expect(h.emitted.elements.isEmpty)

        h.setFeed(7, read: 6, entries: [h.entry(6), h.entry(7)])
        h.fetcher.deferFeed(false)
        h.fetcher.resolveFeed()
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == 3)
        #expect(h.partialReads.elements == [6])
        #expect(h.reads.elements.isEmpty)
        #expect(h.emitted.elements.isEmpty)

        h.watcher.setLowPowerMode(false)
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [7])
    }

    @Test("A debounced overview read waits for display wake and does not retry on failure")
    func overviewReadDemandWhileDisplaySleeps() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(5, read: 5)
        h.start()
        h.watcher.setLowPowerMode(true)
        h.watcher.recordThreadsOverviewUnreadDecreased()
        h.watcher.setDisplaySleeping(true)
        h.watcher.flushForTesting()
        h.scheduler.advance(by: 1.5)
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == 1)

        h.fetcher.setThreadSnapshot(nil)
        h.watcher.setDisplaySleeping(false)
        h.watcher.flushForTesting()
        #expect(h.fetcher.feedPollCount() == 2)
        #expect(h.partialReads.elements.isEmpty)

        h.setFeed(7, read: 6, entries: [h.entry(6), h.entry(7)])
        h.poll()
        #expect(h.fetcher.feedPollCount() == 3)
        #expect(h.partialReads.elements == [6])
        #expect(h.emitted.elements.isEmpty)
    }

    @Test("The authoritative feed allows a reply just after a local read")
    func localReadDoesNotSuppressLaterFeedReply() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.setFeed(5, read: 5)
        h.start()
        let readAt = h.clock.now()
        h.clock.advance(by: 4)
        h.watcher.recordChannelRead(channelId: "9101", at: readAt)
        h.setFeed(7, read: 5, entries: [
            h.entry(6, at: readAt.addingTimeInterval(-0.5)),
            h.entry(7, at: readAt.addingTimeInterval(0.5)),
        ])
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [7])
    }

    @Test("A read-only first feed defers startup arrivals but never replays past replies")
    func lowPowerStartupSkipsPreStartHistory() {
        let h = WatcherHarness(lowPower: true)
        defer { h.watcher.stop() }
        h.start()
        let initial = h.clock.now()
        h.setFeed(2, read: 0, entries: [
            h.entry(1, at: initial.addingTimeInterval(-1)),
            h.entry(2, at: initial.addingTimeInterval(1)),
        ])
        h.poll()
        #expect(h.emitted.elements.isEmpty)
        h.watcher.setLowPowerMode(false)
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
        #expect(h.watcher.recentNotifications.compactMap(\.channelSeq) == [2, 1])
    }

    @Test("A reply exactly at watcher startup is history in either power mode", arguments: [true, false])
    func startupEqualityRespectsHistory(lowPower: Bool) {
        let h = WatcherHarness(lowPower: lowPower)
        defer { h.watcher.stop() }
        let startedAt = h.clock.now()
        h.setFeed(2, read: 0, entries: [
            h.entry(1, at: startedAt),
            h.entry(2, at: startedAt.addingTimeInterval(1)),
        ])
        h.watcher.seedThreadCandidates(["9101"])
        h.start()
        if lowPower {
            h.poll()
            #expect(h.emitted.isEmpty)
            h.watcher.setLowPowerMode(false)
            h.watcher.flushForTesting()
        }
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
    }

    @Test("Cold low-power startup delivers a known thread's new unread reply without an overview event")
    func lowPowerStartupWithoutOverviewDeliversNewReply() throws {
        let stream = Events()
        let h = WatcherHarness(lowPower: true, stream: stream)
        defer { h.watcher.stop() }
        h.start()
        let startedAt = h.clock.now()
        h.watcher.seedThreadCandidates(["9101"])
        h.clock.advance(by: 2)
        h.setFeed(2, read: 0, entries: [
            h.entry(1, at: startedAt.addingTimeInterval(-1)),
            h.entry(2, at: startedAt.addingTimeInterval(1)),
        ])
        h.watcher.flushForTesting()
        try #require(h.fetcher.requestedChannels.elements.isEmpty)
        #expect(h.emitted.elements.isEmpty)

        h.watcher.setLowPowerMode(false)
        h.watcher.flushForTesting()
        try #require(h.fetcher.requestedChannels.elements == [["9101"]])
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])

        stream.send(.connected(memberId: "42"))
        h.clock.advance(by: 1)
        h.setFeed(3, read: 0, entries: [h.entry(2, at: startedAt.addingTimeInterval(1)), h.entry(3)])
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2, 3])
    }

    @Test("Disconnected REST keeps its unread and safety deadlines after a wall-clock correction",
          arguments: [-18_000.0, 18_000.0], [true, false])
    func disconnectedFallbackAfterClockCorrection(correction: TimeInterval, unreadHint: Bool) throws {
        let timerClock = FakeClock()
        let h = WatcherHarness(schedulerClock: timerClock, minPollCooldown: 10)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        h.clock.advance(by: 1.5)
        h.poll() // Establish a regular REST poll, without any socket or OS delivery.
        let before = h.fetcher.feedPollCount()
        try #require(before == 2)
        let reply = h.entry(2, at: h.clock.now().addingTimeInterval(1))
        h.setFeed(2, read: 1, entries: [reply])

        h.clock.set(h.clock.now().addingTimeInterval(correction))
        if unreadHint {
            h.watcher.recordUnreadCountIncreased(activeChannelId: nil)
            h.watcher.flushForTesting()
        }
        let deadline = unreadHint ? 10.0 : 58.5 // 60 seconds from startup for the existing safety timer.
        h.clock.advance(by: deadline - 1)
        h.scheduler.advance(by: deadline - 1, drain: h.watcher.flushForTesting)
        #expect(h.fetcher.feedPollCount() == before)
        #expect(h.emitted.elements.isEmpty)

        h.clock.advance(by: 1)
        h.scheduler.advance(by: 1, drain: h.watcher.flushForTesting)
        #expect(h.fetcher.feedPollCount() == before + 1)
        #expect(h.fetcher.requestedChannels.elements.last == ["9101"])
        #expect(h.emitted.elements.map(\.channelSeq) == [2])
        #expect(h.emitted.elements.first?.deliveredDate == reply.sentAt)
        #expect(h.scheduler.pendingCount == 1)
    }

    @Test("Failed fallback baseline retains the candidate and retries at 60 elapsed seconds",
          arguments: [-18_000.0, 18_000.0])
    func baselineRetryAfterClockCorrection(correction: TimeInterval) throws {
        let h = WatcherHarness(schedulerClock: FakeClock())
        defer { h.watcher.stop() }
        h.watcher.seedThreadCandidates(["9101"])
        h.fetcher.setThreadSnapshot(nil, fail: true)
        h.start()
        try #require(h.fetcher.requestedChannels.elements == [["9101"]])
        let reply = h.entry(2, at: h.clock.now().addingTimeInterval(1))
        h.setFeed(2, read: 1, entries: [reply])
        h.clock.set(h.clock.now().addingTimeInterval(correction))

        // Wake uses the same baseline retry gate as the existing safety timer.
        func wake(after seconds: TimeInterval) {
            h.clock.advance(by: seconds)
            h.watcher.setDisplaySleeping(true)
            h.watcher.setDisplaySleeping(false)
            h.watcher.flushForTesting()
        }
        wake(after: 59)
        #expect(h.fetcher.requestedChannels.elements == [["9101"]])
        wake(after: 1)
        #expect(h.fetcher.requestedChannels.elements == [["9101"], ["9101"]])
        #expect(h.emitted.elements.map(\.channelSeq) == [2])
    }

    @Test("A missing live sequence retains its elapsed retry deadline across clock corrections",
          arguments: [-18_000.0, 18_000.0])
    func gapRetryAfterClockCorrection(correction: TimeInterval) throws {
        let h = WatcherHarness(schedulerClock: FakeClock())
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        h.clock.advance(by: 1.5)
        let third = h.entry(3)
        h.setFeed(3, read: 1, entries: [third])
        h.fetcher.setPage(.init(entries: [third], hasPrev: false), for: "9101")
        h.poll()
        try #require(h.fetcher.requestedLogChannels.elements == ["9101"])
        try #require(h.emitted.elements.map(\.channelSeq) == [3])
        let second = h.entry(2)
        h.fetcher.setPage(.init(entries: [second, third], hasPrev: false), for: "9101")
        h.clock.set(h.clock.now().addingTimeInterval(correction))

        h.clock.advance(by: 59)
        h.poll()
        #expect(h.fetcher.requestedLogChannels.elements == ["9101"])
        h.clock.advance(by: 1)
        h.poll()
        #expect(h.fetcher.requestedLogChannels.elements == ["9101", "9101"])
        #expect(h.emitted.elements.map(\.channelSeq) == [3, 2])
    }

    @Test("A missing historical sequence does not keep a new thread polling or mark it read")
    func historicalGap() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.fetcher.setThreadSnapshot(.init(threads: []))
        h.start()
        stream.send(.connected(memberId: "42"))
        let old = h.clock.now().addingTimeInterval(-3600)
        h.setFeed(93, read: 0, entries: [h.entry(93)])
        h.fetcher.setPage(.init(entries: [h.entry(92, at: old), h.entry(84, at: old), h.entry(82, at: old)], hasPrev: false), for: "9101")
        stream.send(.changed(channelId: "9101", seq: 93))
        h.watcher.flushForTesting()
        let polls = h.fetcher.feedPollCount()
        h.scheduler.advance(by: 600, drain: h.watcher.flushForTesting)
        #expect(h.fetcher.feedPollCount() == polls)
        #expect(!h.logger.messages.contains { $0.contains("event=gap ") })
        h.setFeed(94, read: 0, entries: [h.entry(93), h.entry(94)])
        stream.send(.changed(channelId: "9101", seq: 94))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [93, 94])
        #expect(h.reads.elements.isEmpty && h.partialReads.elements.isEmpty)
    }

    @Test("Live holes back off without hiding late replies or blocking newer ones")
    func liveGapBackoff() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        h.setFeed(3, read: 1, entries: [h.entry(3)])
        h.fetcher.setPage(.init(entries: [h.entry(3)], hasPrev: false), for: "9101")
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        let polls = h.fetcher.feedPollCount()
        h.scheduler.advance(by: 121, drain: h.watcher.flushForTesting)
        #expect(h.fetcher.feedPollCount() == polls + 1)
        #expect(h.logger.messages.filter { $0.contains("event=gap ") }.count == 1)
        h.setFeed(4, read: 1, entries: [h.entry(4)])
        stream.send(.changed(channelId: "9101", seq: 4))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [3, 4])
        h.fetcher.setPage(.init(entries: [h.entry(2), h.entry(3), h.entry(4)], hasPrev: false), for: "9101")
        h.scheduler.advance(by: 600, drain: h.watcher.flushForTesting)
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [3, 4, 2])
        #expect(h.logger.messages.filter { $0.contains("event=gap ") }.count == 1)
    }

    @Test("A deleted reply leaves no hole to search for and does not keep its thread unread")
    func deletedReplyClosesItsSequence() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.watcher.seedThreadCandidates(["9101"])
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        // Reply 2 is deleted before its log is read, and reply 4 is deleted while it is the latest.
        stream.send(.messageChanged(MessageChange(channelId: "9101", seq: 2, kind: .deleted)))
        h.setFeed(3, read: 1, entries: [h.entry(3)])
        h.fetcher.setPage(.init(entries: [h.entry(3)], hasPrev: false), for: "9101")
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        h.setFeed(4, read: 1, entries: [h.entry(4)])
        stream.send(.changed(channelId: "9101", seq: 4))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [3, 4])
        stream.send(.messageChanged(MessageChange(channelId: "9101", seq: 4, kind: .deleted)))
        h.watcher.flushForTesting()
        #expect(!h.logger.messages.contains { $0.contains("event=gap ") })
        let requests = h.fetcher.requestedLogChannels.elements.count
        h.scheduler.advance(by: 1_900, drain: h.watcher.flushForTesting)
        #expect(h.fetcher.requestedLogChannels.elements.count == requests)

        // The server now ends at 3. Reading it is reading the whole thread.
        h.setFeed(3, read: 3, entries: [h.entry(3)])
        stream.send(.read(channelId: "9101", through: 3))
        h.watcher.flushForTesting()
        #expect(h.reads.elements == ["9101"])
    }

    @Test("Sleep during name lookup preserves unread replies from both threads", arguments: [50, 51])
    func sleepDuringNameLookupPreservesBothThreads(secondCount: Int64) throws {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        let first = "9101"
        let second = "9102"
        let threads: [(String, Int64)] = [(first, 50), (second, secondCount)]
        h.fetcher.setThreadSnapshot(.init(threads: threads.flatMap { id, _ in
            threadWatcherSnapshot(id, seq: 0, readSeq: 0, at: h.clock.now()).threads
        }))
        h.watcher.seedThreadCandidates([first, second])
        h.start()
        h.clock.advance(by: 1)

        h.fetcher.deferLookups(members: true)
        let snapshot = DoorayThreadChannelsSnapshot(threads: threads.flatMap { id, end in
            threadWatcherSnapshot(id, seq: end, readSeq: 0, at: h.clock.now(), entries: (1...end).map { seq in
                h.entry(seq, channel: id, sender: nil, body: "Reply \(id)-\(seq)")
            }).threads
        })
        h.fetcher.setThreadSnapshot(snapshot)
        h.poll()
        try #require(h.emitted.isEmpty)
        h.watcher.setDisplaySleeping(true)
        h.watcher.flushForTesting()
        h.fetcher.deferLookups()
        h.fetcher.resolveNames(["12": "Sender"])
        h.watcher.flushForTesting()
        try #require(h.emitted.isEmpty)

        h.watcher.setDisplaySleeping(false)
        h.watcher.flushForTesting()
        h.poll()
        let delivered = h.emitted.elements
        #expect(delivered.count == 50 + Int(secondCount))
        for (id, end) in threads {
            let replies = delivered.filter { $0.channelId == id }
            #expect(replies.compactMap(\.channelSeq) == Array(1...end))
            #expect(replies.allSatisfy { $0.sender == "Sender" })
        }
    }

    @Test("An expired hole stops retrying once the recoverable gap has arrived")
    func expiredGapStopsRetryingWithoutLosingRecentReplies() throws {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        // Sequence 2 is absent throughout. Only 99 later entries are known so far.
        for range: ClosedRange<Int64> in [3...51, 52...101] {
            h.setFeed(range.upperBound, read: 1, entries: range.map { h.entry($0) })
            stream.send(.changed(channelId: "9101", seq: range.upperBound))
            h.watcher.flushForTesting()
        }
        try #require(h.emitted.elements.compactMap(\.channelSeq) == Array(3...101))

        // When enough newer logs arrive, only the gap at 103 is still recoverable.
        h.setFeed(104, read: 1, entries: [h.entry(101), h.entry(102), h.entry(104)])
        h.fetcher.setPage(.init(entries: [h.entry(102), h.entry(104)], hasPrev: true), for: "9101")
        stream.send(.changed(channelId: "9101", seq: 104))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == Array(3...102) + [104])
        h.fetcher.setPage(.init(entries: [h.entry(102), h.entry(103), h.entry(104)], hasPrev: true), for: "9101")
        h.scheduler.advance(by: 960, drain: h.watcher.flushForTesting)
        #expect(h.emitted.elements.compactMap(\.channelSeq) == Array(3...102) + [104, 103])
        #expect(h.reads.isEmpty && h.partialReads.isEmpty)

        let completed = h.fetcher.requestedLogChannels.elements.count
        h.scheduler.advance(by: 960, drain: h.watcher.flushForTesting)
        #expect(h.fetcher.requestedLogChannels.elements.count == completed)
    }

    @Test("An older in-flight page can still fill a hole after newer replies arrive")
    func inFlightGapPageKeepsReturnedReply() throws {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        h.fetcher.deferLookups(logs: true)
        h.setFeed(3, read: 1, entries: [h.entry(3)])
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        try #require(h.fetcher.pendingPages().map(\.0) == ["9101"])

        for range: ClosedRange<Int64> in [4...53, 54...103] {
            h.setFeed(range.upperBound, read: 1, entries: range.map { h.entry($0) })
            stream.send(.changed(channelId: "9101", seq: range.upperBound))
            h.watcher.flushForTesting()
        }
        #expect(h.emitted.elements.compactMap(\.channelSeq) == Array(3...103))
        h.fetcher.resolvePage(.init(entries: [h.entry(2), h.entry(3)], hasPrev: false), for: "9101")
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == Array(3...103) + [2])
        #expect(h.reads.isEmpty && h.partialReads.isEmpty)
    }

    @Test("Replayed socket frames and overview reads respect gap backoff but new replies do not wait")
    func duplicateSocketFrameRespectsLiveGapBackoff() throws {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        func receive(_ seq: Int64) {
            stream.send(.changed(channelId: "9101", seq: seq))
            h.watcher.flushForTesting()
        }

        h.setFeed(3, read: 1, entries: [h.entry(3)])
        h.fetcher.setPage(.init(entries: [h.entry(3)], hasPrev: false), for: "9101")
        receive(3)
        try #require(h.fetcher.requestedLogChannels.elements == ["9101"])
        try #require(h.emitted.elements.compactMap(\.channelSeq) == [3])

        h.scheduler.advance(by: 1, drain: h.watcher.flushForTesting)
        receive(3)
        #expect(h.fetcher.requestedLogChannels.elements == ["9101"])
        h.poll()
        #expect(h.fetcher.requestedLogChannels.elements == ["9101"])
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [3])

        let beforeNew = h.fetcher.requestedLogChannels.elements.count
        h.setFeed(4, read: 1, entries: [h.entry(4)])
        h.fetcher.setPage(.init(entries: [h.entry(2), h.entry(3), h.entry(4)], hasPrev: false), for: "9101")
        receive(4)
        #expect(Array(h.fetcher.requestedLogChannels.elements.dropFirst(beforeNew)) == ["9101"])
        #expect(h.emitted.elements.compactMap(\.channelSeq).sorted() == [2, 3, 4])
        #expect(h.reads.isEmpty && h.partialReads.isEmpty)
    }

    @Test("Repeated detail failures report once per outage and reconcile immediately on reconnect")
    func failedDetailRecovery() {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        stream.send(.disconnected)
        h.fetcher.setThreadSnapshot(nil, fail: true)
        h.scheduler.advance(by: 181, drain: h.watcher.flushForTesting)
        #expect(h.logger.messages.filter { $0.contains("event=detailFailed ") }.count == 1)
        h.setFeed(2, read: 1, entries: [h.entry(2)])
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
    }

    @Test("Incomplete membership does not consume an unread reply before membership is confirmed",
          arguments: ["missing", "nonmember", "member"])
    func incompleteMembershipPreservesUnreadReply(membership: String) async throws {
        try await withTempDirectoryAsync { dir in
            let h = WatcherHarness()
            defer { h.watcher.stop() }
            let host = "membership-\(UUID().uuidString.lowercased()).example.invalid"
            let cookiePath = dir.appendingPathComponent("Cookies").path
            Self.makeValidCookiesSQLite(at: cookiePath, host: host, cookieValue: "synthetic-session")
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookiePath, deepLinkResolver: StubResolver(apiHost: host),
                session: Self.makeMockSession(), clock: h.clock, scheduler: h.scheduler, callbackQueue: nil
            )
            let sentAt = Int64(h.clock.now().addingTimeInterval(1).timeIntervalSince1970 * 1000)
            func detail(_ members: String) async -> DoorayThreadChannelsSnapshot? {
                let payload = Data(#"""
                {"result":{
                  "content":{"type":"thread","channelId":"9101","parentChannelId":"9100",
                    "memberId":"42",\#(members)"seq":6,"readSeq":5,"unreadCount":1},
                  "references":{"channelLogMap":{
                    "806":{"id":"806","channelId":"9101","seq":6,"type":0,"senderId":"12",
                      "senderName":"Sender","sentAt":\#(sentAt),"text":"Ordinary reply"}
                  }}
                }}
                """#.utf8)
                StubURLProtocol.register(host: host) { request in
                    guard let url = request.url, url.path == "/messenger/v1/api/channel/9101" else {
                        throw URLError(.resourceUnavailable)
                    }
                    return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, payload)
                }
                defer { StubURLProtocol.unregister(host: host) }
                return await withCheckedContinuation { continuation in
                    enricher.fetchThreadChannels(channelIds: ["9101"]) { continuation.resume(returning: $0) }
                }
            }

            let follower = #""members":["42","12"],"#
            let nonmember = #""members":["12"],"#
            h.setFeed(5, read: 5)
            h.watcher.seedThreadCandidates(["9101"])
            h.start()
            try #require(h.emitted.isEmpty)

            let first = await detail(membership == "missing" ? "" : membership == "nonmember" ? nonmember : follower)
            h.fetcher.setThreadSnapshot(first)
            h.poll()
            #expect(h.emitted.elements.compactMap(\.channelSeq) == (membership == "member" ? [6] : []))
            let recovered = try #require(await detail(follower)?.threads.first)
            try #require(recovered.isFollowing && recovered.recentEntries.map(\.seq) == [6])
            h.fetcher.setThreadSnapshot(.init(threads: [recovered]))
            h.poll()
            #expect(h.emitted.elements.compactMap(\.channelSeq) == (membership == "nonmember" ? [] : [6]))
        }
    }

    @Test("Edits, deletions and renames pass through while connected, and a renamed parent refreshes its threads")
    func changedMessagesAndRenames() {
        let stream = Events()
        let h = WatcherHarness(stream: stream, apiHostProvider: { "board.example.invalid" }, accountGenerationProvider: { 3 })
        defer { h.watcher.stop() }
        let changes = LockedArray<MessageChange>()
        let signals = LockedArray<RoomSyncSignal>()
        h.watcher.onMessageChange = { change, host, account in
            #expect(host == "board.example.invalid" && account == 3)
            changes.append(change)
        }
        h.watcher.onRoomSyncSignal = { signal, _, _ in signals.append(signal) }
        h.fetcher.setThreadSnapshot(.init(threads: [
            .init(isFollowing: true, viewerId: nil, channelId: "9101", parentChannelId: "9100",
                  parentChannelTitle: "개발팀", parentChannelOpponentId: nil, parentChannelLogId: "800",
                  rootMessageText: "점검", title: nil, seq: 5, readSeq: 5, unreadCount: 0, updatedAt: h.clock.now(),
                  recentEntries: []),
        ]))
        h.watcher.seedThreadCandidates(["9101"], tenantHost: "board.example.invalid")
        h.start()
        let change = MessageChange(channelId: "9101", seq: 5, kind: .deleted)
        stream.send(.messageChanged(change))
        h.watcher.flushForTesting()
        #expect(changes.elements.isEmpty)
        stream.send(.connected(memberId: "42"))
        stream.send(.messageChanged(change))
        h.watcher.flushForTesting()
        #expect(changes.elements == [change])

        let details = h.fetcher.requestedChannels.elements.count
        stream.send(.renamed(channelId: "77", title: "관계없는 방"))
        h.watcher.flushForTesting()
        #expect(h.fetcher.requestedChannels.elements.count == details)
        stream.send(.renamed(channelId: "9100", title: "새 부모 방"))
        h.watcher.flushForTesting()
        #expect(h.fetcher.requestedChannels.elements.dropFirst(details).contains(["9101"]))
        #expect(signals.elements.suffix(2) == [
            .renamed(channelId: "77", title: "관계없는 방"), .renamed(channelId: "9100", title: "새 부모 방"),
        ])
    }

    @Test("Known threads are followed again after a restart, only for the same account and only while recent",
          arguments: ["same", "otherMember", "old"])
    func knownThreadsSurviveRestart(scenario: String) {
        let settings = MemSettings()
        let host = "board.example.invalid"
        func run(member: String, after delay: TimeInterval = 0, _ body: (WatcherHarness) -> Void) {
            let stream = Events()
            let h = WatcherHarness(stream: stream, settings: settings, apiHostProvider: { host }, accountGenerationProvider: { 0 })
            defer { h.watcher.stop() }
            h.clock.advance(by: delay)
            h.start()
            stream.send(.connected(memberId: member))
            h.watcher.flushForTesting()
            body(h)
        }
        run(member: "42") { h in
            #expect(h.fetcher.requestedChannels.elements.flatMap { $0 }.isEmpty)
            h.setFeed(5, read: 5)
            h.watcher.seedThreadCandidates(["9101"], tenantHost: host)
            h.watcher.flushForTesting()
            #expect(h.watcher.trackedThreadIdsForTesting == ["9101"])
        }
        #expect(settings.load().knownThreads?.activityById.keys.sorted() == ["9101"])
        #expect(settings.load().knownThreads?.accountDiscriminator.contains("42") == false)
        run(member: scenario == "otherMember" ? "43" : "42", after: scenario == "old" ? 4 * 86_400 : 60) { h in
            #expect(h.fetcher.requestedChannels.elements.flatMap { $0 } == (scenario == "same" ? ["9101"] : []))
        }
    }

    @Test("Known thread IDs survive in the saved preferences until they are removed")
    func knownThreadsPersist() {
        let (suiteName, defaults) = makeIsolatedUserDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let known = KnownThreads(accountDiscriminator: "scope", activityById: ["9101": Date(timeIntervalSince1970: 1_800_000_000)])
        UserDefaultsSettingsStore(defaults: defaults).update { $0.knownThreads = known }
        let reopened = UserDefaultsSettingsStore(defaults: defaults)
        #expect(reopened.load().knownThreads == known)
        reopened.update { $0.knownThreads = nil }
        #expect(UserDefaultsSettingsStore(defaults: defaults).load().knownThreads == nil)
    }

    @Test("A resolved reply survives transient detail failure unless read or unfollowed",
          arguments: ["unread", "read", "unfollowed"])
    func unreadReplySurvivesDetailFailureDuringSenderResolution(disposition: String) {
        let stream = Events()
        let h = WatcherHarness(stream: stream)
        defer { h.watcher.stop() }
        h.setFeed(5, read: 5)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        h.fetcher.deferLookups(members: true)
        h.setFeed(6, read: 5, entries: [h.entry(6, sender: nil)])
        stream.send(.changed(channelId: "9101", seq: 6))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.isEmpty)

        h.fetcher.setThreadSnapshot(nil, fail: true)
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        h.fetcher.deferLookups()
        h.fetcher.resolveNames(["12": "발신자"])
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.isEmpty)

        if disposition == "unfollowed" {
            stream.send(.unfollowed(channelId: "9101"))
        }
        h.setFeed(6, read: disposition == "read" ? 6 : 5)
        stream.send(.changed(channelId: "9101"))
        h.watcher.flushForTesting()
        stream.send(.changed(channelId: "9101", seq: 6))
        h.watcher.flushForTesting()

        #expect(h.emitted.elements.compactMap(\.channelSeq) == (disposition == "unread" ? [6] : []))
        #expect(h.emitted.elements.first?.sender == (disposition == "unread" ? "발신자" : nil))
    }

    @Test("Overview unread decrease reconciles reads while paused with the socket disconnected")
    func overviewReadSyncWhilePausedAndDisconnected() {
        let stream = Events()
        let settings = MemSettings()
        let h = WatcherHarness(stream: stream, settings: settings)
        defer { h.watcher.stop() }
        h.setFeed(6, read: 5)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        settings.update { $0.isPaused = true }
        stream.send(.disconnected)
        h.watcher.flushForTesting()
        h.setFeed(6, read: 6)
        h.poll()

        #expect(h.reads.elements == ["9101"])
    }

    @Test("A deferred reply uses the mention rule current when its sender resolves", arguments: [false, true])
    func mentionRuleAtSenderResolution(removeKeyword: Bool) {
        let stream = Events()
        let settings = MemSettings(SettingsSnapshot(mentionKeywords: ["@김개발"]))
        let h = WatcherHarness(stream: stream, settings: settings)
        defer { h.watcher.stop() }
        h.setFeed(1, read: 1)
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        h.fetcher.deferLookups(members: true)
        h.setFeed(2, read: 1, entries: [h.entry(2, sender: nil, body: "@김개발 확인 요청")])
        stream.send(.changed(channelId: "9101", seq: 2))
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.isEmpty)
        if removeKeyword { settings.update { $0.mentionKeywords = [] } }
        h.fetcher.resolveNames(["12": "발신자"])
        h.watcher.flushForTesting()

        #expect(h.emitted.elements.compactMap(\.channelSeq) == [2])
        #expect(h.emitted.elements.first?.sender == "발신자")
        #expect((h.emitted.elements.first?.priority == .mention) == !removeKeyword)
    }

    @MainActor
    @Test(arguments: [false, true], [false, true])
    func queuedFollowedThreadArrivalUsesMentionRuleAtAdmission(removeKeyword: Bool, changeRule: Bool) async throws {
        let stream = Events()
        let settings = MemSettings(SettingsSnapshot(
            displayMode: .dedicatedBoard, filterMode: .dmAndMentionOnly,
            mentionKeywords: removeKeyword ? ["release"] : []
        ))
        let h = WatcherHarness(stream: stream, settings: settings, callbackQueue: .main)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler)
        let delivered = h.emitted
        h.watcher.onNotifications = { items in
            delivered.append(contentsOf: items)
            board.showBatch(items)
        }
        h.setFeed(1, read: 1, viewerId: "42")
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()

        let att = NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil,
                                         extraSearchableText: "release checklist")
        let entries = [
            h.entry(2, sender: nil, body: "release checklist"),
            DoorayChannelLogEntry(id: "fixture-3", channelId: "9101", seq: 3, type: 0, senderId: "12",
                                  senderName: nil, sentAt: h.clock.now(), text: "See attached configuration",
                                  isBotMessage: false, attachment: att),
            DoorayChannelLogEntry(id: "fixture-4", channelId: "9101", seq: 4, type: 0, senderId: "12",
                                  senderName: nil, sentAt: h.clock.now(), text: "Direct mention",
                                  isBotMessage: false, attachment: nil, mentionedMemberIds: ["42"])
        ]
        h.fetcher.deferLookups(members: true)
        h.setFeed(4, read: 1, entries: entries, viewerId: "42")
        stream.send(.changed(channelId: "9101", seq: 4))
        h.watcher.flushForTesting()
        h.fetcher.resolveNames(["12": "Reviewer"])
        h.watcher.flushForTesting()
        #expect(delivered.elements.isEmpty)
        if changeRule {
            settings.update { $0.mentionKeywords = removeKeyword ? [] : ["release"] }
            board.reclassifyAll()
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        let queued = delivered.elements.sorted { ($0.channelSeq ?? 0) < ($1.channelSeq ?? 0) }
        try #require(queued.compactMap(\.channelSeq) == [2, 3, 4])
        let original: PriorityTier = removeKeyword ? .mention : .group
        #expect(queued.map(\.priority) == [original, original, .mention])
        let matches = changeRule != removeKeyword
        let visible = board.snapshot.cards.flatMap(\.messages)
        #expect(visible.compactMap(\.channelSeq).sorted() == (matches ? [2, 3, 4] : [4]))
        #expect(visible.allSatisfy { $0.priority == .mention && $0.sender == "Reviewer" })
        if matches {
            #expect(visible.first(where: { $0.channelSeq == 3 })?.attachment == att)
        }
    }

    @MainActor
    @Test
    func queuedFollowedThreadBotAdmissionAndReplay() async throws {
        let stream = Events()
        let settings = MemSettings(SettingsSnapshot(
            displayMode: .banner, filterMode: .priorityAll, mentionKeywords: ["release"]
        ))
        let h = WatcherHarness(stream: stream, settings: settings, callbackQueue: .main)
        defer { h.watcher.stop() }
        let board = BoardEngine(clock: h.clock, calendar: StubCal(), settingsStore: settings, scheduler: h.scheduler)
        let arrivals = LockedArray<DoorayNotification>()
        h.watcher.onNotifications = { items in
            let effects = board.showBatch(items)
            for case .showBanner(let item) in effects { arrivals.append(item) }
        }
        h.setFeed(1, read: 1, viewerId: "42")
        h.start()
        stream.send(.connected(memberId: "42"))
        h.watcher.flushForTesting()
        let entries = [
            h.entry(2, sender: nil, body: "release checkpoint"),
            DoorayChannelLogEntry(id: "fixture-3", channelId: "9101", seq: 3, type: 0, senderId: nil,
                                  senderName: "Build Bot", sentAt: h.clock.now(), text: "release build complete",
                                  isBotMessage: true, attachment: nil)
        ]
        h.fetcher.deferLookups(members: true)
        h.setFeed(3, read: 1, entries: entries, viewerId: "42")
        stream.send(.changed(channelId: "9101", seq: 3))
        h.watcher.flushForTesting()
        h.fetcher.resolveNames(["12": "Build Bot"])
        h.watcher.flushForTesting()
        settings.update { $0.mentionKeywords = [] }
        board.reclassifyAll()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(arrivals.elements.compactMap(\.channelSeq) == [2])
        #expect(arrivals.elements.map(\.priority) == [.bot])
        #expect(arrivals.elements.map(\.sender) == ["Build Bot"])
        let explicit = try #require(h.watcher.recentNotifications.first { $0.channelSeq == 3 })
        let replay = board.replayNotification(id: explicit.id, fallbackCandidates: h.watcher.recentNotifications)
        #expect(replay.contains { effect in
            if case .showBanner(let item) = effect { return item.id == explicit.id && item.priority == .bot }
            return false
        })
    }

    @Test("A hole between list entries survives failed and empty backfills")
    func middleGapIsRetriedWithoutRedelivery() {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.fetcher.deferLookups(logs: true)
        h.setFeed(5, read: 5)
        h.start()
        h.setFeed(8, read: 5, entries: [h.entry(8), h.entry(6), h.entry(6)])
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [6, 8])
        #expect(h.fetcher.pendingPages().map(\.0) == ["9101"])

        h.fetcher.resolvePage(nil, for: "9101")
        h.watcher.flushForTesting()
        h.poll()
        #expect(h.fetcher.pendingPages().isEmpty)
        h.clock.advance(by: 60)
        h.poll()
        #expect(h.fetcher.pendingPages().map(\.0) == ["9101"])
        h.fetcher.resolvePage(DoorayChannelLogsPage(entries: [], hasPrev: true), for: "9101")
        h.watcher.flushForTesting()
        h.poll()
        #expect(h.fetcher.pendingPages().isEmpty)
        h.clock.advance(by: 120)
        h.poll()
        #expect(h.fetcher.pendingPages().map(\.0) == ["9101"])
        h.fetcher.resolvePage(DoorayChannelLogsPage(entries: [h.entry(8), h.entry(7), h.entry(9)], hasPrev: false), for: "9101")
        h.watcher.flushForTesting()
        h.poll()
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [6, 8, 7])
        #expect(h.fetcher.pendingPages().isEmpty)
    }

    @Test("Gap queue limits fan-out, drops read entries and invalidates late callbacks across stop")
    func boundedGapQueueAndStaleCompletion() throws {
        let h = WatcherHarness()
        defer { h.watcher.stop() }
        h.fetcher.deferLookups(logs: true)
        let channels = (9101...9106).map(String.init)
        h.fetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: channels.flatMap {
            threadWatcherSnapshot($0, seq: 5, readSeq: 5, at: h.clock.now()).threads
        }))
        h.start()
        h.fetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: channels.flatMap {
            threadWatcherSnapshot($0, seq: 120, readSeq: 5, at: h.clock.now()).threads
        }))
        h.poll()
        let initial = h.fetcher.pendingPages()
        #expect(initial.count == 5)
        #expect(initial.allSatisfy { $0.1 == 100 })
        let first = try #require(initial.first?.0)
        h.fetcher.resolvePage(DoorayChannelLogsPage(entries: [h.entry(120, channel: first)], hasPrev: true), for: first)
        h.watcher.flushForTesting()
        let remaining = h.fetcher.pendingPages()
        #expect(remaining.count == 5)
        #expect(Set(initial.map(\.0)).union(remaining.map(\.0)) == Set(channels))
        #expect(h.emitted.elements.compactMap(\.channelSeq) == [120])
        let sixth = try #require(remaining.first(where: { item in !initial.contains { $0.0 == item.0 } })?.0)
        h.fetcher.resolvePage(DoorayChannelLogsPage(entries: [h.entry(120, channel: sixth)], hasPrev: true), for: sixth)
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.filter { $0.channelId == sixth }.compactMap(\.channelSeq) == [120])

        let readChannel = try #require(remaining.first(where: { $0.0 != sixth })?.0)
        h.clock.advance(by: 60)
        h.fetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: channels.flatMap {
            threadWatcherSnapshot($0, seq: 120, readSeq: $0 == readChannel ? 119 : 5, at: h.clock.now()).threads
        }))
        h.poll()
        h.fetcher.resolvePage(DoorayChannelLogsPage(
            entries: [h.entry(119, channel: readChannel), h.entry(120, channel: readChannel)], hasPrev: true
        ), for: readChannel)
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.filter { $0.channelId == readChannel }.compactMap(\.channelSeq) == [120])
        #expect(h.fetcher.pendingPages().contains { $0.0 == first })

        let late = try #require(h.fetcher.pendingPages().first?.0)
        h.watcher.stop()
        h.fetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: []))
        h.start()
        h.fetcher.resolvePage(DoorayChannelLogsPage(entries: [h.entry(120, channel: late)], hasPrev: true), for: late)
        h.watcher.flushForTesting()
        #expect(h.emitted.elements.count == 3)
    }

    private static func makeMockSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: cfg)
    }

    private static func makeValidCookiesSQLite(at path: String, host: String, cookieValue: String = "secret-session-token") {
        withTempSQLiteDB(at: path) { db in
            execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
            execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', '\(cookieValue)', 100, 100);")
        }
    }

    @Test("Already-read thread replies are never emitted and remote reads between polls fire onThreadRead")
    func alreadyReadSuppressionAndRemoteReadSync() {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler = FakeScheduler(clock: clock)
        let fetcher = MockLogsFetcher()
        let settings = MemSettings()
        let threadId = "88001"
        let t0 = clock.now()

        // Thread starts already read at seq=5, readSeq=5 (wasUnread == false)
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadId,
                    parentChannelId: "500",
                    parentChannelTitle: "[팀] 백엔드",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "501",
                    rootMessageText: "장애 대응",
                    title: nil,
                    seq: 5,
                    readSeq: 5,
                    unreadCount: 0,
                    updatedAt: t0,
                    recentEntries: []
                )
            ])
        )

        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: fetcher,
            settingsStore: settings,
            memberIdProvider: { "1001" },
            activeChannelIdProvider: { nil },
            clock: clock, monotonicClock: clock,
            calendar: StubCal(),
            scheduler: scheduler,
            callbackQueue: nil,
            unreadCheckDelay: 1.0,
            minPollCooldown: 1.0,
            safetyPollInterval: 60.0,
            initialLowPowerMode: false
        )
        let emitted = LockedArray<DoorayNotification>()
        let readEvents = LockedArray<(String, Set<String>)>()
        watcher.onNotifications = { items in
            for item in items { emitted.append(item) }
        }
        watcher.onThreadRead = { chId, _, titles, _, _, _ in
            readEvents.append((chId, titles))
        }
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        // Before next safety poll, seq=6 arrives AND is read on mobile (readSeq=6, unreadCount=0)
        clock.advance(by: 60.0)
        let t1 = clock.now()
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: threadId,
                    parentChannelId: "500",
                    parentChannelTitle: "[팀] 백엔드",
                    parentChannelOpponentId: nil,
                    parentChannelLogId: "501",
                    rootMessageText: "장애 대응",
                    title: nil,
                    seq: 6,
                    readSeq: 6,
                    unreadCount: 0,
                    updatedAt: t1,
                    recentEntries: [
                        DoorayChannelLogEntry(
                            id: "e6", channelId: threadId, seq: 6, type: 0,
                            senderId: "2002", senderName: "김개발", sentAt: t1,
                            text: "모바일에서 이미 읽은 답글", isBotMessage: false, attachment: nil
                        )
                    ]
                )
            ])
        )
        scheduler.advance(by: 60.0)
        watcher.flushForTesting()

        // Seq 6 is already read (seq <= readSeq), so MUST NOT emit; remote read MUST emit onThreadRead!
        #expect(emitted.elements.isEmpty)
        #expect(readEvents.elements.contains(where: { $0.0 == threadId }))
    }

    @Test("Thread watcher self-heals from offline baseline, low-power startup, and 0-thread baseline")
    func threadWatcherThreeStallRecoveriesAndLowPowerReadSync() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // 1. Offline baseline -> recovers on safety timer and catches subsequent reply
        do {
            let clock = FakeClock(initialDate: now)
            let scheduler = FakeScheduler(clock: clock)
            let fetcher = MockLogsFetcher()
            fetcher.setThreadSnapshot(nil, fail: true)
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher,
                settingsStore: MemSettings(),
                memberIdProvider: { "1001" },
                activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock,
                calendar: StubCal(),
                scheduler: scheduler,
                callbackQueue: nil,
                unreadCheckDelay: 1.0,
                minPollCooldown: 1.0,
                safetyPollInterval: 60.0,
                initialLowPowerMode: false
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onNotifications = { for item in $0 { emitted.append(item) } }
            watcher.start()
            defer { watcher.stop() }
            watcher.flushForTesting()
            #expect(fetcher.feedPollCount() == 1)

            // Network recovers and unread count bumps -> retries baseline instead of staying permanently dead
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        isFollowing: true,
                        channelId: "9001", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "101", rootMessageText: "스레드",
                        title: nil, seq: 1, readSeq: 0, unreadCount: 1, updatedAt: clock.now(),
                        recentEntries: [
                            DoorayChannelLogEntry(
                                id: "r1", channelId: "9001", seq: 1, type: 0,
                                senderId: "2002", senderName: "박리드", sentAt: clock.now(),
                                text: "오프라인 복구 후 답글", isBotMessage: false, attachment: nil
                            )
                        ]
                    )
                ]),
                fail: false
            )
            clock.advance(by: 65.0)
            watcher.recordUnreadCountIncreased(delta: 1, activeChannelId: nil)
            watcher.flushForTesting()
            scheduler.advance(by: 1.5)
            watcher.flushForTesting()
            #expect(watcher.trackedThreadIdsForTesting == ["9001"])

            // Next reply after recovered baseline must emit cleanly
            clock.advance(by: 60.0)
            let t2 = clock.now()
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        isFollowing: true,
                        channelId: "9001", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "101", rootMessageText: "스레드",
                        title: nil, seq: 2, readSeq: 0, unreadCount: 2, updatedAt: t2,
                        recentEntries: [
                            DoorayChannelLogEntry(
                                id: "r2", channelId: "9001", seq: 2, type: 0,
                                senderId: "2002", senderName: "박리드", sentAt: t2,
                                text: "복구 완료!", isBotMessage: false, attachment: nil
                            )
                        ]
                    )
                ])
            )
            scheduler.advance(by: 60.0)
            watcher.flushForTesting()
            #expect(emitted.elements.contains(where: { $0.cleanBody == "복구 완료!" }))
        }

        // 2. Starts in Low Power Mode -> disabling Low Power baselines immediately & supports read-sync while paused
        do {
            let clock = FakeClock(initialDate: now)
            let scheduler = FakeScheduler(clock: clock)
            let fetcher = MockLogsFetcher()
            let settings = MemSettings()
            let t0 = clock.now()
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        isFollowing: true,
                        channelId: "9002", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "102", rootMessageText: "저전력",
                        title: nil, seq: 2, readSeq: 1, unreadCount: 1, updatedAt: t0,
                        recentEntries: []
                    )
                ])
            )
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher,
                settingsStore: settings,
                memberIdProvider: { "1001" },
                activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock,
                calendar: StubCal(),
                scheduler: scheduler,
                callbackQueue: nil,
                unreadCheckDelay: 1.0,
                minPollCooldown: 1.0,
                safetyPollInterval: 60.0,
                initialLowPowerMode: true
            )
            let readEvents = LockedArray<String>()
            watcher.onThreadRead = { chId, _, _, _, _, _ in readEvents.append(chId) }
            watcher.start()
            defer { watcher.stop() }
            watcher.flushForTesting()

            // Exiting Low Power Mode triggers baseline without requiring display wake
            watcher.setLowPowerMode(false)
            watcher.flushForTesting()
            #expect(watcher.trackedThreadIdsForTesting == ["9002"])

            // Even if paused + low power returns, overview read-sync MUST still dismiss read threads
            settings.update { $0.isPaused = true }
            watcher.setLowPowerMode(true)
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        isFollowing: true,
                        channelId: "9002", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "102", rootMessageText: "저전력",
                        title: nil, seq: 2, readSeq: 2, unreadCount: 0, updatedAt: t0,
                        recentEntries: []
                    )
                ])
            )
            watcher.recordThreadsOverviewUnreadDecreased()
            watcher.flushForTesting()
            scheduler.advance(by: 2.0)
            watcher.flushForTesting()
            #expect(readEvents.elements.contains("9002"))
        }

        // 3. Baseline succeeds with 0 threads -> later unreadCountIncreased(delta: 2) + 1 OS alert still polls feed and catches brand-new thread
        do {
            let clock = FakeClock(initialDate: now)
            let scheduler = FakeScheduler(clock: clock)
            let fetcher = MockLogsFetcher()
            fetcher.setThreadSnapshot(DoorayThreadChannelsSnapshot(threads: []))
            let watcher = DoorayThreadReplyWatcher(
                logsFetcher: fetcher,
                settingsStore: MemSettings(),
                memberIdProvider: { "1001" },
                activeChannelIdProvider: { nil },
                clock: clock, monotonicClock: clock,
                calendar: StubCal(),
                scheduler: scheduler,
                callbackQueue: nil,
                unreadCheckDelay: 1.0,
                minPollCooldown: 1.0,
                safetyPollInterval: 60.0,
                initialLowPowerMode: false
            )
            let emitted = LockedArray<DoorayNotification>()
            watcher.onNotifications = { for item in $0 { emitted.append(item) } }
            watcher.start()
            defer { watcher.stop() }
            watcher.flushForTesting()

            let tNew = clock.now().addingTimeInterval(1.0)
            fetcher.setThreadSnapshot(
                DoorayThreadChannelsSnapshot(threads: [
                    DoorayThreadChannelSummary(
                        isFollowing: true,
                        channelId: "9003", parentChannelId: "100", parentChannelTitle: "[팀] 코어",
                        parentChannelOpponentId: nil, parentChannelLogId: "103", rootMessageText: "신규 스레드",
                        title: nil, seq: 1, readSeq: 0, unreadCount: 1, updatedAt: tNew,
                        recentEntries: [
                            DoorayChannelLogEntry(
                                id: "n1", channelId: "9003", seq: 1, type: 0,
                                senderId: "2002", senderName: "이디자인", sentAt: tNew,
                                text: "새 글타래 첫 답글", isBotMessage: false, attachment: nil
                            )
                        ]
                    )
                ])
            )
            // Jump +2 in unread count, covered by only 1 OS alert
            watcher.recordUnreadCountIncreased(delta: 2, activeChannelId: nil)
            watcher.flushForTesting()
            watcher.recordOSNotificationDelivered(threadWatcherOSNotification(
                "other-ch", title: "일반방", body: "일반 메시지", at: clock.now()
            ))
            scheduler.advance(by: 1.5)
            watcher.flushForTesting()
            #expect(emitted.elements.contains(where: { $0.channelId == "9003" }))
        }
    }

    @Test("Short OS replies with or without a sender deduplicate against recovered replies; media and titles stay intact",
          arguments: ["넵", "김개발: 넵"])
    func osDedupShortAndMediaAndSafeTitle(osBody: String) {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler = FakeScheduler(clock: clock)
        let fetcher = MockLogsFetcher()
        let t0 = clock.now()
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: "9100", parentChannelId: "100", parentChannelTitle: "[팀] 개발",
                    parentChannelOpponentId: nil, parentChannelLogId: "110", rootMessageText: "배포 승인",
                    title: "명시적 스레드 제목", seq: 1, readSeq: 1, unreadCount: 0, updatedAt: t0, recentEntries: []
                )
            ])
        )
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: fetcher,
            settingsStore: MemSettings(),
            memberIdProvider: { "1001" },
            activeChannelIdProvider: { nil },
            clock: clock, monotonicClock: clock,
            calendar: StubCal(),
            scheduler: scheduler,
            callbackQueue: nil,
            unreadCheckDelay: 1.0,
            minPollCooldown: 1.0,
            safetyPollInterval: 60.0,
            initialLowPowerMode: false
        )
        let emitted = LockedArray<DoorayNotification>()
        let matched = LockedArray<(reply: DoorayNotification, osID: UUID)>()
        watcher.onNotifications = { for item in $0 { emitted.append(item) } }
        watcher.onDeliveryMatched = { reply, osID in matched.append((reply, osID)) }
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()

        // usernoted delivered a short reply and a photo without a channel ID.
        let t1 = clock.now().addingTimeInterval(2.0)
        let osReply = threadWatcherOSNotification(nil, title: "[팀] 개발 | 명시적 스레드 제목", body: osBody, at: t1)
        watcher.recordOSNotificationDelivered(osReply)
        watcher.recordOSNotificationDelivered(threadWatcherOSNotification(
            nil, title: "[팀] 개발 | 명시적 스레드 제목", body: "사진을 보냈습니다.", at: t1.addingTimeInterval(0.5), recId: 2
        ))
        watcher.flushForTesting()

        // Backfill scenario (seq jumped by 3 with incomplete recentEntries -> triggers fetchRecentChannelLogs)
        fetcher.setPage(
            DoorayChannelLogsPage(entries: [
                DoorayChannelLogEntry(
                    id: "m2", channelId: "9100", seq: 2, type: 0,
                    senderId: "2002", senderName: "김개발", sentAt: t1,
                    text: "넵", isBotMessage: false, attachment: nil, channelLogId: "m2"
                ),
                DoorayChannelLogEntry(
                    id: "m3", channelId: "9100", seq: 3, type: 0,
                    senderId: "2002", senderName: "김개발", sentAt: t1.addingTimeInterval(0.5),
                    text: "", isBotMessage: false, attachment: nil, fileName: "shot.png", isImageFile: true
                ),
                DoorayChannelLogEntry(
                    id: "m4", channelId: "9100", seq: 4, type: 0,
                    senderId: "2002", senderName: "김개발", sentAt: t1.addingTimeInterval(1.0),
                    text: "추가 코멘트", isBotMessage: false, attachment: nil
                ),
            ], hasPrev: false),
            for: "9100"
        )
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: "9100", parentChannelId: "100", parentChannelTitle: "[팀] 개발",
                    parentChannelOpponentId: nil, parentChannelLogId: "110", rootMessageText: "배포 승인",
                    title: "명시적 스레드 제목", seq: 4, readSeq: 1, unreadCount: 3, updatedAt: t1.addingTimeInterval(1.0),
                    recentEntries: [
                        DoorayChannelLogEntry(
                            id: "m4", channelId: "9100", seq: 4, type: 0,
                            senderId: "2002", senderName: "김개발", sentAt: t1.addingTimeInterval(1.0),
                            text: "추가 코멘트", isBotMessage: false, attachment: nil
                        ),
                    ]
                )
            ])
        )
        clock.advance(by: 60.0)
        scheduler.advance(by: 60.0)
        watcher.flushForTesting()

        let matchedReplies = matched.elements.filter { $0.osID == osReply.id }
        #expect(matchedReplies.map { $0.reply.cleanBody } == ["넵"])
        #expect(matchedReplies.map { $0.reply.channelSeq } == [2])
        #expect(matchedReplies.map { $0.reply.channelLogId } == ["m2"])
        #expect(emitted.elements.count == 1)
        #expect(emitted.elements.first?.cleanBody == "추가 코멘트")
        #expect(emitted.elements.first?.title == "[팀] 개발 | 명시적 스레드 제목")

        // Fallback title with empty parent & empty root must emit a valid thread title (" | ") so senderless reply never becomes P1 .dm
        let t2 = clock.now().addingTimeInterval(65.0)
        fetcher.setThreadSnapshot(
            DoorayThreadChannelsSnapshot(threads: [
                DoorayThreadChannelSummary(
                    isFollowing: true,
                    channelId: "9199", parentChannelId: nil, parentChannelTitle: nil,
                    parentChannelOpponentId: nil, parentChannelLogId: nil, rootMessageText: nil,
                    title: nil, seq: 1, readSeq: 0, unreadCount: 1, updatedAt: t2,
                    recentEntries: [
                        DoorayChannelLogEntry(
                            id: "m99", channelId: "9199", seq: 1, type: 0,
                            senderId: "99999", senderName: nil, sentAt: t2,
                            text: "제목 없는 스레드 답글", isBotMessage: false, attachment: nil
                        ),
                    ]
                )
            ])
        )
        clock.advance(by: 60.0)
        scheduler.advance(by: 60.0)
        watcher.flushForTesting()
        let emittedFallback = emitted.elements.first(where: { $0.channelId == "9199" })
        #expect(emittedFallback?.isThread == true)
        #expect(emittedFallback?.priority == PriorityTier.group)
    }

    @Test("Enricher rejected cookie cooldown avoids SQLite clones and purgeGeneration cancels stale retry")
    func enricherRejectedCookieCooldownAndPurgeSafety() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dooray-board-resilience-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cookiePath = dir.appendingPathComponent("Cookies").path
        let host = "wave2-resilience-\(UUID().uuidString.lowercased()).example.invalid"
        Self.makeValidCookiesSQLite(at: cookiePath, host: host)

        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler = FakeScheduler(clock: clock)
        StubURLProtocol.register(host: host) { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, Data())
        }
        defer { StubURLProtocol.unregister(host: host) }

        let enricher = DoorayAttachmentEnricher(
            cookieDBPath: cookiePath,
            deepLinkResolver: StubResolver(apiHost: host),
            session: Self.makeMockSession(),
            clock: clock,
            logCacheUptime: { clock.now().timeIntervalSinceReferenceDate },
            scheduler: scheduler,
            callbackQueue: nil
        )

        // 1st WAPI call reads SQLite once -> HTTP 401 records rejectedCookieCache + sig without redundant re-clone
        await withCheckedContinuation { cont in
            enricher.fetchThreadChannels(channelIds: ["700"]) { _ in cont.resume() }
        }
        _ = enricher.hasPendingRetryForTesting
        let countAfterFirst = enricher.cookieSQLiteReadCountForTesting
        #expect(countAfterFirst == 1)

        // Subsequent WAPI calls within 60s with unchanged Cookies signature MUST short-circuit with 0 SQLite clones
        clock.advance(by: 5.0)
        await withCheckedContinuation { cont in
            enricher.fetchThreadChannels(channelIds: ["700"]) { _ in cont.resume() }
        }
        await withCheckedContinuation { cont in
            enricher.resolveMemberNames(memberIds: ["1001"]) { _ in cont.resume() }
        }
        _ = enricher.hasPendingRetryForTesting
        #expect(enricher.cookieSQLiteReadCountForTesting == countAfterFirst)

        // Now return 200 empty logs to verify purgeCachesOnMemoryPressure(critical: true) cancels retry scheduling cleanly
        clock.advance(by: 70.0)
        StubURLProtocol.register(host: host) { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, Data(#"{"result":{"content":{"logs":[],"hasPrev":false}}}"#.utf8))
        }
        let notif = NotificationClassifier.makeNotification(
            recId: 1, title: "Dooray! News", subtitle: nil, body: "업무 등록",
            deliveredDate: clock.now(), isTest: false, channelId: "700", rule: MentionRule()
        )
        await withCheckedContinuation { cont in
            enricher.enrich(notification: notif, channelId: "700") { _, _ in cont.resume() }
            enricher.purgeCachesOnMemoryPressure(critical: true)
        }
        #expect(!enricher.hasPendingRetryForTesting)
    }

    @Test("Only a rejection for the current SQLite file starts the cooldown", arguments: [false, true])
    func staleRetryRejectionCooldown(replaceDuringRetry: Bool) async throws {
        try await withTempDirectoryAsync { dir in
            let database = dir.appendingPathComponent("Cookies")
            let retryDatabase = dir.appendingPathComponent("retry.sqlite")
            let nextDatabase = dir.appendingPathComponent("next.sqlite")
            let host = "cooldown-\(UUID().uuidString.lowercased()).example.invalid"
            Self.makeValidCookiesSQLite(at: database.path, host: host, cookieValue: "fixture-a")
            Self.makeValidCookiesSQLite(at: retryDatabase.path, host: host, cookieValue: "fixture-b")
            Self.makeValidCookiesSQLite(at: nextDatabase.path, host: host, cookieValue: "fixture-c")

            let requests = LockedArray<StatSnapshot>()
            @Sendable func rotate(_ replacement: URL) throws {
                try FileManager.default.removeItem(at: database)
                try FileManager.default.moveItem(at: replacement, to: database)
            }
            let original = StatSnapshot.capture(path: database.path)
            let retry = StatSnapshot.capture(path: retryDatabase.path)
            let next = StatSnapshot.capture(path: nextDatabase.path)
            try #require(original.exists && retry.exists && next.exists)
            try #require(original.inode != retry.inode && retry.inode != next.inode)

            StubURLProtocol.register(host: host) { request in
                requests.append(StatSnapshot.capture(path: database.path))
                let requestNumber = requests.elements.count
                if requestNumber == 1 {
                    try rotate(retryDatabase)
                } else if requestNumber == 2, replaceDuringRetry {
                    try rotate(nextDatabase)
                }
                let status = requestNumber <= 2 ? 401 : 200
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
                let body = status == 200 ? Data(#"{"result":{"content":{"logs":[],"hasPrev":false}}}"#.utf8) : Data()
                return (response, body)
            }
            defer { StubURLProtocol.unregister(host: host) }

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let elapsed = FakeClock()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: database.path,
                deepLinkResolver: StubResolver(apiHost: host),
                session: Self.makeMockSession(),
                clock: clock,
                logCacheUptime: { elapsed.now().timeIntervalSinceReferenceDate },
                scheduler: FakeScheduler(clock: elapsed),
                callbackQueue: nil
            )
            func fetch() async -> DoorayChannelLogsPage? {
                await withCheckedContinuation { continuation in
                    enricher.fetchRecentChannelLogs(channelId: "700") { page in
                        continuation.resume(returning: page)
                    }
                }
            }

            let rejected = await fetch()
            #expect(rejected == nil)
            try #require(requests.elements.map(\.inode) == [original.inode, retry.inode])
            let current = StatSnapshot.capture(path: database.path)
            try #require(current.inode == (replaceDuringRetry ? next.inode : retry.inode))

            let immediate = await fetch()
            if replaceDuringRetry {
                #expect(immediate != nil)
                #expect(requests.elements.map(\.inode) == [original.inode, retry.inode, next.inode])
            } else {
                #expect(immediate == nil)
                #expect(requests.elements.count == 2)
                clock.set(clock.now().addingTimeInterval(-3_600))
                elapsed.advance(by: 59)
                #expect(await fetch() == nil)
                #expect(requests.elements.count == 2)
                elapsed.advance(by: 1)
                let recovered = await fetch()
                #expect(recovered != nil)
                #expect(requests.elements.map(\.inode) == [original.inode, retry.inode, retry.inode])
            }
        }
    }

    @Test("UserNotedWatcher schedules prompt retry on SQLITE_BUSY and FocusModeWatcher respects setSyncEnabled")
    func userNotedBusyRetryAndFocusSyncToggle() throws {
        try withTempDirectory { dir in
            let dbURL = dir.appendingPathComponent("db")
            withTempSQLiteDB(at: dbURL.path) { db in
                execSQLite(db, "CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier TEXT);")
                execSQLite(db, "CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);")
                execSQLite(db, "INSERT INTO app VALUES (1, 'com.dooray.messenger');")
            }

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)

            // Hold an EXCLUSIVE lock via a second connection while watcher starts
            var lockDb: OpaquePointer?
            sqlite3_open_v2(dbURL.path, &lockDb, SQLITE_OPEN_READWRITE, nil)
            execSQLite(lockDb!, "BEGIN EXCLUSIVE;")

            let watcher = UserNotedWatcher(
                dbDirPath: dir.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil,
                busyTimeoutMs: 5
            )
            watcher.start()
            watcher.syncForTesting()
            // Because DB was SQLITE_BUSY, watcher should schedule a prompt 0.5s retry rather than waiting 15s
            execSQLite(lockDb!, "COMMIT;")
            sqlite3_close(lockDb)
            scheduler.advance(by: 0.6)
            watcher.syncForTesting()
            if case .watching(let appId, _) = watcher.currentStatus {
                #expect(appId == 1)
            } else {
                Issue.record("Expected watcher to recover within 0.6s after SQLITE_BUSY, got \(watcher.currentStatus)")
            }
            watcher.stop()

            // FocusModeWatcher setSyncEnabled(false) stops 30s fallback polling timer when assertions dir doesn't exist
            let missingDir = dir.appendingPathComponent("missing-dnd-dir")
            let missingAssertions = missingDir.appendingPathComponent("assertions.json").path
            let focusClock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let focusScheduler = FakeScheduler(clock: focusClock)
            let focus = FocusModeWatcher(
                dndDirPath: missingDir.path,
                assertionsPath: missingAssertions,
                clock: focusClock,
                scheduler: focusScheduler,
                callbackQueue: nil
            )
            focus.setSyncEnabled(false)
            focus.start()
            focus.syncForTesting()
            #expect(focusScheduler.pendingCount == 0)
            focus.setSyncEnabled(true)
            focus.syncForTesting()
            #expect(focusScheduler.pendingCount > 0)
            focus.stop()
        }
    }

    @Test("UserDefaultsSettingsStore trims mutedKeywords and GitHubReleaseUpdater rejects malformed JSON 200")
    func settingsStoreTrimAndUpdaterMalformedJSON() async {
        let suiteName = "io.github.ddangjin.dooray-board.wave2-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = UserDefaultsSettingsStore(defaults: defaults)
        let updated = store.update {
            $0.mutedKeywords = ["  광고  ", "", "   ", "스팸"]
        }
        #expect(updated.mutedKeywords == ["광고", "스팸"])
        #expect(store.load().mutedKeywords == ["광고", "스팸"])

        let apiHost = "github-\(UUID().uuidString.lowercased()).example.invalid"
        StubURLProtocol.register(host: apiHost) { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (resp, Data("not valid json {{{".utf8))
        }
        defer { StubURLProtocol.unregister(host: apiHost) }

        let updater = GitHubReleaseUpdater(
            apiBaseURL: URL(string: "https://\(apiHost)")!,
            allowedHosts: [apiHost],
            currentVersion: "1.11.0",
            session: Self.makeMockSession()
        )
        let result: Result<AppReleaseInfo?, AppUpdateError> = await withCheckedContinuation { continuation in
            updater.checkLatestRelease { res in
                continuation.resume(returning: res)
            }
        }
        if case .failure(.invalidResponse) = result {
            // expected
        } else {
            Issue.record("Expected .failure(.invalidResponse) on corrupt JSON HTTP 200, got \(result)")
        }
    }

    @Test("CLI supports --subtitle, --dry-run combined flags, rejects stray options, and expands --status --json")
    func cliCombinationsSubtitleAndStatusJSON() throws {
        let run = CLIAndLockIntegrationTests.runCLI(arguments:)
        let dryRun = try run(["--dry-run", "--pause", "--clear", "--send-test", "--title", "제목", "--subtitle", "부제목", "--body", "내용"])
        #expect(dryRun.status == 0)
        #expect(dryRun.stdout.contains("remote=[\"pause\"]"))
        #expect(dryRun.stdout.contains("clear=true"))
        #expect(dryRun.stdout.contains("sendTest=true"))

        let strayTitle = try run(["--title", "제목만"])
        #expect(strayTitle.status == 2)

        let statusJSON = try run(["--status", "--json"])
        #expect(statusJSON.status == 0)
        let obj = try JSONSerialization.jsonObject(with: Data(statusJSON.stdout.utf8)) as? [String: Any]
        #expect(obj?["legacyLaunchAgent"] != nil)
        #expect(obj?["summarizerDetail"] != nil)
        #expect(obj?["useDeepLinkOnCardClick"] != nil)
        #expect(obj?["customQuietStartMinute"] != nil)
        #expect(obj?["customQuietEndMinute"] != nil)
        #expect(obj?["customQuietWeekdaysOnly"] != nil)
        #expect(obj?["lastThreadWatcherStatus"] != nil)
        #expect(obj?["lastThreadSocketStatus"] is String)
        #expect(obj?["lastThreadSocketReceive"] is String)
        #expect(!statusJSON.stdout.contains("SESSION="))
    }
}
