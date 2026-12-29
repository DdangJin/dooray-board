import DoorayBoardCore
import Foundation

public final class DoorayThreadReplyWatcher: @unchecked Sendable, ThreadReplyWatcherPort {
    private static let maxRecoveryLogs = 100
    private static let maxKnownThreads = 40
    private static let knownThreadLifetime: TimeInterval = 3 * 86_400

    private struct TrackedThread {
        let channelId: String
        var lastActivityAt: Duration
        var lastPolledAt: Duration?
    }

    // Mutated on watchQueue under stateLock, and read on watchQueue or under stateLock.
    private final class ReplyState: @unchecked Sendable {
        var followEpoch: UInt64 = 0
        var identity: ThreadIdentity?
        var lastReadSeq: Int64

        init(lastReadSeq: Int64) {
            self.lastReadSeq = lastReadSeq
        }
    }

    private struct TrackedFeedThread {
        let channelId: String
        let incarnation: UInt64
        var parentChannelId: String?
        var parentTitle: String?
        var parentOpponentId: String?
        var resolvedParentName: String?
        var rawThreadTitle: String?
        var rootMessageText: String?
        var lastSeenSeq: Int64
        var targetSeq: Int64
        // Deleted replies after the cursor. The server no longer lists them or counts one at the end.
        private(set) var deleted: Set<Int64> = []
        private(set) var isFollowing = false
        let replyState: ReplyState
        var lastReadSeq: Int64 { replyState.lastReadSeq }
        var viewerId: String?
        var needsReadConfirmation = false
        var processedAhead: Set<Int64> = []
        var gapRetry: (firstMissing: Int64, through: Int64, delay: Duration, due: Duration)?
        var minimumSentAt: Date?
        var startupHistoryCutoff: Date?
        var lastActivityAt: Duration

        mutating func setFollowing(_ following: Bool, stateLock: NSLock) {
            if isFollowing && !following {
                stateLock.withLock { replyState.followEpoch &+= 1 }
            }
            isFollowing = following
        }

        var identity: ThreadIdentity {
            let parent = parentTitle ?? resolvedParentName
            return ThreadIdentity(
                channelId: channelId,
                parentChannelId: parentChannelId,
                parentRoom: parent ?? "글타래",
                topic: DoorayThreadReplyWatcher.threadTopic(rawThreadTitle, rootMessageText: rootMessageText)
                    ?? (parent == nil ? "새 답글" : "글타래")
            )
        }

        /// The last sequence the server can still report.
        var lastReadableSeq: Int64 {
            var seq = targetSeq
            while deleted.contains(seq) { seq -= 1 }
            return seq
        }

        mutating func recordDeletion(of seq: Int64) {
            deleted.insert(seq)
            if deleted.count > DoorayThreadReplyWatcher.maxRecoveryLogs, let oldest = deleted.min() { deleted.remove(oldest) }
        }

        /// Closes the holes that deleted replies left, once a log page had its chance to supply them.
        mutating func passDeletedReplies() {
            for seq in deleted where seq > lastSeenSeq && seq <= targetSeq { processedAhead.insert(seq) }
            advanceCursor()
        }

        func canFillGap(at now: Duration) -> Bool {
            guard lastSeenSeq < targetSeq else { return false }
            guard let gapRetry else { return true }
            return targetSeq > gapRetry.through || now >= gapRetry.due
        }

        mutating func advanceCursor() {
            if lastReadSeq > lastSeenSeq {
                lastSeenSeq = lastReadSeq
                processedAhead = processedAhead.filter { $0 > lastSeenSeq }
            }
            while lastSeenSeq < targetSeq, processedAhead.remove(lastSeenSeq + 1) != nil {
                lastSeenSeq += 1
            }
            if let gapRetry, lastSeenSeq >= gapRetry.firstMissing { self.gapRetry = nil }
            if lastSeenSeq >= targetSeq {
                minimumSentAt = nil
            }
        }

        mutating func retireUnrecoverableGap() {
            let limit = DoorayThreadReplyWatcher.maxRecoveryLogs
            guard processedAhead.count >= limit else { return }
            // Count observed logs, not sequence distance. With this many newer logs,
            // anything before their window has aged out of latest-page recovery.
            if processedAhead.count == limit, let oldest = processedAhead.min() {
                lastSeenSeq = oldest - 1
            } else {
                let ordered = processedAhead.sorted()
                let firstRecoverable = ordered.count - limit
                lastSeenSeq = ordered[firstRecoverable] - 1
                for seq in ordered.prefix(firstRecoverable) { processedAhead.remove(seq) }
            }
            advanceCursor()
        }
    }

    private struct PendingReplyCandidate: Sendable {
        let entry: DoorayChannelLogEntry
        let fromFeed: Bool
        let incarnation: UInt64
        let followEpoch: UInt64
        var resolvedSender: String?
    }

    private struct ResolvedReply: Sendable {
        let item: DoorayNotification
        let requiresMention: Bool
        let followEpoch: UInt64
        let state: ReplyState

        var honorsFollowState: Bool { item.hasDirectMemberMention || followEpoch == state.followEpoch }
    }

    private let logsFetcher: any ChannelLogsFetching
    private let eventStream: (any ThreadEventStreaming)?
    private let apiHostProvider: (@Sendable () -> String?)?
    private let accountGenerationProvider: (@Sendable () -> UInt64)?
    private let matchesObservedViewer: @Sendable (String, String) -> Bool
    private let sessionObserver: (any AuthenticatedSessionObserving)?
    private let notificationContext: MessengerNotificationContext?
    private var tenantHost: String?
    private var startupThreadCandidates: (host: String?, ids: Set<String>)?
    private var tenantDiscriminator: String?
    private var sessionGeneration: UInt64?
    private var accountGeneration: UInt64?
    private var socketGeneration: UInt64 = 0
    private var socketStarted = false
    private var socketConnected = false
    private var socketReadGeneration: UInt64 = 0
    private var currentViewerId: String?
    private var pendingDetails: Set<String> = []
    private var fetchingDetails: Set<String> = []
    private var unfollowedDuringFetch: Set<String> = []
    private var retryDetails: [String: Duration] = [:]
    private var socketDiscoveryCutoffs: [String: Date] = [:]
    private var pendingReads: [String: (seq: Int64, observedAt: Duration)] = [:]
    private let maxPendingReads = 200
    private var expectedSequences: [String: Int64] = [:]
    private var heldReplies: [PendingReplyCandidate] = []
    // Deletions reported before the first detail of their thread arrived.
    private var earlyDeletions: [String: Set<Int64>] = [:]
    private var knownThreads: KnownThreads?
    private let settingsStore: any SettingsStorePort
    private let memberIdProvider: @Sendable () -> String?
    private let activeChannelIdProvider: @Sendable () -> String?
    private let clock: any ClockPort
    private let monotonicClock: any MonotonicClockPort
    private let readClock: ReadClock
    private let calendar: any CalendarPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?
    private let unreadCheckDelay: TimeInterval
    private let minPollCooldown: Duration
    private let safetyPollInterval: TimeInterval
    private let threadTTL: Duration
    private let maxTrackedThreads: Int
    private let osNotificationSuppressionWindow: TimeInterval
    private var correlationAnomalies = AnomalyCounter()

    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.thread-reply", qos: .utility)
    private let watchQueueKey = DispatchSpecificKey<Bool>()
    private let stateLock = NSLock()
    private var _onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
    private var _onThreadRead: (@Sendable (String, Int64, Set<String>, Date, String?, UInt64?) -> Void)?
    private var _onThreadReadThrough: (@Sendable (String, Int64, String?, UInt64?) -> Void)?
    private var _needsInitialThreadRead: (@Sendable (String, Int64, String?, UInt64?) -> Bool)?
    private var _onThreadsConfirmed: (@Sendable ([ThreadIdentity], String?, UInt64?) -> Void)?
    private var _onDeliveryMatched: (@Sendable (DoorayNotification, UUID) -> Void)?
    private var _onMessageChange: (@Sendable (MessageChange, String?, UInt64?) -> Void)?
    private var _onRoomSyncSignal: (@Sendable (RoomSyncSignal, String?, String?) -> Void)?
    private var generation: UInt64 = 0
    private var _recentNotifications: [DoorayNotification] = []
    private var recentNotificationsSession: UInt64?
    private let maxRecentNotifications = 20

    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var safetyTimerToken: (any SchedulerToken)?
    private var unreadCheckToken: (any SchedulerToken)?
    private var overviewReadCheckToken: (any SchedulerToken)?
    private var pendingOverviewRead = false
    private var watcherStartup: ReadClock.Sample?
    private var feedBaselined = false
    private var feedInFlight = false
    private var lastFeedPollAt: Duration?
    private var lastFeedFailureAt: Duration?
    private var feedThreads: [String: TrackedFeedThread] = [:]
    private var nextThreadIncarnation: UInt64 = 0
    private var listedThreadIds: Set<String> = []
    private var resumeFeedAfterRequest = false
    private var gapQueue: [String] = []
    private var visitedQueue: [String] = []
    private var logRequestsInFlight: Set<String> = []
    private var isDrainingLogQueue = false
    private var pendingUnreadObservedAt: Date?
    private var pendingUnreadChannelId: String?
    private var pendingUnreadDelta = 0
    private var osDeliveredDuringUnreadWindow = 0
    private var lastPollAt: Duration?
    private var trackedThreads: [String: TrackedThread] = [:]
    private var localReadClockGeneration: UInt64 = 0
    private var lastReadAtByChannel: [String: Date] = [:]
    private var lastAllReadBefore: Date?
    private var recentOSNotifications: [DoorayNotification] = []

    public var recentNotifications: [DoorayNotification] {
        let (items, session) = stateLock.withLock { (_recentNotifications, recentNotificationsSession) }
        guard let first = items.first, apiHostProvider?()?.lowercased() == first.tenantHost,
              accountGenerationProvider?() == first.roomReadAccountGeneration,
              sessionObserver?.authenticatedSessionGeneration == session else { return [] }
        return items
    }

    public var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? {
        get {
            stateLock.withLock { _onNotifications }
        }
        set {
            stateLock.withLock { _onNotifications = newValue }
        }
    }

    public var onThreadRead: (@Sendable (_ channelId: String, _ seq: Int64, _ knownTitles: Set<String>, _ unsequencedCutoff: Date, _ tenantHost: String?, _ accountGeneration: UInt64?) -> Void)? {
        get {
            stateLock.withLock { _onThreadRead }
        }
        set {
            stateLock.withLock { _onThreadRead = newValue }
        }
    }

