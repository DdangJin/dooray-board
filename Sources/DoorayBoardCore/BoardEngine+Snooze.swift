import Foundation

// MARK: - Snooze & Wake

extension BoardEngine {
    func restoreBannerGroupLocked(
        _ card: ChannelCard, preferredID: UUID?, groupPriority: PriorityTier? = nil,
        userRequested: Bool = false, preserving protectedIDs: Set<UUID> = [],
        to effects: inout [BoardEffect]
    ) {
        guard !_snapshot.isScreenLocked else { return }
        let priority = groupPriority ?? card.highestPriority
        for message in card.messages.reversed() where message.id != preferredID {
            guard upsertBannerLocked(message, groupPriority: priority, userRequested: userRequested,
                                     preserving: protectedIDs, to: &effects) else { return }
            appendBannerPresentationLocked(message, to: &effects)
        }
        if let preferredID, let message = card.messages.first(where: { $0.id == preferredID }),
           upsertBannerLocked(message, groupPriority: priority, userRequested: userRequested,
                              preserving: protectedIDs, to: &effects) {
            appendBannerPresentationLocked(message, to: &effects)
        }
    }

    @discardableResult
    public func snoozeCard(cardId: UUID, duration: TimeInterval) -> [BoardEffect] {
        snoozeCard(cardId: cardId, schedule: .after(duration))
    }

    @discardableResult
    public func snoozeCard(cardId: UUID, schedule: SnoozeSchedule) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let wakeAt = schedule.wakeDate(relativeTo: clock.now()) else { return [] }

        if let banner = bannerNotifications.first(where: { $0.id == cardId }) {
            let group = removeBannerGroupLocked(containing: cardId)
            logMessagesLocked(group, category: "toast", event: "snoozed", reason: "user")
            var effects: [BoardEffect] = []
            removeBoardCopiesLocked(group, to: &effects)
            let isVIP = settingsStore.load().isVIPChannel(title: banner.title, thread: banner.thread)
            // Card messages are newest-first; the snoozed card keeps every message coalesced into the banner.
            var card = ChannelCard(channelId: banner.channelId, title: banner.title, messages: group.reversed(), isPinned: false, isVIP: isVIP)
            mergeIntoSnoozedCardsLocked(&card, wakeAt: wakeAt)
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.dismissBanner(banner.id))
            effects.append(contentsOf: group.map(\.id).filter { $0 != banner.id }.map { .dismissBanner($0) })
            effects.append(contentsOf: [
                .notifyActiveCountChanged(visibleCountLocked),
                .scheduleNextSnoozeWake(at: nextWake),
            ])
            return effects
        }

        guard let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        var card = _snapshot.cards.remove(at: idx)
        logMessagesLocked(card.messages, category: "board", event: "snoozed", reason: "user")
        var effects: [BoardEffect] = []
        cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
        card.isSummarizing = false
        autoExpireGraceByCardId.removeValue(forKey: cardId)
        mergeIntoSnoozedCardsLocked(&card, wakeAt: wakeAt)

        let nextWake = rescheduleSnoozeWakeLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        effects.append(contentsOf: [
            .notifyActiveCountChanged(visibleCountLocked),
            .scheduleNextSnoozeWake(at: nextWake),
            .renderBoard(_snapshot),
        ])
        return effects
    }

    private func mergeIntoSnoozedCardsLocked(_ card: inout ChannelCard, wakeAt: Date) {
        if let existingIdx = _snapshot.snoozedCards.firstIndex(where: { entry in
            if entry.card.id == card.id { return true }
            guard let message = card.messages.first else { return false }
            return entry.card.messages.first?.isSameBannerConversation(as: message) == true
        }) {
            let existing = _snapshot.snoozedCards.remove(at: existingIdx).card
            mergeCardData(into: &card, from: existing, updateTitleFromLatest: false)
        }

        _snapshot.snoozedCards.append(SnoozedCard(card: card, wakeAt: wakeAt))
        _snapshot.snoozedCards.sort { $0.wakeAt < $1.wakeAt }
    }

    @discardableResult
    public func wakeSnoozedCard(cardId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let idx = _snapshot.snoozedCards.firstIndex(where: { $0.id == cardId || $0.card.id == cardId }) else {
            return []
        }
        let entry = _snapshot.snoozedCards.remove(at: idx)
        logMessagesLocked(entry.card.messages, category: "board", event: "snoozeWoke", reason: "user")
        var effects: [BoardEffect] = []
        let targetId = mergeRestoredOrWokenCardLocked(entry.card, to: &effects)
        let nextWake = rescheduleSnoozeWakeLocked()
        sortAndCapCardsLocked(effects: &effects)

        let settings = settingsStore.load()
        _snapshot.displayMode = settings.displayMode
        effects.append(.scheduleNextSnoozeWake(at: nextWake))

        if settings.displayMode == .dedicatedBoard {
            _snapshot.highlightedCardId = targetId
            _snapshot.pulseHighPriority = entry.card.highestPriority.isHighPriority
            if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
            restoreBannerGroupLocked(entry.card, preferredID: nil, userRequested: true, to: &effects)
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
        var effects: [BoardEffect] = []
        for entry in all {
            logMessagesLocked(entry.card.messages, category: "board", event: "snoozeWoke", reason: "wakeAll")
            _ = mergeRestoredOrWokenCardLocked(entry.card, to: &effects)
        }
        sortAndCapCardsLocked(effects: &effects)
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false

        let settings = settingsStore.load()
        _snapshot.displayMode = settings.displayMode
        effects.append(.scheduleNextSnoozeWake(at: nextWake))

        if settings.displayMode == .dedicatedBoard {
            if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
            for entry in all { restoreBannerGroupLocked(entry.card, preferredID: nil, userRequested: true, to: &effects) }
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

    func wakeDueSnoozedCardsLocked() -> [BoardEffect] {
        guard !_snapshot.isScreenLocked else { return [] }
        let now = clock.now()
        let settings = settingsStore.load()
        guard !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) else {
            return []
        }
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
        var effects: [BoardEffect] = []
        for entry in due {
            logMessagesLocked(entry.card.messages, category: "board", event: "snoozeWoke", reason: "due")
            lastId = mergeRestoredOrWokenCardLocked(entry.card, to: &effects)
            if entry.card.highestPriority.isHighPriority {
                anyHighPriority = true
            }
        }
        sortAndCapCardsLocked(effects: &effects)

        _snapshot.displayMode = settings.displayMode
        effects.append(.scheduleNextSnoozeWake(at: nextWake))

        if settings.displayMode == .dedicatedBoard {
            _snapshot.highlightedCardId = lastId
            _snapshot.pulseHighPriority = anyHighPriority
            if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
            for entry in due { restoreBannerGroupLocked(entry.card, preferredID: nil, to: &effects) }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }
}
