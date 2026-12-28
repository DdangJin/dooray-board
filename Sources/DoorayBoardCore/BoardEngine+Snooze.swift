import Foundation

// MARK: - Snooze & Wake

extension BoardEngine {
    var canPresentBackgroundAlertsLocked: Bool { !_snapshot.isScreenLocked }

    // Keep an eligible arrival with its snoozed conversation without changing the wake deadline.
    func retainLockedSnoozedDeliveryLocked(_ item: DoorayNotification) -> Bool {
        guard !canPresentBackgroundAlertsLocked,
              let index = _snapshot.snoozedCards.firstIndex(where: {
                  matchesCardConversationLocked($0.card, item: item)
              }) else { return false }
        mergeIntoSnoozedCardLocked(item, at: index)
        return true
    }

    func mergeIntoSnoozedCardLocked(_ item: DoorayNotification, at index: Int) {
        let copy = ChannelCard(channelId: item.channelId, title: item.title, messages: [item])
        mergeCardData(into: &_snapshot.snoozedCards[index].card, from: copy, updateTitleFromLatest: true)
    }

    func restoreSnoozedBannerLocked(
        _ card: ChannelCard, preferredID: UUID? = nil, groupPriority: PriorityTier? = nil,
        userRequested: Bool = false, mirrorUnpinned: Bool = false,
        preserving protectedIDs: Set<UUID> = [], to effects: inout [BoardEffect]
    ) -> UUID? {
        guard canPresentBackgroundAlertsLocked else { return nil }
        let priority = groupPriority ?? card.highestPriority
        let preserved = protectedIDs.union(card.retainedMessages.lazy.map(\.id))
        let previousBanners = bannerNotifications
        let previousOrder = bannerAdmissionOrder
        let previousNextAdmission = nextBannerAdmission
        let effectStart = effects.count
        var committed = false
        defer {
            // A group can span multiple live banner groups, and a pin also needs board admission.
            if !committed {
                bannerNotifications = previousBanners
                bannerAdmissionOrder = previousOrder
                nextBannerAdmission = previousNextAdmission
                effects.removeSubrange(effectStart...)
            }
        }
        func restore(_ message: DoorayNotification) -> Bool {
            var restored = message
            if !message.foldedReceipts.isEmpty {
                // A receipt independently recalled from this burst is already resident.
                // Replace its standalone row with the restored burst, preserving each receipt once.
                for index in bannerNotifications.indices.reversed() where
                    restored.sharesFoldedDelivery(with: bannerNotifications[index]) {
                    let visible = bannerNotifications[index]
                    restored.mergeFoldedReceipts(from: visible, limit: maxReceiptsPerCardRow)
                    if visible.id != restored.id {
                        bannerNotifications.remove(at: index)
                        effects.append(.dismissBanner(visible.id))
                    }
                }
            } else if let visible = bannerNotifications.first(where: { $0.id == message.id && $0.foldedReceipts.isEmpty }) {
                restored = message.mergingDelivery(visible, rule: settingsStore.load().mentionRule)
            }
            guard let banner = upsertBannerLocked(restored, groupPriority: priority, userRequested: userRequested,
                                                  preserving: preserved, to: &effects) else { return false }
            appendBannerPresentationLocked(banner, to: &effects)
            return true
        }
        for message in card.retainedMessages.reversed() where message.id != preferredID {
            guard restore(message) else { return nil }
        }
        if let preferredID, let message = card.retainedMessages.first(where: { $0.id == preferredID }) {
            guard restore(message) else { return nil }
        }
        let targetID: UUID
        if card.isPinned {
            guard let admitted = admitBoardRecoveryLocked(card, to: &effects) else { return nil }
            targetID = admitted
        } else if mirrorUnpinned {
            targetID = mergeRestoredOrWokenCardLocked(card, to: &effects)
        } else {
            targetID = card.id
        }
        committed = true
        return targetID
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
            // Match the banner's date order, with the last arrival first on ties.
            let messages = group.reversed().sorted { $0.deliveredDate > $1.deliveredDate }
            let latest = messages[0]
            let primaryID = messages.lazy.compactMap(\.conversationChannelId).first
            let isVIP = settingsStore.load().isVIPChannel(title: latest.title, thread: latest.thread)
            var card = ChannelCard(channelId: primaryID, title: latest.title, messages: messages, isPinned: false, isVIP: isVIP)
            if let index = findCardIndexLocked(latest), _snapshot.cards[index].isPinned,
               _snapshot.cards[index].retainedMessages.contains(where: { row in
                   group.contains { row.hasSameLocalDelivery(as: $0) || row.sharesFoldedDelivery(with: $0) }
               }) {
                // Re-snoozing a banner restored from the board moves its pin back to the snooze.
                var pinned = removeCardForSnoozeLocked(at: index, to: &effects)
                mergeCardData(into: &pinned, from: card, updateTitleFromLatest: true)
                card = pinned
            }
            removeBoardCopiesLocked(group, to: &effects)
            mergeIntoSnoozedCardsLocked(&card, wakeAt: wakeAt)
            effects.append(.dismissBanner(banner.id))
            effects.append(contentsOf: group.map(\.id).filter { $0 != banner.id }.map { .dismissBanner($0) })
            effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
            retryDueBannerSnoozesLocked(to: &effects)
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            return effects
        }

