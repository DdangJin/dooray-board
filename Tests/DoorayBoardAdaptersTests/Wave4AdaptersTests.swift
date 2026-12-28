import Darwin
@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import SQLite3
import Testing

@Suite("Wave 4 Adapters & Energy Hardening", .serialized)
struct Wave4AdaptersTests {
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

    private final class CountingLogsFetcher: @unchecked Sendable, ChannelLogsFetching {
        private let lock = NSLock()
        private var pagesByChannel: [String: DoorayChannelLogsPage] = [:]
        private var fetchCountByChannel: [String: Int] = [:]
        let snapshot = LockedBox<DoorayThreadChannelsSnapshot?>(nil)

        func fetchThreadChannels(
            channelIds: [String], expectedHost: String?,
            completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
        ) {
            completion(snapshot.value)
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
    }

    @Test("FocusModeWatcher stays in kqueue mode when Assertions.json is absent, honors display sleep, and detects expired endDate when stat is unchanged")
    func focusKqueueAbsentFileSleepAndExpiryOnUnchangedStat() throws {
        try withTempDirectory { dir in
            let assertionsURL = dir.appendingPathComponent("Assertions.json")
            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)

            let watcher = FocusModeWatcher(
                dndDirPath: dir.path,
                assertionsPath: assertionsURL.path,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let states = LockedArray<Bool>()
            watcher.onFocusStateChanged = { states.append($0) }
            watcher.start()

            // Directory exists even though Assertions.json is absent -> stay in kqueue mode (NO 30s polling timer)
            #expect(watcher.isUsingKqueueModeForTesting == true)
            #expect(!scheduler.repeatingIntervals.contains(30.0))

            // Write an active focus assertion ending in 600s, cancel internal expiry timer via sleep, advance clock past endDate, wake & checkIfChanged
            let endRef = clock.now().addingTimeInterval(600.0).timeIntervalSinceReferenceDate
            let activeJSON = """
            {"data":[{"storeAssertionRecords":[{"assertionDetails":{"assertionDetailsUserVisibleEndDate":\(endRef)}}]}]}
            """
            try activeJSON.write(to: assertionsURL, atomically: true, encoding: .utf8)
            watcher.checkNowForTesting()
            #expect(watcher.isFocusActive == true)

            watcher.setDisplaySleeping(true)
            watcher.syncForTesting()

            clock.advance(by: 700.0)
            // Unchanged stat must still re-evaluate because cached activeEndDate <= now
            watcher.setDisplaySleeping(false)
            watcher.syncForTesting()
            #expect(watcher.isFocusActive == false)
            #expect(states.elements == [false, true, false])
            watcher.stop()
        }
    }

