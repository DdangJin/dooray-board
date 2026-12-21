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
            if let att = card.retainedMessages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        for entry in _snapshot.snoozedCards {
            if let att = entry.card.retainedMessages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        if let att = bannerNotifications.first(where: { $0.id == id })?.attachment {
            return att
        }
        for card in _snapshot.dismissedHistory {
            if let att = card.retainedMessages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        return nil
    }

    @discardableResult
    public func backfillChannelId(title: String, channelId: String, tenantHost: String? = nil)
        -> (backfilled: [DoorayNotification], effects: [BoardEffect])
    {
        lock.lock()
        defer { lock.unlock() }

        guard !channelId.isEmpty, tenantHost == nil || tenantHost == deepLinkResolver?.apiHost?.lowercased() else {
            return ([], [])
        }

        return reconcileChannelsLocked(mapping: (title, channelId), tenantHost: tenantHost)
    }

    @discardableResult
    public func confirmThreads(_ threads: [ThreadIdentity], tenantHost: String? = nil) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for thread in threads where !thread.channelId.isEmpty {
            let key = TenantChannelKey(tenantHost: tenantHost, channelId: thread.channelId)
            guard confirmedThreads[key] != thread else { continue }
            changed = true
            confirmedThreads[key] = thread
            confirmedThreadOrder.removeAll { $0 == key }
            confirmedThreadOrder.append(key)
            if confirmedThreadOrder.count > 500 {
                confirmedThreads.removeValue(forKey: confirmedThreadOrder.removeFirst())
            }
        }
        return changed ? reconcileChannelsLocked(mapping: nil, tenantHost: tenantHost).effects : []
    }

    private func reconcileChannelsLocked(mapping: (title: String, id: String)?, tenantHost: String?)
        -> (backfilled: [DoorayNotification], effects: [BoardEffect])
    {
        let settings = settingsStore.load()
        let now = clock.now()
        var backfilled: [DoorayNotification] = []
        var effects: [BoardEffect] = []
        var changed = false
        var changedBanners = Set<UUID>()
        let canUseCurrentMapping = tenantHost == nil || tenantHost == deepLinkResolver?.apiHost?.lowercased()
        func backfillId(for title: String, titleMapping: ChannelTitleMatcher.CachedTitleMapping?) -> String? {
            guard let mapping, ChannelTitleMatcher.titlesMatch(title, mapping.title),
                  titleMapping == nil || titleMapping == .unique(mapping.id) else { return nil }
            return mapping.id
        }
        if canUseCurrentMapping {
            // Broadcast evidence can outlive its notification row. Reconcile it under the same
            // title and tenant rules so a title gaining an ID is not evidence of another room.
            for index in recentStandaloneBodies.indices {
                let observation = recentStandaloneBodies[index]
                guard observation.allowsTitleMapping, observation.channelKey.tenantHost == tenantHost else { continue }
                let title = observation.title
                let titleMapping = channelMappingForTitleLocked(title, settings: settings)
                switch observation.channelKey.room {
                case .title:
                    guard let id = backfillId(for: title, titleMapping: titleMapping) else { continue }
                    recentStandaloneBodies[index].channelKey = LearnedRoomKey(
                        tenantHost: tenantHost, channelId: id, normalizedTitle: ChannelTitleMatcher.normalize(title)
                    )
                case .channel(let id):
                    guard let titleMapping, titleMapping != .unique(id) else { continue }
                    recentStandaloneBodies[index].channelKey = LearnedRoomKey(
                        tenantHost: tenantHost, channelId: nil, normalizedTitle: ChannelTitleMatcher.normalize(title)
                    )
                }
            }
        }
        func muted(_ message: DoorayNotification) -> Bool {
            !message.isTest && settings.isChannelMuted(message, at: now)
        }
        func update(_ message: inout DoorayNotification, enrich: Bool = false, observeEnvelope: Bool = false) -> Bool {
            guard !message.isTest, !message.hasUnverifiedHistoricalOrigin,
                  message.tenantHost == tenantHost else { return false }
            let titleMapping = canUseCurrentMapping && (message.channelId == nil || message.channelIdInferredFromTitle)
                ? channelMappingForTitleLocked(message.title, settings: settings) : nil
            if message.channelIdInferredFromTitle, let channelId = message.channelId,
               let titleMapping, titleMapping != .unique(channelId) {
                discardAttachmentLocked(for: message.id)
                message.revokeTitleInferredChannel()
                message.hasAmbiguousConversationTitle = titleMapping == .ambiguous
                message = reclassifyNotification(message, rule: settings.mentionRule)
                changed = true
                return true
            }
            var mapped = false
            if message.channelId == nil, message.thread == nil,
               let id = backfillId(for: message.title, titleMapping: titleMapping) {
                message.channelId = id
                message.channelIdInferredFromTitle = true
                message.hasAmbiguousConversationTitle = false
                mapped = true
            }
            guard let id = message.channelId else {
                guard titleMapping == .ambiguous, !message.hasAmbiguousConversationTitle else { return false }
                message.hasAmbiguousConversationTitle = true
                changed = true
                return true
            }
            if let thread = confirmedThreads[TenantChannelKey(tenantHost: tenantHost, channelId: id)],
               thread != message.thread {
                if let issue = message.confirmThread(thread), observeEnvelope {
                    envelopeAnomalies.record(issue, source: "os", logger: logger)
                }
                message = reclassifyNotification(message, rule: settings.mentionRule)
            } else if !mapped { return false }
            if mapped && enrich && !muted(message) { backfilled.append(message) }
            changed = true
            return true
        }
        func updateCard(_ card: inout ChannelCard, enrich: Bool = false) -> Bool {
            var updated = false
            for i in card.retainedMessages.indices {
                if update(&card.retainedMessages[i], enrich: enrich) { updated = true }
            }
            guard updated, let latest = card.retainedMessages.first else { return false }
            card.channelId = card.retainedMessages.allSatisfy { $0.channelId == latest.channelId } ? latest.channelId : nil
            boundCardRetentionLocked(&card)
            card.isVIP = settings.isVIPChannel(title: card.title, thread: latest.thread)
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
            guard updateCard(&_snapshot.cards[i], enrich: true) else { continue }
            if settings.enableOnDeviceSummary && CardSummaryPolicy.shouldSummarize(_snapshot.cards[i]) {
                invalidateChangedSummaryLocked(for: old, at: i, to: &effects)
            } else {
                cancelInFlightSummaryIfNeededLocked(for: old, to: &effects)
                clearCardSummary(&_snapshot.cards[i])
            }
        }
        var snoozeRemoved = false
        for i in _snapshot.snoozedCards.indices.reversed() {
            guard updateCard(&_snapshot.snoozedCards[i].card, enrich: true) else { continue }
            for index in repartitionSnoozedCardLocked(at: i, settings: settings).reversed() {
                if let latest = _snapshot.snoozedCards[index].card.retainedMessages.first, muted(latest) {
                    _snapshot.snoozedCards.remove(at: index)
                    snoozeRemoved = true
                } else {
                    clearIneligibleSummary(&_snapshot.snoozedCards[index].card)
                }
            }
        }
        if snoozeRemoved { effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked())) }
        for i in bannerNotifications.indices.reversed() {
            guard update(&bannerNotifications[i], enrich: true) else { continue }
            if muted(bannerNotifications[i]) { effects.append(.dismissBanner(bannerNotifications.remove(at: i).id)) }
            else { changedBanners.insert(bannerNotifications[i].id) }
        }
        for i in _snapshot.recentNotifications.indices.reversed() {
            // Count late confirmation once, not once per banner, card and history copy.
            guard update(&_snapshot.recentNotifications[i], observeEnvelope: true) else { continue }
            if muted(_snapshot.recentNotifications[i]) { _snapshot.recentNotifications.remove(at: i) }
        }
        for i in pausedArrivals.indices.reversed() {
            guard update(&pausedArrivals[i]) else { continue }
            if muted(pausedArrivals[i]) { pausedArrivals.remove(at: i) }
        }
        var newlyVIP: [DoorayNotification] = []
        for id in pendingFilteredOrder {
            guard var pending = pendingFilteredForEnrichment[id] else { continue }
            let previous = pending.item
            guard update(&pending.item) else { continue }
            let item = pending.item
            let isVIP = settings.isVIPChannel(title: item.title, thread: item.thread)
            if muted(item) || isNotificationMutedByKeywordLocked(item, settings: settings, isVIP: isVIP) {
                removePendingEnrichmentLocked(id)
            } else if item.recId > 0, let thread = item.thread, thread != previous.thread, isVIP,
                      !settings.filterMode.allows(previous.priority),
                      !settings.isVIPChannel(title: previous.title, thread: previous.thread),
                      item.channelSeq != nil || threadReadThrough[TenantChannelKey(
                          tenantHost: item.tenantHost, channelId: thread.channelId
                      )] == nil {
                // With a read cursor, an unsequenced reply must wait for correlation to establish whether it is unread.
                removePendingEnrichmentLocked(id)
                newlyVIP.append(item)
            } else {
                if item.channelId == nil {
                    pending.awaitingAttachment = false
                } else if previous.channelId == nil, canQueueForMentionPromotionLocked(item, settings: settings) {
                    pending.awaitingAttachment = true
                    backfilled.append(item)
                }
                pendingFilteredForEnrichment[id] = pending
            }
        }
        guard changed else { return ([], []) }
        updatePausedCatchUpSnapshotLocked()
        let boardCountBeforeReconcile = _snapshot.cards.count
        repartitionBoardCardsLocked(settings: settings, to: &effects)
        for i in _snapshot.cards.indices.reversed() {
            guard let latest = _snapshot.cards[i].retainedMessages.first, muted(latest) else { continue }
            var card = _snapshot.cards.remove(at: i)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            clearCardSummary(&card)
            recordMutedCardForUndoLocked(card)
            autoExpireGraceByCardId.removeValue(forKey: card.id)
        }
        effects += applyFilterChangesLocked(retryBoardRecoveries: _snapshot.cards.count < boardCountBeforeReconcile)
        for item in bannerNotifications where changedBanners.contains(item.id) { effects.append(.updateBanner(item)) }
        if let mapping {
            for item in backfilled where NotificationClassifier.shouldEnrich(item) {
                effects.append(.requestAttachmentEnrichment(notification: item, channelId: mapping.id))
            }
        }
        effects += showBatchLocked(newlyVIP, bypassFilter: false, origin: .enrichment)
        return (backfilled, effects)
    }

    @discardableResult
    public func applyAttachment(
        notificationId: UUID,
        channelId: String?,
        attachment: NotificationAttachment
    ) -> (applied: Bool, effects: [BoardEffect]) {
        lock.lock()
        defer { lock.unlock() }

        // A verified reply can move every copy to another room without changing the delivery UUID.
        func matchesRequest(_ message: DoorayNotification) -> Bool {
            message.containsReceipt(id: notificationId) && (message.thread?.channelId ?? message.channelId) == channelId
        }

        guard attachment.hasContent else {
            guard let pending = pendingFilteredForEnrichment[notificationId], matchesRequest(pending.item) else {
                return (false, [])
            }
            if pending.item.recId == 0 {
                removePendingEnrichmentLocked(notificationId)
            } else {
                pendingFilteredForEnrichment[notificationId]?.awaitingAttachment = false
            }
            return (false, [])
        }

        let settings = settingsStore.load()
        let now = clock.now()
        let rule = settings.mentionRule

        func isolateForAttachment(_ messages: inout [DoorayNotification], at index: Int) -> FoldedReceiptSplit? {
            guard messages[index].attachment != attachment else { return nil }
            return isolateFoldedReceiptLocked(in: &messages, at: index, id: notificationId)
        }
        func updateStoredCard(_ card: inout ChannelCard) {
            guard let index = card.retainedMessages.firstIndex(where: matchesRequest) else { return }
            let split = isolateForAttachment(&card.retainedMessages, at: index)
            _ = attachAndReclassifyLocked(&card.retainedMessages[index], attachment: attachment, rule: rule)
            let regrouped = regroupEnrichedBotReceiptLocked(in: &card, at: index)
            if split != nil || regrouped {
                sortAndCapMessagesLocked(in: &card)
                clearCardSummary(&card)
            } else {
                boundCardRetentionLocked(&card)
            }
        }
        for index in _snapshot.dismissedHistory.indices {
            updateStoredCard(&_snapshot.dismissedHistory[index])
        }
        for index in mutedCardRestoreBuffer.indices {
            updateStoredCard(&mutedCardRestoreBuffer[index].card)
        }
        if let index = _snapshot.recentNotifications.firstIndex(where: matchesRequest) {
            _ = attachAndReclassifyLocked(&_snapshot.recentNotifications[index], attachment: attachment, rule: rule)
        }

        let matchedPausedArrival = pausedArrivals.firstIndex(where: matchesRequest)
        var digestChanged = false
        if let index = matchedPausedArrival {
            let wasImportant = pausedArrivals[index].priority.isHighPriority
            _ = attachAndReclassifyLocked(&pausedArrivals[index], attachment: attachment, rule: rule)
            let updated = pausedArrivals[index]
            let isVIP = settings.isVIPChannel(title: updated.title, thread: updated.thread)
            if shouldRemoveMessageLocked(updated, settings: settings, isVIP: isVIP, category: "app") {
                pausedArrivals.remove(at: index)
                digestChanged = true
            } else {
                digestChanged = wasImportant != updated.priority.isHighPriority
            }
            if digestChanged { updatePausedCatchUpSnapshotLocked() }
        }
        func result(_ applied: Bool, _ effects: [BoardEffect] = []) -> (applied: Bool, effects: [BoardEffect]) {
            // Refresh Quick Control even when no board card or banner was affected.
            if digestChanged && !effects.contains(.notifyActiveCountChanged(visibleCountLocked)) {
                return (applied, effects + [.notifyActiveCountChanged(visibleCountLocked)])
            }
            return (applied, effects)
        }

        func appendActiveMentionPromotionEffects(isTest: Bool, to effects: inout [BoardEffect]) {
            effects.append(.notifyPromotedToMention)
            // An automatic attachment update must not spend the sound cooldown during pause.
            if !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
                appendHighPrioritySoundIfNeededLocked(isTest: isTest, settings: settings, now: now, to: &effects)
            }
        }

        // 1. Active board cards
        for cIdx in _snapshot.cards.indices {
            if let mIdx = _snapshot.cards[cIdx].retainedMessages.firstIndex(where: matchesRequest) {
                let beforePriority = _snapshot.cards[cIdx].highestPriority
                let beforeCard = _snapshot.cards[cIdx].isSummarizing || !inFlightSummaryFingerprints.isEmpty
                    || _snapshot.cards[cIdx].summaryText != nil || _snapshot.cards[cIdx].summaryActionTag != nil
                    ? _snapshot.cards[cIdx] : nil
                let beforeRetentionCount = _snapshot.cards[cIdx].totalMessageCount
                let split = isolateForAttachment(&_snapshot.cards[cIdx].retainedMessages, at: mIdx)
                let bannerIndex = bannerNotifications.firstIndex(where: matchesRequest)
                let bannerSplit = bannerIndex.flatMap { isolateForAttachment(&bannerNotifications, at: $0) }
                if let bannerSplit { inheritBannerAdmissionLocked(bannerSplit) }
                cacheAttachmentLocked(attachment, for: notificationId)
                let upgradedToMention = attachAndReclassifyLocked(
                    &_snapshot.cards[cIdx].retainedMessages[mIdx],
                    attachment: attachment,
                    rule: rule
                )
                let updatedMsg = _snapshot.cards[cIdx].retainedMessages[mIdx]
                let cardId = _snapshot.cards[cIdx].id
                var effects: [BoardEffect] = []
                let cardIsVIP = _snapshot.cards[cIdx].isVIP || settings.isVIPChannel(title: _snapshot.cards[cIdx].title, thread: _snapshot.cards[cIdx].thread)
                if !_snapshot.cards[cIdx].isPinned
                    && shouldRemoveMessageLocked(updatedMsg, settings: settings, isVIP: cardIsVIP, category: "board") {
                    if let beforeCard { cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects) }
                    _snapshot.cards[cIdx].retainedMessages.remove(at: mIdx)
                    _snapshot.cards[cIdx].summaryText = nil
                    _snapshot.cards[cIdx].summaryActionTag = nil
                    _snapshot.cards[cIdx].isSummarizing = false
                    let removedCard = _snapshot.cards[cIdx].retainedMessages.isEmpty
                    if removedCard {
                        _snapshot.cards.remove(at: cIdx)
                        autoExpireGraceByCardId.removeValue(forKey: cardId)
                    }
                    if let bannerIndex {
                        bannerNotifications.remove(at: bannerIndex)
                        effects.append(.dismissBanner(notificationId))
                    }
                    if split != nil, !removedCard { sortAndCapMessagesLocked(in: &_snapshot.cards[cIdx]) }
                    if let bannerSplit { presentSplitBannerLocked(bannerSplit, to: &effects) }
                    sortAndCapCardsLocked(effects: &effects)
                    if bannerIndex != nil { retryDueBannerSnoozesLocked(to: &effects) }
                    if !effects.contains(.notifyActiveCountChanged(visibleCountLocked)) {
                        effects.append(.notifyActiveCountChanged(visibleCountLocked))
                    }
                    if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                        syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                        effects.append(.renderBoard(_snapshot))
                    }
                    if removedCard { retryBoardRecoveriesLocked(to: &effects) }
                    return result(true, effects)
                }
                let regrouped = regroupEnrichedBotReceiptLocked(in: &_snapshot.cards[cIdx], at: mIdx)
                if split != nil || regrouped {
                    sortAndCapMessagesLocked(in: &_snapshot.cards[cIdx])
                } else {
                    boundCardRetentionLocked(&_snapshot.cards[cIdx])
                }
                if let beforeCard {
                    invalidateChangedSummaryLocked(for: beforeCard, at: cIdx, to: &effects)
                }
                if let bannerIndex {
                    _ = attachAndReclassifyLocked(&bannerNotifications[bannerIndex], attachment: attachment, rule: rule)
                }
                if let bannerSplit {
                    enforceBannerCapacityLocked(to: &effects)
                    presentSplitBannerLocked(bannerSplit, to: &effects)
                }
                let afterPriority = _snapshot.cards[cIdx].highestPriority
                let retentionCountChanged = _snapshot.cards[cIdx].totalMessageCount != beforeRetentionCount
                if afterPriority != beforePriority { sortAndCapCardsLocked(effects: &effects) }
                if upgradedToMention || afterPriority != beforePriority || retentionCountChanged {
                    effects.append(.notifyActiveCountChanged(visibleCountLocked))
                }
                _snapshot.highlightedCardId = upgradedToMention ? cardId : nil
                _snapshot.pulseHighPriority = upgradedToMention

                if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                    syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                    effects.append(.renderBoard(_snapshot))
                } else if settings.displayMode != .dedicatedBoard, !_snapshot.isScreenLocked,
                          bannerSplit == nil, let bannerIndex {
                    let banner = bannerNotifications[bannerIndex]
                    if attachment.previewData == nil { appendBannerPresentationLocked(banner, to: &effects) }
                    else { effects.append(.updateBanner(banner)) }
                }
                if upgradedToMention {
                    appendActiveMentionPromotionEffects(isTest: updatedMsg.isTest, to: &effects)
                }
                return result(true, effects)
            }
        }

        // 2. Snoozed cards
        for sIdx in _snapshot.snoozedCards.indices {
            if let mIdx = _snapshot.snoozedCards[sIdx].card.retainedMessages.firstIndex(where: matchesRequest) {
                let split = isolateForAttachment(&_snapshot.snoozedCards[sIdx].card.retainedMessages, at: mIdx)
                cacheAttachmentLocked(attachment, for: notificationId)
                let upgradedToMention = attachAndReclassifyLocked(
                    &_snapshot.snoozedCards[sIdx].card.retainedMessages[mIdx],
                    attachment: attachment,
                    rule: rule
                )
                let promotedMsg = _snapshot.snoozedCards[sIdx].card.retainedMessages[mIdx]
                let isTest = promotedMsg.isTest

                var effects: [BoardEffect] = []
                let cardIsVIP = _snapshot.snoozedCards[sIdx].card.isVIP || settings.isVIPChannel(title: _snapshot.snoozedCards[sIdx].card.title, thread: _snapshot.snoozedCards[sIdx].card.thread)
                if !_snapshot.snoozedCards[sIdx].card.isPinned
                    && shouldRemoveMessageLocked(promotedMsg, settings: settings, isVIP: cardIsVIP, category: "board") {
                    _snapshot.snoozedCards[sIdx].card.retainedMessages.remove(at: mIdx)
                    if _snapshot.snoozedCards[sIdx].card.retainedMessages.isEmpty {
                        _snapshot.snoozedCards.remove(at: sIdx)
                        effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
                    } else {
                        clearCardSummary(&_snapshot.snoozedCards[sIdx].card)
                        if split != nil { sortAndCapMessagesLocked(in: &_snapshot.snoozedCards[sIdx].card) }
                    }
                    if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                        effects.append(.renderBoard(_snapshot))
                    }
                    return result(true, effects)
                }
                let regrouped = regroupEnrichedBotReceiptLocked(in: &_snapshot.snoozedCards[sIdx].card, at: mIdx)
                if split != nil || regrouped {
                    sortAndCapMessagesLocked(in: &_snapshot.snoozedCards[sIdx].card)
                    clearCardSummary(&_snapshot.snoozedCards[sIdx].card)
                } else {
                    boundCardRetentionLocked(&_snapshot.snoozedCards[sIdx].card)
                }
                if upgradedToMention && !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
                    guard let wokenId = restoreSnoozedCardLocked(_snapshot.snoozedCards[sIdx].card,
                                                                mode: settings.displayMode, preferredID: promotedMsg.id,
                                                                to: &effects) else {
                        if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                            effects.append(.renderBoard(_snapshot))
                        }
                        return result(true, effects)
                    }
                    let entry = _snapshot.snoozedCards.remove(at: sIdx)
                    logMessagesLocked(entry.card.retainedMessages, category: "board", event: "snoozeWoke", reason: "mentionPromotion")
                    let nextWake = rescheduleSnoozeWakeLocked()
                    sortAndCapCardsLocked(effects: &effects)
                    effects.append(.scheduleNextSnoozeWake(at: nextWake))
                    if settings.displayMode == .dedicatedBoard {
                        _snapshot.highlightedCardId = wokenId
                        _snapshot.pulseHighPriority = true
                        if !_snapshot.isScreenLocked && !settings.isBoardHidden {
                            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                            effects.append(.renderBoard(_snapshot))
                        }
                    }
                    effects.append(.notifyActiveCountChanged(visibleCountLocked))
                    effects.append(.notifyPromotedToMention)
                    appendHighPrioritySoundIfNeededLocked(isTest: isTest, settings: settings, now: now, to: &effects)
                }
                return result(true, effects)
            }
        }

        // 3. Active banner notifications
        if let bIdx = bannerNotifications.firstIndex(where: matchesRequest) {
            let split = isolateForAttachment(&bannerNotifications, at: bIdx)
            if let split { inheritBannerAdmissionLocked(split) }
            let beforePriority = bannerNotifications[bIdx].priority
            cacheAttachmentLocked(attachment, for: notificationId)
            let upgradedToMention = attachAndReclassifyLocked(
                &bannerNotifications[bIdx],
                attachment: attachment,
                rule: rule
            )
            let updated = bannerNotifications[bIdx]
            var effects: [BoardEffect] = []
            let isVIP = settings.isVIPChannel(title: updated.title, thread: updated.thread)
            let mutedByKeyword = isNotificationMutedByKeywordLocked(updated, settings: settings, isVIP: isVIP)
            if mutedByKeyword || (!isVIP && !settings.filterMode.allows(updated.priority) && !updated.isTest) {
                logDecisionLocked("toast", "filterRemoved", item: updated, reason: mutedByKeyword ? "mutedKeyword" : "priority")
                bannerNotifications.remove(at: bIdx)
                effects.append(.dismissBanner(updated.id))
                if let split { presentSplitBannerLocked(split, to: &effects) }
                retryDueBannerSnoozesLocked(to: &effects)
                if !effects.contains(.notifyActiveCountChanged(visibleCountLocked)) {
                    effects.append(.notifyActiveCountChanged(visibleCountLocked))
                }
                return result(true, effects)
            }
            if beforePriority != updated.priority || split != nil {
                effects.append(.notifyActiveCountChanged(visibleCountLocked))
            }
            if let split {
                enforceBannerCapacityLocked(to: &effects)
                presentSplitBannerLocked(split, to: &effects)
            } else if !_snapshot.isScreenLocked {
                if attachment.previewData == nil { appendBannerPresentationLocked(updated, to: &effects) }
                else { effects.append(.updateBanner(updated)) }
            }
            if upgradedToMention {
                appendActiveMentionPromotionEffects(isTest: updated.isTest, to: &effects)
            }
            return result(true, effects)
        }

        // 4. Filtered dmAndMentionOnly pending enrichment promotion
        if var pending = pendingFilteredForEnrichment[notificationId], pending.awaitingAttachment, matchesRequest(pending.item),
           !readRecentIDs.contains(notificationId), !countedHandledMessageIds.contains(notificationId) {
            cacheAttachmentLocked(attachment, for: notificationId)
            if attachAndReclassifyLocked(&pending.item, attachment: attachment, rule: rule) {
                removePendingEnrichmentLocked(notificationId)
                let item = pending.item
                var effects = showBatchLocked([item], bypassFilter: false, origin: .enrichment)
                let accepted = _snapshot.cards.contains(where: { card in
                    card.retainedMessages.contains(where: { $0.id == item.id })
                }) || bannerNotifications.contains(where: { $0.id == item.id })
                if accepted {
                    effects.append(.notifyPromotedToMention)
                }
                return result(accepted || matchedPausedArrival != nil, effects)
            }
            if pending.item.recId > 0 {
                pending.awaitingAttachment = false
                pendingFilteredForEnrichment[notificationId] = pending
            } else {
                removePendingEnrichmentLocked(notificationId)
            }
        }

        return result(matchedPausedArrival != nil)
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
        isTransientFailure: Bool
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
            recordFailedSummaryLocked(fingerprint)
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

        failedSummaryFingerprints.removeAll()
        failedSummaryFingerprintOrder.removeAll()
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
