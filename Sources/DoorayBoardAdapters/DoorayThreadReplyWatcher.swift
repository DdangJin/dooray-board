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

    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var safetyTimerToken: (any SchedulerToken)?
    private var unreadCheckToken: (any SchedulerToken)?
    private var pendingUnreadObservedAt: Date?
    private var pendingUnreadDelta = 0
    private var osDeliveredDuringUnreadWindow = 0
    private var lastPollAt: Date = .distantPast
    private var trackedThreads: [String: TrackedThread] = [:]
    private var lastReadAtByChannel: [String: Date] = [:]
    private var recentOSNotifications: [RecentOSNotification] = []

    public var onNotifications: (@Sendable ([DoorayNotification]) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onNotifications
        }
        set {
            stateLock.lock()
            _onNotifications = newValue
            stateLock.unlock()
        }
    }

    public var trackedThreadCountForTesting: Int {
        watchQueue.sync {
            trackedThreads.count
        }
    }

    public var trackedThreadIdsForTesting: [String] {
        watchQueue.sync {
            Array(trackedThreads.keys).sorted()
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
            self.scheduleSafetyTimerLocked()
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
        watchQueue.async { [weak self] in
            guard let self,
                  self.isRunning,
                  !self.isDisplaySleeping,
                  !self.isLowPowerMode,
                  !self.trackedThreads.isEmpty else { return }
            self.pendingUnreadDelta += 1
            guard self.unreadCheckToken == nil else { return }
            let now = self.clock.now()
            self.pendingUnreadObservedAt = now
            self.osDeliveredDuringUnreadWindow = 0
            let elapsed = now.timeIntervalSince(self.lastPollAt)
            let cooldownRemaining = (self.lastPollAt == .distantPast) ? 0 : max(0, self.minPollCooldown - elapsed)
            let delay = max(self.unreadCheckDelay, cooldownRemaining)
            self.unreadCheckToken = self.scheduler.scheduleOnce(after: delay) { [weak self] in
                guard let self else { return }
                let runBlock: @Sendable () -> Void = { [weak self] in
                    guard let self else { return }
                    self.unreadCheckToken = nil
                    let coveredByOS = self.osDeliveredDuringUnreadWindow >= max(1, self.pendingUnreadDelta)
                    self.pendingUnreadObservedAt = nil
                    self.pendingUnreadDelta = 0
                    self.osDeliveredDuringUnreadWindow = 0
                    guard !coveredByOS else { return }
                    self.pollTrackedThreadsLocked(respectCooldown: true, forceAllActive: true)
                }
                if DispatchQueue.getSpecific(key: self.watchQueueKey) == true {
                    runBlock()
                } else {
                    self.watchQueue.async {
                        runBlock()
                    }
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
            if self.lastReadAtByChannel.count > 200 {
                let staleCutoff = now.addingTimeInterval(-43_200)
                self.lastReadAtByChannel = self.lastReadAtByChannel.filter { $0.value >= staleCutoff }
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
            }
        }
    }

    public func flushForTesting() {
        watchQueue.sync {}
        watchQueue.sync {}
    }

    // MARK: - Internal State Machine (watchQueue)

    private func scheduleSafetyTimerLocked() {
        safetyTimerToken?.cancel()
        safetyTimerToken = nil
        guard isRunning, !trackedThreads.isEmpty, !isDisplaySleeping, !isLowPowerMode, safetyPollInterval > 0 else { return }
        safetyTimerToken = scheduler.scheduleRepeating(interval: safetyPollInterval) { [weak self] in
            guard let self else { return }
            if DispatchQueue.getSpecific(key: self.watchQueueKey) == true {
                self.pollTrackedThreadsLocked(respectCooldown: true)
            } else {
                self.watchQueue.async { [weak self] in
                    self?.pollTrackedThreadsLocked(respectCooldown: true)
                }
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
                        lastSeenSeq: nil,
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
                    lastSeenSeq: nil,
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
                    verifiedAsThread: false,
                    visitedViaOverview: viaOverview,
                    lastSeenSeq: nil,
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
        thread.inFlight = true
        trackedThreads[channelId] = thread

        logsFetcher.fetchRecentChannelLogs(channelId: channelId, limit: 10, bypassLogCache: true) { [weak self] page in
            guard let self else { return }
            self.watchQueue.async { [weak self] in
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
        let rawRootText = rootEntry?.text ?? ""
        let collapsed = rawRootText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let snippet: String
        if collapsed.count > 60 {
            snippet = String(collapsed.prefix(60))
        } else {
            snippet = collapsed
        }

        if let parentTitle, !parentTitle.isEmpty {
            return snippet.isEmpty ? "\(parentTitle) | 글타래" : "\(parentTitle) | \(snippet)"
        }
        return snippet.isEmpty ? "글타래" : "글타래 | \(snippet)"
    }

    private func pollTrackedThreadsLocked(respectCooldown: Bool, forceAllActive: Bool = false) {
        guard isRunning, !isDisplaySleeping, !isLowPowerMode else { return }
        let now = clock.now()
        pruneThreadsLocked(now: now, keepActiveId: activeChannelIdProvider())
        if trackedThreads.isEmpty {
            scheduleSafetyTimerLocked()
            return
        }
        let settings = settingsStore.load()
        guard !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) else { return }
        if respectCooldown && now.timeIntervalSince(lastPollAt) < minPollCooldown {
            return
        }

        let activeChannel = activeChannelIdProvider()
        let eligibleIds = trackedThreads.values
            .filter { thread in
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
                self.watchQueue.async { [weak self] in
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

        let activeChannel = activeChannelIdProvider()
        let myMemberId = memberIdProvider()
        let settings = settingsStore.load()
        let mentionRule = settings.mentionRule
        let readAt = lastReadAtByChannel[channelId]
        let resolvedTitle = thread.threadTitle ?? (thread.parentTitle.map { "\($0) | 글타래" } ?? "글타래")

        var notifications: [DoorayNotification] = []
        for entry in newEntries {
            if let myMemberId, !myMemberId.isEmpty, entry.senderId == myMemberId {
                continue
            }
            if entry.text.isEmpty && entry.attachment == nil {
                continue
            }
            if activeChannel == channelId {
                continue
            }
            if let readAt, entry.sentAt <= readAt.addingTimeInterval(AppConstants.readSuppressionWindowSeconds) {
                continue
            }
            if wasAlreadyDeliveredByOSLocked(channelId: channelId, entryText: entry.text, sentAt: entry.sentAt) {
                continue
            }

            let formattedBody: String
            if let senderName = entry.senderName, !senderName.isEmpty {
                formattedBody = entry.text.isEmpty ? senderName : "\(senderName): \(entry.text)"
            } else {
                formattedBody = entry.text.isEmpty ? (entry.attachment?.title ?? "") : entry.text
            }
            guard !formattedBody.isEmpty else { continue }

            let attachmentSearchText = [
                entry.attachment?.title ?? "",
                entry.attachment?.text ?? "",
                entry.attachment?.extraSearchableText ?? "",
            ].joined(separator: "\n")
            let combinedMentionText = attachmentSearchText.isEmpty
                ? formattedBody
                : "\(formattedBody)\n\(attachmentSearchText)"
            if entry.isBotMessage && !NotificationClassifier.containsMentionKeyword(in: combinedMentionText, rule: mentionRule) {
                continue
            }

            let notif = NotificationClassifier.makeNotification(
                recId: 0,
                title: resolvedTitle,
                subtitle: nil,
                body: formattedBody,
                deliveredDate: entry.sentAt,
                isTest: false,
                channelId: channelId,
                attachment: entry.attachment,
                rule: mentionRule
            )
            notifications.append(notif)
        }

        guard !notifications.isEmpty else { return }
        let emittedBatch = notifications
        logger?.log("[thread-watcher] detected \(emittedBatch.count) new reply(ies) in tracked thread \(channelId)")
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

    private func wasAlreadyDeliveredByOSLocked(channelId: String, entryText: String, sentAt: Date) -> Bool {
        for os in recentOSNotifications {
            guard !os.cleanBody.isEmpty else { continue }
            let bodiesOverlap = entryText.isEmpty
                || os.cleanBody == entryText
                || os.cleanBody.contains(entryText)
                || entryText.contains(os.cleanBody)
            if os.channelId == channelId,
               abs(os.deliveredDate.timeIntervalSince(sentAt)) <= osNotificationSuppressionWindow,
               bodiesOverlap {
                return true
            }
            if (os.channelId == nil || os.channelId == channelId),
               !entryText.isEmpty,
               min(entryText.count, os.cleanBody.count) >= 12,
               abs(os.deliveredDate.timeIntervalSince(sentAt)) <= 30.0,
               (os.cleanBody == entryText || os.cleanBody.contains(entryText) || entryText.contains(os.cleanBody)) {
                return true
            }
        }
        return false
    }
}
