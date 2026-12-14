import Darwin
import DoorayBoardCore
import Foundation
import SQLite3

public final class UserNotedWatcher: @unchecked Sendable, NotificationWatcherPort {
    public typealias NotificationFactory = @Sendable (
        _ recId: Int64,
        _ title: String,
        _ subtitle: String?,
        _ body: String,
        _ deliveredDate: Date
    ) -> DoorayNotification

    private struct FileSignature: Equatable {
        let db: StatSnapshot
        let wal: StatSnapshot

        static func capture(dbPath: String, walPath: String) -> FileSignature {
            FileSignature(
                db: StatSnapshot.capture(path: dbPath),
                wal: StatSnapshot.capture(path: walPath)
            )
        }
    }

    private enum SQLiteQueryError: Error {
        case code(Int32, String)
    }

    private let dbDirPath: String
    private let dbPath: String
    private let walPath: String
    private let clock: any ClockPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?
    private let notificationFactory: NotificationFactory
    private let busyTimeoutMs: Int32

    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.watcher", qos: .utility)
    private let watchQueueKey = DispatchSpecificKey<Bool>()
    private lazy var dirMonitor = DirectoryEventMonitor(
        path: dbDirPath,
        queue: watchQueue,
        onEvent: { [weak self] in
            self?.handleDirectoryEvent()
        },
        onOpenFailure: { [weak self] err in
            self?.logger?.log("[watcher] unable to open db2 dir for kqueue watch (errno=\(err)); relying on timer polling")
        }
    )
    private lazy var walMonitor = FileEventMonitor(
        path: walPath,
        queue: watchQueue,
        onEvent: { [weak self] in
            self?.handleDirectoryEvent()
        }
    )

    private var pollToken: (any SchedulerToken)?
    private var busyRetryToken: (any SchedulerToken)?
    private var busyRetryCount = 0
    private var kqueueDebounceWorkItem: DispatchWorkItem?
    private var lastSignature: FileSignature?
    private var isUsingKqueueMode = false
    private var lastDbInode: UInt64 = 0
    private var lastRetryDate: Date = .distantPast
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var initialized = false
    private var shouldEmitOnFirstInit = false
    private var appId: Int64?
    private var lastSeenRecId: Int64 = 0
    private let settingsStore: (any SettingsStorePort)?
    private var currentBatchMentionRule: MentionRule?

    private let maxRecentNotifications = 20
    private let statusLock = NSLock()
    private var _status: WatcherStatus = .initializing
    private var _onEvent: (@Sendable (NotificationFeedEvent) -> Void)?
    private var _latestNotification: DoorayNotification?
    private var _recentNotifications: [DoorayNotification] = []

    public var currentStatus: WatcherStatus {
        statusLock.lock()
        defer { statusLock.unlock() }
        return _status
    }

    public var latestNotification: DoorayNotification? {
        statusLock.lock()
        defer { statusLock.unlock() }
        return _latestNotification
    }

    public var recentNotifications: [DoorayNotification] {
        statusLock.lock()
        defer { statusLock.unlock() }
        return _recentNotifications
    }

    public var onEvent: (@Sendable (NotificationFeedEvent) -> Void)? {
        get {
            statusLock.lock()
            defer { statusLock.unlock() }
            return _onEvent
        }
        set {
            statusLock.lock()
            _onEvent = newValue
            statusLock.unlock()
        }
    }

