import DoorayBoardCore
import Foundation

public final class DoorayThreadReplyWatcher: @unchecked Sendable, ThreadReplyWatcherPort {
    private struct TrackedThread {
        let channelId: String
        var parentTitle: String?
        var threadTitle: String?
        var verifiedAsThread: Bool
        var visitedViaOverview: Bool
        var lastSeenSeq: Int64?
        var lastActivityAt: Date
        var lastPolledAt: Date
        var inFlight: Bool
    }

    private struct TrackedFeedThread {
        let channelId: String
        var parentTitle: String?
        var parentOpponentId: String?
        var resolvedParentName: String?
        var threadTitle: String?
        var rootMessageText: String?
        var lastSeenSeq: Int64
        var lastReadSeq: Int64
        var lastEmittedSeq: Int64?
        var wasUnread: Bool
        var lastActivityAt: Date
    }

    private struct PendingReplyCandidate: Sendable {
        let channelId: String
        let entry: DoorayChannelLogEntry
        let parentTitle: String?
        let parentOpponentId: String?
        let resolvedParentName: String?
        let rawThreadTitle: String?
        let rootMessageText: String?
    }

    private struct RecentOSNotification {
        let channelId: String?
        let title: String
        let cleanBody: String
        let deliveredDate: Date
    }

    private let logsFetcher: any ChannelLogsFetching
    private let settingsStore: any SettingsStorePort
    private let memberIdProvider: @Sendable () -> String?
    private let activeChannelIdProvider: @Sendable () -> String?
    private let clock: any ClockPort
    private let calendar: any CalendarPort
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?
    private let unreadCheckDelay: TimeInterval
    private let minPollCooldown: TimeInterval
    private let safetyPollInterval: TimeInterval
    private let threadTTL: TimeInterval
    private let maxTrackedThreads: Int
    private let osNotificationSuppressionWindow: TimeInterval

    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.thread-reply", qos: .utility)
    private let watchQueueKey = DispatchSpecificKey<Bool>()
    private let stateLock = NSLock()
    private var _onNotifications: (@Sendable ([DoorayNotification]) -> Void)?
    private var _onThreadRead: (@Sendable (_ channelId: String, _ knownTitles: Set<String>) -> Void)?
    private var _recentNotifications: [DoorayNotification] = []
    private let maxRecentNotifications = 20

    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var safetyTimerToken: (any SchedulerToken)?
    private var unreadCheckToken: (any SchedulerToken)?
    private var overviewReadCheckToken: (any SchedulerToken)?
    private var watcherStartedAt: Date?
    private var feedBaselined = false
    private var feedInFlight = false
    private var lastFeedPollAt: Date = .distantPast
    private var lastFeedFailureAt: Date = .distantPast
    private var feedThreads: [String: TrackedFeedThread] = [:]
    private var pendingUnreadObservedAt: Date?
    private var pendingUnreadDelta = 0
    private var osDeliveredDuringUnreadWindow = 0
    private var lastPollAt: Date = .distantPast
    private var trackedThreads: [String: TrackedThread] = [:]
    private var lastReadAtByChannel: [String: Date] = [:]
    private var recentOSNotifications: [RecentOSNotification] = []

    public var recentNotifications: [DoorayNotification] {
        stateLock.withLock { _recentNotifications }
    }

    public var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? {
        get {
            stateLock.withLock { _onNotifications }
        }
        set {
            stateLock.withLock { _onNotifications = newValue }
        }
    }

