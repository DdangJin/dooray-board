import Foundation

// MARK: - Read Sync, Filtering, Reclassification & Auto-Expire

extension BoardEngine {
    @discardableResult
    public func markChannelRead(
        channelId: String, knownTitles: Set<String>, before cutoffDate: Date? = nil
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        return markReadLocked(reason: "channelRead") { item in
            if let cutoffDate, item.receipt.date > cutoffDate { return false }
            if let itemChannel = item.channelId {
                return itemChannel == channelId
                    && (!item.channelIdInferredFromTitle || allowsChannelMappingLocked(item.title, channelId: channelId))
            }
            return !item.isTest && matchesChannelMappingLocked(item.title, channelId: channelId, knownTitles: knownTitles)
        }
    }

    @discardableResult
    public func markThreadRead(
        channelId: String, through seq: Int64, knownTitles: Set<String> = [], unsequencedThrough cutoff: Date? = nil
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let advancesRead = seq > threadReadThrough[channelId, default: 0]
        if advancesRead {
            threadReadThrough[channelId] = seq
            threadReadThroughOrder.removeAll { $0 == channelId }
            threadReadThroughOrder.append(channelId)
            if threadReadThroughOrder.count > 500 {
                threadReadThrough.removeValue(forKey: threadReadThroughOrder.removeFirst())
            }
        }
        return markReadLocked(reason: "threadRead") { item in
            guard !item.isTest else { return false }
            let itemChannel = item.channelId
            if let itemSeq = item.channelSeq {
                return advancesRead && itemChannel == channelId && itemSeq <= seq
            }
            guard let cutoff, item.receipt.date <= cutoff else { return false }
            if let itemChannel {
                return itemChannel == channelId
                    && (!item.channelIdInferredFromTitle || allowsChannelMappingLocked(item.title, channelId: channelId))
            }
            return matchesChannelMappingLocked(item.title, channelId: channelId, knownTitles: knownTitles)
        }
    }

    // A receipt can precede the server metadata on an OS delivery. Retire only
    // the newly resolved copy, not messages the user has already chosen to replay.
    func retireResolvedThreadReadsLocked(_ ids: Set<UUID>) -> [BoardEffect] {
        markReadLocked(reason: "threadRead") { ids.contains($0.receipt.id) }
    }

    @discardableResult
    public func markAllRead(includeTest: Bool = false) -> [BoardEffect] {
        markAllRead(includeTest: includeTest, before: nil)
    }

