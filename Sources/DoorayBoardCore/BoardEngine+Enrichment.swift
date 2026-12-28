import Foundation

// MARK: - Channel Backfill & Attachment Enrichment

extension BoardEngine {
    public func cachedAttachment(forNotificationId id: UUID) -> NotificationAttachment? {
        lock.lock()
        defer { lock.unlock() }

        let cached = attachmentCache[id]
        if let cached, !cached.isFromPreviewAttachment {
            return cached.metadata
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
        return cached?.metadata
    }

    @discardableResult
    public func backfillChannelId(
        title: String, channelId: String, tenantHost: String? = nil, accountGeneration: UInt64? = nil
    )
        -> (backfilled: [DoorayNotification], effects: [BoardEffect])
    {
        lock.lock()
        defer { lock.unlock() }

        guard !requiresVerifiedRoomIdentity, !channelId.isEmpty,
              isCurrentRoutingAccount(tenantHost: tenantHost, accountGeneration: accountGeneration) else {
            return ([], [])
        }

        return reconcileChannelsLocked(mapping: (title, channelId), tenantHost: tenantHost, accountGeneration: accountGeneration)
    }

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
        return changed ? reconcileChannelsLocked(mapping: nil, tenantHost: tenantHost, accountGeneration: accountGeneration).effects : []
    }

