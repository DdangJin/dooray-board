import Darwin
import DoorayBoardCore
import Foundation

public final class DoorayLogWatcher: @unchecked Sendable, ReadSyncWatcherPort {
    private enum PendingBlock {
        case tenantData
        case countStore
    }

    private let logDirPath: String
    private let logFilePath: String
    private let allReadConfirmDelay: TimeInterval
    private let reloadAllReadConfirmDelay: TimeInterval
    private let reloadGuardWindow: TimeInterval = 5.0
    private let clock: any ClockPort
    private let scheduler: any SchedulerPort
    private let settingsStore: (any SettingsStorePort)?
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?

    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.dooraylog", qos: .utility)
    private lazy var dirMonitor = DirectoryEventMonitor(
        path: logDirPath,
        queue: watchQueue,
        onEvent: { [weak self] in
            self?.readNewBytes(emitEvents: true)
        },
        onOpenFailure: { [weak self] err in
            self?.logger?.log("[dooray-log] unable to open Dooray log dir (errno=\(err)); relying on timer polling")
        }
    )

    private var pollToken: (any SchedulerToken)?
    private var currentInode: UInt64 = 0
    private var currentOffset: UInt64 = 0
    private var lastLogStat: StatSnapshot?
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var partialDataBuffer = Data()
    private var pendingBlock: PendingBlock?

    private let mapLock = NSLock()
    private var titleToChannelId: [String: String] = [:]
    private var channelIdToTitles: [String: Set<String>] = [:]
    private var titleLastSeenAt: [String: Date] = [:]
    private var lastReadAtByChannel: [String: Date] = [:]
    private var lastAllReadAt: Date?
    private var zeroObservedAt: Date?
    private var currentActiveChannelId: String?
    private var currentUnreadCount: Int?
    private var pendingAllReadToken: (any SchedulerToken)?
    private var lastViewReloadAt: Date?
    private var isAwaitingPostReloadChannelSync = false
    private var _onEvent: (@Sendable (ReadSyncEvent) -> Void)?

    public var activeChannelId: String? {
        mapLock.lock()
        defer { mapLock.unlock() }
        return currentActiveChannelId
    }

    public var onEvent: (@Sendable (ReadSyncEvent) -> Void)? {
        get {
            mapLock.lock()
            defer { mapLock.unlock() }
            return _onEvent
        }
        set {
            mapLock.lock()
            _onEvent = newValue
            mapLock.unlock()
        }
    }