    public var onThreadReadThrough: (@Sendable (String, Int64, String?, UInt64?) -> Void)? {
        get { stateLock.withLock { _onThreadReadThrough } }
        set { stateLock.withLock { _onThreadReadThrough = newValue } }
    }

    /// Checks for sequenced deliveries still owned by the consumer, in callback order.
    public var needsInitialThreadRead: (@Sendable (String, Int64, String?, UInt64?) -> Bool)? {
        get { stateLock.withLock { _needsInitialThreadRead } }
        set { stateLock.withLock { _needsInitialThreadRead = newValue } }
    }

    public var onThreadsConfirmed: (@Sendable ([ThreadIdentity], String?, UInt64?) -> Void)? {
        get { stateLock.withLock { _onThreadsConfirmed } }
        set { stateLock.withLock { _onThreadsConfirmed = newValue } }
    }

    public var onDeliveryMatched: (@Sendable (DoorayNotification, UUID) -> Void)? {
        get { stateLock.withLock { _onDeliveryMatched } }
        set { stateLock.withLock { _onDeliveryMatched = newValue } }
    }

    public var onMessageChange: (@Sendable (MessageChange, String?, UInt64?) -> Void)? {
        get { stateLock.withLock { _onMessageChange } }
        set { stateLock.withLock { _onMessageChange = newValue } }
    }

    /// Called in socket order on this watcher's queue, with the tenant that owns the socket.
    public var onRoomSyncSignal: (@Sendable (_ signal: RoomSyncSignal, _ tenantHost: String?, _ socketMemberId: String?) -> Void)? {
        get { stateLock.withLock { _onRoomSyncSignal } }
        set { stateLock.withLock { _onRoomSyncSignal = newValue } }
    }

    public var trackedThreadCountForTesting: Int {
        watchQueue.sync {
            Set(trackedThreads.keys).union(feedThreads.keys).count
        }
    }

    public var trackedThreadIdsForTesting: [String] {
        watchQueue.sync {
            Array(Set(trackedThreads.keys).union(feedThreads.keys)).sorted()
        }
    }

    public init(
        logsFetcher: any ChannelLogsFetching,
        settingsStore: any SettingsStorePort,
        memberIdProvider: @escaping @Sendable () -> String?,
        activeChannelIdProvider: @escaping @Sendable () -> String?,
        clock: any ClockPort = SystemClock(),
        monotonicClock: any MonotonicClockPort = SystemMonotonicClock(),
        readClock: ReadClock? = nil,
        calendar: any CalendarPort = SystemCalendar(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        unreadCheckDelay: TimeInterval = 8.0,
        minPollCooldown: TimeInterval = 10.0,
        safetyPollInterval: TimeInterval = 60.0,
        threadTTL: TimeInterval = 4 * 3600,
        maxTrackedThreads: Int = 6,
        osNotificationSuppressionWindow: TimeInterval = 5.0,
        initialLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
        eventStream: (any ThreadEventStreaming)? = nil,
        apiHostProvider: (@Sendable () -> String?)? = nil,
        accountGenerationProvider: (@Sendable () -> UInt64)? = nil,
        notificationContext: MessengerNotificationContext? = nil,
        matchesObservedViewer: @escaping @Sendable (_ host: String, _ viewer: String) -> Bool = { _, _ in true }
    ) {
        self.notificationContext = notificationContext
        self.logsFetcher = logsFetcher
        self.sessionObserver = logsFetcher as? any AuthenticatedSessionObserving
        self.eventStream = eventStream
        self.apiHostProvider = apiHostProvider
        self.accountGenerationProvider = accountGenerationProvider
        self.matchesObservedViewer = matchesObservedViewer
        self.settingsStore = settingsStore
        self.memberIdProvider = memberIdProvider
        self.activeChannelIdProvider = activeChannelIdProvider
        self.clock = clock
        self.monotonicClock = monotonicClock
        self.readClock = readClock ?? ReadClock(clock: clock, elapsed: monotonicClock.elapsed)
        self.calendar = calendar
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.unreadCheckDelay = unreadCheckDelay
        self.minPollCooldown = .seconds(minPollCooldown)
        self.safetyPollInterval = safetyPollInterval
        self.threadTTL = .seconds(threadTTL)
        self.maxTrackedThreads = maxTrackedThreads
        self.osNotificationSuppressionWindow = osNotificationSuppressionWindow
        self.isLowPowerMode = initialLowPowerMode
        self.watchQueue.setSpecific(key: watchQueueKey, value: true)
        self.scheduler = scheduler ?? DispatchScheduler(queue: watchQueue, longDelaysUseWallClock: false)
    }

    deinit {
        stopLocked()
    }

    public func start() {
        watchQueue.async { [weak self] in
            guard let self, !self.isRunning else { return }
            self.isRunning = true
            self.watcherStartup = self.readClock.sampleWithElapsed()
            self.tenantHost = self.apiHostProvider?()?.lowercased()
            self.tenantDiscriminator = self.tenantHost.map(DoorayDeepLinkResolver.tenantDiscriminator(for:))
            self.sessionGeneration = self.sessionObserver?.beginTrackingThreadSession()
            self.accountGeneration = self.accountGenerationProvider?()
            if let candidates = self.startupThreadCandidates, candidates.host == self.tenantHost {
                for id in candidates.ids { self.enqueueDetailLocked(id) }
            }
            self.startupThreadCandidates = nil
            self.updateSocketLocked()
            self.scheduleSafetyTimerLocked()
            self.pollThreadFeedLocked(respectCooldown: false)
        }
    }

    public func stop() {
        watchQueue.sync {
            self.stopLocked()
        }
    }

    private func stopLocked() {
        isRunning = false
        startupThreadCandidates = nil
        updateSocketLocked()
        currentViewerId = nil
        knownThreads = nil
        feedBaselined = false
        resetAccountStateLocked()
    }

    private func resetAccountStateLocked() {
        pendingDetails.removeAll()
        fetchingDetails.removeAll()
        unfollowedDuringFetch.removeAll()
        retryDetails.removeAll()
        socketDiscoveryCutoffs.removeAll()
        pendingReads.removeAll()
        expectedSequences.removeAll()
        heldReplies.removeAll()
        earlyDeletions.removeAll()
        safetyTimerToken?.cancel()
        safetyTimerToken = nil
        unreadCheckToken?.cancel()
        unreadCheckToken = nil
        overviewReadCheckToken?.cancel()
        overviewReadCheckToken = nil
        pendingOverviewRead = false
        stateLock.withLock { generation &+= 1 }
        feedInFlight = false
        lastFeedFailureAt = nil
        lastFeedPollAt = nil
        lastPollAt = nil
        resumeFeedAfterRequest = false
        feedThreads.removeAll()
        listedThreadIds.removeAll()
        trackedThreads.removeAll()
        gapQueue.removeAll()
        visitedQueue.removeAll()
        logRequestsInFlight.removeAll()
        lastReadAtByChannel.removeAll()
        lastAllReadBefore = nil
        recentOSNotifications.removeAll()
        pendingUnreadObservedAt = nil
        pendingUnreadChannelId = nil
        pendingUnreadDelta = 0
        osDeliveredDuringUnreadWindow = 0
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isDisplaySleeping != sleeping else { return }
            self.isDisplaySleeping = sleeping
            guard self.isRunning else { return }
            _ = self.updateTenantLocked()
            self.updateSocketLocked()
            self.scheduleSafetyTimerLocked()
            if !sleeping {
                if self.pendingOverviewRead || self.resumeFeedAfterRequest {
                    self.resumeFeedOrRefreshPendingLocked()
                } else {
                    self.pollTrackedThreadsLocked(respectCooldown: true)
                }
            }
        }
    }