    private func reconcileChannelsLocked(
        mapping: (title: String, id: String)?, tenantHost: String?, accountGeneration: UInt64?
    )
        -> (backfilled: [DoorayNotification], effects: [BoardEffect])
    {
        let settings = settingsStore.load()
        let now = clock.now()
        let admission = boardRecoveryAdmissionLocked()
        var backfilled: [DoorayNotification] = []
        var effects: [BoardEffect] = []
        var changed = false
        var changedBanners = Set<UUID>()
        let canUseCurrentMapping = isCurrentRoutingAccount(tenantHost: tenantHost, accountGeneration: accountGeneration)
        func currentTitleMapping(for title: String) -> ChannelTitleMatcher.CachedTitleMapping? {
            guard canUseCurrentMapping, let value = channelMappingForTitleLocked(title, settings: settings),
                  isCurrentRoutingAccount(tenantHost: tenantHost, accountGeneration: accountGeneration) else { return nil }
            return value
        }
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
                guard observation.allowsTitleMapping, observation.channelKey.tenantHost == tenantHost,
                      observation.channelKey.accountGeneration == accountGeneration else { continue }
                let title = observation.title
                let titleMapping = currentTitleMapping(for: title)
                switch observation.channelKey.room {
                case .title:
                    guard let id = backfillId(for: title, titleMapping: titleMapping) else { continue }
                    recentStandaloneBodies[index].channelKey = LearnedRoomKey(
                        tenantHost: tenantHost, accountGeneration: accountGeneration, channelId: id,
                        normalizedTitle: ChannelTitleMatcher.normalize(title)
                    )
                case .channel(let id):
                    guard let titleMapping, titleMapping != .unique(id) else { continue }
                    recentStandaloneBodies[index].channelKey = LearnedRoomKey(
                        tenantHost: tenantHost, accountGeneration: accountGeneration, channelId: nil,
                        normalizedTitle: ChannelTitleMatcher.normalize(title)
                    )
                }
            }
        }
        func muted(_ message: DoorayNotification) -> Bool {
            !message.isTest && settings.isChannelMuted(message, at: now)
        }
        func update(_ message: inout DoorayNotification, enrich: Bool = false) -> Bool {
            guard !message.isTest, !message.hasUnverifiedTenantOrigin,
                  message.tenantHost == tenantHost, message.roomReadAccountGeneration == accountGeneration,
                  message.foldedReceipts.allSatisfy({ $0.roomReadAccountGeneration == accountGeneration }) else { return false }
            let titleMapping = message.channelId == nil || message.channelIdInferredFromTitle
                ? currentTitleMapping(for: message.title) : nil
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
            if let thread = confirmedThreads[ThreadAccountChannelKey(
                tenantHost: tenantHost, channelId: id, accountGeneration: message.roomReadAccountGeneration
            )], thread != message.thread,
                message.foldedReceipts.allSatisfy({ $0.roomReadAccountGeneration == message.roomReadAccountGeneration }) {
                    message.thread = thread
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
            guard update(&_snapshot.recentNotifications[i]) else { continue }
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
            if muted(item) {
                removePendingEnrichmentLocked(id)
                continue
            }
            if pending.isKeywordFiltered {
                pendingFilteredForEnrichment[id] = pending
                continue
            }
            let isVIP = settings.isVIPChannel(title: item.title, thread: item.thread)
            if settings.isNotificationMutedByKeyword(item, isVIP: isVIP) {
                removePendingEnrichmentLocked(id)
            } else if item.recId > 0, let thread = item.thread, thread != previous.thread, isVIP,
                      !settings.filterMode.allows(previous.priority),
                      !settings.isVIPChannel(title: previous.title, thread: previous.thread),
                      item.channelSeq != nil || threadReadThrough[ThreadAccountChannelKey(
                          tenantHost: item.tenantHost, channelId: thread.channelId, accountGeneration: item.roomReadAccountGeneration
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
        repartitionBoardCardsLocked(settings: settings, to: &effects)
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
        if let mapping {
            for item in backfilled where NotificationClassifier.shouldEnrich(item) {
                effects.append(.requestAttachmentEnrichment(notification: item, channelId: mapping.id))
            }
        }
        effects += showBatchLocked(newlyVIP, bypassFilter: false, origin: .enrichment, boardAdmissionBeforeBatch: admission)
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
        var cachedMetadata = false
        func cacheMetadata() {
            guard !cachedMetadata else { return }
            cacheAttachmentLocked(attachment, for: notificationId)
            cachedMetadata = true
        }

        func isolateForAttachment(_ messages: inout [DoorayNotification], at index: Int) -> FoldedReceiptSplit? {
            guard messages[index].attachment != attachment else { return nil }
            return isolateFoldedReceiptLocked(in: &messages, at: index, id: notificationId)
        }
        func updateStoredCard(_ card: inout ChannelCard) {
            guard let index = card.retainedMessages.firstIndex(where: matchesRequest) else { return }
            cacheMetadata()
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
        var controlsChanged = false
        if let index = _snapshot.recentNotifications.firstIndex(where: matchesRequest) {
            // A filtered history row can disappear while the watcher still offers its original receipt.
            cacheMetadata()
            let previous = _snapshot.recentNotifications[index]
            _ = attachAndReclassifyLocked(&_snapshot.recentNotifications[index], attachment: attachment, rule: rule)
            let updated = _snapshot.recentNotifications[index]
            let titleChanged = previous.attachment?.title != updated.attachment?.title
            controlsChanged = previous.priority != updated.priority
                || (titleChanged && recentHistorySnippet(for: previous) != recentHistorySnippet(for: updated))
            if !controlsChanged && !settings.mutedKeywords.isEmpty
                && (titleChanged || previous.attachment?.text != updated.attachment?.text
                    || previous.attachment?.extraSearchableText != updated.attachment?.extraSearchableText) {
                let isVIP = settings.isVIPChannel(title: updated.title, thread: updated.thread)
                controlsChanged = settings.isNotificationMutedByKeyword(previous, isVIP: isVIP)
                    != settings.isNotificationMutedByKeyword(updated, isVIP: isVIP)
            }
        }

        let matchedPausedArrival = pausedArrivals.firstIndex(where: matchesRequest)
        if let index = matchedPausedArrival {
            let digestChanged: Bool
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
            if digestChanged {
                updatePausedCatchUpSnapshotLocked()
                controlsChanged = true
            }
        }
        func result(_ applied: Bool, _ effects: [BoardEffect] = []) -> (applied: Bool, effects: [BoardEffect]) {
            // Refresh Quick Control even when no board card or banner was affected.
            if controlsChanged && !effects.contains(.notifyActiveCountChanged(visibleCountLocked)) {
                return (applied, effects + [.notifyActiveCountChanged(visibleCountLocked)])
            }
            return (applied, effects)
        }

        func appendActiveMentionPromotionEffects(isTest: Bool, to effects: inout [BoardEffect]) {
            effects.append(.notifyPromotedToMention)
            // An automatic attachment update must not spend the sound cooldown during pause.
            if !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
                appendHighPrioritySoundIfNeededLocked(isTest: isTest, settings: settings, to: &effects)
            }
        }

        func updateBanner(at index: Int, to effects: inout [BoardEffect]) -> (changed: Bool, promoted: DoorayNotification?) {
            let split = isolateForAttachment(&bannerNotifications, at: index)
            if let split { inheritBannerAdmissionLocked(split) }
            let beforePriority = bannerNotifications[index].priority
            let upgradedToMention = attachAndReclassifyLocked(&bannerNotifications[index], attachment: attachment, rule: rule)
            let updated = bannerNotifications[index]
            let isVIP = settings.isVIPChannel(title: updated.title, thread: updated.thread)
            if shouldRemoveMessageLocked(updated, settings: settings, isVIP: isVIP, category: "toast") {
                bannerNotifications.remove(at: index)
                effects.append(.dismissBanner(updated.id))
                if let split { presentSplitBannerLocked(split, to: &effects) }
                retryDueBannerSnoozesLocked(to: &effects)
                return (true, nil)
            }
            if let split {
                enforceBannerCapacityLocked(to: &effects)
                presentSplitBannerLocked(split, to: &effects)
            } else if settings.displayMode != .dedicatedBoard, canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden {
                if attachment.previewData == nil { appendBannerPresentationLocked(updated, to: &effects) }
                else { effects.append(.updateBanner(updated)) }
            }
            return (beforePriority != updated.priority || split != nil, upgradedToMention ? updated : nil)
        }

        func finishBannerUpdate(at index: Int, to effects: inout [BoardEffect]) {
            let (changed, promoted) = updateBanner(at: index, to: &effects)
            if changed {
                let countEffect = BoardEffect.notifyActiveCountChanged(visibleCountLocked)
                if !effects.contains(countEffect) { effects.append(countEffect) }
            }
            if let promoted {
                appendActiveMentionPromotionEffects(isTest: promoted.isTest, to: &effects)
            }
        }

        func updateSnoozedCopy(at index: Int, messageIndex: Int, to effects: inout [BoardEffect])
            -> (removed: Bool, promoted: DoorayNotification?) {
            let split = isolateForAttachment(&_snapshot.snoozedCards[index].card.retainedMessages, at: messageIndex)
            cacheMetadata()
            let promoted = attachAndReclassifyLocked(
                &_snapshot.snoozedCards[index].card.retainedMessages[messageIndex], attachment: attachment, rule: rule
            )
            let updated = _snapshot.snoozedCards[index].card.retainedMessages[messageIndex]
            let isVIP = _snapshot.snoozedCards[index].card.isVIP || settings.isVIPChannel(
                title: _snapshot.snoozedCards[index].card.title, thread: _snapshot.snoozedCards[index].card.thread
            )
            if !_snapshot.snoozedCards[index].card.isPinned
                && shouldRemoveMessageLocked(updated, settings: settings, isVIP: isVIP, category: "board") {
                _snapshot.snoozedCards[index].card.retainedMessages.remove(at: messageIndex)
                if _snapshot.snoozedCards[index].card.retainedMessages.isEmpty {
                    _snapshot.snoozedCards.remove(at: index)
                    controlsChanged = true
                    effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
                } else {
                    clearCardSummary(&_snapshot.snoozedCards[index].card)
                    if split != nil { sortAndCapMessagesLocked(in: &_snapshot.snoozedCards[index].card) }
                }
                return (true, nil)
            }
            let regrouped = regroupEnrichedBotReceiptLocked(in: &_snapshot.snoozedCards[index].card, at: messageIndex)
            if split != nil || regrouped {
                sortAndCapMessagesLocked(in: &_snapshot.snoozedCards[index].card)
                clearCardSummary(&_snapshot.snoozedCards[index].card)
            } else {
                boundCardRetentionLocked(&_snapshot.snoozedCards[index].card)
            }
            return (false, promoted ? updated : nil)
        }

        // 1. Active board cards
        for cIdx in _snapshot.cards.indices {
            if let mIdx = _snapshot.cards[cIdx].retainedMessages.firstIndex(where: matchesRequest) {
                let admission = boardRecoveryAdmissionLocked()
                let beforePriority = _snapshot.cards[cIdx].highestPriority
                let beforeCard = _snapshot.cards[cIdx].isSummarizing || !inFlightSummaryFingerprints.isEmpty
                    || _snapshot.cards[cIdx].summaryText != nil || _snapshot.cards[cIdx].summaryActionTag != nil
                    ? _snapshot.cards[cIdx] : nil
                let beforeRetentionCount = _snapshot.cards[cIdx].totalMessageCount
                let split = isolateForAttachment(&_snapshot.cards[cIdx].retainedMessages, at: mIdx)
                cacheMetadata()
                let upgradedToMention = attachAndReclassifyLocked(
                    &_snapshot.cards[cIdx].retainedMessages[mIdx],
                    attachment: attachment,
                    rule: rule
                )
                let updatedMsg = _snapshot.cards[cIdx].retainedMessages[mIdx]
                let cardId = _snapshot.cards[cIdx].id
                var effects: [BoardEffect] = []
                let cardIsVIP = _snapshot.cards[cIdx].isVIP || settings.isVIPChannel(title: _snapshot.cards[cIdx].title, thread: _snapshot.cards[cIdx].thread)
                let removedBoardMessage = !_snapshot.cards[cIdx].isPinned
                    && shouldRemoveMessageLocked(updatedMsg, settings: settings, isVIP: cardIsVIP, category: "board")
                let boardChanged: Bool
                if removedBoardMessage {
                    if let beforeCard { cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects) }
                    _snapshot.cards[cIdx].retainedMessages.remove(at: mIdx)
                    clearCardSummary(&_snapshot.cards[cIdx])
                    if _snapshot.cards[cIdx].retainedMessages.isEmpty {
                        _snapshot.cards.remove(at: cIdx)
                        autoExpireGraceByCardId.removeValue(forKey: cardId)
                    } else if split != nil {
                        sortAndCapMessagesLocked(in: &_snapshot.cards[cIdx])
                    }
                    sortAndCapCardsLocked(effects: &effects)
                    boardChanged = true
                } else {
                    let regrouped = regroupEnrichedBotReceiptLocked(in: &_snapshot.cards[cIdx], at: mIdx)
                    if split != nil || regrouped {
                        sortAndCapMessagesLocked(in: &_snapshot.cards[cIdx])
                    } else {
                        boundCardRetentionLocked(&_snapshot.cards[cIdx])
                    }
                    if let beforeCard {
                        invalidateChangedSummaryLocked(for: beforeCard, at: cIdx, to: &effects)
                    }
                    let priorityChanged = _snapshot.cards[cIdx].highestPriority != beforePriority
                    boardChanged = upgradedToMention || priorityChanged
                        || _snapshot.cards[cIdx].totalMessageCount != beforeRetentionCount
                    if priorityChanged { sortAndCapCardsLocked(effects: &effects) }
                    _snapshot.highlightedCardId = upgradedToMention ? cardId : nil
                    _snapshot.pulseHighPriority = upgradedToMention
                }

                // A replay leaves its original receipt in the snooze. Update it without waking the group.
                for sIdx in _snapshot.snoozedCards.indices.reversed() {
                    if let mIdx = _snapshot.snoozedCards[sIdx].card.retainedMessages.firstIndex(where: matchesRequest) {
                        _ = updateSnoozedCopy(at: sIdx, messageIndex: mIdx, to: &effects)
                    }
                }

                // A pin protects the board card, not the separately presented banner.
                let bannerChanged = bannerNotifications.firstIndex(where: matchesRequest)
                    .map { updateBanner(at: $0, to: &effects).changed } ?? false
                if boardChanged || bannerChanged {
                    let countEffect = BoardEffect.notifyActiveCountChanged(visibleCountLocked)
                    if !effects.contains(countEffect) { effects.append(countEffect) }
                }
                if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
                    syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
                    effects.append(.renderBoard(_snapshot))
                }
                if boardRecoveryOpportunityLocked(since: admission) { retryBoardRecoveriesLocked(to: &effects) }
                if !removedBoardMessage && upgradedToMention {
                    appendActiveMentionPromotionEffects(isTest: updatedMsg.isTest, to: &effects)
                }
                return result(true, effects)
            }
        }

        // 2. Snoozed cards
        for sIdx in _snapshot.snoozedCards.indices {
            if let mIdx = _snapshot.snoozedCards[sIdx].card.retainedMessages.firstIndex(where: matchesRequest) {
                var effects: [BoardEffect] = []
                let updated = updateSnoozedCopy(at: sIdx, messageIndex: mIdx, to: &effects)
                let bannerIndex = bannerNotifications.firstIndex(where: matchesRequest)
                // A receipt already visible after replay gets its own update, not a conversation wake.
                var wakeWasBlocked = false
                if let promoted = updated.promoted, bannerIndex == nil,
                   !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
                    wakeWasBlocked = !wakeSnoozedMentionLocked(at: sIdx, message: promoted, settings: settings, to: &effects)
                }
                if let bannerIndex {
                    finishBannerUpdate(at: bannerIndex, to: &effects)
                }
                if updated.removed || wakeWasBlocked,
                   settings.displayMode == .dedicatedBoard, !_snapshot.isScreenLocked, !settings.isBoardHidden {
                    effects.append(.renderBoard(_snapshot))
                }
                return result(true, effects)
            }
        }

        // 3. Active banner notifications
        if let bIdx = bannerNotifications.firstIndex(where: matchesRequest) {
            cacheMetadata()
            var effects: [BoardEffect] = []
            finishBannerUpdate(at: bIdx, to: &effects)
            return result(true, effects)
        }

        // 4. Filtered dmAndMentionOnly pending enrichment promotion
        if var pending = pendingFilteredForEnrichment[notificationId], pending.awaitingAttachment, matchesRequest(pending.item),
           !readRecentIDs.contains(notificationId), !countedHandledMessageIds.contains(notificationId) {
            cacheMetadata()
            if attachAndReclassifyLocked(&pending.item, attachment: attachment, rule: rule) {
                removePendingEnrichmentLocked(notificationId)
                let item = pending.item
                var effects = showBatchLocked([item], bypassFilter: false, origin: .enrichment)
                func containsPromotedReceipt(_ message: DoorayNotification) -> Bool {
                    message.containsReceipt(id: item.id)
                }
                let accepted = _snapshot.cards.contains { $0.retainedMessages.contains(where: containsPromotedReceipt) }
                    || bannerNotifications.contains(where: containsPromotedReceipt)
                if accepted {
                    effects.append(.notifyPromotedToMention)
                    return result(true, effects)
                }
                if pausedArrivals.contains(where: containsPromotedReceipt) {
                    controlsChanged = true
                    return result(false, effects)
                }
                return result(matchedPausedArrival != nil || _snapshot.snoozedCards.contains {
                    $0.card.retainedMessages.contains(where: containsPromotedReceipt)
                }, effects)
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
