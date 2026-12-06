import Foundation

// MARK: - Production BoardEngine State Machine

public struct HighPriorityMenuItem: Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let priority: PriorityTier
    public let snippet: String
}

public final class BoardEngine: BoardEngineProtocol, @unchecked Sendable {
    private let maxVisibleBanners = 4
    private let maxBoardCards = 30
    private let maxMessagesPerCard = 8
    private let maxDismissedHistory = 15
    private let maxHandledOrder = 2000
    private let maxRecentTitles = 15
    private let maxPendingFiltered = 100
    private let maxAttachmentCache = 500

    private let lock = NSRecursiveLock()
    private var _snapshot: BoardSnapshot

    private let clock: any ClockPort
    private let calendar: any CalendarPort
    private let settingsStore: any SettingsStorePort
    private let scheduler: any SchedulerPort
    private let deepLinkResolver: (any DeepLinkResolverPort)?
    private let workspace: (any WorkspacePort)?
    private let readSyncWatcher: (any ReadSyncWatcherPort)?
    private let logger: (any LoggerPort)?

    private var dailyCountDayKey: String = ""
    private var countedHandledMessageIds: Set<UUID> = []
    private var countedHandledMessageOrder: [UUID] = []
    private var attachmentCache: [UUID: NotificationAttachment] = [:]
    private var attachmentCacheOrder: [UUID] = []
    private var bannerNotifications: [DoorayNotification] = []
    private var pendingFilteredForEnrichment: [UUID: DoorayNotification] = [:]
    private var pendingFilteredOrder: [UUID] = []
    private var autoExpireGraceByCardId: [UUID: Date] = [:]
    private var _recentTitles: [String] = []
    private var latestNotification: DoorayNotification?
    private var lastSoundDate: Date = .distantPast
    private var snoozeWakeToken: (any SchedulerToken)?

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

