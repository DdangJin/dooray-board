import AppKit
import Carbon.HIToolbox
import Foundation
import SQLite3

// MARK: - UserNoted Watcher

struct StatSnapshot: Equatable {
    let exists: Bool
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64
    let inode: UInt64

    static func capture(path: String) -> StatSnapshot {
        var st = stat()
        if stat(path, &st) != 0 {
            return StatSnapshot(exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0, inode: 0)
        }
        return StatSnapshot(
            exists: true,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size,
            inode: st.st_ino
        )
    }
}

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

final class UserNotedWatcher {
    private let dbDirPath: String
    private let dbPath: String
    private let walPath: String

    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.watcher", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var pollTimer: DispatchSourceTimer?

    private var lastSignature: FileSignature?
    private var lastDbInode: UInt64 = 0
    private var lastRetryDate: Date = .distantPast
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var initialized = false
    private var shouldEmitOnFirstInit = false
    private var appId: Int64?
    private var lastSeenRecId: Int64 = 0

    private let statusLock = NSLock()
    private var _status: WatcherStatus = .initializing
    private(set) var status: WatcherStatus {
        get {
            statusLock.lock()
            defer { statusLock.unlock() }
            return _status
        }
        set {
            statusLock.lock()
            let changed = (_status != newValue)
            _status = newValue
            statusLock.unlock()
            if changed {
                logMessage("[watcher] status -> \(newValue)")
                DispatchQueue.main.async { [weak self] in
                    self?.onStatusChange?(newValue)
                }
            }
        }
    }

    private(set) var latestNotification: DoorayNotification?

    var onNewNotifications: (([DoorayNotification]) -> Void)?
    var onStatusChange: ((WatcherStatus) -> Void)?

