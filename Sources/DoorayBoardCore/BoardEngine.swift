import Foundation

// MARK: - Production BoardEngine State Machine

public struct HighPriorityMenuItem: Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let priority: PriorityTier
    public let snippet: String
    public let thread: ThreadIdentity?

    public init(id: UUID, title: String, priority: PriorityTier, snippet: String, thread: ThreadIdentity? = nil) {
        self.id = id
        self.title = title
        self.priority = priority
        self.snippet = snippet
        self.thread = thread
    }
}

public struct RecentNotificationMenuItem: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let sender: String?
    public let snippet: String
    public let thread: ThreadIdentity?
    public let priority: PriorityTier
    public let deliveredDate: Date
    public let isCurrentlyVisible: Bool
    public internal(set) var isReplayLatestCandidate: Bool

    public init(
        id: UUID,
        title: String,
        sender: String?,
        snippet: String,
        priority: PriorityTier,
        deliveredDate: Date,
        isCurrentlyVisible: Bool,
        thread: ThreadIdentity? = nil
    ) {
        self.id = id
        self.title = title
        self.sender = sender
        self.snippet = snippet
        self.thread = thread
        self.priority = priority
        self.deliveredDate = deliveredDate
        self.isCurrentlyVisible = isCurrentlyVisible
        self.isReplayLatestCandidate = !isCurrentlyVisible
    }
}

public final class BoardEngine: BoardEngineProtocol, @unchecked Sendable {
    let maxVisibleBanners = 4
    let maxBoardCards = 30
    let maxMessagesPerCard = 8
    let maxRetainedMessagesPerCard = 256
    let maxHiddenTextBytesPerCard = 512 * 1024
    let maxReceiptsPerCardRow = 256
    let maxDismissedHistory = 15
    let maxRecentNotifications = 20
    let maxPausedArrivals = 50
    let maxHandledOrder = 2000
    let maxRecentTitles = 15
    let maxPendingFiltered = 100
    let maxAttachmentCache = 500
    let maxSummaryCache = 200

    let lock = NSRecursiveLock()
    var _snapshot: BoardSnapshot

    let clock: any ClockPort
    let elapsedTime: @Sendable () -> Duration
    let calendar: any CalendarPort
    let settingsStore: any SettingsStorePort
    let scheduler: any SchedulerPort
    let deepLinkResolver: (any DeepLinkResolverPort)?
    let workspace: (any WorkspacePort)?
    let readSyncWatcher: (any ReadSyncWatcherPort)?
    let activationAccountGeneration: (@Sendable (String) -> UInt64?)?
    // Called with BoardEngine.lock held, so it must only read cached state.
    let accountMemberId: (@Sendable (String) -> String?)?
    let logger: (any LoggerPort)?

    var dailyCountDayKey: String = ""
    var countedHandledMessageIds: Set<UUID> = []
    var countedHandledMessageOrder: [UUID] = []
    struct CachedAttachment {
        let metadata: NotificationAttachment
        let isFromPreviewAttachment: Bool
    }
    var attachmentCache: [UUID: CachedAttachment] = [:]
    var attachmentCacheOrder: [UUID] = []
    var summaryCache: [String: CardSummaryResult] = [:]
    var summaryCacheOrder: [String] = []
    var inFlightSummaryFingerprints: Set<String> = []
    enum SummaryFailure: Equatable {
        case retryAfter(Date)
        /// The one retry is allowed or running; another timeout is final.
        case retrying
        case final
    }
    var summaryFailures: [String: SummaryFailure] = [:]
    var summaryFailureOrder: [String] = []
    var summaryRetryToken: (any SchedulerToken)?
    var confirmedThreads: [ThreadAccountChannelKey: ThreadIdentity] = [:]
    var confirmedThreadOrder: [ThreadAccountChannelKey] = []
    var bannerNotifications: [DoorayNotification] = []
    var bannerAdmissionOrder: [UUID: UInt64] = [:]
    var nextBannerAdmission: UInt64 = 0
    struct PendingFilteredDelivery {
        var item: DoorayNotification
        var awaitingAttachment: Bool
        let isKeywordFiltered: Bool
    }
    var pendingFilteredForEnrichment: [UUID: PendingFilteredDelivery] = [:]
    var pendingFilteredOrder: [UUID] = []
    var autoExpireGraceByCardId: [UUID: Date] = [:]
    var pausedArrivals: [DoorayNotification] = []
    struct MutedCardRecovery {
        var card: ChannelCard
        var undoRequested = false
    }
    var mutedCardRestoreBuffer: [MutedCardRecovery] = []
    var mutedTitleAliases: [(title: String, channelId: String?, tenantHost: String?, tenantDiscriminator: String?, thread: ThreadIdentity?)] = []
    struct LearnedRoomKey: Hashable {
        enum Room: Hashable {
            case channel(String)
            case title(String)
        }

        let tenantHost: String?
        let accountGeneration: UInt64?
        let room: Room

        init(tenantHost: String?, accountGeneration: UInt64?, channelId: String?, normalizedTitle: @autoclosure () -> String) {
            self.tenantHost = tenantHost
            self.accountGeneration = accountGeneration
            if let channelId, !channelId.isEmpty {
                room = .channel(channelId)
            } else {
                room = .title(normalizedTitle())
            }
        }
    }

    struct StandaloneBodyObservation {
        let body: String
        var channelKey: LearnedRoomKey
        let title: String
        let allowsTitleMapping: Bool
        let observedAt: Duration
        let notificationId: UUID
    }

