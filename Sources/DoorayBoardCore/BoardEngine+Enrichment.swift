import Foundation

// MARK: - Channel Backfill & Attachment Enrichment

extension BoardEngine {
    public func cachedAttachment(forNotificationId id: UUID) -> NotificationAttachment? {
        lock.lock()
        defer { lock.unlock() }

        if let cached = attachmentCache[id] {
            return cached
        }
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
        return nil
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

        for rIdx in _snapshot.recentNotifications.indices where !_snapshot.recentNotifications[rIdx].isTest {
            if _snapshot.recentNotifications[rIdx].channelId == nil
                && ChannelTitleMatcher.titlesMatch(_snapshot.recentNotifications[rIdx].title, title) {
                _snapshot.recentNotifications[rIdx].channelId = channelId
            }
        }

        for dIdx in _snapshot.dismissedHistory.indices where !_snapshot.dismissedHistory[dIdx].containsOnlyTest {
            if _snapshot.dismissedHistory[dIdx].channelId == nil
                && ChannelTitleMatcher.titlesMatch(_snapshot.dismissedHistory[dIdx].title, title) {
                _snapshot.dismissedHistory[dIdx].channelId = channelId
                for j in _snapshot.dismissedHistory[dIdx].messages.indices where _snapshot.dismissedHistory[dIdx].messages[j].channelId == nil {
                    _snapshot.dismissedHistory[dIdx].messages[j].channelId = channelId
                }
            }
        }

        var effects: [BoardEffect] = []
        if boardUpdated {
            mergeCardsWithSameChannelIdLocked(to: &effects)
            sortAndCapCardsLocked(effects: &effects)
            _snapshot.highlightedCardId = nil
            _snapshot.pulseHighPriority = false
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            let settings = settingsStore.load()
            if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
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
        let combined = [attachment.title ?? "", attachment.text ?? "", attachment.extraSearchableText ?? ""].joined(separator: "\n")
        let mentionsUser = NotificationClassifier.containsMentionKeyword(in: combined, rule: settings.mentionRule)

        updateAttachmentInDismissedHistoryLocked(notificationId: notificationId, attachment: attachment, mentionsUser: mentionsUser)

        // 1. Active board cards
        for cIdx in _snapshot.cards.indices {
            if let mIdx = _snapshot.cards[cIdx].messages.firstIndex(where: { $0.id == notificationId }) {
                let beforePriority = _snapshot.cards[cIdx].highestPriority
                cacheAttachmentLocked(attachment, for: notificationId)
                let upgradedToMention = attachAndPromoteLocked(
                    &_snapshot.cards[cIdx].messages[mIdx],
                    attachment: attachment,
                    mentionsUser: mentionsUser
                )
                let updatedMsg = _snapshot.cards[cIdx].messages[mIdx]
                let cardId = _snapshot.cards[cIdx].id
                var effects: [BoardEffect] = []
                let cardIsVIP = _snapshot.cards[cIdx].isVIP || settings.isVIPChannel(title: _snapshot.cards[cIdx].title)
                if !_snapshot.cards[cIdx].isPinned
                    && isNotificationMutedByKeywordLocked(updatedMsg, settings: settings, isVIP: cardIsVIP) {
                    let beforeCard = _snapshot.cards[cIdx]
                    cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects)
                    _snapshot.cards[cIdx].messages.remove(at: mIdx)
                    _snapshot.cards[cIdx].summaryText = nil
                    _snapshot.cards[cIdx].summaryActionTag = nil
                    _snapshot.cards[cIdx].isSummarizing = false
                    _snapshot.cards[cIdx].overflowMessageCount = 0
                    if _snapshot.cards[cIdx].messages.isEmpty {
                        _snapshot.cards.remove(at: cIdx)
                        autoExpireGraceByCardId.removeValue(forKey: cardId)
                    }
                    if bannerNotifications.contains(where: { $0.id == notificationId }) {
                        bannerNotifications.removeAll { $0.id == notificationId }
                        effects.append(.dismissBanner(notificationId))
                    }
                    sortAndCapCardsLocked(effects: &effects)
                    effects.append(.notifyActiveCountChanged(visibleCountLocked))
                    if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                        syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                        effects.append(.renderBoard(_snapshot))
                    }
                    return (true, effects)
                }
                if let bIdx = bannerNotifications.firstIndex(where: { $0.id == notificationId }) {
                    bannerNotifications[bIdx] = updatedMsg
                }
                let isTest = updatedMsg.isTest
                let afterPriority = _snapshot.cards[cIdx].highestPriority
                if afterPriority != beforePriority {
                    sortAndCapCardsLocked(effects: &effects)
                    if afterPriority == .bot {
                        let filterEffects = pruneStateForFilterLocked()
                        effects.append(contentsOf: filterEffects)
                    }
                    effects.append(.notifyActiveCountChanged(visibleCountLocked))
                }
                _snapshot.highlightedCardId = upgradedToMention ? cardId : nil
                _snapshot.pulseHighPriority = upgradedToMention

                if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                    syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                    effects.append(.renderBoard(_snapshot))
                } else if settings.displayMode != .dedicatedBoard, !_snapshot.isScreenLocked,
                          bannerNotifications.contains(where: { $0.id == notificationId }) {
                    effects.append(attachment.previewData == nil ? .showBanner(updatedMsg) : .updateBanner(updatedMsg))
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
                let cardIsVIP = _snapshot.snoozedCards[sIdx].card.isVIP || settings.isVIPChannel(title: _snapshot.snoozedCards[sIdx].card.title)
                if !_snapshot.snoozedCards[sIdx].card.isPinned
                    && isNotificationMutedByKeywordLocked(promotedMsg, settings: settings, isVIP: cardIsVIP) {
                    _snapshot.snoozedCards[sIdx].card.messages.remove(at: mIdx)
                    if _snapshot.snoozedCards[sIdx].card.messages.isEmpty {
                        _snapshot.snoozedCards.remove(at: sIdx)
                        let nextWake = rescheduleSnoozeWakeLocked()
                        effects.append(.scheduleNextSnoozeWake(at: nextWake))
                    }
                    return (true, effects)
                }
                if upgradedToMention {
                    let entry = _snapshot.snoozedCards.remove(at: sIdx)
                    let nextWake = rescheduleSnoozeWakeLocked()
                    let wokenId = mergeRestoredOrWokenCardLocked(entry.card, to: &effects)
                    sortAndCapCardsLocked(effects: &effects)
                    effects.append(.scheduleNextSnoozeWake(at: nextWake))
                    if settings.displayMode == .dedicatedBoard {
                        _snapshot.highlightedCardId = wokenId
                        _snapshot.pulseHighPriority = true
                        if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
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
            let beforePriority = bannerNotifications[bIdx].priority
            cacheAttachmentLocked(attachment, for: notificationId)
            let upgradedToMention = attachAndPromoteLocked(
                &bannerNotifications[bIdx],
                attachment: attachment,
                mentionsUser: mentionsUser
            )
            let updated = bannerNotifications[bIdx]
            var effects: [BoardEffect] = []
            let isVIP = settings.isVIPChannel(title: updated.title)
            if isNotificationMutedByKeywordLocked(updated, settings: settings, isVIP: isVIP)
                || (!isVIP && !settings.filterMode.allows(updated.priority) && !updated.isTest) {
                bannerNotifications.remove(at: bIdx)
                effects.append(.dismissBanner(updated.id))
                effects.append(.notifyActiveCountChanged(visibleCountLocked))
                return (true, effects)
            }
            if beforePriority != updated.priority {
                effects.append(.notifyActiveCountChanged(visibleCountLocked))
            }
            if !_snapshot.isScreenLocked {
                effects.append(attachment.previewData == nil ? .showBanner(updated) : .updateBanner(updated))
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
                var effects = showBatchLocked([pending], bypassFilter: false, recordInRecentHistory: true)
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
            guard let idx = _snapshot.cards.firstIndex(where: { $0.id == item.cardId }),
                  CardSummaryPolicy.fingerprint(for: _snapshot.cards[idx]) == item.fingerprint,
                  !_snapshot.cards[idx].isSummarizing else {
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
        isTransientFailure: Bool
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        inFlightSummaryFingerprints.remove(fingerprint)
        let settings = settingsStore.load()
        let idx = _snapshot.cards.firstIndex(where: { $0.id == cardId })
        let matchesFingerprint = idx.map { CardSummaryPolicy.fingerprint(for: _snapshot.cards[$0]) == fingerprint } ?? false

        if let rawSummary = summary,
           let clean = CardSummaryPolicy.sanitizeSummary(rawSummary) {
            let cleanTag = CardSummaryPolicy.sanitizeActionTag(actionTag)
            cacheSummaryLocked(CardSummaryResult(text: clean, actionTag: cleanTag), for: fingerprint)
            guard settings.enableOnDeviceSummary,
                  let idx,
                  matchesFingerprint else {
                return []
            }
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
            recordFailedSummaryLocked(fingerprint)
        }
        if let idx, matchesFingerprint, _snapshot.cards[idx].isSummarizing {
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

        failedSummaryFingerprints.removeAll()
        failedSummaryFingerprintOrder.removeAll()
        let settings = settingsStore.load()
        var effects: [BoardEffect] = []
        guard settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden else {
            _ = syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            return effects.filter {
                if case .cancelCardSummary = $0 { return true }
                return false
            }
        }
        let changed = syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        if changed {
            effects.insert(.renderBoard(_snapshot), at: 0)
        }
        return effects
    }
}