    init(dbDirPath: String? = nil) {
        let dir = dbDirPath ?? (NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2")
        self.dbDirPath = dir
        self.dbPath = dir + "/db"
        self.walPath = self.dbPath + "-wal"
    }

    func pollOnceForTesting(force: Bool = true) {
        watchQueue.sync {
            self.checkNow(force: force)
        }
    }

    func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.lastRetryDate = Date()
            self.checkNow(force: true)
            self.setupDirectoryWatcher()
            self.schedulePollTimerLocked()
        }
    }

    func setDisplaySleeping(_ sleeping: Bool) {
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

    func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
        }
    }

    func stop() {
        watchQueue.sync {
            isRunning = false
            pollTimer?.cancel()
            pollTimer = nil
            if let source = dirSource {
                dirSource = nil
                dirFD = -1
                source.cancel()
            } else if dirFD >= 0 {
                close(dirFD)
                dirFD = -1
            }
        }
    }

    private func setupDirectoryWatcher() {
        guard isRunning, dirSource == nil else { return }
        let fd = open(dbDirPath, O_EVTONLY)
        guard fd >= 0 else {
            logMessage("[watcher] unable to open db2 dir for kqueue watch (errno=\(errno)); relying on timer polling")
            return
        }
        dirFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
            queue: watchQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, self.isRunning else { return }
            if let source {
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.dirSource = nil
                    self.dirFD = -1
                    source.cancel()
                    self.setupDirectoryWatcher()
                }
            }
            if !self.status.isHealthy {
                let now = Date()
                guard now.timeIntervalSince(self.lastRetryDate) >= 3.0 else { return }
                self.lastRetryDate = now
                self.checkNow(force: true)
                return
            }
            self.checkNow(force: false)
        }
        source.setCancelHandler {
            close(fd)
        }
        dirSource = source
        source.resume()
    }

    private func schedulePollTimerLocked() {
        pollTimer?.cancel()
        pollTimer = nil
        guard isRunning else { return }
        let interval: TimeInterval = isDisplaySleeping ? 3.0 : (isLowPowerMode ? 2.0 : 0.5)
        let leeway: DispatchTimeInterval = isDisplaySleeping ? .milliseconds(500) : (isLowPowerMode ? .milliseconds(250) : .milliseconds(100))
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            self?.timerTick()
        }
        pollTimer = timer
        timer.resume()
    }

    private func timerTick() {
        guard isRunning else { return }
        if !status.isHealthy {
            let now = Date()
            if now.timeIntervalSince(lastRetryDate) >= 3.0 {
                lastRetryDate = now
                checkNow(force: true)
            }
            return
        }
        if dirSource == nil {
            setupDirectoryWatcher()
        }
        checkNow(force: false)
    }

    private func checkNow(force: Bool) {
        let sig = FileSignature.capture(dbPath: dbPath, walPath: walPath)
        if sig.db.exists {
            if lastDbInode != 0 && sig.db.inode != lastDbInode {
                appId = nil
                initialized = false
                shouldEmitOnFirstInit = true
                lastSeenRecId = 0
                logMessage("[watcher] DB inode changed (\(lastDbInode) -> \(sig.db.inode)); re-resolving app_id")
            }
            lastDbInode = sig.db.inode
        }
        if !force, let lastSignature, sig == lastSignature {
            return
        }

        // Pre-check POSIX readability to distinguish TCC denial cleanly
        if access(dbPath, R_OK) != 0 {
            let err = errno
            lastSignature = nil
            if err == EPERM || err == EACCES {
                status = .permissionDenied(rc: SQLITE_CANTOPEN)
            } else {
                status = .error("DB 파일 접근 실패 (errno=\(err))")
            }
            return
        }

        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db else {
            let rc = openRC
            if db != nil { sqlite3_close(db) }
            lastSignature = nil
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
                status = .permissionDenied(rc: rc)
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                logMessage("[watcher] SQLite open busy/locked (rc=\(rc)), will retry")
            } else {
                status = .error("SQLite open rc=\(rc)")
            }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        // Resolve app_id if needed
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
                status = .appNotFound
                return
            case .failure(let err):
                handleSQLiteError(err)
                return
            }
        }

        // First initialization: capture MAX(rec_id) without emitting old alerts,
        // except when recovering from .appNotFound or DB recreation during a live session.
        if !initialized {
            if shouldEmitOnFirstInit {
                lastSeenRecId = 0
                initialized = true
                shouldEmitOnFirstInit = false
                if self.dirSource == nil {
                    self.setupDirectoryWatcher()
                }
                status = .watching(appId: resolvedAppId, lastRecId: 0)
                logMessage("[watcher] DB recovered: app_id=\(resolvedAppId); emitting newly arrived notification(s)")
            } else {
                switch queryMaxRecId(db: db, appId: resolvedAppId) {
                case .success(let maxId):
                    lastSeenRecId = maxId
                    if let latest = queryLatestNotification(db: db, appId: resolvedAppId) {
                        DispatchQueue.main.async { [weak self] in
                            self?.latestNotification = latest
                        }
                    }
                    initialized = true
                    lastSignature = sig
                    if self.dirSource == nil {
                        self.setupDirectoryWatcher()
                    }
                    status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
                    logMessage("[watcher] DB access OK: app_id=\(resolvedAppId), initial lastSeenRecId=\(lastSeenRecId)")
                case .failure(let err):
                    handleSQLiteError(err)
                }
                return
            }
        }

        // Subsequent checks: guard against DB reset/compaction
        switch queryMaxRecId(db: db, appId: resolvedAppId) {
        case .success(let maxId):
            if maxId < lastSeenRecId {
                logMessage("[watcher] DB rec_id decreased (\(maxId) < \(lastSeenRecId)), resetting cursor")
                lastSeenRecId = maxId
                lastSignature = sig
                status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
                return
            }
            if maxId == lastSeenRecId {
                lastSignature = sig
                status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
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
            lastSignature = sig
            status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
            let items = result.items
            guard !items.isEmpty else { return }

            let capped = items.count > 20 ? Array(items.suffix(20)) : items
            logMessage("[watcher] detected \(items.count) new Dooray notification(s), emitting \(capped.count)")
            DispatchQueue.main.async { [weak self] in
                if let last = capped.last {
                    self?.latestNotification = last
                }
                self?.onNewNotifications?(capped)
            }
        case .failure(let err):
            handleSQLiteError(err)
        }
    }

    private enum SQLiteQueryError: Error {
        case code(Int32, String)
    }

    private func handleSQLiteError(_ error: SQLiteQueryError) {
        lastSignature = nil
        switch error {
        case .code(let rc, let msg):
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
                status = .permissionDenied(rc: rc)
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                logMessage("[watcher] SQLite busy/locked (rc=\(rc)), will retry")
            } else {
                status = .error("SQLite rc=\(rc): \(msg)")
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

        Constants.doorayBundleID.withCString { cStr in
            _ = sqlite3_bind_text(stmt, 1, cStr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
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

    private func queryLatestNotification(db: OpaquePointer, appId: Int64) -> DoorayNotification? {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? ORDER BY rec_id DESC LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, appId)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return parseNotificationRow(stmt: stmt)
    }

    private func queryNewNotifications(
        db: OpaquePointer,
        appId: Int64,
        afterRecId: Int64
    ) -> Result<(items: [DoorayNotification], highestRecId: Int64), SQLiteQueryError> {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? AND rec_id > ? ORDER BY rec_id ASC"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, appId)
        sqlite3_bind_int64(stmt, 2, afterRecId)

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
        return .success((items: results, highestRecId: highestRecId))
    }

    private func parseNotificationRow(stmt: OpaquePointer) -> DoorayNotification? {
        let recId = sqlite3_column_int64(stmt, 0)
        let deliveredSec = sqlite3_column_double(stmt, 1)
        let deliveredDate = deliveredSec > 0 ? Date(timeIntervalSinceReferenceDate: deliveredSec) : Date()

        guard let blobPtr = sqlite3_column_blob(stmt, 2) else {
            return nil
        }
        let blobLen = Int(sqlite3_column_bytes(stmt, 2))
        guard blobLen > 0 else { return nil }
        let data = Data(bytes: blobPtr, count: blobLen)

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

            return DoorayNotification(
                recId: recId,
                title: title,
                subtitle: subtitle,
                body: body,
                deliveredDate: deliveredDate,
                isTest: false
            )
        } catch {
            logMessage("[watcher] plist parse failed for rec_id=\(recId): \(error)")
            return nil
        }
    }
}

// MARK: - Dooray Deep Link Resolver

enum DoorayDeepLinkResolver {
    private static let domainLock = NSLock()
    private static var cachedDomain: String?
    private static var cachedConfigStat: StatSnapshot?

    static func sanitizeDomain(_ raw: String?) -> String? {
        guard var host = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        if host.lowercased().hasPrefix("https://") {
            host = String(host.dropFirst("https://".count))
        } else if host.lowercased().hasPrefix("http://") {
            host = String(host.dropFirst("http://".count))
        }
        while host.hasSuffix("/") {
            host.removeLast()
        }
        guard !host.isEmpty, host.contains("."), !host.contains(".."),
              !host.hasPrefix("."), !host.hasSuffix("."),
              !host.hasPrefix("-"), !host.hasSuffix("-") else {
            return nil
        }
        let validHostScalars = host.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57)   // 0-9
                || (v >= 65 && v <= 90)   // A-Z
                || (v >= 97 && v <= 122)  // a-z
                || v == 46                // .
                || v == 45                // -
        }
        return validHostScalars ? host : nil
    }

    static func parseDomain(fromConfigData data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let domains = obj["tenantDomains"] as? [[String: Any]], !domains.isEmpty else {
            return nil
        }

        let currentId = (obj["currentTenantId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredEntry: [String: Any]?
        if let currentId, !currentId.isEmpty,
           let matched = domains.first(where: { ($0["id"] as? String) == currentId }) {
            preferredEntry = matched
        } else if let def = domains.first(where: { ($0["default"] as? Bool) == true }) {
            preferredEntry = def
        } else {
            preferredEntry = domains.first
        }

        guard let entry = preferredEntry else { return nil }
        return sanitizeDomain(entry["accessDomainName"] as? String)
            ?? sanitizeDomain(entry["domain"] as? String)
    }

    static func resolveDomain() -> String? {
        let stat = StatSnapshot.capture(path: Constants.doorayConfigPath)
        domainLock.lock()
        if stat.exists, let cached = cachedDomain, !cached.isEmpty, cachedConfigStat == stat {
            domainLock.unlock()
            return cached
        }
        domainLock.unlock()

        guard stat.exists,
              let data = try? Data(contentsOf: URL(fileURLWithPath: Constants.doorayConfigPath)),
              let resolved = parseDomain(fromConfigData: data),
              !resolved.isEmpty else {
            domainLock.lock()
            let fallback = cachedDomain
            domainLock.unlock()
            return fallback
        }

        domainLock.lock()
        cachedDomain = resolved
        cachedConfigStat = stat
        domainLock.unlock()
        return resolved
    }

    static var apiHost: String? { resolveDomain() }

    static func isStrictAsciiDigits(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    static func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        guard let domain = resolveDomain(), !domain.isEmpty,
              isStrictAsciiDigits(channelId), let chId = channelId,
              isStrictAsciiDigits(memberId), let memId = memberId else {
            return nil
        }
        return URL(string: "dooray-messenger-pubo://\(domain)/messenger/channel/\(chId)?memberId=\(memId)")
    }
}

// MARK: - Dooray Messenger Log Watcher (Read-Sync)

final class DoorayLogWatcher {
    private enum PendingBlock {
        case tenantData
        case countStore
    }

    private let logDirPath: String
    private let logFilePath: String
    private let allReadConfirmDelay: TimeInterval
    private let reloadAllReadConfirmDelay: TimeInterval
    private let reloadGuardWindow: TimeInterval = 5.0
    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.dooraylog", qos: .utility)

    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var pollTimer: DispatchSourceTimer?

    private var currentInode: UInt64 = 0
    private var currentOffset: UInt64 = 0
    private var lastLogStat: StatSnapshot?
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var partialDataBuffer = Data()
    private var pendingBlock: PendingBlock?
    private var pendingAllReadWorkItem: DispatchWorkItem?
    private var lastViewReloadAt: Date?
    private var isAwaitingPostReloadChannelSync = false

    private let mapLock = NSLock()
    private var titleToChannelId: [String: String] = [:]
    private var channelIdToTitles: [String: Set<String>] = [:]
    private var titleLastSeenAt: [String: Date] = [:]
    private var lastReadAtByChannel: [String: Date] = [:]
    private var lastAllReadAt: Date?
    private var currentActiveChannelId: String?
    private var currentUnreadCount: Int?

    var activeChannelId: String? {
        mapLock.lock()
        defer { mapLock.unlock() }
        return currentActiveChannelId
    }

    var onChannelMappingDiscovered: ((_ title: String, _ channelId: String) -> Void)?
    var onChannelRead: ((_ channelId: String, _ titles: Set<String>) -> Void)?
    var onAllRead: (() -> Void)?

    init(
        logDirPath: String = Constants.doorayLogDirPath,
        logFilePath: String = Constants.doorayLogFilePath,
        allReadConfirmDelay: TimeInterval = 1.2,
        reloadAllReadConfirmDelay: TimeInterval = 3.0
    ) {
        self.logDirPath = logDirPath
        self.logFilePath = logFilePath
        self.allReadConfirmDelay = allReadConfirmDelay
        self.reloadAllReadConfirmDelay = reloadAllReadConfirmDelay
    }

    func seedForTesting() {
        watchQueue.sync {
            self.seedFromExistingLog()
        }
    }

    func readIncrementalForTesting(emitEvents: Bool = true) {
        watchQueue.sync {
            self.readNewBytes(emitEvents: emitEvents, allowDirWatch: false)
        }
    }

    func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.seedFromExistingLog()
            self.setupDirectoryWatcher()
            self.schedulePollTimerLocked()
        }
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isDisplaySleeping != sleeping else { return }
            self.isDisplaySleeping = sleeping
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
            if !sleeping {
                self.readNewBytes(emitEvents: true)
            }
        }
    }

    func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
        }
    }

    func stop() {
        watchQueue.sync {
            isRunning = false
            isAwaitingPostReloadChannelSync = false
            cancelPendingAllRead()
            pollTimer?.cancel()
            pollTimer = nil
            if let source = dirSource {
                dirSource = nil
                dirFD = -1
                source.cancel()
            } else if dirFD >= 0 {
                close(dirFD)
                dirFD = -1
            }
        }
    }

    func lookupChannelId(forTitle title: String) -> String? {
        mapLock.lock()
        defer { mapLock.unlock() }
        return titleToChannelId[title]
    }

    func isAlreadyRead(channelId: String?, title: String, deliveredDate: Date) -> Bool {
        mapLock.lock()
        let allRead = lastAllReadAt
        let resolvedChId = (channelId?.isEmpty == false) ? channelId : titleToChannelId[title]
        let channelRead = resolvedChId.flatMap { lastReadAtByChannel[$0] }
        mapLock.unlock()

        if let allRead, deliveredDate <= allRead.addingTimeInterval(1.5) {
            return true
        }
        if let channelRead, deliveredDate <= channelRead.addingTimeInterval(1.5) {
            return true
        }
        return false
    }

    func recordSimulatedRead(channelId: String?) {
        let now = Date()
        mapLock.lock()
        if let chId = channelId, !chId.isEmpty {
            lastReadAtByChannel[chId] = now
        } else {
            lastAllReadAt = now
        }
        mapLock.unlock()
    }

    private func titlesForChannel(_ channelId: String) -> Set<String> {
        mapLock.lock()
        defer { mapLock.unlock() }
        return channelIdToTitles[channelId] ?? []
    }

    private func pruneMappingsLocked(limit: Int = 500) {
        guard titleToChannelId.count > limit else { return }
        let sortedOldestFirst = titleToChannelId.keys.sorted { lhs, rhs in
            if lhs == "Dooray! News" { return false }
            if rhs == "Dooray! News" { return true }
            let lDate = titleLastSeenAt[lhs] ?? Date.distantPast
            let rDate = titleLastSeenAt[rhs] ?? Date.distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs < rhs
        }
        let excess = titleToChannelId.count - limit
        for key in sortedOldestFirst.prefix(excess) {
            if let chId = titleToChannelId.removeValue(forKey: key) {
                channelIdToTitles[chId]?.remove(key)
                if channelIdToTitles[chId]?.isEmpty == true {
                    channelIdToTitles.removeValue(forKey: chId)
                }
            }
            titleLastSeenAt.removeValue(forKey: key)
        }
    }

    private func recordMapping(title: String, channelId: String, persist: Bool) {
        mapLock.lock()
        let prev = titleToChannelId[title]
        let changed = (prev != channelId)
        if let prev, prev != channelId {
            channelIdToTitles[prev]?.remove(title)
            if channelIdToTitles[prev]?.isEmpty == true {
                channelIdToTitles.removeValue(forKey: prev)
            }
        }
        titleToChannelId[title] = channelId
        channelIdToTitles[channelId, default: []].insert(title)
        titleLastSeenAt[title] = Date()
        pruneMappingsLocked(limit: 500)
        let snapshot = (persist && changed) ? titleToChannelId : nil
        mapLock.unlock()

        if let snapshot {
            Preferences.shared.cachedTitleToChannelId = snapshot
        }
    }

    private func setActiveChannelId(_ channelId: String?) {
        mapLock.lock()
        currentActiveChannelId = channelId
        mapLock.unlock()
    }

    private func cancelPendingAllRead() {
        pendingAllReadWorkItem?.cancel()
        pendingAllReadWorkItem = nil
    }

    private func scheduleAllReadConfirmation() {
        cancelPendingAllRead()
        let inReloadWindow = lastViewReloadAt.map { Date().timeIntervalSince($0) <= reloadGuardWindow } ?? false
        let delay = inReloadWindow ? max(allReadConfirmDelay, reloadAllReadConfirmDelay) : allReadConfirmDelay
        let confirmBlock: () -> Void = { [weak self] in
            guard let self else { return }
            self.pendingAllReadWorkItem = nil
            guard self.currentUnreadCount == 0 else { return }
            self.recordAllReadTime()
            logMessage("[dooray-log] unread count 0 confirmed -> allRead")
            DispatchQueue.main.async { [weak self] in
                self?.onAllRead?()
            }
        }
        if delay <= 0 {
            confirmBlock()
        } else {
            let item = DispatchWorkItem(block: confirmBlock)
            pendingAllReadWorkItem = item
            watchQueue.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func recordChannelReadTime(_ channelId: String, at date: Date = Date()) {
        mapLock.lock()
        lastReadAtByChannel[channelId] = date
        if lastReadAtByChannel.count > 200 {
            let staleCutoff = date.addingTimeInterval(-43200)
            lastReadAtByChannel = lastReadAtByChannel.filter { $0.value >= staleCutoff }
        }
        mapLock.unlock()
    }

    private func recordAllReadTime(at date: Date = Date()) {
        mapLock.lock()
        lastAllReadAt = date
        mapLock.unlock()
    }

    private func seedFromExistingLog() {
        // 1. Seed from persisted UserDefaults cache
        let cached = Preferences.shared.cachedTitleToChannelId
        if !cached.isEmpty {
            mapLock.lock()
            for (t, ch) in cached {
                titleToChannelId[t] = ch
                channelIdToTitles[ch, default: []].insert(t)
                titleLastSeenAt[t] = Date.distantPast
            }
            pruneMappingsLocked(limit: 500)
            mapLock.unlock()
        }

        // 2. Seed from the newest rotated daily log file (YYYY-MM-DD.log) if present
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: logDirPath) {
            let dailyLogs = entries.filter { name in
                name.count == 14 && name.hasSuffix(".log") &&
                name.range(of: #"^\d{4}-\d{2}-\d{2}\.log$"#, options: .regularExpression) != nil
            }.sorted(by: >)
            if let latestRotated = dailyLogs.first {
                let rotatedPath = logDirPath + "/" + latestRotated
                seedStaticFile(atPath: rotatedPath)
            }
        }

        // 3. Seed from current log.log and position cursor at EOF
        if FileManager.default.fileExists(atPath: logFilePath) {
            currentInode = 0
            currentOffset = 0
            partialDataBuffer.removeAll(keepingCapacity: false)
            pendingBlock = nil
            readNewBytes(emitEvents: false)
        } else {
            logMessage("[dooray-log] log.log not present yet; waiting")
        }

        mapLock.lock()
        pruneMappingsLocked(limit: 500)
        let snapshot = titleToChannelId
        let titleCount = snapshot.count
        mapLock.unlock()
        Preferences.shared.cachedTitleToChannelId = snapshot

        let activeStr = activeChannelId ?? "nil"
        let unreadStr = currentUnreadCount.map(String.init) ?? "nil"
        logMessage("[dooray-log] seeded: titles=\(titleCount) (incl. cache+rotated), activeChannel=\(activeStr), unread=\(unreadStr), offset=\(currentOffset)")
    }

    private func seedStaticFile(atPath path: String) {
        guard let fh = FileHandle(forReadingAtPath: path),
              let data = try? fh.readToEnd(), !data.isEmpty else {
            return
        }
        try? fh.close()
        let text = String(decoding: data, as: UTF8.self)
        pendingBlock = nil
        for rawLine in text.components(separatedBy: "\n") {
            processLine(rawLine, emitEvents: false)
        }
        pendingBlock = nil
    }

    private func setupDirectoryWatcher() {
        guard isRunning, dirSource == nil else { return }
        let fd = open(logDirPath, O_EVTONLY)
        guard fd >= 0 else {
            logMessage("[dooray-log] unable to open Dooray log dir (errno=\(errno)); relying on timer polling")
            return
        }
        dirFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
            queue: watchQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, self.isRunning else { return }
            if let source {
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.dirSource = nil
                    self.dirFD = -1
                    source.cancel()
                    self.setupDirectoryWatcher()
                }
            }
            self.readNewBytes(emitEvents: true)
        }
        source.setCancelHandler {
            close(fd)
        }
        dirSource = source
        source.resume()
    }

    private func schedulePollTimerLocked() {
        pollTimer?.cancel()
        pollTimer = nil
        guard isRunning else { return }
        let interval: TimeInterval = isDisplaySleeping ? 3.0 : (isLowPowerMode ? 2.0 : 0.5)
        let leeway: DispatchTimeInterval = isDisplaySleeping ? .milliseconds(500) : (isLowPowerMode ? .milliseconds(250) : .milliseconds(100))
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            self?.readNewBytes(emitEvents: true)
        }
        pollTimer = timer
        timer.resume()
    }

    private func readNewBytes(emitEvents: Bool, allowDirWatch: Bool = true) {
        if emitEvents && allowDirWatch {
            guard isRunning else { return }
            if dirSource == nil {
                setupDirectoryWatcher()
            }
        }
        let preStat = StatSnapshot.capture(path: logFilePath)
        guard preStat.exists else {
            lastLogStat = preStat
            return
        }
        if emitEvents, let prevStat = lastLogStat, prevStat == preStat, currentOffset > 0 {
            return
        }

        guard let fh = FileHandle(forReadingAtPath: logFilePath) else { return }
        defer { try? fh.close() }

        var st = stat()
        guard fstat(fh.fileDescriptor, &st) == 0 else { return }
        let fileSize = UInt64(max(0, st.st_size))

        if currentInode != 0 && (st.st_ino != currentInode || fileSize < currentOffset) {
            currentInode = st.st_ino
            currentOffset = 0
            partialDataBuffer.removeAll(keepingCapacity: false)
            pendingBlock = nil
            isAwaitingPostReloadChannelSync = false
            cancelPendingAllRead()
            if emitEvents {
                logMessage("[dooray-log] rotation detected, resetting offset to 0")
            }
        } else if currentInode == 0 {
            currentInode = st.st_ino
        }

        let fstatSnapshot = StatSnapshot(
            exists: true,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: Int64(currentOffset),
            inode: currentInode
        )

        guard fileSize > currentOffset else {
            lastLogStat = fstatSnapshot
            return
        }

        do {
            try fh.seek(toOffset: currentOffset)
            let data = try fh.readToEnd() ?? Data()
            guard !data.isEmpty else {
                lastLogStat = fstatSnapshot
                return
            }
            currentOffset += UInt64(data.count)
            lastLogStat = StatSnapshot(
                exists: true,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                size: Int64(currentOffset),
                inode: currentInode
            )

            partialDataBuffer.append(data)
            let newlineByte: UInt8 = 0x0A
            var lineStart = partialDataBuffer.startIndex
            while let nlIdx = partialDataBuffer[lineStart...].firstIndex(of: newlineByte) {
                let lineData = partialDataBuffer[lineStart..<nlIdx]
                let line = String(decoding: lineData, as: UTF8.self)
                processLine(line, emitEvents: emitEvents)
                lineStart = partialDataBuffer.index(after: nlIdx)
            }
            if lineStart < partialDataBuffer.endIndex {
                let remaining = Data(partialDataBuffer[lineStart...])
                partialDataBuffer = remaining.count > 1_048_576 ? Data() : remaining
            } else {
                partialDataBuffer.removeAll(keepingCapacity: true)
            }
        } catch {
            if emitEvents {
                logMessage("[dooray-log] read error: \(error)")
            }
        }
    }

    private func processLine(_ rawLine: String, emitEvents: Bool) {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))

        if let block = pendingBlock {
            pendingBlock = nil
            var handled = false
            switch block {
            case .tenantData:
                if let range = line.range(of: " -> ") {
                    handled = true
                    let lhsRaw = String(line[..<range.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let lhsUnquoted = lhsRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let rhsRaw = String(line[range.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let unquoted = rhsRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    if DoorayDeepLinkResolver.isStrictAsciiDigits(unquoted) {
                        setActiveChannelId(unquoted)
                        if emitEvents && unquoted != lhsUnquoted {
                            let inReloadWindow = lastViewReloadAt.map { Date().timeIntervalSince($0) <= reloadGuardWindow } ?? false
                            if isAwaitingPostReloadChannelSync && inReloadWindow {
                                isAwaitingPostReloadChannelSync = false
                                logMessage("[dooray-log] channel hydrated after reload -> \(unquoted) (awaiting unread decrease)")
                            } else {
                                isAwaitingPostReloadChannelSync = false
                                recordChannelReadTime(unquoted)
                                let titles = titlesForChannel(unquoted)
                                logMessage("[dooray-log] channel opened -> \(unquoted)")
                                DispatchQueue.main.async { [weak self] in
                                    self?.onChannelRead?(unquoted, titles)
                                }
                            }
                        }
                    } else if DoorayDeepLinkResolver.isStrictAsciiDigits(lhsUnquoted)
                                && (unquoted.isEmpty || unquoted == "null" || unquoted == "undefined") {
                        setActiveChannelId(nil)
                    }
                }

            case .countStore:
                if let range = line.range(of: " -> ") {
                    let lhsStr = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rhsStr = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let oldCount = Int(lhsStr), let newCount = Int(rhsStr) {
                        handled = true
                        currentUnreadCount = newCount
                        if newCount > 0 {
                            cancelPendingAllRead()
                            if emitEvents && newCount < oldCount, let active = activeChannelId {
                                recordChannelReadTime(active)
                                let titles = titlesForChannel(active)
                                logMessage("[dooray-log] unread decreased (\(oldCount)->\(newCount)) on active channel \(active)")
                                DispatchQueue.main.async { [weak self] in
                                    self?.onChannelRead?(active, titles)
                                }
                            }
                        } else if emitEvents && newCount == 0 && oldCount > 0 {
                            scheduleAllReadConfirmation()
                        }
                    }
                }
            }
            if handled {
                return
            }
        }

        if emitEvents && (
            line.contains("DEEP LINK ::")
                || line.contains("ViewUrlStore.data :: Set")
                || line.contains("ViewAction :: URL 이동 완료")
                || line.contains("View 로드 에러")
                || line.contains("WebContentsView URL 로드 에러")
        ) {
            lastViewReloadAt = Date()
            isAwaitingPostReloadChannelSync = true
        }

        if line.contains("TenantDataStore.data :: Set") {
            pendingBlock = .tenantData
            return
        }

        if line.contains("CountStore.data :: Set") {
            pendingBlock = .countStore
            return
        }

        if let markerRange = line.range(of: "노티 :: {") {
            let jsonStart = line.index(before: markerRange.upperBound)
            let jsonSlice = String(line[jsonStart...])
            guard let jsonData = jsonSlice.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let channelId = obj["channelId"] as? String, !channelId.isEmpty,
                  let rawTitle = obj["title"] as? String else {
                return
            }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return }

            recordMapping(title: title, channelId: channelId, persist: emitEvents)
            if emitEvents {
                DispatchQueue.main.async { [weak self] in
                    self?.onChannelMappingDiscovered?(title, channelId)
                }
            }
        }
    }
}

final class FocusModeWatcher {
    enum FocusReadResult {
        case active(earliestEndDate: Date?)
        case inactive
        case noAccess
        case transientParseError
    }

    private let focusQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.focus", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var expiryTimer: DispatchSourceTimer?
    private var parseRetryWorkItem: DispatchWorkItem?
    private var isRunning = false
    private var hasConfirmedInitialState = false
    private let stateLock = NSLock()
    private var _isFocusActive = false

    var isFocusActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isFocusActive
    }

    var onFocusStateChanged: ((Bool) -> Void)?

    static func parseAssertionsData(_ data: Data, now: Date = Date()) -> FocusReadResult {
        let nowRef = now.timeIntervalSinceReferenceDate
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .transientParseError
        }
        let dataArr = json["data"] as? [[String: Any]] ?? []
        var active = false
        var earliestEndRef: Double?
        for entry in dataArr {
            guard let records = entry["storeAssertionRecords"] as? [[String: Any]] else { continue }
            for rec in records {
                let details = rec["assertionDetails"] as? [String: Any]
                if let endNum = details?["assertionDetailsUserVisibleEndDate"] as? NSNumber {
                    let endRef = endNum.doubleValue
                    if endRef > nowRef {
                        active = true
                        if earliestEndRef == nil || endRef < earliestEndRef! {
                            earliestEndRef = endRef
                        }
                    }
                } else {
                    active = true
                }
            }
        }
        guard active else { return .inactive }
        return .active(earliestEndDate: earliestEndRef.map { Date(timeIntervalSinceReferenceDate: $0) })
    }

    static func readCurrentFocusState() -> FocusReadResult {
        let url = URL(fileURLWithPath: Constants.dndAssertionsPath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let err as NSError {
            if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError)
                || (err.domain == NSPOSIXErrorDomain && err.code == Int(ENOENT)) {
                return .inactive
            }
            if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError)
                || (err.domain == NSPOSIXErrorDomain && (err.code == Int(EPERM) || err.code == Int(EACCES))) {
                return .noAccess
            }
            return .transientParseError
        }
        return parseAssertionsData(data)
    }

    func start() {
        focusQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.checkNowLocked()
            self.setupDirectoryWatcher()
        }
    }

    func stop() {
        focusQueue.sync {
            isRunning = false
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            expiryTimer?.cancel()
            expiryTimer = nil
            if let source = dirSource {
                dirSource = nil
                dirFD = -1
                source.cancel()
            } else if dirFD >= 0 {
                close(dirFD)
                dirFD = -1
            }
        }
    }

    func checkNow() {
        focusQueue.async { [weak self] in
            self?.checkNowLocked()
        }
    }

    private func setupDirectoryWatcher() {
        guard isRunning, dirSource == nil else { return }
        let fd = open(Constants.dndDirPath, O_EVTONLY)
        guard fd >= 0 else { return }
        dirFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
            queue: focusQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, self.isRunning else { return }
            if let source {
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.dirSource = nil
                    self.dirFD = -1
                    source.cancel()
                    self.setupDirectoryWatcher()
                }
            }
            self.checkNowLocked()
        }
        source.setCancelHandler {
            close(fd)
        }
        dirSource = source
        source.resume()
    }

    private func scheduleExpiryTimerLocked(for endDate: Date?) {
        expiryTimer?.cancel()
        expiryTimer = nil
        guard isRunning, let endDate else { return }
        let delay = max(0.2, endDate.timeIntervalSinceNow + 0.5)
        let timer = DispatchSource.makeTimerSource(queue: focusQueue)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.checkNowLocked()
        }
        expiryTimer = timer
        timer.resume()
    }

    private func checkNowLocked(allowRetry: Bool = true) {
        guard isRunning else { return }
        if dirSource == nil {
            setupDirectoryWatcher()
        }
        let state = Self.readCurrentFocusState()
        let active: Bool
        var confirmedRead = false
        switch state {
        case .active(let earliestEndDate):
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            scheduleExpiryTimerLocked(for: earliestEndDate)
            active = true
            confirmedRead = true
        case .inactive:
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            scheduleExpiryTimerLocked(for: nil)
            active = false
            confirmedRead = true
        case .noAccess:
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            scheduleExpiryTimerLocked(for: nil)
            active = false
        case .transientParseError:
            if allowRetry && parseRetryWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.parseRetryWorkItem = nil
                    self.checkNowLocked(allowRetry: false)
                }
                parseRetryWorkItem = item
                focusQueue.asyncAfter(deadline: .now() + 0.25, execute: item)
            }
            return
        }

        let isFirstConfirmedInactive = confirmedRead && !hasConfirmedInitialState && !active
        if confirmedRead {
            hasConfirmedInitialState = true
        }

        stateLock.lock()
        let changed = (_isFocusActive != active)
        _isFocusActive = active
        stateLock.unlock()

        if changed {
            logMessage("[focus] macOS Focus state -> \(active ? "ON" : "OFF")")
        }
        if changed || isFirstConfirmedInactive {
            DispatchQueue.main.async { [weak self] in
                self?.onFocusStateChanged?(active)
            }
        }
    }
}

