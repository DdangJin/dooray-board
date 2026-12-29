@testable import DoorayBoardAdapters
import DoorayBoardCore
import Foundation
import Testing

struct ThreadSocketTests {
    @Test func parsesThreadChangesRoomMessagesAndOwnReadUpdates() {
        #expect(events(#"{"type":"channelLogCreate","content":{"channelId":"201","seq":12,"text":"private"}}"#) == [.message(channelId: "201", seq: 12)])
        #expect(events(#"{"type":"channelLogCreate","content":{"channelId":"201","parentChannelId":null}}"#) == [.message(channelId: "201")])
        #expect(events(#"{"type":"channel log","action":"create","content":{"channelId":"101","parentChannelId":"202","seq":"33"}}"#) == [.changed(channelId: "101", seq: 33)])
        #expect(events(#"{"type":"channelLogCreate","content":{"channelId":"101","parentChannelId":"202","seq":0}}"#) == [.changed(channelId: "101")])
        #expect(events(#"{"type":"channelCreate","contents":[{"channelId":"102","type":"thread"},{"channelId":"103","type":"group"}]}"#) == [.changed(channelId: "102")])
        #expect(events(#"{"type":"threadChannelMember","action":"join","contents":[{"channelId":"104","memberIds":["1","7"]},{"channelId":"105","memberIds":["8"]},{"channelId":"106"}]}"#) == [.changed(channelId: "104")])
        #expect(events(#"{"type":"channel member read seq update","contents":[{"channelId":"107","memberId":"7","readSeq":9223372036854775807},{"channelId":"108","memberId":"07","readSeq":30},{"channelId":"109","memberId":"7","readSeq":"25"}]}"#) == [.read(channelId: "107", through: .max), .read(channelId: "109", through: 25)])
    }