    public func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
            _ = self.updateTenantLocked()
            self.updateSocketLocked()
            self.scheduleSafetyTimerLocked()
            if !enabled {
                self.resumeFeedAfterRequest = true
                self.resumeFeedOrRefreshPendingLocked()
            }
        }
    }

    public func seedThreadCandidates(_ ids: [String], tenantHost: String? = nil) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            // The log watcher can seed before this watcher starts. Keep that batch
            // separate until startup knows which tenant owns the requests.
            if !self.isRunning {
                guard self.apiHostProvider?()?.lowercased() == tenantHost else { return }
                if self.startupThreadCandidates == nil || self.startupThreadCandidates?.host != tenantHost {
                    self.startupThreadCandidates = (tenantHost, [])
                }
                self.startupThreadCandidates?.ids.formUnion(ids)
                return
            }
            _ = self.updateTenantLocked()
            guard self.tenantHost == tenantHost else { return }
            for id in ids where self.feedThreads[id] == nil || !self.socketConnected {
                self.enqueueDetailLocked(id)
            }
            self.refreshPendingLocked()
        }
    }

    // The host can stay the same while the REST session changes before the socket reconnects.
    private func updateTenantLocked() -> Bool {
        guard isRunning else { return false }
        let host = apiHostProvider?()?.lowercased()
        let session = sessionObserver?.authenticatedSessionGeneration
        let hostChanged = tenantHost != host
        let sessionChanged = sessionGeneration != session
        let observedAccount = accountGenerationProvider?()
        guard hostChanged || sessionChanged || accountGeneration != observedAccount else { return false }
        if hostChanged || sessionChanged {
            stopSocketLocked()
        } else if socketConnected {
            // The in-progress authorization already observed the change. Do not restart it.
            disconnectSocketLocked()
        }
        tenantHost = host
        sessionGeneration = session
        accountGeneration = observedAccount
        changeViewerLocked(to: nil, retaining: hostChanged ? [] : accountReconciliationCandidates)
        if hostChanged {
            tenantDiscriminator = host.map(DoorayDeepLinkResolver.tenantDiscriminator(for:))
            watcherStartup = readClock.sampleWithElapsed()
            feedBaselined = false
        }
        updateSocketLocked()
        scheduleSafetyTimerLocked()
        return true
    }

    private var accountReconciliationCandidates: Set<String> {
        pendingDetails.union(fetchingDetails).union(retryDetails.keys).union(feedThreads.keys)
    }

    private func stopSocketLocked() {
        guard socketStarted else { return }
        disconnectSocketLocked()
        socketStarted = false
        socketGeneration &+= 1
        eventStream?.stop()
    }

    private func disconnectSocketLocked() {
        guard socketConnected else { return }
        socketConnected = false
        socketReadGeneration &+= 1
        pendingReads.removeAll()
        emitRoomSyncSignal(.disconnected)
    }

    private func updateSocketLocked() {
        guard let eventStream else { return }
        guard isRunning, !isDisplaySleeping, !isLowPowerMode, apiHostProvider == nil || tenantHost != nil else {
            stopSocketLocked()
            return
        }
        guard !socketStarted else { return }
        socketStarted = true
        socketGeneration &+= 1
        let epoch = socketGeneration
        eventStream.start { [weak self] event in
            self?.watchQueue.async { [weak self] in
                guard let self, self.socketGeneration == epoch, self.socketStarted else { return }
                if self.updateTenantLocked() {
                    guard self.socketGeneration == epoch, case .connected = event else { return }
                }
                self.handleSocketEventLocked(event)
            }
        }
    }

    private func changeViewerLocked(to viewerId: String?, retaining candidates: Set<String>) {
        resetAccountStateLocked()
        stateLock.withLock { _recentNotifications.removeAll() }
        currentViewerId = viewerId
        pendingDetails = candidates
    }

    private func handleSocketEventLocked(_ event: ThreadSocketEvent) {
        switch event {
        case .connected(let memberId):
            guard matchesObservedViewerLocked(memberId) else { return }
            let changedMember = currentViewerId.map { $0 != memberId } ?? false
            if changedMember {
                // Carry only IDs into the new member's reconciliation, never read or delivery state.
                changeViewerLocked(to: memberId, retaining: accountReconciliationCandidates)
            }
            currentViewerId = memberId
            socketConnected = true
            emitRoomSyncSignal(.connected)
            restoreKnownThreadsLocked(for: memberId)
            // A reconnect does not guarantee replay. Reconcile known IDs, never open the overview.
            if feedInFlight {
                resumeFeedAfterRequest = true
            } else if !feedThreads.isEmpty || !retryDetails.isEmpty || !pendingDetails.isEmpty {
                pollThreadFeedLocked(respectCooldown: false)
            }
            if changedMember { scheduleSafetyTimerLocked() }
        case .disconnected:
            disconnectSocketLocked()
        case .changed(let id, let seq):
            guard socketConnected else { return }
            if let seq {
                if let thread = feedThreads[id], seq <= thread.lastSeenSeq {
                    logger?.log("thread-watcher", "duplicate", fields: ["threadId": .id(id), "seq": .number(seq)])
                    return
                }
                expectedSequences[id] = max(expectedSequences[id] ?? 0, seq)
            }
            enqueueDetailLocked(id)
            if feedThreads[id] == nil, pendingDetails.contains(id), let startup = watcherStartup {
                if let seq, seq > 0 {
                    // An actual reply can arrive after correcting a fast startup
                    // clock. Rebase only this thread, not other startup discoveries.
                    socketDiscoveryCutoffs[id] = readClock.sampleWithElapsed().startupCutoff(for: startup)
                } else if socketDiscoveryCutoffs[id] == nil {
                    socketDiscoveryCutoffs[id] = startup.date
                }
            }
            refreshPendingLocked()
        case .message(let id, let seq):
            guard socketConnected, feedThreads[id] == nil, id != AppConstants.doorayThreadsOverviewChannelId else { return }
            emitRoomSyncSignal(.message(channelId: id, seq: seq))
        case .unfollowed(let id):
            guard socketConnected else { return }
            feedThreads[id]?.setFollowing(false, stateLock: stateLock)
            pendingDetails.remove(id)
            retryDetails[id] = nil
            expectedSequences[id] = nil
            socketDiscoveryCutoffs[id] = nil
            if fetchingDetails.contains(id) { unfollowedDuringFetch.insert(id) }
        case .read(let id, let seq):
            // A socket read confirms only this prefix; a newer reply may still be in transit.
            guard socketConnected else { return }
            guard let thread = feedThreads[id] else {
                guard id != AppConstants.doorayThreadsOverviewChannelId,
                      DoorayDeepLinkResolver.isStrictAsciiDigits(id) else { return }
                emitRoomSyncSignal(.read(channelId: id, through: seq))
                guard seq > (pendingReads[id]?.seq ?? 0) else { return }
                // A read can arrive before the first changed event. Remember it without discovering the thread.
                if pendingReads[id] == nil, pendingReads.count >= maxPendingReads,
                   let oldest = pendingReads.min(by: { $0.value.observedAt < $1.value.observedAt })?.key {
                    pendingReads.removeValue(forKey: oldest)
                }
                pendingReads[id] = (seq, monotonicClock.elapsed())
                return
            }
            publishSocketReadLocked(channelId: id, through: seq, thread: thread, refreshDetail: true)
        case .messageChanged(let change):
            guard socketConnected else { return }
            if change.kind == .deleted {
                if feedThreads[change.channelId] != nil {
                    feedThreads[change.channelId]?.recordDeletion(of: change.seq)
                } else if pendingDetails.contains(change.channelId) || fetchingDetails.contains(change.channelId) {
                    earlyDeletions[change.channelId, default: []].insert(change.seq)
                }
            }
            guard let handler = stateLock.withLock({ _onMessageChange }) else { return }
            let host = tenantHost
            let account = accountGeneration
            dispatchCallback { handler(change, host, account) }
        case .renamed(let id, let title):
            guard socketConnected else { return }
            emitRoomSyncSignal(.renamed(channelId: id, title: title))
            // A thread's deliveries carry its parent's name, so the old one no longer matches.
            for thread in feedThreads.values where thread.channelId == id || thread.parentChannelId == id {
                enqueueDetailLocked(thread.channelId)
            }
            refreshPendingLocked()
        case .settingsChanged:
            guard socketConnected else { return }
            emitRoomSyncSignal(.settingsChanged)
        }
    }

    private func publishSocketReadLocked(
        channelId: String, through seq: Int64, thread: TrackedFeedThread, refreshDetail: Bool
    ) {
        guard seq > thread.lastReadSeq else { return }
        let connection = socketReadGeneration
        let incarnation = thread.incarnation
        let handler = stateLock.withLock { _onThreadReadThrough }
        let host = tenantHost
        let account = accountGeneration
        dispatchCallback { [weak self] in
            guard let self else { return }
            let apply: @Sendable () -> Bool = {
                // Do not let an invalidated receipt advance the recovery cursor
                // or mask an independently confirmed detail read.
                guard self.socketReadGeneration == connection, self.socketConnected,
                      var current = self.feedThreads[channelId], current.incarnation == incarnation,
                      seq > current.lastReadSeq else { return false }
                self.logger?.log("thread-watcher", "read", fields: [
                    "threadId": .id(channelId), "readSeq": .number(seq), "source": "socket",
                ])
                self.stateLock.withLock { current.replyState.lastReadSeq = seq }
                current.needsReadConfirmation = seq >= current.lastReadableSeq
                current.advanceCursor()
                self.feedThreads[channelId] = current
                return true
            }
            let applied = DispatchQueue.getSpecific(key: self.watchQueueKey) == true
                ? apply() : self.watchQueue.sync(execute: apply)
            guard applied else { return }
            handler?(channelId, seq, host, account)
            if refreshDetail {
                self.runOnWatchQueue { [weak self] in
                    guard let self, self.socketReadGeneration == connection,
                          let current = self.feedThreads[channelId], current.incarnation == incarnation,
                          current.needsReadConfirmation else { return }
                    self.enqueueDetailLocked(channelId)
                    self.refreshPendingLocked()
                }
            }
        }
    }

    private func enqueueDetailLocked(_ id: String) {
        guard id != AppConstants.doorayThreadsOverviewChannelId,
              DoorayDeepLinkResolver.isStrictAsciiDigits(id) else { return }
        pendingDetails.insert(id)
    }

    private func refreshPendingLocked() {
        guard !pendingDetails.isEmpty, !feedInFlight, isRunning, !isDisplaySleeping, !isLowPowerMode else { return }
        pollThreadFeedLocked(respectCooldown: false, targeted: true)
    }

    private func resumeFeedOrRefreshPendingLocked() {
        guard !feedInFlight, !isDisplaySleeping else { return }
        if resumeFeedAfterRequest && !isLowPowerMode {
            pollThreadFeedLocked(respectCooldown: false)
        } else if pendingOverviewRead {
            pollThreadFeedLocked(respectCooldown: false, readSyncOnly: isLowPowerMode)
        } else {
            refreshPendingLocked()
        }
    }

    public func seedRecentTransitions(_ transitions: [ChannelTransitionRecord], activeChannelId: String?) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            for transition in transitions {
                self.applyTransitionLocked(transition, activeChannelId: activeChannelId)
            }
            self.refreshPendingLocked()
            self.scheduleSafetyTimerLocked()
        }
    }

    public func recordChannelTransition(_ transition: ChannelTransitionRecord, activeChannelId: String?) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.applyTransitionLocked(transition, activeChannelId: activeChannelId)
            self.refreshPendingLocked()
            self.scheduleSafetyTimerLocked()
        }
    }

    public func recordUnreadCountIncreased(activeChannelId: String?) {
        recordUnreadCountIncreased(delta: 1, activeChannelId: activeChannelId)
    }

    public func recordUnreadCountIncreased(delta: Int, activeChannelId: String?) {
        watchQueue.async { [weak self] in
            guard let self,
                  self.isRunning,
                  !self.isDisplaySleeping,
                  !self.isLowPowerMode else { return }
            guard !self.socketConnected else { return }
            self.pendingUnreadDelta += max(1, delta)
            guard self.unreadCheckToken == nil else {
                if self.pendingUnreadChannelId != activeChannelId { self.pendingUnreadChannelId = nil }
                return
            }
            self.pendingUnreadChannelId = activeChannelId
            self.pendingUnreadObservedAt = self.clock.now()
            self.osDeliveredDuringUnreadWindow = 0
            var lastPoll = self.lastPollAt
            if !self.feedThreads.isEmpty, let lastFeedPoll = self.lastFeedPollAt {
                lastPoll = max(lastPoll ?? lastFeedPoll, lastFeedPoll)
            }
            let cooldownRemaining = lastPoll.map { self.minPollCooldown - (self.monotonicClock.elapsed() - $0) } ?? .zero
            let delay = max(.seconds(self.unreadCheckDelay), cooldownRemaining).components
            let generation = self.generation
            self.unreadCheckToken = self.scheduler.scheduleOnce(
                after: Double(delay.seconds) + Double(delay.attoseconds) / 1e18
            ) { [weak self] in
                guard let self else { return }
                self.runOnWatchQueue { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.unreadCheckToken = nil
                    let coveredByOS = self.osDeliveredDuringUnreadWindow >= max(1, self.pendingUnreadDelta)
                    self.pendingUnreadObservedAt = nil
                    self.pendingUnreadChannelId = nil
                    self.pendingUnreadDelta = 0
                    self.osDeliveredDuringUnreadWindow = 0
                    guard !coveredByOS else { return }
                    self.pollTrackedThreadsLocked(respectCooldown: true, forceAllActive: true)
                }
            }
        }
    }

    public func recordThreadsOverviewUnreadDecreased() {
        watchQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.overviewReadCheckToken?.cancel()
            let generation = self.generation
            self.overviewReadCheckToken = self.scheduler.scheduleOnce(after: 1.5) { [weak self] in
                guard let self else { return }
                self.runOnWatchQueue { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.overviewReadCheckToken = nil
                    self.pendingOverviewRead = true
                    self.resumeFeedOrRefreshPendingLocked()
                }
            }
        }
    }

    public func recordOSNotificationDelivered(_ notification: DoorayNotification) {
        watchQueue.async { [weak self] in
            guard let self, self.isRunning, !notification.isTest, notification.recId > 0 else { return }
            _ = self.updateTenantLocked()
            guard notification.tenantHost == self.tenantHost,
                  notification.roomReadAccountGeneration == self.accountGeneration,
                  !self.recentOSNotifications.contains(where: {
                      $0.hasSameLocalDelivery(as: notification)
                  }) else { return }
            let hasBody = !notification.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard hasBody || notification.channelLogId != nil || notification.channelSeq != nil else { return }
            if hasBody, let pendingAt = self.pendingUnreadObservedAt,
               notification.deliveredDate >= pendingAt.addingTimeInterval(-1.0),
               !notification.channelIdInferredFromTitle, let id = notification.channelId,
               self.retryDetails[id] == nil {
                // A matching foreground room can account for its own bump, not a different room's demand.
                if let thread = self.feedThreads[id] {
                    if thread.isFollowing,
                       notification.channelSeq.map({ $0 > thread.lastSeenSeq && !thread.processedAhead.contains($0) }) ?? true {
                        self.osDeliveredDuringUnreadWindow += 1
                    }
                } else if self.pendingUnreadChannelId == id {
                    self.osDeliveredDuringUnreadWindow += 1
                }
            }
            var sample = notification
            sample.attachment = nil
            self.recentOSNotifications.append(sample)
            let cutoff = self.clock.now().addingTimeInterval(-120)
            self.recentOSNotifications.removeAll { $0.deliveredDate < cutoff }
            if self.recentOSNotifications.count > 60 {
                self.recentOSNotifications.removeFirst(self.recentOSNotifications.count - 60)
            }
        }
    }

    public func isConfirmedThread(channelId: String, tenantHost: String?) -> Bool {
        watchQueue.sync {
            feedThreads[channelId] != nil && self.tenantHost == tenantHost
                && apiHostProvider?()?.lowercased() == tenantHost
                && sessionObserver?.authenticatedSessionGeneration == sessionGeneration
                && accountGenerationProvider?() == accountGeneration
        }
    }

    public func recordChannelRead(
        channelId: String, at observedAt: Date, tenantHost: String? = nil, accountGeneration: UInt64? = nil,
        originatingClockGeneration: UInt64? = nil
    ) {
        recordLocalRead(channelId: channelId, at: observedAt, tenantHost: tenantHost,
                        accountGeneration: accountGeneration, originatingClockGeneration: originatingClockGeneration)
    }

    public func recordAllRead(
        before cutoff: Date, tenantHost: String? = nil, accountGeneration: UInt64? = nil, originatingClockGeneration: UInt64? = nil
    ) {
        recordLocalRead(channelId: nil, at: cutoff, tenantHost: tenantHost,
                        accountGeneration: accountGeneration, originatingClockGeneration: originatingClockGeneration)
    }

    private func recordLocalRead(
        channelId: String?, at observedAt: Date, tenantHost: String?, accountGeneration: UInt64?, originatingClockGeneration: UInt64?
    ) {
        // Capture before queueing; a legacy callback may already carry the clock epoch of its source record.
        let clockGeneration = originatingClockGeneration ?? readClock.sample().generation
        watchQueue.async { [weak self] in
            guard let self else { return }
            _ = self.updateTenantLocked()
            guard (tenantHost == nil && accountGeneration == nil)
                || (tenantHost == self.tenantHost && accountGeneration == self.accountGeneration) else { return }
            let (now, currentGeneration) = self.observeLocalReadClockLocked()
            guard clockGeneration == currentGeneration, observedAt <= now else { return }
            if let channelId {
                self.lastReadAtByChannel[channelId] = max(self.lastReadAtByChannel[channelId] ?? observedAt, observedAt)
                if self.lastReadAtByChannel.count > 200 {
                    let staleCutoff = now.addingTimeInterval(-43_200)
                    self.lastReadAtByChannel = self.lastReadAtByChannel.filter { $0.value >= staleCutoff }
                }
            } else {
                self.lastAllReadBefore = max(self.lastAllReadBefore ?? observedAt, observedAt)
            }
        }
    }

    @discardableResult
    private func observeLocalReadClockLocked() -> (date: Date, generation: UInt64) {
        let sample = readClock.sample()
        if sample.generation != localReadClockGeneration {
            localReadClockGeneration = sample.generation
            lastReadAtByChannel.removeAll()
            lastAllReadBefore = nil
        }
        return sample
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        if critical {
            stateLock.withLock {
                if _recentNotifications.count > 5 {
                    _recentNotifications = Array(_recentNotifications.prefix(5))
                }
            }
        }
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.recentOSNotifications.removeAll()
            self.pruneThreadsLocked(now: self.monotonicClock.elapsed())
            if critical {
                let cutoff = self.clock.now().addingTimeInterval(-3600)
                self.lastReadAtByChannel = self.lastReadAtByChannel.filter { $0.value >= cutoff }
            }
        }
    }

    public func flushForTesting() {
        watchQueue.sync {}
        watchQueue.sync {}
    }

    // MARK: - Internal State Machine (watchQueue)

    private func runOnWatchQueue(_ work: @escaping @Sendable () -> Void) {
        if DispatchQueue.getSpecific(key: watchQueueKey) == true {
            work()
        } else {
            watchQueue.async(execute: work)
        }
    }

    private func scheduleSafetyTimerLocked() {
        guard isRunning,
              (apiHostProvider != nil || !trackedThreads.isEmpty || !feedThreads.isEmpty ||
               !retryDetails.isEmpty || !pendingDetails.isEmpty),
              !isDisplaySleeping,
              !isLowPowerMode,
              safetyPollInterval > 0 else {
            safetyTimerToken?.cancel()
            safetyTimerToken = nil
            return
        }
        guard safetyTimerToken == nil else { return }
        let generation = self.generation
        safetyTimerToken = scheduler.scheduleRepeating(interval: safetyPollInterval) { [weak self] in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                guard let self, self.generation == generation, !self.updateTenantLocked() else { return }
                if self.socketConnected {
                    let now = self.monotonicClock.elapsed()
                    self.pruneThreadsLocked(now: now, keepActiveId: self.activeChannelIdProvider())
                    self.pendingDetails.formUnion(self.retryDetails.keys)
                    for (id, thread) in self.feedThreads where thread.needsReadConfirmation ||
                        thread.canFillGap(at: now) {
                        self.enqueueDetailLocked(id)
                    }
                    self.refreshPendingLocked()
                    self.scheduleSafetyTimerLocked()
                } else if !self.feedThreads.isEmpty || !self.retryDetails.isEmpty || !self.pendingDetails.isEmpty {
                    self.pollTrackedThreadsLocked(respectCooldown: true)
                }
            }
        }
    }

    private func applyTransitionLocked(_ transition: ChannelTransitionRecord, activeChannelId: String?) {
        if transition.fromChannelId == AppConstants.doorayThreadsOverviewChannelId ||
            transition.toKnownTitles.contains(where: { $0.contains(" | ") }) {
            if feedThreads[transition.toChannelId] == nil { enqueueDetailLocked(transition.toChannelId) }
        }
        let now = monotonicClock.elapsed()
        if let fromId = transition.fromChannelId { visitThreadLocked(fromId, now: now) }
        visitThreadLocked(transition.toChannelId, now: now)
        pruneThreadsLocked(now: now, keepActiveId: activeChannelId)
    }

    private func visitThreadLocked(_ id: String, now: Duration) {
        guard feedThreads[id] != nil else { return }
        let lastPolledAt = trackedThreads[id]?.lastPolledAt
        trackedThreads[id] = TrackedThread(channelId: id, lastActivityAt: now, lastPolledAt: lastPolledAt)
    }

    private func pruneThreadsLocked(now: Duration, keepActiveId: String? = nil) {
        let ttlCutoff = now - threadTTL
        trackedThreads = trackedThreads.filter { cid, thread in
            cid == keepActiveId || thread.lastActivityAt >= ttlCutoff
        }
        if trackedThreads.count > maxTrackedThreads {
            let oldest = trackedThreads.values.filter { $0.channelId != keepActiveId }.sorted { lhs, rhs in
                if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt < rhs.lastActivityAt }
                return lhs.channelId < rhs.channelId
            }
            for victim in oldest.prefix(trackedThreads.count - maxTrackedThreads) {
                trackedThreads.removeValue(forKey: victim.channelId)
            }
        }
        feedThreads = feedThreads.filter { cid, thread in
            trackedThreads[cid] != nil || cid == keepActiveId || thread.lastActivityAt >= ttlCutoff
        }
        listedThreadIds.formIntersection(feedThreads.keys)
        for (id, failedAt) in retryDetails where failedAt < ttlCutoff {
            retryDetails[id] = nil
            expectedSequences[id] = nil
            socketDiscoveryCutoffs[id] = nil
        }
        if !pendingReads.isEmpty {
            pendingReads = pendingReads.filter { $0.value.observedAt >= ttlCutoff }
        }
        heldReplies.removeAll { candidate in
            guard let thread = feedThreads[candidate.entry.channelId] else { return true }
            return candidate.entry.seq <= thread.lastReadSeq
        }
        earlyDeletions = earlyDeletions.filter { pendingDetails.contains($0.key) || fetchingDetails.contains($0.key) }
        gapQueue.removeAll { feedThreads[$0] == nil }
        visitedQueue.removeAll { trackedThreads[$0] == nil }
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func threadTopic(_ rawTitle: String?, rootMessageText: String?) -> String? {
        let source = nonempty(rawTitle) ?? rootMessageText ?? ""
        let collapsed = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        let limit = ChannelTitleMatcher.threadFeedTopicSnippetLength
        if collapsed.count > limit {
            return collapsed.prefix(limit).trimmingCharacters(in: .whitespaces) + ChannelTitleMatcher.threadFeedTruncationMarker
        }
        return collapsed
    }

    private func pollThreadFeedLocked(
        respectCooldown: Bool,
        readSyncOnly requestedReadSync: Bool = false,
        targeted: Bool = false,
        afterPoll: (@Sendable () -> Void)? = nil
    ) {
        guard isRunning, !isDisplaySleeping, requestedReadSync || !isLowPowerMode else { return }
        guard !updateTenantLocked(), !feedInFlight, apiHostProvider == nil || tenantHost != nil else { return }
        var readSyncOnly = requestedReadSync
        if !readSyncOnly && !targeted {
            let paused = !socketConnected && settingsStore.load().isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar)
            if paused && pendingOverviewRead {
                readSyncOnly = true
                resumeFeedAfterRequest = false
            } else if feedBaselined {
                guard !paused else {
                    resumeFeedAfterRequest = false
                    afterPoll?()
                    return
                }
                let now = monotonicClock.elapsed()
                if respectCooldown, let lastFeedPollAt, now - lastFeedPollAt < minPollCooldown {
                    afterPoll?()
                    return
                }
                lastFeedPollAt = now
            }
        }
        let readOnlyRequest = readSyncOnly
        var ids = pendingDetails
        if !targeted {
            ids.formUnion(retryDetails.keys)
            ids.formUnion(feedThreads.keys)
            pendingOverviewRead = false
            if !readSyncOnly {
                resumeFeedAfterRequest = false
            }
        }
        pendingDetails.removeAll(keepingCapacity: true)
        fetchingDetails = ids
        feedInFlight = true
        let generation = self.generation
        let (requestedAt, readClockGeneration) = readClock.sample()
        logsFetcher.fetchThreadChannels(channelIds: ids.sorted(), expectedHost: tenantHost) { [weak self] snapshot in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                guard let self, self.generation == generation, !self.updateTenantLocked() else { return }
                self.feedInFlight = false
                let attempted = self.fetchingDetails
                self.fetchingDetails.removeAll(keepingCapacity: true)
                let superseded = self.unfollowedDuringFetch
                self.unfollowedDuringFetch.removeAll(keepingCapacity: true)
                let snapshot = self.validatedDetailsLocked(snapshot, attempted: attempted, superseded: superseded)
                let failed = snapshot?.failedChannelIds ?? attempted
                for id in attempted where !superseded.contains(id) {
                    if failed.contains(id) {
                        if self.retryDetails[id] == nil {
                            self.retryDetails[id] = self.monotonicClock.elapsed()
                            self.logger?.log("thread-watcher", "detailFailed", level: .warning, fields: ["threadId": .id(id)])
                        }
                    } else {
                        self.retryDetails[id] = nil
                    }
                }
                let readOnly = readOnlyRequest || self.isLowPowerMode || self.isDisplaySleeping
                self.handleThreadChannelsSnapshotLocked(
                    snapshot, requestedAt: requestedAt, readClockGeneration: readClockGeneration, readSyncOnly: readOnly, targeted: targeted
                )
                for id in attempted where self.feedThreads[id] == nil && !self.pendingDetails.contains(id) && self.retryDetails[id] == nil {
                    self.expectedSequences[id] = nil
                    self.socketDiscoveryCutoffs[id] = nil
                }
                afterPoll?()
                self.resumeFeedOrRefreshPendingLocked()
            }
        }
    }

    private func matchesObservedViewerLocked(_ viewer: String) -> Bool {
        guard let tenantHost else { return true }
        return matchesObservedViewer(tenantHost, viewer)
    }

    private func validatedDetailsLocked(
        _ snapshot: DoorayThreadChannelsSnapshot?, attempted: Set<String>, superseded: Set<String>
    ) -> DoorayThreadChannelsSnapshot? {
        guard let snapshot else { return nil }
        let usable = snapshot.threads.filter { !superseded.contains($0.channelId) }
        let viewers = Set(usable.lazy.filter(\.hasCompleteMembership).compactMap(\.viewerId))
        var changedViewer = false
        if !socketConnected, viewers.count == 1, let viewer = viewers.first, matchesObservedViewerLocked(viewer) {
            if let previous = currentViewerId, previous != viewer {
                let candidates = pendingDetails.union(retryDetails.keys).union(feedThreads.keys).subtracting(attempted)
                changeViewerLocked(to: viewer, retaining: candidates)
                changedViewer = true
            } else {
                currentViewerId = viewer
            }
        }

        var failures = snapshot.failedChannelIds
        // REST membership can get ahead of the socket's passive account observation.
        // Do not attach a contradictory viewer's sequence to the observed profile.
        let contradictsObservedViewer = viewers.contains { !matchesObservedViewerLocked($0) }
        var threads: [DoorayThreadChannelSummary] = []
        for summary in usable {
            // A missing viewer alone is not an account switch. Once a switch is
            // proven, don't use an unscoped detail from that same batch.
            let matchesViewer = summary.viewerId.map { $0 == currentViewerId && matchesObservedViewerLocked($0) }
                ?? (!changedViewer && !contradictsObservedViewer)
            if summary.hasCompleteMembership && matchesViewer {
                threads.append(summary)
            } else {
                failures.insert(summary.channelId)
            }
        }
        let nonThreads = snapshot.nonThreadChannelIds.intersection(attempted).subtracting(superseded)
        return .init(threads: threads, failedChannelIds: failures, nonThreadChannelIds: nonThreads)
    }

    private func discardNonThreadsLocked(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for id in ids {
            feedThreads[id] = nil
            trackedThreads[id] = nil
            listedThreadIds.remove(id)
            pendingDetails.remove(id)
            expectedSequences[id] = nil
            socketDiscoveryCutoffs[id] = nil
            pendingReads[id] = nil
        }
        gapQueue.removeAll { ids.contains($0) }
        visitedQueue.removeAll { ids.contains($0) }
        heldReplies.removeAll { ids.contains($0.entry.channelId) }
    }

    private func handleThreadChannelsSnapshotLocked(
        _ snapshot: DoorayThreadChannelsSnapshot?, requestedAt: Date, readClockGeneration: UInt64, readSyncOnly: Bool, targeted: Bool
    ) {
        let now = monotonicClock.elapsed()
        if let snapshot { discardNonThreadsLocked(snapshot.nonThreadChannelIds) }
        guard let snapshot, !snapshot.threads.isEmpty || snapshot.failedChannelIds.isEmpty else {
            lastFeedFailureAt = now
            scheduleSafetyTimerLocked()
            return
        }
        lastFeedFailureAt = nil
        let activeChannel = activeChannelIdProvider()
        let startedAt = watcherStartup?.date ?? clock.now()
        let baseline = !feedBaselined && !readSyncOnly && !targeted
        // REST/local discoveries treat equality as history; an actual socket event
        // can identify a live reply within the same clock tick as startup.
        let firstPostStartDate = Date(timeIntervalSinceReferenceDate: startedAt.timeIntervalSinceReferenceDate.nextUp)
        var historyCutoffs: [String: Date] = [:]
        var seeded = 0
        var confirmed: [ThreadIdentity] = []
        var replies: [PendingReplyCandidate] = []
        var readEvents: [(id: String, seq: Int64, title: String?, requiresDemand: Bool)] = []
        var socketReads: [(id: String, seq: Int64)] = []
        if !targeted { listedThreadIds.removeAll(keepingCapacity: true) }
        var received = Set<String>()
        for summary in snapshot.threads {
            let id = summary.channelId
            guard id != AppConstants.doorayThreadsOverviewChannelId,
                  DoorayDeepLinkResolver.isStrictAsciiDigits(id),
                  received.insert(id).inserted else { continue }
            listedThreadIds.insert(id)
            let previous = feedThreads[id]
            let socketCutoff = socketDiscoveryCutoffs.removeValue(forKey: id)
            let cutoff = socketCutoff ?? firstPostStartDate
            // Same-thread rows prove those positions exist, but not that the last row is the end.
            var detailSeq = summary.seq
            var hasLiveEntry = false
            for entry in summary.recentEntries where entry.channelId == id {
                detailSeq = max(detailSeq, entry.seq)
                hasLiveEntry = hasLiveEntry || entry.sentAt >= cutoff
            }
            let seed = previous == nil && !readSyncOnly && socketCutoff == nil && summary.updatedAt < cutoff && !hasLiveEntry
            if previous == nil { nextThreadIncarnation &+= 1 }
            var thread = previous ?? TrackedFeedThread(
                channelId: id, incarnation: nextThreadIncarnation,
                lastSeenSeq: seed ? max(detailSeq, summary.readSeq) : summary.readSeq,
                targetSeq: detailSeq, replyState: ReplyState(lastReadSeq: summary.readSeq),
                minimumSentAt: seed ? nil : cutoff, startupHistoryCutoff: cutoff, lastActivityAt: now
            )
            for seq in earlyDeletions.removeValue(forKey: id) ?? [] { thread.recordDeletion(of: seq) }
            if seed { seeded += 1 }
            if !readSyncOnly, let historyCutoff = thread.startupHistoryCutoff {
                historyCutoffs[id] = historyCutoff
                thread.startupHistoryCutoff = nil
            }
            thread.viewerId = summary.viewerId ?? thread.viewerId
            thread.setFollowing(summary.isFollowing, stateLock: stateLock)
            thread.parentChannelId = summary.parentChannelId ?? thread.parentChannelId
            thread.parentTitle = Self.nonempty(summary.parentChannelTitle) ?? thread.parentTitle
            if let opponent = Self.nonempty(summary.parentChannelOpponentId), thread.parentOpponentId != opponent {
                thread.parentOpponentId = opponent
                thread.resolvedParentName = nil
            }
            thread.rawThreadTitle = Self.nonempty(summary.title)
            thread.rootMessageText = Self.nonempty(summary.rootMessageText) ?? thread.rootMessageText
            thread.targetSeq = max(thread.targetSeq, detailSeq, expectedSequences.removeValue(forKey: id) ?? 0)
            // A scheduled retry is not activity and must not renew the thread's TTL.
            if thread.targetSeq > (previous?.targetSeq ?? 0) {
                thread.lastActivityAt = now
            }

            if previous == nil || previous?.targetSeq != thread.targetSeq || previous?.isFollowing != thread.isFollowing {
                logger?.log("thread-watcher", "detail", fields: [
                    "threadId": .id(id), "seq": .number(summary.seq), "readSeq": .number(summary.readSeq),
                    "following": .bool(thread.isFollowing), "initial": .bool(seed),
                ])
            }
            let pendingRead = pendingReads.removeValue(forKey: id).flatMap { receipt in
                now - receipt.observedAt <= threadTTL && (summary.viewerId == nil || summary.viewerId == currentViewerId)
                    ? receipt.seq : nil
            }
            if let pendingRead, pendingRead > summary.readSeq {
                socketReads.append((id, pendingRead))
            }
            let readSeq = summary.readSeq
            let advanced = readSeq > thread.lastReadSeq
            if advanced {
                stateLock.withLock { thread.replyState.lastReadSeq = readSeq }
            }
            // Only a reported end that covers all known replies can retire OS deliveries without a sequence.
            // Zero is also the decoder's fallback when the top-level sequence is unavailable.
            let end = thread.lastReadableSeq
            let fullyRead = summary.seq > 0 && summary.seq >= end && summary.readSeq >= thread.lastReadSeq
                && summary.readSeq >= end
            let awaiting = thread.needsReadConfirmation || pendingRead != nil
            let title = Self.title(for: thread.identity)
            let reconcileFirstOSRead = previous == nil && fullyRead && recentOSNotifications.contains {
                $0.deliveredDate <= requestedAt && ($0.channelId.map { $0 == id } ?? ChannelTitleMatcher.titlesMatch($0.title, title))
            }
            let reconcileFirstPrefix = previous == nil && !seed && !fullyRead && readSeq > 0
            let applyOSCutoff = fullyRead && (advanced || awaiting || reconcileFirstOSRead)
            thread.needsReadConfirmation = !fullyRead && thread.lastReadSeq >= end
                && (awaiting || advanced || reconcileFirstPrefix)
            if advanced || reconcileFirstPrefix || applyOSCutoff {
                readEvents.append((id, thread.lastReadSeq, applyOSCutoff ? title : nil, false))
            } else if previous == nil && fullyRead {
                // Accepted replies can outlive both tracking and the bounded recall cache.
                readEvents.append((id, readSeq, nil, true))
            }
            thread.advanceCursor()

            if !readSyncOnly && !seed {
                replies.append(contentsOf: collectRepliesLocked(summary.recentEntries, for: &thread, through: detailSeq, fromFeed: true))
                if thread.canFillGap(at: now), !logRequestsInFlight.contains(id), !gapQueue.contains(id) {
                    gapQueue.append(id)
                }
            }
            feedThreads[id] = thread
            let identity = thread.identity
            if previous?.identity != identity { confirmed.append(identity) }
            if id == activeChannel { visitThreadLocked(id, now: now) }
        }

        pruneThreadsLocked(now: now, keepActiveId: activeChannel)
        for event in readEvents {
            if let title = event.title {
                logDetailRead(channelId: event.id, through: event.seq, complete: true)
                // A targeted detail may omit a tracked sibling with the same title.
                // Keep the full receipt for ID-resolved deliveries, but omit the ambiguous title.
                let ambiguousTitle = feedThreads.values.contains { thread in
                    thread.channelId != event.id && ChannelTitleMatcher.titlesMatch(title, Self.title(for: thread.identity))
                }
                // A reply delivered after the detail request began may not be in its snapshot.
                emitThreadRead(channelId: event.id, through: event.seq,
                               knownTitles: ambiguousTitle ? [] : [title], unsequencedThrough: requestedAt,
                               readClockGeneration: readClockGeneration)
            } else {
                emitThreadReadThrough(channelId: event.id, through: event.seq, requiresDemand: event.requiresDemand)
            }
        }
        for (id, seq) in socketReads {
            guard let thread = feedThreads[id] else { continue }
            publishSocketReadLocked(channelId: id, through: seq, thread: thread, refreshDetail: false)
        }
        // Apply the detail's receipts before its identity can admit a pending VIP reply.
        emitThreadsConfirmed(confirmed)

        if baseline {
            feedBaselined = true
            logger?.log("thread-watcher", "initialized", fields: ["count": .number(seeded)])
        }
        if !readSyncOnly {
            let seedEntries = historyCutoffs.isEmpty ? [] : startupHistoryEntriesLocked(snapshot, cutoffs: historyCutoffs)
            if !heldReplies.isEmpty {
                let recovered = heldReplies.filter { received.contains($0.entry.channelId) }
                if !recovered.isEmpty {
                    heldReplies.removeAll { received.contains($0.entry.channelId) }
                    replies.insert(contentsOf: recovered, at: 0)
                }
            }
            resolveAndEmitRepliesLocked(replies, seedEntries: seedEntries, parentChannels: received)
            drainLogQueueLocked()
        }
        rememberThreadsLocked(snapshot.threads)
        scheduleSafetyTimerLocked()
    }

    // Messenger lists the threads it notified about only in an overview whose request can mark them as seen.
    // Remember their IDs instead, so that a restart can match and clear deliveries from them.
    private func restoreKnownThreadsLocked(for memberId: String) {
        guard let tenantHost else { return }
        let account = DoorayDeepLinkResolver.accountDiscriminator(host: tenantHost, memberId: memberId)
        guard knownThreads?.accountDiscriminator != account else { return }
        let saved = settingsStore.load().knownThreads
        let expiry = clock.now().addingTimeInterval(-Self.knownThreadLifetime)
        let activity = saved?.accountDiscriminator == account ? saved?.activityById.filter { $0.value >= expiry } : nil
        for id in activity?.keys.sorted() ?? [] where feedThreads[id] == nil { enqueueDetailLocked(id) }
        knownThreads = KnownThreads(accountDiscriminator: account, activityById: activity ?? [:])
    }

    private func rememberThreadsLocked(_ threads: [DoorayThreadChannelSummary]) {
        guard let previous = knownThreads else { return }
        let expiry = clock.now().addingTimeInterval(-Self.knownThreadLifetime)
        var activity = previous.activityById
        for thread in threads {
            // An hour of precision is enough to rank threads and keeps busy ones from saving on every reply.
            if let known = activity[thread.channelId], thread.updatedAt < known.addingTimeInterval(3_600) { continue }
            activity[thread.channelId] = thread.updatedAt
        }
        activity = activity.filter { $0.value >= expiry }
        if activity.count > Self.maxKnownThreads {
            let recent = activity.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(Self.maxKnownThreads)
            activity = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        }
        guard activity != previous.activityById else { return }
        let updated = KnownThreads(accountDiscriminator: previous.accountDiscriminator, activityById: activity)
        knownThreads = updated
        settingsStore.update { $0.knownThreads = updated }
    }

    private func collectRepliesLocked(
        _ entries: [DoorayChannelLogEntry], for thread: inout TrackedFeedThread, through target: Int64, fromFeed: Bool
    ) -> [PendingReplyCandidate] {
        var candidates: [PendingReplyCandidate] = []
        let cutoff = thread.minimumSentAt
        // Count even intentionally silent entries, but never use a later reply to cross a hole.
        for entry in entries.sorted(by: { $0.seq < $1.seq }) {
            guard entry.channelId == thread.channelId, entry.seq > thread.lastSeenSeq,
                  entry.seq > thread.lastReadSeq, entry.seq <= target else { continue }
            // A pre-start entry bounds history, not the member's read position.
            // A later live reply alone is never evidence that a hole is historical.
            if let cutoff, entry.sentAt < cutoff {
                thread.lastSeenSeq = entry.seq
                if !thread.processedAhead.isEmpty {
                    thread.processedAhead = thread.processedAhead.filter { $0 > entry.seq }
                }
                thread.advanceCursor()
                continue
            }
            if entry.seq == thread.lastSeenSeq + 1 {
                thread.lastSeenSeq = entry.seq
                thread.advanceCursor()
            } else if !thread.processedAhead.insert(entry.seq).inserted {
                continue
            }
            candidates.append(PendingReplyCandidate(
                entry: entry, fromFeed: fromFeed, incarnation: thread.incarnation, followEpoch: thread.replyState.followEpoch
            ))
        }
        // An outstanding page can still supply a reply from its older recovery window.
        if !logRequestsInFlight.contains(thread.channelId) { thread.retireUnrecoverableGap() }
        return candidates
    }

    private func drainLogQueueLocked() {
        guard isRunning, !isLowPowerMode, !isDisplaySleeping, !isDrainingLogQueue else { return }
        isDrainingLogQueue = true
        defer { isDrainingLogQueue = false }
        let generation = self.generation
        while logRequestsInFlight.count < 5 {
            let id: String
            let through: Int64?
            if !gapQueue.isEmpty {
                id = gapQueue.removeFirst()
                guard let thread = feedThreads[id], listedThreadIds.contains(id),
                      thread.canFillGap(at: monotonicClock.elapsed()) else { continue }
                through = thread.targetSeq
            } else if !visitedQueue.isEmpty {
                id = visitedQueue.removeFirst()
                guard !listedThreadIds.contains(id), trackedThreads[id] != nil,
                      id != activeChannelIdProvider() else { continue }
                through = nil
            } else {
                return
            }
            guard let thread = feedThreads[id], logRequestsInFlight.insert(id).inserted else { continue }
            if through == nil {
                let now = monotonicClock.elapsed()
                lastPollAt = now
                trackedThreads[id]?.lastPolledAt = now
            }
            let incarnation = thread.incarnation
            let followEpoch = thread.replyState.followEpoch
            let wasFollowing = thread.isFollowing
            logsFetcher.fetchRecentChannelLogs(channelId: id, limit: logLimit(for: thread), bypassLogCache: true) { [weak self] page in
                guard let self else { return }
                self.runOnWatchQueue { [weak self] in
                    guard let self, self.generation == generation, !self.updateTenantLocked() else { return }
                    self.logRequestsInFlight.remove(id)
                    guard self.retryDetails[id] == nil, let current = self.feedThreads[id],
                          current.incarnation == incarnation, current.replyState.followEpoch == followEpoch,
                          current.isFollowing == wasFollowing else {
                        self.drainLogQueueLocked()
                        return
                    }
                    if let through {
                        self.handleGapPageLocked(page, channelId: id, through: through)
                    } else if let page {
                        self.handleVisitedPageLocked(page, channelId: id)
                    }
                    self.drainLogQueueLocked()
                }
            }
        }
    }

    private func handleGapPageLocked(_ page: DoorayChannelLogsPage?, channelId: String, through upper: Int64) {
        guard !isLowPowerMode, !isDisplaySleeping, var thread = feedThreads[channelId] else { return }
        let replies = collectRepliesLocked(page?.entries ?? [], for: &thread, through: upper, fromFeed: true)
        if page != nil { thread.passDeletedReplies() }
        recordGap(&thread, through: upper)
        feedThreads[channelId] = thread
        if thread.targetSeq > upper, thread.canFillGap(at: monotonicClock.elapsed()), !gapQueue.contains(channelId) {
            gapQueue.append(channelId)
        }
        resolveAndEmitRepliesLocked(replies)
    }

    private func recordGap(_ thread: inout TrackedFeedThread, through upper: Int64) {
        guard upper > thread.lastSeenSeq else { return }
        let first = thread.lastSeenSeq + 1
        let previous = thread.gapRetry
        let delay = min(.seconds(900), (previous?.delay ?? .seconds(30)) * 2)
        thread.gapRetry = (first, upper, delay, monotonicClock.elapsed() + delay)
        guard previous == nil, let logger else { return }
        let known = thread.processedAhead.lazy.filter { $0 <= upper }.count
        logger.log("thread-watcher", "gap", level: .warning, fields: [
            "threadId": .id(thread.channelId), "seq": .number(upper), "firstMissing": .number(first),
            "missing": .number(upper - thread.lastSeenSeq - Int64(known)),
        ])
    }

    private func logLimit(for thread: TrackedFeedThread) -> Int {
        Int(min(Int64(Self.maxRecoveryLogs), max(10, thread.targetSeq - thread.lastSeenSeq)))
    }

    private func pollTrackedThreadsLocked(respectCooldown: Bool, forceAllActive: Bool = false) {
        guard isRunning, !isDisplaySleeping, !isLowPowerMode else { return }
        let settings = settingsStore.load()
        guard !settings.isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar) else { return }

        let now = monotonicClock.elapsed()
        pruneThreadsLocked(now: now, keepActiveId: activeChannelIdProvider())
        let shouldRetryFeedBaseline = !feedBaselined
            && (lastFeedFailureAt.map { now - $0 >= .seconds(60) } ?? true)
        if feedBaselined || !feedThreads.isEmpty || shouldRetryFeedBaseline {
            pollThreadFeedLocked(respectCooldown: respectCooldown) { [weak self] in
                self?.pollVisitedThreadsLocked(respectCooldown: respectCooldown, forceAllActive: forceAllActive)
            }
        } else {
            scheduleSafetyTimerLocked()
        }
    }

    private func pollVisitedThreadsLocked(respectCooldown: Bool, forceAllActive: Bool) {
        guard isRunning, !isDisplaySleeping, !isLowPowerMode else { return }
        let now = monotonicClock.elapsed()
        if respectCooldown, let lastPollAt, now - lastPollAt < minPollCooldown { return }
        let activeChannel = activeChannelIdProvider()
        for (cid, tracked) in trackedThreads {
            guard cid != activeChannel, !listedThreadIds.contains(cid), retryDetails[cid] == nil,
                  !logRequestsInFlight.contains(cid), !visitedQueue.contains(cid) else { continue }
            if !forceAllActive, let lastPolledAt = tracked.lastPolledAt {
                let idleAge = now - tracked.lastActivityAt
                let requiredGap: Duration = idleAge < .seconds(900) ? .zero : (idleAge < .seconds(3600) ? .seconds(180) : .seconds(600))
                if now - lastPolledAt < requiredGap { continue }
            }
            visitedQueue.append(cid)
        }
        drainLogQueueLocked()
    }

    private func handleVisitedPageLocked(_ page: DoorayChannelLogsPage, channelId: String) {
        guard !isLowPowerMode, !isDisplaySleeping, trackedThreads[channelId] != nil,
              var thread = feedThreads[channelId],
              let maxSeq = page.entries.lazy.filter({ $0.channelId == channelId }).map(\.seq).max() else { return }
        // If the feed rediscovered this thread while /logs was running, honor the feed's upper bound.
        let fromFeed = listedThreadIds.contains(channelId)
        if !fromFeed { thread.targetSeq = max(thread.targetSeq, maxSeq) }
        let replies = collectRepliesLocked(page.entries, for: &thread, through: thread.targetSeq, fromFeed: fromFeed)
        recordGap(&thread, through: thread.targetSeq)
        feedThreads[channelId] = thread
        if !replies.isEmpty {
            trackedThreads[channelId]?.lastActivityAt = monotonicClock.elapsed()
        }
        resolveAndEmitRepliesLocked(replies)
    }

    private func shouldDeliverLocked(
        _ candidate: PendingReplyCandidate, activeChannel: String?, rule: MentionRule?
    ) -> Bool {
        let entry = candidate.entry
        let reason: LogValue?
        if entry.channelId == activeChannel {
            reason = "active"
        } else if feedThreads[entry.channelId]?.incarnation != candidate.incarnation {
            reason = "untracked"
        } else if let thread = feedThreads[entry.channelId], entry.seq <= thread.lastReadSeq {
            reason = "read"
        } else if lastAllReadBefore.map({ entry.sentAt <= $0 }) == true {
            reason = "localRead"
        } else if let readAt = lastReadAtByChannel[entry.channelId],
                  entry.sentAt <= (candidate.fromFeed ? readAt : readAt.addingTimeInterval(AppConstants.readSuppressionWindowSeconds)) {
            reason = "localRead"
        } else {
            reason = exclusionLocked(entry, rule: rule, followEpoch: candidate.followEpoch)
        }
        guard let reason else { return true }
        logger?.log("thread-watcher", "filtered", fields: [
            "threadId": .id(entry.channelId), "seq": .number(entry.seq), "reason": reason,
        ])
        return false
    }

    private func resolveAndEmitRepliesLocked(
        _ candidates: [PendingReplyCandidate],
        seedEntries: [DoorayChannelLogEntry] = [],
        parentChannels: Set<String> = []
    ) {
        guard !candidates.isEmpty || !seedEntries.isEmpty || !parentChannels.isEmpty else { return }
        let activeChannel = activeChannelIdProvider()
        if !candidates.isEmpty { observeLocalReadClockLocked() }
        let filtered = candidates.filter { shouldDeliverLocked($0, activeChannel: activeChannel, rule: nil) }
        var idsToResolve: Set<String> = []
        var channels = parentChannels
        func collectNameIds(for entry: DoorayChannelLogEntry, resolvedSender: String? = nil) {
            if resolvedSender == nil, let id = entry.unnamedSenderId { idsToResolve.insert(id) }
            channels.insert(entry.channelId)
        }
        for candidate in filtered { collectNameIds(for: candidate.entry, resolvedSender: candidate.resolvedSender) }
        for entry in seedEntries { collectNameIds(for: entry) }
        for id in channels {
            guard let thread = feedThreads[id], thread.parentTitle == nil, thread.resolvedParentName == nil,
                  let opponent = thread.parentOpponentId, DoorayDeepLinkResolver.isStrictAsciiDigits(opponent) else { continue }
            idsToResolve.insert(opponent)
        }

        let generation = self.generation
        let resolvingChannels = channels
        let finishEmission: @Sendable ([String: String]) -> Void = { [weak self] nameMap in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                guard let self, self.generation == generation, self.isRunning, !self.updateTenantLocked() else { return }
                self.updateResolvedParentNamesLocked(resolvingChannels, nameMap: nameMap)
                let mentionRule = self.settingsStore.load().mentionRule
                let seeded = seedEntries.compactMap { entry -> DoorayNotification? in
                    guard self.exclusionLocked(entry, rule: mentionRule) == nil else { return nil }
                    return self.makeNotification(for: entry, nameMap: nameMap, mentionRule: mentionRule)
                }
                self.recordRecentNotifications(seeded)
                self.emitResolvedRepliesLocked(filtered, nameMap: nameMap, mentionRule: mentionRule)
            }
        }
        if idsToResolve.isEmpty {
            finishEmission([:])
        } else {
            logsFetcher.resolveMemberNames(memberIds: idsToResolve, completion: finishEmission)
        }
    }

    private func updateResolvedParentNamesLocked(_ channels: Set<String>, nameMap: [String: String]) {
        guard !nameMap.isEmpty else { return }
        var confirmed: [ThreadIdentity] = []
        for id in channels.sorted() {
            guard var thread = feedThreads[id], thread.parentTitle == nil, thread.resolvedParentName == nil,
                  let opponent = thread.parentOpponentId, let name = Self.nonempty(nameMap[opponent]) else { continue }
            let previous = thread.identity
            thread.resolvedParentName = name
            feedThreads[id] = thread
            if thread.identity != previous { confirmed.append(thread.identity) }
        }
        emitThreadsConfirmed(confirmed)
    }

    private func emitResolvedRepliesLocked(
        _ candidates: [PendingReplyCandidate],
        nameMap: [String: String],
        mentionRule: MentionRule
    ) {
        let activeChannel = activeChannelIdProvider()
        if !candidates.isEmpty { observeLocalReadClockLocked() }
        let resolved = candidates.compactMap { candidate -> ResolvedReply? in
            let id = candidate.entry.channelId
            // The cursor has already consumed this reply. The log recovery limit does not
            // apply to accepted replies awaiting detail confirmation across threads.
            if retryDetails[id] != nil || isLowPowerMode || isDisplaySleeping {
                guard shouldDeliverLocked(candidate, activeChannel: activeChannel, rule: nil) else { return nil }
                var held = candidate
                held.resolvedSender = held.resolvedSender ?? candidate.entry.senderId.flatMap { nameMap[$0] }
                heldReplies.append(held)
                return nil
            }
            guard shouldDeliverLocked(candidate, activeChannel: activeChannel, rule: mentionRule),
                  let state = feedThreads[id]?.replyState,
                  let item = makeNotification(for: candidate.entry, nameMap: nameMap, mentionRule: mentionRule,
                                              resolvedSender: candidate.resolvedSender) else { return nil }
            return ResolvedReply(item: item, requiresMention: candidate.entry.isBotMessage,
                                 followEpoch: candidate.followEpoch, state: state)
        }
        let deliveries: [ResolvedReply]
        if recentOSNotifications.isEmpty {
            deliveries = resolved
        } else {
            let batch = resolved.map(\.item)
            deliveries = resolved.filter { reply in
                let item = reply.item
                let selection = item.deliverySelection(
                    in: recentOSNotifications, batch: batch, within: osNotificationSuppressionWindow, diagnose: logger != nil
                )
                guard let index = selection.index else {
                    if let reason = selection.reason {
                        correlationAnomalies.record(reason, source: "correlation", logger: logger)
                    }
                    return true
                }
                let osId = recentOSNotifications.remove(at: index).id
                logger?.log("thread-watcher", "matchedOS", fields: item.logFields)
                if let handler = stateLock.withLock({ _onDeliveryMatched }) {
                    // A match updates an existing OS receipt; Core applies its read/replay rules.
                    dispatchCallback(acceptingReply: { _, _ in reply.honorsFollowState ? item : nil }) { accepted in
                        handler(accepted, osId)
                    }
                }
                return false
            }
        }
        guard !deliveries.isEmpty else { return }
        let handler = stateLock.withLock { _onNotifications }
        dispatchCallback(acceptingReply: { watcher, session -> [DoorayNotification]? in
            let accepted = deliveries.compactMap { reply -> DoorayNotification? in
                guard reply.honorsFollowState else { return nil }
                if let seq = reply.item.channelSeq, seq <= reply.state.lastReadSeq { return nil }
                var item = reply.item
                if let identity = reply.state.identity {
                    item.thread = identity
                }
                if !item.hasDirectMemberMention {
                    item.queuedMentionClassification = .init(rule: mentionRule, requiresMention: reply.requiresMention)
                }
                return item
            }
            guard !accepted.isEmpty else { return nil }
            watcher.recordRecentNotificationsLocked(accepted, session: session)
            return accepted
        }) { [logger] accepted in
            if let logger {
                for item in accepted { logger.log("thread-watcher", "detected", fields: item.logFields) }
            }
            handler?(accepted)
        }
    }

    private func exclusionLocked(_ entry: DoorayChannelLogEntry, rule: MentionRule?, followEpoch: UInt64? = nil) -> LogValue? {
        guard let thread = feedThreads[entry.channelId] else { return "untracked" }
        if let viewer = thread.viewerId, let currentViewerId, viewer != currentViewerId { return "accountChanged" }
        let message = MessengerNotificationRule.Message(entry, viewerId: viewerId(for: thread))
        let suppression = MessengerNotificationRule.suppression(
            of: message,
            in: .thread(
                isFollowing: thread.isFollowing && (followEpoch == nil || followEpoch == thread.replyState.followEpoch),
                parentNotification: notificationContext?.roomNotification(
                    thread.parentChannelId, tenantHost: tenantHost, accountGeneration: accountGeneration
                ) ?? .unknown
            ),
            account: notificationContext?.account(tenantHost: tenantHost, accountGeneration: accountGeneration),
            now: entry.sentAt, calendar: calendar.calendar
        )
        if let suppression { return .code(suppression.rawValue) }
        if message.mentionsViewer { return nil }
        if entry.isBotMessage, let rule,
           !NotificationClassifier.containsMentionKeyword(in: entry.displayText, rule: rule),
           !NotificationClassifier.attachmentMentionsUser(entry.attachment, rule: rule) { return "bot" }
        return nil
    }

    private func viewerId(for thread: TrackedFeedThread) -> String? {
        guard let id = thread.viewerId ?? currentViewerId ?? memberIdProvider(), !id.isEmpty else { return nil }
        return id
    }

    private static func title(for identity: ThreadIdentity) -> String {
        "\(identity.parentRoom) | \(identity.topic)"
    }

    private func makeNotification(
        for entry: DoorayChannelLogEntry,
        nameMap: [String: String],
        mentionRule: MentionRule,
        resolvedSender: String? = nil
    ) -> DoorayNotification? {
        guard let thread = feedThreads[entry.channelId] else { return nil }
        let identity = thread.identity
        let sender = entry.senderName(resolving: [:]) ?? resolvedSender ?? entry.senderName(resolving: nameMap)
        let body = entry.displayText
        var notification = NotificationClassifier.makeNotification(
            recId: 0,
            title: Self.title(for: identity),
            subtitle: nil,
            body: body,
            deliveredDate: entry.sentAt,
            isTest: false,
            channelId: entry.channelId,
            attachment: entry.attachment,
            rule: mentionRule,
            explicitSender: sender,
            inferSenderFromBody: false,
            thread: identity,
            channelLogId: entry.channelLogId,
            channelSeq: entry.seq,
            originalBody: entry.rawText
        )
        if let viewerId = viewerId(for: thread), entry.mentionedMemberIds.contains(viewerId) {
            notification.hasDirectMemberMention = true
            notification.priority = .mention
        }
        notification.tenantHost = tenantHost
        notification.roomReadAccountGeneration = accountGeneration
        notification.tenantDiscriminator = tenantDiscriminator
        notification.isCaptionedPhoto = entry.isImageFile && body == entry.text
        return notification
    }

    private func startupHistoryEntriesLocked(
        _ snapshot: DoorayThreadChannelsSnapshot, cutoffs: [String: Date]
    ) -> [DoorayChannelLogEntry] {
        let mentionRule = settingsStore.load().mentionRule
        return snapshot.threads.prefix(10).compactMap { summary in
            guard let cutoff = cutoffs[summary.channelId], listedThreadIds.contains(summary.channelId) else { return nil }
            return summary.recentEntries.lazy.filter {
                $0.channelId == summary.channelId && $0.sentAt < cutoff
                    && self.exclusionLocked($0, rule: mentionRule) == nil
            }.max { $0.seq < $1.seq }
        }
    }

    private func recordRecentNotifications(_ newItems: [DoorayNotification]) {
        guard !newItems.isEmpty else { return }
        stateLock.withLock { recordRecentNotificationsLocked(newItems, session: sessionGeneration) }
    }

    private func recordRecentNotificationsLocked(_ newItems: [DoorayNotification], session: UInt64?) {
        if recentNotificationsSession != session {
            _recentNotifications.removeAll()
            recentNotificationsSession = session
        }
        for var item in newItems {
            item.queuedMentionClassification = nil
            _recentNotifications.removeAll { $0.matchesDelivery(of: item, within: osNotificationSuppressionWindow) }
            _recentNotifications.append(item)
        }
        _recentNotifications.sort { lhs, rhs in
            if lhs.deliveredDate != rhs.deliveredDate {
                return lhs.deliveredDate > rhs.deliveredDate
            }
            return lhs.title < rhs.title
        }
        if _recentNotifications.count > maxRecentNotifications {
            _recentNotifications = Array(_recentNotifications.prefix(maxRecentNotifications))
        }
    }

    private func dispatchCallback(_ work: @escaping @Sendable () -> Void) {
        dispatchCallback { _, _, _ in work() }
    }

    private func dispatchCallback<Accepted: Sendable>(
        acceptingReply accept: @escaping @Sendable (DoorayThreadReplyWatcher, UInt64?) -> Accepted?,
        _ work: @escaping @Sendable (Accepted) -> Void
    ) {
        dispatchCallback { watcher, generation, session in
            // Give recall and the notification callback the same acceptance decision.
            let accepted = watcher.stateLock.withLock { () -> Accepted? in
                guard watcher.generation == generation else { return nil }
                return accept(watcher, session)
            }
            if let accepted { work(accepted) }
        }
    }

    private func dispatchCallback(_ work: @escaping @Sendable (DoorayThreadReplyWatcher, UInt64, UInt64?) -> Void) {
        let generation = self.generation
        let session = sessionGeneration
        let account = accountGeneration
        let host = tenantHost
        let deliver: @Sendable (DoorayThreadReplyWatcher) -> Void = { watcher in
            guard watcher.stateLock.withLock({ watcher.generation == generation }),
                  watcher.apiHostProvider?()?.lowercased() == host, watcher.accountGenerationProvider?() == account,
                  watcher.sessionObserver?.authenticatedSessionGeneration == session else { return }
            work(watcher, generation, session)
        }
        if let callbackQueue {
            callbackQueue.async { [weak self] in
                if let self { deliver(self) }
            }
        } else {
            deliver(self)
        }
    }

    private func emitThreadRead(
        channelId: String, through seq: Int64, knownTitles: Set<String>, unsequencedThrough cutoff: Date, readClockGeneration: UInt64
    ) {
        let (fullRead, sequenceRead) = stateLock.withLock { (_onThreadRead, _onThreadReadThrough) }
        guard fullRead != nil || sequenceRead != nil else { return }
        let host = tenantHost
        let account = accountGeneration
        dispatchCallback { [readClock] in
            if readClock.sample().generation == readClockGeneration {
                fullRead?(channelId, seq, knownTitles, cutoff, host, account)
            } else {
                sequenceRead?(channelId, seq, host, account)
            }
        }
    }

    private func emitRoomSyncSignal(_ signal: RoomSyncSignal) {
        stateLock.withLock { _onRoomSyncSignal }?(signal, tenantHost, currentViewerId)
    }

    private func emitThreadReadThrough(channelId: String, through seq: Int64, requiresDemand: Bool) {
        let (handler, demand) = stateLock.withLock { (_onThreadReadThrough, _needsInitialThreadRead) }
        guard let handler, !requiresDemand || demand != nil else { return }
        let host = tenantHost
        let account = accountGeneration
        dispatchCallback { watcher, _, _ in
            guard !requiresDemand || demand?(channelId, seq, host, account) == true else { return }
            watcher.logDetailRead(channelId: channelId, through: seq, complete: false)
            handler(channelId, seq, host, account)
        }
    }

    private func logDetailRead(channelId: String, through seq: Int64, complete: Bool) {
        logger?.log("thread-watcher", "read", fields: [
            "threadId": .id(channelId), "readSeq": .number(seq), "source": "detail", "complete": .bool(complete),
        ])
    }

    private func emitThreadsConfirmed(_ threads: [ThreadIdentity]) {
        guard !threads.isEmpty else { return }
        let handler = stateLock.withLock {
            for thread in threads {
                feedThreads[thread.channelId]?.replyState.identity = thread
            }
            for index in _recentNotifications.indices {
                if let thread = threads.first(where: { $0.channelId == _recentNotifications[index].channelId }) {
                    _recentNotifications[index].thread = thread
                }
            }
            return _onThreadsConfirmed
        }
        if let handler {
            let host = tenantHost
            let account = accountGeneration
            dispatchCallback { handler(threads, host, account) }
        }
    }

}