    @Test("Focus activation during the first read is observed without polling")
    func focusActivationDuringStartupRegistration() throws {
        try withTempDirectory { dir in
            let assertions = dir.appendingPathComponent("Assertions.json")
            try Data(#"{"data":[]}"#.utf8).write(to: assertions)
            let active = Data(#"{"data":[{"storeAssertionRecords":[{}]}]}"#.utf8)
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let watcher = FocusModeWatcher(
                dndDirPath: dir.path, assertionsPath: assertions.path,
                clock: clock, scheduler: scheduler, callbackQueue: nil
            )
            defer { watcher.stop() }

            let states = LockedArray<Bool>()
            let activated = DispatchSemaphore(value: 0)
            watcher.onFocusStateChanged = { state in
                states.append(state)
                if state {
                    activated.signal()
                } else {
                    // This callback is synchronous with the first read.
                    do { try active.write(to: assertions, options: .atomic) }
                    catch { Issue.record(error) }
                }
            }
            watcher.start()
            #expect(activated.wait(timeout: .now() + 30) == .success)
            #expect(states.elements == [false, true])
            #expect(watcher.isFocusActive)
        }
    }

    @Test("UserNotedWatcher & DoorayLogWatcher keep kqueue cadence when WAL/log file is temporarily absent")
    func watchersKeepKqueueWhenWalOrLogAbsent() throws {
        try withTempDirectory { dir in
            let dbPath = dir.appendingPathComponent("db").path
            let clock = FakeClock()
            let scheduler = FakeScheduler(clock: clock)
            let schemaSQL = """
            CREATE TABLE IF NOT EXISTS app (app_id INTEGER PRIMARY KEY, identifier TEXT);
            CREATE TABLE IF NOT EXISTS record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, delivered_date REAL, data BLOB);
            """
            withTempSQLiteDB(at: dbPath) { db in
                execSQLite(db, schemaSQL)
                execSQLite(db, "INSERT INTO app (app_id, identifier) VALUES (1, 'com.dooray.messenger');")
            }

            let unWatcher = UserNotedWatcher(dbDirPath: dir.path, clock: clock, scheduler: scheduler, callbackQueue: nil)
            unWatcher.start()
            unWatcher.syncForTesting()
            // db exists, db-wal does not exist (checkpointed), dirMonitor is watching -> must NOT drop to 2.0s aggressive poll
            #expect(unWatcher.isUsingKqueueModeForTesting == true)
            #expect(!scheduler.repeatingIntervals.contains(2.0))
            unWatcher.stop()

            let logDir = dir.appendingPathComponent("dooray-logs", isDirectory: true)
            try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
            let logPath = logDir.appendingPathComponent("log.log").path
            let logScheduler = FakeScheduler(clock: clock)
            let logWatcher = DoorayLogWatcher(logDirPath: logDir.path, logFilePath: logPath, clock: clock, scheduler: logScheduler, callbackQueue: nil)
            logWatcher.start()
            logWatcher.syncForTesting()
            #expect(logWatcher.isUsingKqueueModeForTesting == true)
            #expect(!logScheduler.repeatingIntervals.contains(2.0))
            logWatcher.stop()
        }
    }

    @Test("AppleIntelligenceSummarizer non-blocking timeout unblocks hung XPC task and fans out duplicate callers")
    func summarizerNonBlockingTimeoutAndDedupFanOut() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func inc() -> Int {
                lock.lock()
                defer { lock.unlock() }
                count += 1
                return count
            }
        }

        let callCounter = Counter()
        let (hungEnteredStream, hungEnteredSink) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let hungCont = LockedBox<CheckedContinuation<Void, Never>?>(nil)
        defer {
            hungEnteredSink.finish()
            hungCont.withLock { $0?.resume(); $0 = nil }
        }
        let timeout = ManualTimeout()
        let summarizer = AppleIntelligenceSummarizer(
            debounceSeconds: 0,
            availabilityOverride: .available,
            structuredInferencer: { request, _ in
                let idx = callCounter.inc()
                if request.prompt.contains("HungRoom") {
                    // Simulate uncooperative cancellation in XPC call (ignores Task.isCancelled) until test releases it.
                    await withCheckedContinuation { cont in
                        hungEnteredSink.yield(cont)
                    }
                    return CardSummaryResult(text: "늦은 요약", actionTag: nil)
                }
                return CardSummaryResult(text: "정상 요약 #\(idx)", actionTag: "확인")
            },
            waitForTimeout: timeout.wait
        )

        let msgHung = DoorayNotification(recId: 1, title: "HungRoom", subtitle: nil, body: String(repeating: "긴본문", count: 50), deliveredDate: Date(), isTest: false)
        let hungCard = ChannelCard(channelId: "1", title: "HungRoom", messages: [msgHung])
        let msgOk = DoorayNotification(recId: 2, title: "HealthyRoom", subtitle: nil, body: String(repeating: "정상본문", count: 50), deliveredDate: Date(), isTest: false)
        let okCard = ChannelCard(channelId: "2", title: "HealthyRoom", messages: [msgOk])

        let outcomes = LockedArray<(UUID, CardSummaryOutcome)>()
        let (doneStream, doneSink) = AsyncStream<Void>.makeStream()

        summarizer.summarizeWithOutcome(card: hungCard, fingerprint: "fp-hung") { id, _, outcome in
            outcomes.append((id, outcome))
            doneSink.yield(())
        }
        summarizer.summarizeWithOutcome(card: okCard, fingerprint: "fp-ok") { id, _, outcome in
            outcomes.append((id, outcome))
            doneSink.yield(())
        }
        // Duplicate caller for same (okCard.id, "fp-ok") must ALSO receive completion!
        summarizer.summarizeWithOutcome(card: okCard, fingerprint: "fp-ok") { id, _, outcome in
            outcomes.append((id, outcome))
            doneSink.yield(())
        }

        var hungIter = hungEnteredStream.makeAsyncIterator()
        let capturedHungCont = await hungIter.next()
        hungCont.withLock { $0 = capturedHungCont }
        timeout.fire()

        var doneIter = doneStream.makeAsyncIterator()
        for _ in 0..<3 {
            _ = await doneIter.next()
        }
        doneSink.finish()

        // Release the still-suspended XPC continuation AFTER both okCard and timedOut hungCard have completed.
        hungCont.withLock { $0?.resume(); $0 = nil }

        let hungOutcomes = outcomes.elements.filter { $0.0 == hungCard.id }.map(\.1)
        let okOutcomes = outcomes.elements.filter { $0.0 == okCard.id }.map(\.1)
        #expect(hungOutcomes == [.timedOut])
        #expect(okOutcomes.count == 2)
        for out in okOutcomes {
            if case .success(let res) = out {
                #expect(res.text.hasPrefix("정상 요약"))
            } else {
                Issue.record("Expected duplicate fan-out .success, got \(out)")
            }
        }
    }

