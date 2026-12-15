import Foundation

// MARK: - Read Sync, Filtering, Reclassification & Auto-Expire

extension BoardEngine {
    @discardableResult
    public func markChannelRead(channelId: String, knownTitles: Set<String>) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let matchesKnownTitle: (String) -> Bool = { cardTitle in
            knownTitles.contains(where: { ChannelTitleMatcher.threadTitlesMatch(cardTitle, $0) })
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
        let prevPausedCount = _snapshot.pausedArrivalCount
        prunePausedArrivalsLocked(where: matchesNotification)
        let pausedPruned = (_snapshot.pausedArrivalCount != prevPausedCount)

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
        } else if pausedPruned {
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    @discardableResult
    public func markAllRead(includeTest: Bool = false) -> [BoardEffect] {
        markAllRead(includeTest: includeTest, before: nil)
    }

    @discardableResult
    public func markAllRead(includeTest: Bool = false, before cutoffDate: Date?) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let shouldRemove: (DoorayNotification) -> Bool = { msg in
            guard includeTest || !msg.isTest else { return false }
            if let cutoffDate {
                return msg.deliveredDate <= cutoffDate
            }
            return true
        }

        let beforeBoard = _snapshot.cards.count
        var removedMessages = 0
        var effects: [BoardEffect] = []
        for idx in _snapshot.cards.indices {
            let toRemove = _snapshot.cards[idx].messages.filter(shouldRemove)
            let beforeCard = _snapshot.cards[idx]
            recordHandledMessagesLocked(toRemove)
            let beforeMsgs = _snapshot.cards[idx].messages.count
            _snapshot.cards[idx].messages.removeAll(where: shouldRemove)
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
            let toRemove = _snapshot.snoozedCards[idx].card.messages.filter(shouldRemove)
            recordHandledMessagesLocked(toRemove)
            let beforeMsgs = _snapshot.snoozedCards[idx].card.messages.count
            _snapshot.snoozedCards[idx].card.messages.removeAll(where: shouldRemove)
            removedMessages += (beforeMsgs - _snapshot.snoozedCards[idx].card.messages.count)
        }
        _snapshot.snoozedCards.removeAll { $0.card.messages.isEmpty }
        let removedSnoozed = beforeSnoozed - _snapshot.snoozedCards.count

        let matchingBanners = bannerNotifications.filter(shouldRemove)
        if !matchingBanners.isEmpty {
            recordHandledMessagesLocked(matchingBanners)
            bannerNotifications.removeAll(where: shouldRemove)
        }

        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter { !shouldRemove($0.value) }
        pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }
        let prevPausedCount = _snapshot.pausedArrivalCount
        prunePausedArrivalsLocked(where: shouldRemove)
        let pausedPruned = (_snapshot.pausedArrivalCount != prevPausedCount)