        guard let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        var effects: [BoardEffect] = []
        var card = removeCardForSnoozeLocked(at: idx, to: &effects)
        logMessagesLocked(card.retainedMessages, category: "board", event: "snoozed", reason: "user")
        mergeIntoSnoozedCardsLocked(&card, wakeAt: wakeAt)

        let nextWake = rescheduleSnoozeWakeLocked()
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false
        effects.append(contentsOf: [
            .notifyActiveCountChanged(visibleCountLocked),
            .scheduleNextSnoozeWake(at: nextWake),
            .renderBoard(_snapshot),
        ])
        retryBoardRecoveriesLocked(to: &effects)
        return effects
    }

    private func removeCardForSnoozeLocked(at index: Int, to effects: inout [BoardEffect]) -> ChannelCard {
        var card = _snapshot.cards.remove(at: index)
        cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
        card.isSummarizing = false
        autoExpireGraceByCardId.removeValue(forKey: card.id)
        return card
    }

    private func mergeIntoSnoozedCardsLocked(_ card: inout ChannelCard, wakeAt: Date) {
        if let existingIdx = _snapshot.snoozedCards.firstIndex(where: { entry in
            if entry.card.id == card.id { return true }
            guard let message = card.conversationAnchor else { return false }
            return matchesCardConversationLocked(entry.card, item: message)
        }) {
            let existing = _snapshot.snoozedCards.remove(at: existingIdx).card
            mergeCardData(into: &card, from: existing, updateTitleFromLatest: false)
        } else if card.messageDisplayLimit == nil {
            // Fresh banner conversions have not passed through board insertion or a card merge.
            card.messageDisplayLimit = maxMessagesPerCard
            boundCardRetentionLocked(&card)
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
        let entry = _snapshot.snoozedCards[idx]
        let settings = settingsStore.load()
        var effects: [BoardEffect] = []
        guard let targetId = restoreSnoozedCardLocked(entry.card, mode: settings.displayMode,
                                                     userRequested: true, to: &effects) else { return [] }
        _snapshot.snoozedCards.remove(at: idx)
        logMessagesLocked(entry.card.retainedMessages, category: "board", event: "snoozeWoke", reason: "user")
        let nextWake = rescheduleSnoozeWakeLocked()
        sortAndCapCardsLocked(effects: &effects)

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
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }

    @discardableResult
    public func wakeAllSnoozedCards() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard !_snapshot.snoozedCards.isEmpty else { return [] }
        let settings = settingsStore.load()
        let isBanner = settings.displayMode == .banner
        guard !isBanner || !_snapshot.isScreenLocked else { return [] }

        var remaining: [SnoozedCard] = []
        var recovered: Set<UUID> = []
        var effects: [BoardEffect] = []
        for entry in _snapshot.snoozedCards {
            guard let id = restoreSnoozedCardLocked(entry.card, mode: settings.displayMode,
                                                   userRequested: true, preserving: recovered, to: &effects) else {
                remaining.append(entry)
                continue
            }
            recordRecoveredIDsLocked(entry.card, targetId: id, mode: settings.displayMode, in: &recovered)
            logMessagesLocked(entry.card.retainedMessages, category: "board", event: "snoozeWoke", reason: "wakeAll")
        }
        guard remaining.count < _snapshot.snoozedCards.count else { return [] }
        _snapshot.snoozedCards = remaining
        let nextWake = rescheduleSnoozeWakeLocked(after: clock.now())
        sortAndCapCardsLocked(effects: &effects)
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false

        _snapshot.displayMode = settings.displayMode
        effects.append(.scheduleNextSnoozeWake(at: nextWake))

        if settings.displayMode == .dedicatedBoard {
            if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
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

    func retryBoardRecoveriesLocked(preserving transferred: Set<UUID> = [], to effects: inout [BoardEffect]) {
        guard _snapshot.displayMode == .dedicatedBoard else { return }
        let recovered = restoreMutedCardsFromBufferLocked(preserving: transferred, to: &effects)
        retryDueSnoozesLocked(preserving: recovered, to: &effects)
        guard !bannerNotifications.isEmpty else { return }
        let settings = settingsStore.load()
        guard !transferBannersToBoardLocked(settings: settings, to: &effects).isEmpty else {
            return
        }
        if !_snapshot.isScreenLocked && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
    }

    func retryDueBannerSnoozesLocked(to effects: inout [BoardEffect]) {
        guard _snapshot.displayMode == .banner else { return }
        retryDueSnoozesLocked(to: &effects)
    }

    func retryDueSnoozesLocked(preserving recovered: Set<UUID> = [], to effects: inout [BoardEffect]) {
        guard let first = _snapshot.snoozedCards.first, first.wakeAt <= clock.now() else { return }
        effects.append(contentsOf: wakeDueSnoozedCardsLocked(preserving: recovered))
    }

    func restoreSnoozedCardLocked(
        _ card: ChannelCard, mode: DisplayMode, preferredID: UUID? = nil,
        userRequested: Bool = false, preserving recovered: Set<UUID> = [],
        to effects: inout [BoardEffect]
    ) -> UUID? {
        if mode == .banner {
            return restoreSnoozedBannerLocked(card, preferredID: preferredID, userRequested: userRequested,
                                              mirrorUnpinned: true, preserving: recovered, to: &effects)
        }
        return admitBoardRecoveryLocked(card, preserving: recovered, to: &effects)
    }

    func wakeSnoozesForVerifiedRoomArrivalLocked(
        _ message: DoorayNotification, mode: DisplayMode, to effects: inout [BoardEffect]
    ) -> Bool {
        guard let room = message.verifiedMuteChannelId, let sequence = message.channelSeq else { return false }
        var woke = false
        for index in _snapshot.snoozedCards.indices.reversed() {
            let card = _snapshot.snoozedCards[index].card
            guard card.conversationAnchor?.verifiedMuteChannelId == room,
                  matchesCardConversationLocked(card, item: message),
                  card.retainedMessages.allSatisfy({ retained in
                      guard !retained.containsLocalReceipt(matching: message) else { return false }
                      // Sequence orders verified messages even when OS notification dates tie.
                      if let previous = retained.channelSeq, previous > 0 { return previous < sequence }
                      return retained.deliveredDate < message.deliveredDate
                  }) else { continue }
            if mode == .banner {
                guard restoreSnoozedBannerLocked(card, groupPriority: min(card.highestPriority, message.priority),
                                                preserving: [message.id], to: &effects) != nil else { continue }
            } else {
                guard admitBoardRecoveryLocked(card, to: &effects) != nil else { continue }
            }
            _snapshot.snoozedCards.remove(at: index)
            logMessagesLocked(card.retainedMessages, category: "board", event: "snoozeWoke", reason: "newMessage")
            woke = true
        }
        if woke {
            sortAndCapCardsLocked(effects: &effects)
            effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
        }
        return woke
    }

    @discardableResult
    func wakeSnoozedMentionLocked(
        at index: Int, message: DoorayNotification, settings: SettingsSnapshot, to effects: inout [BoardEffect]
    ) -> Bool {
        guard canPresentBackgroundAlertsLocked,
              let wokenID = restoreSnoozedCardLocked(_snapshot.snoozedCards[index].card,
                                                      mode: settings.displayMode, preferredID: message.id,
                                                      to: &effects) else { return false }

        let entry = _snapshot.snoozedCards.remove(at: index)
        logMessagesLocked(entry.card.retainedMessages, category: "board", event: "snoozeWoke", reason: "mentionPromotion")
        let nextWake = rescheduleSnoozeWakeLocked()
        sortAndCapCardsLocked(effects: &effects)
        effects.append(.scheduleNextSnoozeWake(at: nextWake))
        if settings.displayMode == .dedicatedBoard {
            _snapshot.highlightedCardId = wokenID
            _snapshot.pulseHighPriority = true
            if !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                effects.append(.renderBoard(_snapshot))
            }
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.notifyPromotedToMention)
        appendHighPrioritySoundIfNeededLocked(isTest: message.isTest, settings: settings, to: &effects)
        return true
    }

    private func recordRecoveredIDsLocked(_ card: ChannelCard, targetId: UUID, mode: DisplayMode, in recovered: inout Set<UUID>) {
        if mode == .banner { recovered.formUnion(card.retainedMessages.lazy.map(\.id)) }
        else { recovered.insert(targetId) }
    }

    func wakeDueSnoozedCardsLocked(preserving previouslyRecovered: Set<UUID> = []) -> [BoardEffect] {
        guard canPresentBackgroundAlertsLocked else { return [] }
        let now = clock.now()
        let settings = settingsStore.load()
        guard !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) else {
            return []
        }
        let due = _snapshot.snoozedCards.prefix { $0.wakeAt <= now }
        var admitted: Set<UUID> = []
        var recovered = previouslyRecovered
        var lastId: UUID?
        var anyHighPriority = false
        var effects: [BoardEffect] = []
        for entry in due {
            guard let id = restoreSnoozedCardLocked(entry.card, mode: settings.displayMode,
                                                   preserving: recovered, to: &effects) else { continue }
            recordRecoveredIDsLocked(entry.card, targetId: id, mode: settings.displayMode, in: &recovered)
            admitted.insert(entry.id)
            logMessagesLocked(entry.card.retainedMessages, category: "board", event: "snoozeWoke", reason: "due")
            lastId = id
            anyHighPriority = anyHighPriority || entry.card.highestPriority.isHighPriority
        }
        if !admitted.isEmpty { _snapshot.snoozedCards.removeAll { admitted.contains($0.id) } }
        // A capacity-blocked card keeps its deadline but only retries on an admission opportunity.
        let nextWake = rescheduleSnoozeWakeLocked(after: now)
        guard !admitted.isEmpty else { return [] }

        sortAndCapCardsLocked(effects: &effects)
        _snapshot.displayMode = settings.displayMode
        effects.append(.scheduleNextSnoozeWake(at: nextWake))

        if settings.displayMode == .dedicatedBoard {
            _snapshot.highlightedCardId = lastId
            _snapshot.pulseHighPriority = anyHighPriority
            if !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            }
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            effects.append(.renderBoard(_snapshot))
        } else {
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
        }
        return effects
    }
}
