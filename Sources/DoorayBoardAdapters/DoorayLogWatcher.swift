import Darwin
import DoorayBoardCore
import Foundation

public final class DoorayLogWatcher: @unchecked Sendable, ReadSyncWatcherPort {
    private static let lineTrimChars = CharacterSet(charactersIn: "\r\n")
    private static let quoteTrimChars = CharacterSet(charactersIn: "\"")
    private static let markerTenantData = "TenantDataStore.data :: Set"
    private static let markerCountStore = "CountStore.data :: Set"
    private static let markerNoti = "노티 :: {"
    private static let markerTenantDataBytes = Data(markerTenantData.utf8)
    private static let markerCountStoreBytes = Data(markerCountStore.utf8)
    private static let markerNotiBytes = Data(markerNoti.utf8)
    private static let markerDeepLinkBytes = Data("DEEP LINK ::".utf8)
    private static let markerViewUrlBytes = Data("ViewUrlStore.data :: Set".utf8)
    private static let markerViewActionBytes = Data("ViewAction :: URL 이동 완료".utf8)
    private static let markerErrorBytes = Data("에러".utf8)
    private static let logReadChunkSize = 256 * 1024
    private static let cursorAnchorBytes = 1024

    private struct LogRecordBuffer {
        private static let maxRecordBytes = 1_048_576

        private(set) var partial = Data()
        var discardingUntilNewline = false

