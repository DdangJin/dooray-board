import Darwin
import DoorayBoardCore
import Foundation

public final class DoorayLogWatcher: @unchecked Sendable, ReadSyncWatcherPort {
    private static let lineTrimChars = CharacterSet(charactersIn: "\r\n")
    private static let quoteTrimChars = CharacterSet(charactersIn: "\"")
    private static let markerTenantDataBytes = Data("TenantDataStore.data :: Set".utf8)
    private static let markerCountStoreBytes = Data("CountStore.data :: Set".utf8)
    private static let markerNotiBytes = Data("노티 :: {".utf8)
    private static let markerDeepLinkBytes = Data("DEEP LINK ::".utf8)
    private static let markerViewUrlBytes = Data("ViewUrlStore.data :: Set".utf8)
    private static let markerViewActionBytes = Data("ViewAction :: URL 이동 완료".utf8)
    private static let markerErrorBytes = Data("에러".utf8)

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
    private let watchQueueKey = DispatchSpecificKey<Bool>()
    private lazy var dirMonitor = DirectoryEventMonitor(
        path: logDirPath,
        queue: watchQueue,
        onEvent: { [weak self] in
            self?.handleFileSystemEvent()
        },
        onOpenFailure: { [weak self] err in
            self?.logger?.log("dooray-log", "directoryWatchFailed", level: .warning, fields: ["errno": .number(err)])
        }
    )
    private lazy var fileMonitor = FileEventMonitor(
        path: logFilePath,
        queue: watchQueue,
        onEvent: { [weak self] in
            self?.handleFileSystemEvent()
        }
    )

    private var pollToken: (any SchedulerToken)?
    private var kqueueDebounceWorkItem: DispatchWorkItem?
    private var mappingPersistToken: (any SchedulerToken)?
    private var hasPendingMappingPersist = false
    private var currentInode: UInt64 = 0
    private var currentOffset: UInt64 = 0
    private var lastLogStat: StatSnapshot?
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var isUsingKqueueMode = false
    private var isSeedingRotatedFile = false
    private var partialDataBuffer = Data()
    private var pendingBlock: PendingBlock?
    private var pendingBlockRemainingLines: Int = 0

    public var isUsingKqueueModeForTesting: Bool {
        watchQueue.sync { isUsingKqueueMode }
    }

    public func syncForTesting() {
        watchQueue.sync {}
    }

    private let mapLock = NSLock()
    private var titleToChannelId: [String: String] = [:]
    private var normalizedTitleKeys: [String: Set<String>] = [:]
    private var strippedTitleKeys: [String: Set<String>] = [:]
    private var longTitleKeys: Set<String> = []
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
    private var recentSeedTransitions: [ChannelTransitionRecord] = []
    private var recentThreadCandidates: [String] = []
    private var _onThreadCandidates: (@Sendable ([String]) -> Void)?

    public var onThreadCandidates: (@Sendable ([String]) -> Void)? {
        get { mapLock.withLock { _onThreadCandidates } }
        set { mapLock.withLock { _onThreadCandidates = newValue } }
    }
    private var _onEvent: (@Sendable (ReadSyncEvent) -> Void)?
    private var _onSeededTransitions: (@Sendable ([ChannelTransitionRecord], String?) -> Void)?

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

    public var onSeededTransitions: (@Sendable ([ChannelTransitionRecord], String?) -> Void)? {
        get {
            mapLock.lock()
            defer { mapLock.unlock() }
            return _onSeededTransitions
        }
        set {
            mapLock.lock()
            _onSeededTransitions = newValue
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
        self.watchQueue.setSpecific(key: watchQueueKey, value: true)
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
            self.flushMappingPersistLocked()
        }
    }