final class GlobalHotKeyManager {
    private static let signature: OSType = 0x4442_484B // 'DBHK'
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?

    var onToggleHideBoard: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onClearBoard: (() -> Void)?
    var onUndoDismissed: (() -> Void)?
    var onOpenTopPriorityRoom: (() -> Void)?

    deinit {
        unregisterAll()
    }

    func registerAll() {
        unregisterAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, theEvent, userData -> OSStatus in
                guard let userData, let theEvent else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    theEvent,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == GlobalHotKeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                let id = hotKeyID.id
                DispatchQueue.main.async {
                    manager.handleHotKey(id: id)
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandler
        )
        guard installStatus == noErr else {
            logMessage("[hotkey] failed to install Carbon event handler: \(installStatus)")
            return
        }

        let modifiers = UInt32(cmdKey | optionKey | controlKey)
        let mappings: [(id: UInt32, keyCode: UInt32)] = [
            (1, UInt32(kVK_ANSI_B)),
            (2, UInt32(kVK_ANSI_P)),
            (3, UInt32(kVK_ANSI_C)),
            (4, UInt32(kVK_ANSI_Z)),
            (5, UInt32(kVK_ANSI_O)),
        ]
        var registeredCount = 0
        for entry in mappings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: GlobalHotKeyManager.signature, id: entry.id)
            let status = RegisterEventHotKey(
                entry.keyCode,
                modifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
                registeredCount += 1
            } else {
                logMessage("[hotkey] could not register hotkey id=\(entry.id) (status=\(status))")
            }
        }
        if registeredCount == 0 {
            unregisterAll()
            logMessage("[hotkey] no global hotkeys could be registered; removed handler")
            return
        }
        logMessage("[hotkey] registered \(registeredCount)/\(mappings.count) global hotkeys (Ctrl+Opt+Cmd+B/P/C/Z/O)")
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func handleHotKey(id: UInt32) {
        guard !hotKeyRefs.isEmpty, Preferences.shared.enableGlobalHotKeys else { return }
        switch id {
        case 1: onToggleHideBoard?()
        case 2: onTogglePause?()
        case 3: onClearBoard?()
        case 4: onUndoDismissed?()
        case 5: onOpenTopPriorityRoom?()
        default: break
        }
    }
}