    public init(
        dbDirPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.userNotedDBDirRelativePath),
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        settingsStore: (any SettingsStorePort)? = nil,
        busyTimeoutMs: Int32 = 500,
        notificationFactory: NotificationFactory? = nil
    ) {
        self.dbDirPath = dbDirPath
        self.dbPath = dbDirPath + "/db"
        self.walPath = self.dbPath + "-wal"
        self.clock = clock
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.settingsStore = settingsStore
        self.busyTimeoutMs = max(1, busyTimeoutMs)
        self.watchQueue.setSpecific(key: watchQueueKey, value: true)
        if let notificationFactory {
            self.notificationFactory = notificationFactory
        } else {
            self.notificationFactory = { recId, title, subtitle, body, deliveredDate in
                let rule = settingsStore?.load().mentionRule ?? MentionRule()
                return NotificationClassifier.makeNotification(
                    recId: recId,
                    title: title,
                    subtitle: subtitle,
                    body: body,
                    deliveredDate: deliveredDate,
                    isTest: false,
                    rule: rule
                )
            }
        }
        self.usesCustomFactory = (notificationFactory != nil)
        self.scheduler = scheduler ?? DispatchScheduler(queue: watchQueue)
    }

    private let usesCustomFactory: Bool

    deinit {
        stopLocked()
    }

    public func pollOnceForTesting(force: Bool = true) {
        watchQueue.sync {
            self.checkNow(force: force)
        }
    }

    public var isUsingKqueueModeForTesting: Bool {
        watchQueue.sync { isUsingKqueueMode }
    }

    public func syncForTesting() {
        watchQueue.sync {}
    }

    public func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.lastRetryDate = self.clock.now()
            self.dirMonitor.start()
            self.walMonitor.start()
            self.checkNow(force: true)
            self.schedulePollTimerLocked()
        }
    }

    public func stop() {
        watchQueue.sync {
            self.stopLocked()
        }
    }

    private func stopLocked() {
        isRunning = false
        kqueueDebounceWorkItem?.cancel()
        kqueueDebounceWorkItem = nil
        busyRetryToken?.cancel()
        busyRetryToken = nil
        busyRetryCount = 0
        pollToken?.cancel()
        pollToken = nil
        walMonitor.stop()
        dirMonitor.stop()
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isDisplaySleeping != sleeping else { return }
            self.isDisplaySleeping = sleeping
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
            if !sleeping {
                self.checkNow(force: false)
            }
        }
    }

    public func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
        }
    }

    private func setStatus(_ newValue: WatcherStatus) {
        statusLock.lock()
        let oldValue = _status
        let changed = (oldValue != newValue)
        _status = newValue
        statusLock.unlock()
        guard changed else { return }
        if case .watching(let oldAppId, _) = oldValue,
           case .watching(let newAppId, _) = newValue,
           oldAppId == newAppId {
            return
        }
        logger?.log("[watcher] status -> \(newValue)")
        if isRunning && oldValue.isHealthy != newValue.isHealthy {
            schedulePollTimerLocked()
        }
        emit(.statusChanged(newValue))
    }

    private func emit(_ event: NotificationFeedEvent) {
        statusLock.lock()
        let handler = _onEvent
        statusLock.unlock()
        guard let handler else { return }
        if let callbackQueue {
            callbackQueue.async {
                handler(event)
            }
        } else {
            handler(event)
        }
    }

    private func handleDirectoryEvent() {
        guard isRunning else { return }
        if !currentStatus.isHealthy {
            let now = clock.now()
            guard now.timeIntervalSince(lastRetryDate) >= 3.0 else { return }
            lastRetryDate = now
            checkNow(force: true)
            return
        }
        if kqueueDebounceWorkItem != nil {
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.kqueueDebounceWorkItem = nil
            self.checkNow(force: false)
        }
        kqueueDebounceWorkItem = item
        watchQueue.asyncAfter(deadline: .now() + 0.06, execute: item)
    }

    private func schedulePollTimerLocked() {
        pollToken?.cancel()
        pollToken = nil
        guard isRunning else { return }
        let walExists = StatSnapshot.capture(path: walPath).exists
        let hasKqueue = currentStatus.isHealthy && dirMonitor.isWatching && (walMonitor.isWatching || !walExists)
        isUsingKqueueMode = hasKqueue
        if isDisplaySleeping && hasKqueue {
            return
        }
        let interval: TimeInterval
        if hasKqueue {
            interval = isLowPowerMode ? 30.0 : 15.0
        } else {
            interval = isDisplaySleeping ? 6.0 : (isLowPowerMode ? 4.0 : 2.0)
        }
        pollToken = scheduler.scheduleRepeating(interval: interval) { [weak self] in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.watchQueueKey) == true {
                self.timerTick()
            } else {
                self.watchQueue.async { [weak self] in
                    self?.timerTick()
                }
            }
        }
    }

    private func timerTick() {
        guard isRunning else { return }
        if !currentStatus.isHealthy {
            let now = clock.now()
            if now.timeIntervalSince(lastRetryDate) >= 3.0 {
                lastRetryDate = now
                checkNow(force: true)
            }
            return
        }
        refreshKqueueMonitorsAndTimerIfNeededLocked()
        checkNow(force: false)
    }

    private func refreshKqueueMonitorsAndTimerIfNeededLocked() {
        if !dirMonitor.isWatching {
            dirMonitor.ensureWatching()
        }
        let walExists = StatSnapshot.capture(path: walPath).exists
        if walExists && !walMonitor.isWatching {
            walMonitor.ensureWatching()
        }
        let nowKqueue = currentStatus.isHealthy && dirMonitor.isWatching && (walMonitor.isWatching || !walExists)
        if nowKqueue != isUsingKqueueMode {
            schedulePollTimerLocked()
        }
    }

    private func checkNow(force: Bool) {
        refreshKqueueMonitorsAndTimerIfNeededLocked()
        let sig = FileSignature.capture(dbPath: dbPath, walPath: walPath)
        if sig.db.exists {
            if lastDbInode != 0 && sig.db.inode != lastDbInode {
                appId = nil
                initialized = false
                shouldEmitOnFirstInit = true
                lastSeenRecId = 0
                walMonitor.reset()
                logger?.log("[watcher] DB inode changed (\(lastDbInode) -> \(sig.db.inode)); re-resolving app_id")
            }
            lastDbInode = sig.db.inode
        }
        if !force, let lastSignature, sig == lastSignature {
            return
        }

        // Pre-check POSIX readability to distinguish TCC denial cleanly without bypassing TCC.
        if access(dbPath, R_OK) != 0 {
            let err = errno
            lastSignature = nil
            if err == EPERM || err == EACCES {
                setStatus(.permissionDenied(rc: SQLITE_CANTOPEN))
            } else {
                setStatus(.error("DB 파일 접근 실패 (errno=\(err))"))
            }
            return
        }

        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db else {
            let rc = openRC
            if let db { sqlite3_close(db) }
            lastSignature = nil
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
                setStatus(.permissionDenied(rc: rc))
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                logger?.log("[watcher] SQLite open busy/locked (rc=\(rc)), scheduling short retry")
                scheduleBusyRetryLocked()
            } else {
                setStatus(.error("SQLite open rc=\(rc)"))
            }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, busyTimeoutMs)

        let resolvedAppId: Int64
        if let existing = appId {
            resolvedAppId = existing
        } else {
            switch queryAppId(db: db) {
            case .success(let found?):
                appId = found
                resolvedAppId = found
            case .success(nil):
                shouldEmitOnFirstInit = true
                lastSignature = sig
                setStatus(.appNotFound)
                return
            case .failure(let err):
                handleSQLiteError(err)
                return
            }
        }

        if !initialized {
            if shouldEmitOnFirstInit {
                lastSeenRecId = 0
                initialized = true
                shouldEmitOnFirstInit = false
                if !dirMonitor.isWatching {
                    dirMonitor.ensureWatching()
                }
                setStatus(.watching(appId: resolvedAppId, lastRecId: 0))
                refreshKqueueMonitorsAndTimerIfNeededLocked()
                logger?.log("[watcher] DB recovered: app_id=\(resolvedAppId); emitting newly arrived notification(s)")
            } else {
                switch queryMaxRecId(db: db, appId: resolvedAppId) {
                case .success(let maxId):
                    lastSeenRecId = maxId
                    let recent = queryRecentNotifications(db: db, appId: resolvedAppId, limit: maxRecentNotifications)
                    statusLock.lock()
                    _recentNotifications = recent
                    _latestNotification = recent.first
                    statusLock.unlock()
                    initialized = true
                    lastSignature = sig
                    if !dirMonitor.isWatching {
                        dirMonitor.ensureWatching()
                    }
                    setStatus(.watching(appId: resolvedAppId, lastRecId: lastSeenRecId))
                    logger?.log("[watcher] DB access OK: app_id=\(resolvedAppId), initial lastSeenRecId=\(lastSeenRecId)")
                case .failure(let err):
                    handleSQLiteError(err)
                }
                return
            }
        }

        switch queryMaxRecId(db: db, appId: resolvedAppId) {
        case .success(let maxId):
            if maxId < lastSeenRecId {
                logger?.log("[watcher] DB rec_id decreased (\(maxId) < \(lastSeenRecId)), resetting cursor")
                lastSeenRecId = maxId
                lastSignature = sig
                setStatus(.watching(appId: resolvedAppId, lastRecId: lastSeenRecId))
                return
            }
            if maxId == lastSeenRecId {
                lastSignature = sig
                setStatus(.watching(appId: resolvedAppId, lastRecId: lastSeenRecId))
                return
            }
        case .failure(let err):
            handleSQLiteError(err)
            return
        }

        switch queryNewNotifications(db: db, appId: resolvedAppId, afterRecId: lastSeenRecId) {
        case .success(let result):
            if result.highestRecId > lastSeenRecId {
                lastSeenRecId = result.highestRecId
            }
            busyRetryToken?.cancel()
            busyRetryToken = nil
            busyRetryCount = 0
            lastSignature = sig
            setStatus(.watching(appId: resolvedAppId, lastRecId: lastSeenRecId))
            let items = result.items
            guard !items.isEmpty else { return }

            let capped = items.count > 20 ? Array(items.suffix(20)) : items
            logger?.log("[watcher] detected \(items.count) new Dooray notification(s), emitting \(capped.count)")
            recordRecentNotifications(capped)
            emit(.notifications(capped))
        case .failure(let err):
            handleSQLiteError(err)
        }
    }

    private func handleSQLiteError(_ error: SQLiteQueryError) {
        lastSignature = nil
        switch error {
        case .code(let rc, let msg):
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
                setStatus(.permissionDenied(rc: rc))
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                logger?.log("[watcher] SQLite busy/locked (rc=\(rc)), scheduling short retry")
                scheduleBusyRetryLocked()
            } else {
                setStatus(.error("SQLite rc=\(rc): \(msg)"))
            }
        }
    }

    private func scheduleBusyRetryLocked() {
        guard isRunning, busyRetryToken == nil, busyRetryCount < 3 else { return }
        busyRetryCount += 1
        let delay = 0.5 * Double(busyRetryCount)
        busyRetryToken = scheduler.scheduleOnce(after: delay) { [weak self] in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.watchQueueKey) == true {
                self.busyRetryToken = nil
                if self.isRunning { self.checkNow(force: true) }
            } else {
                self.watchQueue.async { [weak self] in
                    guard let self else { return }
                    self.busyRetryToken = nil
                    if self.isRunning { self.checkNow(force: true) }
                }
            }
        }
    }

    private func queryAppId(db: OpaquePointer) -> Result<Int64?, SQLiteQueryError> {
        let sql = "SELECT app_id FROM app WHERE identifier = ? LIMIT 1"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        AppConstants.doorayBundleID.withCString { cStr in
            _ = sqlite3_bind_text(stmt, 1, cStr, -1, transient)
        }
        let stepRC = sqlite3_step(stmt)
        if stepRC == SQLITE_ROW {
            return .success(sqlite3_column_int64(stmt, 0))
        } else if stepRC == SQLITE_DONE {
            return .success(nil)
        } else {
            return .failure(.code(stepRC, String(cString: sqlite3_errmsg(db))))
        }
    }

    private func queryMaxRecId(db: OpaquePointer, appId: Int64) -> Result<Int64, SQLiteQueryError> {
        let sql = "SELECT COALESCE(MAX(rec_id), 0) FROM record WHERE app_id = ?"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, appId)
        let stepRC = sqlite3_step(stmt)
        if stepRC == SQLITE_ROW {
            return .success(sqlite3_column_int64(stmt, 0))
        } else {
            return .failure(.code(stepRC, String(cString: sqlite3_errmsg(db))))
        }
    }

    private func recordRecentNotifications(_ newItems: [DoorayNotification]) {
        guard !newItems.isEmpty else { return }
        statusLock.lock()
        for item in newItems {
            _recentNotifications.removeAll { existing in
                existing.id == item.id || (item.recId > 0 && existing.recId == item.recId)
            }
            _recentNotifications.insert(item, at: 0)
        }
        if _recentNotifications.count > maxRecentNotifications {
            _recentNotifications = Array(_recentNotifications.prefix(maxRecentNotifications))
        }
        _latestNotification = _recentNotifications.first
        statusLock.unlock()
    }

    private func queryRecentNotifications(db: OpaquePointer, appId: Int64, limit: Int) -> [DoorayNotification] {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? ORDER BY rec_id DESC LIMIT ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, appId)
        sqlite3_bind_int64(stmt, 2, Int64(limit))
        currentBatchMentionRule = usesCustomFactory ? nil : (settingsStore?.load().mentionRule ?? MentionRule())
        defer { currentBatchMentionRule = nil }
        var results: [DoorayNotification] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = parseNotificationRow(stmt: stmt) {
                results.append(item)
            }
        }
        return results
    }

    private func queryNewNotifications(
        db: OpaquePointer,
        appId: Int64,
        afterRecId: Int64
    ) -> Result<(items: [DoorayNotification], highestRecId: Int64), SQLiteQueryError> {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? AND rec_id > ? ORDER BY rec_id DESC LIMIT 20"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, appId)
        sqlite3_bind_int64(stmt, 2, afterRecId)

        currentBatchMentionRule = usesCustomFactory ? nil : (settingsStore?.load().mentionRule ?? MentionRule())
        defer { currentBatchMentionRule = nil }

        var results: [DoorayNotification] = []
        var highestRecId = afterRecId
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                let recId = sqlite3_column_int64(stmt, 0)
                highestRecId = max(highestRecId, recId)
                if let item = parseNotificationRow(stmt: stmt) {
                    results.append(item)
                }
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                return .failure(.code(stepRC, String(cString: sqlite3_errmsg(db))))
            }
        }
        results.reverse()
        return .success((items: results, highestRecId: highestRecId))
    }

    private func parseNotificationRow(stmt: OpaquePointer) -> DoorayNotification? {
        let recId = sqlite3_column_int64(stmt, 0)
        let deliveredSec = sqlite3_column_double(stmt, 1)
        let deliveredDate = deliveredSec > 0 ? Date(timeIntervalSinceReferenceDate: deliveredSec) : clock.now()

        guard let blobPtr = sqlite3_column_blob(stmt, 2) else {
            return nil
        }
        let blobLen = Int(sqlite3_column_bytes(stmt, 2))
        guard blobLen > 0 else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: blobPtr), count: blobLen, deallocator: .none)

        do {
            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let req = plist["req"] as? [String: Any] else {
                return nil
            }
            let rawTitle = (req["titl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawTitle?.isEmpty == false) ? rawTitle! : "Dooray Messenger"
            let rawSubtitle = (req["subt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle = (rawSubtitle?.isEmpty == false) ? rawSubtitle : nil
            let body = (req["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if !usesCustomFactory, let rule = currentBatchMentionRule {
                return NotificationClassifier.makeNotification(
                    recId: recId,
                    title: title,
                    subtitle: subtitle,
                    body: body,
                    deliveredDate: deliveredDate,
                    isTest: false,
                    rule: rule
                )
            }
            return notificationFactory(recId, title, subtitle, body, deliveredDate)
        } catch {
            logger?.log("[watcher] plist parse failed for rec_id=\(recId): \(error)")
            return nil
        }
    }
}