    public var onThreadRead: (@Sendable (_ channelId: String, _ knownTitles: Set<String>) -> Void)? {
        get {
            stateLock.withLock { _onThreadRead }
        }
        set {
            stateLock.withLock { _onThreadRead = newValue }
        }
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
        calendar: any CalendarPort = SystemCalendar(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        unreadCheckDelay: TimeInterval = 8.0,
        minPollCooldown: TimeInterval = 10.0,
        safetyPollInterval: TimeInterval = 60.0,
        threadTTL: TimeInterval = 4 * 3600,
        maxTrackedThreads: Int = 6,
        osNotificationSuppressionWindow: TimeInterval = 25.0,
        initialLowPowerMode: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled
    ) {
        self.logsFetcher = logsFetcher
        self.settingsStore = settingsStore
        self.memberIdProvider = memberIdProvider
        self.activeChannelIdProvider = activeChannelIdProvider
        self.clock = clock
        self.calendar = calendar
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.unreadCheckDelay = unreadCheckDelay
        self.minPollCooldown = minPollCooldown
        self.safetyPollInterval = safetyPollInterval
        self.threadTTL = threadTTL
        self.maxTrackedThreads = maxTrackedThreads
        self.osNotificationSuppressionWindow = osNotificationSuppressionWindow
        self.isLowPowerMode = initialLowPowerMode
        self.watchQueue.setSpecific(key: watchQueueKey, value: true)
        self.scheduler = scheduler ?? DispatchScheduler(queue: watchQueue)
    }

    deinit {
        stopLocked()
    }

    public func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            if self.watcherStartedAt == nil {
                self.watcherStartedAt = self.clock.now()
            }
            self.scheduleSafetyTimerLocked()
            self.pollThreadFeedLocked(respectCooldown: false, isBaseline: !self.feedBaselined)
        }
    }

    public func stop() {
        watchQueue.sync {
            self.stopLocked()
        }
    }

    private func stopLocked() {
        isRunning = false
        safetyTimerToken?.cancel()
        safetyTimerToken = nil
        unreadCheckToken?.cancel()
        unreadCheckToken = nil
        overviewReadCheckToken?.cancel()
        overviewReadCheckToken = nil
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isDisplaySleeping != sleeping else { return }
            self.isDisplaySleeping = sleeping
            guard self.isRunning else { return }
            self.scheduleSafetyTimerLocked()
            if !sleeping {
                self.pollTrackedThreadsLocked(respectCooldown: true)
            }
        }
    }

    public func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
            self.scheduleSafetyTimerLocked()
            if !enabled && !self.feedBaselined && !self.isDisplaySleeping {
                self.pollThreadFeedLocked(respectCooldown: false, isBaseline: true)
            }
        }
    }

    public func seedRecentTransitions(_ transitions: [ChannelTransitionRecord], activeChannelId: String?) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            for transition in transitions {
                self.applyTransitionLocked(transition, activeChannelId: activeChannelId)
            }
            self.scheduleSafetyTimerLocked()
            for cid in Array(self.trackedThreads.keys) where cid != activeChannelId {
                self.baselineThreadLocked(for: cid)
            }
        }
    }

    public func recordChannelTransition(_ transition: ChannelTransitionRecord, activeChannelId: String?) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            let cidToBaseline = self.applyTransitionLocked(transition, activeChannelId: activeChannelId)
            self.scheduleSafetyTimerLocked()
            for cid in cidToBaseline {
                self.baselineThreadLocked(for: cid)
            }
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
            self.pendingUnreadDelta += max(1, delta)
            guard self.unreadCheckToken == nil else { return }
            let now = self.clock.now()
            self.pendingUnreadObservedAt = now
            self.osDeliveredDuringUnreadWindow = 0
            let lastPoll = self.feedThreads.isEmpty ? self.lastPollAt : max(self.lastPollAt, self.lastFeedPollAt)
            let elapsed = now.timeIntervalSince(lastPoll)
            let cooldownRemaining = (lastPoll == .distantPast) ? 0 : max(0, self.minPollCooldown - elapsed)
            let delay = max(self.unreadCheckDelay, cooldownRemaining)
            self.unreadCheckToken = self.scheduler.scheduleOnce(after: delay) { [weak self] in
                guard let self else { return }
                self.runOnWatchQueue { [weak self] in
                    guard let self else { return }
                    self.unreadCheckToken = nil
                    let coveredByOS = self.osDeliveredDuringUnreadWindow >= max(1, self.pendingUnreadDelta)
                    self.pendingUnreadObservedAt = nil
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
            guard let self,
                  self.isRunning,
                  !self.isDisplaySleeping else { return }
            self.overviewReadCheckToken?.cancel()
            self.overviewReadCheckToken = self.scheduler.scheduleOnce(after: 1.5) { [weak self] in
                guard let self else { return }
                self.runOnWatchQueue { [weak self] in
                    guard let self else { return }
                    self.overviewReadCheckToken = nil
                    self.pollThreadFeedLocked(respectCooldown: false, isBaseline: !self.feedBaselined, readSyncOnly: self.isLowPowerMode)
                }
            }
        }
    }

    public func recordOSNotificationDelivered(channelId: String?, title: String, cleanBody: String, deliveredDate: Date) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            let trimmedBody = cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
            if self.unreadCheckToken != nil,
               !trimmedBody.isEmpty,
               let pendingAt = self.pendingUnreadObservedAt,
               deliveredDate >= pendingAt.addingTimeInterval(-1.0) {
                self.osDeliveredDuringUnreadWindow += 1
            }
            guard !trimmedBody.isEmpty else { return }
            let now = self.clock.now()
            self.recentOSNotifications.append(
                RecentOSNotification(
                    channelId: channelId,
                    title: title,
                    cleanBody: trimmedBody,
                    deliveredDate: deliveredDate
                )
            )
            let cutoff = now.addingTimeInterval(-120.0)
            self.recentOSNotifications = self.recentOSNotifications.filter { $0.deliveredDate >= cutoff }
            if self.recentOSNotifications.count > 60 {
                self.recentOSNotifications.removeFirst(self.recentOSNotifications.count - 60)
            }
        }
    }

    public func recordChannelRead(channelId: String) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            let now = self.clock.now()
            self.lastReadAtByChannel[channelId] = now
            if var feed = self.feedThreads[channelId] {
                feed.lastReadSeq = max(feed.lastReadSeq, feed.lastSeenSeq)
                feed.wasUnread = false
                feed.lastEmittedSeq = nil
                self.feedThreads[channelId] = feed
            }
            if self.lastReadAtByChannel.count > 200 {
                let staleCutoff = now.addingTimeInterval(-43_200)
                self.lastReadAtByChannel = self.lastReadAtByChannel.filter { $0.value >= staleCutoff }
            }
        }
    }

    public func recordAllRead() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            let now = self.clock.now()
            for (cid, var feed) in self.feedThreads {
                feed.lastReadSeq = max(feed.lastReadSeq, feed.lastSeenSeq)
                feed.wasUnread = false
                feed.lastEmittedSeq = nil
                self.feedThreads[cid] = feed
                self.lastReadAtByChannel[cid] = now
            }
            for cid in self.trackedThreads.keys {
                self.lastReadAtByChannel[cid] = now
            }
        }
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.recentOSNotifications.removeAll()
            self.pruneThreadsLocked(now: self.clock.now())
            if critical {
                let cutoff = self.clock.now().addingTimeInterval(-3600)
                self.lastReadAtByChannel = self.lastReadAtByChannel.filter { $0.value >= cutoff }
                self.stateLock.withLock {
                    if self._recentNotifications.count > 5 {
                        self._recentNotifications = Array(self._recentNotifications.prefix(5))
                    }
                }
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
        safetyTimerToken?.cancel()
        safetyTimerToken = nil
        guard isRunning,
              (!trackedThreads.isEmpty || !feedThreads.isEmpty),
              !isDisplaySleeping,
              !isLowPowerMode,
              safetyPollInterval > 0 else {
            return
        }
        safetyTimerToken = scheduler.scheduleRepeating(interval: safetyPollInterval) { [weak self] in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                self?.pollTrackedThreadsLocked(respectCooldown: true)
            }
        }
    }

    @discardableResult
    private func applyTransitionLocked(_ transition: ChannelTransitionRecord, activeChannelId: String?) -> [String] {
        let now = clock.now()
        var baselineTargets: Set<String> = []
        let overviewId = AppConstants.doorayThreadsOverviewChannelId

        if let fromId = transition.fromChannelId,
           DoorayDeepLinkResolver.isStrictAsciiDigits(fromId),
           fromId != overviewId {
            if var existing = trackedThreads[fromId] {
                existing.lastActivityAt = now
                trackedThreads[fromId] = existing
                baselineTargets.insert(fromId)
            } else if transition.toChannelId == overviewId {
                let isKnownThreadTitle = transition.fromTitle?.contains(" | ") == true
                if transition.fromTitle == nil || isKnownThreadTitle {
                    let parentTitle = transition.fromTitle.flatMap { ChannelTitleMatcher.parentRoomTitle(fromThreadTitle: $0) }
                    trackedThreads[fromId] = TrackedThread(
                        channelId: fromId,
                        parentTitle: parentTitle,
                        threadTitle: isKnownThreadTitle ? transition.fromTitle : nil,
                        verifiedAsThread: isKnownThreadTitle,
                        visitedViaOverview: true,
                        lastSeenSeq: feedThreads[fromId]?.lastSeenSeq,
                        lastActivityAt: now,
                        lastPolledAt: .distantPast,
                        inFlight: false
                    )
                    baselineTargets.insert(fromId)
                }
            }
        }

        let toId = transition.toChannelId
        if DoorayDeepLinkResolver.isStrictAsciiDigits(toId), toId != overviewId {
            if let knownThreadTitle = transition.toKnownTitles.first(where: { $0.contains(" | ") }) {
                var existing = trackedThreads[toId] ?? TrackedThread(
                    channelId: toId,
                    parentTitle: ChannelTitleMatcher.parentRoomTitle(fromThreadTitle: knownThreadTitle),
                    threadTitle: knownThreadTitle,
                    verifiedAsThread: true,
                    visitedViaOverview: false,
                    lastSeenSeq: feedThreads[toId]?.lastSeenSeq,
                    lastActivityAt: now,
                    lastPolledAt: .distantPast,
                    inFlight: false
                )
                existing.verifiedAsThread = true
                existing.threadTitle = knownThreadTitle
                if existing.parentTitle == nil {
                    existing.parentTitle = ChannelTitleMatcher.parentRoomTitle(fromThreadTitle: knownThreadTitle)
                }
                existing.lastActivityAt = now
                trackedThreads[toId] = existing
                baselineTargets.insert(toId)
            } else if !transition.toKnownTitles.isEmpty {
                // Regular non-thread room or DM; stop tracking if it had been added speculatively.
                trackedThreads.removeValue(forKey: toId)
                baselineTargets.remove(toId)
            } else {
                let viaOverview = (transition.fromChannelId == overviewId)
                let parentCandidate = (transition.fromTitle != nil && transition.fromTitle?.contains(" | ") == false && !viaOverview)
                    ? transition.fromTitle
                    : nil
                var existing = trackedThreads[toId] ?? TrackedThread(
                    channelId: toId,
                    parentTitle: parentCandidate,
                    threadTitle: nil,
                    verifiedAsThread: feedThreads[toId] != nil,
                    visitedViaOverview: viaOverview,
                    lastSeenSeq: feedThreads[toId]?.lastSeenSeq,
                    lastActivityAt: now,
                    lastPolledAt: .distantPast,
                    inFlight: false
                )
                if existing.parentTitle == nil, let parentCandidate {
                    existing.parentTitle = parentCandidate
                }
                if viaOverview {
                    existing.visitedViaOverview = true
                }
                existing.lastActivityAt = now
                trackedThreads[toId] = existing
                baselineTargets.insert(toId)
            }
        }

        pruneThreadsLocked(now: now, keepActiveId: activeChannelId)
        return Array(baselineTargets).filter { trackedThreads[$0] != nil }
    }

    private func pruneThreadsLocked(now: Date, keepActiveId: String? = nil) {
        let ttlCutoff = now.addingTimeInterval(-threadTTL)
        trackedThreads = trackedThreads.filter { cid, thread in
            cid == keepActiveId || thread.lastActivityAt >= ttlCutoff
        }
        guard trackedThreads.count > maxTrackedThreads else { return }
        let sortedOldestFirst = trackedThreads.values.sorted { lhs, rhs in
            if lhs.channelId == keepActiveId { return false }
            if rhs.channelId == keepActiveId { return true }
            if lhs.lastActivityAt != rhs.lastActivityAt {
                return lhs.lastActivityAt < rhs.lastActivityAt
            }
            return lhs.channelId < rhs.channelId
        }
        let excess = trackedThreads.count - maxTrackedThreads
        for victim in sortedOldestFirst.prefix(excess) {
            trackedThreads.removeValue(forKey: victim.channelId)
        }
    }

    private func baselineThreadLocked(for channelId: String) {
        guard var thread = trackedThreads[channelId], !thread.inFlight else { return }
        if let feed = feedThreads[channelId] {
            thread.verifiedAsThread = true
            thread.lastSeenSeq = max(thread.lastSeenSeq ?? 0, feed.lastSeenSeq)
            if thread.threadTitle == nil {
                thread.threadTitle = feed.threadTitle
            }
            if thread.parentTitle == nil {
                thread.parentTitle = feed.parentTitle ?? feed.resolvedParentName
            }
            trackedThreads[channelId] = thread
            return
        }
        thread.inFlight = true
        trackedThreads[channelId] = thread

        logsFetcher.fetchRecentChannelLogs(channelId: channelId, limit: 10, bypassLogCache: true) { [weak self] page in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                guard let self else { return }
                guard var current = self.trackedThreads[channelId] else { return }
                current.inFlight = false
                self.trackedThreads[channelId] = current
                guard let page else { return }
                self.applyBaselinePageLocked(page, to: channelId)
            }
        }
    }

    private func applyBaselinePageLocked(_ page: DoorayChannelLogsPage, to channelId: String) {
        guard var thread = trackedThreads[channelId] else { return }
        let entries = page.entries
        guard !entries.isEmpty else { return }

        if !thread.verifiedAsThread {
            if !verifyCandidateIsThread(thread: thread, page: page) {
                trackedThreads.removeValue(forKey: channelId)
                scheduleSafetyTimerLocked()
                return
            }
            thread.verifiedAsThread = true
        }

        let maxSeq = entries.map(\.seq).max() ?? 0
        thread.lastSeenSeq = max(thread.lastSeenSeq ?? 0, maxSeq)
        if thread.threadTitle == nil {
            thread.threadTitle = deriveThreadTitle(from: page, parentTitle: thread.parentTitle)
        }
        trackedThreads[channelId] = thread
    }

    private func verifyCandidateIsThread(thread: TrackedThread, page: DoorayChannelLogsPage) -> Bool {
        let entries = page.entries
        guard !entries.allSatisfy(\.isBotMessage) else { return false }
        let maxSeq = entries.map(\.seq).max() ?? 0
        if !thread.visitedViaOverview && page.hasPrev && maxSeq > 200 {
            return false
        }
        if let myId = memberIdProvider(), !myId.isEmpty,
           !thread.visitedViaOverview,
           !entries.contains(where: { $0.senderId == myId }) {
            return false
        }
        return true
    }

    private func deriveThreadTitle(from page: DoorayChannelLogsPage, parentTitle: String?) -> String? {
        let rootEntry = page.entries.first(where: { $0.seq == 1 })
            ?? (!page.hasPrev ? page.entries.min(by: { $0.seq < $1.seq }) : nil)
        let rawRootText = rootEntry?.displayText ?? ""
        return Self.buildThreadTitle(parentTitle: parentTitle, rawThreadTitle: nil, rootMessageText: rawRootText)
    }

    private static func buildThreadTitle(
        parentTitle: String?,
        rawThreadTitle: String?,
        rootMessageText: String?
    ) -> String {
        let topicSource: String
        if let rawThreadTitle, !rawThreadTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            topicSource = rawThreadTitle
        } else {
            topicSource = rootMessageText ?? ""
        }
        let collapsed = topicSource
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let snippet: String
        if collapsed.count > ChannelTitleMatcher.threadFeedTopicSnippetLength {
            snippet = collapsed.prefix(ChannelTitleMatcher.threadFeedTopicSnippetLength)
                .trimmingCharacters(in: .whitespaces) + ChannelTitleMatcher.threadFeedTruncationMarker
        } else {
            snippet = collapsed
        }

        if let parentTitle, !parentTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmedParent = parentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return snippet.isEmpty ? "\(trimmedParent) | 글타래" : "\(trimmedParent) | \(snippet)"
        }
        return snippet.isEmpty ? "글타래 | 새 답글" : "글타래 | \(snippet)"
    }

    private func pollThreadFeedLocked(respectCooldown: Bool, isBaseline: Bool, readSyncOnly: Bool = false) {
        guard isRunning, !feedInFlight, !isDisplaySleeping else { return }
        if !readSyncOnly && isLowPowerMode { return }
        let now = clock.now()
        if !isBaseline && !readSyncOnly {
            let settings = settingsStore.load()
            guard !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) else { return }
            if respectCooldown && now.timeIntervalSince(lastFeedPollAt) < minPollCooldown {
                return
            }
        }
        feedInFlight = true
        if !isBaseline && !readSyncOnly {
            lastFeedPollAt = now
        }
        logsFetcher.fetchThreadChannels { [weak self] snapshot in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                guard let self else { return }
                self.feedInFlight = false
                self.handleThreadChannelsSnapshotLocked(snapshot, isBaseline: isBaseline, readSyncOnly: readSyncOnly)
            }
        }
    }

    private func handleThreadChannelsSnapshotLocked(_ snapshot: DoorayThreadChannelsSnapshot?, isBaseline: Bool, readSyncOnly: Bool = false) {
        guard isRunning else { return }
        let now = clock.now()
        guard let snapshot else {
            lastFeedFailureAt = now
            return
        }
        lastFeedFailureAt = .distantPast

        if isBaseline || !feedBaselined {
            for summary in snapshot.threads {
                let derivedTitle = Self.buildThreadTitle(
                    parentTitle: summary.parentChannelTitle,
                    rawThreadTitle: summary.title,
                    rootMessageText: summary.rootMessageText
                )
                let initialSeq = max(summary.seq, summary.readSeq)
                feedThreads[summary.channelId] = TrackedFeedThread(
                    channelId: summary.channelId,
                    parentTitle: summary.parentChannelTitle,
                    parentOpponentId: summary.parentChannelOpponentId,
                    resolvedParentName: nil,
                    threadTitle: derivedTitle,
                    rootMessageText: summary.rootMessageText,
                    lastSeenSeq: initialSeq,
                    lastReadSeq: summary.readSeq,
                    lastEmittedSeq: nil,
                    wasUnread: summary.seq > summary.readSeq,
                    lastActivityAt: summary.updatedAt
                )
                if var tracked = trackedThreads[summary.channelId] {
                    tracked.verifiedAsThread = true
                    tracked.lastSeenSeq = max(tracked.lastSeenSeq ?? 0, initialSeq)
                    if tracked.threadTitle == nil {
                        tracked.threadTitle = derivedTitle
                    }
                    trackedThreads[summary.channelId] = tracked
                }
            }
            feedBaselined = true
            logger?.log("[thread-watcher] baselined \(snapshot.threads.count) thread(s) from thread-channels feed")
            seedRecentHistoryFromBaselineLocked(snapshot)
            scheduleSafetyTimerLocked()
            return
        }

        let activeChannel = activeChannelIdProvider()
        let startupCutoff = (watcherStartedAt ?? now).addingTimeInterval(-15.0)
        var seenInFeed: Set<String> = []
        var readEvents: [(channelId: String, knownTitles: Set<String>)] = []
        var directReplies: [PendingReplyCandidate] = []
        var backfillTargets: [(channelId: String, prevSeq: Int64, minReadSeq: Int64, rawThreadTitle: String?, minSentAt: Date?, thread: TrackedFeedThread)] = []

        for summary in snapshot.threads {
            seenInFeed.insert(summary.channelId)
            if var existing = feedThreads[summary.channelId] {
                if let parentTitle = summary.parentChannelTitle, !parentTitle.isEmpty {
                    existing.parentTitle = parentTitle
                }
                if let oppId = summary.parentChannelOpponentId, !oppId.isEmpty {
                    existing.parentOpponentId = oppId
                }
                if let rootText = summary.rootMessageText, !rootText.isEmpty {
                    existing.rootMessageText = rootText
                }
                let updatedTitle = Self.buildThreadTitle(
                    parentTitle: existing.parentTitle ?? existing.resolvedParentName,
                    rawThreadTitle: summary.title,
                    rootMessageText: existing.rootMessageText
                )
                if !updatedTitle.isEmpty {
                    existing.threadTitle = updatedTitle
                }

                // Remote or overview read-sync detection (even if seq arrived via usernoted and wasn't emitted by us)
                let targetReadSeq = max(existing.lastEmittedSeq ?? 0, existing.lastSeenSeq)
                let readCaughtUp = (targetReadSeq > 0 && summary.readSeq >= targetReadSeq)
                    || (summary.seq > 0 && summary.readSeq >= summary.seq && summary.unreadCount == 0 && summary.readSeq > existing.lastReadSeq)
                if (existing.wasUnread || existing.lastEmittedSeq != nil || (summary.readSeq > existing.lastReadSeq && summary.unreadCount == 0)), readCaughtUp {
                    var titles: Set<String> = []
                    if let t = existing.threadTitle, !t.isEmpty {
                        titles.insert(t)
                    }
                    readEvents.append((channelId: summary.channelId, knownTitles: titles))
                    existing.wasUnread = false
                    existing.lastEmittedSeq = nil
                    lastReadAtByChannel[summary.channelId] = now
                }

                // New replies arrived since previous feed poll (never emit already-read messages)
                let prevSeen = existing.lastSeenSeq
                if summary.seq > prevSeen {
                    existing.lastSeenSeq = max(prevSeen, summary.seq)
                    existing.lastActivityAt = max(existing.lastActivityAt, summary.updatedAt)
                    existing.wasUnread = summary.seq > summary.readSeq

                    if !readSyncOnly && summary.seq > summary.readSeq {
                        let minSeq = max(prevSeen, summary.readSeq)
                        let newEntries = summary.recentEntries
                            .filter { $0.seq > minSeq && $0.seq > summary.readSeq }
                            .sorted { $0.seq < $1.seq }
                        let expectedCount = summary.seq - prevSeen
                        let hasCompleteWindow = !summary.recentEntries.isEmpty && (
                            (summary.recentEntries.map(\.seq).min() ?? 0) <= prevSeen + 1
                                || Int64(summary.recentEntries.count) >= expectedCount
                        )
                        if hasCompleteWindow {
                            for entry in newEntries {
                                directReplies.append(
                                    PendingReplyCandidate(
                                        channelId: summary.channelId,
                                        entry: entry,
                                        parentTitle: existing.parentTitle,
                                        parentOpponentId: existing.parentOpponentId,
                                        resolvedParentName: existing.resolvedParentName,
                                        rawThreadTitle: summary.title,
                                        rootMessageText: existing.rootMessageText
                                    )
                                )
                            }
                        } else if backfillTargets.count < 5 {
                            backfillTargets.append((
                                channelId: summary.channelId,
                                prevSeq: minSeq,
                                minReadSeq: summary.readSeq,
                                rawThreadTitle: summary.title,
                                minSentAt: nil,
                                thread: existing
                            ))
                        }
                    }
                } else if summary.seq <= summary.readSeq {
                    existing.wasUnread = false
                }

                existing.lastReadSeq = max(existing.lastReadSeq, summary.readSeq)
                feedThreads[summary.channelId] = existing
            } else {
                // Brand-new thread created or joined after baseline
                let derivedTitle = Self.buildThreadTitle(
                    parentTitle: summary.parentChannelTitle,
                    rawThreadTitle: summary.title,
                    rootMessageText: summary.rootMessageText
                )
                let newThread = TrackedFeedThread(
                    channelId: summary.channelId,
                    parentTitle: summary.parentChannelTitle,
                    parentOpponentId: summary.parentChannelOpponentId,
                    resolvedParentName: nil,
                    threadTitle: derivedTitle,
                    rootMessageText: summary.rootMessageText,
                    lastSeenSeq: max(summary.seq, summary.readSeq),
                    lastReadSeq: summary.readSeq,
                    lastEmittedSeq: nil,
                    wasUnread: summary.seq > summary.readSeq,
                    lastActivityAt: summary.updatedAt
                )
                feedThreads[summary.channelId] = newThread

                if !readSyncOnly {
                    let eligibleEntries = summary.recentEntries
                        .filter { $0.seq > summary.readSeq && $0.sentAt >= startupCutoff }
                        .sorted { $0.seq < $1.seq }
                    if !eligibleEntries.isEmpty {
                        for entry in eligibleEntries {
                            directReplies.append(
                                PendingReplyCandidate(
                                    channelId: summary.channelId,
                                    entry: entry,
                                    parentTitle: newThread.parentTitle,
                                    parentOpponentId: newThread.parentOpponentId,
                                    resolvedParentName: nil,
                                    rawThreadTitle: summary.title,
                                    rootMessageText: newThread.rootMessageText
                                )
                            )
                        }
                    } else if summary.seq > summary.readSeq && summary.updatedAt >= startupCutoff && backfillTargets.count < 5 {
                        backfillTargets.append((
                            channelId: summary.channelId,
                            prevSeq: summary.readSeq,
                            minReadSeq: summary.readSeq,
                            rawThreadTitle: summary.title,
                            minSentAt: startupCutoff,
                            thread: newThread
                        ))
                    }
                }
            }

            if var tracked = trackedThreads[summary.channelId], let synced = feedThreads[summary.channelId] {
                tracked.verifiedAsThread = true
                tracked.lastSeenSeq = max(tracked.lastSeenSeq ?? 0, synced.lastSeenSeq)
                tracked.lastPolledAt = now
                if tracked.threadTitle == nil {
                    tracked.threadTitle = synced.threadTitle
                }
                trackedThreads[summary.channelId] = tracked
            }
        }

        let ttlCutoff = now.addingTimeInterval(-threadTTL)
        feedThreads = feedThreads.filter { cid, thread in
            seenInFeed.contains(cid) || cid == activeChannel || thread.lastActivityAt >= ttlCutoff
        }

        for readEvt in readEvents {
            emitThreadRead(channelId: readEvt.channelId, knownTitles: readEvt.knownTitles)
        }

        if !directReplies.isEmpty {
            resolveAndEmitRepliesLocked(directReplies)
        }

        for target in backfillTargets {
            logsFetcher.fetchRecentChannelLogs(channelId: target.channelId, limit: 10, bypassLogCache: true) { [weak self] page in
                guard let self, let page else { return }
                self.runOnWatchQueue { [weak self] in
                    guard let self else { return }
                    let newEntries = page.entries
                        .filter { entry in
                            guard entry.seq > target.prevSeq, entry.seq > target.minReadSeq else { return false }
                            if let minSentAt = target.minSentAt {
                                return entry.sentAt >= minSentAt
                            }
                            return true
                        }
                        .sorted { $0.seq < $1.seq }
                    guard !newEntries.isEmpty else { return }
                    let current = self.feedThreads[target.channelId] ?? target.thread
                    let candidates = newEntries.map { entry in
                        PendingReplyCandidate(
                            channelId: target.channelId,
                            entry: entry,
                            parentTitle: current.parentTitle,
                            parentOpponentId: current.parentOpponentId,
                            resolvedParentName: current.resolvedParentName,
                            rawThreadTitle: target.rawThreadTitle,
                            rootMessageText: current.rootMessageText
                        )
                    }
                    self.resolveAndEmitRepliesLocked(candidates)
                }
            }
        }

        scheduleSafetyTimerLocked()
    }

    private func pollTrackedThreadsLocked(respectCooldown: Bool, forceAllActive: Bool = false) {
        guard isRunning, !isDisplaySleeping, !isLowPowerMode else { return }
        let now = clock.now()
        pruneThreadsLocked(now: now, keepActiveId: activeChannelIdProvider())
        let shouldRetryFeedBaseline = !feedBaselined
            && (lastFeedFailureAt == .distantPast || now.timeIntervalSince(lastFeedFailureAt) >= 60.0)
        if trackedThreads.isEmpty && !feedBaselined && !shouldRetryFeedBaseline {
            scheduleSafetyTimerLocked()
            return
        }
        let settings = settingsStore.load()
        guard !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) else { return }

        if feedBaselined || !feedThreads.isEmpty || shouldRetryFeedBaseline {
            pollThreadFeedLocked(respectCooldown: respectCooldown, isBaseline: !feedBaselined)
        }

        if respectCooldown && now.timeIntervalSince(lastPollAt) < minPollCooldown {
            return
        }

        let activeChannel = activeChannelIdProvider()
        let eligibleIds = trackedThreads.values
            .filter { thread in
                // Threads already present in the authoritative feed are polled via fetchThreadChannels.
                if feedThreads[thread.channelId] != nil {
                    return false
                }
                guard !thread.inFlight, thread.channelId != activeChannel else { return false }
                guard !forceAllActive else { return true }
                // Tiered background safety cadence to avoid waking older quiet threads every 60s
                let idleAge = max(0, now.timeIntervalSince(thread.lastActivityAt))
                let requiredGap: TimeInterval
                if idleAge < 900 {
                    requiredGap = 0
                } else if idleAge < 3600 {
                    requiredGap = 180
                } else {
                    requiredGap = 600
                }
                return now.timeIntervalSince(thread.lastPolledAt) >= requiredGap
            }
            .map(\.channelId)
        guard !eligibleIds.isEmpty else { return }

        lastPollAt = now
        for cid in eligibleIds {
            guard var thread = trackedThreads[cid] else { continue }
            thread.inFlight = true
            thread.lastPolledAt = now
            trackedThreads[cid] = thread

            logsFetcher.fetchRecentChannelLogs(channelId: cid, limit: 10, bypassLogCache: true) { [weak self] page in
                guard let self else { return }
                self.runOnWatchQueue { [weak self] in
                    guard let self else { return }
                    self.handlePolledPageLocked(page, for: cid)
                }
            }
        }
    }

    private func handlePolledPageLocked(_ page: DoorayChannelLogsPage?, for channelId: String) {
        guard var thread = trackedThreads[channelId] else { return }
        thread.inFlight = false
        trackedThreads[channelId] = thread
        guard let page else { return }

        guard let prevSeq = thread.lastSeenSeq else {
            applyBaselinePageLocked(page, to: channelId)
            return
        }

        let newEntries = page.entries
            .filter { $0.seq > prevSeq }
            .sorted { $0.seq < $1.seq }
        guard !newEntries.isEmpty else { return }

        let maxSeq = newEntries.map(\.seq).max() ?? prevSeq
        thread.lastSeenSeq = max(prevSeq, maxSeq)
        thread.lastActivityAt = clock.now()
        if thread.threadTitle == nil {
            thread.threadTitle = deriveThreadTitle(from: page, parentTitle: thread.parentTitle)
        }
        trackedThreads[channelId] = thread

        let rawTitle = thread.threadTitle
        let split = rawTitle.flatMap { ChannelTitleMatcher.splitThreadTitle($0) }
        let topicCandidate: String? = split?.threadTopic ?? (rawTitle == "글타래" ? nil : rawTitle)
        let candidates = newEntries.map { entry in
            PendingReplyCandidate(
                channelId: channelId,
                entry: entry,
                parentTitle: thread.parentTitle ?? split?.parentRoom,
                parentOpponentId: nil,
                resolvedParentName: nil,
                rawThreadTitle: topicCandidate,
                rootMessageText: nil
            )
        }
        resolveAndEmitRepliesLocked(candidates)
    }

    private func resolveAndEmitRepliesLocked(_ candidates: [PendingReplyCandidate]) {
        guard !candidates.isEmpty else { return }
        let activeChannel = activeChannelIdProvider()
        let myMemberId = memberIdProvider()
        let settings = settingsStore.load()
        let mentionRule = settings.mentionRule

        var filtered: [PendingReplyCandidate] = []
        var idsToResolve: Set<String> = []

        for candidate in candidates {
            let entry = candidate.entry
            if let myMemberId, !myMemberId.isEmpty, entry.senderId == myMemberId {
                continue
            }
            if entry.displayText.isEmpty && entry.attachment == nil {
                continue
            }
            if activeChannel == candidate.channelId {
                continue
            }
            if let readAt = lastReadAtByChannel[candidate.channelId],
               entry.sentAt <= readAt.addingTimeInterval(AppConstants.readSuppressionWindowSeconds) {
                continue
            }
            if wasAlreadyDeliveredByOSLocked(
                channelId: candidate.channelId,
                threadTitle: feedThreads[candidate.channelId]?.threadTitle
                    ?? Self.buildThreadTitle(
                        parentTitle: candidate.parentTitle ?? candidate.resolvedParentName,
                        rawThreadTitle: candidate.rawThreadTitle,
                        rootMessageText: candidate.rootMessageText
                    ),
                entryText: entry.displayText,
                sentAt: entry.sentAt
            ) {
                continue
            }

            if entry.isBotMessage && !Self.botEntryMentionsUser(entry, rule: mentionRule) {
                continue
            }

            if (entry.senderName ?? "").isEmpty,
               !entry.isBotMessage,
               let sid = entry.senderId,
               DoorayDeepLinkResolver.isStrictAsciiDigits(sid) {
                idsToResolve.insert(sid)
            }
            if (candidate.parentTitle ?? candidate.resolvedParentName ?? "").isEmpty,
               let oppId = candidate.parentOpponentId,
               DoorayDeepLinkResolver.isStrictAsciiDigits(oppId) {
                idsToResolve.insert(oppId)
            }
            filtered.append(candidate)
        }

        guard !filtered.isEmpty else { return }

        let resolvedCandidates = filtered
        let finishEmission: @Sendable ([String: String]) -> Void = { [weak self] nameMap in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                guard let self, self.isRunning else { return }
                self.emitResolvedRepliesLocked(resolvedCandidates, nameMap: nameMap, mentionRule: mentionRule)
            }
        }

        if idsToResolve.isEmpty {
            emitResolvedRepliesLocked(resolvedCandidates, nameMap: [:], mentionRule: mentionRule)
        } else {
            logsFetcher.resolveMemberNames(memberIds: idsToResolve) { nameMap in
                finishEmission(nameMap)
            }
        }
    }

    private func emitResolvedRepliesLocked(
        _ candidates: [PendingReplyCandidate],
        nameMap: [String: String],
        mentionRule: MentionRule
    ) {
        let activeChannel = activeChannelIdProvider()
        var notifications: [DoorayNotification] = []
        var channelIdsLogged: Set<String> = []

        for candidate in candidates {
            let entry = candidate.entry
            if activeChannel == candidate.channelId {
                continue
            }

            let resolvedSender = entry.senderName ?? entry.senderId.flatMap { nameMap[$0] }
            let resolvedParent = candidate.parentTitle
                ?? candidate.resolvedParentName
                ?? candidate.parentOpponentId.flatMap { nameMap[$0] }

            if var feed = feedThreads[candidate.channelId] {
                if let resolvedParent, !resolvedParent.isEmpty {
                    feed.resolvedParentName = resolvedParent
                }
                let updatedTitle = Self.buildThreadTitle(
                    parentTitle: resolvedParent,
                    rawThreadTitle: candidate.rawThreadTitle,
                    rootMessageText: candidate.rootMessageText
                )
                feed.threadTitle = updatedTitle
                feed.lastEmittedSeq = max(feed.lastEmittedSeq ?? 0, entry.seq)
                feed.wasUnread = true
                feedThreads[candidate.channelId] = feed
            }

            let resolvedTitle = feedThreads[candidate.channelId]?.threadTitle
                ?? Self.buildThreadTitle(
                    parentTitle: resolvedParent,
                    rawThreadTitle: candidate.rawThreadTitle,
                    rootMessageText: candidate.rootMessageText
                )

            let notif = makeNotification(
                for: candidate,
                resolvedSender: resolvedSender,
                resolvedParent: resolvedParent,
                resolvedTitle: resolvedTitle,
                mentionRule: mentionRule
            )
            if let notif {
                notifications.append(notif)
                channelIdsLogged.insert(candidate.channelId)
            }
        }

        guard !notifications.isEmpty else { return }
        recordRecentNotifications(notifications)
        let emittedBatch = notifications
        let channelDesc = channelIdsLogged.sorted().joined(separator: ",")
        logger?.log("[thread-watcher] detected \(emittedBatch.count) new reply(ies) in tracked thread \(channelDesc)")
        let handler = stateLock.withLock { _onNotifications }
        guard let handler else { return }
        if let callbackQueue {
            callbackQueue.async {
                handler(emittedBatch)
            }
        } else {
            handler(emittedBatch)
        }
    }

    private static func botEntryMentionsUser(_ entry: DoorayChannelLogEntry, rule: MentionRule) -> Bool {
        let attachmentSearchText = [
            entry.attachment?.title ?? "",
            entry.attachment?.text ?? "",
            entry.attachment?.extraSearchableText ?? "",
        ].joined(separator: "\n")
        let senderPrefix = (entry.senderName?.isEmpty == false) ? "\(entry.senderName!): " : ""
        let previewBody = entry.displayText.isEmpty
            ? (entry.attachment?.title ?? "")
            : "\(senderPrefix)\(entry.displayText)"
        let combinedMentionText = attachmentSearchText.isEmpty
            ? previewBody
            : "\(previewBody)\n\(attachmentSearchText)"
        return NotificationClassifier.containsMentionKeyword(in: combinedMentionText, rule: rule)
    }

    private func makeNotification(
        for candidate: PendingReplyCandidate,
        resolvedSender: String?,
        resolvedParent: String?,
        resolvedTitle: String,
        mentionRule: MentionRule
    ) -> DoorayNotification? {
        let entry = candidate.entry
        let bodyText = entry.displayText
        let rawNotificationBody: String
        if !bodyText.isEmpty {
            rawNotificationBody = bodyText
        } else if let attTitle = entry.attachment?.title, !attTitle.isEmpty {
            rawNotificationBody = attTitle
        } else if let sender = resolvedSender, !sender.isEmpty {
            rawNotificationBody = sender
        } else {
            return nil
        }

        return NotificationClassifier.makeNotification(
            recId: 0,
            title: resolvedTitle,
            subtitle: nil,
            body: rawNotificationBody,
            deliveredDate: entry.sentAt,
            isTest: false,
            channelId: candidate.channelId,
            attachment: entry.attachment,
            rule: mentionRule,
            explicitSender: resolvedSender
        )
    }

    private func seedRecentHistoryFromBaselineLocked(_ snapshot: DoorayThreadChannelsSnapshot) {
        let myMemberId = memberIdProvider()
        let mentionRule = settingsStore.load().mentionRule
        var baselineCandidates: [PendingReplyCandidate] = []
        var idsToResolve: Set<String> = []

        for summary in snapshot.threads.prefix(10) {
            guard let feed = feedThreads[summary.channelId] else { continue }
            guard let latestPeer = summary.recentEntries
                .filter({ entry in
                    if let myMemberId, !myMemberId.isEmpty, entry.senderId == myMemberId {
                        return false
                    }
                    if entry.displayText.isEmpty && entry.attachment == nil {
                        return false
                    }
                    if entry.isBotMessage && !Self.botEntryMentionsUser(entry, rule: mentionRule) {
                        return false
                    }
                    return true
                })
                .max(by: { $0.seq < $1.seq }) else {
                continue
            }

            let candidate = PendingReplyCandidate(
                channelId: summary.channelId,
                entry: latestPeer,
                parentTitle: feed.parentTitle,
                parentOpponentId: feed.parentOpponentId,
                resolvedParentName: feed.resolvedParentName,
                rawThreadTitle: summary.title,
                rootMessageText: feed.rootMessageText
            )
            baselineCandidates.append(candidate)

            if (latestPeer.senderName ?? "").isEmpty,
               !latestPeer.isBotMessage,
               let sid = latestPeer.senderId,
               DoorayDeepLinkResolver.isStrictAsciiDigits(sid) {
                idsToResolve.insert(sid)
            }
            if (feed.parentTitle ?? feed.resolvedParentName ?? "").isEmpty,
               let oppId = feed.parentOpponentId,
               DoorayDeepLinkResolver.isStrictAsciiDigits(oppId) {
                idsToResolve.insert(oppId)
            }
        }

        guard !baselineCandidates.isEmpty else { return }

        let resolvedBaselineCandidates = baselineCandidates
        let finishBaselineHistory: @Sendable ([String: String]) -> Void = { [weak self] nameMap in
            guard let self else { return }
            self.runOnWatchQueue { [weak self] in
                guard let self, self.isRunning else { return }
                var seeded: [DoorayNotification] = []
                for candidate in resolvedBaselineCandidates {
                    let entry = candidate.entry
                    let resolvedSender = entry.senderName ?? entry.senderId.flatMap { nameMap[$0] }
                    let resolvedParent = candidate.parentTitle
                        ?? candidate.resolvedParentName
                        ?? candidate.parentOpponentId.flatMap { nameMap[$0] }
                    if var feed = self.feedThreads[candidate.channelId],
                       let resolvedParent, !resolvedParent.isEmpty,
                       feed.resolvedParentName == nil {
                        feed.resolvedParentName = resolvedParent
                        feed.threadTitle = Self.buildThreadTitle(
                            parentTitle: resolvedParent,
                            rawThreadTitle: candidate.rawThreadTitle,
                            rootMessageText: candidate.rootMessageText
                        )
                        self.feedThreads[candidate.channelId] = feed
                    }
                    let title = self.feedThreads[candidate.channelId]?.threadTitle
                        ?? Self.buildThreadTitle(
                            parentTitle: resolvedParent,
                            rawThreadTitle: candidate.rawThreadTitle,
                            rootMessageText: candidate.rootMessageText
                        )
                    if let notif = self.makeNotification(
                        for: candidate,
                        resolvedSender: resolvedSender,
                        resolvedParent: resolvedParent,
                        resolvedTitle: title,
                        mentionRule: mentionRule
                    ) {
                        seeded.append(notif)
                    }
                }
                self.recordRecentNotifications(seeded)
            }
        }

        if idsToResolve.isEmpty {
            finishBaselineHistory([:])
        } else {
            logsFetcher.resolveMemberNames(memberIds: idsToResolve) { nameMap in
                finishBaselineHistory(nameMap)
            }
        }
    }

    private func recordRecentNotifications(_ newItems: [DoorayNotification]) {
        guard !newItems.isEmpty else { return }
        stateLock.withLock {
            for item in newItems {
                _recentNotifications.removeAll { existing in
                    existing.id == item.id
                        || (existing.channelId == item.channelId
                            && abs(existing.deliveredDate.timeIntervalSince(item.deliveredDate)) <= 2.0
                            && existing.cleanBody == item.cleanBody)
                }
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
    }

    private func emitThreadRead(channelId: String, knownTitles: Set<String>) {
        let handler = stateLock.withLock { _onThreadRead }
        guard let handler else { return }
        logger?.log("[thread-watcher] remote read detected for thread \(channelId)")
        if let callbackQueue {
            callbackQueue.async {
                handler(channelId, knownTitles)
            }
        } else {
            handler(channelId, knownTitles)
        }
    }

    private func isMediaEquivalent(entryText: String, osBody: String) -> Bool {
        func isPhoto(_ s: String) -> Bool {
            s.hasPrefix("[사진]") || s.contains("사진을 보냈습니다") || s.contains("이미지를 보냈습니다")
        }
        func isFile(_ s: String) -> Bool {
            s.hasPrefix("[파일]") || s.contains("파일을 보냈습니다")
        }
        return (isPhoto(entryText) && isPhoto(osBody)) || (isFile(entryText) && isFile(osBody))
    }

    private func wasAlreadyDeliveredByOSLocked(
        channelId: String,
        threadTitle: String?,
        entryText: String,
        sentAt: Date
    ) -> Bool {
        for os in recentOSNotifications {
            guard !os.cleanBody.isEmpty else { continue }
            let mediaMatch = !entryText.isEmpty && isMediaEquivalent(entryText: entryText, osBody: os.cleanBody)
            let bodiesOverlap = entryText.isEmpty
                || os.cleanBody == entryText
                || os.cleanBody.contains(entryText)
                || entryText.contains(os.cleanBody)
                || mediaMatch
            if os.channelId == channelId,
               abs(os.deliveredDate.timeIntervalSince(sentAt)) <= osNotificationSuppressionWindow,
               bodiesOverlap {
                return true
            }
            if os.channelId == nil || os.channelId == channelId {
                let matchingTitle = threadTitle.map { !$0.isEmpty && ChannelTitleMatcher.titlesMatch(os.title, $0) } ?? false
                if matchingTitle,
                   abs(os.deliveredDate.timeIntervalSince(sentAt)) <= osNotificationSuppressionWindow,
                   !entryText.isEmpty,
                   (os.cleanBody == entryText || mediaMatch) {
                    return true
                }
                if !entryText.isEmpty,
                   min(entryText.count, os.cleanBody.count) >= 12,
                   abs(os.deliveredDate.timeIntervalSince(sentAt)) <= 30.0,
                   (os.cleanBody == entryText || os.cleanBody.contains(entryText) || entryText.contains(os.cleanBody)) {
                    return true
                }
            }
        }
        return false
    }
}