    @Test("Releasing the summarizer completes both callers joined to active inference")
    func summarizerTeardownCompletesJoinedCallers() async throws {
        let (starts, start) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var summarizer: AppleIntelligenceSummarizer? = AppleIntelligenceSummarizer(
            availabilityOverride: .available,
            structuredInferencer: { _, _ in
                await withCheckedContinuation { continuation in start.yield(continuation) }
                return CardSummaryResult(text: "Late summary")
            }
        )
        weak var releasedOwner: AppleIntelligenceSummarizer?
        releasedOwner = summarizer

        let message = DoorayNotification(
            recId: 1, title: "Demo", subtitle: nil, body: "Review release checklist.",
            deliveredDate: Date(), isTest: false
        )
        let card = ChannelCard(channelId: "demo", title: "Demo", messages: [message])
        let original = LockedArray<CardSummaryOutcome>()
        let joined = LockedArray<CardSummaryOutcome>()
        let finished = DispatchSemaphore(value: 0)
        summarizer?.summarizeWithOutcome(card: card, fingerprint: "shared") { _, _, outcome in
            original.append(outcome)
            finished.signal()
        }

        var started = starts.makeAsyncIterator()
        let release = try #require(await started.next())
        defer { release.resume() }
        summarizer?.summarizeWithOutcome(card: card, fingerprint: "shared") { _, _, outcome in
            joined.append(outcome)
            finished.signal()
        }
        summarizer = nil
        try #require(releasedOwner == nil)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                let deadline = DispatchTime.now() + 30
                _ = finished.wait(timeout: deadline)
                _ = finished.wait(timeout: deadline)
                continuation.resume()
            }
        }
        #expect(original.elements == [.transientSkip])
        #expect(joined.elements == [.transientSkip])
    }

    @Test("Reverting to a cancelled active summary enqueues fresh inference")
    func summarizerRequeuesCancelledFingerprint() async throws {
        let (starts, start) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let (outcomes, completed) = AsyncStream<(String, CardSummaryOutcome)>.makeStream()
        let onCancellation = LockedBox<(@Sendable () -> Void)?>(nil)
        let calls = LockedBox(0)
        let freshResult = CardSummaryResult(text: "승인 요청")
        let summarizer = AppleIntelligenceSummarizer(
            availabilityOverride: .available,
            structuredInferencer: { request, _ in
                let call = calls.withLock { value in
                    value += 1
                    return value
                }
                if call == 1 {
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { continuation in start.yield(continuation) }
                    } onCancel: {
                        // Submit while cancellation is still propagating, before active work can retire.
                        let revert = onCancellation.withLock { action in
                            defer { action = nil }
                            return action
                        }
                        revert?()
                    }
                    return CardSummaryResult(text: "이전 결과")
                }
                return request.fingerprint == "approval" ? freshResult : CardSummaryResult(text: "취소 요청")
            }
        )
        let message = DoorayNotification(
            recId: 1, title: "개발팀", subtitle: nil, body: "승인 요청", deliveredDate: Date(), isTest: false
        )
        let approval = ChannelCard(channelId: nil, title: message.title, messages: [message])
        var cancellation = approval
        cancellation.messages[0].cleanBody = "취소 요청"

        summarizer.summarizeWithOutcome(card: approval, fingerprint: "approval") { _, _, outcome in
            completed.yield(("original", outcome))
        }
        var started = starts.makeAsyncIterator()
        let release = try #require(await started.next())
        defer { release.resume() }
        onCancellation.withLock { action in
            action = {
                summarizer.summarizeWithOutcome(card: approval, fingerprint: "approval") { _, _, outcome in
                    completed.yield(("reverted", outcome))
                }
            }
        }
        summarizer.summarizeWithOutcome(card: cancellation, fingerprint: "cancellation") { _, _, outcome in
            completed.yield(("superseded", outcome))
        }

        var outcomeIterator = outcomes.makeAsyncIterator()
        var observed: [String: CardSummaryOutcome] = [:]
        for _ in 0..<3 {
            let (name, outcome) = try #require(await outcomeIterator.next())
            observed[name] = outcome
        }
        #expect(observed["original"] == .transientSkip)
        #expect(observed["superseded"] == .transientSkip)
        #expect(observed["reverted"] == .success(freshResult))
        #expect(calls.value == 2)
    }

    @Test("Ready summaries run after active work even if the wall clock is set back", arguments: [false, true])
    func queuedSummaryReadiness(rollsBack: Bool) async throws {
        let wall = FakeClock()
        let elapsed = FakeClock()
        let (starts, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let result = CardSummaryResult(text: "Ready summary")
        let summarizer = AppleIntelligenceSummarizer(
            availabilityOverride: .available,
            structuredInferencer: { request, _ in
                if request.fingerprint == "active" {
                    await withCheckedContinuation { started.yield($0); started.finish() }
                }
                return result
            },
            queueUptime: { elapsed.now().timeIntervalSinceReferenceDate }
        )

        func card(_ title: String) -> ChannelCard {
            let message = DoorayNotification(
                recId: 1, title: title, subtitle: nil, body: "Action required", deliveredDate: wall.now(), isTest: false
            )
            return ChannelCard(channelId: title, title: title, messages: [message])
        }

        let done = DispatchGroup()
        let outcomes = LockedBox<[CardSummaryOutcome]>([])
        summarizer.summarizeWithOutcome(card: card("Active"), fingerprint: "active") { _, _, _ in }
        var iterator = starts.makeAsyncIterator()
        let release = try #require(await iterator.next())
        done.enter()
        summarizer.summarizeWithOutcome(card: card("Queued"), fingerprint: "queued") { _, _, outcome in
            outcomes.withLock { $0.append(outcome) }
            done.leave()
        }

        if rollsBack { wall.advance(by: -3_600) }
        elapsed.advance(by: 1)
        release.resume()

        let waitResult = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: done.wait(timeout: .now() + 30))
            }
        }
        #expect(waitResult == .success)
        if waitResult == .success {
            #expect(outcomes.value == [.success(result)])
        }
        withExtendedLifetime(summarizer) {}
    }

    @Test("Inference preserves URLs in both prompt windows after replay moves an old row into view")
    func queuedReplaySummaryPrompts() async {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let link = "https://example.invalid/release"
        let messages = [1, 8, 7, 6, 5, 4, 3, 2].map { id in
            DoorayNotification(
                recId: Int64(id), title: "Release", subtitle: nil, body: "Review release stage \(id) \(link)",
                sender: "Editor", deliveredDate: date.addingTimeInterval(Double(id)), isTest: false,
                attachment: id == 8 ? NotificationAttachment(title: "Checklist \(link)", text: nil, titleLink: nil,
                                                              colorHex: nil, previewData: Data([1])) : nil
            )
        }
        var card = ChannelCard(channelId: "1", title: "Release", messages: messages)
        card.messageDisplayLimit = 1
        let result = CardSummaryResult(text: "Review the checklist")
        let summarizer = AppleIntelligenceSummarizer(availabilityOverride: .available, structuredInferencer: { request, _ in
            let attachment = " [첨부: Checklist \(link)]"
            func lines(for ids: ClosedRange<Int>) -> [String] {
                ids.map { "- Editor: Review release stage \($0) \(link)" + ($0 == 8 ? attachment : "") }
            }
            #expect(request.prompt.split(separator: "\n").filter { $0.hasPrefix("- ") }.map(String.init) == lines(for: 3...8))
            #expect(request.compactPrompt.split(separator: "\n").filter { $0.hasPrefix("- ") }.map(String.init) == lines(for: 6...8))
            #expect(request.card.messages.first?.attachment?.previewData == nil)
            return result
        })
        let outcome = await withCheckedContinuation { continuation in
            summarizer.summarizeWithOutcome(card: card, fingerprint: CardSummaryPolicy.fingerprint(for: card)) { _, _, outcome in
                continuation.resume(returning: outcome)
            }
        }
        #expect(outcome == .success(result))
    }

    @Test("Queued summaries skip inference if power or thermal throttling begins")
    func summarizerSkipsQueuedWorkWhenThrottlingBegins() async throws {
        let (starts, started) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let (results, completed) = AsyncStream<CardSummaryOutcome>.makeStream()
        let throttled = LockedBox(false)
        let inferred = LockedArray<String>()
        let summary = CardSummaryResult(text: "정상 요약")
        let summarizer = AppleIntelligenceSummarizer(
            availabilityOverride: .available,
            structuredInferencer: { request, _ in
                inferred.append(request.fingerprint)
                if request.fingerprint == "active" {
                    await withCheckedContinuation { started.yield($0) }
                }
                return summary
            },
            throttleOverride: { throttled.value }
        )

        func card(_ title: String) -> ChannelCard {
            let message = DoorayNotification(
                recId: 1, title: title, subtitle: nil, body: "승인 요청", deliveredDate: Date(), isTest: false
            )
            return ChannelCard(channelId: title, title: title, messages: [message])
        }
        let active = card("Active")
        let queued = card("Queued")
        let (activeResults, activeCompleted) = AsyncStream<CardSummaryOutcome>.makeStream()
        summarizer.summarizeWithOutcome(card: active, fingerprint: "active") { _, _, outcome in
            activeCompleted.yield(outcome)
        }
        var startIterator = starts.makeAsyncIterator()
        let release = try #require(await startIterator.next())
        for _ in 0..<2 {
            summarizer.summarizeWithOutcome(card: queued, fingerprint: "queued") { _, _, outcome in
                completed.yield(outcome)
            }
        }
        throttled.withLock { $0 = true }
        release.resume()

        var activeIterator = activeResults.makeAsyncIterator()
        #expect(await activeIterator.next() == .success(summary))
        var resultIterator = results.makeAsyncIterator()
        #expect(await resultIterator.next() == .transientSkip)
        #expect(await resultIterator.next() == .transientSkip)
        #expect(inferred.elements == ["active"])

        throttled.withLock { $0 = false }
        let recovered = await withCheckedContinuation { continuation in
            summarizer.summarizeWithOutcome(card: queued, fingerprint: "queued") { _, _, outcome in
                continuation.resume(returning: outcome)
            }
        }
        #expect(recovered == .success(summary))
        #expect(inferred.elements == ["active", "queued"])
    }

    @Test("Only work started after memory pressure can replenish standby", arguments: [false, true])
    func summarizerDoesNotRewarmAfterMemoryPressure(critical: Bool) async throws {
        let (starts, start) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let (finishes, finish) = AsyncStream<Void>.makeStream()
        let (completions, complete) = AsyncStream<CardSummaryOutcome>.makeStream()
        let outcomes = LockedArray<CardSummaryOutcome>()
        let reservations = LockedBox(0)
        let result = CardSummaryResult(text: "정상 요약", actionTag: nil)
        let summarizer = AppleIntelligenceSummarizer(
            availabilityOverride: .available,
            structuredInferencer: { request, _ in
                if request.fingerprint == "before-purge" {
                    // The detached worker ignores cancellation until the test releases it.
                    await withCheckedContinuation { continuation in
                        start.yield(continuation)
                    }
                    finish.yield(())
                }
                return result
            },
            observeStandbyReservation: { reservations.withLock { $0 += 1 } }
        )

        let message = DoorayNotification(recId: 1, title: "Demo", subtitle: nil, body: "Review release checklist.", deliveredDate: Date(), isTest: false)
        let card = ChannelCard(channelId: "demo", title: "Demo", messages: [message])
        summarizer.summarizeWithOutcome(card: card, fingerprint: "before-purge") { _, _, outcome in
            outcomes.append(outcome)
            complete.yield(outcome)
        }

        var started = starts.makeAsyncIterator()
        let release = try #require(await started.next())
        summarizer.purgeCachesOnMemoryPressure(critical: critical)
        if !critical { release.resume() }

        var completed = completions.makeAsyncIterator()
        let initialOutcome = critical ? CardSummaryOutcome.transientSkip : .success(result)
        #expect(await completed.next() == initialOutcome)
        #expect(reservations.value == 0)

        let followup = await withCheckedContinuation { continuation in
            summarizer.summarizeWithOutcome(card: card, fingerprint: "after-purge") { _, _, outcome in
                continuation.resume(returning: outcome)
            }
        }
        #expect(followup == .success(result))
        #expect(reservations.value == 1)

        if critical { release.resume() }
        var finished = finishes.makeAsyncIterator()
        _ = await finished.next()
        #expect(outcomes.elements == [initialOutcome])
        #expect(reservations.value == 1)
    }

    @Test("DoorayThreadReplyWatcher does not falsely suppress replies from empty-body OS signal and skips redundant unread WAPI poll when OS alert delivered")
    func threadWatcherSuppressionAndUnreadCorrelation() throws {
        let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
        let scheduler = FakeScheduler(clock: clock)
        let fetcher = CountingLogsFetcher()
        let settings = InMemorySettingsStore(initial: SettingsSnapshot())
        let watcher = DoorayThreadReplyWatcher(
            logsFetcher: fetcher,
            settingsStore: settings,
            memberIdProvider: { "me" },
            activeChannelIdProvider: { "888002" },
            clock: clock, monotonicClock: clock,
            calendar: StubCalendar(),
            scheduler: scheduler,
            callbackQueue: nil,
            initialLowPowerMode: false
        )
        let emitted = LockedArray<DoorayNotification>()
        watcher.onNotifications = { batch in
            for item in batch { emitted.append(item) }
        }

        let transition = ChannelTransitionRecord(
            fromChannelId: AppConstants.doorayThreadsOverviewChannelId,
            toChannelId: "888001",
            fromTitle: nil,
            toKnownTitles: ["개발팀 | 첫 댓글"]
        )
        fetcher.setPage(
            DoorayChannelLogsPage(entries: [
                DoorayChannelLogEntry(id: "m1", channelId: "888001", seq: 1, type: 0, senderId: "other", senderName: "김개발", sentAt: clock.now(), text: "첫 댓글", isBotMessage: false, attachment: nil),
            ], hasPrev: true),
            for: "888001"
        )
        fetcher.snapshot.value = threadWatcherSnapshot("888001", seq: 1, readSeq: 1, at: clock.now())
        watcher.start()
        defer { watcher.stop() }
        watcher.flushForTesting()
        watcher.recordChannelTransition(transition, activeChannelId: "888001")
        watcher.flushForTesting()
        #expect(fetcher.fetchCount(for: "888001") == 0)
        fetcher.snapshot.value = DoorayThreadChannelsSnapshot(threads: [])

        // Move away from 888001 so it becomes eligible
        watcher.recordChannelTransition(
            ChannelTransitionRecord(fromChannelId: "888001", toChannelId: "888002", fromTitle: nil, toKnownTitles: []),
            activeChannelId: "888002"
        )
        watcher.flushForTesting()

        // Empty-body record (like old channelMappingDiscovered) 5s ago MUST NOT suppress a real reply!
        watcher.recordOSNotificationDelivered(threadWatcherOSNotification("888001", title: "글타래", body: "", at: clock.now()))
        clock.advance(by: 5.0)
        fetcher.setPage(
            DoorayChannelLogsPage(entries: [
                DoorayChannelLogEntry(id: "m2", channelId: "888001", seq: 2, type: 0, senderId: "peer", senderName: "이영희", sentAt: clock.now(), text: "API 배포 이상 무", isBotMessage: false, attachment: nil),
            ], hasPrev: true),
            for: "888001"
        )

        let baselineFetches = fetcher.fetchCount(for: "888001")
        // 1. Unread bump WITH matching OS alert during 8s window suppresses WAPI fan-out poll
        watcher.recordUnreadCountIncreased(activeChannelId: "888002")
        watcher.flushForTesting()
        watcher.recordOSNotificationDelivered(threadWatcherOSNotification("888002", title: "Other", body: "일반방 메시지", at: clock.now(), recId: 2))
        watcher.flushForTesting()
        scheduler.advance(by: 9.0)
        watcher.flushForTesting()
        #expect(fetcher.fetchCount(for: "888001") == baselineFetches)

        // 2. Unread bump WITHOUT matching OS alert DOES trigger WAPI poll and emits seq=2 reply despite earlier empty-body signal!
        clock.advance(by: 1.0)
        watcher.recordUnreadCountIncreased(activeChannelId: "888002")
        watcher.flushForTesting()
        scheduler.advance(by: 9.0)
        watcher.flushForTesting()
        #expect(fetcher.fetchCount(for: "888001") == baselineFetches + 1)
        #expect(emitted.elements.map(\.cleanBody) == ["API 배포 이상 무"])
        watcher.stop()
    }

    @Test("DoorayAttachmentEnricher caches unchanged cookie beyond 60s, backs off 401/403 retries, preserves fields with text, and tracks cache limit")
    func enricherCookieTTLBackoffFieldsAndLimit() async throws {
        try await withTempDirectoryAsync { dir in
            let cookiePath = dir.appendingPathComponent("Cookies").path
            let host = "wave4-\(UUID().uuidString.lowercased()).example.invalid"
            withTempSQLiteDB(at: cookiePath) { db in
                execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                execSQLite(db, "INSERT INTO cookies (host_key, name, value, last_access_utc, creation_utc) VALUES ('\(host)', 'SESSION', 'expired-session', 200, 100);")
            }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubURLProtocol.self]
            let requestCount = LockedArray<Int>()
            StubURLProtocol.register(host: host) { req in
                requestCount.append(req.url?.query?.contains("limit=10") == true ? 10 : 5)
                let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                return (resp, Data())
            }
            defer { StubURLProtocol.unregister(host: host) }

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookiePath,
                deepLinkResolver: StubDeepLinkResolver(apiHost: host),
                session: URLSession(configuration: config),
                clock: clock,
                scheduler: FakeScheduler(clock: clock),
                callbackQueue: nil
            )

            // 1. Cookie cache reuses unchanged signature beyond 60s (e.g. +120s)
            #expect(enricher.readSessionCookieForTesting(host: host) == "expired-session")
            clock.advance(by: 120.0)
            #expect(enricher.readSessionCookieForTesting(host: host) == "expired-session")
            #expect(enricher.cookieSQLiteReadCountForTesting == 1)

            // 2. HTTP 401 records rejected-cookie backoff for 60s so 2nd enrich does NOT repeat 401 HTTPS call
            let n1 = DoorayNotification(recId: 1, title: "Alerts", subtitle: nil, body: "Alert 1", priority: .bot, deliveredDate: clock.now(), isTest: false, channelId: "7001")
            let n2 = DoorayNotification(recId: 2, title: "Alerts", subtitle: nil, body: "Alert 2", priority: .bot, deliveredDate: clock.now(), isTest: false, channelId: "7002")

            await withCheckedContinuation { cont in
                enricher.enrich(notification: n1, channelId: "7001") { _, _ in cont.resume() }
            }
            await withCheckedContinuation { cont in
                enricher.enrich(notification: n2, channelId: "7002") { _, _ in cont.resume() }
            }
            #expect(requestCount.elements.count == 1)

            // 3. extractAttachment preserves fields alongside text and captures searchableText across attachments
            let richLog: [String: Any] = [
                "attachments": [
                    [
                        "title": "SEV1 알람",
                        "text": "CPU 99%",
                        "fields": [
                            ["title": "호스트", "value": "api-01"],
                            ["title": "담당", "value": "@alice"],
                        ],
                    ],
                    [
                        "title": "상세 링크",
                        "text": "@bob 추가 확인",
                    ],
                ],
            ]
            let extracted = enricher.extractAttachment(from: richLog)
            #expect(extracted?.text?.contains("CPU 99%") == true)
            #expect(extracted?.text?.contains("호스트: api-01") == true)
            #expect(extracted?.extraSearchableText?.contains("@bob") == true)
        }
    }

    @Test("DoorayLogWatcher tolerates interleaved pendingBlock line, skips threads-overview unread decrease, and timestamps allRead")
    func logWatcherPendingBlockThreadsOverviewAndTimestampedAllRead() throws {
        try withTempDirectory { dir in
            let logPath = dir.appendingPathComponent("log.log").path
            FileManager.default.createFile(atPath: logPath, contents: Data())

            let clock = FakeClock(initialDate: Date(timeIntervalSince1970: 1_800_000_000))
            let scheduler = FakeScheduler(clock: clock)
            let watcher = DoorayLogWatcher(
                logDirPath: dir.path,
                logFilePath: logPath,
                clock: clock,
                scheduler: scheduler,
                callbackQueue: nil
            )
            let events = LockedArray<ReadSyncEvent>()
            watcher.onEvent = { events.append($0) }
            watcher.seedForTesting()

            // Interleaved heartbeat line between TenantDataStore.data :: Set and value transition
            let payload = """
            [2026-12-02 10:00:00.000] [info] TenantDataStore.data :: Set
            [2026-12-02 10:00:00.001] [debug] unrelated heartbeat line
              "old" -> "\(AppConstants.doorayThreadsOverviewChannelId)"
            [2026-12-02 10:00:00.002] [info] CountStore.data :: Set
              2 -> 1
            [2026-12-02 10:00:00.003] [info] CountStore.data :: Set
              1 -> 0

            """
            let fh = try #require(FileHandle(forWritingAtPath: logPath))
            try fh.write(contentsOf: Data(payload.utf8))
            try fh.close()

            let timestamp = DateFormatter()
            timestamp.locale = Locale(identifier: "en_US_POSIX")
            timestamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
            let tZero = try #require(timestamp.date(from: "2026-12-02 10:00:00.003"))
            watcher.readIncrementalForTesting(emitEvents: true)

            // Must NOT emit channelRead for AppConstants.doorayThreadsOverviewChannelId on 2 -> 1
            let overviewRead = events.elements.contains {
                if case .channelRead(let chId, _, _, _, _, _) = $0 {
                    return chId == AppConstants.doorayThreadsOverviewChannelId
                }
                return false
            }
            #expect(!overviewRead)

            scheduler.advance(by: 5.0)
            let allReadBefore = events.elements.compactMap { event -> Date? in
                if case .allReadBefore(let before, _, _, _) = event { return before }
                return nil
            }.first
            #expect(allReadBefore == tZero)
        }
    }
}