        mutating func consume(_ chunk: Data, onRecord: (Data?, Int) -> Void) {
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 0x0A)
                let end = newline ?? chunk.endIndex
                if !discardingUntilNewline {
                    if end - start > Self.maxRecordBytes - partial.count {
                        partial = Data()
                        discardingUntilNewline = true
                    } else if newline != nil && partial.isEmpty {
                        onRecord(chunk[start..<end], end - chunk.startIndex)
                    } else {
                        partial.append(chunk[start..<end])
                        if newline != nil {
                            onRecord(partial, end - chunk.startIndex)
                            partial.removeAll(keepingCapacity: partial.count <= 65_536)
                        }
                    }
                }
                guard let newline else { return }
                if discardingUntilNewline {
                    onRecord(nil, end - chunk.startIndex)
                    discardingUntilNewline = false
                }
                start = chunk.index(after: newline)
            }
        }
    }

    private enum PendingBlock {
        case tenantData(Date?)
        case countStore(Date?)
    }

    // Only used on watchQueue, and only for subscribed record headers.
    private lazy var timestampParser: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    private let logDirPath: String
    private let logFilePath: String
    private let allReadConfirmDelay: TimeInterval
    private let reloadAllReadConfirmDelay: TimeInterval
    private let reloadGuardWindow: TimeInterval = 5.0
    private let clock: any ClockPort
    private let readClock: ReadClock
    private let calendar: any CalendarPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?
    private let apiHostProvider: (@Sendable () -> String?)?
    private let accountScopeProvider: (@Sendable (String?) -> AccountScope)?
    // Whose log records these are. Records from before it was known belong to no verified account.
    private struct LogOwner: Equatable {
        let tenantDiscriminator: String
        let accountDiscriminator: String?
    }
    private var logOwner: LogOwner?
    private var needsTenantLogBaseline = false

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
    private var currentLog: FileHandle?
    private var currentInode: UInt64 = 0
    private var currentOffset: UInt64 = 0
    private var cursorHead = Data()
    private var cursorTail = Data()
    private var lastLogStat: StatSnapshot?
    private var legacyReadSyncReady = false
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var isUsingKqueueMode = false
    private var currentLogRecords = LogRecordBuffer()
    private var pendingBlock: PendingBlock?
    private var pendingBlockRemainingLines: Int = 0

    public var isUsingKqueueModeForTesting: Bool {
        watchQueue.sync { isUsingKqueueMode }
    }

    public func syncForTesting() {
        watchQueue.sync {}
    }

    private let mapLock = NSLock()
    private var appliedHost: String?
    private var appliedAccount = AccountScope(generation: 0)
    private var awaitingAccountConfirmation = false
    private var tenantGeneration: UInt64 = 0
    // Rooms by title in the server's latest list, only to tell whether a title names a single room.
    private var roomsByTitle: [String: Set<String>]?
    private struct RoomObservationScope: Equatable {
        let host: String?
        let account: AccountScope
    }
    private struct UnlistedRooms {
        private static let limit = 256
        private var revisions: [String: UInt64] = [:]
        // A dropped ID cannot be checked against the directory. Titles stay unproven
        // for this scope without treating every subsequent unknown ID as new.
        private var overflowRevision: UInt64?
        var isEmpty: Bool { revisions.isEmpty && overflowRevision == nil }
        var newestRevision: UInt64 { max(revisions.values.max() ?? 0, overflowRevision ?? 0) }

        mutating func insert(_ id: String, revision: UInt64) -> Bool {
            guard revisions[id] == nil else { return false }
            if revisions.count < Self.limit {
                revisions[id] = revision
            } else {
                guard overflowRevision == nil else { return false }
                overflowRevision = revision
            }
            return true
        }

        mutating func removeListed(_ listed: Set<String>) {
            guard !revisions.isEmpty else { return }
            for id in listed {
                if revisions.removeValue(forKey: id) != nil, revisions.isEmpty { break }
            }
        }
    }

    private var serverDirectoryRoomIDs: Set<String> = []
    private var unlistedServerRooms = UnlistedRooms()
    private var pendingRoomObservations: (scope: RoomObservationScope, rooms: UnlistedRooms)?
    private var roomObservationRevision: UInt64 = 0
    private var directoryHasMissingNames = false
    private var allReadGeneration: UInt64 = 0
    private var dueAllRead: (observedAt: Date, clockGeneration: UInt64)?
    private var currentActiveChannelId: String?
    private var currentUnreadCount: Int?
    private var pendingAllReadToken: (any SchedulerToken)?
    private var lastViewReloadAt: Date?
    private var isAwaitingPostReloadChannelSync = false
    private var recentSeedTransitions: [ChannelTransitionRecord] = []
    private var recentThreadCandidates: [String] = []
    private var _onThreadCandidates: (@Sendable ([String], String?) -> Void)?
    private var _isConfirmedThread: (@Sendable (String, String?, UInt64?) -> Bool)?

    public var isConfirmedThread: (@Sendable (_ channelId: String, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Bool)? {
        get { mapLock.withLock { _isConfirmedThread } }
        set { mapLock.withLock { _isConfirmedThread = newValue } }
    }

    public var onThreadCandidates: (@Sendable (_ ids: [String], _ tenantHost: String?) -> Void)? {
        get { mapLock.withLock { _onThreadCandidates } }
        set { mapLock.withLock { _onThreadCandidates = newValue } }
    }
    private var _onEvent: (@Sendable (ReadSyncEvent) -> Void)?
    private var _onSeededTransitions: (@Sendable ([ChannelTransitionRecord], String?) -> Void)?

    private var requiresHost: Bool { apiHostProvider != nil }

    public struct AccountScope: Equatable, Sendable {
        enum Session: Equatable, Sendable {
            case unprofiled
            case awaitingProfile
            case confirmed(UInt64)
        }

        let generation: UInt64
        let discriminator: String?
        let session: Session

        public init(generation: UInt64) {
            self.init(generation: generation, session: .unprofiled)
        }

        init(generation: UInt64, discriminator: String? = nil, session: Session) {
            self.generation = generation
            self.discriminator = discriminator
            self.session = session
        }
    }

    private var currentHost: String? { apiHostProvider?()?.lowercased() }

    private func accountScope(for host: String?) -> AccountScope {
        accountScopeProvider?(host) ?? AccountScope(generation: 0)
    }

    // Legacy local-only watchers have no account provider. Once one is installed,
    // capture the applied generation with the host, not the generation at callback time.
    private func localReadOriginLocked() -> (host: String?, generation: UInt64?) {
        (appliedHost, accountScopeProvider == nil ? nil : appliedAccount.generation)
    }

    // Resolve the host outside mapLock. The account provider must be passive
    // so queries and callbacks can recheck ownership without reading credentials.
    private func hasCurrentTenantLocked(host: String?) -> Bool {
        !awaitingAccountConfirmation
            && (!requiresHost || (appliedHost != nil && appliedHost == host))
            && appliedAccount == accountScope(for: host)
    }

    public func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        let host = currentHost
        return mapLock.withLock {
            let origin = localReadOriginLocked()
            return tenantHost == origin.host && accountGeneration == origin.generation && hasCurrentTenantLocked(host: host)
        }
    }

    public var activeChannelId: String? {
        let host = currentHost
        return mapLock.withLock { hasCurrentTenantLocked(host: host) ? currentActiveChannelId : nil }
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
        readClock: ReadClock? = nil,
        calendar: any CalendarPort = SystemCalendar(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        apiHostProvider: (@Sendable () -> String?)? = nil,
        accountScopeProvider: (@Sendable (String?) -> AccountScope)? = nil
    ) {
        self.logDirPath = logDirPath
        self.logFilePath = logFilePath
        self.allReadConfirmDelay = allReadConfirmDelay
        self.reloadAllReadConfirmDelay = reloadAllReadConfirmDelay
        self.clock = clock
        self.readClock = readClock ?? ReadClock(clock: clock)
        self.calendar = calendar
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.apiHostProvider = apiHostProvider
        self.accountScopeProvider = accountScopeProvider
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
        closeCurrentLog()
        kqueueDebounceWorkItem?.cancel()
        kqueueDebounceWorkItem = nil
        mapLock.lock()
        isAwaitingPostReloadChannelSync = false
        lastViewReloadAt = nil
        mapLock.unlock()
        cancelPendingAllRead()
        pollToken?.cancel()
        pollToken = nil
        fileMonitor.stop()
        dirMonitor.stop()
    }

    public func isRoomTitleShared(_ title: String, besides channelId: String?) -> Bool {
        let host = currentHost
        return mapLock.withLock {
            // An unlisted or unnamed room could have any title.
            guard let roomsByTitle, unlistedServerRooms.isEmpty, !directoryHasMissingNames, hasCurrentTenantLocked(host: host) else {
                return true
            }
            return roomsByTitle[Self.titleKey(title)]?.contains { $0 != channelId } == true
        }
    }

    private static func titleKey(_ title: String) -> String {
        ChannelTitleMatcher.strippingMultiTenantPrefix(ChannelTitleMatcher.comparisonKey(title))
    }

    // A message gives us a room ID, not its title. The title is unproven until the
    // asynchronous directory refresh lists the room.
    func observeServerRoomMessage(_ id: String, tenantHost: String?, accountGeneration: UInt64) -> Bool {
        guard currentHost == tenantHost, !requiresHost || tenantHost != nil else { return false }
        return mapLock.withLock {
            let account = accountScope(for: tenantHost)
            guard account.generation == accountGeneration, account.session != .awaitingProfile else { return false }
            let revision = roomObservationRevision &+ 1
            guard appliedHost == tenantHost, appliedAccount == account, !awaitingAccountConfirmation else {
                // The first directory is already on its way. Keep the observation separate
                // from the old account's membership until the log watcher adopts this scope.
                let scope = RoomObservationScope(host: tenantHost, account: account)
                if pendingRoomObservations?.scope != scope {
                    pendingRoomObservations = (scope, UnlistedRooms())
                }
                if pendingRoomObservations?.rooms.insert(id, revision: revision) == true {
                    roomObservationRevision = revision
                }
                return false
            }
            guard !serverDirectoryRoomIDs.contains(id), unlistedServerRooms.insert(id, revision: revision) else { return false }
            roomObservationRevision = revision
            return true
        }
    }

    func unlistedRoomRevision(after coveredRevision: UInt64) -> UInt64? {
        mapLock.withLock {
            let newest = unlistedServerRooms.newestRevision
            return newest > coveredRevision ? newest : nil
        }
    }

    @discardableResult
    public func recordSimulatedRead(channelId: String?) -> SimulatedChannelRead? {
        let host = currentHost
        return mapLock.withLock {
            guard hasCurrentTenantLocked(host: host) else { return nil }
            guard let channelId, !channelId.isEmpty else { return nil }
            // A generation alone does not identify an owner in a never-profiled tenant.
            guard case .confirmed = appliedAccount.session, let tenantHost = appliedHost else { return nil }
            let (observedAt, clockGeneration) = readClock.sample()
            return SimulatedChannelRead(tenantHost: tenantHost, accountGeneration: appliedAccount.generation,
                                        observedAt: observedAt, clockGeneration: clockGeneration)
        }
    }

    /// Identifies the clock that dates of local reads belong to.
    public func captureReadClockGeneration() -> UInt64 {
        readClock.sample().generation
    }

    /// Adopts the rooms, titles and read positions the server confirmed.
    /// Publication finishes after any queued read event is delivered, or is rejected with it.
    public func recordServerRooms(
        _ rooms: [ServerRoom], tenantHost: String?, accountGeneration: UInt64, update: RoomDirectoryUpdate = .read,
        isCurrent: @escaping @Sendable () -> Bool = { true }, published: @escaping @Sendable (_ accepted: Bool) -> Void = { _ in }
    ) {
        watchQueue.async { [weak self] in
            var enqueued = false
            defer { if !enqueued { published(false) } }
            guard let self, isCurrent() else { return }
            // Adopt only the account that produced the result, not whichever account is current now.
            if self.currentHost == tenantHost, self.accountScope(for: tenantHost).generation == accountGeneration {
                self.readNewBytes(emitEvents: true)
            }
            let host = self.currentHost
            guard self.mapLock.withLock({
                self.appliedHost == tenantHost && self.appliedAccount.generation == accountGeneration
                    && self.hasCurrentTenantLocked(host: host)
            }) else {
                self.logger?.log("dooray-log", "serverRoomsIgnored", level: .warning, fields: ["count": .number(rooms.count)])
                return
            }
            guard isCurrent() else { return }
            if update != .read {
                var titles: [String: Set<String>] = [:]
                for room in rooms {
                    if let title = room.trimmedTitle { titles[Self.titleKey(title), default: []].insert(room.receipt.channelId) }
                }
                self.mapLock.withLock {
                    self.directoryHasMissingNames = update == .incompleteNames
                    self.serverDirectoryRoomIDs = Set(rooms.lazy.map(\.receipt.channelId))
                    self.unlistedServerRooms.removeListed(self.serverDirectoryRoomIDs)
                    self.roomsByTitle = titles
                }
            }
            enqueued = true
            self.publishRoomReads(rooms.map(\.receipt), tenantHost: tenantHost, accountGeneration: accountGeneration,
                                  replacesDirectory: update != .read, isCurrent: isCurrent, published: published)
        }
    }

    private func emitThreadCandidates(_ ids: [String]) {
        let host = currentHost
        let handler = mapLock.withLock { hasCurrentTenantLocked(host: host) ? _onThreadCandidates : nil }
        handler?(ids, host)
    }

    private func publishRoomReads(
        _ receipts: [RoomReadReceipt], tenantHost: String?, accountGeneration: UInt64, replacesDirectory: Bool,
        isCurrent: @escaping @Sendable () -> Bool, published: @escaping @Sendable (_ accepted: Bool) -> Void
    ) {
        let generation = mapLock.withLock { tenantGeneration }
        let handler = onEvent
        let callback: @Sendable () -> Void = { [weak self] in
            // Checking the connection may observe credentials; don't do it under mapLock.
            guard let self, isCurrent() else { published(false); return }
            let host = self.currentHost
            let accepted = self.mapLock.withLock {
                self.tenantGeneration == generation && self.appliedHost == tenantHost
                    && self.appliedAccount.generation == accountGeneration && self.hasCurrentTenantLocked(host: host)
            }
            if accepted {
                handler?(.roomsRead(receipts, tenantHost: tenantHost, accountGeneration: accountGeneration,
                                    replacesDirectory: replacesDirectory))
            }
            published(accepted)
        }
        if handler == nil { callback() } else { dispatchCallback(callback) }
    }

    private func emit(_ event: ReadSyncEvent, clockGeneration: UInt64? = nil) {
        guard let handler = onEvent else { return }
        deliver { [weak self] in
            guard let self else { return }
            if let clockGeneration, self.readClock.sample().generation != clockGeneration { return }
            handler(event)
        }
    }

    private func deliver(_ action: @escaping @Sendable () -> Void) {
        let generation = mapLock.withLock { tenantGeneration }
        dispatchCallback { [weak self] in
            guard let self else { return }
            let host = self.currentHost
            guard self.mapLock.withLock({
                self.tenantGeneration == generation && self.hasCurrentTenantLocked(host: host)
            }) else { return }
            action()
        }
    }

    private func dispatchCallback(_ callback: @escaping @Sendable () -> Void) {
        if let callbackQueue { callbackQueue.async(execute: callback) } else { callback() }
    }

    private func setActiveChannelId(_ channelId: String?) {
        mapLock.lock()
        currentActiveChannelId = channelId
        mapLock.unlock()
    }

    private func cancelPendingAllRead() {
        allReadGeneration &+= 1
        pendingAllReadToken?.cancel()
        pendingAllReadToken = nil
        dueAllRead = nil
    }

    private func scheduleAllReadConfirmation(observedAt: Date) {
        cancelPendingAllRead()
        let generation = allReadGeneration
        let evidence = mapLock.withLock { () -> (UInt64, Bool)? in
            let (now, generation) = readClock.sample()
            guard observedAt <= now else { return nil }
            return (generation, isInReloadWindow(at: observedAt))
        }
        guard let (clockGeneration, inReloadWindow) = evidence else { return }
        let delay = inReloadWindow ? max(allReadConfirmDelay, reloadAllReadConfirmDelay) : allReadConfirmDelay

        if delay <= 0 {
            confirmAllRead(observedAt: observedAt, clockGeneration: clockGeneration)
        } else {
            pendingAllReadToken = scheduler.scheduleOnce(after: delay) { [weak self] in
                guard let self else { return }
                let confirm = {
                    guard self.allReadGeneration == generation else { return }
                    self.pendingAllReadToken = nil
                    self.dueAllRead = (observedAt, clockGeneration)
                    // Catch a rebound already on disk but still inside the file-event debounce.
                    self.readNewBytes(emitEvents: true, allowDirWatch: false)
                }
                if DispatchQueue.getSpecific(key: self.watchQueueKey) == true {
                    confirm()
                } else {
                    self.watchQueue.sync(execute: confirm)
                }
            }
        }
    }

    private func confirmDueAllRead() {
        guard let due = dueAllRead, !hasUnfinishedCountStoreRecord() else { return }
        dueAllRead = nil
        confirmAllRead(observedAt: due.observedAt, clockGeneration: due.clockGeneration)
    }

    private func hasUnfinishedCountStoreRecord() -> Bool {
        let partial = currentLogRecords.partial
        let firstByte = partial.drop(while: { $0 == 0x20 || $0 == 0x09 }).first
        if case .countStore = pendingBlock, firstByte != 0x5B {
            // A new bracketed entry ends block lookahead; otherwise the value may still arrive.
            return true
        }
        guard !partial.isEmpty else { return false }
        let line = String(decoding: partial, as: UTF8.self)
        let notification = line.range(of: Self.markerNoti)
        let header = line[..<(notification?.lowerBound ?? line.endIndex)]
        if header.contains(Self.markerTenantData) { return false }
        if header.contains(Self.markerCountStore) { return true }
        guard notification == nil else { return false }

        // Look for a split marker after the optional bracketed timestamp/level prefix.
        var message = header.drop(while: { $0 == " " || $0 == "\t" })
        while message.first == "[" {
            guard let end = message.firstIndex(of: "]") else { return true }
            message = message[message.index(after: end)...].drop(while: { $0 == " " || $0 == "\t" })
        }
        return Self.markerCountStore.hasPrefix(message)
    }

    private func confirmAllRead(observedAt: Date, clockGeneration: UInt64) {
        let host = currentHost
        let origin = mapLock.withLock { () -> (host: String?, generation: UInt64?)? in
            guard readClock.sample().generation == clockGeneration,
                  hasCurrentTenantLocked(host: host), currentUnreadCount == 0 else { return nil }
            return localReadOriginLocked()
        }
        guard let origin else { return }
        logger?.log("dooray-log", "allReadConfirmed")
        emit(.allReadBefore(observedAt, tenantHost: origin.host, accountGeneration: origin.generation,
                            readClockGeneration: clockGeneration), clockGeneration: clockGeneration)
    }

    // A record first read after a rollback can still carry a previously higher local time.
    private func clockGeneration(forReadAt observedAt: Date) -> UInt64? {
        let (now, generation) = readClock.sample()
        return observedAt <= now ? generation : nil
    }

    private func resetPendingBlock() {
        pendingBlock = nil
        pendingBlockRemainingLines = 0
    }

    private func resetLogCursor() {
        currentOffset = 0
        cursorHead.removeAll()
        cursorTail.removeAll()
        lastLogStat = nil
        currentLogRecords = LogRecordBuffer()
        resetPendingBlock()
    }

    private func setLegacyReadSyncReady(_ ready: Bool) {
        guard legacyReadSyncReady != ready else { return }
        let event: LogEvent
        if ready {
            guard let currentLog, let evidence = ReadSyncReadiness.messengerLogReady(in: currentLog) else { return }
            event = evidence
        } else {
            event = ReadSyncReadiness.messengerLog.record(false)
        }
        legacyReadSyncReady = ready
        logger?.log(event)
    }

    private func closeCurrentLog() {
        setLegacyReadSyncReady(false)
        try? currentLog?.close()
        currentLog = nil
        currentInode = 0
        resetLogCursor()
    }

    private func seedFromExistingLog() {
        closeCurrentLog()
        cancelPendingAllRead()
        let host = currentHost
        let account = accountScope(for: host)
        let (previousHost, previousAccount, wasAwaitingAccount) = mapLock.withLock {
            (appliedHost, appliedAccount, awaitingAccountConfirmation)
        }
        let accountChanged = previousAccount.generation != account.generation
        let scopeChanged = previousHost != host || previousAccount != account
        let sessionBoundary = previousAccount.session != .unprofiled && previousAccount.session != account.session
        var reloadBoundary = needsTenantLogBaseline ? mapLock.withLock { lastViewReloadAt } : nil
        var waitsForAccount = account.session == .awaitingProfile || (wasAwaitingAccount && !scopeChanged)
        if requiresHost, let host, scopeChanged {
            let discriminator = DoorayDeepLinkResolver.tenantDiscriminator(for: host)
            let sameHost = logOwner?.tenantDiscriminator == discriminator
            waitsForAccount = waitsForAccount || (sameHost && logOwner?.accountDiscriminator != nil && account.discriminator == nil)
            if waitsForAccount {
                logOwner = nil
            } else if accountChanged || !sameHost || logOwner?.accountDiscriminator != account.discriminator {
                if accountChanged || logOwner != nil { reloadBoundary = clock.now() }
                logOwner = LogOwner(tenantDiscriminator: discriminator, accountDiscriminator: account.discriminator)
            }
        }
        // Earlier bytes do not name their account, and a session change leaves them unverified
        // even if the replacement profile ultimately identifies the same one.
        let skipHistory = accountChanged || sessionBoundary || wasAwaitingAccount
            || needsTenantLogBaseline || logOwner != nil
        mapLock.lock()
        if scopeChanged {
            tenantGeneration &+= 1
            appliedHost = host
            appliedAccount = account
            awaitingAccountConfirmation = waitsForAccount
            roomsByTitle = nil
            serverDirectoryRoomIDs.removeAll()
            let scope = RoomObservationScope(host: host, account: account)
            if let pendingRoomObservations, pendingRoomObservations.scope == scope {
                unlistedServerRooms = pendingRoomObservations.rooms
                self.pendingRoomObservations = nil
            } else {
                unlistedServerRooms = UnlistedRooms()
            }
            directoryHasMissingNames = false
            currentActiveChannelId = nil
            currentUnreadCount = nil
        }
        recentSeedTransitions.removeAll()
        recentThreadCandidates.removeAll(keepingCapacity: true)
        lastViewReloadAt = reloadBoundary
        isAwaitingPostReloadChannelSync = reloadBoundary != nil
        mapLock.unlock()

        guard !waitsForAccount, !requiresHost || host != nil else { return }

        needsTenantLogBaseline = skipHistory
        seedCurrentLogStreaming()

        mapLock.lock()
        let activeSnapshot = currentActiveChannelId
        let unreadCount = currentUnreadCount
        let seededTransitions = recentSeedTransitions
        let seededHandler = _onSeededTransitions
        mapLock.unlock()
        if !recentThreadCandidates.isEmpty { emitThreadCandidates(recentThreadCandidates) }

        if let seededHandler, !seededTransitions.isEmpty {
            deliver { seededHandler(seededTransitions, activeSnapshot) }
        }
        logger?.log("dooray-log", "seeded", fields: [
            "hasActiveChannel": .bool(activeSnapshot != nil),
            "unreadCount": .number(unreadCount),
            "offset": .number(currentOffset),
        ])
    }

    static func openRegularLog(atPath path: String) -> FileHandle? {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func seedCurrentLogStreaming() {
        guard let fh = Self.openRegularLog(atPath: logFilePath) else {
            if needsTenantLogBaseline {
                // Only a verified absence establishes an empty baseline.
                // An unreadable file or a dangling link may still hide history.
                var entry = stat()
                if lstat(logFilePath, &entry) == -1, errno == ENOENT {
                    needsTenantLogBaseline = false
                }
            }
            logger?.log("dooray-log", "logFileMissing")
            return
        }
        let fdStat = StatSnapshot.capture(fileDescriptor: fh.fileDescriptor)
        guard fdStat.exists else { return }
        currentLog = fh
        currentInode = fdStat.inode
        let totalSize = UInt64(fdStat.size)
        if needsTenantLogBaseline {
            // Existing bytes have no reliable tenant attribution. Keep the normal
            // cursor anchors, but do not join a trailing old fragment to new input.
            if (try? skipLogPrefix(totalSize, in: fh)) != nil {
                lastLogStat = fdStat
                needsTenantLogBaseline = false
            }
            return
        }

        if (try? readThrough(totalSize, from: fh, emitEvents: false)) == true {
            lastLogStat = fdStat
        }
    }

    private func skipLogPrefix(_ size: UInt64, in fh: FileHandle) throws {
        let count = Int(min(size, UInt64(Self.cursorAnchorBytes)))
        guard count > 0 else { return }
        try fh.seek(toOffset: 0)
        let head = try fh.read(upToCount: count) ?? Data()
        try fh.seek(toOffset: size - UInt64(count))
        let tail = try fh.read(upToCount: count) ?? Data()
        guard head.count == count, tail.count == count else { throw CocoaError(.fileReadUnknown) }
        currentOffset = size
        cursorHead = head
        cursorTail = tail
        currentLogRecords.discardingUntilNewline = tail.last != 0x0A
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

    private func shouldDecodeLineData(_ lineData: Data) -> Bool {
        if pendingBlock != nil
            || lineData.range(of: Self.markerTenantDataBytes) != nil
            || lineData.range(of: Self.markerCountStoreBytes) != nil {
            return true
        }
        if lineData.range(of: Self.markerNotiBytes) != nil { return true }
        return lineData.range(of: Self.markerDeepLinkBytes) != nil
            || lineData.range(of: Self.markerViewUrlBytes) != nil
            || lineData.range(of: Self.markerViewActionBytes) != nil
            || lineData.range(of: Self.markerErrorBytes) != nil
    }

    private func readNewBytes(emitEvents: Bool, allowDirWatch: Bool = true) {
        guard !emitEvents || !allowDirWatch || isRunning else { return }
        let host = currentHost
        let account = accountScope(for: host)
        // Regular samples let the clock notice a rollback between records.
        _ = readClock.sample()
        let (scopeChanged, waitsForAccount) = mapLock.withLock {
            (appliedHost != host || appliedAccount != account, awaitingAccountConfirmation)
        }
        if needsTenantLogBaseline || scopeChanged {
            seedFromExistingLog()
            return
        }
        guard !waitsForAccount, !requiresHost || host != nil else { return }
        let pathStat = StatSnapshot.capture(path: logFilePath)
        if emitEvents && allowDirWatch {
            if !dirMonitor.isWatching { dirMonitor.ensureWatching() }
            if pathStat.exists && !fileMonitor.isWatching { fileMonitor.ensureWatching() }
            let hasKqueue = dirMonitor.isWatching && (fileMonitor.isWatching || !pathStat.exists)
            if hasKqueue != isUsingKqueueMode { schedulePollTimerLocked() }
        }

        // An open descriptor survives chmod, and the cached content stat cannot show lost access.
        let requireReadablePath = pendingAllReadToken != nil || dueAllRead != nil
        if lastLogStat == pathStat, !requireReadablePath { return }
        do {
            switch try readLiveSnapshot(pathStat, emitEvents: emitEvents, requireReadablePath: requireReadablePath) {
            case .consumed:
                confirmDueAllRead()
                return
            case .grew:
                // Resume at the consumed offset on the next file event or poll before confirming.
                lastLogStat = nil
                return
            case .unavailable:
                break
            }
        } catch {
            if emitEvents {
                logger?.log("dooray-log", "readFailed", level: .warning, fields: ["errorCode": .number((error as NSError).code)])
            }
        }
        lastLogStat = nil
        setLegacyReadSyncReady(false)
        // A missing, unreadable or changing live file cannot corroborate the observed zero.
        if pendingAllReadToken != nil || dueAllRead != nil { cancelPendingAllRead() }
    }

    private enum LiveSnapshotResult {
        case consumed, grew, unavailable
    }

    private func readLiveSnapshot(
        _ pathStat: StatSnapshot, emitEvents: Bool, requireReadablePath: Bool
    ) throws -> LiveSnapshotResult {
        let requireStableSnapshot = dueAllRead != nil
        let reuseDescriptor = !requireReadablePath && lastLogStat != nil && pathStat.inode == currentInode
        guard pathStat.exists,
              let fh = (reuseDescriptor ? currentLog : nil) ?? Self.openRegularLog(atPath: logFilePath)
        else { return .unavailable }
        let fdStat = StatSnapshot.capture(fileDescriptor: fh.fileDescriptor)
        guard fdStat.exists else { return .unavailable }
        let fileSize = UInt64(fdStat.size)

        if let old = currentLog, fdStat.inode != currentInode {
            // The monitored path can already point at the replacement by the time debounce fires.
            drainPreviousLiveLog(old, emitEvents: emitEvents)
            // A complete reload marker can still describe a room restored in the new file.
            resetLiveEpoch(emitEvents: emitEvents)
        }
        currentLog = fh
        currentInode = fdStat.inode

        if fdStat != lastLogStat {
            if try fileSize < currentOffset || !cursorMatches(fh) {
                mapLock.withLock { isAwaitingPostReloadChannelSync = false }
                resetLiveEpoch(emitEvents: emitEvents)
            }
            guard try readThrough(fileSize, from: fh, emitEvents: emitEvents) else { return .unavailable }
        }
        if requireStableSnapshot {
            let latest = StatSnapshot.capture(path: logFilePath)
            if latest != fdStat {
                guard latest.exists, latest.inode == fdStat.inode, latest.size > fdStat.size else {
                    return .unavailable
                }
                return .grew
            }
        }
        lastLogStat = fdStat
        return .consumed
    }

    private func drainPreviousLiveLog(_ fh: FileHandle, emitEvents: Bool) {
        defer { try? fh.close() }
        let previous = StatSnapshot.capture(fileDescriptor: fh.fileDescriptor)
        guard previous.exists, UInt64(previous.size) > currentOffset,
              (try? cursorMatches(fh)) == true else { return }
        _ = try? readThrough(UInt64(previous.size), from: fh, emitEvents: emitEvents)
    }

    private func resetLiveEpoch(emitEvents: Bool) {
        setLegacyReadSyncReady(false)
        resetLogCursor()
        cancelPendingAllRead()
        if emitEvents {
            fileMonitor.reset()
            logger?.log("dooray-log", "logRotated")
        }
    }

    private func cursorMatches(_ fh: FileHandle) throws -> Bool {
        // Size alone cannot detect copy-truncation followed by regrowth past the old offset.
        guard !cursorHead.isEmpty else { return true }
        try fh.seek(toOffset: 0)
        guard try fh.read(upToCount: cursorHead.count) == cursorHead else { return false }
        guard currentOffset > UInt64(cursorHead.count) else { return true }
        try fh.seek(toOffset: currentOffset - UInt64(cursorTail.count))
        return try fh.read(upToCount: cursorTail.count) == cursorTail
    }

    private func updateCursorAnchors(with chunk: Data) {
        let limit = Self.cursorAnchorBytes
        if cursorHead.count < limit {
            cursorHead.append(contentsOf: chunk.prefix(limit - cursorHead.count))
        }
        if chunk.count >= limit {
            cursorTail.removeAll(keepingCapacity: true)
            cursorTail.append(chunk.suffix(limit))
        } else {
            let excess = cursorTail.count + chunk.count - limit
            if excess > 0 { cursorTail.removeFirst(excess) }
            cursorTail.append(chunk)
        }
    }

    private func readThrough(
        _ size: UInt64, from fh: FileHandle, emitEvents: Bool
    ) throws -> Bool {
        guard currentOffset < size else { return true }
        try fh.seek(toOffset: currentOffset)
        while currentOffset < size {
            let count = Int(min(UInt64(Self.logReadChunkSize), size - currentOffset))
            guard let chunk = try fh.read(upToCount: count), !chunk.isEmpty else { return false }
            currentOffset += UInt64(chunk.count)
            updateCursorAnchors(with: chunk)
            currentLogRecords.consume(chunk) { record, _ in processRecord(record, emitEvents: emitEvents) }
        }
        return true
    }

    private func processRecord(_ data: Data?, emitEvents: Bool) {
        guard let data else {
            // An oversized record still occupies one line of block lookahead.
            if pendingBlock != nil { skipPendingBlockLine() }
            return
        }
        guard shouldDecodeLineData(data) else { return }
        let line = String(decoding: data, as: UTF8.self)
        processLine(line, emitEvents: emitEvents)
    }

    private func skipPendingBlockLine() {
        pendingBlockRemainingLines -= 1
        if pendingBlockRemainingLines <= 0 {
            resetPendingBlock()
        }
    }

    private func logTimestamp(in line: String) -> Date? {
        guard line.first == "[", let end = line.firstIndex(of: "]") else { return nil }
        let field = line[line.index(after: line.startIndex)..<end]
        guard field.utf8.count == 23 else { return nil }
        let timeZone = calendar.calendar.timeZone
        if timestampParser.timeZone != timeZone {
            timestampParser.timeZone = timeZone
        }
        return timestampParser.date(from: String(field))
    }

    // Called with mapLock held. A later record must not treat a future marker as its cause.
    private func isInReloadWindow(at date: Date) -> Bool {
        guard let lastViewReloadAt else { return false }
        return (0...reloadGuardWindow).contains(date.timeIntervalSince(lastViewReloadAt))
    }

    private func processLine(_ rawLine: String, emitEvents: Bool) {
        let line = rawLine.trimmingCharacters(in: Self.lineTrimChars)

        if let block = pendingBlock {
            if line.drop(while: { $0 == " " || $0 == "\t" }).first == "[" {
                resetPendingBlock()
            } else if handlePendingBlock(block, line: line, emitEvents: emitEvents) {
                // Seeded history does not prove that Messenger is still writing supported records.
                if emitEvents && isRunning { setLegacyReadSyncReady(true) }
                resetPendingBlock()
                return
            } else {
                skipPendingBlockLine()
            }
        }

        // A marker written inside notification JSON is not a new log header.
        let notificationMarker = line.range(of: Self.markerNoti)
        let header = line[..<(notificationMarker?.lowerBound ?? line.endIndex)]
        if header.contains("DEEP LINK ::")
            || header.contains("ViewUrlStore.data :: Set")
            || header.contains("ViewAction :: URL 이동 완료")
            || header.contains("View 로드 에러")
            || header.contains("WebContentsView URL 로드 에러") {
            if let timestamp = logTimestamp(in: line) ?? (emitEvents ? clock.now() : nil) {
                mapLock.withLock {
                    lastViewReloadAt = timestamp
                    isAwaitingPostReloadChannelSync = true
                }
            }
        }

        if header.contains(Self.markerTenantData) {
            pendingBlock = .tenantData(logTimestamp(in: line))
            pendingBlockRemainingLines = 3
            return
        }
        if header.contains(Self.markerCountStore) {
            pendingBlock = .countStore(logTimestamp(in: line))
            pendingBlockRemainingLines = 3
            return
        }

        if let markerRange = notificationMarker {
            let jsonStart = line.index(before: markerRange.upperBound)
            let jsonSlice = String(line[jsonStart...])
            guard let jsonData = jsonSlice.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let channelId = obj["channelId"] as? String, DoorayDeepLinkResolver.isStrictAsciiDigits(channelId),
                  let title = obj["title"] as? String else { return }

            // The title is only a discovery hint. A detail response must confirm the channel type.
            if title.contains(" | ") {
                if emitEvents {
                    emitThreadCandidates([channelId])
                } else {
                    recentThreadCandidates.removeAll { $0 == channelId }
                    recentThreadCandidates.append(channelId)
                    if recentThreadCandidates.count > 20 { recentThreadCandidates.removeFirst() }
                }
            }
        }
    }

    private func handlePendingBlock(_ block: PendingBlock, line: String, emitEvents: Bool) -> Bool {
        guard let range = line.range(of: " -> ") else { return false }
        let lhsRaw = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsRaw = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)

        switch block {
        case .tenantData(let timestamp):
            let lhsUnquoted = lhsRaw.trimmingCharacters(in: Self.quoteTrimChars)
            let unquoted = rhsRaw.trimmingCharacters(in: Self.quoteTrimChars)
            if DoorayDeepLinkResolver.isStrictAsciiDigits(unquoted) {
                let fromChannelId = DoorayDeepLinkResolver.isStrictAsciiDigits(lhsUnquoted) ? lhsUnquoted : nil
                setActiveChannelId(unquoted)
                if unquoted != lhsUnquoted {
                    mapLock.lock()
                    let observedAt = timestamp ?? clock.now()
                    let isRoom = unquoted != AppConstants.doorayThreadsOverviewChannelId
                    let awaitingHydration = isRoom && isAwaitingPostReloadChannelSync
                        && isInReloadWindow(at: observedAt)
                    if isRoom { isAwaitingPostReloadChannelSync = false }
                    let transition = ChannelTransitionRecord(fromChannelId: fromChannelId, toChannelId: unquoted)
                    if !emitEvents {
                        recentSeedTransitions.append(transition)
                        if recentSeedTransitions.count > 12 {
                            recentSeedTransitions.removeFirst(recentSeedTransitions.count - 12)
                        }
                    }
                    mapLock.unlock()

                    if emitEvents {
                        emit(.channelTransition(transition))
                        if isRoom {
                            if awaitingHydration {
                                logger?.log("dooray-log", "channelHydrated", level: .debug)
                            } else {
                                let origin = mapLock.withLock { localReadOriginLocked() }
                                // Entering a confirmed thread does not establish a reply read sequence.
                                guard isConfirmedThread?(unquoted, origin.host, origin.generation) != true else { return true }
                                guard let clockGeneration = clockGeneration(forReadAt: observedAt) else { return true }
                                logger?.log("dooray-log", "channelOpened", level: .debug)
                                emit(.channelRead(channelId: unquoted, observedAt: observedAt,
                                                  tenantHost: origin.host, accountGeneration: origin.generation,
                                                  readClockGeneration: clockGeneration), clockGeneration: clockGeneration)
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

        case .countStore(let timestamp):
            guard let oldCount = Int(lhsRaw), let newCount = Int(rhsRaw) else {
                return false
            }
            mapLock.withLock { currentUnreadCount = newCount }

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
                        let origin = mapLock.withLock { localReadOriginLocked() }
                        // The aggregate count cannot establish which reply was read.
                        guard isConfirmedThread?(active, origin.host, origin.generation) != true else { return true }
                        let observedAt = timestamp ?? clock.now()
                        guard let clockGeneration = clockGeneration(forReadAt: observedAt) else { return true }
                        logger?.log("dooray-log", "unreadDecreased", level: .debug, fields: [
                            "previousCount": .number(oldCount), "count": .number(newCount), "view": "channel",
                        ])
                        emit(.channelRead(channelId: active, observedAt: observedAt,
                                          tenantHost: origin.host, accountGeneration: origin.generation,
                                          readClockGeneration: clockGeneration), clockGeneration: clockGeneration)
                    }
                } else if emitEvents && newCount > oldCount {
                    emit(.unreadCountIncreased(oldCount: oldCount, newCount: newCount))
                }
            } else if emitEvents && newCount == 0 && oldCount > 0 {
                scheduleAllReadConfirmation(observedAt: timestamp ?? clock.now())
            }
            return true
        }
    }
}