    public func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.seedFromExistingLog()
            self.dirMonitor.start()
            self.fileMonitor.start()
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
        resetLineParser()
        kqueueDebounceWorkItem?.cancel()
        kqueueDebounceWorkItem = nil
        mapLock.lock()
        isAwaitingPostReloadChannelSync = false
        zeroObservedAt = nil
        mapLock.unlock()
        cancelPendingAllRead()
        flushMappingPersistLocked()
        pollToken?.cancel()
        pollToken = nil
        fileMonitor.stop()
        dirMonitor.stop()
    }

    public func lookupChannelId(forTitle title: String) -> String? {
        mapLock.lock()
        defer { mapLock.unlock() }
        return lookupChannelIdLocked(forTitle: title)
    }

    private func indexTitleKeyLocked(_ title: String) {
        let norm = ChannelTitleMatcher.comparisonKey(title)
        guard !norm.isEmpty else { return }
        normalizedTitleKeys[norm, default: []].insert(title)
        let info = ChannelTitleMatcher.stripTenantInfo(from: norm)
        if !info.stripped.isEmpty {
            strippedTitleKeys[info.stripped, default: []].insert(title)
        }
        if title.utf16.count > 120 {
            longTitleKeys.insert(title)
        }
    }

    private func unindexTitleKeyLocked(_ title: String) {
        longTitleKeys.remove(title)
        let norm = ChannelTitleMatcher.comparisonKey(title)
        guard !norm.isEmpty else { return }
        normalizedTitleKeys[norm]?.remove(title)
        if normalizedTitleKeys[norm]?.isEmpty == true {
            normalizedTitleKeys.removeValue(forKey: norm)
        }
        let info = ChannelTitleMatcher.stripTenantInfo(from: norm)
        if !info.stripped.isEmpty {
            strippedTitleKeys[info.stripped]?.remove(title)
            if strippedTitleKeys[info.stripped]?.isEmpty == true {
                strippedTitleKeys.removeValue(forKey: info.stripped)
            }
        }
    }

    private func bestMatchingKeyLocked(from candidates: [String]) -> String? {
        candidates.max { lhs, rhs in
            let lDate = titleLastSeenAt[lhs] ?? Date.distantPast
            let rDate = titleLastSeenAt[rhs] ?? Date.distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs.utf16.count < rhs.utf16.count
        }
    }

    private func lookupChannelIdLocked(forTitle title: String) -> String? {
        if let exact = titleToChannelId[title] {
            return exact
        }
        let normTitle = ChannelTitleMatcher.comparisonKey(title)
        guard !normTitle.isEmpty else { return nil }
        if let exactNormKeys = normalizedTitleKeys[normTitle], !exactNormKeys.isEmpty,
           let best = bestMatchingKeyLocked(from: Array(exactNormKeys)) {
            return titleToChannelId[best]
        }

        let titleInfo = ChannelTitleMatcher.stripTenantInfo(from: normTitle)
        if !titleInfo.stripped.isEmpty, let strippedCandidates = strippedTitleKeys[titleInfo.stripped] {
            let compatible = strippedCandidates.filter { key in
                let keyNorm = ChannelTitleMatcher.comparisonKey(key)
                if keyNorm == normTitle { return true }
                let keyInfo = ChannelTitleMatcher.stripTenantInfo(from: keyNorm)
                return !(titleInfo.hadPrefix && keyInfo.hadPrefix)
            }
            if let best = bestMatchingKeyLocked(from: Array(compatible)) {
                return titleToChannelId[best]
            }
        }

        if title.utf16.count >= 80, !longTitleKeys.isEmpty {
            let candidateDict = longTitleKeys.reduce(into: [String: String]()) { dict, key in
                if let val = titleToChannelId[key] { dict[key] = val }
            }
            if !candidateDict.isEmpty,
               let match = ChannelTitleMatcher.lookupChannelId(
                   forTitle: title,
                   in: candidateDict,
                   lastSeenAt: titleLastSeenAt
               ) {
                return match
            }
        }
        if title.utf16.count > 120 {
            let longEnoughKeys = titleToChannelId.filter { $0.key.utf16.count >= 80 }
            if !longEnoughKeys.isEmpty {
                return ChannelTitleMatcher.lookupChannelId(
                    forTitle: title,
                    in: longEnoughKeys,
                    lastSeenAt: titleLastSeenAt
                )
            }
        }
        return nil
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

    private func bestTitleForChannelLocked(_ channelId: String) -> String? {
        guard let titles = channelIdToTitles[channelId], !titles.isEmpty else { return nil }
        return titles.max { lhs, rhs in
            let lDate = titleLastSeenAt[lhs] ?? Date.distantPast
            let rDate = titleLastSeenAt[rhs] ?? Date.distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs.utf16.count < rhs.utf16.count
        }
    }

    private func pruneMappingsLocked(highWater: Int = 550, targetLimit: Int = 450) {
        guard titleToChannelId.count > highWater else { return }
        let sortedOldestFirst = titleToChannelId.keys.sorted { lhs, rhs in
            if lhs == "Dooray! News" { return false }
            if rhs == "Dooray! News" { return true }
            let lDate = titleLastSeenAt[lhs] ?? Date.distantPast
            let rDate = titleLastSeenAt[rhs] ?? Date.distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs < rhs
        }
        let excess = max(0, titleToChannelId.count - targetLimit)
        for key in sortedOldestFirst.prefix(excess) {
            if let chId = titleToChannelId.removeValue(forKey: key) {
                channelIdToTitles[chId]?.remove(key)
                if channelIdToTitles[chId]?.isEmpty == true {
                    channelIdToTitles.removeValue(forKey: chId)
                }
            }
            titleLastSeenAt.removeValue(forKey: key)
            unindexTitleKeyLocked(key)
        }
    }

    private func recordMapping(title: String, channelId: String, persist: Bool, pruneNow: Bool = true) {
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
        if prev == nil {
            indexTitleKeyLocked(title)
        }
        if pruneNow {
            pruneMappingsLocked(highWater: 500, targetLimit: 500)
        }
        if persist && changed {
            hasPendingMappingPersist = true
        }
        mapLock.unlock()
    }

    private func scheduleMappingPersistLocked() {
        mapLock.lock()
        let needsPersist = hasPendingMappingPersist
        mapLock.unlock()
        guard needsPersist else { return }
        if mappingPersistToken != nil { return }
        mappingPersistToken = scheduler.scheduleOnce(after: 1.0) { [weak self] in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.watchQueueKey) == true {
                self.flushMappingPersistLocked()
            } else {
                self.watchQueue.async { [weak self] in
                    self?.flushMappingPersistLocked()
                }
            }
        }
    }

    private func flushMappingPersistLocked() {
        mappingPersistToken?.cancel()
        mappingPersistToken = nil
        mapLock.lock()
        let needsPersist = hasPendingMappingPersist
        hasPendingMappingPersist = false
        let snapshot = needsPersist ? titleToChannelId : nil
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
            let beforeDate = self.zeroObservedAt ?? self.clock.now()
            if isZero {
                self.lastAllReadAt = beforeDate
                self.zeroObservedAt = nil
            }
            self.mapLock.unlock()

            guard isZero else { return }
            self.logger?.log("dooray-log", "allReadConfirmed")
            self.emit(.allReadBefore(beforeDate))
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

    private func resetPendingBlock() {
        pendingBlock = nil
        pendingBlockRemainingLines = 0
    }

    private func resetLineParser() {
        partialDataBuffer = Data()
        resetPendingBlock()
    }

    private func seedFromExistingLog() {
        currentInode = 0
        currentOffset = 0
        lastLogStat = nil
        resetLineParser()
        mapLock.lock()
        recentSeedTransitions.removeAll()
        recentThreadCandidates.removeAll(keepingCapacity: true)
        mapLock.unlock()

        // 1. Seed from persisted SettingsStore cache
        if let cached = settingsStore?.load().cachedTitleToChannelId, !cached.isEmpty {
            mapLock.lock()
            for (t, ch) in cached {
                titleToChannelId[t] = ch
                channelIdToTitles[ch, default: []].insert(t)
                titleLastSeenAt[t] = Date.distantPast
                indexTitleKeyLocked(t)
            }
            pruneMappingsLocked(highWater: 500, targetLimit: 500)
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

        // 3. Seed from current log.log in 256KB chunks and position cursor at EOF
        if FileManager.default.fileExists(atPath: logFilePath) {
            seedCurrentLogStreaming()
        } else {
            logger?.log("dooray-log", "logFileMissing")
        }

        mapLock.lock()
        pruneMappingsLocked(highWater: 500, targetLimit: 500)
        let snapshot = titleToChannelId
        let titleCount = snapshot.count
        let activeSnapshot = currentActiveChannelId
        let unreadCount = currentUnreadCount
        let seededTransitions = recentSeedTransitions
        let seededHandler = _onSeededTransitions
        mapLock.unlock()
        if !recentThreadCandidates.isEmpty { onThreadCandidates?(recentThreadCandidates) }

        if !snapshot.isEmpty {
            settingsStore?.update { $0.cachedTitleToChannelId = snapshot }
        }
        if let seededHandler, !seededTransitions.isEmpty {
            if let callbackQueue {
                callbackQueue.async {
                    seededHandler(seededTransitions, activeSnapshot)
                }
            } else {
                seededHandler(seededTransitions, activeSnapshot)
            }
        }
        logger?.log("dooray-log", "seeded", fields: [
            "titleCount": .number(titleCount),
            "hasActiveChannel": .bool(activeSnapshot != nil),
            "unreadCount": .number(unreadCount),
            "offset": .number(currentOffset),
        ])
    }

    private func seedCurrentLogStreaming() {
        guard let fh = FileHandle(forReadingAtPath: logFilePath) else {
            lastLogStat = StatSnapshot(exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0, inode: 0)
            return
        }
        defer { try? fh.close() }

        let fdStat = StatSnapshot.capture(fileDescriptor: fh.fileDescriptor)
        guard fdStat.exists else { return }
        currentInode = fdStat.inode
        let totalSize = UInt64(max(0, fdStat.size))
        let chunkSize = 256 * 1024
        let newlineByte: UInt8 = 0x0A
        var buffer = Data()

        while currentOffset < totalSize {
            let remaining = totalSize - currentOffset
            let toRead = Int(min(UInt64(chunkSize), remaining))
            let chunk = (try? fh.read(upToCount: toRead)) ?? Data()
            if chunk.isEmpty { break }
            currentOffset += UInt64(chunk.count)
            buffer.append(chunk)

            var lineStart = buffer.startIndex
            while let nlIdx = buffer[lineStart...].firstIndex(of: newlineByte) {
                let lineData = buffer[lineStart..<nlIdx]
                if shouldDecodeLineData(lineData, emitEvents: false) {
                    processLine(String(decoding: lineData, as: UTF8.self), emitEvents: false)
                }
                lineStart = buffer.index(after: nlIdx)
            }
            if lineStart < buffer.endIndex {
                let leftover = Data(buffer[lineStart...])
                buffer = leftover.count > 1_048_576 ? Data() : leftover
            } else {
                buffer.removeAll(keepingCapacity: true)
            }
        }
        partialDataBuffer = buffer
        lastLogStat = StatSnapshot(
            exists: true,
            mtimeSec: fdStat.mtimeSec,
            mtimeNsec: fdStat.mtimeNsec,
            size: Int64(currentOffset),
            inode: currentInode
        )
    }

    private func seedStaticFile(atPath path: String) {
        guard let fh = FileHandle(forReadingAtPath: path) else {
            return
        }
        isSeedingRotatedFile = true
        defer {
            resetPendingBlock()
            isSeedingRotatedFile = false
            try? fh.close()
        }
        var buffer = Data()
        let chunkSize = 256 * 1024
        let maxRotatedSeedBytes: UInt64 = 8 * 1024 * 1024
        let fdStat = StatSnapshot.capture(fileDescriptor: fh.fileDescriptor)
        if fdStat.exists, UInt64(max(0, fdStat.size)) > maxRotatedSeedBytes {
            try? fh.seek(toOffset: UInt64(fdStat.size) - maxRotatedSeedBytes)
            // Discard potentially partial first line after mid-file seek
            while true {
                let probe = (try? fh.read(upToCount: 4096)) ?? Data()
                if probe.isEmpty { break }
                if let nlIdx = probe.firstIndex(of: 0x0A) {
                    let afterNL = probe.index(after: nlIdx)
                    if afterNL < probe.endIndex {
                        buffer.append(probe[afterNL...])
                    }
                    break
                }
            }
        }
        let newlineByte: UInt8 = 0x0A
        while true {
            let chunk = (try? fh.read(upToCount: chunkSize)) ?? Data()
            if chunk.isEmpty { break }
            buffer.append(chunk)
            var lineStart = buffer.startIndex
            while let nlIdx = buffer[lineStart...].firstIndex(of: newlineByte) {
                let lineData = buffer[lineStart..<nlIdx]
                if shouldDecodeLineData(lineData, emitEvents: false) {
                    let line = String(decoding: lineData, as: UTF8.self)
                    processLine(line, emitEvents: false)
                }
                lineStart = buffer.index(after: nlIdx)
            }
            if lineStart < buffer.endIndex {
                let remaining = Data(buffer[lineStart...])
                buffer = remaining.count > 1_048_576 ? Data() : remaining
            } else {
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if !buffer.isEmpty, shouldDecodeLineData(buffer, emitEvents: false) {
            processLine(String(decoding: buffer, as: UTF8.self), emitEvents: false)
        }
    }

    private func handleFileSystemEvent() {
        guard isRunning else { return }
        if kqueueDebounceWorkItem != nil {
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            self.kqueueDebounceWorkItem = nil
            self.readNewBytes(emitEvents: true)
        }
        kqueueDebounceWorkItem = item
        watchQueue.asyncAfter(deadline: .now() + 0.06, execute: item)
    }

    private func schedulePollTimerLocked() {
        pollToken?.cancel()
        pollToken = nil
        guard isRunning else { return }
        let fileExists = StatSnapshot.capture(path: logFilePath).exists
        let hasKqueue = dirMonitor.isWatching && (fileMonitor.isWatching || !fileExists)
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
                self.readNewBytes(emitEvents: true)
            } else {
                self.watchQueue.async { [weak self] in
                    self?.readNewBytes(emitEvents: true)
                }
            }
        }
    }

    private func shouldDecodeLineData(_ lineData: Data, emitEvents: Bool) -> Bool {
        if isSeedingRotatedFile {
            return lineData.range(of: Self.markerNotiBytes) != nil
        }
        if pendingBlock != nil { return true }
        if lineData.range(of: Self.markerTenantDataBytes) != nil
            || lineData.range(of: Self.markerCountStoreBytes) != nil
            || lineData.range(of: Self.markerNotiBytes) != nil {
            return true
        }
        guard emitEvents else { return false }
        return lineData.range(of: Self.markerDeepLinkBytes) != nil
            || lineData.range(of: Self.markerViewUrlBytes) != nil
            || lineData.range(of: Self.markerViewActionBytes) != nil
            || lineData.range(of: Self.markerErrorBytes) != nil
    }

    private func readNewBytes(emitEvents: Bool, allowDirWatch: Bool = true) {
        if emitEvents && allowDirWatch {
            guard isRunning else { return }
            if !dirMonitor.isWatching {
                dirMonitor.ensureWatching()
            }
            let fileExists = StatSnapshot.capture(path: logFilePath).exists
            if fileExists && !fileMonitor.isWatching {
                fileMonitor.ensureWatching()
            }
            let hasKqueue = dirMonitor.isWatching && (fileMonitor.isWatching || !fileExists)
            if hasKqueue != isUsingKqueueMode {
                schedulePollTimerLocked()
            }
        }

        // Fast stat pre-check to avoid 120 open/fstat/close syscalls/min when idle,
        // while keeping post-open fstat for TOCTOU safety whenever the file changed.
        if emitEvents, let prevStat = lastLogStat {
            let preStat = StatSnapshot.capture(path: logFilePath)
            if !preStat.exists {
                lastLogStat = preStat
                return
            }
            if prevStat.exists, prevStat == preStat, Int64(currentOffset) == preStat.size {
                return
            }
        }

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
            resetLineParser()
            mapLock.lock()
            isAwaitingPostReloadChannelSync = false
            mapLock.unlock()
            cancelPendingAllRead()
            if emitEvents {
                fileMonitor.reset()
                logger?.log("dooray-log", "logRotated")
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
            let chunkSize = 256 * 1024
            let newlineByte: UInt8 = 0x0A
            var totalBytesRead = 0
            while true {
                let data = try fh.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { break }
                totalBytesRead += data.count
                currentOffset += UInt64(data.count)
                partialDataBuffer.append(data)

                var lineStart = partialDataBuffer.startIndex
                while let nlIdx = partialDataBuffer[lineStart...].firstIndex(of: newlineByte) {
                    let lineData = partialDataBuffer[lineStart..<nlIdx]
                    if shouldDecodeLineData(lineData, emitEvents: emitEvents) {
                        let line = String(decoding: lineData, as: UTF8.self)
                        processLine(line, emitEvents: emitEvents)
                    }
                    lineStart = partialDataBuffer.index(after: nlIdx)
                }
                if lineStart < partialDataBuffer.endIndex {
                    let remaining = Data(partialDataBuffer[lineStart...])
                    partialDataBuffer = remaining.count > 1_048_576 ? Data() : remaining
                } else if data.count > 65_536 {
                    partialDataBuffer = Data()
                } else {
                    partialDataBuffer.removeAll(keepingCapacity: true)
                }
            }
            guard totalBytesRead > 0 else {
                lastLogStat = fdStat
                return
            }
            lastLogStat = StatSnapshot(
                exists: true,
                mtimeSec: fdStat.mtimeSec,
                mtimeNsec: fdStat.mtimeNsec,
                size: Int64(currentOffset),
                inode: currentInode
            )
            mapLock.lock()
            pruneMappingsLocked(highWater: 500, targetLimit: 500)
            mapLock.unlock()
            if emitEvents {
                scheduleMappingPersistLocked()
            }
        } catch {
            if emitEvents {
                logger?.log("dooray-log", "readFailed", level: .warning, fields: ["errorCode": .number((error as NSError).code)])
            }
        }
    }

    private func processLine(_ rawLine: String, emitEvents: Bool) {
        let line = rawLine.trimmingCharacters(in: Self.lineTrimChars)

        if let block = pendingBlock {
            if handlePendingBlock(block, line: line, emitEvents: emitEvents) {
                resetPendingBlock()
                return
            }
            pendingBlockRemainingLines -= 1
            if pendingBlockRemainingLines <= 0 {
                pendingBlock = nil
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
            pendingBlockRemainingLines = 3
            return
        }

        if line.contains("CountStore.data :: Set") {
            pendingBlock = .countStore
            pendingBlockRemainingLines = 3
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

            recordMapping(title: title, channelId: channelId, persist: emitEvents, pruneNow: false)
            // The title is only a discovery hint. A detail response must confirm the channel type.
            if title.contains(" | "), DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) {
                if emitEvents {
                    onThreadCandidates?([channelId])
                } else {
                    recentThreadCandidates.removeAll { $0 == channelId }
                    recentThreadCandidates.append(channelId)
                    if recentThreadCandidates.count > 20 { recentThreadCandidates.removeFirst() }
                }
            }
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
            let lhsUnquoted = lhsRaw.trimmingCharacters(in: Self.quoteTrimChars)
            let unquoted = rhsRaw.trimmingCharacters(in: Self.quoteTrimChars)
            if DoorayDeepLinkResolver.isStrictAsciiDigits(unquoted) {
                let fromChannelId = DoorayDeepLinkResolver.isStrictAsciiDigits(lhsUnquoted) ? lhsUnquoted : nil
                setActiveChannelId(unquoted)
                if unquoted != lhsUnquoted {
                    mapLock.lock()
                    let fromTitle = fromChannelId.flatMap { bestTitleForChannelLocked($0) }
                    let toKnownTitles = channelIdToTitles[unquoted] ?? []
                    let transition = ChannelTransitionRecord(
                        fromChannelId: fromChannelId,
                        toChannelId: unquoted,
                        fromTitle: fromTitle,
                        toKnownTitles: toKnownTitles
                    )
                    if !emitEvents && !isSeedingRotatedFile {
                        recentSeedTransitions.append(transition)
                        if recentSeedTransitions.count > 12 {
                            recentSeedTransitions.removeFirst(recentSeedTransitions.count - 12)
                        }
                    }
                    mapLock.unlock()

                    if emitEvents {
                        emit(.channelTransition(transition))
                        if unquoted != AppConstants.doorayThreadsOverviewChannelId {
                            let now = clock.now()
                            mapLock.lock()
                            let inReloadWindow = lastViewReloadAt.map { now.timeIntervalSince($0) <= reloadGuardWindow } ?? false
                            let awaitingHydration = isAwaitingPostReloadChannelSync && inReloadWindow
                            isAwaitingPostReloadChannelSync = false
                            mapLock.unlock()

                            if awaitingHydration {
                                logger?.log("dooray-log", "channelHydrated", level: .debug)
                            } else {
                                recordChannelReadTime(unquoted)
                                logger?.log("dooray-log", "channelOpened", level: .debug)
                                emit(.channelRead(channelId: unquoted, knownTitles: toKnownTitles))
                            }
                        }
                    }
                }
                return true
            } else if DoorayDeepLinkResolver.isStrictAsciiDigits(lhsUnquoted)
                        && (unquoted.isEmpty || unquoted == "null" || unquoted == "undefined") {
                setActiveChannelId(nil)
                return true
            }
            return false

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
                if emitEvents && newCount < oldCount,
                   let active = activeChannelId {
                    if active == AppConstants.doorayThreadsOverviewChannelId {
                        logger?.log("dooray-log", "unreadDecreased", level: .debug, fields: [
                            "previousCount": .number(oldCount), "count": .number(newCount), "view": "threadsOverview",
                        ])
                        emit(.threadsOverviewUnreadDecreased)
                    } else {
                        recordChannelReadTime(active)
                        let titles = titlesForChannel(active)
                        logger?.log("dooray-log", "unreadDecreased", level: .debug, fields: [
                            "previousCount": .number(oldCount), "count": .number(newCount), "view": "channel",
                        ])
                        emit(.channelRead(channelId: active, knownTitles: titles))
                    }
                } else if emitEvents && newCount > oldCount {
                    emit(.unreadCountIncreased(oldCount: oldCount, newCount: newCount))
                }
            } else if emitEvents && newCount == 0 && oldCount > 0 {
                scheduleAllReadConfirmation()
            }
            return true
        }
    }
}