    @Test func logsOneReceiptPerThreadWithoutPayloadOrMemberIDs() {
        let logger = StubLogger()
        func receive(_ json: String) -> [ThreadSocketEvent] {
            ThreadSocket.decode(Data(json.utf8), memberId: "7", logger: logger).events
        }
        #expect(receive(#"{"type":"channelLogCreate","content":{"channelId":"101","text":"private"}}"#) == [.message(channelId: "101")])
        #expect(receive(#"{"type":"channelLogCreate","contents":[{"channelId":"102","parentChannelId":"101","text":"private","seq":3},{"channelId":"103","parentChannelId":"101","seq":4}]}"#).count == 2)
        #expect(receive(#"{"type":"threadChannelMemberLeave","content":{"channelId":"102","memberId":"8"}}"#).isEmpty)
        #expect(receive(#"{"type":"threadChannelMemberLeave","content":{"channelId":"102","memberId":"7"}}"#) == [.unfollowed(channelId: "102")])
        #expect(receive(#"{"type":"channelMemberReadSeqUpdate","content":{"channelId":"102","memberId":"7","readSeq":4}}"#).count == 1)
        #expect(logger.messages == [
            "[thread-socket-rx] level=info event=channelLogCreate seq=3 threadId=102",
            "[thread-socket-rx] level=info event=channelLogCreate seq=4 threadId=103",
            "[thread-socket-rx] level=info event=threadChannelMemberLeave threadId=102",
            "[thread-socket-rx] level=info event=channelMemberReadSeqUpdate channelId=102 readSeq=4",
        ])
    }

    @Test func ignoresMalformedFramesAndRowsWithoutLosingValidNeighbors() {
        #expect(events("not JSON").isEmpty)
        #expect(events(#"{"type":"channelLogCreate","action":null,"content":null,"contents":{"channelId":"101","parentChannelId":"202","seq":4}}"#) == [.changed(channelId: "101", seq: 4)])
        #expect(events(#"[{"type":"channelCreate","content":{"channelId":"101","type":"thread"}}]"#).isEmpty)
        #expect(events(#"{"type":"channelLogCreate","contents":[{"channelId":"101"},{"channelId":"102","parentChannelId":""},{"channelId":"103?x","parentChannelId":"200"},{"channelId":"１０４","parentChannelId":"200"},{"channelId":105,"parentChannelId":"200"},null,{"channelId":"106","parentChannelId":"200"}]}"#) == [.message(channelId: "101"), .changed(channelId: "106")])
        #expect(events(#"{"type":"channelMemberReadSeqUpdate","contents":[{"channelId":"110","memberId":"7","readSeq":true},{"channelId":"111","memberId":"7","readSeq":1.5},{"channelId":"112","memberId":"7","readSeq":9223372036854775808},{"channelId":"113","memberId":"7","readSeq":-1},{"channelId":"114","memberId":"7","seq":10}]}"#).isEmpty)
    }

    @Test func recognizesOnlyPongEnvelopesAsHeartbeatReplies() {
        #expect(ThreadSocket.decode(Data(#"{"type":"pong"}"#.utf8), memberId: "7").pong)
        #expect(!ThreadSocket.decode(Data(#"{"type":"ping","content":{"type":"pong"}}"#.utf8), memberId: "7").pong)
    }

    @Test(.timeLimit(.minutes(1))) func rejectedHandshakeLogsRetryWithoutRequestDetails() async throws {
        let logger = StubLogger()
        let (delays, waits) = AsyncStream<Duration>.makeStream()
        let (hold, release) = AsyncStream<Void>.makeStream()
        let socket = ThreadSocket(logger: logger, authorize: {
            var request = URLRequest(url: URL(string: "https://example.invalid/private?token=private-value")!)
            request.setValue("SESSION=private-cookie", forHTTPHeaderField: "Cookie")
            return (request, "543210")
        }, sleep: { delay in
            waits.yield(delay)
            var iterator = hold.makeAsyncIterator()
            _ = await iterator.next()
        })
        defer { release.finish(); socket.stop() }
        let events = LockedArray<ThreadSocketEvent>()
        socket.start { events.append($0) }
        var iterator = delays.makeAsyncIterator()
        let delay = try #require(await iterator.next())
        socket.stop()
        socket.stop()
        #expect(delay == .seconds(1))
        #expect(events.elements == [.connectFailed])
        #expect(logger.messages == [
            "[thread-socket] level=info event=connecting",
            "[thread-socket] level=warning event=connectFailed reason=authorization retrySeconds=1",
            "[thread-socket] level=info event=stopped",
        ])
    }

    @Test(.timeLimit(.minutes(1))) func retriesWithFreshAuthorizationAndCancelsPendingBackoffOnStop() async throws {
        let (retries, waits) = AsyncStream<Retry>.makeStream()
        let (cancellations, cancelled) = AsyncStream<Void>.makeStream()
        let authorizationCount = LockedBox(0)
        let socket = ThreadSocket(authorize: {
            authorizationCount.withLock { $0 += 1 }
            return nil
        }, sleep: { delay in
            let (release, resume) = AsyncStream<Void>.makeStream()
            waits.yield(Retry(delay: delay, resume: resume))
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled { cancelled.yield(()) }
        })
        defer { socket.stop() }
        // Each failed attempt is reported once, and nothing else is.
        let events = LockedArray<ThreadSocketEvent>()
        socket.start { events.append($0) }

        var iterator = retries.makeAsyncIterator()
        for (attempt, delay) in [1, 2, 4, 8, 16, 32, 60, 60].enumerated() {
            let retry = try #require(await iterator.next())
            #expect(retry.delay == .seconds(delay))
            #expect(authorizationCount.value == attempt + 1)
            #expect(events.elements == Array(repeating: .connectFailed, count: attempt + 1))
            retry.resume.yield(())
        }
        _ = try #require(await iterator.next())
        socket.stop()
        var cancellation = cancellations.makeAsyncIterator()
        _ = try #require(await cancellation.next())
        #expect(events.elements == Array(repeating: .connectFailed, count: 9))

        let restartedEvents = LockedArray<ThreadSocketEvent>()
        socket.start { restartedEvents.append($0) }
        let restarted = try #require(await iterator.next())
        #expect(restarted.delay == .seconds(1))
        #expect(restartedEvents.elements == [.connectFailed])
        #expect(events.elements.count == 9)
    }

    @Test(.timeLimit(.minutes(1))) func stopCancelsInFlightAuthorization() async throws {
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (cancellations, cancelled) = AsyncStream<Void>.makeStream()
        let (blockedAuthorization, unblock) = AsyncStream<Void>.makeStream()
        let socket = ThreadSocket(authorize: {
            started.yield(())
            var iterator = blockedAuthorization.makeAsyncIterator()
            _ = await iterator.next()
            if Task.isCancelled { cancelled.yield(()) }
            return nil
        })
        defer {
            socket.stop()
            unblock.finish()
        }
        socket.start { _ in Issue.record("A cancelled authorization cannot emit socket events") }
        var start = starts.makeAsyncIterator()
        _ = try #require(await start.next())
        socket.stop()
        var cancellation = cancellations.makeAsyncIterator()
        _ = try #require(await cancellation.next())
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func heldAuthorizationTerminatesOnce(retryAfterRotation: Bool, watchdogFirst: Bool) async throws {
        try await withTempDirectoryAsync { directory in
            let host = "held-authorization-\(UUID().uuidString.lowercased()).example.invalid"
            let cookieDB = directory.appendingPathComponent("Cookies")
            let replacement = directory.appendingPathComponent("replacement.sqlite")
            func makeFixture(at url: URL, value: String) {
                withTempSQLiteDB(at: url.path) { db in
                    execSQLite(db, "CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, last_access_utc INTEGER, creation_utc INTEGER);")
                    execSQLite(db, "INSERT INTO cookies VALUES ('\(host)', 'SESSION', '\(value)', 100, 100);")
                }
            }
            makeFixture(at: cookieDB, value: "fixture-a")
            if retryAfterRotation { makeFixture(at: replacement, value: "fixture-b") }

            let (events, observe) = AsyncStream<AuthorizationEvent>.makeStream()
            let requests = LockedBox(0)
            HeldAuthorizationProtocol.observers.withLock {
                $0[host] = .init(events: observe, rejectFirst: {
                    let attempt = requests.withLock { count in
                        count += 1
                        return count
                    }
                    guard retryAfterRotation, attempt == 1 else { return false }
                    try FileManager.default.removeItem(at: cookieDB)
                    try FileManager.default.moveItem(at: replacement, to: cookieDB)
                    return true
                })
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [HeldAuthorizationProtocol.self]
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 30
            let session = URLSession(configuration: configuration)
            let clock = FakeClock()
            let scheduler = AuthorizationScheduler(clock: clock)
            let logger = StubLogger()
            let enricher = DoorayAttachmentEnricher(
                cookieDBPath: cookieDB.path, deepLinkResolver: AuthorizationResolver(apiHost: host),
                session: session, clock: clock, scheduler: scheduler, logger: logger, callbackQueue: nil
            )
            let socket = ThreadSocket(authorize: {
                await withTaskCancellationHandler {
                    let result = await enricher.authorizeThreadSocket()
                    observe.yield(.completed(cancelled: Task.isCancelled, authorized: result != nil))
                    return result
                } onCancel: {
                    observe.yield(.taskCancelled)
                }
            }, sleep: { _ in
                // Do not let timeout-triggered socket backoff start a new request in this test.
                let (hold, release) = AsyncStream<Void>.makeStream()
                var iterator = hold.makeAsyncIterator()
                _ = await iterator.next()
                release.finish()
            })
            defer {
                socket.stop()
                session.invalidateAndCancel()
                observe.finish()
                HeldAuthorizationProtocol.observers.withLock { $0[host] = nil }
            }

            socket.start { event in
                if event != .connectFailed { Issue.record("Held authorization must not reach WebSocket transport") }
            }
            var iterator = events.makeAsyncIterator()
            try #require(await iterator.next() == .requestStarted)
            #expect(requests.value == (retryAfterRotation ? 2 : 1))
            let inFlightWatchdog = try #require(scheduler.lastWatchdog.value)
            if watchdogFirst {
                scheduler.scheduler.advance(by: 6.5)
            } else {
                socket.stop()
            }

            let deadline = Task {
                try await Task.sleep(for: .seconds(30))
                observe.yield(.deadline)
            }
            defer { deadline.cancel() }
            let completion = AuthorizationEvent.completed(cancelled: !watchdogFirst, authorized: false)
            var expected: Set<AuthorizationEvent> = [.transportStopped, completion]
            if !watchdogFirst { expected.insert(.taskCancelled) }
            var observed: Set<AuthorizationEvent> = []
            while !observed.isSuperset(of: expected) {
                let event = try #require(await iterator.next())
                if event == .deadline { break }
                observed.insert(event)
            }
            if watchdogFirst {
                #expect(observed.contains(.transportStopped), "The watchdog must cancel the held URLSession request")
                #expect(observed.contains(completion), "The watchdog must complete authorization")
            } else {
                #expect(observed.contains(.taskCancelled))
                #expect(observed.contains(.transportStopped), "stop() must cancel the held URLSession request")
                #expect(observed.contains(completion), "Cancelled authorization must complete without waiting for the watchdog")
            }
            socket.stop()
            #expect(scheduler.scheduler.pendingCount == 0)
            // Simulate a watchdog handler that had already been dequeued when the request ended.
            inFlightWatchdog()
            #expect(logger.messages.filter { $0.contains("reason=timeout") }.count == (watchdogFirst ? 1 : 0))
            #expect(requests.value == (retryAfterRotation ? 2 : 1))
        }
    }

    private struct AuthorizationScheduler: SchedulerPort {
        let scheduler: FakeScheduler
        let lastWatchdog = LockedBox<(@Sendable () -> Void)?>(nil)

        init(clock: FakeClock) {
            scheduler = FakeScheduler(clock: clock)
        }

        func scheduleOnce(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            lastWatchdog.withLock { $0 = action }
            return scheduler.scheduleOnce(after: delay, action: action)
        }

        func scheduleRepeating(interval: TimeInterval, action: @escaping @Sendable () -> Void) -> any SchedulerToken {
            scheduler.scheduleRepeating(interval: interval, action: action)
        }
    }

    private enum AuthorizationEvent: Hashable, Sendable {
        case requestStarted, taskCancelled, transportStopped, deadline
        case completed(cancelled: Bool, authorized: Bool)
    }

    private struct AuthorizationResolver: DeepLinkResolverPort {
        let apiHost: String?
        func buildChannelURL(channelId: String?, memberId: String?) -> URL? { nil }
    }

    private final class HeldAuthorizationProtocol: URLProtocol {
        struct Observer: Sendable {
            let events: AsyncStream<AuthorizationEvent>.Continuation
            let rejectFirst: @Sendable () throws -> Bool
        }

        static let observers = LockedBox([String: Observer]())
        private let isHeld = LockedBox(false)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let host = url.host, let observer = Self.observers.value[host] else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
                return
            }
            #expect(request.httpMethod == "GET")
            #expect(url.path == "/messenger/v1/api/members/me")
            do {
                if try observer.rejectFirst() {
                    let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
            } catch {
                Issue.record("Could not rotate the synthetic authorization fixture")
                client?.urlProtocol(self, didFailWithError: error)
                observer.events.finish()
                return
            }
            isHeld.withLock { $0 = true }
            observer.events.yield(.requestStarted)
            // Deliberately never send HTTP headers, a body, or a completion.
        }

        override func stopLoading() {
            guard isHeld.value, let host = request.url?.host else { return }
            Self.observers.value[host]?.events.yield(.transportStopped)
        }
    }

    private struct Retry: Sendable {
        let delay: Duration
        let resume: AsyncStream<Void>.Continuation
    }

    private func events(_ json: String) -> [ThreadSocketEvent] {
        ThreadSocket.decode(Data(json.utf8), memberId: "7").events
    }

    @Test(.timeLimit(.minutes(1)))
    func liveWebSocketLifecycleHandshakeHeartbeatPongResetAndDisconnect() async throws {
        let logger = StubLogger()
        let (transportStream, transportSink) = AsyncStream<FakeTransport>.makeStream()
        let (timerStream, timerSink) = AsyncStream<FakeHeartbeatTimer>.makeStream()
        let (retries, retrySink) = AsyncStream<Retry>.makeStream()
        let (eventsStream, eventSink) = AsyncStream<ThreadSocketEvent>.makeStream()

        let socket = ThreadSocket(
            logger: logger,
            authorize: {
                (URLRequest(url: URL(string: "wss://edge.example.invalid/ws")!), "7")
            },
            sleep: { delay in
                let (release, resume) = AsyncStream<Void>.makeStream()
                retrySink.yield(Retry(delay: delay, resume: resume))
                var iter = release.makeAsyncIterator()
                _ = await iter.next()
            },
            transportFactory: { _, onOpen, onClose in
                let t = FakeTransport(onOpen: onOpen, onClose: onClose)
                transportSink.yield(t)
                return t
            },
            heartbeatFactory: { _ in
                let timer = FakeHeartbeatTimer()
                timerSink.yield(timer)
                return timer
            }
        )
        defer {
            transportSink.finish()
            timerSink.finish()
            retrySink.finish()
            eventSink.finish()
            socket.stop()
        }

        let received = LockedArray<ThreadSocketEvent>()
        socket.start { event in
            received.append(event)
            eventSink.yield(event)
        }

        var transportIter = transportStream.makeAsyncIterator()
        var timerIter = timerStream.makeAsyncIterator()
        var retryIter = retries.makeAsyncIterator()
        var eventIter = eventsStream.makeAsyncIterator()

        // 1. Handshake timeout on first connection (before didOpen) -> .connectFailed, retrySeconds doubles to 2, no .disconnected
        let t1 = try #require(await transportIter.next())
        let h1 = try #require(await timerIter.next())
        try await t1.waitUntilResumed()
        h1.fire()
        #expect(await eventIter.next() == .connectFailed)
        let retry1 = try #require(await retryIter.next())
        #expect(retry1.delay == .seconds(1))
        #expect(t1.isCancelled)
        #expect(h1.isCancelled)
        retry1.resume.yield(())

        // 2. Second connection opens -> .connected(memberId: "7"), sends ping, receives pong (resets retrySeconds = 1)
        let t2 = try #require(await transportIter.next())
        let h2 = try #require(await timerIter.next())
        try await t2.waitUntilResumed()
        t2.triggerOpen()
        #expect(await eventIter.next() == .connected(memberId: "7"))
        #expect(h2.repeatingInterval == .seconds(10))

        // Heartbeat sends ping; pong clears awaitingPong and resets retrySeconds back to 1.
        h2.fire()
        let pingText = try await t2.waitForSentText()
        #expect(pingText == #"{"type":"ping"}"#)
        t2.deliverReceive(.success(.string(#"{"type":"pong"}"#)))
        // Verify a frame passes after pong too.
        t2.deliverReceive(.success(.string(#"{"type":"channelLogCreate","content":{"channelId":"201","seq":9}}"#)))
        #expect(await eventIter.next() == .message(channelId: "201", seq: 9))

        // Next heartbeat with no pong -> pongTimeout -> .disconnected & retrySeconds == 1 (was reset by pong!).
        h2.fire()
        _ = try await t2.waitForSentText(count: 2)
        h2.fire()
        #expect(await eventIter.next() == .disconnected)
        let retry2 = try #require(await retryIter.next())
        #expect(retry2.delay == .seconds(1))
        retry2.resume.yield(())

        // 3. Third connection: send failure triggers .disconnected and backoff to 2s.
        let t3 = try #require(await transportIter.next())
        let h3 = try #require(await timerIter.next())
        try await t3.waitUntilResumed()
        t3.triggerOpen()
        #expect(await eventIter.next() == .connected(memberId: "7"))
        t3.failNextSend(URLError(.cannotWriteToFile))
        h3.fire()
        #expect(await eventIter.next() == .disconnected)
        let retry3 = try #require(await retryIter.next())
        #expect(retry3.delay == .seconds(2))
        retry3.resume.yield(())

        // 4. Fourth connection: receive error -> .disconnected, and stale callbacks from old connection are ignored after stop().
        let t4 = try #require(await transportIter.next())
        try await t4.waitUntilResumed()
        t4.triggerOpen()
        #expect(await eventIter.next() == .connected(memberId: "7"))
        t4.deliverReceive(.failure(URLError(.networkConnectionLost)))
        #expect(await eventIter.next() == .disconnected)
        let retry4 = try #require(await retryIter.next())
        #expect(retry4.delay == .seconds(4))

        socket.stop()
        // Stale callbacks from t1/t2/t4/h2 after stop() must not emit events.
        t1.triggerOpen()
        t2.triggerClose()
        t4.deliverReceive(.success(.string(#"{"type":"channelLogCreate","content":{"channelId":"999","seq":1}}"#)))
        h2.fire()
        // Only the attempt that never opened failed to connect; every open connection ended with .disconnected alone.
        #expect(received.elements == [
            .connectFailed, .connected(memberId: "7"), .message(channelId: "201", seq: 9), .disconnected,
            .connected(memberId: "7"), .disconnected, .connected(memberId: "7"), .disconnected,
        ])
        #expect(logger.messages.contains { $0.contains("reason=handshakeTimeout") })
        #expect(logger.messages.contains { $0.contains("reason=pongTimeout") })
        #expect(logger.messages.contains { $0.contains("reason=send") })
        #expect(logger.messages.contains { $0.contains("reason=receive") })
    }

    private final class FakeTransport: ThreadSocketConnectionTransport, @unchecked Sendable {
        let onOpen: @Sendable () -> Void
        let onClose: @Sendable () -> Void
        private let lock = NSLock()
        private var resumed = false
        private var resumeWaiters: [CheckedContinuation<Void, Never>] = []
        private var pendingReceive: (@Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void)?
        private var queuedReceives: [Result<URLSessionWebSocketTask.Message, any Error>] = []
        private var sentTexts: [String] = []
        private var sendWaiters: [(Int, CheckedContinuation<String, Never>)] = []
        private var nextSendError: (any Error)?
        private(set) var isCancelled = false
        var httpStatusCode: Int? { 101 }

        init(onOpen: @escaping @Sendable () -> Void, onClose: @escaping @Sendable () -> Void) {
            self.onOpen = onOpen
            self.onClose = onClose
        }

        func resume() {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                resumed = true
                let copy = resumeWaiters
                resumeWaiters.removeAll()
                return copy
            }
            waiters.forEach { $0.resume() }
        }

        func waitUntilResumed() async throws {
            let already = lock.withLock { resumed }
            if already { return }
            await withCheckedContinuation { cont in
                let shouldResume = lock.withLock {
                    if resumed { return true }
                    resumeWaiters.append(cont)
                    return false
                }
                if shouldResume { cont.resume() }
            }
        }

        func triggerOpen() { onOpen() }
        func triggerClose() { onClose() }

        func failNextSend(_ error: any Error) {
            lock.withLock { nextSendError = error }
        }

        func sendText(_ text: String, completion: @escaping @Sendable ((any Error)?) -> Void) {
            let (err, satisfied): ((any Error)?, [CheckedContinuation<String, Never>]) = lock.withLock {
                let err = nextSendError
                nextSendError = nil
                sentTexts.append(text)
                let count = sentTexts.count
                let ready = sendWaiters.filter { $0.0 <= count }.map(\.1)
                sendWaiters.removeAll { $0.0 <= count }
                return (err, ready)
            }
            satisfied.forEach { $0.resume(returning: text) }
            completion(err)
        }

        func waitForSentText(count: Int = 1) async throws -> String {
            if let existing = lock.withLock({ sentTexts.count >= count ? sentTexts[count - 1] : nil }) {
                return existing
            }
            return await withCheckedContinuation { cont in
                let existing: String? = lock.withLock {
                    if sentTexts.count >= count { return sentTexts[count - 1] }
                    sendWaiters.append((count, cont))
                    return nil
                }
                if let existing { cont.resume(returning: existing) }
            }
        }

        func receive(completion: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void) {
            let queued: Result<URLSessionWebSocketTask.Message, any Error>? = lock.withLock {
                if !queuedReceives.isEmpty { return queuedReceives.removeFirst() }
                pendingReceive = completion
                return nil
            }
            if let queued { completion(queued) }
        }

        func deliverReceive(_ result: Result<URLSessionWebSocketTask.Message, any Error>) {
            let handler: (@Sendable (Result<URLSessionWebSocketTask.Message, any Error>) -> Void)? = lock.withLock {
                if let pending = pendingReceive {
                    pendingReceive = nil
                    return pending
                }
                queuedReceives.append(result)
                return nil
            }
            handler?(result)
        }

        func cancel() {
            lock.withLock { isCancelled = true }
        }
    }

    private final class FakeHeartbeatTimer: ThreadSocketHeartbeatTimer, @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable () -> Void)?
        private(set) var repeatingInterval: DispatchTimeInterval?
        private(set) var isCancelled = false

        func setEventHandler(_ handler: @escaping @Sendable () -> Void) {
            lock.withLock { self.handler = handler }
        }

        func schedule(deadline: DispatchTime, repeating: DispatchTimeInterval?) {
            lock.withLock { self.repeatingInterval = repeating }
        }

        func resume() {}

        func fire() {
            let cb = lock.withLock { isCancelled ? nil : handler }
            cb?()
        }

        func cancel() {
            lock.withLock {
                isCancelled = true
                handler = nil
            }
        }
    }
}