    public init(
        logDirPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayLogDirRelativePath),
        logFilePath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayLogFileRelativePath),
        allReadConfirmDelay: TimeInterval = 1.2,
        reloadAllReadConfirmDelay: TimeInterval = 3.0,
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        settingsStore: (any SettingsStorePort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main
    ) {
        self.logDirPath = logDirPath
        self.logFilePath = logFilePath
        self.allReadConfirmDelay = allReadConfirmDelay
        self.reloadAllReadConfirmDelay = reloadAllReadConfirmDelay
        self.clock = clock
        self.settingsStore = settingsStore
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.scheduler = scheduler ?? DispatchScheduler(queue: watchQueue)
    }

    deinit {
        stopLocked()
    }

    public func seedForTesting() {
        watchQueue.sync {
            self.seedFromExistingLog()
        }
    }

    public func readIncrementalForTesting(emitEvents: Bool = true) {
        watchQueue.sync {
            self.readNewBytes(emitEvents: emitEvents, allowDirWatch: false)
        }
    }

    public func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.seedFromExistingLog()
            self.dirMonitor.start()
            self.schedulePollTimerLocked()
        }
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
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

    public func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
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
        mapLock.lock()
        isAwaitingPostReloadChannelSync = false
        zeroObservedAt = nil
        mapLock.unlock()
        cancelPendingAllRead()
        pollToken?.cancel()
        pollToken = nil
        dirMonitor.stop()
    }

    public func lookupChannelId(forTitle title: String) -> String? {
        mapLock.lock()
        defer { mapLock.unlock() }
        return lookupChannelIdLocked(forTitle: title)
    }

    private func lookupChannelIdLocked(forTitle title: String) -> String? {
        ChannelTitleMatcher.lookupChannelId(
            forTitle: title,
            in: titleToChannelId,
            lastSeenAt: titleLastSeenAt
        )
    }

    public func isAlreadyRead(channelId: String?, title: String, deliveredDate: Date) -> Bool {
        mapLock.lock()
        let allRead = lastAllReadAt
        let resolvedChId = (channelId?.isEmpty == false) ? channelId : lookupChannelIdLocked(forTitle: title)
        let channelRead = resolvedChId.flatMap { lastReadAtByChannel[$0] }
        mapLock.unlock()

        if let allRead, deliveredDate <= allRead.addingTimeInterval(AppConstants.readSuppressionWindowSeconds) {
            return true
        }
        if let channelRead, deliveredDate <= channelRead.addingTimeInterval(AppConstants.readSuppressionWindowSeconds) {
            return true
        }
        return false
    }

    public func recordSimulatedRead(channelId: String?) {
        let now = clock.now()
        mapLock.lock()
        if let chId = channelId, !chId.isEmpty {
            lastReadAtByChannel[chId] = now
        } else {
            lastAllReadAt = now
        }
        mapLock.unlock()
    }

    private func emit(_ event: ReadSyncEvent) {
        mapLock.lock()
        let handler = _onEvent
        mapLock.unlock()
        guard let handler else { return }
        if let callbackQueue {
            callbackQueue.async {
                handler(event)
            }
        } else {
            handler(event)
        }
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
        let now = clock.now()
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
        titleLastSeenAt[title] = now
        pruneMappingsLocked(limit: 500)
        let snapshot = (persist && changed) ? titleToChannelId : nil
        mapLock.unlock()

        if let snapshot {
            settingsStore?.update { $0.cachedTitleToChannelId = snapshot }
        }
    }

    private func setActiveChannelId(_ channelId: String?) {
        mapLock.lock()
        currentActiveChannelId = channelId
        mapLock.unlock()
    }

    private func cancelPendingAllRead() {
        mapLock.lock()
        let token = pendingAllReadToken
        pendingAllReadToken = nil
        zeroObservedAt = nil
        mapLock.unlock()
        token?.cancel()
    }

    private func scheduleAllReadConfirmation() {
        cancelPendingAllRead()
        let now = clock.now()
        mapLock.lock()
        let inReloadWindow = lastViewReloadAt.map { now.timeIntervalSince($0) <= reloadGuardWindow } ?? false
        zeroObservedAt = now
        mapLock.unlock()
        let delay = inReloadWindow ? max(allReadConfirmDelay, reloadAllReadConfirmDelay) : allReadConfirmDelay

        let confirmBlock: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.mapLock.lock()
            self.pendingAllReadToken = nil
            let isZero = (self.currentUnreadCount == 0)
            if isZero {
                self.lastAllReadAt = self.zeroObservedAt ?? self.clock.now()
                self.zeroObservedAt = nil
            }
            self.mapLock.unlock()

            guard isZero else { return }
            self.logger?.log("[dooray-log] unread count 0 confirmed -> allRead")
            self.emit(.allRead)
        }

        if delay <= 0 {
            confirmBlock()
        } else {
            let token = scheduler.scheduleOnce(after: delay, action: confirmBlock)
            mapLock.lock()
            pendingAllReadToken = token
            mapLock.unlock()
        }
    }

    private func recordChannelReadTime(_ channelId: String) {
        let now = clock.now()
        mapLock.lock()
        lastReadAtByChannel[channelId] = now
        if lastReadAtByChannel.count > 200 {
            let staleCutoff = now.addingTimeInterval(-43200)
            lastReadAtByChannel = lastReadAtByChannel.filter { $0.value >= staleCutoff }
        }
        mapLock.unlock()
    }

    private func seedFromExistingLog() {
        // 1. Seed from persisted SettingsStore cache
        if let cached = settingsStore?.load().cachedTitleToChannelId, !cached.isEmpty {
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
                seedStaticFile(atPath: logDirPath + "/" + latestRotated)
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
            logger?.log("[dooray-log] log.log not present yet; waiting")
        }

        mapLock.lock()
        pruneMappingsLocked(limit: 500)
        let snapshot = titleToChannelId
        let titleCount = snapshot.count
        let activeStr = currentActiveChannelId ?? "nil"
        let unreadStr = currentUnreadCount.map(String.init) ?? "nil"
        mapLock.unlock()

        if !snapshot.isEmpty {
            settingsStore?.update { $0.cachedTitleToChannelId = snapshot }
        }
        logger?.log("[dooray-log] seeded: titles=\(titleCount) (incl. cache+rotated), activeChannel=\(activeStr), unread=\(unreadStr), offset=\(currentOffset)")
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

    private func schedulePollTimerLocked() {
        pollToken?.cancel()
        pollToken = nil
        guard isRunning else { return }
        let interval: TimeInterval = isDisplaySleeping ? 3.0 : (isLowPowerMode ? 2.0 : 0.5)
        pollToken = scheduler.scheduleRepeating(interval: interval) { [weak self] in
            guard let self else { return }
            self.watchQueue.async { [weak self] in
                self?.readNewBytes(emitEvents: true)
            }
        }
    }

    private func readNewBytes(emitEvents: Bool, allowDirWatch: Bool = true) {
        if emitEvents && allowDirWatch {
            guard isRunning else { return }
            if !dirMonitor.isWatching {
                dirMonitor.ensureWatching()
            }
        }

        // Open FileHandle first, then fstat on the opened FD (eliminates stat/open TOCTOU).
        guard let fh = FileHandle(forReadingAtPath: logFilePath) else {
            lastLogStat = StatSnapshot(exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0, inode: 0)
            return
        }
        defer { try? fh.close() }

        let fdStat = StatSnapshot.capture(fileDescriptor: fh.fileDescriptor)
        guard fdStat.exists else { return }
        let fileSize = UInt64(max(0, fdStat.size))

        if currentInode != 0 && (fdStat.inode != currentInode || fileSize < currentOffset) {
            currentInode = fdStat.inode
            currentOffset = 0
            partialDataBuffer.removeAll(keepingCapacity: false)
            pendingBlock = nil
            mapLock.lock()
            isAwaitingPostReloadChannelSync = false
            mapLock.unlock()
            cancelPendingAllRead()
            if emitEvents {
                logger?.log("[dooray-log] rotation detected, resetting offset to 0")
            }
        } else if currentInode == 0 {
            currentInode = fdStat.inode
        }

        if emitEvents, let prevStat = lastLogStat, prevStat == fdStat, currentOffset > 0, fileSize == currentOffset {
            return
        }

        guard fileSize > currentOffset else {
            lastLogStat = StatSnapshot(
                exists: true,
                mtimeSec: fdStat.mtimeSec,
                mtimeNsec: fdStat.mtimeNsec,
                size: Int64(currentOffset),
                inode: currentInode
            )
            return
        }

        do {
            try fh.seek(toOffset: currentOffset)
            let data = try fh.readToEnd() ?? Data()
            guard !data.isEmpty else {
                lastLogStat = fdStat
                return
            }
            currentOffset += UInt64(data.count)
            lastLogStat = StatSnapshot(
                exists: true,
                mtimeSec: fdStat.mtimeSec,
                mtimeNsec: fdStat.mtimeNsec,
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
                logger?.log("[dooray-log] read error: \(error)")
            }
        }
    }

    private func processLine(_ rawLine: String, emitEvents: Bool) {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))

        if let block = pendingBlock {
            pendingBlock = nil
            if handlePendingBlock(block, line: line, emitEvents: emitEvents) {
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
            let now = clock.now()
            mapLock.lock()
            lastViewReloadAt = now
            isAwaitingPostReloadChannelSync = true
            mapLock.unlock()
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
                emit(.channelMappingDiscovered(title: title, channelId: channelId))
            }
        }
    }

    private func handlePendingBlock(_ block: PendingBlock, line: String, emitEvents: Bool) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.hasPrefix("["), let range = line.range(of: " -> ") else { return false }
        let lhsRaw = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsRaw = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)

        switch block {
        case .tenantData:
            let lhsUnquoted = lhsRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let unquoted = rhsRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if DoorayDeepLinkResolver.isStrictAsciiDigits(unquoted) {
                setActiveChannelId(unquoted)
                if emitEvents && unquoted != lhsUnquoted {
                    let now = clock.now()
                    mapLock.lock()
                    let inReloadWindow = lastViewReloadAt.map { now.timeIntervalSince($0) <= reloadGuardWindow } ?? false
                    let awaitingHydration = isAwaitingPostReloadChannelSync && inReloadWindow
                    isAwaitingPostReloadChannelSync = false
                    mapLock.unlock()

                    if awaitingHydration {
                        logger?.log("[dooray-log] channel hydrated after reload -> \(unquoted) (awaiting unread decrease)")
                    } else {
                        recordChannelReadTime(unquoted)
                        let titles = titlesForChannel(unquoted)
                        logger?.log("[dooray-log] channel opened -> \(unquoted)")
                        emit(.channelRead(channelId: unquoted, knownTitles: titles))
                    }
                }
            } else if DoorayDeepLinkResolver.isStrictAsciiDigits(lhsUnquoted)
                        && (unquoted.isEmpty || unquoted == "null" || unquoted == "undefined") {
                setActiveChannelId(nil)
            }
            return true

        case .countStore:
            guard let oldCount = Int(lhsRaw), let newCount = Int(rhsRaw) else {
                return false
            }
            mapLock.lock()
            currentUnreadCount = newCount
            if newCount > oldCount {
                lastAllReadAt = nil
                zeroObservedAt = nil
            }
            mapLock.unlock()

            if newCount > 0 {
                cancelPendingAllRead()
                if emitEvents && newCount < oldCount, let active = activeChannelId {
                    recordChannelReadTime(active)
                    let titles = titlesForChannel(active)
                    logger?.log("[dooray-log] unread decreased (\(oldCount)->\(newCount)) on active channel \(active)")
                    emit(.channelRead(channelId: active, knownTitles: titles))
                }
            } else if emitEvents && newCount == 0 && oldCount > 0 {
                scheduleAllReadConfirmation()
            }
            return true
        }
    }
}