    var knownNonDMChannelIds: Set<LearnedRoomKey> = []
    var knownNonDMChannelIdOrder: [LearnedRoomKey] = []
    var knownNonDMChannelTitles: Set<LearnedRoomKey> = []
    var knownNonDMChannelTitleOrder: [LearnedRoomKey] = []
    var observedSendersByChannelKey: [LearnedRoomKey: Set<String>] = [:]
    var observedSendersChannelKeyOrder: [LearnedRoomKey] = []
    var recentStandaloneBodies: [StandaloneBodyObservation] = []
    struct RecentRoomTitle {
        let deliveryID: UUID
        let source: RoomMuteSource
    }
    var recentRoomTitles: [RecentRoomTitle] = []
    var bannerReplayCursor: Int = 0
    var readRecentIDs: Set<UUID> = []
    struct TenantChannelKey: Hashable {
        let tenantHost: String?
        let channelId: String
    }
    struct ThreadAccountChannelKey: Hashable {
        let tenantHost: String?
        let channelId: String
        let accountGeneration: UInt64?
    }
    var messageRevisions: [MessageKey: MessageRevision] = [:]
    var messageRevisionOrder: [MessageKey] = []
    let maxMessageRevisions = 200
    // Sequence reads and explicit replays must be ordered even when the clock does not advance.
    var sequenceReadRevision: UInt64 = 0
    struct SequenceReadCursor {
        let through: Int64
        let revision: UInt64
    }
    var threadReadThrough: [ThreadAccountChannelKey: SequenceReadCursor] = [:]
    var threadReadThroughOrder: [ThreadAccountChannelKey] = []
    var roomReadScope: (tenantHost: String?, accountGeneration: UInt64)?
    var roomReadThrough = RoomReadEvidence<SequenceReadCursor>()
    var lastSoundAt: Duration?
    var snoozeWakeToken: (any SchedulerToken)?

