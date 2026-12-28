import DoorayBoardCore
import Foundation
import SQLite3
import Testing

enum FixtureProducts {
    private final class BundleMarker: NSObject {}

    static func directory() throws -> URL {
        // Swift Testing can load this bundle into a runner whose main bundle is elsewhere.
        let bundle = Bundle(for: BundleMarker.self).bundleURL
        try #require(bundle.pathExtension == "xctest", "Could not locate the loaded test bundle: \(bundle.path)")
        return bundle.deletingLastPathComponent()
    }

    static func executable(_ name: String) throws -> URL {
        let binary = try directory().appendingPathComponent(name)
        try #require(FileManager.default.isExecutableFile(atPath: binary.path), "Missing test executable: \(binary.path)")
        return binary
    }
}

func withTempDirectory(_ body: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("doorayboard-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try body(dir)
}

func withTempDirectoryAsync(_ body: (URL) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("doorayboard-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(dir)
}

func withTempSQLiteDB(at path: String, _ body: (OpaquePointer) -> Void) {
    var db: OpaquePointer?
    let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
    guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
        if let db { sqlite3_close(db) }
        return
    }
    defer { sqlite3_close(db) }
    body(db)
}

func execSQLite(_ db: OpaquePointer, _ sql: String) {
    _ = sqlite3_exec(db, sql, nil, nil, nil)
}

func makeNotifPlist(title: String, subtitle: String, body: String) -> Data {
    let payload: [String: Any] = [
        "req": [
            "titl": title,
            "subt": subtitle,
            "body": body,
        ],
    ]
    return (try? PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)) ?? Data()
}

func insertTestRecord(
    _ db: OpaquePointer,
    recId: Int64,
    appId: Int64,
    deliveredDate: Date,
    data: Data
) {
    let sql = "INSERT INTO record (rec_id, app_id, delivered_date, data) VALUES (?, ?, ?, ?)"
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
    defer { sqlite3_finalize(stmt) }
    sqlite3_bind_int64(stmt, 1, recId)
    sqlite3_bind_int64(stmt, 2, appId)
    sqlite3_bind_double(stmt, 3, deliveredDate.timeIntervalSinceReferenceDate)
    _ = data.withUnsafeBytes { rawBuf in
        sqlite3_bind_blob(stmt, 4, rawBuf.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    _ = sqlite3_step(stmt)
}

final class FakeClock: @unchecked Sendable, ClockPort, MonotonicClockPort {
    private let lock = NSLock()
    private var currentDate: Date
    private var elapsedTime: Duration = .zero

    init(initialDate: Date = Date(timeIntervalSince1970: 1_796_173_200)) {
        self.currentDate = initialDate
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return currentDate
    }

    func elapsed() -> Duration {
        lock.withLock { elapsedTime }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            currentDate = currentDate.addingTimeInterval(seconds)
            elapsedTime += .seconds(max(0, seconds))
        }
    }

    func set(_ date: Date) {
        lock.lock()
        currentDate = date
        lock.unlock()
    }
}

final class FakeScheduler: @unchecked Sendable, SchedulerPort {
    private final class Token: @unchecked Sendable, SchedulerToken {
        private let onCancel: @Sendable () -> Void

        init(onCancel: @escaping @Sendable () -> Void) {
            self.onCancel = onCancel
        }

        func cancel() {
            onCancel()
        }
    }

    struct Entry: Sendable {
        let id: UUID
        var fireAt: Date
        let interval: TimeInterval?
        let action: @Sendable () -> Void
        var isCancelled: Bool
    }

    private let lock = NSLock()
    private let clock: FakeClock
    private var entries: [Entry] = []
    private var _repeatingIntervals: [TimeInterval] = []

    init(clock: FakeClock) {
        self.clock = clock
    }

    var repeatingIntervals: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return _repeatingIntervals
    }

    @discardableResult
    func scheduleOnce(
        after delay: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken {
        let id = UUID()
        let entry = Entry(
            id: id,
            fireAt: clock.now().addingTimeInterval(max(0, delay)),
            interval: nil,
            action: action,
            isCancelled: false
        )
        lock.lock()
        entries.append(entry)
        lock.unlock()
        return Token { [weak self] in
            self?.cancel(id: id)
        }
    }

    @discardableResult
    func scheduleRepeating(
        interval: TimeInterval,
        action: @escaping @Sendable () -> Void
    ) -> any SchedulerToken {
        let id = UUID()
        let clamped = max(0.01, interval)
        let entry = Entry(
            id: id,
            fireAt: clock.now().addingTimeInterval(clamped),
            interval: clamped,
            action: action,
            isCancelled: false
        )
        lock.lock()
        entries.append(entry)
        _repeatingIntervals.append(clamped)
        lock.unlock()
        return Token { [weak self] in
            self?.cancel(id: id)
        }
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.filter { !$0.isCancelled }.count
    }

    /// Captures delivery before cancellation, modeling an action already handed to another queue.
    func nextOneShotAction() -> (@Sendable () -> Void)? {
        lock.withLock {
            entries.lazy.filter { !$0.isCancelled && $0.interval == nil }
                .min(by: { $0.fireAt < $1.fireAt })?.action
        }
    }

    /// `drain` runs after every fired action; pass the subject's queue flush when actions hop to another
    /// queue, otherwise later firings race the hopped work.
    func advance(by seconds: TimeInterval, drain: (() -> Void)? = nil) {
        let target = clock.now().addingTimeInterval(seconds)
        advance(to: target, drain: drain)
    }

    func advance(to targetDate: Date, drain: (() -> Void)? = nil) {
        while true {
            lock.lock()
            let nextIndex = entries.indices
                .filter { !entries[$0].isCancelled && entries[$0].fireAt <= targetDate }
                .min(by: { entries[$0].fireAt < entries[$1].fireAt })
            guard let idx = nextIndex else {
                lock.unlock()
                break
            }
            let item = entries[idx]
            if let interval = item.interval {
                entries[idx].fireAt = item.fireAt.addingTimeInterval(interval)
            } else {
                entries[idx].isCancelled = true
            }
            let fireTime = item.fireAt
            lock.unlock()

            // Overdue timers (clock moved without the scheduler) fire late at "now"; never rewind the clock.
            let untilFire = fireTime.timeIntervalSince(clock.now())
            if untilFire > 0 { clock.advance(by: untilFire) }
            item.action()
            drain?()
        }
        clock.advance(by: targetDate.timeIntervalSince(clock.now()))
    }

    private func cancel(id: UUID) {
        lock.lock()
        if let idx = entries.firstIndex(where: { $0.id == id }) {
            entries[idx].isCancelled = true
        }
        lock.unlock()
    }
}

final class InMemorySettingsStore: @unchecked Sendable, SettingsStorePort {
    private let lock = NSLock()
    private var snapshot: SettingsSnapshot

    init(initial: SettingsSnapshot = SettingsSnapshot()) {
        self.snapshot = initial
    }

    func load() -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func save(_ snapshot: SettingsSnapshot) {
        lock.lock()
        self.snapshot = snapshot
        lock.unlock()
    }

    @discardableResult
    func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
        lock.lock()
        mutate(&snapshot)
        let copy = snapshot
        lock.unlock()
        return copy
    }
}

