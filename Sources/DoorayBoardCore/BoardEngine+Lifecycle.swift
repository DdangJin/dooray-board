import Foundation

// MARK: - Activation, Deep-Link Policy & Display Lifecycle

extension BoardEngine {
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

    func activateCardLocked(cardId: UUID, optionPressed: Bool) -> [BoardEffect] {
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

    func setDisplayModeLocked(_ mode: DisplayMode) -> [BoardEffect] {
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
        let maxSummaries = critical ? 40 : 100
        if summaryCacheOrder.count > maxSummaries {
            let excess = summaryCacheOrder.count - maxSummaries
            for oldFp in summaryCacheOrder.prefix(excess) {
                summaryCache.removeValue(forKey: oldFp)
            }
            summaryCacheOrder.removeFirst(excess)
        }
        if critical {
            inFlightSummaryFingerprints.removeAll()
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
            observedSendersByChannelKey.removeAll()
        }
    }
}