    private var _onScheduledEffects: (@Sendable ([BoardEffect]) -> Void)?
    public var onScheduledEffects: (@Sendable ([BoardEffect]) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onScheduledEffects
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onScheduledEffects = newValue
        }
    }

    private var _onScheduledSnoozeWake: (@Sendable () -> Void)?
    /// The app session owns scheduled admission so it can reconcile Focus before the engine mutates.
    package var onScheduledSnoozeWake: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onScheduledSnoozeWake
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _onScheduledSnoozeWake = newValue
        }
    }

    public var snapshot: BoardSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot
    }

    public var recentTitles: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recentRoomTitles.map(\.source.title)
    }

    public var visibleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return visibleCountLocked
    }

    /// Number displayed by status controls: board conversations or individual banner notifications.
    public var visibleStatusCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot.displayMode == .dedicatedBoard ? _snapshot.cards.count : bannerNotifications.count
    }

    public var visibleHighPriorityCount: Int {
        lock.lock()
        defer { lock.unlock() }
        if _snapshot.displayMode == .dedicatedBoard {
            return _snapshot.cards.reduce(0) { $0 + $1.highPriorityMessageCount }
        }
        return bannerNotifications.count { $0.priority.isHighPriority }
    }

    public var totalHighPriorityRoomCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return highPriorityNavigationLocked(itemLimit: 0).totalCount
    }

    public var hasLatestNotification: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !_snapshot.recentNotifications.isEmpty
    }

    private struct HighPriorityRoomKey: Hashable {
        enum Room: Hashable {
            case channel(String)
            case title(String)
        }

        let tenantHost: String?
        let accountGeneration: UInt64?
        let isTest: Bool
        let room: Room

        init?(anchor: DoorayNotification, channelId: String?, title: String) {
            guard !anchor.hasUnverifiedTenantOrigin else { return nil }
            tenantHost = anchor.tenantHost
            accountGeneration = anchor.roomReadAccountGeneration
            isTest = anchor.isTest
            if let channelId {
                room = .channel(channelId)
            } else {
                // An ambiguous title cannot identify a room across separate banner groups or cards.
                guard !anchor.blocksTitleGrouping else { return nil }
                room = .title(ChannelTitleMatcher.normalize(title))
            }
        }

        init?(card: ChannelCard) {
            guard let anchor = card.conversationAnchor else { return nil }
            self.init(anchor: anchor, channelId: card.channelId ?? anchor.conversationChannelId, title: card.title)
        }
    }

    private struct HighPriorityBannerDestination {
        let notification: DoorayNotification
        let priority: PriorityTier
        let room: HighPriorityRoomKey?
    }

    private func highPriorityBannerDestinationsLocked(
        seenRooms: inout Set<HighPriorityRoomKey>
    ) -> [HighPriorityBannerDestination] {
        var destinations = bannerGroupsLocked.reversed().compactMap { group -> HighPriorityBannerDestination? in
            let priority = Self.bannerGroupPriority(group)
            guard priority.isHighPriority,
                  let latest = group.reversed().max(by: { $0.deliveredDate < $1.deliveredDate }) else { return nil }
            let channelId = latest.conversationChannelId ?? group.lazy.compactMap(\.conversationChannelId).first
            return HighPriorityBannerDestination(
                notification: latest, priority: priority,
                room: HighPriorityRoomKey(anchor: latest, channelId: channelId, title: latest.title)
            )
        }
        destinations.sort { $0.notification.deliveredDate > $1.notification.deliveredDate }
        destinations.removeAll { destination in
            guard let room = destination.room else { return false }
            return !seenRooms.insert(room).inserted
        }
        return destinations
    }

    private func highPriorityBoardRoomKeysLocked() -> Set<HighPriorityRoomKey> {
        Set(_snapshot.cards.lazy.filter { $0.highestPriority.isHighPriority }.compactMap(HighPriorityRoomKey.init(card:)))
    }

    func topWaitingHighPriorityBannerIDLocked(outranking card: ChannelCard?) -> UUID? {
        guard !bannerNotifications.isEmpty else { return nil }
        var seenRooms = highPriorityBoardRoomKeysLocked()
        guard let banner = highPriorityBannerDestinationsLocked(seenRooms: &seenRooms)
            .min(by: { $0.priority < $1.priority }) else { return nil }
        if let card {
            let priority = card.highestPriority
            if priority < banner.priority
                || (priority == banner.priority && (card.latestDate ?? .distantPast) >= banner.notification.deliveredDate) {
                return nil
            }
        }
        return banner.notification.id
    }

    public var activeHighPriorityItems: [HighPriorityMenuItem] {
        lock.lock()
        defer { lock.unlock() }
        return highPriorityNavigationLocked(countAll: false).items
    }

    package var highPriorityNavigation: (items: [HighPriorityMenuItem], totalCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return highPriorityNavigationLocked()
    }

    private func highPriorityNavigationLocked(
        itemLimit: Int = 8, countAll: Bool = true
    ) -> (items: [HighPriorityMenuItem], totalCount: Int) {
        var items: [HighPriorityMenuItem] = []
        var totalCount = 0
        func record(_ item: @autoclosure () -> HighPriorityMenuItem) -> Bool {
            totalCount += 1
            if items.count < itemLimit { items.append(item()) }
            return !countAll && items.count == itemLimit
        }

        let isBannerMode = _snapshot.displayMode == .banner
        // Prefer the resident card when the same room is present in both sources in board mode.
        var seenRooms: Set<HighPriorityRoomKey> = !isBannerMode && !bannerNotifications.isEmpty
            ? highPriorityBoardRoomKeysLocked() : []
        for destination in highPriorityBannerDestinationsLocked(seenRooms: &seenRooms) {
            let notif = destination.notification
            if record(HighPriorityMenuItem(
                id: notif.id,
                title: notif.title,
                priority: destination.priority,
                snippet: notif.annotatedBody.replacingOccurrences(of: "\n", with: " "),
                thread: notif.thread
            )) { return (items, totalCount) }
        }
        for card in _snapshot.cards where card.highestPriority.isHighPriority {
            if isBannerMode, let key = HighPriorityRoomKey(card: card), !seenRooms.insert(key).inserted { continue }
            if record(HighPriorityMenuItem(
                id: card.id,
                title: card.title,
                priority: card.highestPriority,
                snippet: card.retainedMessages.first?.annotatedBody.replacingOccurrences(of: "\n", with: " ") ?? "",
                thread: card.thread
            )) { break }
        }
        return (items, totalCount)
    }

    public init(
        clock: any ClockPort,
        calendar: any CalendarPort,
        settingsStore: any SettingsStorePort,
        scheduler: any SchedulerPort,
        deepLinkResolver: (any DeepLinkResolverPort)? = nil,
        workspace: (any WorkspacePort)? = nil,
        readSyncWatcher: (any ReadSyncWatcherPort)? = nil,
        activationAccountGeneration: (@Sendable (String) -> UInt64?)? = nil,
        accountMemberId: (@Sendable (String) -> String?)? = nil,
        logger: (any LoggerPort)? = nil,
        elapsedTime: (@Sendable () -> Duration)? = nil
    ) {
        self.clock = clock
        let origin = ContinuousClock.now
        self.elapsedTime = elapsedTime ?? { origin.duration(to: .now) }
        self.calendar = calendar
        self.settingsStore = settingsStore
        self.scheduler = scheduler
        self.deepLinkResolver = deepLinkResolver
        self.workspace = workspace
        self.readSyncWatcher = readSyncWatcher
        self.activationAccountGeneration = activationAccountGeneration
        self.accountMemberId = accountMemberId
        self.logger = logger
        let settings = settingsStore.load()
        self._snapshot = BoardSnapshot(
            displayMode: settings.displayMode,
            isBoardHidden: settings.isBoardHidden
        )
    }

    deinit {
        snoozeWakeToken?.cancel()
        summaryRetryToken?.cancel()
    }

    // MARK: - Ingestion & Display

    @discardableResult
    public func show(_ notification: DoorayNotification, bypassFilter: Bool = false) -> [BoardEffect] {
        showBatch([notification], bypassFilter: bypassFilter)
    }

    @discardableResult
    public func showBatch(_ notifications: [DoorayNotification], bypassFilter: Bool = false) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return showBatchLocked(notifications, bypassFilter: bypassFilter, origin: .delivery)
    }

    enum BatchOrigin { case delivery, enrichment, correlation, replay }

    func showBatchLocked(
        _ notifications: [DoorayNotification],
        bypassFilter: Bool,
        origin: BatchOrigin,
        boardAdmissionBeforeBatch: BoardRecoveryAdmission? = nil
    ) -> [BoardEffect] {
        let recordInRecentHistory = origin != .replay
        guard !notifications.isEmpty else {
            guard let admission = boardAdmissionBeforeBatch,
                  boardRecoveryOpportunityLocked(since: admission) else { return [] }
            var effects: [BoardEffect] = []
            retryBoardRecoveriesLocked(to: &effects)
            return effects
        }

        var notifications = notifications
        for index in notifications.indices { applyKnownRevisionLocked(to: &notifications[index]) }
        let settings = settingsStore.load()
        let mentionRule = settings.mentionRule
        let now = clock.now()
        var recoveryNeeded = false
        let hadDailySummary = _snapshot.dailyHandledCount > 0
        let rolledOver = rolloverDailyCountIfNeededLocked(now: now)
        _snapshot.displayMode = settings.displayMode
        _snapshot.isBoardHidden = settings.isBoardHidden
        let admission = boardAdmissionBeforeBatch ?? (origin == .correlation ? nil : boardRecoveryAdmissionLocked())
        func finishBoardBatch(to effects: inout [BoardEffect]) {
            // Correlated receipts can be admitted by an inner batch. Let the outer transaction
            // finish processing all new deliveries before retrying background recovery.
            if let admission, recoveryNeeded || boardRecoveryOpportunityLocked(since: admission) {
                retryBoardRecoveriesLocked(to: &effects)
            }
            // A batch that displays nothing can still clear yesterday's standby summary.
            if rolledOver && hadDailySummary && _snapshot.cards.isEmpty
                && settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !_snapshot.isBoardHidden
                && !effects.contains(where: {
                    if case .renderBoard = $0 { return true }
                    return false
                }) {
                effects.append(.renderBoard(_snapshot))
            }
        }

        if !bypassFilter && settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
            var recordedCount = 0
            var pausedEnrichmentRequests: [(DoorayNotification, String)] = []
            var dummyBanners: [DoorayNotification] = []
            var dummyDirty = false
            var pausedEffects: [BoardEffect] = []
            for raw in notifications {
                guard let accepted = raw.acceptingQueuedMentionClassification(rule: mentionRule) else { continue }
                var item = resolveChannelIdIfMissingLocked(accepted, settings: settings)
                recordRecentTitleLocked(item)
                if origin == .delivery || origin == .enrichment {
                    if mergeDeliveredLocked(item, batch: notifications, recoveryNeeded: &recoveryNeeded, effects: &pausedEffects) { continue }
                }
                recordChannelTypeObservationLocked(item)
                item = applyLearnedNonDMClassificationLocked(item)
                detectAndLearnBroadcastBotLocked(
                    &item,
                    origin: origin,
                    enrichmentRequests: &pausedEnrichmentRequests,
                    updatedBannerNotifications: &dummyBanners,
                    boardDirty: &dummyDirty,
                    effects: &pausedEffects
                )
                if item.attachment == nil, let cachedAtt = attachmentCache[item.id]?.metadata {
                    item.attachment = cachedAtt
                } else if let att = item.attachment {
                    cacheAttachmentLocked(att, for: item.id)
                }
                if settings.isChannelMuted(item, at: now) {
                    logDecisionLocked("app", "filtered", item: item, reason: "mutedChannel")
                    continue
                }
                let isVIP = settings.isVIPChannel(title: item.title, thread: item.thread)
                if settings.isNotificationMutedByKeyword(item, isVIP: isVIP) {
                    deferKeywordFilteredDeliveryLocked(item, origin: origin, category: "app")
                    continue
                }
                if shouldSuppressReadDeliveryLocked(item) {
                    if recordInRecentHistory {
                        recordRecentNotificationLocked(item, batch: notifications)
                    }
                    logDecisionLocked("app", "filtered", item: item, reason: "alreadyRead")
                    continue
                }
                if !isVIP && !settings.filterMode.allows(item.priority) {
                    deferFilteredDeliveryLocked(item, settings: settings, category: "app", requests: &pausedEnrichmentRequests)
                    continue
                }
                if recordInRecentHistory {
                    recordRecentNotificationLocked(item, batch: notifications)
                    if !pausedArrivals.contains(where: { $0.id == item.id }) {
                        pausedArrivals.append(item)
                        if pausedArrivals.count > maxPausedArrivals {
                            pausedArrivals.removeFirst()
                        }
                        let isWAPIParsedThread = item.recId == 0 && item.isThread && item.mediaKind == nil
                        if !isWAPIParsedThread, canQueueForMentionPromotionLocked(item, settings: settings),
                           let channelId = item.channelId {
                            pausedEnrichmentRequests.append((item, channelId))
                        }
                        recordedCount += 1
                        logger?.log("app", "pausedArrivalQueued", fields: item.logFields)
                    }
                }
            }
            updatePausedCatchUpSnapshotLocked()
            logger?.log("app", "pausedBatch", fields: ["queuedCount": .number(recordedCount), "count": .number(notifications.count)])
            for (reqItem, chId) in pausedEnrichmentRequests {
                pausedEffects.append(.requestAttachmentEnrichment(notification: reqItem, channelId: chId))
            }
            if dummyDirty || !dummyBanners.isEmpty {
                pausedEffects += pruneStateForFilterLocked()
                sortAndCapCardsLocked(effects: &pausedEffects)
                pausedEffects.append(.notifyActiveCountChanged(visibleCountLocked))
                if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                    syncSummaryAndAppendRequestsLocked(settings: settings, to: &pausedEffects)
                    pausedEffects.append(.renderBoard(_snapshot))
                } else if !_snapshot.isScreenLocked && !_snapshot.isBannerStackHidden {
                    for item in dummyBanners where bannerNotifications.contains(where: { $0.id == item.id }) {
                        pausedEffects.append(.updateBanner(item))
                    }
                }
            }
            finishBoardBatch(to: &pausedEffects)
            return pausedEffects
        }

        if settings.displayMode != .dedicatedBoard {
            return showBannerBatchLocked(
                notifications,
                settings: settings,
                now: now,
                bypassFilter: bypassFilter,
                origin: origin
            )
        }

        var effects: [BoardEffect] = []
        var acceptedCount = 0
        var replayCandidates: [DoorayNotification] = []
        var replayRowsByCard: [UUID: Set<UUID>] = [:]
        var lastTargetCardId: UUID?
        var anyHighPriority = false
        var hasNonTestHighPriority = false
        var snoozeWakeTargets: [UUID: UUID] = [:]
        var boardDirty = false
        var enrichmentRequests: [(DoorayNotification, String)] = []
        var updatedBannerNotifications: [DoorayNotification] = []

        for raw in notifications {
            guard let accepted = raw.acceptingQueuedMentionClassification(rule: mentionRule) else { continue }
            var item = resolveChannelIdIfMissingLocked(accepted, settings: settings)
            recordRecentTitleLocked(item)
            if origin == .delivery || origin == .enrichment {
                if mergeDeliveredLocked(item, batch: notifications, recoveryNeeded: &recoveryNeeded, effects: &effects) { continue }
            }
            recordChannelTypeObservationLocked(item)
            item = applyLearnedNonDMClassificationLocked(item)
            detectAndLearnBroadcastBotLocked(
                &item,
                origin: origin,
                enrichmentRequests: &enrichmentRequests,
                updatedBannerNotifications: &updatedBannerNotifications,
                boardDirty: &boardDirty,
                effects: &effects
            )

            if item.attachment == nil, let cachedAtt = attachmentCache[item.id]?.metadata {
                item.attachment = cachedAtt
            } else if let att = item.attachment {
                cacheAttachmentLocked(att, for: item.id)
            }

            let isVIP = settings.isVIPChannel(title: item.title, thread: item.thread)
            if !bypassFilter {
                if settings.isChannelMuted(item, at: now) {
                    logDecisionLocked("board", "filtered", item: item, reason: "mutedChannel")
                    continue
                }
                if settings.isNotificationMutedByKeyword(item, isVIP: isVIP) {
                    deferKeywordFilteredDeliveryLocked(item, origin: origin, category: "board")
                    continue
                }
                if shouldSuppressReadDeliveryLocked(item) {
                    if recordInRecentHistory {
                        recordRecentNotificationLocked(item, batch: notifications)
                    }
                    logDecisionLocked("board", "filtered", item: item, reason: "alreadyRead")
                    continue
                }
                if !isVIP && !settings.filterMode.allows(item.priority) {
                    deferFilteredDeliveryLocked(item, settings: settings, category: "board", requests: &enrichmentRequests)
                    continue
                }
            }

            if recordInRecentHistory {
                recordRecentNotificationLocked(item, batch: notifications)
            }

            let isWAPIParsedThread = (item.recId == 0 && item.isThread && item.mediaKind == nil)
            if origin != .replay, retainLockedSnoozedDeliveryLocked(item) {
                if !isWAPIParsedThread, NotificationClassifier.shouldEnrich(item), let chId = item.channelId {
                    enrichmentRequests.append((item, chId))
                }
                continue
            }

            if origin != .replay {
                for entry in _snapshot.snoozedCards where snoozeWakeTargets[entry.id] == nil
                    && matchesCardConversationLocked(entry.card, item: item) {
                    // Leave a snoozed pin pending rather than displace an existing pin.
                    if entry.card.isPinned, findCardIndexLocked(item) == nil,
                       _snapshot.cards.lazy.filter(\.isPinned).count >= maxBoardCards { continue }
                    snoozeWakeTargets[entry.id] = mergeRestoredOrWokenCardLocked(entry.card, to: &effects)
                }
            }

            let (cardId, wasCoalesced, replayRowID) = upsertBoardNotificationLocked(
                item, batch: notifications, rule: settings.mentionRule, isVIP: isVIP,
                replaying: origin == .replay, replayRowsByCard: replayRowsByCard, effects: &effects
            )
            if let replayRowID { replayRowsByCard[cardId, default: []].insert(replayRowID) }
            logger?.log("board", "accepted", fields: item.acceptedLogFields(
                isDelivery: origin == .delivery,
                hasTitleCandidate: item.requiresRoomVerification && readSyncWatcher?.lookupChannelId(forTitle: item.title) != nil
            ).merging(["coalesced": .bool(wasCoalesced)], uniquingKeysWith: { _, value in value }))
            acceptedCount += 1
            if origin == .replay { replayCandidates.append(item) }
            lastTargetCardId = cardId
            if item.priority.isHighPriority {
                anyHighPriority = true
                if !item.isTest {
                    hasNonTestHighPriority = true
                }
            }
            if (!wasCoalesced || origin == .delivery), !isWAPIParsedThread,
               NotificationClassifier.shouldEnrich(item), let chId = item.channelId {
                enrichmentRequests.append((item, chId))
            }
        }

        for (reqItem, chId) in enrichmentRequests {
            effects.append(.requestAttachmentEnrichment(notification: reqItem, channelId: chId))
        }

        guard acceptedCount > 0 else {
            if boardDirty {
                if settings.filterMode != .priorityAll {
                    effects += applyFilterAndRenderLocked()
                } else {
                    sortAndCapCardsLocked(effects: &effects)
                    effects.append(.notifyActiveCountChanged(visibleCountLocked))
                    if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                        syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                        effects.append(.renderBoard(_snapshot))
                    }
                }
            }
            finishBoardBatch(to: &effects)
            return effects
        }

        if boardDirty && settings.filterMode != .priorityAll {
            effects.append(contentsOf: pruneStateForFilterLocked())
        }
        sortAndCapCardsLocked(effects: &effects)
        transferBannersToBoardLocked(settings: settings, replayRowsByCard: replayRowsByCard, to: &effects)
        if !snoozeWakeTargets.isEmpty {
            let live = Set(_snapshot.cards.lazy.map(\.id))
            var woke: Set<UUID> = []
            for entry in _snapshot.snoozedCards {
                guard let id = snoozeWakeTargets[entry.id], live.contains(id) else { continue }
                woke.insert(entry.id)
                logMessagesLocked(entry.card.retainedMessages, category: "board", event: "snoozeWoke", reason: "newMessage")
            }
            if !woke.isEmpty {
                _snapshot.snoozedCards.removeAll { woke.contains($0.id) }
                effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
            }
        }
        if origin == .replay {
            let admitted = commitReplayAdmissionLocked(replayCandidates, mode: .dedicatedBoard)
            if let last = admitted.last {
                if _snapshot.isBoardHidden {
                    _snapshot.isBoardHidden = settingsStore.update { $0.isBoardHidden = false }.isBoardHidden
                }
                grantReplayGraceLocked(for: admitted)
                _snapshot.highlightedCardId = findCardIndexLocked(last).map { _snapshot.cards[$0].id }
                _snapshot.pulseHighPriority = admitted.contains { $0.priority.isHighPriority }
            }
            hasNonTestHighPriority = admitted.contains { $0.priority.isHighPriority && !$0.isTest }
        } else {
            _snapshot.highlightedCardId = lastTargetCardId.flatMap { id in
                _snapshot.cards.contains { $0.id == id } ? id : nil
            }
            _snapshot.pulseHighPriority = anyHighPriority && _snapshot.highlightedCardId != nil
        }

        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        if hasNonTestHighPriority && origin != .correlation {
            appendHighPrioritySoundIfNeededLocked(isTest: false, settings: settings, to: &effects)
        }
        if !_snapshot.isScreenLocked && !_snapshot.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            logger?.log("board", "renderRequested", level: .debug, fields: ["cardCount": .number(_snapshot.cards.count), "acceptedCount": .number(acceptedCount)])
            effects.append(.renderBoard(_snapshot))
        }
        finishBoardBatch(to: &effects)
        return effects
    }

    private func commitReplayAdmissionLocked(_ notifications: [DoorayNotification], mode: DisplayMode) -> [DoorayNotification] {
        let admitted = notifications.filter { isRecentNotificationVisibleLocked($0, displayMode: mode) }
        if !admitted.isEmpty && !pausedArrivals.isEmpty {
            let admittedIDs = Set(admitted.map(\.id))
            prunePausedArrivalsLocked { admittedIDs.contains($0.id) }
        }
        return admitted
    }

    private func showBannerBatchLocked(
        _ notifications: [DoorayNotification],
        settings: SettingsSnapshot,
        now: Date,
        bypassFilter: Bool,
        origin: BatchOrigin
    ) -> [BoardEffect] {
        let recordInRecentHistory = origin != .replay
        let keepReplayBatch = origin == .replay && notifications.count > 1
        let mentionRule = settings.mentionRule
        let canPresent = canPresentBackgroundAlertsLocked
        var recoveryNeeded = false
        var effects: [BoardEffect] = []
        var wokeSnoozed = false
        var hasNonTestHighPriority = false
        var boardDirty = false
        var enrichmentRequests: [(DoorayNotification, String)] = []
        var presentationEffects: [BoardEffect] = []
        var replayCandidates: [DoorayNotification] = []
        var replayBannerIDs: Set<UUID> = []
        var updatedBannerNotifications: [DoorayNotification] = []

        for raw in notifications {
            guard let accepted = raw.acceptingQueuedMentionClassification(rule: mentionRule) else { continue }
            var item = keepReplayBatch ? accepted : resolveChannelIdIfMissingLocked(accepted, settings: settings)
            recordRecentTitleLocked(item)
            if origin == .delivery || origin == .enrichment {
                if mergeDeliveredLocked(
                    item, batch: notifications, suppressHiddenHistoryDuplicate: origin != .enrichment,
                    recoveryNeeded: &recoveryNeeded, effects: &effects
                ) { continue }
            }
            recordChannelTypeObservationLocked(item)
            item = applyLearnedNonDMClassificationLocked(item)
            detectAndLearnBroadcastBotLocked(
                &item,
                origin: origin,
                enrichmentRequests: &enrichmentRequests,
                updatedBannerNotifications: &updatedBannerNotifications,
                boardDirty: &boardDirty,
                effects: &effects
            )

            if item.attachment == nil, let cachedAtt = attachmentCache[item.id]?.metadata {
                item.attachment = cachedAtt
            } else if let att = item.attachment {
                cacheAttachmentLocked(att, for: item.id)
            }

            let isVIP = settings.isVIPChannel(title: item.title, thread: item.thread)
            if !bypassFilter {
                if settings.isChannelMuted(item, at: now) {
                    logDecisionLocked("toast", "filtered", item: item, reason: "mutedChannel")
                    continue
                }
                if settings.isNotificationMutedByKeyword(item, isVIP: isVIP) {
                    deferKeywordFilteredDeliveryLocked(item, origin: origin, category: "toast")
                    continue
                }
                if shouldSuppressReadDeliveryLocked(item) {
                    if recordInRecentHistory {
                        recordRecentNotificationLocked(item, batch: notifications)
                    }
                    logDecisionLocked("toast", "filtered", item: item, reason: "alreadyRead")
                    continue
                }
                if !isVIP && !settings.filterMode.allows(item.priority) {
                    // Retain a locked OS receipt for server correlation without starting a media request.
                    deferFilteredDeliveryLocked(item, settings: settings, category: "toast",
                                                allowAttachmentRequest: canPresent, requests: &enrichmentRequests)
                    continue
                }
            }

            if recordInRecentHistory {
                recordRecentNotificationLocked(item, batch: notifications)
            }

            if !canPresent {
                if origin != .replay, retainLockedSnoozedDeliveryLocked(item) {
                    let isWAPIParsedThread = item.recId == 0 && item.isThread && item.mediaKind == nil
                    if !isWAPIParsedThread, NotificationClassifier.shouldEnrich(item), let chId = item.channelId {
                        enrichmentRequests.append((item, chId))
                    }
                } else if origin == .enrichment || origin == .correlation {
                    // The pending receipt was consumed by confirmation. Retain it for unlock.
                    if upsertBannerLocked(item, to: &presentationEffects) != nil {
                        effects.append(.notifyActiveCountChanged(visibleCountLocked))
                    }
                } else {
                    logDecisionLocked("toast", "filtered", item: item, reason: "screenLocked")
                }
                continue
            }

            if origin != .replay, wakeMatchingBannerSnoozesLocked(item, to: &presentationEffects) {
                wokeSnoozed = true
            }

            let banner = upsertBannerLocked(
                item, userRequested: origin == .replay, deferCapacity: keepReplayBatch, to: &presentationEffects
            )
            let isWAPIParsedThread = (item.recId == 0 && item.isThread && item.mediaKind == nil)
            if !isWAPIParsedThread, NotificationClassifier.shouldEnrich(item), let chId = item.channelId {
                if banner == nil && origin == .delivery {
                    enqueuePendingEnrichmentLocked(item, awaitingAttachment: true)
                }
                enrichmentRequests.append((item, chId))
            }
            if item.priority.isHighPriority && !item.isTest {
                hasNonTestHighPriority = true
            }
            guard let banner else { continue }
            if origin == .replay {
                replayCandidates.append(item)
                if keepReplayBatch { replayBannerIDs.insert(banner.id) }
            }
            logger?.log("toast", "accepted", fields: item.acceptedLogFields(
                isDelivery: origin == .delivery,
                hasTitleCandidate: item.requiresRoomVerification && readSyncWatcher?.lookupChannelId(forTitle: item.title) != nil
            ))
            presentationEffects.append(.showBanner(banner))
        }

        let reclassified = boardDirty || !updatedBannerNotifications.isEmpty
        var filterEffects: [BoardEffect] = []
        if reclassified && settings.filterMode != .priorityAll {
            filterEffects = pruneStateForFilterLocked()
        }
        if canPresent, keepReplayBatch {
            enforceBannerCapacityLocked(preserving: replayBannerIDs, to: &effects)
        }

        if wokeSnoozed {
            let nextWake = rescheduleSnoozeWakeLocked()
            sortAndCapCardsLocked(effects: &effects)
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        for (reqItem, chId) in enrichmentRequests {
            effects.append(.requestAttachmentEnrichment(notification: reqItem, channelId: chId))
        }
        if !filterEffects.isEmpty {
            effects += filterEffects
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        guard canPresent else { return effects }
        if !_snapshot.isBannerStackHidden {
            for updated in updatedBannerNotifications {
                guard let current = bannerNotifications.first(where: { $0.id == updated.id }),
                      !presentationEffects.contains(where: {
                          if case .showBanner(let item) = $0 { return item.id == updated.id }
                          return false
                      }) else { continue }
                effects.append(.updateBanner(current))
            }
        }
        let replayAdmitted: Bool
        if origin == .replay {
            let admitted = commitReplayAdmissionLocked(replayCandidates, mode: .banner)
            replayAdmitted = !admitted.isEmpty
            hasNonTestHighPriority = admitted.contains { $0.priority.isHighPriority && !$0.isTest }
        } else {
            replayAdmitted = false
        }
        if !presentationEffects.isEmpty || wokeSnoozed {
            if _snapshot.isBannerStackHidden {
                effects.append(contentsOf: presentationEffects.filter {
                    if case .cancelCardSummary = $0 { return true }
                    return false
                })
                let reveal = replayAdmitted
                    || (origin == .delivery && !bypassFilter && presentationEffects.contains { effect in
                        guard case let .showBanner(item) = effect, !item.isTest else { return false }
                        return bannerNotifications.contains { $0.id == item.id }
                    })
                if reveal { effects.append(contentsOf: revealBannerStackLocked()) }
            } else {
                for effect in presentationEffects {
                    if case let .showBanner(item) = effect {
                        guard let current = bannerNotifications.first(where: { $0.id == item.id }) else { continue }
                        effects.append(.showBanner(current))
                    } else {
                        effects.append(effect)
                    }
                }
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        if hasNonTestHighPriority && origin != .correlation {
            appendHighPrioritySoundIfNeededLocked(isTest: false, settings: settings, to: &effects)
        }
        if recoveryNeeded { retryDueBannerSnoozesLocked(to: &effects) }
        return effects
    }

    @discardableResult
    public func setBannerStackHidden(_ hidden: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        guard _snapshot.displayMode == .banner, !_snapshot.isScreenLocked,
              hidden != _snapshot.isBannerStackHidden else { return [] }
        if !hidden { return revealBannerStackLocked() }
        guard !bannerNotifications.isEmpty else { return [] }
        _snapshot.isBannerStackHidden = true
        return [.dismissAllBanners]
    }

    func revealBannerStackLocked() -> [BoardEffect] {
        _snapshot.isBannerStackHidden = false
        return bannerNotifications.map(BoardEffect.showBanner)
    }

    // MARK: - Pin, Dismiss & Undo

    @discardableResult
    public func togglePin(cardId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        _snapshot.cards[idx].isPinned.toggle()
        if !_snapshot.cards[idx].isPinned { return applyFilterChangesLocked(retryBoardRecoveries: true) }
        sortAndCapCardsLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        return [.renderBoard(_snapshot)]
    }

    @discardableResult
    public func dismissCard(cardId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        let removed = _snapshot.cards.remove(at: idx)
        autoExpireGraceByCardId.removeValue(forKey: cardId)
        recordHandledMessagesLocked(removed.retainedMessages)
        logMessagesLocked(removed.retainedMessages, category: "board", event: "dismissed", reason: "user")
        archiveDismissedLocked(removed)
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        var effects: [BoardEffect] = []
        cancelInFlightSummaryIfNeededLocked(for: removed, to: &effects)
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        retryBoardRecoveriesLocked(to: &effects)
        return effects
    }

    @discardableResult
    public func dismissBanner(notificationId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let removed = removeBannerGroupLocked(containing: notificationId)
        guard !removed.isEmpty else { return [] }
        recordHandledMessagesLocked(removed)
        logMessagesLocked(removed, category: "toast", event: "dismissed", reason: "user")
        var effects: [BoardEffect] = []
        removeBoardCopiesLocked(removed, to: &effects)
        effects.append(contentsOf: removed.filter { $0.id != notificationId }.map { .dismissBanner($0.id) })
        retryDueBannerSnoozesLocked(to: &effects)
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        return effects
    }

    func removeBoardCopiesLocked(_ removed: [DoorayNotification], to effects: inout [BoardEffect]) {
        guard !_snapshot.cards.isEmpty else { return }
        var removedIds: Set<UUID> = []
        for message in removed { message.forEachReceipt { removedIds.insert($0.id) } }
        // A banner may also be on the board (e.g. after a snooze wake in banner mode).
        var cardsMutated = false
        for cIdx in _snapshot.cards.indices.reversed() {
            let before = _snapshot.cards[cIdx]
            guard _snapshot.cards[cIdx].removeReceipts(where: { _, receipt in removedIds.contains(receipt.id) }) else { continue }
            cardsMutated = true
            if _snapshot.cards[cIdx].retainedMessages.isEmpty {
                cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
                _snapshot.cards.remove(at: cIdx)
                autoExpireGraceByCardId.removeValue(forKey: before.id)
            } else {
                invalidateChangedSummaryLocked(for: before, at: cIdx, to: &effects)
            }
        }
        guard cardsMutated else { return }
        let settings = settingsStore.load()
        if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            effects.append(.renderBoard(_snapshot))
        }
    }

    @discardableResult
    public func dismissVisible() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        if settingsStore.load().displayMode == .dedicatedBoard {
            return clearBoardLocked(includePinned: false, retryRecoveries: true)
        }
        recordHandledMessagesLocked(bannerNotifications)
        logMessagesLocked(bannerNotifications, category: "toast", event: "dismissed", reason: "clearVisible")
        var effects: [BoardEffect] = []
        removeBoardCopiesLocked(bannerNotifications, to: &effects)
        bannerNotifications.removeAll()
        _snapshot.isBannerStackHidden = false
        effects.append(.dismissAllBanners)
        retryDueBannerSnoozesLocked(to: &effects)
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        return effects
    }

    @discardableResult
    public func clearBoard(includePinned: Bool = false) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return clearBoardLocked(includePinned: includePinned, retryRecoveries: true)
    }

    private func clearBoardLocked(includePinned: Bool, retryRecoveries: Bool) -> [BoardEffect] {
        let clearedWaitingBanners = _snapshot.displayMode == .dedicatedBoard && !bannerNotifications.isEmpty
        if clearedWaitingBanners {
            recordHandledMessagesLocked(bannerNotifications)
            logMessagesLocked(bannerNotifications, category: "board", event: "dismissed", reason: "clearBoard")
            bannerNotifications.removeAll()
            bannerAdmissionOrder.removeAll()
        }
        guard includePinned || _snapshot.cards.contains(where: { !$0.isPinned }) else {
            // Waiting banners can appear in Quick Control without contributing to the visible count.
            return clearedWaitingBanners ? [.notifyActiveCountChanged(visibleCountLocked)] : []
        }

        var effects: [BoardEffect] = []
        for card in _snapshot.cards where includePinned || !card.isPinned {
            autoExpireGraceByCardId.removeValue(forKey: card.id)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            recordHandledMessagesLocked(card.retainedMessages)
            logMessagesLocked(card.retainedMessages, category: "board", event: "dismissed", reason: "clearBoard")
        }
        for card in _snapshot.cards.reversed() where includePinned || !card.isPinned {
            archiveDismissedLocked(card)
        }
        if includePinned {
            _snapshot.cards.removeAll()
        } else {
            _snapshot.cards.removeAll { !$0.isPinned }
        }
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        if retryRecoveries { retryBoardRecoveriesLocked(to: &effects) }
        return effects
    }

    package func dismissActiveNotifications() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return dismissAllLocked(includeDeferred: false)
    }

    @discardableResult
    public func dismissAll() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return dismissAllLocked(includeDeferred: true)
    }

    private func dismissAllLocked(includeDeferred: Bool) -> [BoardEffect] {
        _snapshot.isBannerStackHidden = false

        if includeDeferred && !_snapshot.snoozedCards.isEmpty {
            for entry in _snapshot.snoozedCards {
                logMessagesLocked(entry.card.retainedMessages, category: "board", event: "dismissed", reason: "clearSnoozed")
            }
            _snapshot.snoozedCards.removeAll()
            _ = rescheduleSnoozeWakeLocked()
        }
        var effects = clearBoardLocked(includePinned: true, retryRecoveries: false).filter {
            if case .cancelCardSummary = $0 { return true }
            return false
        }
        if !bannerNotifications.isEmpty {
            recordHandledMessagesLocked(bannerNotifications)
            logMessagesLocked(bannerNotifications, category: "toast", event: "dismissed", reason: "clearAll")
            bannerNotifications.removeAll()
        }
        effects.append(.dismissAllBanners)
        if includeDeferred {
            pendingFilteredForEnrichment.removeAll()
            pendingFilteredOrder.removeAll()
            pausedArrivals.removeAll()
            updatePausedCatchUpSnapshotLocked()
            effects.append(.scheduleNextSnoozeWake(at: nil))
        }
        effects.append(.notifyActiveCountChanged(0))
        effects.append(.renderBoard(_snapshot))
        if !includeDeferred { retryDueSnoozesLocked(to: &effects) }
        return effects
    }

    @discardableResult
    public func dismissBotCards() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let targets = _snapshot.cards.filter { !$0.isPinned && $0.highestPriority == .bot }
        guard !targets.isEmpty else { return [] }
        var effects: [BoardEffect] = []
        for card in targets {
            autoExpireGraceByCardId.removeValue(forKey: card.id)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            recordHandledMessagesLocked(card.retainedMessages)
            logMessagesLocked(card.retainedMessages, category: "board", event: "dismissed", reason: "clearBots")
        }
        for card in targets.reversed() {
            archiveDismissedLocked(card)
        }
        _snapshot.cards.removeAll { !$0.isPinned && $0.highestPriority == .bot }
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        retryBoardRecoveriesLocked(to: &effects)
        return effects
    }

    @discardableResult
    public func restoreLastDismissed() -> (restoredTitle: String?, effects: [BoardEffect]) {
        lock.lock()
        defer { lock.unlock() }

        guard let first = _snapshot.dismissedHistory.first else { return (nil, []) }
        return restoreDismissedLocked(cardId: first.id)
    }

    @discardableResult
    public func restoreDismissed(cardId: UUID) -> (restoredTitle: String?, effects: [BoardEffect]) {
        lock.lock()
        defer { lock.unlock() }
        return restoreDismissedLocked(cardId: cardId)
    }

    private func restoreDismissedLocked(cardId: UUID) -> (restoredTitle: String?, effects: [BoardEffect]) {
        guard let idx = _snapshot.dismissedHistory.firstIndex(where: { $0.id == cardId }) else {
            return (nil, [])
        }
        let settings = settingsStore.load()
        let now = clock.now()
        let original = _snapshot.dismissedHistory[idx]
        var restored = original
        let separated = repartitionCardLocked(&restored, settings: settings)
        var effects: [BoardEffect] = []
        var recovered: Set<UUID> = []
        var blocked: [DoorayNotification] = []
        var targetId: UUID?
        for var partition in ([restored] + separated).reversed() {
            partition.retainedMessages.removeAll { message in
                !message.isTest && settings.isChannelMuted(message, at: now)
            }
            filterCardForUndoLocked(&partition, settings: settings)
            guard !partition.retainedMessages.isEmpty else { continue }
            guard let admitted = admitBoardRecoveryLocked(partition, preserving: recovered, to: &effects) else {
                blocked.append(contentsOf: partition.retainedMessages)
                continue
            }
            logMessagesLocked(partition.retainedMessages, category: "board", event: "dismissRestored", reason: "user")
            recovered.insert(admitted)
            targetId = admitted
        }
        if blocked.isEmpty {
            _snapshot.dismissedHistory.remove(at: idx)
        } else {
            guard targetId != nil else { return (nil, []) }
            // Keep only the unadmitted part of a history entry split by updated routing.
            var remaining = original
            remaining.retainedMessages = blocked
            sortAndCapMessagesLocked(in: &remaining)
            if let anchor = remaining.conversationAnchor {
                remaining.title = anchor.title
                remaining.channelId = anchor.conversationChannelId
            }
            clearCardSummary(&remaining)
            _snapshot.dismissedHistory[idx] = remaining
        }
        guard let targetId else { return (nil, [.renderBoard(_snapshot)]) }
        sortAndCapCardsLocked(effects: &effects)
        _snapshot.highlightedCardId = targetId
        _snapshot.pulseHighPriority = false
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        }
        effects.append(.renderBoard(_snapshot))
        return (original.title, effects)
    }
}