        if removedSnoozed > 0 {
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        if removedMessages > 0 || removedBoard > 0 || removedSnoozed > 0 || !matchingBanners.isEmpty {
            sortAndCapCardsLocked(effects: &effects)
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
        } else if pausedPruned {
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    @discardableResult
    public func hideChannel(title: String) -> [BoardEffect] {
        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles.insert(title)
            settings.mutedUntilByTitle.removeValue(forKey: title)
        }
        lock.lock()
        defer { lock.unlock() }
        return removeMutedChannelStateLocked(title: title)
    }

    @discardableResult
    public func muteChannelTemporarily(title: String, duration: TimeInterval) -> [BoardEffect] {
        let until = clock.now().addingTimeInterval(max(60, duration))
        _ = settingsStore.update { settings in
            settings.mutedUntilByTitle[title] = until
        }
        lock.lock()
        defer { lock.unlock() }
        return removeMutedChannelStateLocked(title: title)
    }

    @discardableResult
    public func unmuteTemporaryChannel(title: String) -> [BoardEffect] {
        _ = settingsStore.update { settings in
            let matchingKeys = settings.mutedUntilByTitle.keys.filter {
                $0 == title || ChannelTitleMatcher.threadTitlesMatch($0, title)
            }
            for key in matchingKeys {
                settings.mutedUntilByTitle.removeValue(forKey: key)
            }
        }
        return []
    }

    @discardableResult
    public func undoMuteChannel(title: String) -> [BoardEffect] {
        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles = settings.hiddenChannelTitles.filter {
                $0 != title && !ChannelTitleMatcher.threadTitlesMatch($0, title)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        var effects: [BoardEffect] = []
        _ = restoreMutedCardsFromBufferLocked(matchingTitle: title, to: &effects)
        return effects
    }

    @discardableResult
    public func undoTemporaryMuteChannel(title: String) -> [BoardEffect] {
        _ = settingsStore.update { settings in
            let matchingKeys = settings.mutedUntilByTitle.keys.filter {
                $0 == title || ChannelTitleMatcher.threadTitlesMatch($0, title)
            }
            for key in matchingKeys {
                settings.mutedUntilByTitle.removeValue(forKey: key)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        var effects: [BoardEffect] = []
        _ = restoreMutedCardsFromBufferLocked(matchingTitle: title, to: &effects)
        return effects
    }

    @discardableResult
    public func unmuteAllChannels() -> [BoardEffect] {
        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles.removeAll()
            settings.mutedUntilByTitle.removeAll()
        }
        return []
    }

    @discardableResult
    public func toggleVIPChannel(title: String) -> [BoardEffect] {
        let updatedSettings = settingsStore.update { settings in
            let matching = settings.vipChannelTitles.filter {
                $0 == title || ChannelTitleMatcher.threadTitlesMatch($0, title)
            }
            if !matching.isEmpty {
                for key in matching {
                    settings.vipChannelTitles.remove(key)
                }
            } else {
                settings.vipChannelTitles.insert(title)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for i in _snapshot.cards.indices where ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: _snapshot.cards[i].title, targetTitle: title) {
            let nextVIP = updatedSettings.isVIPChannel(title: _snapshot.cards[i].title)
            if _snapshot.cards[i].isVIP != nextVIP {
                _snapshot.cards[i].isVIP = nextVIP
                changed = true
            }
        }
        for i in _snapshot.snoozedCards.indices where ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: _snapshot.snoozedCards[i].card.title, targetTitle: title) {
            let nextVIP = updatedSettings.isVIPChannel(title: _snapshot.snoozedCards[i].card.title)
            if _snapshot.snoozedCards[i].card.isVIP != nextVIP {
                _snapshot.snoozedCards[i].card.isVIP = nextVIP
            }
        }
        var effects = applyFilterChangesLocked()
        if changed, updatedSettings.displayMode == .dedicatedBoard, !effects.contains(where: { if case .renderBoard = $0 { return true }; return false }) {
            effects.append(.renderBoard(_snapshot))
        }
        return effects
    }

    private func removeMutedChannelStateLocked(title: String) -> [BoardEffect] {
        var effects: [BoardEffect] = []
        let matchesMuted: (String) -> Bool = { candidate in
            ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: candidate, targetTitle: title)
        }
        for card in _snapshot.cards where matchesMuted(card.title) {
            recordMutedCardForUndoLocked(card)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
        }
        _snapshot.cards.removeAll { matchesMuted($0.title) }
        let liveIds = Set(_snapshot.cards.map(\.id))
        autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveIds.contains($0.key) }

        let beforeSnoozed = _snapshot.snoozedCards.count
        _snapshot.snoozedCards.removeAll { matchesMuted($0.card.title) }
        let snoozedChanged = _snapshot.snoozedCards.count != beforeSnoozed

        let removedBanners = bannerNotifications.filter { matchesMuted($0.title) }
        bannerNotifications.removeAll { matchesMuted($0.title) }
        _snapshot.dismissedHistory.removeAll { matchesMuted($0.title) }
        prunePausedArrivalsLocked { matchesMuted($0.title) }
        _snapshot.recentNotifications.removeAll { matchesMuted($0.title) }
        if bannerReplayCursor >= max(1, _snapshot.recentNotifications.count) {
            bannerReplayCursor = 0
        }
        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter {
            !matchesMuted($0.value.title)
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
        let hasMutedKeywords = !settings.mutedKeywords.isEmpty

        if settings.filterMode != .priorityAll || hasMutedKeywords {
            let shouldRemoveMsg: (DoorayNotification, Bool) -> Bool = { msg, isVIP in
                if msg.isTest { return false }
                if self.isNotificationMutedByKeywordLocked(msg, settings: settings, isVIP: isVIP) {
                    return true
                }
                if !isVIP && !settings.filterMode.allows(msg.priority) {
                    return true
                }
                return false
            }

            var filtered: [ChannelCard] = []
            var removedOriginals: [ChannelCard] = []
            for var card in _snapshot.cards {
                let isVIP = settings.isVIPChannel(title: card.title)
                if card.isVIP != isVIP { card.isVIP = isVIP }
                if card.isPinned || card.isVIP {
                    filtered.append(card)
                    continue
                }
                let original = card
                let beforeCount = card.messages.count
                card.messages.removeAll { shouldRemoveMsg($0, card.isVIP) }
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
                let isVIP = settings.isVIPChannel(title: entry.card.title)
                if entry.card.isVIP != isVIP { entry.card.isVIP = isVIP }
                if entry.card.isPinned || entry.card.isVIP {
                    filteredSnoozed.append(entry)
                    continue
                }
                let beforeCount = entry.card.messages.count
                entry.card.messages.removeAll { shouldRemoveMsg($0, entry.card.isVIP) }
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

            let removedBanners = bannerNotifications.filter { banner in
                let isVIP = settings.isVIPChannel(title: banner.title)
                return shouldRemoveMsg(banner, isVIP)
            }
            if !removedBanners.isEmpty {
                bannerNotifications.removeAll { banner in
                    let isVIP = settings.isVIPChannel(title: banner.title)
                    return shouldRemoveMsg(banner, isVIP)
                }
                for removedBanner in removedBanners {
                    effects.append(.dismissBanner(removedBanner.id))
                }
            }

            if hasMutedKeywords {
                prunePausedArrivalsLocked { item in
                    let isVIP = settings.isVIPChannel(title: item.title)
                    return isNotificationMutedByKeywordLocked(item, settings: settings, isVIP: isVIP)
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
        if !_snapshot.isScreenLocked, settingsStore.load().displayMode != .dedicatedBoard {
            for banner in bannerNotifications where changedBannerIds.contains(banner.id) || banner.priority == .mention {
                effects.append(.showBanner(banner))
            }
        }
        return effects
    }

    public func nextAutoExpireDate(settings: SettingsSnapshot, now: Date) -> Date? {
        guard settings.autoExpireOption != .off else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let expireSeconds = settings.autoExpireOption.seconds
        let keepP1 = settings.keepHighPriorityOnAutoExpire
        var earliest: Date?
        for card in _snapshot.cards {
            if card.isPinned { continue }
            if keepP1 && (card.isVIP || settings.isVIPChannel(title: card.title)) { continue }
            let grace = autoExpireGraceByCardId[card.id] ?? .distantPast
            for msg in card.messages where !msg.isTest {
                if keepP1 && msg.priority.isHighPriority { continue }
                let effectiveDate = max(msg.deliveredDate, grace)
                let fireAt = effectiveDate.addingTimeInterval(expireSeconds + 1.0)
                if earliest == nil || fireAt < earliest! {
                    earliest = fireAt
                }
            }
        }
        return earliest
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
            if keepP1 && (_snapshot.cards[idx].isVIP || settings.isVIPChannel(title: _snapshot.cards[idx].title)) { continue }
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
        sortAndCapCardsLocked(effects: &effects)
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
