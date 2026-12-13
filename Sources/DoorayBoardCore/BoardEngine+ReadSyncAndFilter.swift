import Foundation

// MARK: - Read Sync, Filtering, Reclassification & Auto-Expire

extension BoardEngine {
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
        var effects: [BoardEffect] = []
        for card in removedCards {
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            recordHandledMessagesLocked(card.messages)
        }
        let beforeBoard = _snapshot.cards.count
        _snapshot.cards.removeAll(where: matchesCard)
        let removedBoard = beforeBoard - _snapshot.cards.count
        for card in removedCards {
            autoExpireGraceByCardId.removeValue(forKey: card.id)
        }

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
        prunePausedArrivalsLocked(where: matchesNotification)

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
        var effects: [BoardEffect] = []
        for idx in _snapshot.cards.indices {
            let toRemove = _snapshot.cards[idx].messages.filter { includeTest || !$0.isTest }
            let beforeCard = _snapshot.cards[idx]
            recordHandledMessagesLocked(toRemove)
            let beforeMsgs = _snapshot.cards[idx].messages.count
            _snapshot.cards[idx].messages.removeAll { includeTest || !$0.isTest }
            let delta = beforeMsgs - _snapshot.cards[idx].messages.count
            removedMessages += delta
            if delta > 0 {
                cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects)
                _snapshot.cards[idx].summaryText = nil
                _snapshot.cards[idx].summaryActionTag = nil
                _snapshot.cards[idx].isSummarizing = false
                _snapshot.cards[idx].overflowMessageCount = 0
            }
        }
        _snapshot.cards.removeAll { $0.messages.isEmpty }
        let removedBoard = beforeBoard - _snapshot.cards.count
        let liveIds = Set(_snapshot.cards.map(\.id))
        autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveIds.contains($0.key) }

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
            pausedArrivalIds.removeAll()
            _snapshot.pausedArrivalCount = 0
        } else {
            pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter { $0.value.isTest }
            pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }
            prunePausedArrivalsLocked { !$0.isTest }
        }

        if removedSnoozed > 0 {
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        if removedMessages > 0 || removedBoard > 0 || removedSnoozed > 0 || !matchingBanners.isEmpty {
            sortAndCapCardsLocked()
            _snapshot.highlightedCardId = nil
            _snapshot.pulseHighPriority = false
            let settings = settingsStore.load()
            let mode = settings.displayMode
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
                if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                    syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                }
                effects.append(.renderBoard(_snapshot))
            }
        }
        return effects
    }

    @discardableResult
    public func hideChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles.insert(title)
            settings.mutedUntilByTitle.removeValue(forKey: title)
        }
        return removeMutedChannelStateLocked(title: title)
    }

    @discardableResult
    public func muteChannelTemporarily(title: String, duration: TimeInterval) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let until = clock.now().addingTimeInterval(max(60, duration))
        _ = settingsStore.update { settings in
            settings.mutedUntilByTitle[title] = until
        }
        return removeMutedChannelStateLocked(title: title)
    }

    @discardableResult
    public func unmuteTemporaryChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        _ = settingsStore.update { settings in
            let matchingKeys = settings.mutedUntilByTitle.keys.filter {
                $0 == title || ChannelTitleMatcher.titlesMatch($0, title)
            }
            for key in matchingKeys {
                settings.mutedUntilByTitle.removeValue(forKey: key)
            }
        }
        return []
    }

    @discardableResult
    public func undoMuteChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles = settings.hiddenChannelTitles.filter {
                $0 != title && !ChannelTitleMatcher.titlesMatch($0, title)
            }
        }
        var effects: [BoardEffect] = []
        _ = restoreMutedCardsFromBufferLocked(matchingTitle: title, to: &effects)
        return effects
    }

    @discardableResult
    public func undoTemporaryMuteChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        _ = settingsStore.update { settings in
            let matchingKeys = settings.mutedUntilByTitle.keys.filter {
                $0 == title || ChannelTitleMatcher.titlesMatch($0, title)
            }
            for key in matchingKeys {
                settings.mutedUntilByTitle.removeValue(forKey: key)
            }
        }
        var effects: [BoardEffect] = []
        _ = restoreMutedCardsFromBufferLocked(matchingTitle: title, to: &effects)
        return effects
    }

    @discardableResult
    public func unmuteAllChannels() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles.removeAll()
            settings.mutedUntilByTitle.removeAll()
        }
        return []
    }

    private func removeMutedChannelStateLocked(title: String) -> [BoardEffect] {
        var effects: [BoardEffect] = []
        for card in _snapshot.cards where ChannelTitleMatcher.titlesMatch(card.title, title) {
            recordMutedCardForUndoLocked(card)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
        }
        _snapshot.cards.removeAll { ChannelTitleMatcher.titlesMatch($0.title, title) }
        let liveIds = Set(_snapshot.cards.map(\.id))
        autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveIds.contains($0.key) }

        let beforeSnoozed = _snapshot.snoozedCards.count
        _snapshot.snoozedCards.removeAll { ChannelTitleMatcher.titlesMatch($0.card.title, title) }
        let snoozedChanged = _snapshot.snoozedCards.count != beforeSnoozed

        let removedBanners = bannerNotifications.filter { ChannelTitleMatcher.titlesMatch($0.title, title) }
        bannerNotifications.removeAll { ChannelTitleMatcher.titlesMatch($0.title, title) }
        _snapshot.dismissedHistory.removeAll { ChannelTitleMatcher.titlesMatch($0.title, title) }
        prunePausedArrivalsLocked { ChannelTitleMatcher.titlesMatch($0.title, title) }
        _snapshot.recentNotifications.removeAll { ChannelTitleMatcher.titlesMatch($0.title, title) }
        if bannerReplayCursor >= max(1, _snapshot.recentNotifications.count) {
            bannerReplayCursor = 0
        }
        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter {
            !ChannelTitleMatcher.titlesMatch($0.value.title, title)
        }
        pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }

        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false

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

    func pruneStateForFilterLocked() -> [BoardEffect] {
        let settings = settingsStore.load()
        var effects: [BoardEffect] = []

        if settings.filterMode != .priorityAll {
            var filtered: [ChannelCard] = []
            var removedOriginals: [ChannelCard] = []
            for var card in _snapshot.cards {
                if card.isPinned {
                    filtered.append(card)
                    continue
                }
                let original = card
                let beforeCount = card.messages.count
                card.messages.removeAll { !settings.filterMode.allows($0.priority) && !$0.isTest }
                if card.messages.count != beforeCount {
                    cancelInFlightSummaryIfNeededLocked(for: original, to: &effects)
                    card.summaryText = nil
                    card.summaryActionTag = nil
                    card.isSummarizing = false
                    card.overflowMessageCount = 0
                }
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
                entry.card.messages.removeAll { !settings.filterMode.allows($0.priority) && !$0.isTest }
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

            let removedBanners = bannerNotifications.filter { !settings.filterMode.allows($0.priority) && !$0.isTest }
            if !removedBanners.isEmpty {
                bannerNotifications.removeAll { !settings.filterMode.allows($0.priority) && !$0.isTest }
                for removedBanner in removedBanners {
                    effects.append(.dismissBanner(removedBanner.id))
                }
            }
        }
        return effects
    }

    func applyFilterChangesLocked() -> [BoardEffect] {
        let settings = settingsStore.load()
        var effects = pruneStateForFilterLocked()

        sortAndCapCardsLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        return effects
    }

    @discardableResult
    public func reclassifyAll() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let rule = settingsStore.load().mentionRule
        var cancelledEffects: [BoardEffect] = []
        for cIdx in _snapshot.cards.indices {
            let beforeCard = _snapshot.cards[cIdx]
            var changed = false
            for mIdx in _snapshot.cards[cIdx].messages.indices {
                let updated = reclassifyNotification(_snapshot.cards[cIdx].messages[mIdx], rule: rule)
                if updated.priority != _snapshot.cards[cIdx].messages[mIdx].priority {
                    changed = true
                }
                _snapshot.cards[cIdx].messages[mIdx] = updated
            }
            if changed {
                cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &cancelledEffects)
                _snapshot.cards[cIdx].summaryText = nil
                _snapshot.cards[cIdx].summaryActionTag = nil
                _snapshot.cards[cIdx].isSummarizing = false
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
        for rIdx in _snapshot.recentNotifications.indices {
            _snapshot.recentNotifications[rIdx] = reclassifyNotification(
                _snapshot.recentNotifications[rIdx],
                rule: rule
            )
        }
        var effects = cancelledEffects + applyFilterChangesLocked()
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

    func pruneExpiredNotificationsLocked() -> [BoardEffect] {
        let now = clock.now()
        let rolledOver = rolloverDailyCountIfNeededLocked(now: now)
        var settings = settingsStore.load()
        if settings.mutedUntilByTitle.values.contains(where: { $0 <= now }) {
            settings = settingsStore.update { $0.pruneExpiredTemporaryMutes(at: now) }
        }
        let expireOpt = settings.autoExpireOption
        guard expireOpt != .off else {
            if rolledOver && settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                return [.renderBoard(_snapshot)]
            }
            return []
        }

        let cutoff = now.addingTimeInterval(-expireOpt.seconds)
        let keepP1 = settings.keepHighPriorityOnAutoExpire

        var effects: [BoardEffect] = [.notifyActiveCountChanged(visibleCountLocked)]
        var removedMessages = 0
        for idx in _snapshot.cards.indices {
            if _snapshot.cards[idx].isPinned { continue }
            let originalCard = _snapshot.cards[idx]
            let grace = autoExpireGraceByCardId[_snapshot.cards[idx].id] ?? .distantPast
            let beforeCount = _snapshot.cards[idx].messages.count
            _snapshot.cards[idx].messages.removeAll { msg in
                if msg.isTest { return false }
                if keepP1 && msg.priority.isHighPriority { return false }
                return max(msg.deliveredDate, grace) < cutoff
            }
            let delta = beforeCount - _snapshot.cards[idx].messages.count
            removedMessages += delta
            if delta > 0 {
                cancelInFlightSummaryIfNeededLocked(for: originalCard, to: &effects)
                _snapshot.cards[idx].summaryText = nil
                _snapshot.cards[idx].summaryActionTag = nil
                _snapshot.cards[idx].isSummarizing = false
                _snapshot.cards[idx].overflowMessageCount = 0
            }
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
        effects[0] = .notifyActiveCountChanged(visibleCountLocked)
        if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        }
        effects.append(.renderBoard(_snapshot))
        return effects
    }
}