    @discardableResult
    public func markAllRead(includeTest: Bool = false, before cutoffDate: Date?) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        return markReadLocked(reason: "allRead") { item in
            guard includeTest || !item.isTest else { return false }
            return cutoffDate.map { item.receipt.date <= $0 } ?? true
        }
    }

    private func markReadLocked(
        reason: LogValue,
        where matchesRead: (NotificationReadMetadata) -> Bool
    ) -> [BoardEffect] {
        func shouldRemove(_ item: DoorayNotification) -> Bool {
            matchesRead(NotificationReadMetadata(item))
        }

        var effects: [BoardEffect] = []
        var boardChanged = false
        // Read sync must not mutate replay history. Bound suppression to IDs in the recent list.
        if !readRecentIDs.isEmpty {
            readRecentIDs.formIntersection(_snapshot.recentNotifications.lazy.map(\.id))
        }
        for message in _snapshot.recentNotifications where shouldRemove(message) {
            readRecentIDs.insert(message.id)
        }
        for idx in _snapshot.cards.indices {
            if removeReadOverflow(from: &_snapshot.cards[idx], matching: matchesRead) { boardChanged = true }
            let removed = _snapshot.cards[idx].messages.filter(shouldRemove)
            guard !removed.isEmpty else { continue }
            boardChanged = true
            let beforeCard = _snapshot.cards[idx]
            recordHandledMessagesLocked(removed)
            logMessagesLocked(removed, category: "board", event: "readRemoved", reason: reason)
            cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects)
            _snapshot.cards[idx].messages.removeAll(where: shouldRemove)
            clearCardSummary(&_snapshot.cards[idx])
            if _snapshot.cards[idx].messages.isEmpty {
                autoExpireGraceByCardId.removeValue(forKey: beforeCard.id)
            }
        }
        if boardChanged {
            _snapshot.cards.removeAll { $0.messages.isEmpty }
        }

        let beforeSnoozed = _snapshot.snoozedCards.count
        var snoozedChanged = false
        for idx in _snapshot.snoozedCards.indices {
            if removeReadOverflow(from: &_snapshot.snoozedCards[idx].card, matching: matchesRead) { snoozedChanged = true }
            let removed = _snapshot.snoozedCards[idx].card.messages.filter(shouldRemove)
            guard !removed.isEmpty else { continue }
            snoozedChanged = true
            recordHandledMessagesLocked(removed)
            logMessagesLocked(removed, category: "board", event: "readRemoved", reason: reason)
            _snapshot.snoozedCards[idx].card.messages.removeAll(where: shouldRemove)
            clearCardSummary(&_snapshot.snoozedCards[idx].card)
        }
        if snoozedChanged {
            _snapshot.snoozedCards.removeAll { $0.card.messages.isEmpty }
            if _snapshot.snoozedCards.count != beforeSnoozed {
                effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
            }
        }

        var muteUndoPruned = false
        for idx in mutedCardRestoreBuffer.indices.reversed() {
            if removeReadOverflow(from: &mutedCardRestoreBuffer[idx], matching: matchesRead) { muteUndoPruned = true }
            let removed = mutedCardRestoreBuffer[idx].messages.filter(shouldRemove)
            guard !removed.isEmpty else { continue }
            muteUndoPruned = true
            recordHandledMessagesLocked(removed)
            logMessagesLocked(removed, category: "board", event: "readRemoved", reason: reason)
            if removed.count == mutedCardRestoreBuffer[idx].messages.count {
                mutedCardRestoreBuffer.remove(at: idx)
            } else {
                mutedCardRestoreBuffer[idx].messages.removeAll(where: shouldRemove)
                clearCardSummary(&mutedCardRestoreBuffer[idx])
            }
        }

        let matchingBanners = bannerNotifications.filter(shouldRemove)
        if !matchingBanners.isEmpty {
            recordHandledMessagesLocked(matchingBanners)
            logMessagesLocked(matchingBanners, category: "toast", event: "readRemoved", reason: reason)
            bannerNotifications.removeAll(where: shouldRemove)
        }
        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter { _, pending in
            guard shouldRemove(pending.item) else { return true }
            logDecisionLocked("app", "pendingReadRemoved", item: pending.item, reason: reason)
            return false
        }
        pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }
        let prevPausedCount = _snapshot.pausedArrivalCount
        prunePausedArrivalsLocked { item in
            guard shouldRemove(item) else { return false }
            logDecisionLocked("app", "pausedReadRemoved", item: item, reason: reason)
            return true
        }
        let pausedPruned = _snapshot.pausedArrivalCount != prevPausedCount

        let visibleChanged = boardChanged || snoozedChanged || !matchingBanners.isEmpty
        guard visibleChanged || pausedPruned || muteUndoPruned else { return effects }
        let settings = settingsStore.load()
        if visibleChanged {
            _snapshot.highlightedCardId = nil
            _snapshot.pulseHighPriority = false
            if boardChanged {
                sortAndCapCardsLocked(effects: &effects)
            }
            // Read sync retires specific messages. A blanket clear also ends user navigation.
            for removedBanner in matchingBanners {
                effects.append(.dismissBanner(removedBanner.id))
            }
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        if settings.displayMode == .dedicatedBoard {
            if boardChanged && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            }
            effects.append(.renderBoard(_snapshot))
        }
        return effects
    }

    private func removeReadOverflow(
        from card: inout ChannelCard, matching matchesRead: (NotificationReadMetadata) -> Bool
    ) -> Bool {
        let before = card.overflowedMessages.count
        card.overflowedMessages.removeAll { matchesRead($0.readMetadata) }
        let removed = before - card.overflowedMessages.count
        guard removed > 0 else { return false }
        card.overflowMessageCount -= removed
        return true
    }

    func clearCardSummary(_ card: inout ChannelCard) {
        card.summaryText = nil
        card.summaryActionTag = nil
        card.isSummarizing = false
    }

    @discardableResult
    public func hideChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let thread = threadForTitleActionLocked(title)
        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles.insert(title)
            removeTemporaryMuteKeys(title: title, thread: thread, settings: &settings)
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

        let thread = threadForTitleActionLocked(title)
        _ = settingsStore.update { settings in
            removeTemporaryMuteKeys(title: title, thread: thread, settings: &settings)
        }
        return []
    }

    @discardableResult
    public func undoMuteChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let thread = threadForTitleActionLocked(title)
        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles = settings.hiddenChannelTitles.filter {
                !ChannelTitleMatcher.matchesTitleSettingKey($0, title: title, thread: thread)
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

        let thread = threadForTitleActionLocked(title)
        _ = settingsStore.update { settings in
            removeTemporaryMuteKeys(title: title, thread: thread, settings: &settings)
        }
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
        changeVIPChannel(title: title, toggle: true)
    }

    package func addVIPChannel(title: String) -> [BoardEffect] {
        changeVIPChannel(title: title, toggle: false)
    }

    private func changeVIPChannel(title: String, toggle: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let thread = threadForTitleActionLocked(title)
        var changed = false
        _ = settingsStore.update { settings in
            if toggle {
                let matching = settings.vipChannelTitles.filter {
                    ChannelTitleMatcher.matchesTitleSettingKey($0, title: title, thread: thread)
                }
                if !matching.isEmpty {
                    settings.vipChannelTitles.subtract(matching)
                    changed = true
                    return
                }
            } else if settings.hasExplicitVIPRule(title: title, thread: thread) {
                return
            }
            changed = settings.vipChannelTitles.insert(title).inserted
        }
        guard changed else { return [] }
        updatePausedCatchUpSnapshotLocked()
        return applyFilterChangesLocked()
    }

    private func threadForTitleActionLocked(_ title: String) -> ThreadIdentity? {
        // A title can refer to more than one conversation. In that case, only its exact setting key is safe.
        var thread: ThreadIdentity?
        func record(_ identity: ThreadIdentity?) -> Bool {
            guard let identity, thread == nil || thread?.channelId == identity.channelId else { return false }
            thread = identity
            return true
        }
        for items in [bannerNotifications, _snapshot.recentNotifications, pausedArrivals] {
            for item in items where item.title == title && !item.isTest {
                guard record(item.thread) else { return nil }
            }
        }
        for cards in [_snapshot.cards, _snapshot.dismissedHistory, mutedCardRestoreBuffer] {
            for card in cards where card.title == title {
                if let item = card.messages.first, !item.isTest, !record(item.thread) { return nil }
            }
        }
        for entry in _snapshot.snoozedCards where entry.card.title == title {
            if let item = entry.card.messages.first, !item.isTest, !record(item.thread) { return nil }
        }
        if thread == nil {
            for alias in mutedTitleThreadAliases where alias.title == title {
                guard record(alias.thread) else { return nil }
            }
        }
        return thread
    }

    private func removeTemporaryMuteKeys(title: String, thread: ThreadIdentity?, settings: inout SettingsSnapshot) {
        settings.mutedUntilByTitle = settings.mutedUntilByTitle.filter {
            !ChannelTitleMatcher.matchesTitleSettingKey($0.key, title: title, thread: thread)
        }
    }

    private func rememberMutedTitleAliasLocked(_ title: String, item: DoorayNotification?) {
        guard let item, !item.isTest else { return }
        let channelId = item.thread?.channelId
        mutedTitleThreadAliases.removeAll { $0.title == title && $0.thread?.channelId == channelId }
        mutedTitleThreadAliases.append((title, item.thread))
        if mutedTitleThreadAliases.count > 100 {
            mutedTitleThreadAliases.removeFirst()
        }
    }

    private func removeMutedChannelStateLocked(title: String) -> [BoardEffect] {
        var effects: [BoardEffect] = []
        func matchesTitle(_ item: DoorayNotification) -> Bool {
            ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: item.title, targetTitle: title, thread: item.thread)
        }
        let mutedGroups = bannerGroupsLocked.filter { $0.contains(where: matchesTitle) }
        let groupedIDs = Set(mutedGroups.joined().map(\.id))
        func matchesMuted(_ item: DoorayNotification) -> Bool {
            groupedIDs.contains(item.id) || matchesTitle(item)
        }
        func matchesMutedCard(_ card: ChannelCard) -> Bool {
            ChannelTitleMatcher.matchesRoomOrParent(
                candidateTitle: card.title, targetTitle: title, thread: card.messages.first?.thread
            )
        }
        for card in _snapshot.cards where matchesMutedCard(card) {
            logMessagesLocked(card.messages, category: "board", event: "filterRemoved", reason: "mutedChannel")
            rememberMutedTitleAliasLocked(card.title, item: card.messages.first)
            recordMutedCardForUndoLocked(card)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
        }
        _snapshot.cards.removeAll(where: matchesMutedCard)
        let liveIds = Set(_snapshot.cards.map(\.id))
        autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveIds.contains($0.key) }

        let beforeSnoozed = _snapshot.snoozedCards.count
        _snapshot.snoozedCards.removeAll { entry in
            guard matchesMutedCard(entry.card) else { return false }
            logMessagesLocked(entry.card.messages, category: "board", event: "filterRemoved", reason: "mutedChannel")
            rememberMutedTitleAliasLocked(entry.card.title, item: entry.card.messages.first)
            return true
        }
        let snoozedChanged = _snapshot.snoozedCards.count != beforeSnoozed

        let removedBanners = bannerNotifications.filter(matchesMuted)
        bannerNotifications.removeAll(where: matchesMuted)
        _snapshot.dismissedHistory.removeAll { card in
            guard matchesMutedCard(card) else { return false }
            rememberMutedTitleAliasLocked(card.title, item: card.messages.first)
            return true
        }
        func rememberIfMuted(_ item: DoorayNotification) -> Bool {
            guard matchesMuted(item) else { return false }
            rememberMutedTitleAliasLocked(item.title, item: item)
            return true
        }
        for banner in removedBanners {
            logDecisionLocked("toast", "filterRemoved", item: banner, reason: "mutedChannel")
            rememberMutedTitleAliasLocked(banner.title, item: banner)
        }
        prunePausedArrivalsLocked(where: rememberIfMuted)
        _snapshot.recentNotifications.removeAll(where: rememberIfMuted)
        if bannerReplayCursor >= max(1, _snapshot.recentNotifications.count) {
            bannerReplayCursor = 0
        }
        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter {
            !rememberIfMuted($0.value.item)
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

    func shouldRemoveMessageLocked(_ item: DoorayNotification, settings: SettingsSnapshot, isVIP: Bool, category: StaticString) -> Bool {
        guard !item.isTest, !isVIP else { return false }
        if !settings.filterMode.allows(item.priority) {
            logDecisionLocked(category, "filterRemoved", item: item, reason: "priority")
            return true
        }
        guard isNotificationMutedByKeywordLocked(item, settings: settings, isVIP: isVIP) else { return false }
        logDecisionLocked(category, "filterRemoved", item: item, reason: "mutedKeyword")
        return true
    }

    func pruneStateForFilterLocked() -> [BoardEffect] {
        let settings = settingsStore.load()
        var effects: [BoardEffect] = []
        let hasMutedKeywords = !settings.mutedKeywords.isEmpty
        let filtersMessages = settings.filterMode != .priorityAll || hasMutedKeywords

        for i in _snapshot.cards.indices.reversed() {
            let cardVIP = settings.isVIPChannel(title: _snapshot.cards[i].title, thread: _snapshot.cards[i].messages.first?.thread)
            if _snapshot.cards[i].isVIP != cardVIP { _snapshot.cards[i].isVIP = cardVIP }
            guard filtersMessages, !_snapshot.cards[i].isPinned, !cardVIP else { continue }

            let original = _snapshot.cards[i]
            _snapshot.cards[i].messages.removeAll {
                shouldRemoveMessageLocked($0, settings: settings, isVIP: cardVIP, category: "board")
            }
            guard _snapshot.cards[i].messages.count != original.messages.count else { continue }
            cancelInFlightSummaryIfNeededLocked(for: original, to: &effects)
            if _snapshot.cards[i].messages.isEmpty {
                _snapshot.cards.remove(at: i)
                autoExpireGraceByCardId.removeValue(forKey: original.id)
            } else {
                clearCardSummary(&_snapshot.cards[i])
                _snapshot.cards[i].overflowMessageCount = 0
            }
        }

        let beforeSnoozed = _snapshot.snoozedCards.count
        for i in _snapshot.snoozedCards.indices.reversed() {
            let card = _snapshot.snoozedCards[i].card
            let cardVIP = settings.isVIPChannel(title: card.title, thread: card.messages.first?.thread)
            if card.isVIP != cardVIP { _snapshot.snoozedCards[i].card.isVIP = cardVIP }
            guard filtersMessages, !card.isPinned, !cardVIP else { continue }
            _snapshot.snoozedCards[i].card.messages.removeAll {
                shouldRemoveMessageLocked($0, settings: settings, isVIP: cardVIP, category: "board")
            }
            if _snapshot.snoozedCards[i].card.messages.isEmpty {
                _snapshot.snoozedCards.remove(at: i)
            } else if _snapshot.snoozedCards[i].card.messages.count != card.messages.count {
                clearCardSummary(&_snapshot.snoozedCards[i].card)
            }
        }
        if _snapshot.snoozedCards.count != beforeSnoozed {
            effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
        }

        if filtersMessages {
            bannerNotifications.removeAll { banner in
                let isVIP = settings.isVIPChannel(title: banner.title, thread: banner.thread)
                guard shouldRemoveMessageLocked(banner, settings: settings, isVIP: isVIP, category: "toast") else { return false }
                effects.append(.dismissBanner(banner.id))
                return true
            }
        }
        enforceBannerCapacityLocked(to: &effects)

        if !pausedArrivals.isEmpty {
            if filtersMessages {
                prunePausedArrivalsLocked { item in
                    shouldRemoveMessageLocked(item, settings: settings,
                                              isVIP: settings.isVIPChannel(title: item.title, thread: item.thread),
                                              category: "app")
                }
            } else {
                updatePausedCatchUpSnapshotLocked()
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
        for cIdx in mutedCardRestoreBuffer.indices {
            var changed = false
            for mIdx in mutedCardRestoreBuffer[cIdx].messages.indices {
                let previous = mutedCardRestoreBuffer[cIdx].messages[mIdx]
                let updated = reclassifyNotification(previous, rule: rule)
                if updated.priority != previous.priority {
                    mutedCardRestoreBuffer[cIdx].messages[mIdx] = updated
                    changed = true
                }
            }
            if changed { clearCardSummary(&mutedCardRestoreBuffer[cIdx]) }
        }
        for rIdx in _snapshot.recentNotifications.indices {
            _snapshot.recentNotifications[rIdx] = reclassifyNotification(
                _snapshot.recentNotifications[rIdx],
                rule: rule
            )
        }
        if !pausedArrivals.isEmpty {
            for idx in pausedArrivals.indices {
                pausedArrivals[idx] = reclassifyNotification(pausedArrivals[idx], rule: rule)
            }
        }
        var effects = cancelledEffects + applyFilterChangesLocked()
        if !_snapshot.isScreenLocked, settingsStore.load().displayMode != .dedicatedBoard {
            for banner in bannerNotifications where changedBannerIds.contains(banner.id) || banner.priority == .mention {
                appendBannerPresentationLocked(banner, to: &effects)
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
            if keepP1 && settings.isVIPChannel(title: card.title, thread: card.messages.first?.thread) { continue }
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
            let originalCard = _snapshot.cards[idx]
            if keepP1 && settings.isVIPChannel(title: originalCard.title, thread: originalCard.messages.first?.thread) { continue }
            let grace = autoExpireGraceByCardId[_snapshot.cards[idx].id] ?? .distantPast
            func expires(at date: Date, message: DoorayNotification?) -> Bool {
                if let message, message.isTest || (keepP1 && message.priority.isHighPriority) { return false }
                return max(date, grace) < cutoff
            }
            var card = originalCard
            card.messages.removeAll { message in
                guard expires(at: message.deliveredDate, message: message) else { return false }
                logDecisionLocked("board", "dismissed", item: message, reason: "expired")
                return true
            }
            let removedVisible = originalCard.messages.count - card.messages.count
            card.overflowedMessages.removeAll { expires(at: $0.receipt.date, message: $0.protectedPayload) }
            let removedOverflow = originalCard.overflowedMessages.count - card.overflowedMessages.count
            guard removedVisible > 0 || removedOverflow > 0 else { continue }

            removedMessages += removedVisible + removedOverflow
            card.overflowMessageCount -= removedOverflow
            if removedVisible > 0 {
                let remainingVisible = card.messages.count
                for index in card.overflowedMessages.indices.reversed() {
                    guard card.messages.count < maxMessagesPerCard else { break }
                    guard let payload = card.overflowedMessages[index].protectedPayload,
                          keepP1 || payload.isTest else { continue }
                    card.overflowedMessages.remove(at: index)
                    card.overflowMessageCount -= 1
                    card.messages.append(payload)
                }
                if card.messages.count != remainingVisible { sortAndCapMessagesLocked(in: &card) }
                cancelInFlightSummaryIfNeededLocked(for: originalCard, to: &effects)
                clearCardSummary(&card)
            }
            _snapshot.cards[idx] = card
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
