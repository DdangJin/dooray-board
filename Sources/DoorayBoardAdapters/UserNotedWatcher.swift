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
            self?.logger?.log("watcher", "directoryWatchFailed", level: .warning, fields: ["errno": .number(err)])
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
    private var osDatabaseEpoch = UUID()
    private let unhealthyRetryInterval: TimeInterval = 3
    private var lastRetryDate: Date = .distantPast
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var initialized = false
    private var shouldEmitOnFirstInit = false
    private var appId: Int64?
    private var lastSeenRecId: Int64 = 0
    private var lastScanStartedAt: TimeInterval?
    private var rewindDeliveryCutoff: TimeInterval?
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
        pollOnceForTesting(force: force, afterSignatureCapture: {})
    }

    func pollOnceForTesting(force: Bool = true, afterSignatureCapture: () -> Void) {
        watchQueue.sync {
            self.checkNow(force: force, afterSignatureCapture: afterSignatureCapture)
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
            if !sleeping && self.currentStatus.isPermissionDenied {
                // The immediate wake check below starts the next permission retry interval.
                self.lastRetryDate = self.clock.now()
            }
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
        switch newValue {
        case .initializing:
            logger?.log("watcher", "status", fields: ["state": "initializing"])
        case .watching:
            logger?.log("watcher", "status", fields: ["state": "watching"])
        case .appNotFound:
            logger?.log("watcher", "status", fields: ["state": "appNotFound"])
        case .permissionDenied(let rc):
            logger?.log("watcher", "status", level: .warning, fields: ["state": "permissionDenied", "rc": .number(rc)])
        case .error:
            logger?.log("watcher", "status", level: .error, fields: ["state": "error"])
        }
        let permissionChanged = oldValue.isPermissionDenied != newValue.isPermissionDenied
        if permissionChanged && newValue.isPermissionDenied {
            lastRetryDate = clock.now()
        }
        if isRunning && (oldValue.isHealthy != newValue.isHealthy || (permissionChanged && !isDisplaySleeping)) {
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
            retryUnhealthyIfDueLocked()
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
        let status = currentStatus
        let hasKqueue = status.isHealthy && dirMonitor.isWatching && (walMonitor.isWatching || !walExists)
        isUsingKqueueMode = hasKqueue
        if isDisplaySleeping && hasKqueue {
            return
        }
        let tick: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.watchQueueKey) == true {
                self.timerTick()
            } else {
                self.watchQueue.async { [weak self] in
                    self?.timerTick()
                }
            }
        }
        if !isDisplaySleeping && status.isPermissionDenied {
            // Retry at the permission deadline rather than at the next polling tick.
            let remaining = unhealthyRetryInterval - clock.now().timeIntervalSince(lastRetryDate)
            pollToken = scheduler.scheduleOnce(after: max(0, remaining), action: tick)
        } else {
            let interval = hasKqueue
                ? (isLowPowerMode ? 30.0 : 15.0)
                : (isDisplaySleeping ? 6.0 : (isLowPowerMode ? 4.0 : 2.0))
            pollToken = scheduler.scheduleRepeating(interval: interval, action: tick)
        }
    }

    private func timerTick() {
        guard isRunning else { return }
        if !currentStatus.isHealthy {
            retryUnhealthyIfDueLocked()
            if !isDisplaySleeping && currentStatus.isPermissionDenied {
                schedulePollTimerLocked()
            }
            return
        }
        refreshKqueueMonitorsAndTimerIfNeededLocked()
        checkNow(force: false)
    }

    private func retryUnhealthyIfDueLocked() {
        let now = clock.now()
        guard now.timeIntervalSince(lastRetryDate) >= unhealthyRetryInterval else { return }
        lastRetryDate = now
        checkNow(force: true)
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

    private func checkNow(force: Bool, afterSignatureCapture: () -> Void = {}) {
        refreshKqueueMonitorsAndTimerIfNeededLocked()
        let sig = FileSignature.capture(dbPath: dbPath, walPath: walPath)
        if !force, let lastSignature, sig == lastSignature {
            return
        }

        afterSignatureCapture()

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
                if busyRetryCount == 0 {
                    logger?.log("watcher", "databaseBusy", level: .debug, fields: ["operation": "open", "rc": .number(rc)])
                }
                scheduleBusyRetryLocked()
            } else {
                setStatus(.error("SQLite open rc=\(rc)"))
            }
            return
        }
        defer { sqlite3_close(db) }

        // Do not apply a cursor or epoch from a path snapshot taken before a replacement.
        let openedPath = StatSnapshot.capture(path: dbPath)
        guard sig.db.exists, openedPath.exists, sig.db.inode == openedPath.inode else {
            lastSignature = nil
            return
        }

        sqlite3_busy_timeout(db, busyTimeoutMs)

        let resolvedAppId: Int64?
        switch queryAppId(db: db) {
        case .success(let found):
            resolvedAppId = found
        case .failure(let err):
            handleSQLiteError(err)
            return
        }

        let inodeChanged = lastDbInode != 0 && sig.db.inode != lastDbInode
        if inodeChanged {
            walMonitor.reset()
            logger?.log("watcher", "databaseReplaced")
        }
        lastDbInode = sig.db.inode
        if inodeChanged || (appId != nil && appId != resolvedAppId) {
            osDatabaseEpoch = UUID()
            initialized = false
            shouldEmitOnFirstInit = true
            lastSeenRecId = 0
            lastScanStartedAt = nil
            rewindDeliveryCutoff = nil
            statusLock.lock()
            _recentNotifications.removeAll()
            _latestNotification = nil
            statusLock.unlock()
        }
        appId = resolvedAppId
        guard let resolvedAppId else {
            shouldEmitOnFirstInit = true
            finishCheck(signature: sig)
            setStatus(.appNotFound)
            return
        }

        let scanStartedAt = clock.now().timeIntervalSinceReferenceDate
        let maxId: Int64
        switch queryMaxRecId(db: db, appId: resolvedAppId) {
        case .success(let found):
            maxId = found
        case .failure(let err):
            handleSQLiteError(err)
            return
        }

        if !initialized {
            if !shouldEmitOnFirstInit {
                switch queryRecentNotifications(db: db, appId: resolvedAppId, throughRecId: maxId) {
                case .success(let recent):
                    statusLock.lock()
                    _recentNotifications = recent
                    _latestNotification = recent.first
                    statusLock.unlock()
                    lastSeenRecId = maxId
                    logger?.log("watcher", "databaseSeeded", fields: ["lastRecId": .number(maxId)])
                case .failure(let err):
                    handleSQLiteError(err)
                    return
                }
            }
            initialized = true
            shouldEmitOnFirstInit = false
            if !dirMonitor.isWatching {
                dirMonitor.ensureWatching()
            }
        }

        if maxId < lastSeenRecId {
            logger?.log("watcher", "cursorReset", level: .warning, fields: [
                "previousRecId": .number(lastSeenRecId), "lastRecId": .number(maxId),
            ])
            // Row IDs can now refer to different deliveries. Revisit the surviving range,
            // but emit only rows delivered since the previous observation, not retained history.
            osDatabaseEpoch = UUID()
            rewindDeliveryCutoff = lastScanStartedAt
            lastSeenRecId = 0
        }

        pages: while lastSeenRecId < maxId {
            let page = queryNewNotifications(db: db, appId: resolvedAppId, afterRecId: lastSeenRecId, throughRecId: maxId)
            switch page {
            case .success(let result):
                guard result.highestRecId > lastSeenRecId else { break pages }
                lastSeenRecId = result.highestRecId
                lastScanStartedAt = scanStartedAt
                setStatus(.watching(appId: resolvedAppId, lastRecId: lastSeenRecId))
                if !result.items.isEmpty {
                    logger?.log("watcher", "notificationsDetected", level: .debug, fields: ["count": .number(result.items.count)])
                    recordRecentNotifications(result.items)
                    emit(.notifications(result.items))
                }
            case .failure(let err):
                handleSQLiteError(err)
                return
            }
        }
        rewindDeliveryCutoff = nil
        lastScanStartedAt = scanStartedAt
        finishCheck(signature: sig)
        setStatus(.watching(appId: resolvedAppId, lastRecId: lastSeenRecId))
    }

    private func finishCheck(signature: FileSignature) {
        busyRetryToken?.cancel()
        busyRetryToken = nil
        busyRetryCount = 0
        lastSignature = signature
    }

    private func handleSQLiteError(_ error: SQLiteQueryError) {
        lastSignature = nil
        switch error {
        case .code(let rc, let msg):
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
                setStatus(.permissionDenied(rc: rc))
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                if busyRetryCount == 0 {
                    logger?.log("watcher", "databaseBusy", level: .debug, fields: ["operation": "query", "rc": .number(rc)])
                }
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
                existing.hasSameLocalDelivery(as: item)
            }
            _recentNotifications.insert(item, at: 0)
        }
        if _recentNotifications.count > maxRecentNotifications {
            _recentNotifications = Array(_recentNotifications.prefix(maxRecentNotifications))
        }
        _latestNotification = _recentNotifications.first
        statusLock.unlock()
    }

    private func queryRecentNotifications(
        db: OpaquePointer,
        appId: Int64,
        throughRecId: Int64
    ) -> Result<[DoorayNotification], SQLiteQueryError> {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? AND rec_id <= ? ORDER BY rec_id DESC LIMIT ?"
        return queryNotifications(db: db, sql: sql, bindings: (appId, throughRecId, Int64(maxRecentNotifications)))
            .map { $0.items }
    }

    private func queryNewNotifications(
        db: OpaquePointer,
        appId: Int64,
        afterRecId: Int64,
        throughRecId: Int64
    ) -> Result<(items: [DoorayNotification], highestRecId: Int64), SQLiteQueryError> {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? AND rec_id > ? AND rec_id <= ? ORDER BY rec_id ASC LIMIT 20"
        return queryNotifications(db: db, sql: sql, bindings: (appId, afterRecId, throughRecId),
                                  deliveredAfter: rewindDeliveryCutoff)
    }

    private func queryNotifications(
        db: OpaquePointer,
        sql: String,
        bindings: (Int64, Int64, Int64),
        deliveredAfter: TimeInterval? = nil
    ) -> Result<(items: [DoorayNotification], highestRecId: Int64), SQLiteQueryError> {
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, bindings.0)
        sqlite3_bind_int64(stmt, 2, bindings.1)
        sqlite3_bind_int64(stmt, 3, bindings.2)

        currentBatchMentionRule = usesCustomFactory ? nil : (settingsStore?.load().mentionRule ?? MentionRule())
        defer { currentBatchMentionRule = nil }

        var results: [DoorayNotification] = []
        var highestRecId: Int64 = 0
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                let recId = sqlite3_column_int64(stmt, 0)
                highestRecId = max(highestRecId, recId)
                let deliveredSec = sqlite3_column_double(stmt, 1)
                if let deliveredAfter, deliveredSec <= deliveredAfter { continue }
                if var item = parseNotificationRow(stmt: stmt, recId: recId, deliveredSec: deliveredSec) {
                    item.osDatabaseEpoch = osDatabaseEpoch
                    results.append(item)
                }
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                return .failure(.code(stepRC, String(cString: sqlite3_errmsg(db))))
            }
        }
        return .success((items: results, highestRecId: highestRecId))
    }

    private func parseNotificationRow(stmt: OpaquePointer, recId: Int64, deliveredSec: TimeInterval) -> DoorayNotification? {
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
            logger?.log("watcher", "notificationParseFailed", level: .warning, fields: ["recId": .number(recId)])
            return nil
        }
    }
}