final class StubLogger: @unchecked Sendable, LoggerPort {
    private let lock = NSLock()
    private var entries: [String] = []

    func log(_ event: LogEvent) {
        lock.withLock { entries.append(event.message) }
    }

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

func makeIsolatedUserDefaults() -> (suiteName: String, defaults: UserDefaults) {
    let suiteName = "io.github.ddangjin.dooray-board.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return (suiteName, defaults)
}

final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.lock()
        handlers[host] = handler
        lock.unlock()
    }

    static func unregister(host: String) {
        lock.lock()
        handlers.removeValue(forKey: host)
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let host = request.url?.host ?? ""
        Self.lock.lock()
        let handler = Self.handlers[host]
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

final class LockedArray<Element>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Element] = []

    var elements: [Element] {
        lock.withLock { storage }
    }

    var count: Int {
        lock.withLock { storage.count }
    }

    var isEmpty: Bool {
        lock.withLock { storage.isEmpty }
    }

    var last: Element? {
        lock.withLock { storage.last }
    }

    func append(_ element: Element) {
        lock.withLock { storage.append(element) }
    }

    func append(contentsOf newElements: [Element]) {
        lock.withLock { storage.append(contentsOf: newElements) }
    }

    func removeAll() {
        lock.withLock { storage.removeAll() }
    }
}

final class NoRedirectTestDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// A summary timeout that fires only when the test says so. A real deadline of a few hundred milliseconds
/// also expires for a healthy request when other tests keep the machine busy.
final class ManualTimeout: @unchecked Sendable {
    private let lock = NSLock()
    private var isDue = false
    private var waiter: CheckedContinuation<Void, any Error>?

    /// Expires the request in progress, even if its timer has not started waiting yet.
    func fire() {
        let waiter = lock.withLock {
            let waiter = self.waiter
            self.waiter = nil
            isDue = waiter == nil
            return waiter
        }
        waiter?.resume()
    }

    @Sendable func wait() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<Void, any Error>? = lock.withLock {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if isDue {
                        isDue = false
                        return .success(())
                    }
                    waiter = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = lock.withLock {
                let waiter = self.waiter
                self.waiter = nil
                return waiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

/// Holds an inference until its caller gives up on it.
func waitUntilCancelled() async throws -> Never {
    while true { try await Task.sleep(for: .seconds(3_600)) }
}