    public var snapshot: BoardSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return _snapshot
    }

    public var recentTitles: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _recentTitles
    }

    public var visibleCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return visibleCountLocked
    }

    public var visibleHighPriorityCount: Int {
        lock.lock()
        defer { lock.unlock() }
        if _snapshot.displayMode == .dedicatedBoard {
            return _snapshot.cards.filter { $0.highestPriority.isHighPriority }.count
        }
        return bannerNotifications.filter { $0.priority.isHighPriority }.count
    }

    public var totalHighPriorityRoomCount: Int {
        lock.lock()
        defer { lock.unlock() }
        if _snapshot.displayMode == .dedicatedBoard {
            return _snapshot.cards.filter { $0.highestPriority.isHighPriority }.count
        }
        return bannerNotifications.filter { $0.priority.isHighPriority }.count
    }

    public var hasLatestNotification: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latestNotification != nil
    }

    public var activeHighPriorityItems: [HighPriorityMenuItem] {
        lock.lock()
        defer { lock.unlock() }
        if _snapshot.displayMode == .dedicatedBoard {
            return _snapshot.cards
                .filter { $0.highestPriority.isHighPriority }
                .prefix(8)
                .map { card in
                    let latest = card.messages.first
                    let snippet = latest?.cleanBody.replacingOccurrences(of: "\n", with: " ") ?? ""
                    return HighPriorityMenuItem(
                        id: card.id,
                        title: card.title,
                        priority: card.highestPriority,
                        snippet: snippet
                    )
                }
        }
        return bannerNotifications
            .reversed()
            .filter { $0.priority.isHighPriority }
            .prefix(8)
            .map { notif in
                HighPriorityMenuItem(
                    id: notif.id,
                    title: notif.title,
                    priority: notif.priority,
                    snippet: notif.cleanBody.replacingOccurrences(of: "\n", with: " ")
                )
            }
    }

    public init(
        clock: any ClockPort,
        calendar: any CalendarPort,
        settingsStore: any SettingsStorePort,
        scheduler: any SchedulerPort,
        deepLinkResolver: (any DeepLinkResolverPort)? = nil,
        workspace: (any WorkspacePort)? = nil,
        readSyncWatcher: (any ReadSyncWatcherPort)? = nil,
        logger: (any LoggerPort)? = nil
    ) {
        self.clock = clock
        self.calendar = calendar
        self.settingsStore = settingsStore
        self.scheduler = scheduler
        self.deepLinkResolver = deepLinkResolver
        self.workspace = workspace
        self.readSyncWatcher = readSyncWatcher
        self.logger = logger
        let settings = settingsStore.load()
        self._snapshot = BoardSnapshot(
            displayMode: settings.displayMode,
            isBoardHidden: settings.isBoardHidden
        )
    }

    deinit {
        snoozeWakeToken?.cancel()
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

        guard !notifications.isEmpty else { return [] }

        let settings = settingsStore.load()
        let now = clock.now()
        _snapshot.displayMode = settings.displayMode
        _snapshot.isBoardHidden = settings.isBoardHidden

        if !bypassFilter && settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
            logger?.log("[app] paused; ignoring \(notifications.count) notification(s)")
            return []
        }

        if settings.displayMode != .dedicatedBoard {
            return showBannerBatchLocked(notifications, settings: settings, now: now, bypassFilter: bypassFilter)
        }

        var acceptedCount = 0
        var lastTargetCardId: UUID?
        var anyHighPriority = false
        var hasNonTestHighPriority = false
        var wokeSnoozed = false
        var enrichmentRequests: [(DoorayNotification, String)] = []

        for raw in notifications {
            recordRecentTitleLocked(raw.title)
            var item = resolveChannelIdIfMissingLocked(raw, settings: settings)

            if !bypassFilter {
                if let readSyncWatcher,
                   readSyncWatcher.isAlreadyRead(channelId: item.channelId, title: item.title, deliveredDate: item.deliveredDate) {
                    logger?.log("[app] skipped already-read delayed alert title='\(item.title)'")
                    continue
                }
                if settings.hiddenChannelTitles.contains(item.title) {
                    logger?.log("[board] muted title='\(item.title)'; skipping")
                    continue
                }
                if settings.filterMode == .dmAndMentionOnly && !item.priority.isHighPriority {
                    if canQueueForMentionPromotionLocked(item, settings: settings),
                       let chId = item.channelId {
                        enqueuePendingEnrichmentLocked(item)
                        enrichmentRequests.append((item, chId))
                    } else {
                        logger?.log("[board] filtered out (\(item.priority.logLabel)) title='\(item.title)'")
                    }
                    continue
                }
            }

            if item.attachment == nil, let cachedAtt = attachmentCache[item.id] {
                item.attachment = cachedAtt
            } else if let att = item.attachment {
                cacheAttachmentLocked(att, for: item.id)
            }
            latestNotification = item

            if wakeMatchingSnoozedCardIfNeededLocked(channelId: item.channelId, title: item.title) {
                wokeSnoozed = true
            }

            let (cardId, _) = upsertBoardNotificationLocked(item, rule: settings.mentionRule)
            acceptedCount += 1
            lastTargetCardId = cardId
            if item.priority.isHighPriority {
                anyHighPriority = true
                if !item.isTest {
                    hasNonTestHighPriority = true
                }
            }
            if NotificationClassifier.shouldEnrich(item), let chId = item.channelId {
                enrichmentRequests.append((item, chId))
            }
        }

        var effects: [BoardEffect] = []
        if wokeSnoozed {
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        for (reqItem, chId) in enrichmentRequests {
            effects.append(.requestAttachmentEnrichment(notification: reqItem, channelId: chId))
        }

        guard acceptedCount > 0 else { return effects }

        bannerNotifications.removeAll()
        sortAndCapCardsLocked()
        _snapshot.highlightedCardId = lastTargetCardId
        _snapshot.pulseHighPriority = anyHighPriority

        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        if hasNonTestHighPriority {
            appendHighPrioritySoundIfNeededLocked(isTest: false, settings: settings, now: now, to: &effects)
        }
        if !_snapshot.isScreenLocked && !settings.isBoardHidden {
            logger?.log("[board] groups=\(_snapshot.cards.count) msgs=\(acceptedCount) prio=\(latestNotification?.priority.logLabel ?? "unknown") title='\(latestNotification?.title ?? "")'")
            effects.append(.renderBoard(_snapshot))
        }
        return effects
    }

    private func showBannerBatchLocked(
        _ notifications: [DoorayNotification],
        settings: SettingsSnapshot,
        now: Date,
        bypassFilter: Bool
    ) -> [BoardEffect] {
        guard !_snapshot.isScreenLocked else { return [] }
        var effects: [BoardEffect] = []
        var acceptedCount = 0
        var wokeSnoozed = false
        var hasNonTestHighPriority = false
        var enrichmentRequests: [(DoorayNotification, String)] = []
        var bannerItems: [DoorayNotification] = []

        for raw in notifications {
            recordRecentTitleLocked(raw.title)
            var item = resolveChannelIdIfMissingLocked(raw, settings: settings)

            if !bypassFilter {
                if let readSyncWatcher,
                   readSyncWatcher.isAlreadyRead(channelId: item.channelId, title: item.title, deliveredDate: item.deliveredDate) {
                    continue
                }
                if settings.hiddenChannelTitles.contains(item.title) {
                    logger?.log("[toast] muted title='\(item.title)'; skipping")
                    continue
                }
                if settings.filterMode == .dmAndMentionOnly && !item.priority.isHighPriority {
                    if canQueueForMentionPromotionLocked(item, settings: settings),
                       let chId = item.channelId {
                        enqueuePendingEnrichmentLocked(item)
                        enrichmentRequests.append((item, chId))
                    } else {
                        logger?.log("[toast] filtered out (\(item.priority.logLabel)) title='\(item.title)'")
                    }
                    continue
                }
            }

            if item.attachment == nil, let cachedAtt = attachmentCache[item.id] {
                item.attachment = cachedAtt
            } else if let att = item.attachment {
                cacheAttachmentLocked(att, for: item.id)
            }
            latestNotification = item

            if wakeMatchingSnoozedCardIfNeededLocked(channelId: item.channelId, title: item.title) {
                wokeSnoozed = true
            }

            acceptedCount += 1
            if item.priority.isHighPriority && !item.isTest {
                hasNonTestHighPriority = true
            }
            if NotificationClassifier.shouldEnrich(item), let chId = item.channelId {
                enrichmentRequests.append((item, chId))
            }

            upsertBannerLocked(item)
            bannerItems.append(item)
        }

        if wokeSnoozed {
            let nextWake = rescheduleSnoozeWakeLocked()
            sortAndCapCardsLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        for (reqItem, chId) in enrichmentRequests {
            effects.append(.requestAttachmentEnrichment(notification: reqItem, channelId: chId))
        }
        guard acceptedCount > 0 else { return effects }

        for banner in bannerItems {
            effects.append(.showBanner(banner))
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        if hasNonTestHighPriority {
            appendHighPrioritySoundIfNeededLocked(isTest: false, settings: settings, now: now, to: &effects)
        }
        return effects
    }

    // MARK: - Pin, Dismiss & Undo

    @discardableResult
    public func togglePin(cardId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        _snapshot.cards[idx].isPinned.toggle()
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
        recordHandledMessagesLocked(removed.messages)
        archiveDismissedLocked(removed)
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        return [.notifyActiveCountChanged(visibleCountLocked), .renderBoard(_snapshot)]
    }

    @discardableResult
    public func dismissBanner(notificationId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let idx = bannerNotifications.firstIndex(where: { $0.id == notificationId }) else { return [] }
        let removed = bannerNotifications.remove(at: idx)
        recordHandledMessagesLocked([removed])
        return [.notifyActiveCountChanged(visibleCountLocked)]
    }

    @discardableResult
    public func dismissVisible() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        if settingsStore.load().displayMode == .dedicatedBoard {
            return clearBoardLocked(includePinned: false)
        }
        recordHandledMessagesLocked(bannerNotifications)
        bannerNotifications.removeAll()
        return [.dismissAllBanners, .notifyActiveCountChanged(0)]
    }

    @discardableResult
    public func clearBoard(includePinned: Bool = false) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return clearBoardLocked(includePinned: includePinned)
    }

    private func clearBoardLocked(includePinned: Bool) -> [BoardEffect] {
        let hasUnpinned = _snapshot.cards.contains { !$0.isPinned }
        if !includePinned && hasUnpinned {
            for card in _snapshot.cards where !card.isPinned {
                recordHandledMessagesLocked(card.messages)
            }
            for card in _snapshot.cards.reversed() where !card.isPinned {
                archiveDismissedLocked(card)
            }
            _snapshot.cards.removeAll { !$0.isPinned }
        } else {
            for card in _snapshot.cards {
                recordHandledMessagesLocked(card.messages)
            }
            for card in _snapshot.cards.reversed() {
                archiveDismissedLocked(card)
            }
            _snapshot.cards.removeAll()
        }
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        return [.notifyActiveCountChanged(visibleCountLocked), .renderBoard(_snapshot)]
    }

    @discardableResult
    public func dismissAll() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        if !_snapshot.snoozedCards.isEmpty {
            _snapshot.snoozedCards.removeAll()
            _ = rescheduleSnoozeWakeLocked()
        }
        _ = clearBoardLocked(includePinned: true)
        if !bannerNotifications.isEmpty {
            recordHandledMessagesLocked(bannerNotifications)
            bannerNotifications.removeAll()
        }
        return [
            .dismissAllBanners,
            .scheduleNextSnoozeWake(at: nil),
            .notifyActiveCountChanged(0),
            .renderBoard(_snapshot),
        ]
    }

    @discardableResult
    public func dismissBotCards() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let targets = _snapshot.cards.filter { !$0.isPinned && $0.highestPriority == .bot }
        guard !targets.isEmpty else { return [] }
        for card in targets {
            recordHandledMessagesLocked(card.messages)
        }
        for card in targets.reversed() {
            archiveDismissedLocked(card)
        }
        _snapshot.cards.removeAll { !$0.isPinned && $0.highestPriority == .bot }
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        return [.notifyActiveCountChanged(visibleCountLocked), .renderBoard(_snapshot)]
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
        let restored = _snapshot.dismissedHistory.remove(at: idx)
        let targetId = mergeRestoredOrWokenCardLocked(restored)
        sortAndCapCardsLocked()
        _snapshot.highlightedCardId = targetId
        _snapshot.pulseHighPriority = false
        return (restored.title, [.notifyActiveCountChanged(visibleCountLocked), .renderBoard(_snapshot)])
    }

    // MARK: - Snooze & Wake

    @discardableResult
    public func snoozeCard(cardId: UUID, duration: TimeInterval) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        var card = _snapshot.cards.remove(at: idx)
        let wakeAt = clock.now().addingTimeInterval(max(60, duration))

        if let existingIdx = _snapshot.snoozedCards.firstIndex(where: { entry in
            if entry.card.id == card.id { return true }
            if let chId = card.channelId, !chId.isEmpty,
               let entryChId = entry.card.channelId, !entryChId.isEmpty {
                return entryChId == chId
            }
            return (entry.card.channelId == nil || entry.card.channelId?.isEmpty == true
                    || card.channelId == nil || card.channelId?.isEmpty == true)
                && ChannelTitleMatcher.titlesMatch(entry.card.title, card.title)
        }) {
            let existing = _snapshot.snoozedCards.remove(at: existingIdx).card
            mergeCardData(into: &card, from: existing, updateTitleFromLatest: false)
        }

        _snapshot.snoozedCards.append(SnoozedCard(card: card, wakeAt: wakeAt))
        _snapshot.snoozedCards.sort { $0.wakeAt < $1.wakeAt }
        let nextWake = rescheduleSnoozeWakeLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        return [
            .notifyActiveCountChanged(visibleCountLocked),
            .scheduleNextSnoozeWake(at: nextWake),
            .renderBoard(_snapshot),
        ]
    }

    @discardableResult
    public func wakeSnoozedCard(cardId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let idx = _snapshot.snoozedCards.firstIndex(where: { $0.id == cardId || $0.card.id == cardId }) else {
            return []
        }
        let entry = _snapshot.snoozedCards.remove(at: idx)
        let targetId = mergeRestoredOrWokenCardLocked(entry.card)
        let nextWake = rescheduleSnoozeWakeLocked()
        sortAndCapCardsLocked()

        let settings = settingsStore.load()
        _snapshot.displayMode = settings.displayMode
        var effects: [BoardEffect] = [.scheduleNextSnoozeWake(at: nextWake)]

        if settings.displayMode == .dedicatedBoard {
            _snapshot.highlightedCardId = targetId
            _snapshot.pulseHighPriority = entry.card.highestPriority.isHighPriority
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
            if !_snapshot.isScreenLocked, let latestMsg = entry.card.messages.first {
                upsertBannerLocked(latestMsg)
                effects.append(.showBanner(latestMsg))
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    @discardableResult
    public func wakeAllSnoozedCards() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard !_snapshot.snoozedCards.isEmpty else { return [] }
        let all = _snapshot.snoozedCards
        _snapshot.snoozedCards.removeAll()
        let nextWake = rescheduleSnoozeWakeLocked()
        for entry in all {
            _ = mergeRestoredOrWokenCardLocked(entry.card)
        }
        sortAndCapCardsLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false

        let settings = settingsStore.load()
        _snapshot.displayMode = settings.displayMode
        var effects: [BoardEffect] = [.scheduleNextSnoozeWake(at: nextWake)]

        if settings.displayMode == .dedicatedBoard {
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
            if !_snapshot.isScreenLocked {
                for entry in all {
                    if let latestMsg = entry.card.messages.first {
                        upsertBannerLocked(latestMsg)
                        effects.append(.showBanner(latestMsg))
                    }
                }
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    @discardableResult
    public func wakeDueSnoozedCards() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return wakeDueSnoozedCardsLocked()
    }

    private func wakeDueSnoozedCardsLocked() -> [BoardEffect] {
        guard !_snapshot.isScreenLocked else { return [] }
        let now = clock.now()
        guard !_snapshot.snoozedCards.isEmpty else {
            _ = rescheduleSnoozeWakeLocked()
            return []
        }
        let due = _snapshot.snoozedCards.filter { $0.wakeAt <= now }
        guard !due.isEmpty else {
            _ = rescheduleSnoozeWakeLocked()
            return []
        }
        _snapshot.snoozedCards.removeAll { $0.wakeAt <= now }
        let nextWake = rescheduleSnoozeWakeLocked()

        var lastId: UUID?
        var anyHighPriority = false
        for entry in due {
            lastId = mergeRestoredOrWokenCardLocked(entry.card)
            if entry.card.highestPriority.isHighPriority {
                anyHighPriority = true
            }
        }
        sortAndCapCardsLocked()

        let settings = settingsStore.load()
        _snapshot.displayMode = settings.displayMode
        var effects: [BoardEffect] = [.scheduleNextSnoozeWake(at: nextWake)]

        if settings.displayMode == .dedicatedBoard {
            _snapshot.highlightedCardId = lastId
            _snapshot.pulseHighPriority = anyHighPriority
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
            if !_snapshot.isScreenLocked {
                for entry in due {
                    if let latestMsg = entry.card.messages.first {
                        upsertBannerLocked(latestMsg)
                        effects.append(.showBanner(latestMsg))
                    }
                }
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    // MARK: - Channel Backfill & Attachment Enrichment

    public func cachedAttachment(forNotificationId id: UUID) -> NotificationAttachment? {
        lock.lock()
        defer { lock.unlock() }

        for card in _snapshot.cards {
            if let att = card.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        for entry in _snapshot.snoozedCards {
            if let att = entry.card.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        if let att = bannerNotifications.first(where: { $0.id == id })?.attachment {
            return att
        }
        for card in _snapshot.dismissedHistory {
            if let att = card.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        return attachmentCache[id]
    }

    @discardableResult
    public func backfillChannelId(title: String, channelId: String) -> (backfilled: [DoorayNotification], effects: [BoardEffect]) {
        lock.lock()
        defer { lock.unlock() }

        guard !channelId.isEmpty else { return ([], []) }

        var backfilled: [DoorayNotification] = []
        var boardUpdated = false

        for i in _snapshot.cards.indices where !_snapshot.cards[i].containsOnlyTest {
            if _snapshot.cards[i].channelId == nil && ChannelTitleMatcher.titlesMatch(_snapshot.cards[i].title, title) {
                _snapshot.cards[i].channelId = channelId
                for j in _snapshot.cards[i].messages.indices where _snapshot.cards[i].messages[j].channelId == nil {
                    _snapshot.cards[i].messages[j].channelId = channelId
                    backfilled.append(_snapshot.cards[i].messages[j])
                }
                boardUpdated = true
            }
        }

        for i in _snapshot.snoozedCards.indices where !_snapshot.snoozedCards[i].card.containsOnlyTest {
            if _snapshot.snoozedCards[i].card.channelId == nil && ChannelTitleMatcher.titlesMatch(_snapshot.snoozedCards[i].card.title, title) {
                _snapshot.snoozedCards[i].card.channelId = channelId
                for j in _snapshot.snoozedCards[i].card.messages.indices where _snapshot.snoozedCards[i].card.messages[j].channelId == nil {
                    _snapshot.snoozedCards[i].card.messages[j].channelId = channelId
                    backfilled.append(_snapshot.snoozedCards[i].card.messages[j])
                }
            }
        }

        for i in bannerNotifications.indices where !bannerNotifications[i].isTest {
            if bannerNotifications[i].channelId == nil && ChannelTitleMatcher.titlesMatch(bannerNotifications[i].title, title) {
                bannerNotifications[i].channelId = channelId
                backfilled.append(bannerNotifications[i])
            }
        }

        if var latest = latestNotification, !latest.isTest, latest.channelId == nil, ChannelTitleMatcher.titlesMatch(latest.title, title) {
            latest.channelId = channelId
            latestNotification = latest
        }

        var effects: [BoardEffect] = []
        if boardUpdated {
            mergeCardsWithSameChannelIdLocked()
            sortAndCapCardsLocked()
            _snapshot.highlightedCardId = nil
            _snapshot.pulseHighPriority = false
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            if settingsStore.load().displayMode == .dedicatedBoard && !_snapshot.isScreenLocked {
                effects.append(.renderBoard(_snapshot))
            }
        }

        for item in backfilled where NotificationClassifier.shouldEnrich(item) {
            effects.append(.requestAttachmentEnrichment(notification: item, channelId: channelId))
        }
        return (backfilled, effects)
    }

    @discardableResult
    public func applyAttachment(
        notificationId: UUID,
        attachment: NotificationAttachment
    ) -> (applied: Bool, effects: [BoardEffect]) {
        lock.lock()
        defer { lock.unlock() }

        guard attachment.hasContent else {
            pendingFilteredForEnrichment.removeValue(forKey: notificationId)
            pendingFilteredOrder.removeAll { $0 == notificationId }
            return (false, [])
        }

        let settings = settingsStore.load()
        let now = clock.now()
        let combined = [attachment.title ?? "", attachment.text ?? ""].joined(separator: "\n")
        let mentionsUser = NotificationClassifier.containsMentionKeyword(in: combined, rule: settings.mentionRule)

        if latestNotification?.id == notificationId {
            latestNotification?.attachment = attachment
            if latestNotification?.priority != .mention && mentionsUser {
                latestNotification?.priority = .mention
            }
        }
        updateAttachmentInDismissedHistoryLocked(notificationId: notificationId, attachment: attachment, mentionsUser: mentionsUser)

        // 1. Active board cards
        for cIdx in _snapshot.cards.indices {
            if let mIdx = _snapshot.cards[cIdx].messages.firstIndex(where: { $0.id == notificationId }) {
                cacheAttachmentLocked(attachment, for: notificationId)
                let upgradedToMention = attachAndPromoteLocked(
                    &_snapshot.cards[cIdx].messages[mIdx],
                    attachment: attachment,
                    mentionsUser: mentionsUser
                )
                let updatedMsg = _snapshot.cards[cIdx].messages[mIdx]
                if let bIdx = bannerNotifications.firstIndex(where: { $0.id == notificationId }) {
                    bannerNotifications[bIdx] = updatedMsg
                }
                let isTest = updatedMsg.isTest
                let cardId = _snapshot.cards[cIdx].id
                sortAndCapCardsLocked()
                _snapshot.highlightedCardId = upgradedToMention ? cardId : nil
                _snapshot.pulseHighPriority = upgradedToMention

                var effects: [BoardEffect] = []
                if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked {
                    effects.append(.renderBoard(_snapshot))
                } else if settings.displayMode != .dedicatedBoard, !_snapshot.isScreenLocked,
                          bannerNotifications.contains(where: { $0.id == notificationId }) {
                    effects.append(.showBanner(updatedMsg))
                }
                if upgradedToMention {
                    effects.append(.notifyPromotedToMention)
                    appendHighPrioritySoundIfNeededLocked(isTest: isTest, settings: settings, now: now, to: &effects)
                }
                return (true, effects)
            }
        }

        // 2. Snoozed cards
        for sIdx in _snapshot.snoozedCards.indices {
            if let mIdx = _snapshot.snoozedCards[sIdx].card.messages.firstIndex(where: { $0.id == notificationId }) {
                cacheAttachmentLocked(attachment, for: notificationId)
                let upgradedToMention = attachAndPromoteLocked(
                    &_snapshot.snoozedCards[sIdx].card.messages[mIdx],
                    attachment: attachment,
                    mentionsUser: mentionsUser
                )
                let promotedMsg = _snapshot.snoozedCards[sIdx].card.messages[mIdx]
                let isTest = promotedMsg.isTest

                var effects: [BoardEffect] = []
                if upgradedToMention {
                    let entry = _snapshot.snoozedCards.remove(at: sIdx)
                    let nextWake = rescheduleSnoozeWakeLocked()
                    let wokenId = mergeRestoredOrWokenCardLocked(entry.card)
                    sortAndCapCardsLocked()
                    effects.append(.scheduleNextSnoozeWake(at: nextWake))
                    if settings.displayMode == .dedicatedBoard {
                        _snapshot.highlightedCardId = wokenId
                        _snapshot.pulseHighPriority = true
                        if !_snapshot.isScreenLocked {
                            effects.append(.renderBoard(_snapshot))
                        }
                    } else if !_snapshot.isScreenLocked {
                        upsertBannerLocked(promotedMsg)
                        effects.append(.showBanner(promotedMsg))
                    }
                    effects.append(.notifyActiveCountChanged(visibleCountLocked))
                    effects.append(.notifyPromotedToMention)
                    appendHighPrioritySoundIfNeededLocked(isTest: isTest, settings: settings, now: now, to: &effects)
                }
                return (true, effects)
            }
        }

        // 3. Active banner notifications
        if let bIdx = bannerNotifications.firstIndex(where: { $0.id == notificationId }) {
            cacheAttachmentLocked(attachment, for: notificationId)
            let upgradedToMention = attachAndPromoteLocked(
                &bannerNotifications[bIdx],
                attachment: attachment,
                mentionsUser: mentionsUser
            )
            let updated = bannerNotifications[bIdx]
            var effects: [BoardEffect] = []
            if !_snapshot.isScreenLocked {
                effects.append(.showBanner(updated))
            }
            if upgradedToMention {
                effects.append(.notifyPromotedToMention)
                appendHighPrioritySoundIfNeededLocked(isTest: updated.isTest, settings: settings, now: now, to: &effects)
            }
            return (true, effects)
        }

        // 4. Filtered dmAndMentionOnly pending enrichment promotion
        if var pending = pendingFilteredForEnrichment.removeValue(forKey: notificationId) {
            pendingFilteredOrder.removeAll { $0 == notificationId }
            cacheAttachmentLocked(attachment, for: notificationId)
            if mentionsUser {
                pending.attachment = attachment
                pending.priority = .mention
                var effects = showBatch([pending], bypassFilter: false)
                let accepted = _snapshot.cards.contains(where: { card in
                    card.messages.contains(where: { $0.id == pending.id })
                }) || bannerNotifications.contains(where: { $0.id == pending.id })
                if accepted {
                    effects.append(.notifyPromotedToMention)
                }
                return (accepted, effects)
            }
            return (false, [])
        }

        return (false, [])
    }

    // MARK: - Read Sync, Filtering, Reclassification & Auto-Expire

    @discardableResult
    public func markChannelRead(channelId: String, knownTitles: Set<String>) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let matchesKnownTitle: (String) -> Bool = { cardTitle in
            knownTitles.contains(where: { ChannelTitleMatcher.titlesMatch(cardTitle, $0) })
        }
        let matchesCard: (ChannelCard) -> Bool = { card in
            card.channelId == channelId
                || (card.channelId == nil && !card.containsOnlyTest && matchesKnownTitle(card.title))
        }

        let removedCards = _snapshot.cards.filter(matchesCard)
        for card in removedCards {
            recordHandledMessagesLocked(card.messages)
        }
        let beforeBoard = _snapshot.cards.count
        _snapshot.cards.removeAll(where: matchesCard)
        let removedBoard = beforeBoard - _snapshot.cards.count

        let removedSnoozedEntries = _snapshot.snoozedCards.filter { matchesCard($0.card) }
        for entry in removedSnoozedEntries {
            recordHandledMessagesLocked(entry.card.messages)
        }
        let beforeSnoozed = _snapshot.snoozedCards.count
        _snapshot.snoozedCards.removeAll { matchesCard($0.card) }
        let removedSnoozed = beforeSnoozed - _snapshot.snoozedCards.count

        let matchesNotification: (DoorayNotification) -> Bool = { notif in
            notif.channelId == channelId
                || (notif.channelId == nil && !notif.isTest && matchesKnownTitle(notif.title))
        }
        let matchingBanners = bannerNotifications.filter(matchesNotification)
        if !matchingBanners.isEmpty {
            recordHandledMessagesLocked(matchingBanners)
            bannerNotifications.removeAll(where: matchesNotification)
        }

        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter { _, notif in
            !matchesNotification(notif)
        }
        pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }

        var effects: [BoardEffect] = []
        if removedSnoozed > 0 {
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        if removedBoard > 0 || removedSnoozed > 0 || !matchingBanners.isEmpty {
            _snapshot.highlightedCardId = nil
            _snapshot.pulseHighPriority = false
            logger?.log("[board] auto-dismissed \(removedBoard) read group(s) for channel \(channelId) (remaining=\(_snapshot.cards.count))")
            for removedBanner in matchingBanners {
                effects.append(.dismissBanner(removedBanner.id))
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            if settingsStore.load().displayMode == .dedicatedBoard {
                effects.append(.renderBoard(_snapshot))
            }
        }
        return effects
    }

    @discardableResult
    public func markAllRead(includeTest: Bool = false) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let beforeBoard = _snapshot.cards.count
        var removedMessages = 0
        for idx in _snapshot.cards.indices {
            let toRemove = _snapshot.cards[idx].messages.filter { includeTest || !$0.isTest }
            recordHandledMessagesLocked(toRemove)
            let beforeMsgs = _snapshot.cards[idx].messages.count
            _snapshot.cards[idx].messages.removeAll { includeTest || !$0.isTest }
            removedMessages += (beforeMsgs - _snapshot.cards[idx].messages.count)
        }
        _snapshot.cards.removeAll { $0.messages.isEmpty }
        let removedBoard = beforeBoard - _snapshot.cards.count

        let beforeSnoozed = _snapshot.snoozedCards.count
        for idx in _snapshot.snoozedCards.indices {
            let toRemove = _snapshot.snoozedCards[idx].card.messages.filter { includeTest || !$0.isTest }
            recordHandledMessagesLocked(toRemove)
            let beforeMsgs = _snapshot.snoozedCards[idx].card.messages.count
            _snapshot.snoozedCards[idx].card.messages.removeAll { includeTest || !$0.isTest }
            removedMessages += (beforeMsgs - _snapshot.snoozedCards[idx].card.messages.count)
        }
        _snapshot.snoozedCards.removeAll { $0.card.messages.isEmpty }
        let removedSnoozed = beforeSnoozed - _snapshot.snoozedCards.count

        let matchingBanners = bannerNotifications.filter { includeTest || !$0.isTest }
        if !matchingBanners.isEmpty {
            recordHandledMessagesLocked(matchingBanners)
            bannerNotifications.removeAll { includeTest || !$0.isTest }
        }

        if includeTest {
            pendingFilteredForEnrichment.removeAll()
            pendingFilteredOrder.removeAll()
        } else {
            pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter { $0.value.isTest }
            pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }
        }

        var effects: [BoardEffect] = []
        if removedSnoozed > 0 {
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        if removedMessages > 0 || removedBoard > 0 || removedSnoozed > 0 || !matchingBanners.isEmpty {
            sortAndCapCardsLocked()
            _snapshot.highlightedCardId = nil
            _snapshot.pulseHighPriority = false
            let mode = settingsStore.load().displayMode
            if mode != .dedicatedBoard || !matchingBanners.isEmpty {
                if bannerNotifications.isEmpty {
                    effects.append(.dismissAllBanners)
                } else {
                    for removedBanner in matchingBanners {
                        effects.append(.dismissBanner(removedBanner.id))
                    }
                }
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            if mode == .dedicatedBoard {
                effects.append(.renderBoard(_snapshot))
            }
        }
        return effects
    }

    @discardableResult
    public func hideChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        _ = settingsStore.update { $0.hiddenChannelTitles.insert(title) }
        _snapshot.cards.removeAll { $0.title == title }

        let beforeSnoozed = _snapshot.snoozedCards.count
        _snapshot.snoozedCards.removeAll { $0.card.title == title }
        let snoozedChanged = _snapshot.snoozedCards.count != beforeSnoozed

        let removedBanners = bannerNotifications.filter { $0.title == title }
        bannerNotifications.removeAll { $0.title == title }
        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter { $0.value.title != title }
        pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }

        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false

        var effects: [BoardEffect] = []
        if snoozedChanged {
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        for removedBanner in removedBanners {
            effects.append(.dismissBanner(removedBanner.id))
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        return effects
    }

    @discardableResult
    public func applyFilterChanges() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return applyFilterChangesLocked()
    }

    private func applyFilterChangesLocked() -> [BoardEffect] {
        let settings = settingsStore.load()
        var effects: [BoardEffect] = []

        if settings.filterMode == .dmAndMentionOnly {
            var filtered: [ChannelCard] = []
            var removedOriginals: [ChannelCard] = []
            for var card in _snapshot.cards {
                if card.isPinned {
                    filtered.append(card)
                    continue
                }
                let original = card
                card.messages.removeAll { !$0.priority.isHighPriority && !$0.isTest }
                if card.messages.isEmpty {
                    removedOriginals.append(original)
                } else {
                    filtered.append(card)
                }
            }
            for original in removedOriginals.reversed() {
                archiveDismissedLocked(original)
            }
            _snapshot.cards = filtered

            var filteredSnoozed: [SnoozedCard] = []
            var snoozedChanged = false
            for var entry in _snapshot.snoozedCards {
                if entry.card.isPinned {
                    filteredSnoozed.append(entry)
                    continue
                }
                let beforeCount = entry.card.messages.count
                entry.card.messages.removeAll { !$0.priority.isHighPriority && !$0.isTest }
                if entry.card.messages.count != beforeCount {
                    snoozedChanged = true
                }
                if !entry.card.messages.isEmpty {
                    filteredSnoozed.append(entry)
                }
            }
            if snoozedChanged {
                _snapshot.snoozedCards = filteredSnoozed
                let nextWake = rescheduleSnoozeWakeLocked()
                effects.append(.scheduleNextSnoozeWake(at: nextWake))
            }

            let removedBanners = bannerNotifications.filter { !$0.priority.isHighPriority && !$0.isTest }
            if !removedBanners.isEmpty {
                bannerNotifications.removeAll { !$0.priority.isHighPriority && !$0.isTest }
                for removedBanner in removedBanners {
                    effects.append(.dismissBanner(removedBanner.id))
                }
            }
        }

        sortAndCapCardsLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        return effects
    }

    @discardableResult
    public func reclassifyAll() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let rule = settingsStore.load().mentionRule
        for cIdx in _snapshot.cards.indices {
            for mIdx in _snapshot.cards[cIdx].messages.indices {
                _snapshot.cards[cIdx].messages[mIdx] = reclassifyNotification(_snapshot.cards[cIdx].messages[mIdx], rule: rule)
            }
        }
        for sIdx in _snapshot.snoozedCards.indices {
            for mIdx in _snapshot.snoozedCards[sIdx].card.messages.indices {
                _snapshot.snoozedCards[sIdx].card.messages[mIdx] = reclassifyNotification(
                    _snapshot.snoozedCards[sIdx].card.messages[mIdx],
                    rule: rule
                )
            }
        }
        var changedBannerIds: Set<UUID> = []
        for bIdx in bannerNotifications.indices {
            let oldPriority = bannerNotifications[bIdx].priority
            let updated = reclassifyNotification(bannerNotifications[bIdx], rule: rule)
            bannerNotifications[bIdx] = updated
            if updated.priority != oldPriority {
                changedBannerIds.insert(updated.id)
            }
        }
        for hIdx in _snapshot.dismissedHistory.indices {
            for mIdx in _snapshot.dismissedHistory[hIdx].messages.indices {
                _snapshot.dismissedHistory[hIdx].messages[mIdx] = reclassifyNotification(
                    _snapshot.dismissedHistory[hIdx].messages[mIdx],
                    rule: rule
                )
            }
        }
        var effects = applyFilterChangesLocked()
        if !_snapshot.isScreenLocked {
            for banner in bannerNotifications where changedBannerIds.contains(banner.id) {
                effects.append(.showBanner(banner))
            }
        }
        return effects
    }

    @discardableResult
    public func pruneExpiredNotifications() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return pruneExpiredNotificationsLocked()
    }

    private func pruneExpiredNotificationsLocked() -> [BoardEffect] {
        let now = clock.now()
        let rolledOver = rolloverDailyCountIfNeededLocked(now: now)
        let settings = settingsStore.load()
        let expireOpt = settings.autoExpireOption
        guard expireOpt != .off else {
            if rolledOver && settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                return [.renderBoard(_snapshot)]
            }
            return []
        }

        let cutoff = now.addingTimeInterval(-expireOpt.seconds)
        let keepP1 = settings.keepHighPriorityOnAutoExpire

        var removedMessages = 0
        for idx in _snapshot.cards.indices {
            if _snapshot.cards[idx].isPinned { continue }
            let grace = autoExpireGraceByCardId[_snapshot.cards[idx].id] ?? .distantPast
            let beforeCount = _snapshot.cards[idx].messages.count
            _snapshot.cards[idx].messages.removeAll { msg in
                if msg.isTest { return false }
                if keepP1 && msg.priority.isHighPriority { return false }
                return max(msg.deliveredDate, grace) < cutoff
            }
            removedMessages += (beforeCount - _snapshot.cards[idx].messages.count)
        }
        let beforeCards = _snapshot.cards.count
        _snapshot.cards.removeAll { $0.messages.isEmpty }
        let removedCards = beforeCards - _snapshot.cards.count
        let liveCardIds = Set(_snapshot.cards.map(\.id))
        autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveCardIds.contains($0.key) }

        guard removedMessages > 0 || removedCards > 0 else {
            if rolledOver && settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                return [.renderBoard(_snapshot)]
            }
            return []
        }
        sortAndCapCardsLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        return [.notifyActiveCountChanged(visibleCountLocked), .renderBoard(_snapshot)]
    }

    // MARK: - Activation & Deep-Link Policy

    public static func shouldUseDeepLink(
        channelId: String?,
        activeChannelId: String?,
        isDoorayRunning: Bool,
        preferDeepLink: Bool,
        optionPressed: Bool
    ) -> Bool {
        guard DeepLinkValidator.isStrictAsciiDigits(channelId), let chId = channelId else {
            return false
        }
        if isDoorayRunning, activeChannelId == chId {
            return false
        }
        if !isDoorayRunning {
            return true
        }
        return optionPressed ? !preferDeepLink : preferDeepLink
    }

    @discardableResult
    public func activateCard(cardId: UUID, optionPressed: Bool = false) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return activateCardLocked(cardId: cardId, optionPressed: optionPressed)
    }

    private func activateCardLocked(cardId: UUID, optionPressed: Bool) -> [BoardEffect] {
        let settings = settingsStore.load()
        var channelId: String?
        let cardTitle: String
        var dismissedBanner = false

        if let cardIdx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) {
            cardTitle = _snapshot.cards[cardIdx].title
            channelId = _snapshot.cards[cardIdx].channelId
            if channelId == nil,
               !_snapshot.cards[cardIdx].containsOnlyTest,
               let resolved = lookupChannelIdForTitleLocked(cardTitle, settings: settings),
               !resolved.isEmpty {
                channelId = resolved
                _snapshot.cards[cardIdx].channelId = resolved
                for j in _snapshot.cards[cardIdx].messages.indices where _snapshot.cards[cardIdx].messages[j].channelId == nil {
                    _snapshot.cards[cardIdx].messages[j].channelId = resolved
                }
                mergeCardsWithSameChannelIdLocked()
                sortAndCapCardsLocked()
            }
        } else if let bIdx = bannerNotifications.firstIndex(where: { $0.id == cardId }) {
            let banner = bannerNotifications.remove(at: bIdx)
            cardTitle = banner.title
            channelId = banner.channelId ?? lookupChannelIdForTitleLocked(cardTitle, settings: settings)
            recordHandledMessagesLocked([banner])
            dismissedBanner = true
        } else {
            return []
        }

        var navChannelId = channelId
        if navChannelId == nil, let parentTitle = ChannelTitleMatcher.parentRoomTitle(fromThreadTitle: cardTitle) {
            navChannelId = lookupChannelIdForTitleLocked(parentTitle, settings: settings)
            if navChannelId == nil {
                let strippedParent = ChannelTitleMatcher.strippingMultiTenantPrefix(parentTitle)
                if strippedParent != parentTitle {
                    navChannelId = lookupChannelIdForTitleLocked(strippedParent, settings: settings)
                }
            }
        }

        let isRunning = workspace?.isDoorayMessengerRunning() ?? true
        let activeCh = readSyncWatcher?.activeChannelId
        let memberId = (settings.doorayMemberId?.isEmpty == false)
            ? settings.doorayMemberId
            : readSyncWatcher?.lookupChannelId(forTitle: "Dooray! News")

        let action: ActivationAction
        if Self.shouldUseDeepLink(
            channelId: navChannelId,
            activeChannelId: activeCh,
            isDoorayRunning: isRunning,
            preferDeepLink: settings.useDeepLinkOnCardClick,
            optionPressed: optionPressed
        ), let url = deepLinkResolver?.buildChannelURL(channelId: navChannelId, memberId: memberId) {
            action = .openDeepLink(url)
            logger?.log("[activate] action=deepLink hasChannelId=\(navChannelId != nil) parentFallback=\(channelId == nil && navChannelId != nil)")
        } else {
            action = .activateMessenger
            logger?.log("[activate] action=activateMessenger hasChannelId=\(navChannelId != nil) activeMatch=\(activeCh != nil && activeCh == navChannelId)")
        }

        var effects: [BoardEffect] = [.executeActivation(action)]
        if dismissedBanner {
            effects.append(.dismissBanner(cardId))
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    @discardableResult
    public func openTopPriorityCard(optionPressed: Bool = false) -> (activated: Bool, effects: [BoardEffect]) {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        if settings.displayMode == .dedicatedBoard {
            guard let target = _snapshot.cards.first(where: { $0.highestPriority.isHighPriority }) ?? _snapshot.cards.first else {
                return (false, [])
            }
            return (true, activateCardLocked(cardId: target.id, optionPressed: optionPressed))
        } else {
            guard let target = bannerNotifications.reversed().first(where: { $0.priority.isHighPriority }) ?? bannerNotifications.last else {
                return (false, [])
            }
            return (true, activateCardLocked(cardId: target.id, optionPressed: optionPressed))
        }
    }

    @discardableResult
    public func openAttachmentLink(cardId: UUID, url: URL) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        var effects: [BoardEffect] = [.executeActivation(.openExternalURL(url))]
        if let bIdx = bannerNotifications.firstIndex(where: { $0.id == cardId }) {
            let banner = bannerNotifications.remove(at: bIdx)
            recordHandledMessagesLocked([banner])
            effects.append(.dismissBanner(cardId))
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    // MARK: - Display Mode, Replay, Visibility & System State

    @discardableResult
    public func switchDisplayMode() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let current = settingsStore.load().displayMode
        let next: DisplayMode = (current == .dedicatedBoard) ? .banner : .dedicatedBoard
        return setDisplayModeLocked(next)
    }

    @discardableResult
    public func setDisplayMode(_ mode: DisplayMode) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return setDisplayModeLocked(mode)
    }

    private func setDisplayModeLocked(_ mode: DisplayMode) -> [BoardEffect] {
        let updatedSettings = settingsStore.update { settings in
            settings.displayMode = mode
            if mode == .dedicatedBoard {
                settings.isBoardHidden = false
            }
        }
        _snapshot.displayMode = updatedSettings.displayMode
        _snapshot.isBoardHidden = updatedSettings.isBoardHidden

        var effects: [BoardEffect] = []
        if updatedSettings.displayMode == .dedicatedBoard {
            bannerNotifications.removeAll()
            effects.append(.dismissAllBanners)
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        return effects
    }

    @discardableResult
    public func replayLatest() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard var replayed = latestNotification else { return [] }
        let settings = settingsStore.update { current in
            if current.displayMode == .dedicatedBoard && current.isBoardHidden {
                current.isBoardHidden = false
            }
        }
        _snapshot.displayMode = settings.displayMode
        _snapshot.isBoardHidden = settings.isBoardHidden

        replayed = resolveChannelIdIfMissingLocked(replayed, settings: settings)
        if replayed.attachment == nil {
            replayed.attachment = attachmentCache[replayed.id]
        }
        replayed = reclassifyNotification(replayed, rule: settings.mentionRule)
        return showBatch([replayed], bypassFilter: true)
    }

    @discardableResult
    public func setBoardHidden(_ hidden: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let updated = settingsStore.update { $0.isBoardHidden = hidden }
        _snapshot.isBoardHidden = updated.isBoardHidden
        _snapshot.displayMode = updated.displayMode
        guard updated.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked else {
            return []
        }
        return [.renderBoard(_snapshot)]
    }

    @discardableResult
    public func setScreenLocked(_ locked: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard _snapshot.isScreenLocked != locked else { return [] }
        _snapshot.isScreenLocked = locked

        if locked {
            let hadBanners = !bannerNotifications.isEmpty
            bannerNotifications.removeAll()
            var effects: [BoardEffect] = [.dismissAllBanners]
            if hadBanners && _snapshot.displayMode != .dedicatedBoard {
                effects.append(.notifyActiveCountChanged(0))
            }
            effects.append(.renderBoard(_snapshot))
            return effects
        }

        var effects: [BoardEffect] = []
        _ = rolloverDailyCountIfNeededLocked(now: clock.now())
        effects.append(contentsOf: pruneExpiredNotificationsLocked())
        effects.append(contentsOf: wakeDueSnoozedCardsLocked())
        if settingsStore.load().displayMode == .dedicatedBoard {
            effects.append(.renderBoard(_snapshot))
        }
        return effects
    }

    @discardableResult
    public func setDisplaySleeping(_ sleeping: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard _snapshot.isDisplaySleeping != sleeping else { return [] }
        _snapshot.isDisplaySleeping = sleeping
        if !sleeping {
            _ = rolloverDailyCountIfNeededLocked(now: clock.now())
        }
        return [.renderBoard(_snapshot)]
    }

    @discardableResult
    public func updateWatcherStatus(_ status: WatcherStatus) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let oldStatus = _snapshot.watcherStatus
        guard oldStatus != status else { return [] }
        _snapshot.watcherStatus = status
        if case .watching(let oldAppId, _) = oldStatus,
           case .watching(let newAppId, _) = status,
           oldAppId == newAppId {
            return []
        }
        return [.renderBoard(_snapshot)]
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        lock.lock()
        defer { lock.unlock() }

        let maxHistory = critical ? 5 : 8
        if _snapshot.dismissedHistory.count > maxHistory {
            _snapshot.dismissedHistory = Array(_snapshot.dismissedHistory.prefix(maxHistory))
        }
        let maxHandledIds = critical ? 500 : 1000
        if countedHandledMessageOrder.count > maxHandledIds {
            let excess = countedHandledMessageOrder.count - maxHandledIds
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        if critical && _recentTitles.count > 5 {
            _recentTitles = Array(_recentTitles.prefix(5))
        }
        if critical {
            var liveIds: Set<UUID> = []
            for card in _snapshot.cards { liveIds.formUnion(card.messages.map(\.id)) }
            for entry in _snapshot.snoozedCards { liveIds.formUnion(entry.card.messages.map(\.id)) }
            for card in _snapshot.dismissedHistory { liveIds.formUnion(card.messages.map(\.id)) }
            for msg in bannerNotifications { liveIds.insert(msg.id) }
            if let latestId = latestNotification?.id { liveIds.insert(latestId) }
            attachmentCache = attachmentCache.filter { liveIds.contains($0.key) }
            attachmentCacheOrder.removeAll { attachmentCache[$0] == nil }
            pendingFilteredForEnrichment.removeAll()
            pendingFilteredOrder.removeAll()
        }
    }

    // MARK: - Private Helpers

    private var visibleCountLocked: Int {
        _snapshot.displayMode == .dedicatedBoard ? _snapshot.cards.count : bannerNotifications.count
    }

    private func resolveChannelIdIfMissingLocked(_ notification: DoorayNotification, settings: SettingsSnapshot) -> DoorayNotification {
        var copy = notification
        if copy.channelId == nil {
            copy.channelId = lookupChannelIdForTitleLocked(copy.title, settings: settings)
        }
        return copy
    }

    private func lookupChannelIdForTitleLocked(_ title: String, settings: SettingsSnapshot) -> String? {
        readSyncWatcher?.lookupChannelId(forTitle: title)
            ?? ChannelTitleMatcher.lookupChannelId(forTitle: title, in: settings.cachedTitleToChannelId)
    }

    private func canQueueForMentionPromotionLocked(_ item: DoorayNotification, settings: SettingsSnapshot) -> Bool {
        (!settings.mentionKeywords.isEmpty || settings.includeChannelMention)
            && NotificationClassifier.shouldEnrich(item)
    }

    private func enqueuePendingEnrichmentLocked(_ item: DoorayNotification) {
        if pendingFilteredForEnrichment[item.id] != nil {
            pendingFilteredForEnrichment[item.id] = item
            return
        }
        while pendingFilteredForEnrichment.count >= maxPendingFiltered, !pendingFilteredOrder.isEmpty {
            let oldestKey = pendingFilteredOrder.removeFirst()
            pendingFilteredForEnrichment.removeValue(forKey: oldestKey)
        }
        pendingFilteredForEnrichment[item.id] = item
        pendingFilteredOrder.append(item.id)
    }

    private func cacheAttachmentLocked(_ attachment: NotificationAttachment, for notificationId: UUID) {
        if attachmentCache[notificationId] != nil {
            attachmentCache[notificationId] = attachment
            attachmentCacheOrder.removeAll { $0 == notificationId }
            attachmentCacheOrder.append(notificationId)
            return
        }
        while attachmentCache.count >= maxAttachmentCache, !attachmentCacheOrder.isEmpty {
            let oldestId = attachmentCacheOrder.removeFirst()
            attachmentCache.removeValue(forKey: oldestId)
        }
        attachmentCache[notificationId] = attachment
        attachmentCacheOrder.append(notificationId)
    }

    private func updateAttachmentInDismissedHistoryLocked(
        notificationId: UUID,
        attachment: NotificationAttachment,
        mentionsUser: Bool
    ) {
        for hIdx in _snapshot.dismissedHistory.indices {
            if let mIdx = _snapshot.dismissedHistory[hIdx].messages.firstIndex(where: { $0.id == notificationId }) {
                _ = attachAndPromoteLocked(
                    &_snapshot.dismissedHistory[hIdx].messages[mIdx],
                    attachment: attachment,
                    mentionsUser: mentionsUser
                )
            }
        }
    }

    private func recordRecentTitleLocked(_ title: String) {
        _recentTitles.removeAll { $0 == title }
        _recentTitles.insert(title, at: 0)
        if _recentTitles.count > maxRecentTitles {
            _recentTitles = Array(_recentTitles.prefix(maxRecentTitles))
        }
    }

    @discardableResult
    private func rolloverDailyCountIfNeededLocked(now: Date) -> Bool {
        let comps = calendar.calendar.dateComponents([.year, .month, .day], from: now)
        let today = String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
        guard dailyCountDayKey != today else { return false }
        let hadPriorDay = !dailyCountDayKey.isEmpty || _snapshot.dailyHandledCount > 0 || _snapshot.lastHandledAt != nil
        dailyCountDayKey = today
        guard hadPriorDay else { return false }
        _snapshot.dailyHandledCount = 0
        _snapshot.lastHandledAt = nil
        countedHandledMessageIds.removeAll(keepingCapacity: false)
        countedHandledMessageOrder.removeAll(keepingCapacity: false)
        return true
    }

    private func recordHandledMessagesLocked(_ messages: [DoorayNotification]) {
        let now = clock.now()
        _ = rolloverDailyCountIfNeededLocked(now: now)

        var added = 0
        for msg in messages where !msg.isTest {
            if countedHandledMessageIds.insert(msg.id).inserted {
                countedHandledMessageOrder.append(msg.id)
                added += 1
            }
        }
        if countedHandledMessageOrder.count > maxHandledOrder {
            let excess = countedHandledMessageOrder.count - maxHandledOrder
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        guard added > 0 else { return }
        _snapshot.dailyHandledCount += added
        _snapshot.lastHandledAt = now
    }

    private func archiveDismissedLocked(_ card: ChannelCard) {
        guard !card.messages.isEmpty else { return }
        var copy = card
        copy.isPinned = false
        _snapshot.dismissedHistory.removeAll { $0.id == copy.id }
        _snapshot.dismissedHistory.insert(copy, at: 0)
        if _snapshot.dismissedHistory.count > maxDismissedHistory {
            _snapshot.dismissedHistory = Array(_snapshot.dismissedHistory.prefix(maxDismissedHistory))
        }
    }

    private func findCardIndexLocked(channelId: String?, title: String) -> Int? {
        if let chId = channelId, !chId.isEmpty {
            if let idx = _snapshot.cards.firstIndex(where: { $0.channelId == chId }) {
                return idx
            }
        }
        return _snapshot.cards.firstIndex(where: {
            ChannelTitleMatcher.titlesMatch($0.title, title)
                && ($0.channelId == nil || $0.channelId?.isEmpty == true
                    || channelId == nil || channelId?.isEmpty == true
                    || $0.channelId == channelId)
        })
    }

    private func upsertBoardNotificationLocked(_ notification: DoorayNotification, rule: MentionRule) -> (UUID, Int) {
        if let existingIdx = findCardIndexLocked(channelId: notification.channelId, title: notification.title) {
            var incoming = notification
            if let dupIdx = _snapshot.cards[existingIdx].messages.firstIndex(where: { $0.id == incoming.id }) {
                let prev = _snapshot.cards[existingIdx].messages[dupIdx]
                if incoming.attachment == nil { incoming.attachment = prev.attachment }
                if incoming.channelId == nil { incoming.channelId = prev.channelId }
                if incoming.priority != .mention, let att = incoming.attachment {
                    let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
                    if NotificationClassifier.containsMentionKeyword(in: combined, rule: rule) {
                        incoming.priority = .mention
                    }
                }
                _snapshot.cards[existingIdx].messages[dupIdx] = incoming
            } else {
                _snapshot.cards[existingIdx].messages.append(incoming)
            }
            _snapshot.cards[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
            if _snapshot.cards[existingIdx].messages.count > maxMessagesPerCard {
                _snapshot.cards[existingIdx].messages = Array(_snapshot.cards[existingIdx].messages.prefix(maxMessagesPerCard))
            }
            if _snapshot.cards[existingIdx].messages.first?.id == incoming.id {
                _snapshot.cards[existingIdx].title = incoming.title
            }
            if _snapshot.cards[existingIdx].channelId == nil, let chId = incoming.channelId {
                _snapshot.cards[existingIdx].channelId = chId
                for j in _snapshot.cards[existingIdx].messages.indices where _snapshot.cards[existingIdx].messages[j].channelId == nil {
                    _snapshot.cards[existingIdx].messages[j].channelId = chId
                }
            }
            return (_snapshot.cards[existingIdx].id, _snapshot.cards[existingIdx].messages.count)
        } else {
            let newCard = ChannelCard(
                channelId: notification.channelId,
                title: notification.title,
                messages: [notification],
                isPinned: false
            )
            _snapshot.cards.insert(newCard, at: 0)
            return (newCard.id, 1)
        }
    }

    private func upsertBannerLocked(_ notification: DoorayNotification) {
        if let idx = bannerNotifications.firstIndex(where: { $0.id == notification.id }) {
            bannerNotifications[idx] = notification
            return
        }
        while bannerNotifications.count >= maxVisibleBanners {
            bannerNotifications.removeFirst()
        }
        bannerNotifications.append(notification)
    }

    private func wakeMatchingSnoozedCardIfNeededLocked(channelId: String?, title: String) -> Bool {
        var wokeAny = false
        while let idx = _snapshot.snoozedCards.firstIndex(where: { entry in
            if let chId = channelId, !chId.isEmpty,
               let entryChId = entry.card.channelId, !entryChId.isEmpty {
                return entryChId == chId
            }
            return (entry.card.channelId == nil || entry.card.channelId?.isEmpty == true
                    || channelId == nil || channelId?.isEmpty == true)
                && ChannelTitleMatcher.titlesMatch(entry.card.title, title)
        }) {
            let entry = _snapshot.snoozedCards.remove(at: idx)
            _ = mergeRestoredOrWokenCardLocked(entry.card)
            wokeAny = true
            logger?.log("[board] auto-woke snoozed room '\(entry.card.title)' on new message")
        }
        return wokeAny
    }

    private func mergeCardData(
        into target: inout ChannelCard,
        from source: ChannelCard,
        updateTitleFromLatest: Bool
    ) {
        target.isPinned = target.isPinned || source.isPinned
        for var msg in source.messages {
            if let existingIdx = target.messages.firstIndex(where: { $0.id == msg.id }) {
                if target.messages[existingIdx].attachment == nil, let att = msg.attachment {
                    target.messages[existingIdx].attachment = att
                }
                if target.messages[existingIdx].channelId == nil, let chId = msg.channelId, !chId.isEmpty {
                    target.messages[existingIdx].channelId = chId
                }
                if target.messages[existingIdx].priority != .mention && msg.priority == .mention {
                    target.messages[existingIdx].priority = .mention
                }
            } else {
                if msg.channelId == nil, let chId = target.channelId, !chId.isEmpty {
                    msg.channelId = chId
                }
                target.messages.append(msg)
            }
        }
        target.messages.sort { $0.deliveredDate > $1.deliveredDate }
        if target.messages.count > maxMessagesPerCard {
            target.messages = Array(target.messages.prefix(maxMessagesPerCard))
        }
        if (target.channelId == nil || target.channelId?.isEmpty == true), let chId = source.channelId, !chId.isEmpty {
            target.channelId = chId
            for j in target.messages.indices where target.messages[j].channelId == nil {
                target.messages[j].channelId = chId
            }
        }
        if updateTitleFromLatest, let newestTitle = target.messages.first?.title {
            target.title = newestTitle
        }
    }

    private func attachAndPromoteLocked(
        _ notification: inout DoorayNotification,
        attachment: NotificationAttachment,
        mentionsUser: Bool
    ) -> Bool {
        notification.attachment = attachment
        if notification.priority != .mention && mentionsUser {
            notification.priority = .mention
            return true
        }
        return false
    }

    private func appendHighPrioritySoundIfNeededLocked(
        isTest: Bool,
        settings: SettingsSnapshot,
        now: Date,
        to effects: inout [BoardEffect]
    ) {
        guard !isTest,
              settings.playSoundOnHighPriority,
              now.timeIntervalSince(lastSoundDate) >= 2.0 else {
            return
        }
        lastSoundDate = now
        effects.append(.playHighPrioritySound)
    }

    private func mergeRestoredOrWokenCardLocked(_ card: ChannelCard) -> UUID {
        let now = clock.now()
        let resultId: UUID
        if let existingIdx = findCardIndexLocked(channelId: card.channelId, title: card.title) {
            mergeCardData(into: &_snapshot.cards[existingIdx], from: card, updateTitleFromLatest: false)
            resultId = _snapshot.cards[existingIdx].id
        } else {
            _snapshot.cards.insert(card, at: 0)
            resultId = card.id
        }
        autoExpireGraceByCardId[resultId] = now
        return resultId
    }

    private func mergeCardsWithSameChannelIdLocked() {
        var merged: [ChannelCard] = []
        for card in _snapshot.cards {
            if let chId = card.channelId, !chId.isEmpty,
               let existingIdx = merged.firstIndex(where: { $0.channelId == chId }) {
                mergeCardData(into: &merged[existingIdx], from: card, updateTitleFromLatest: true)
            } else {
                merged.append(card)
            }
        }
        _snapshot.cards = merged
    }

    private func sortAndCapCardsLocked() {
        _snapshot.cards.sort { a, b in
            if a.isPinned != b.isPinned {
                return a.isPinned
            }
            if a.highestPriority != b.highestPriority {
                return a.highestPriority < b.highestPriority
            }
            return (a.latestDate ?? .distantPast) > (b.latestDate ?? .distantPast)
        }
        if _snapshot.cards.count > maxBoardCards {
            _snapshot.cards = Array(_snapshot.cards.prefix(maxBoardCards))
        }
    }

    private func reclassifyNotification(_ msg: DoorayNotification, rule: MentionRule) -> DoorayNotification {
        var updated = msg
        var prio = NotificationClassifier.classify(
            title: updated.title,
            rawBody: updated.cleanBody,
            parsedSender: updated.sender,
            rule: rule
        )
        if let att = updated.attachment, prio != .mention {
            let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
            if NotificationClassifier.containsMentionKeyword(in: combined, rule: rule) {
                prio = .mention
            }
        }
        updated.priority = prio
        return updated
    }

    private func rescheduleSnoozeWakeLocked() -> Date? {
        snoozeWakeToken?.cancel()
        snoozeWakeToken = nil
        guard let earliest = _snapshot.snoozedCards.map(\.wakeAt).min() else {
            return nil
        }
        let delay = max(0.5, earliest.timeIntervalSince(clock.now()))
        snoozeWakeToken = scheduler.scheduleOnce(after: delay) { [weak self] in
            guard let self else { return }
            let effects = self.wakeDueSnoozedCards()
            if !effects.isEmpty {
                self.onScheduledEffects?(effects)
            }
        }
        return earliest
    }
}
