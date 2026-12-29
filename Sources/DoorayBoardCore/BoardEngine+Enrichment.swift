import Foundation

// MARK: - Channel Backfill & Attachment Enrichment

extension BoardEngine {
    @discardableResult
    public func confirmThreads(
        _ threads: [ThreadIdentity], tenantHost: String? = nil, accountGeneration: UInt64? = nil
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for thread in threads where !thread.channelId.isEmpty {
            let key = ThreadAccountChannelKey(tenantHost: tenantHost, channelId: thread.channelId, accountGeneration: accountGeneration)
            guard confirmedThreads[key] != thread else { continue }
            changed = true
            confirmedThreads[key] = thread
            confirmedThreadOrder.removeAll { $0 == key }
            confirmedThreadOrder.append(key)
            if confirmedThreadOrder.count > 500 {
                confirmedThreads.removeValue(forKey: confirmedThreadOrder.removeFirst())
            }
        }
        return changed ? applyConfirmedThreadsLocked(tenantHost: tenantHost, accountGeneration: accountGeneration) : []
    }

    // A reply can be shown before its thread is confirmed. Its title, parent rules and priority then follow.
    private func applyConfirmedThreadsLocked(tenantHost: String?, accountGeneration: UInt64?) -> [BoardEffect] {
        let settings = settingsStore.load()
        let now = clock.now()
        let admission = boardRecoveryAdmissionLocked()
        var effects: [BoardEffect] = []
        var changed = false
        var changedBanners = Set<UUID>()
        func muted(_ message: DoorayNotification) -> Bool {
            !message.isTest && settings.isChannelMuted(message, at: now)
        }
        func update(_ message: inout DoorayNotification) -> Bool {
            guard !message.isTest, message.tenantHost == tenantHost, message.roomReadAccountGeneration == accountGeneration,
                  let id = message.channelId, let thread = confirmedThreads[ThreadAccountChannelKey(
                      tenantHost: tenantHost, channelId: id, accountGeneration: accountGeneration
                  )] else { return false }
            let visible = message.displayIdentity(thread)
            guard visible != message.thread else { return false }
            message.thread = visible
            message = reclassifyNotification(message, rule: settings.mentionRule)
            changed = true
            return true
        }
        func updateCard(_ card: inout ChannelCard) -> Bool {
            var updated = false
            for i in card.retainedMessages.indices {
                if update(&card.retainedMessages[i]) { updated = true }
            }
            guard updated, let latest = card.retainedMessages.first else { return false }
            boundCardRetentionLocked(&card)
            card.isVIP = settings.isVIPChannel(latest)
            return true
        }
        func clearIneligibleSummary(_ card: inout ChannelCard) {
            if !settings.enableOnDeviceSummary || !CardSummaryPolicy.shouldSummarize(card) {
                clearCardSummary(&card)
            }
        }
        for i in mutedCardRestoreBuffer.indices {
            if updateCard(&mutedCardRestoreBuffer[i].card) { clearIneligibleSummary(&mutedCardRestoreBuffer[i].card) }
        }
        for i in _snapshot.dismissedHistory.indices.reversed() {
            guard updateCard(&_snapshot.dismissedHistory[i]) else { continue }
            _snapshot.dismissedHistory[i].retainedMessages.removeAll(where: muted)
            if _snapshot.dismissedHistory[i].retainedMessages.isEmpty { _snapshot.dismissedHistory.remove(at: i) }
            else { clearIneligibleSummary(&_snapshot.dismissedHistory[i]) }
        }
        for i in _snapshot.cards.indices.reversed() {
            let old = _snapshot.cards[i]
            guard updateCard(&_snapshot.cards[i]) else { continue }
            if settings.enableOnDeviceSummary && CardSummaryPolicy.shouldSummarize(_snapshot.cards[i]) {
                invalidateChangedSummaryLocked(for: old, at: i, to: &effects)
            } else {
                cancelInFlightSummaryIfNeededLocked(for: old, to: &effects)
                clearCardSummary(&_snapshot.cards[i])
            }
        }
        var snoozeRemoved = false
        for i in _snapshot.snoozedCards.indices.reversed() {
            guard updateCard(&_snapshot.snoozedCards[i].card) else { continue }
            if let latest = _snapshot.snoozedCards[i].card.retainedMessages.first, muted(latest) {
                _snapshot.snoozedCards.remove(at: i)
                snoozeRemoved = true
            } else {
                clearIneligibleSummary(&_snapshot.snoozedCards[i].card)
            }
        }
        if snoozeRemoved { effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked())) }
        for i in bannerNotifications.indices.reversed() {
            guard update(&bannerNotifications[i]) else { continue }
            if muted(bannerNotifications[i]) { effects.append(.dismissBanner(bannerNotifications.remove(at: i).id)) }
            else { changedBanners.insert(bannerNotifications[i].id) }
        }
        for i in _snapshot.recentNotifications.indices.reversed() {
            guard update(&_snapshot.recentNotifications[i]) else { continue }
            if muted(_snapshot.recentNotifications[i]) { _snapshot.recentNotifications.remove(at: i) }
        }
        for i in pausedArrivals.indices.reversed() {
            guard update(&pausedArrivals[i]) else { continue }
            if muted(pausedArrivals[i]) { pausedArrivals.remove(at: i) }
        }
        guard changed else { return [] }
        updatePausedCatchUpSnapshotLocked()
        for i in _snapshot.cards.indices.reversed() {
            guard let latest = _snapshot.cards[i].retainedMessages.first, muted(latest) else { continue }
            var card = _snapshot.cards.remove(at: i)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            clearCardSummary(&card)
            recordMutedCardForUndoLocked(card)
            autoExpireGraceByCardId.removeValue(forKey: card.id)
        }
        effects += applyFilterAndRenderLocked()
        if canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden {
            for item in bannerNotifications where changedBanners.contains(item.id) { effects.append(.updateBanner(item)) }
        }
        if boardRecoveryOpportunityLocked(since: admission) { retryBoardRecoveriesLocked(to: &effects) }
        return effects
    }

    // A stricter setting also covers retained copies that can be restored without another server lookup.
    package func restrictNotifications(
        tenantHost: String, accountGeneration: UInt64, visibility: MessengerNotificationRule.ContentVisibility
    ) -> [BoardEffect] {
        guard visibility != .everything else { return [] }
        lock.lock()
        defer { lock.unlock() }

        var effects: [BoardEffect] = []
        var didRestrict = false
        func restrict(_ item: inout DoorayNotification) -> Bool {
            guard !item.isTest, item.tenantHost == tenantHost, item.roomReadAccountGeneration == accountGeneration else { return false }
            let previous = item.contentVisibility
            item.restrictContent(to: visibility)
            guard previous != item.contentVisibility else { return false }
            didRestrict = true
            return true
        }
        func restrictCard(_ card: inout ChannelCard) {
            var changed = false
            for i in card.retainedMessages.indices {
                if restrict(&card.retainedMessages[i]) { changed = true }
            }
            guard changed, let latest = card.retainedMessages.first else { return }
            card.title = latest.title
            clearCardSummary(&card)
        }
        for i in _snapshot.cards.indices {
            let before = _snapshot.cards[i]
            restrictCard(&_snapshot.cards[i])
            if before.isSummarizing && !_snapshot.cards[i].isSummarizing {
                cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
            }
        }
        for i in _snapshot.snoozedCards.indices { restrictCard(&_snapshot.snoozedCards[i].card) }
        for i in _snapshot.dismissedHistory.indices { restrictCard(&_snapshot.dismissedHistory[i]) }
        for i in mutedCardRestoreBuffer.indices { restrictCard(&mutedCardRestoreBuffer[i].card) }
        for i in _snapshot.recentNotifications.indices { _ = restrict(&_snapshot.recentNotifications[i]) }
        for i in pausedArrivals.indices { _ = restrict(&pausedArrivals[i]) }
        for i in bannerNotifications.indices where restrict(&bannerNotifications[i]) {
            effects.append(.updateBanner(bannerNotifications[i]))
        }
        if visibility == .nothing {
            recentRoomRules.removeAll { $0.tenantHost == tenantHost && $0.accountGeneration == accountGeneration }
        }
        guard didRestrict else { return [] }
        updatePausedCatchUpSnapshotLocked()
        effects.append(.renderBoard(_snapshot))
        return effects
    }

    /// Adds a downloaded picture to every copy of its message. It changes neither the text, the priority nor the order.
    @discardableResult
    public func applyAttachment(
        notificationId: UUID,
        channelId: String?,
        attachment: NotificationAttachment
    ) -> (applied: Bool, effects: [BoardEffect]) {
        lock.lock()
        defer { lock.unlock() }

        guard attachment.hasContent else { return (false, []) }
        func attach(to messages: inout [DoorayNotification]) -> DoorayNotification? {
            guard let index = messages.firstIndex(where: {
                $0.id == notificationId && $0.conversationChannelId == channelId && $0.contentVisibility == .everything
            }) else { return nil }
            messages[index].attachment = attachment
            return messages[index]
        }
        func attach(to card: inout ChannelCard) -> Bool {
            guard attach(to: &card.retainedMessages) != nil else { return false }
            boundCardRetentionLocked(&card)
            return true
        }
        _ = attach(to: &_snapshot.recentNotifications)
        for index in _snapshot.dismissedHistory.indices { _ = attach(to: &_snapshot.dismissedHistory[index]) }
        for index in mutedCardRestoreBuffer.indices { _ = attach(to: &mutedCardRestoreBuffer[index].card) }
        var applied = attach(to: &pausedArrivals) != nil
        for index in _snapshot.snoozedCards.indices where attach(to: &_snapshot.snoozedCards[index].card) { applied = true }

        var effects: [BoardEffect] = []
        let settings = settingsStore.load()
        if let banner = attach(to: &bannerNotifications) {
            applied = true
            if settings.displayMode != .dedicatedBoard, canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden {
                effects.append(.updateBanner(banner))
            }
        }
        if let index = _snapshot.cards.indices.first(where: { attach(to: &_snapshot.cards[$0]) }) {
            applied = true
            // A picture that arrives later must not highlight its card again.
            if _snapshot.highlightedCardId == _snapshot.cards[index].id {
                _snapshot.highlightedCardId = nil
                _snapshot.pulseHighPriority = false
            }
            if settings.displayMode == .dedicatedBoard, !_snapshot.isScreenLocked, !settings.isBoardHidden {
                effects.append(.renderBoard(_snapshot))
            }
        }
        return (applied, effects)
    }

    @discardableResult
    public func markCardSummarizing(
        cardId: UUID,
        fingerprint: String
    ) -> [BoardEffect] {
        markCardsSummarizing([(cardId: cardId, fingerprint: fingerprint)])
    }

    @discardableResult
    public func markCardsSummarizing(
        _ items: [(cardId: UUID, fingerprint: String)]
    ) -> [BoardEffect] {
        guard !items.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        guard settings.enableOnDeviceSummary else { return [] }

        var changedAny = false
        for item in items {
            guard inFlightSummaryFingerprints.contains(item.fingerprint),
                  let idx = _snapshot.cards.firstIndex(where: { $0.id == item.cardId }),
                  !_snapshot.cards[idx].isSummarizing,
                  CardSummaryPolicy.shouldSummarize(_snapshot.cards[idx]),
                  CardSummaryPolicy.fingerprint(for: _snapshot.cards[idx]) == item.fingerprint else {
                continue
            }
            _snapshot.cards[idx].isSummarizing = true
            changedAny = true
        }
        guard changedAny,
              settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden else {
            return []
        }
        return [.renderBoard(_snapshot)]
    }

    @discardableResult
    public func applyCardSummary(
        cardId: UUID,
        fingerprint: String,
        summary: String?
    ) -> [BoardEffect] {
        applyCardSummary(cardId: cardId, fingerprint: fingerprint, summary: summary, actionTag: nil, isTransientFailure: false)
    }

    @discardableResult
    public func applyCardSummary(
        cardId: UUID,
        fingerprint: String,
        summary: String?,
        actionTag: String? = nil,
        isTransientFailure: Bool,
        timedOut: Bool = false
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        guard settings.enableOnDeviceSummary,
              inFlightSummaryFingerprints.contains(fingerprint),
              let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId }),
              CardSummaryPolicy.shouldSummarize(_snapshot.cards[idx]),
              CardSummaryPolicy.fingerprint(for: _snapshot.cards[idx]) == fingerprint else { return [] }
        inFlightSummaryFingerprints.remove(fingerprint)

        if let rawSummary = summary,
           let clean = CardSummaryPolicy.sanitizeSummary(rawSummary) {
            let cleanTag = CardSummaryPolicy.sanitizeActionTag(actionTag)
            cacheSummaryLocked(CardSummaryResult(text: clean, actionTag: cleanTag), for: fingerprint)
            let changed = (_snapshot.cards[idx].summaryText != clean)
                || (_snapshot.cards[idx].summaryActionTag != cleanTag)
                || _snapshot.cards[idx].isSummarizing
            _snapshot.cards[idx].summaryText = clean
            _snapshot.cards[idx].summaryActionTag = cleanTag
            _snapshot.cards[idx].isSummarizing = false
            guard changed,
                  settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden else {
                return []
            }
            return [.renderBoard(_snapshot)]
        }

        if !isTransientFailure {
            recordFailedSummaryLocked(fingerprint, timedOut: timedOut)
        }
        if _snapshot.cards[idx].isSummarizing {
            _snapshot.cards[idx].isSummarizing = false
            if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                return [.renderBoard(_snapshot)]
            }
        }
        return []
    }

    @discardableResult
    public func refreshSummariesForSettingsChange() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        clearSummaryFailuresLocked()
        let settings = settingsStore.load()
        let isVisible = settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden
        // Enabling out of view must leave the request for the next reveal. Disabling still
        // clears summary state and cancels any existing work, even while out of view.
        guard isVisible || !settings.enableOnDeviceSummary else { return [] }
        var effects: [BoardEffect] = []
        if syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects), isVisible {
            effects.insert(.renderBoard(_snapshot), at: 0)
        }
        return effects
    }
}
