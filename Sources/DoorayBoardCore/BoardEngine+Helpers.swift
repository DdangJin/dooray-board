import Foundation

// MARK: - Internal State Helpers

extension BoardEngine {
    var visibleCountLocked: Int {
        _snapshot.displayMode == .dedicatedBoard ? _snapshot.cards.count : bannerGroupsLocked.count
    }

    package func isAwaitingSummaryRetry(fingerprint: String) -> Bool {
        lock.withLock {
            if case .retryAfter = summaryFailures[fingerprint] { true } else { false }
        }
    }

    /// A timeout usually means the Mac was busy, so it gets one later attempt; other failures would repeat.
    func recordFailedSummaryLocked(_ fingerprint: String, timedOut: Bool) {
        if let previous = summaryFailures[fingerprint] {
            if previous == .retrying { summaryFailures[fingerprint] = .final }
            return
        }
        if summaryFailureOrder.count >= 100 {
            summaryFailures[summaryFailureOrder.removeFirst()] = nil
        }
        summaryFailureOrder.append(fingerprint)
        summaryFailures[fingerprint] = timedOut ? .retryAfter(clock.now().addingTimeInterval(60)) : .final
        if timedOut { rescheduleSummaryRetryLocked() }
    }

    func clearSummaryFailuresLocked() {
        summaryFailures.removeAll()
        summaryFailureOrder.removeAll()
        rescheduleSummaryRetryLocked()
    }

    private func rescheduleSummaryRetryLocked() {
        summaryRetryToken?.cancel()
        summaryRetryToken = nil
        let earliest = summaryFailures.values.compactMap { failure -> Date? in
            if case .retryAfter(let date) = failure { date } else { nil }
        }.min()
        guard let earliest else { return }
        let delay = max(0.5, earliest.timeIntervalSince(clock.now()))
        summaryRetryToken = scheduler.scheduleOnce(after: delay) { [weak self] in
            guard let self else { return }
            let effects = self.retryDueSummaries()
            if !effects.isEmpty {
                self.onScheduledEffects?(effects)
            }
        }
    }

    private func retryDueSummaries() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let now = clock.now()
        for (fingerprint, failure) in summaryFailures {
            if case .retryAfter(let date) = failure, date <= now { summaryFailures[fingerprint] = .retrying }
        }
        rescheduleSummaryRetryLocked()
        let settings = settingsStore.load()
        // Out of view, the next reveal requests whatever is now allowed.
        guard settings.displayMode == .dedicatedBoard, !_snapshot.isScreenLocked, !settings.isBoardHidden else { return [] }
        var effects: [BoardEffect] = []
        let changed = syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        if changed { effects.insert(.renderBoard(_snapshot), at: 0) }
        return effects
    }

    // An account-owned directory describes candidates, not the source of an OS delivery.
    var requiresVerifiedRoomIdentity: Bool { readSyncWatcher?.ownsTitleMappingCache == true }

    func resolveChannelIdIfMissingLocked(_ notification: DoorayNotification, settings: SettingsSnapshot) -> DoorayNotification {
        var copy = notification
        if requiresVerifiedRoomIdentity && !copy.isTest {
            if copy.channelIdInferredFromTitle { copy.revokeTitleInferredChannel() }
            if copy.conversationChannelId == nil {
                copy.requiresRoomVerification = true
                copy.hasAmbiguousConversationTitle = canUseCurrentTitleMapping(for: copy)
                    && readSyncWatcher?.isTitleMappingAmbiguous(copy.title) == true
            }
        } else if !copy.isTest, copy.channelId == nil, copy.thread == nil, canUseCurrentTitleMapping(for: copy),
           let mapping = channelMappingForTitleLocked(copy.title, settings: settings), canUseCurrentTitleMapping(for: copy) {
            if let id = mapping.id {
                copy.channelId = id
                copy.channelIdInferredFromTitle = true
                copy.hasAmbiguousConversationTitle = false
            } else if mapping == .ambiguous {
                copy.hasAmbiguousConversationTitle = true
            }
        }
        if !copy.isTest, let id = copy.channelId,
           let thread = confirmedThreads[ThreadAccountChannelKey(
               tenantHost: copy.tenantHost, channelId: id, accountGeneration: copy.roomReadAccountGeneration
           )],
           copy.thread != thread,
           copy.foldedReceipts.allSatisfy({ $0.roomReadAccountGeneration == copy.roomReadAccountGeneration }) {
            copy.thread = thread
            copy = reclassifyNotification(copy, rule: settings.mentionRule)
        }
        return copy
    }

    func canUseCurrentTitleMapping(for item: DoorayNotification) -> Bool {
        !item.hasUnverifiedTenantOrigin
            && isCurrentRoutingAccount(tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration)
    }

    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        if tenantHost == nil && accountGeneration == nil { return true } // Local deliveries.
        if let tenantHost, tenantHost != deepLinkResolver?.apiHost?.lowercased() { return false }
        return readSyncWatcher?.isCurrentRoutingAccount(tenantHost: tenantHost, accountGeneration: accountGeneration)
            ?? (accountGeneration == nil)
    }

    func lookupChannelIdForTitleLocked(_ title: String, settings: SettingsSnapshot) -> String? {
        channelMappingForTitleLocked(title, settings: settings)?.id
    }

    func channelMappingForTitleLocked(
        _ title: String, settings: SettingsSnapshot
    ) -> ChannelTitleMatcher.CachedTitleMapping? {
        if let id = readSyncWatcher?.lookupChannelId(forTitle: title) { return .unique(id) }
        if readSyncWatcher?.isTitleMappingAmbiguous(title) == true { return .ambiguous }
        if readSyncWatcher?.ownsTitleMappingCache == true { return nil }
        return ChannelTitleMatcher.cachedTitleMapping(
            forTitle: title, in: settings.cachedTitleToChannelId, ambiguousTitles: settings.cachedAmbiguousTitles
        )
    }

    func matchesChannelMappingLocked(
        _ title: String, channelId: String, knownTitles: Set<String>, settings: SettingsSnapshot
    ) -> Bool {
        guard knownTitles.contains(where: { ChannelTitleMatcher.titlesMatch(title, $0) }) else { return false }
        let mapping = channelMappingForTitleLocked(title, settings: settings)
        return mapping == nil || mapping == .unique(channelId)
    }

    func allowsChannelMappingLocked(_ title: String, channelId: String, settings: SettingsSnapshot) -> Bool {
        if readSyncWatcher?.ownsTitleMappingCache == true {
            return readSyncWatcher?.lookupChannelId(forTitle: title) == channelId
        }
        let mapping = channelMappingForTitleLocked(title, settings: settings)
        return mapping == nil || mapping == .unique(channelId)
    }

    func canQueueForMentionPromotionLocked(_ item: DoorayNotification, settings: SettingsSnapshot) -> Bool {
        (!settings.mentionKeywords.isEmpty || settings.includeChannelMention)
            && NotificationClassifier.shouldEnrich(item)
    }

    func deferFilteredDeliveryLocked(
        _ item: DoorayNotification, settings: SettingsSnapshot, category: StaticString,
        allowAttachmentRequest: Bool = true, requests: inout [(DoorayNotification, String)]
    ) {
        // The server may later supply metadata even for an OS item that has
        // nothing to fetch now.
        let canEnrich = allowAttachmentRequest && canQueueForMentionPromotionLocked(item, settings: settings)
        if (item.recId > 0 && !item.isTest) || canEnrich {
            enqueuePendingEnrichmentLocked(item, awaitingAttachment: canEnrich)
        }
        if canEnrich, let channel = item.channelId {
            requests.append((item, channel))
            logDecisionLocked(category, "filterDeferred", item: item, reason: "pendingMentionEnrichment")
        } else {
            logDecisionLocked(category, "filtered", item: item, reason: "priority")
        }
    }

    func deferKeywordFilteredDeliveryLocked(_ item: DoorayNotification, origin: BatchOrigin, category: StaticString) {
        logDecisionLocked(category, "filtered", item: item, reason: "mutedKeyword")
        guard origin == .delivery, item.recId > 0, !item.hasUnverifiedTenantOrigin else { return }
        // Keep the OS receipt out of history until its server match proves a keyword exception.
        enqueuePendingEnrichmentLocked(item, awaitingAttachment: false, isKeywordFiltered: true)
    }

    func removePendingEnrichmentLocked(_ id: UUID) {
        guard pendingFilteredForEnrichment.removeValue(forKey: id) != nil else { return }
        pendingFilteredOrder.removeAll { $0 == id }
    }

    func enqueuePendingEnrichmentLocked(
        _ item: DoorayNotification, awaitingAttachment: Bool, isKeywordFiltered: Bool = false
    ) {
        let pending = PendingFilteredDelivery(
            item: item, awaitingAttachment: awaitingAttachment, isKeywordFiltered: isKeywordFiltered
        )
        if pendingFilteredForEnrichment[item.id] != nil {
            pendingFilteredForEnrichment[item.id] = pending
            return
        }
        while pendingFilteredForEnrichment.count >= maxPendingFiltered, !pendingFilteredOrder.isEmpty {
            let oldestKey = pendingFilteredOrder.removeFirst()
            pendingFilteredForEnrichment.removeValue(forKey: oldestKey)
        }
        pendingFilteredForEnrichment[item.id] = pending
        pendingFilteredOrder.append(item.id)
    }

    func cacheAttachmentLocked(_ attachment: NotificationAttachment, for notificationId: UUID) {
        // Cache only metadata needed to rebuild a history row; presentation copies own the preview.
        let metadata: NotificationAttachment
        if attachment.previewData == nil {
            metadata = attachment
        } else {
            guard !isPreviewOnlyAttachment(attachment) else { return }
            metadata = NotificationAttachment(
                title: attachment.title, text: attachment.text, titleLink: attachment.titleLink, colorHex: attachment.colorHex,
                extraCount: attachment.extraCount, extraSearchableText: attachment.extraSearchableText
            )
        }
        if attachmentCache[notificationId] == nil {
            if attachmentCache.count == maxAttachmentCache {
                attachmentCache.removeValue(forKey: attachmentCacheOrder.removeFirst())
            }
        } else {
            attachmentCacheOrder.removeAll { $0 == notificationId }
        }
        attachmentCache[notificationId] = CachedAttachment(
            metadata: metadata, isFromPreviewAttachment: attachment.previewData != nil
        )
        attachmentCacheOrder.append(notificationId)
    }

    func discardAttachmentLocked(for notificationId: UUID) {
        if attachmentCache.removeValue(forKey: notificationId) != nil {
            attachmentCacheOrder.removeAll { $0 == notificationId }
        }
    }

    func cacheSummaryLocked(_ result: CardSummaryResult, for fingerprint: String) {
        if summaryCache[fingerprint] != nil {
            summaryCache[fingerprint] = result
            summaryCacheOrder.removeAll { $0 == fingerprint }
            summaryCacheOrder.append(fingerprint)
            return
        }
        while summaryCache.count >= maxSummaryCache, !summaryCacheOrder.isEmpty {
            let oldest = summaryCacheOrder.removeFirst()
            summaryCache.removeValue(forKey: oldest)
        }
        summaryCache[fingerprint] = result
        summaryCacheOrder.append(fingerprint)
    }

    @discardableResult
    func syncSummaryAndAppendRequestsLocked(
        settings: SettingsSnapshot,
        to effects: inout [BoardEffect]
    ) -> Bool {
        var changedAny = false
        guard settings.enableOnDeviceSummary else {
            for i in _snapshot.cards.indices {
                let before = _snapshot.cards[i]
                if before.summaryText != nil || before.summaryActionTag != nil || before.isSummarizing {
                    cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
                    _snapshot.cards[i].summaryText = nil
                    _snapshot.cards[i].summaryActionTag = nil
                    _snapshot.cards[i].isSummarizing = false
                    changedAny = true
                } else {
                    cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
                }
            }
            return changedAny
        }

        for i in _snapshot.cards.indices {
            guard CardSummaryPolicy.shouldSummarize(_snapshot.cards[i]) else {
                let before = _snapshot.cards[i]
                cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
                if before.summaryText != nil || before.summaryActionTag != nil || before.isSummarizing {
                    clearCardSummary(&_snapshot.cards[i])
                    changedAny = true
                }
                continue
            }
            let fp = CardSummaryPolicy.fingerprint(for: _snapshot.cards[i])
            if let cached = summaryCache[fp] {
                if _snapshot.cards[i].summaryText != cached.text
                    || _snapshot.cards[i].summaryActionTag != cached.actionTag
                    || _snapshot.cards[i].isSummarizing {
                    _snapshot.cards[i].summaryText = cached.text
                    _snapshot.cards[i].summaryActionTag = cached.actionTag
                    _snapshot.cards[i].isSummarizing = false
                    changedAny = true
                }
            } else {
                // Stale-While-Revalidate: keep existing summaryText/summaryActionTag until refreshed
                let failure = summaryFailures[fp]
                if !inFlightSummaryFingerprints.contains(fp) && (failure == nil || failure == .retrying) {
                    // Logged here because a retry that fell due out of view is requested by a later reveal.
                    if failure == .retrying { logger?.log("ai", "summaryRetried") }
                    if _snapshot.cards[i].isSummarizing {
                        _snapshot.cards[i].isSummarizing = false
                        changedAny = true
                    }
                    inFlightSummaryFingerprints.insert(fp)
                    effects.append(.requestCardSummary(card: _snapshot.cards[i], fingerprint: fp))
                }
            }
        }
        return changedAny
    }

    func logDecisionLocked(_ category: StaticString, _ event: StaticString, item: DoorayNotification, reason: LogValue) {
        logger?.log(category, event, fields: item.logFields.merging(["reason": reason], uniquingKeysWith: { _, value in value }))
    }

    func logMessagesLocked(_ messages: [DoorayNotification], category: StaticString, event: StaticString, reason: LogValue) {
        guard let logger else { return }
        for item in messages {
            logger.log(category, event, fields: item.logFields.merging(["reason": reason], uniquingKeysWith: { _, value in value }))
        }
    }

    struct FoldedReceiptSplit {
        let previous: UUID
        let receipt: UUID
        let remainder: UUID?
    }

    func isolateFoldedReceiptLocked(
        in messages: inout [DoorayNotification], at index: Int, id: UUID
    ) -> FoldedReceiptSplit? {
        var remainder = messages[index]
        let previous = remainder.id
        guard let receipt = remainder.separateReceipt(id: id) else { return nil }
        messages[index] = receipt
        let hasOtherReceipts = !remainder.foldedReceipts.isEmpty
        if hasOtherReceipts { messages.insert(remainder, at: index + 1) }
        return FoldedReceiptSplit(previous: previous, receipt: receipt.id, remainder: hasOtherReceipts ? remainder.id : nil)
    }

    func inheritBannerAdmissionLocked(_ split: FoldedReceiptSplit) {
        guard let order = bannerAdmissionOrder[split.previous] else { return }
        bannerAdmissionOrder[split.receipt] = order
        if let remainder = split.remainder { bannerAdmissionOrder[remainder] = order }
    }

    func presentSplitBannerLocked(_ split: FoldedReceiptSplit, to effects: inout [BoardEffect]) {
        if let receipt = bannerNotifications.firstIndex(where: { $0.id == split.receipt }),
           let remainder = bannerNotifications.firstIndex(where: { $0.id == split.remainder }),
           receipt < remainder, bannerNotifications[receipt].deliveredDate > bannerNotifications[remainder].deliveredDate {
            bannerNotifications.swapAt(receipt, remainder)
        }
        guard canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden else { return }
        let replacements = bannerNotifications.filter { $0.id == split.receipt || $0.id == split.remainder }
        let oldDismissal = effects.firstIndex(of: .dismissBanner(split.previous)) ?? effects.endIndex
        effects.insert(.replaceBannerReceiptRow(split.previous, with: replacements), at: oldDismissal)
    }

    // Correlation updates a receipt, but newly verified room or attachment mention evidence can wake a snooze.
    public func correlateReply(_ reply: DoorayNotification, with notificationID: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        let admission = boardRecoveryAdmissionLocked()
        var recoveryNeeded = false
        var effects: [BoardEffect] = []
        _ = mergeDeliveredLocked(reply, matchedID: notificationID, recoveryNeeded: &recoveryNeeded, effects: &effects)
        if recoveryNeeded { retryDueBannerSnoozesLocked(to: &effects) }
        if recoveryNeeded || boardRecoveryOpportunityLocked(since: admission) {
            retryBoardRecoveriesLocked(to: &effects)
        }
        return effects
    }

    func mergeDeliveredLocked(
        _ item: DoorayNotification, batch: [DoorayNotification] = [], matchedID: UUID? = nil,
        suppressHiddenHistoryDuplicate: Bool = true, recoveryNeeded: inout Bool, effects: inout [BoardEffect]
    ) -> Bool {
        guard !item.isTest else { return false }
        let isRoomCorrelation = matchedID != nil && item.recId == 0 && !item.isThread
        func matchesReceipt(_ message: DoorayNotification, id: UUID) -> Bool {
            if isRoomCorrelation {
                guard item.roomReadAccountGeneration != nil else { return false }
                if requiresVerifiedRoomIdentity, !message.channelIdInferredFromTitle,
                   let verified = message.conversationChannelId,
                   verified != item.conversationChannelId || message.isThread {
                    return false
                }
            }
            return message.containsOwnedReceipt(id: id, matching: item)
        }
        let recentIndex: Int?
        if let matchedID {
            recentIndex = _snapshot.recentNotifications.firstIndex { $0.id == matchedID && matchesReceipt($0, id: matchedID) }
        } else {
            recentIndex = item.matchingDeliveryIndex(in: _snapshot.recentNotifications, batch: batch)
        }
        let recent = recentIndex.map { _snapshot.recentNotifications[$0] }
        let identity = matchedID ?? recent?.id
        let settings = settingsStore.load()
        let now = clock.now()
        let boardCountBeforeMerge = _snapshot.cards.count
        let canWakeForRoomArrival = isRoomCorrelation && !_snapshot.snoozedCards.isEmpty
            && canPresentBackgroundAlertsLocked && !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar)
        var verifiedRoomArrival: DoorayNotification?
        let canPromoteSnoozedMention = item.recId == 0 && item.isThread && item.attachment != nil
            && !_snapshot.snoozedCards.isEmpty
        var activeReplayedReceiptIDs: Set<UUID> = []
        var matched = false
        var mergedForLog: DoorayNotification?
        var resolvedReads: [UUID: UInt64] = [:]
        var correctedAttachmentRequest: DoorayNotification?
        func room(of message: DoorayNotification) -> String? {
            message.thread?.channelId ?? message.channelId
        }
        func queueCorrectedAttachment(
            _ message: DoorayNotification, previousRoom: String?, forPausedArrival: Bool = false
        ) {
            guard previousRoom != room(of: message),
                  message.recId > 0 || message.mediaKind != nil || !message.isThread else { return }
            if forPausedArrival ? canQueueForMentionPromotionLocked(message, settings: settings)
                : NotificationClassifier.shouldEnrich(message) {
                correctedAttachmentRequest = message
            }
        }
        func readRevision(_ message: DoorayNotification) -> UInt64? {
            if isRoomCorrelation { return readDeliveryRevisionLocked(message, afterRoomCorrelation: true) }
            guard let channel = message.conversationChannelId, let seq = message.channelSeq, seq > 0,
                  let cursor = threadReadThrough[ThreadAccountChannelKey(
                      tenantHost: message.tenantHost, channelId: channel, accountGeneration: message.roomReadAccountGeneration
                  )], seq <= cursor.through else { return nil }
            return cursor.revision
        }
        func isResolvedRead(_ message: DoorayNotification) -> Bool {
            guard let revision = resolvedReads[message.id] else { return false }
            return message.replayReadStamp.map { $0.sequenceRevision < revision } ?? true
        }
        func mergeMessage(_ original: DoorayNotification) -> DoorayNotification {
            let rule = settings.mentionRule
            var merged = original.mergingDelivery(item, rule: rule)
            if let previousRoom = room(of: original), previousRoom != room(of: merged) {
                discardAttachmentLocked(for: original.id)
                if original.attachment != nil {
                    var withoutOldAttachment = original
                    withoutOldAttachment.attachment = nil
                    withoutOldAttachment.hasRevisedAttachment = false
                    merged = withoutOldAttachment.mergingDelivery(item, rule: rule)
                    // The merge preserves the higher priority, but this evidence belonged to the old room.
                    if original.priority == .mention,
                       NotificationClassifier.attachmentMentionsUser(original.attachment, rule: rule) {
                        merged = reclassifyNotification(merged, rule: rule)
                    }
                }
            }
            // A verified room lookup can identify an image whose OS body is just the caption.
            if isRoomCorrelation && item.isCaptionedPhoto { merged.isCaptionedPhoto = true }
            applyKnownRevisionLocked(to: &merged)
            if (original.channelSeq != merged.channelSeq || room(of: original) != room(of: merged)),
               let revision = readRevision(merged) {
                resolvedReads[merged.id] = revision
            }
            return merged
        }
        let resolvesReceipt = matchedID != nil || (item.recId == 0 && item.isThread)
        func match(in messages: [DoorayNotification]) -> Int? {
            if let identity { return messages.firstIndex { matchesReceipt($0, id: identity) } }
            return item.matchingDeliveryIndex(in: messages, batch: batch)
        }
        func merge(_ messages: inout [DoorayNotification], matchingIndex: Int? = nil, onActiveSurface: Bool = false) -> (
            index: Int, changed: Bool, previousRoom: String?, split: FoldedReceiptSplit?, previousPriority: PriorityTier
        )? {
            guard let index = matchingIndex ?? match(in: messages) else { return nil }
            matched = true
            let previousRoom = room(of: messages[index])
            let split: FoldedReceiptSplit?
            if resolvesReceipt, let identity {
                split = isolateFoldedReceiptLocked(in: &messages, at: index, id: identity)
            } else {
                guard messages[index].foldedReceipts.isEmpty else {
                    return (index, false, previousRoom, nil, messages[index].priority)
                }
                split = nil
            }
            let original = messages[index]
            let merged = mergeMessage(original)
            if onActiveSurface && canPromoteSnoozedMention && original.replayReadStamp != nil {
                activeReplayedReceiptIDs.insert(original.id)
            }
            if onActiveSurface && canWakeForRoomArrival && original.recId > 0 && original.replayReadStamp == nil,
               original.conversationChannelId == nil || original.channelIdInferredFromTitle,
               let verifiedRoom = item.verifiedMuteChannelId, merged.verifiedMuteChannelId == verifiedRoom,
               let sequence = item.channelSeq, sequence > 0, merged.channelSeq == sequence {
                verifiedRoomArrival = merged
            }
            if logger != nil, mergedForLog == nil || (mergedForLog?.channelSeq == nil && merged.channelSeq != nil) {
                mergedForLog = merged
            }
            let changed = split != nil || merged != original
            messages[index] = merged
            return (index, changed, previousRoom, split, original.priority)
        }
        func mutedChannel(_ message: DoorayNotification) -> Bool {
            settings.isChannelMuted(message, at: now)
        }
        func excluded(_ message: DoorayNotification, pinned: Bool = false, category: StaticString) -> Bool {
            mutedChannel(message) || (!pinned && shouldRemoveMessageLocked(
                message, settings: settings, isVIP: settings.isVIPChannel(title: message.title, thread: message.thread),
                category: category
            ))
        }

        if let recentIndex, let recent {
            _snapshot.recentNotifications[recentIndex] = mergeMessage(recent)
        }
        func mergeStoredCard(_ card: inout ChannelCard) {
            guard let result = merge(&card.retainedMessages), result.changed else { return }
            if result.split != nil {
                sortAndCapMessagesLocked(in: &card)
                clearCardSummary(&card)
            } else {
                boundCardRetentionLocked(&card)
            }
        }
        for index in _snapshot.dismissedHistory.indices {
            mergeStoredCard(&_snapshot.dismissedHistory[index])
        }
        for index in mutedCardRestoreBuffer.indices {
            mergeStoredCard(&mutedCardRestoreBuffer[index].card)
        }

        let hasDueSnooze = _snapshot.snoozedCards.first.map { $0.wakeAt <= now } == true
        func bannerPriorities() -> [PriorityTier] {
            bannerGroupsLocked.map(Self.bannerGroupPriority).sorted()
        }
        let matchingBanner = match(in: bannerNotifications)
        let compareBanners = !recoveryNeeded && hasDueSnooze && settings.displayMode == .banner
        let beforeBannerCount = bannerNotifications.count
        let beforeBannerPriorities = compareBanners && matchingBanner != nil ? bannerPriorities() : []
        var bannerRoomChanged = false
        var countChanged = false
        var updatedBannerID: UUID?
        var splitBanner: FoldedReceiptSplit?
        if let matchingBanner,
           let (index, changed, previousRoom, split, _) = merge(
               &bannerNotifications, matchingIndex: matchingBanner, onActiveSurface: settings.displayMode == .banner
           ), changed {
            splitBanner = split
            if let split {
                inheritBannerAdmissionLocked(split)
                countChanged = true
            }
            let message = bannerNotifications[index]
            if !isResolvedRead(message) {
                if excluded(message, category: "toast") {
                    bannerNotifications.remove(at: index)
                    effects.append(.dismissBanner(message.id))
                } else {
                    queueCorrectedAttachment(message, previousRoom: previousRoom)
                    updatedBannerID = message.id
                    bannerRoomChanged = previousRoom != room(of: message)
                }
                countChanged = true
            }
        }
        if let index = match(in: pausedArrivals) {
            let queued = pausedArrivals[index]
            if matchedID == nil, queued.id == item.id,
               !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
                pausedArrivals.remove(at: index)
            } else if let (mergedIndex, changed, previousRoom, _, _) = merge(&pausedArrivals), changed {
                let message = pausedArrivals[mergedIndex]
                if !isResolvedRead(message) {
                    if excluded(message, category: "app") {
                        pausedArrivals.remove(at: mergedIndex)
                    } else {
                        queueCorrectedAttachment(message, previousRoom: previousRoom, forPausedArrival: true)
                    }
                }
            }
            updatePausedCatchUpSnapshotLocked()
        }
        func wasFolded(in card: ChannelCard) -> Bool {
            !resolvesReceipt && identity == nil && card.retainedMessages.contains { $0.representsFoldedDelivery(item) }
        }

        var snoozeRemoved = false
        var snoozedMentions: [DoorayNotification] = []
        func recordSnoozedPromotion(_ message: DoorayNotification, from previousPriority: PriorityTier) {
            if canPromoteSnoozedMention, previousPriority != .mention, message.priority == .mention,
               NotificationClassifier.attachmentMentionsUser(message.attachment, rule: settings.mentionRule) {
                snoozedMentions.append(message)
            }
        }
        for index in _snapshot.snoozedCards.indices.reversed() {
            if wasFolded(in: _snapshot.snoozedCards[index].card) { matched = true; continue }
            guard let (messageIndex, changed, previousRoom, split, previousPriority) = merge(&_snapshot.snoozedCards[index].card.retainedMessages),
                  changed else { continue }
            let card = _snapshot.snoozedCards[index].card
            let message = card.retainedMessages[messageIndex]
            if isResolvedRead(message) {
                // The read pass removes the resolved row before applying retention limits.
                if split != nil { _snapshot.snoozedCards[index].card.retainedMessages.sort { $0.precedesOnCard($1) } }
                continue
            }
            if excluded(message, pinned: card.isPinned, category: "board") {
                _snapshot.snoozedCards[index].card.retainedMessages.remove(at: messageIndex)
                if _snapshot.snoozedCards[index].card.retainedMessages.isEmpty {
                    _snapshot.snoozedCards.remove(at: index)
                    snoozeRemoved = true
                    continue
                }
            } else {
                queueCorrectedAttachment(message, previousRoom: previousRoom)
                recordSnoozedPromotion(message, from: previousPriority)
            }
            clearCardSummary(&_snapshot.snoozedCards[index].card)
            if split != nil {
                sortAndCapMessagesLocked(in: &_snapshot.snoozedCards[index].card)
            } else {
                boundCardRetentionLocked(&_snapshot.snoozedCards[index].card)
            }
            _ = repartitionSnoozedCardLocked(at: index, settings: settings)
        }
        if snoozeRemoved {
            effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
        }

        var boardChanged = false
        var routingChanged = false
        for index in _snapshot.cards.indices.reversed() {
            let before = _snapshot.cards[index]
            if wasFolded(in: before) {
                matched = true
                continue
            }
            guard let (messageIndex, changed, previousRoom, split, _) = merge(
                &_snapshot.cards[index].retainedMessages, onActiveSurface: settings.displayMode == .dedicatedBoard
            ), changed else { continue }
            let message = _snapshot.cards[index].retainedMessages[messageIndex]
            let previous = before.retainedMessages[messageIndex]
            routingChanged = routingChanged || previous.channelId != message.channelId || previous.thread != message.thread
            if isResolvedRead(message) {
                cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
                _snapshot.cards[index].isSummarizing = false
                if split != nil { _snapshot.cards[index].retainedMessages.sort { $0.precedesOnCard($1) } }
                continue
            }
            if excluded(message, pinned: before.isPinned, category: "board") {
                cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
                if mutedChannel(message) {
                    let mutedCopy = ChannelCard(
                        id: before.retainedMessages.count == 1 ? before.id : UUID(),
                        channelId: message.conversationChannelId, title: message.title, messages: [message],
                        isPinned: before.isPinned
                    )
                    recordMutedCardForUndoLocked(mutedCopy)
                }
                _snapshot.cards[index].retainedMessages.remove(at: messageIndex)
                routingChanged = true
                if _snapshot.cards[index].retainedMessages.isEmpty {
                    _snapshot.cards.remove(at: index)
                    autoExpireGraceByCardId.removeValue(forKey: before.id)
                } else {
                    _snapshot.cards[index].summaryText = nil
                    _snapshot.cards[index].summaryActionTag = nil
                    _snapshot.cards[index].isSummarizing = false
                    if split != nil { sortAndCapMessagesLocked(in: &_snapshot.cards[index]) }
                }
                countChanged = true
            } else {
                queueCorrectedAttachment(message, previousRoom: previousRoom)
                if split != nil || previous.channelSeq != message.channelSeq || previous.channelId != message.channelId {
                    sortAndCapMessagesLocked(in: &_snapshot.cards[index])
                } else {
                    boundCardRetentionLocked(&_snapshot.cards[index])
                }
                invalidateChangedSummaryLocked(for: before, at: index, to: &effects)
            }
            boardChanged = true
        }

        if !resolvedReads.isEmpty {
            effects += retireResolvedReadsLocked(resolvedReads, reason: item.isThread ? "threadRead" : "roomRead")
        }
        if boardChanged || routingChanged {
            if routingChanged { repartitionBoardCardsLocked(settings: settings, to: &effects) }
            sortAndCapCardsLocked(effects: &effects)
        }
        // New identity can make a waiting banner match a resident without opening a slot.
        // Leave vacancy admission to the normal recovery pass.
        if bannerRoomChanged || routingChanged, settings.displayMode == .dedicatedBoard,
           !transferBannersToBoardLocked(settings: settings, fillVacancies: false, to: &effects).isEmpty {
            boardChanged = true
        }
        if countChanged {
            enforceBannerCapacityLocked(to: &effects)
            if let splitBanner {
                presentSplitBannerLocked(splitBanner, to: &effects)
            } else if let updatedBannerID, canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden,
               let message = bannerNotifications.first(where: { $0.id == updatedBannerID }) {
                effects.append(.updateBanner(message))
            }
        }
        if let message = verifiedRoomArrival, !isResolvedRead(message) {
            // Read sync, filtering and capacity can remove the receipt after its room was resolved.
            func retainsArrival(_ row: DoorayNotification) -> Bool {
                row.id == message.id && row.verifiedMuteChannelId == message.verifiedMuteChannelId
                    && row.channelSeq == message.channelSeq
            }
            let stillActive = settings.displayMode == .banner
                ? bannerNotifications.contains(where: retainsArrival)
                : _snapshot.cards.contains { $0.retainedMessages.contains(where: retainsArrival) }
            if stillActive, wakeSnoozesForVerifiedRoomArrivalLocked(message, mode: settings.displayMode, to: &effects) {
                if settings.displayMode == .dedicatedBoard { boardChanged = true }
                else { countChanged = true }
            }
        }
        if (boardChanged || routingChanged) && settings.displayMode == .dedicatedBoard
            && !_snapshot.isScreenLocked && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            effects.append(.renderBoard(_snapshot))
        }
        if countChanged || boardChanged { effects.append(.notifyActiveCountChanged(visibleCountLocked)) }

        func hasVerifiedKeywordException() -> Bool {
            guard item.recId == 0, let thread = item.thread else { return false }
            return item.hasDirectMemberMention || settings.isVIPChannel(title: item.title, thread: thread)
        }
        let pendingDelivery: PendingFilteredDelivery?
        if let identity, let pending = pendingFilteredForEnrichment[identity], matchesReceipt(pending.item, id: identity) {
            if pending.isKeywordFiltered && !hasVerifiedKeywordException() {
                // An explicit match consumes the OS receipt without proving an exception.
                if matchedID != nil { removePendingEnrichmentLocked(identity) }
                pendingDelivery = nil
            } else {
                pendingDelivery = pending
            }
        } else if identity == nil, !pendingFilteredForEnrichment.isEmpty, item.isThread {
            let verifiedException = hasVerifiedKeywordException()
            let candidates = pendingFilteredOrder.compactMap { id -> DoorayNotification? in
                guard let pending = pendingFilteredForEnrichment[id],
                      verifiedException || !pending.isKeywordFiltered else { return nil }
                return pending.item
            }
            pendingDelivery = match(in: candidates).flatMap { pendingFilteredForEnrichment[candidates[$0].id] }
        } else {
            pendingDelivery = nil
        }
        if let pendingDelivery {
            let pending = pendingDelivery.item
            let merged = mergeMessage(pending)
            let osReceiptRead = pendingDelivery.isKeywordFiltered && pending.channelSeq == nil
                && isVerifiedThreadReceiptReadLocked(merged)
            if readRevision(merged) != nil || osReceiptRead || mutedChannel(merged) {
                removePendingEnrichmentLocked(pending.id)
            } else if !matched && !readRecentIDs.contains(pending.id)
                        && !countedHandledMessageIds.contains(pending.id)
                        && !excluded(merged, category: "app") {
                removePendingEnrichmentLocked(pending.id)
                if let snoozed = _snapshot.snoozedCards.firstIndex(where: { matchesCardConversationLocked($0.card, item: merged) }) {
                    recordRecentNotificationLocked(merged, batch: [merged])
                    mergeIntoSnoozedCardLocked(merged, at: snoozed)
                    recordSnoozedPromotion(merged, from: pending.priority)
                } else {
                    effects += showBatchLocked([merged], bypassFilter: false, origin: .correlation)
                }
            } else if pendingDelivery.isKeywordFiltered {
                removePendingEnrichmentLocked(pending.id)
            } else {
                pendingFilteredForEnrichment[pending.id]?.item = merged
                if room(of: merged) != room(of: pending) {
                    let canEnrich = canQueueForMentionPromotionLocked(merged, settings: settings)
                    pendingFilteredForEnrichment[pending.id]?.awaitingAttachment = canEnrich
                    if canEnrich { queueCorrectedAttachment(merged, previousRoom: room(of: pending)) }
                }
            }
            matched = true
        }

        // An active replay receives the enrichment without waking its snoozed group.
        // Restore the other groups only after reads and correlation have settled.
        if !snoozedMentions.isEmpty, !settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
            for message in snoozedMentions where !activeReplayedReceiptIDs.contains(message.id) && !isResolvedRead(message) {
                guard let index = _snapshot.snoozedCards.firstIndex(where: {
                    $0.card.retainedMessages.contains { $0.id == message.id }
                }) else { continue }
                wakeSnoozedMentionLocked(at: index, message: message, settings: settings, to: &effects)
            }
        }

        // Report the opportunity only after correlation settles. Batch callers must
        // finish admitting their arrivals before retrying any background recovery.
        if !recoveryNeeded {
            recoveryNeeded = _snapshot.cards.count < boardCountBeforeMerge
            if !recoveryNeeded && compareBanners {
                if bannerNotifications.count < beforeBannerCount {
                    recoveryNeeded = true
                } else if !beforeBannerPriorities.isEmpty && (countChanged || !resolvedReads.isEmpty) {
                    let after = bannerPriorities()
                    recoveryNeeded = after.count < beforeBannerPriorities.count
                        || (bannerRoomChanged && after.count < maxVisibleBanners)
                        || zip(beforeBannerPriorities, after).contains { prior, current in prior < current }
                }
            }
        }

        if let request = correctedAttachmentRequest, let channelId = request.channelId,
           !isResolvedRead(request) {
            effects.append(.requestAttachmentEnrichment(notification: request, channelId: channelId))
        }
        if let mergedForLog {
            logDecisionLocked(
                "app", "deliveryMerged", item: mergedForLog,
                reason: matchedID == nil ? "duplicateDelivery" : "explicitCorrelation"
            )
        }
        if matched || readRevision(item) != nil { return true }
        guard let recent else { return false }
        if matchedID != nil {
            logDecisionLocked("app", "deliveryHistoryMerged", item: recent.mergingDelivery(item, rule: settings.mentionRule), reason: "explicitCorrelation")
        }
        // A second source updates a history copy but does not turn it back into
        // an arrival. A user can still replay that history entry explicitly.
        let secondThreadSource = item.id != recent.id && (item.channelSeq != nil || recent.channelSeq != nil)
        return matchedID != nil || secondThreadSource || (suppressHiddenHistoryDuplicate && _snapshot.isBannerStackHidden)
            || readRecentIDs.contains(recent.id) || countedHandledMessageIds.contains(recent.id)
    }

    func recordRecentNotificationLocked(_ notification: DoorayNotification, batch: [DoorayNotification]) {
        var copy = notification
        if copy.attachment == nil {
            copy.attachment = attachmentCache[copy.id]?.metadata
        }
        if let idx = copy.matchingDeliveryIndex(in: _snapshot.recentNotifications, batch: batch) {
            _snapshot.recentNotifications[idx] = _snapshot.recentNotifications[idx].mergingDelivery(
                copy, rule: settingsStore.load().mentionRule
            )
        } else if insertRecentNotificationLocked(copy, beforeEqualDates: true) {
            bannerReplayCursor = 0
        }
    }

    @discardableResult
    private func insertRecentNotificationLocked(_ item: DoorayNotification, beforeEqualDates: Bool) -> Bool {
        let index = _snapshot.recentNotifications.firstIndex {
            item.deliveredDate > $0.deliveredDate || (beforeEqualDates && item.deliveredDate == $0.deliveredDate)
        } ?? _snapshot.recentNotifications.endIndex
        guard index < maxRecentNotifications else { return false }
        if _snapshot.recentNotifications.count == maxRecentNotifications {
            _snapshot.recentNotifications.removeLast()
        }
        _snapshot.recentNotifications.insert(item, at: index)
        return true
    }

    func mergedRecentCandidatesLocked(
        fallbackCandidates: [DoorayNotification],
        settings: SettingsSnapshot
    ) -> [DoorayNotification] {
        mergeRecentCandidatesLocked(into: &_snapshot.recentNotifications, fallbackCandidates: fallbackCandidates, settings: settings)
        return _snapshot.recentNotifications
    }

    func mergeRecentCandidatesLocked(
        into candidates: inout [DoorayNotification],
        fallbackCandidates: [DoorayNotification],
        settings: SettingsSnapshot
    ) {
        let now = clock.now()
        guard !fallbackCandidates.isEmpty else {
            candidates.removeAll { settings.excludesRecentNotification($0, at: now) }
            return
        }

        // Resolve both sources before filtering. Otherwise an OS copy can bypass the
        // hidden parent learned from its server copy, regardless of which arrives first.
        let existingIDs = Set(candidates.map(\.id))
        for raw in fallbackCandidates {
            var item = resolveChannelIdIfMissingLocked(raw, settings: settings)
            applyKnownRevisionLocked(to: &item)
            if item.attachment == nil { item.attachment = attachmentCache[item.id]?.metadata }
            item = reclassifyNotification(item, rule: settings.mentionRule)
            if let index = item.matchingDeliveryIndex(in: candidates, batch: fallbackCandidates) {
                candidates[index] = candidates[index].mergingDelivery(item, rule: settings.mentionRule)
            } else {
                candidates.append(item)
            }
        }
        candidates.removeAll { settings.excludesRecentNotification($0, at: now, applyPriorityFilter: !existingIDs.contains($0.id)) }
        candidates.sort { $0.deliveredDate > $1.deliveredDate }
        if candidates.count > maxRecentNotifications {
            candidates.removeLast(candidates.count - maxRecentNotifications)
        }
    }

    func isRecentNotificationVisibleLocked(_ item: DoorayNotification, displayMode: DisplayMode) -> Bool {
        if displayMode == .dedicatedBoard {
            return _snapshot.isNotificationVisible(item)
        }
        return bannerNotifications.contains { $0.containsLocalReceipt(matching: item) }
    }

    func prepareForReplayLocked(_ raw: DoorayNotification, settings: SettingsSnapshot) -> DoorayNotification {
        var replayed = resolveChannelIdIfMissingLocked(raw, settings: settings)
        applyKnownRevisionLocked(to: &replayed)
        replayed.replayReadStamp = .init(
            sequenceRevision: sequenceReadRevision, clockGeneration: readSyncWatcher?.captureReadClockGeneration(),
            date: clock.now()
        )
        if replayed.attachment == nil {
            replayed.attachment = attachmentCache[replayed.id]?.metadata
        }
        replayed = reclassifyNotification(replayed, rule: settings.mentionRule)
        return replayed
    }

    func grantReplayGraceLocked(for notifications: [DoorayNotification]) {
        let now = clock.now()
        for item in notifications {
            if let idx = findCardIndexLocked(item) {
                autoExpireGraceByCardId[_snapshot.cards[idx].id] = now
            }
        }
    }

    func recordRecentTitleLocked(_ item: DoorayNotification) {
        recentRoomTitles.removeAll { $0.source.title == item.title }
        recentRoomTitles.insert(RecentRoomTitle(deliveryID: item.id, source: RoomMuteSource(item)), at: 0)
        if recentRoomTitles.count > maxRecentTitles {
            recentRoomTitles.removeLast()
        }
    }

    @discardableResult
    func rolloverDailyCountIfNeededLocked(now: Date) -> Bool {
        let comps = calendar.calendar.dateComponents([.year, .month, .day], from: now)
        let today = String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
        guard dailyCountDayKey != today else { return false }
        let hadPriorDay = !dailyCountDayKey.isEmpty || _snapshot.dailyHandledCount > 0 || _snapshot.lastHandledAt != nil
        dailyCountDayKey = today
        guard hadPriorDay else { return false }
        _snapshot.dailyHandledCount = 0
        _snapshot.dailyHandledHighPriorityCount = 0
        _snapshot.lastHandledAt = nil
        countedHandledMessageIds.removeAll(keepingCapacity: false)
        countedHandledMessageOrder.removeAll(keepingCapacity: false)
        return true
    }

    func recordHandledMessagesLocked(_ messages: [DoorayNotification]) {
        recordHandledReceiptsLocked { record in
            for message in messages where !message.isTest {
                message.forEachReceipt { record($0.id, message.priority) }
            }
        }
    }

    func recordHandledReceiptsLocked(_ visit: ((_ id: UUID, _ priority: PriorityTier) -> Void) -> Void) {
        let now = clock.now()
        _ = rolloverDailyCountIfNeededLocked(now: now)

        var added = 0
        var addedHighPriority = 0
        visit { id, priority in
            if countedHandledMessageIds.insert(id).inserted {
                countedHandledMessageOrder.append(id)
                added += 1
                if priority.isHighPriority { addedHighPriority += 1 }
            }
        }
        if countedHandledMessageOrder.count > maxHandledOrder {
            let excess = countedHandledMessageOrder.count - maxHandledOrder
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        guard added > 0 else { return }
        _snapshot.dailyHandledCount += added
        _snapshot.dailyHandledHighPriorityCount += addedHighPriority
        _snapshot.lastHandledAt = now
    }

    func updatePausedCatchUpSnapshotLocked() {
        _snapshot.pausedArrivalCount = pausedArrivals.count
        guard !pausedArrivals.isEmpty else {
            _snapshot.pausedCatchUpSummary = nil
            return
        }
        let settings = settingsStore.load()
        let p1OrVIP = pausedArrivals.filter {
            $0.priority.isHighPriority || settings.isVIPChannel(title: $0.title, thread: $0.thread)
        }.count
        var roomCounts: [String: Int] = [:]
        var roomOrder: [String] = []
        for item in pausedArrivals {
            if roomCounts[item.title] == nil {
                roomOrder.append(item.title)
            }
            roomCounts[item.title, default: 0] += 1
        }
        let topRooms = roomOrder
            .sorted { (roomCounts[$0] ?? 0) > (roomCounts[$1] ?? 0) }
            .prefix(2)
            .joined(separator: ", ")
        var parts = ["일시정지 중 알림 \(pausedArrivals.count)건"]
        if p1OrVIP > 0 {
            parts.append("중요 \(p1OrVIP)건")
        }
        if !topRooms.isEmpty {
            parts.append("주요: \(topRooms)")
        }
        _snapshot.pausedCatchUpSummary = parts.joined(separator: " · ")
    }

    func prunePausedArrivalsLocked(where shouldRemove: (DoorayNotification) -> Bool) {
        guard !pausedArrivals.isEmpty else {
            updatePausedCatchUpSnapshotLocked()
            return
        }
        pausedArrivals.removeAll(where: shouldRemove)
        updatePausedCatchUpSnapshotLocked()
    }

    func recordMutedCardForUndoLocked(_ card: ChannelCard) {
        var accumulated = card
        if let message = card.conversationAnchor,
           let index = mutedCardRestoreBuffer.firstIndex(where: { matchesCardConversationLocked($0.card, item: message) }) {
            let existing = mutedCardRestoreBuffer.remove(at: index)
            mergeCardData(into: &accumulated, from: existing.card, updateTitleFromLatest: true)
        }
        mutedCardRestoreBuffer.insert(MutedCardRecovery(card: accumulated), at: 0)
        if mutedCardRestoreBuffer.count > 10 {
            mutedCardRestoreBuffer = Array(mutedCardRestoreBuffer.prefix(10))
        }
    }

    func filterCardForUndoLocked(_ card: inout ChannelCard, settings: SettingsSnapshot) {
        guard !card.isPinned, settings.filterMode != .priorityAll || !settings.mutedKeywords.isEmpty else { return }
        let count = card.retainedMessages.count
        card.retainedMessages.removeAll { message in
            shouldRemoveMessageLocked(message, settings: settings,
                                      isVIP: settings.isVIPChannel(title: message.title, thread: message.thread),
                                      category: "board")
        }
        if card.retainedMessages.count != count { clearCardSummary(&card) }
    }

    func restoreMutedCardsFromBufferLocked(matching target: RoomMuteTarget? = nil,
                                           preserving previouslyRecovered: Set<UUID> = [],
                                           to effects: inout [BoardEffect]) -> Set<UUID> {
        guard !mutedCardRestoreBuffer.isEmpty,
              target != nil || mutedCardRestoreBuffer.contains(where: \.undoRequested) else { return previouslyRecovered }
        let settings = settingsStore.load()
        let now = clock.now()
        var remaining: [MutedCardRecovery] = []
        var recovered = previouslyRecovered
        var restoredId: UUID?
        for entry in mutedCardRestoreBuffer.reversed() {
            guard target != nil || entry.undoRequested else {
                remaining.append(entry)
                continue
            }
            var card = entry.card
            let separated = repartitionCardLocked(&card, settings: settings)
            for var partition in ([card] + separated).reversed() {
                guard let item = partition.retainedMessages.first else { continue }
                let requested = target.map { $0.matches(item) } ?? entry.undoRequested
                guard requested, !settings.isChannelMuted(item, at: now) else {
                    remaining.append(MutedCardRecovery(card: partition, undoRequested: !requested && entry.undoRequested))
                    continue
                }
                filterCardForUndoLocked(&partition, settings: settings)
                guard !partition.retainedMessages.isEmpty else { continue }
                guard let id = admitBoardRecoveryLocked(partition, preserving: recovered, to: &effects) else {
                    remaining.append(MutedCardRecovery(card: partition, undoRequested: true))
                    continue
                }
                recovered.insert(id)
                restoredId = id
            }
        }
        // A reassigned room can split a buffered card. Keep its blocked partitions
        // until another admission opportunity instead of discarding them here.
        mutedCardRestoreBuffer = Array(remaining.reversed())
        guard let restoredId else { return previouslyRecovered }
        sortAndCapCardsLocked(effects: &effects)
        _snapshot.highlightedCardId = restoredId
        _snapshot.pulseHighPriority = false
        if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        return recovered
    }

    func cancelInFlightSummaryIfNeededLocked(for card: ChannelCard, to effects: inout [BoardEffect]) {
        guard card.isSummarizing || !inFlightSummaryFingerprints.isEmpty else { return }
        cancelSummaryLocked(for: card, fingerprint: CardSummaryPolicy.fingerprint(for: card), to: &effects)
    }

    func invalidateChangedSummaryLocked(for before: ChannelCard, at index: Int, to effects: inout [BoardEffect]) {
        guard before.summaryText != nil || before.summaryActionTag != nil
                || before.isSummarizing || !inFlightSummaryFingerprints.isEmpty else { return }
        guard CardSummaryPolicy.shouldSummarize(_snapshot.cards[index]) else {
            cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
            clearCardSummary(&_snapshot.cards[index])
            return
        }
        guard before.isSummarizing || !inFlightSummaryFingerprints.isEmpty else { return }
        let fingerprint = CardSummaryPolicy.fingerprint(for: before)
        guard before.isSummarizing || inFlightSummaryFingerprints.contains(fingerprint),
              fingerprint != CardSummaryPolicy.fingerprint(for: _snapshot.cards[index]) else { return }
        cancelSummaryLocked(for: before, fingerprint: fingerprint, to: &effects)
        _snapshot.cards[index].isSummarizing = false
    }

    private func cancelSummaryLocked(for card: ChannelCard, fingerprint: String, to effects: inout [BoardEffect]) {
        let wasInFlight = inFlightSummaryFingerprints.remove(fingerprint) != nil
        if wasInFlight || card.isSummarizing {
            effects.append(.cancelCardSummary(cardId: card.id))
        }
    }

    func archiveDismissedLocked(_ card: ChannelCard) {
        guard !card.retainedMessages.isEmpty else { return }
        var copy = card
        copy.isPinned = false
        _snapshot.dismissedHistory.removeAll { $0.id == copy.id }
        _snapshot.dismissedHistory.insert(copy, at: 0)
        if _snapshot.dismissedHistory.count > maxDismissedHistory {
            _snapshot.dismissedHistory = Array(_snapshot.dismissedHistory.prefix(maxDismissedHistory))
        }
    }

    func findCardIndexLocked(_ item: DoorayNotification) -> Int? {
        _snapshot.cards.firstIndex { matchesCardConversationLocked($0, item: item) }
    }

    func matchesCardConversationLocked(_ card: ChannelCard, item: DoorayNotification) -> Bool {
        if let anchor = card.conversationAnchor, !anchor.hasSameLocalDelivery(as: item),
           (anchor.conversationChannelId == nil && canUseCurrentTitleMapping(for: anchor)
            && readSyncWatcher?.isTitleMappingAmbiguous(anchor.title) == true)
            || (item.conversationChannelId == nil && canUseCurrentTitleMapping(for: item)
                && readSyncWatcher?.isTitleMappingAmbiguous(item.title) == true) {
            return false
        }
        return card.isSameConversation(as: item)
    }

    func upsertBoardNotificationLocked(
        _ notification: DoorayNotification,
        batch: [DoorayNotification] = [],
        rule: MentionRule,
        isVIP: Bool = false,
        replaying: Bool = false,
        replayRowsByCard: [UUID: Set<UUID>] = [:],
        effects: inout [BoardEffect]
    ) -> (cardId: UUID, wasCoalesced: Bool, replayRowID: UUID?) {
        if let existingIdx = findCardIndexLocked(notification) {
            let beforeCard = _snapshot.cards[existingIdx]
            var incoming = notification
            var didCoalesce = false
            let rowIndex: Int
            if incoming.foldedReceipts.isEmpty,
               let foldedIdx = beforeCard.retainedMessages.firstIndex(where: { $0.representsFoldedDelivery(incoming) }) {
                guard replaying else { return (beforeCard.id, true, nil) }
                incoming = beforeCard.retainedMessages[foldedIdx]
                rowIndex = foldedIdx
                didCoalesce = true
            } else if let dupIdx = (!incoming.foldedReceipts.isEmpty
                                   ? beforeCard.retainedMessages.firstIndex { $0.sharesFoldedDelivery(with: incoming) }
                                   : nil) ?? incoming.matchingDeliveryIndex(in: beforeCard.retainedMessages, batch: batch) {
                var existing = beforeCard.retainedMessages[dupIdx]
                if !incoming.foldedReceipts.isEmpty || (replaying && !existing.foldedReceipts.isEmpty) {
                    existing.mergeFoldedReceipts(from: incoming, limit: maxReceiptsPerCardRow)
                }
                incoming = existing.mergingDelivery(incoming, rule: rule)
                _snapshot.cards[existingIdx].retainedMessages[dupIdx] = incoming
                rowIndex = dupIdx
            } else if incoming.priority == .bot,
                      let burstIdx = beforeCard.retainedMessages.firstIndex(where: { existing in
                          isCoalescableBotRepeat(existing: existing, incoming: incoming)
                      }) {
                didCoalesce = true
                _snapshot.cards[existingIdx].retainedMessages[burstIdx].foldBotRepeat(incoming, receiptLimit: maxReceiptsPerCardRow)
                rowIndex = burstIdx
            } else {
                rowIndex = _snapshot.cards[existingIdx].retainedMessages.endIndex
                _snapshot.cards[existingIdx].retainedMessages.append(incoming)
            }

            let replayRowID: UUID?
            if replaying {
                let row = _snapshot.cards[existingIdx].retainedMessages[rowIndex]
                replayRowID = row.containsLocalReceipt(matching: notification) ? row.id : nil
            } else {
                replayRowID = nil
            }
            sortAndCapMessagesLocked(
                in: &_snapshot.cards[existingIdx], replayRows: replayRowsByCard[beforeCard.id] ?? [],
                requestedRowID: replayRowID
            )
            if _snapshot.cards[existingIdx].retainedMessages.first?.id == incoming.id {
                _snapshot.cards[existingIdx].title = incoming.title
            }
            if _snapshot.cards[existingIdx].channelId == nil, let chId = incoming.channelId {
                _snapshot.cards[existingIdx].channelId = chId
                for j in _snapshot.cards[existingIdx].retainedMessages.indices where _snapshot.cards[existingIdx].retainedMessages[j].channelId == nil {
                    _snapshot.cards[existingIdx].retainedMessages[j].channelId = chId
                    _snapshot.cards[existingIdx].retainedMessages[j].channelIdInferredFromTitle = true
                }
            }
            _snapshot.cards[existingIdx].isVIP = isVIP
            invalidateChangedSummaryLocked(for: beforeCard, at: existingIdx, to: &effects)
            return (beforeCard.id, didCoalesce, replayRowID)
        } else {
            let newCard = ChannelCard(
                channelId: notification.channelId,
                title: notification.title,
                messages: [notification],
                isPinned: false,
                isVIP: isVIP
            )
            _snapshot.cards.insert(newCard, at: 0)
            return (newCard.id, false, replaying ? notification.id : nil)
        }
    }

    func sortAndCapMessagesLocked(in card: inout ChannelCard, replayRows: Set<UUID> = [], requestedRowID: UUID? = nil) {
        card.retainedMessages.sort { $0.precedesOnCard($1) }
        if (requestedRowID != nil || !replayRows.isEmpty), card.retainedMessages.count > maxMessagesPerCard {
            // Reserve slots for the newest requested rows before filling the rest
            // with ordinary rows. Keep both portions ordered by their real dates.
            func isRequested(_ row: DoorayNotification) -> Bool {
                row.id == requestedRowID || replayRows.contains(row.id)
            }
            var displacementEnd = maxMessagesPerCard
            for index in maxMessagesPerCard..<card.retainedMessages.count where isRequested(card.retainedMessages[index]) {
                guard let displaced = card.retainedMessages[..<displacementEnd].lastIndex(where: { !isRequested($0) }) else { break }
                // Append requested rows to the visible prefix and prepend displaced
                // rows to overflow, preserving chronological ties in both portions.
                let requestedRow = card.retainedMessages.remove(at: index)
                let displacedRow = card.retainedMessages.remove(at: displaced)
                card.retainedMessages.insert(requestedRow, at: maxMessagesPerCard - 1)
                card.retainedMessages.insert(displacedRow, at: maxMessagesPerCard)
                displacementEnd = displaced
            }
        }
        card.messageDisplayLimit = maxMessagesPerCard
        boundCardRetentionLocked(&card)
    }

    func boundCardRetentionLocked(_ card: inout ChannelCard) {
        card.boundHiddenPayload(rowLimit: maxRetainedMessagesPerCard, textByteLimit: maxHiddenTextBytesPerCard)
    }

    func regroupEnrichedBotReceiptLocked(in card: inout ChannelCard, at index: Int) -> Bool {
        let incoming = card.retainedMessages[index]
        guard incoming.priority == .bot, incoming.channelSeq == nil, incoming.channelLogId == nil, incoming.mediaKind == nil,
              let match = card.retainedMessages.indices.first(where: { other in
                  guard other != index else { return false }
                  let existing = card.retainedMessages[other]
                  return existing.isSameBannerConversation(as: incoming)
                      && isCoalescableBotRepeat(existing: existing, incoming: incoming)
              }) else { return false }
        let keep = card.retainedMessages[match].deliveredDate <= incoming.deliveredDate ? match : index
        let remove = keep == match ? index : match
        let repeated = card.retainedMessages[remove]
        card.retainedMessages[keep].foldBotRepeat(repeated, receiptLimit: maxReceiptsPerCardRow)
        card.retainedMessages.remove(at: remove)
        return true
    }

    private func isCoalescableBotRepeat(existing: DoorayNotification, incoming: DoorayNotification) -> Bool {
        guard existing.isTest == incoming.isTest,
              existing.priority == .bot,
              incoming.priority == .bot,
              abs(incoming.deliveredDate.timeIntervalSince(existing.deliveredDate)) <= 300.0,
              (existing.sender ?? "") == (incoming.sender ?? ""),
              existing.cleanBody == incoming.cleanBody,
              existing.channelSeq == nil, incoming.channelSeq == nil,
              existing.channelLogId == nil, incoming.channelLogId == nil,
              existing.mediaKind == nil, incoming.mediaKind == nil,
              existing.attachment == incoming.attachment else {
            return false
        }
        // Avoid merging unenriched placeholder webhooks (empty/bot-name-only body) before WAPI attachment fetch completes.
        if existing.attachment == nil && incoming.attachment == nil {
            let trimmed = existing.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty
                || trimmed == existing.title
                || trimmed == (existing.sender ?? "")
                || NotificationClassifier.isStandaloneWebhookBroadcastCandidate(trimmed) {
                return false
            }
        }
        return true
    }

    func appendBannerPresentationLocked(_ item: DoorayNotification, to effects: inout [BoardEffect]) {
        if canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden { effects.append(.showBanner(item)) }
    }

    func upsertBannerLocked(
        _ notification: DoorayNotification, groupPriority: PriorityTier? = nil,
        userRequested: Bool = false, preserving protectedIDs: Set<UUID> = [],
        deferCapacity: Bool = false, to effects: inout [BoardEffect]
    ) -> DoorayNotification? {
        if userRequested, notification.foldedReceipts.isEmpty,
           let folded = bannerNotifications.first(where: { $0.representsFoldedDelivery(notification) }) {
            return folded
        }
        if let idx = bannerNotifications.firstIndex(where: { $0.id == notification.id }) {
            var updated = notification
            if userRequested, notification.foldedReceipts.isEmpty, !bannerNotifications[idx].foldedReceipts.isEmpty {
                // The row can retain its anchor ID after that receipt was read.
                // An explicit replay adds the anchor back without overwriting the surviving receipts.
                updated = bannerNotifications[idx]
                updated.mergeFoldedReceipts(from: notification, limit: maxReceiptsPerCardRow)
            }
            bannerNotifications[idx] = updated
            if deferCapacity { return updated }
            enforceBannerCapacityLocked(preserving: protectedIDs, to: &effects)
            return bannerNotifications.contains { $0.id == updated.id } ? updated : nil
        }
        let groups = bannerGroupsLocked
        let existingGroup = Self.matchingBannerGroupIndex(in: groups, for: notification).map { groups[$0] }
        if !deferCapacity, existingGroup == nil, groups.count >= maxVisibleBanners {
            let victims = groups.filter { group in !group.contains { protectedIDs.contains($0.id) } }
                .sorted(by: bannerEvictsBefore)
            let lastVictimIndex = groups.count - maxVisibleBanners
            let incoming = groupPriority ?? notification.priority
            guard victims.indices.contains(lastVictimIndex),
                  userRequested || Self.bannerGroupPriority(victims[lastVictimIndex]) >= incoming else { return nil }
            for victim in victims[...lastVictimIndex] { evictBannerGroupLocked(victim, to: &effects) }
        }
        if bannerAdmissionOrder.count > bannerNotifications.count {
            let liveIDs = Set(bannerNotifications.lazy.map(\.id))
            bannerAdmissionOrder = bannerAdmissionOrder.filter { liveIDs.contains($0.key) }
        }
        if let existingGroup {
            bannerAdmissionOrder[notification.id] = bannerGroupAdmissionOrder(existingGroup)
        } else {
            bannerAdmissionOrder[notification.id] = nextBannerAdmission
            nextBannerAdmission += 1
        }
        bannerNotifications.append(notification)
        return notification
    }

    private func bannerGroupAdmissionOrder(_ group: [DoorayNotification]) -> UInt64 {
        group.lazy.compactMap { self.bannerAdmissionOrder[$0.id] }.min() ?? .max
    }

    private func bannerEvictsBefore(_ lhs: [DoorayNotification], _ rhs: [DoorayNotification]) -> Bool {
        let leftPriority = Self.bannerGroupPriority(lhs)
        let rightPriority = Self.bannerGroupPriority(rhs)
        if leftPriority != rightPriority { return leftPriority > rightPriority }
        return bannerGroupAdmissionOrder(lhs) < bannerGroupAdmissionOrder(rhs)
    }

    private func evictBannerGroupLocked(_ group: [DoorayNotification], to effects: inout [BoardEffect]) {
        removeBannerNotificationsLocked(group)
        if !_snapshot.isBannerStackHidden {
            effects.append(contentsOf: group.map { .dismissBanner($0.id) })
        }
    }

    func enforceBannerCapacityLocked(preserving protectedIDs: Set<UUID> = [], to effects: inout [BoardEffect]) {
        let groups = bannerGroupsLocked
        guard groups.count > maxVisibleBanners else { return }
        let victims = groups.sorted {
            if !protectedIDs.isEmpty {
                let leftProtected = $0.contains { protectedIDs.contains($0.id) }
                let rightProtected = $1.contains { protectedIDs.contains($0.id) }
                if leftProtected != rightProtected { return !leftProtected }
            }
            return bannerEvictsBefore($0, $1)
        }
        for victim in victims.prefix(groups.count - maxVisibleBanners) {
            evictBannerGroupLocked(victim, to: &effects)
        }
    }

    var bannerGroupsLocked: [[DoorayNotification]] { Self.groupBanners(bannerNotifications) }

    /// Groups deliveries in arrival order. A title-only anchor must not connect conflicting known IDs.
    package static func groupBanners(_ notifications: [DoorayNotification]) -> [[DoorayNotification]] {
        var groups: [[DoorayNotification]] = []
        for item in notifications {
            if let idx = matchingBannerGroupIndex(in: groups, for: item) {
                groups[idx].append(item)
            } else {
                groups.append([item])
            }
        }
        return groups
    }

    static func matchingBannerGroupIndex(in groups: [[DoorayNotification]], for item: DoorayNotification) -> Int? {
        let incomingID = item.conversationChannelId
        var titleMatch: Int?
        for (index, group) in groups.enumerated()
            where group[0].hasSameConversationScope(as: item) {
            if let incomingID, let knownID = group.lazy.compactMap(\.conversationChannelId).first {
                if knownID == incomingID { return index }
            } else if titleMatch == nil, group[0].isSameBannerConversation(as: item) {
                titleMatch = index
            }
        }
        return titleMatch
    }

    static func bannerGroupPriority(_ group: [DoorayNotification]) -> PriorityTier {
        group.lazy.map(\.priority).min() ?? .bot
    }

    /// Removes every banner notification coalesced with `id` (the conversation's whole banner), in arrival order.
    func removeBannerGroupLocked(containing id: UUID) -> [DoorayNotification] {
        guard let group = bannerGroupsLocked.first(where: { $0.contains { $0.id == id } }) else { return [] }
        removeBannerNotificationsLocked(group)
        return group
    }

    private func removeBannerNotificationsLocked(_ group: [DoorayNotification]) {
        let groupIds = Set(group.lazy.map(\.id))
        bannerNotifications.removeAll { groupIds.contains($0.id) }
    }

    func wakeMatchingBannerSnoozesLocked(_ item: DoorayNotification, to effects: inout [BoardEffect]) -> Bool {
        var wokeAny = false
        while let idx = _snapshot.snoozedCards.firstIndex(where: { matchesCardConversationLocked($0.card, item: item) }) {
            let entry = _snapshot.snoozedCards[idx]
            guard restoreSnoozedBannerLocked(
                entry.card, groupPriority: min(entry.card.highestPriority, item.priority), to: &effects
            ) != nil else { break }
            _snapshot.snoozedCards.remove(at: idx)
            wokeAny = true
            logMessagesLocked(entry.card.retainedMessages, category: "board", event: "snoozeWoke", reason: "newMessage")
        }
        return wokeAny
    }

    func mergeCardData(
        into target: inout ChannelCard,
        from source: ChannelCard,
        updateTitleFromLatest: Bool
    ) {
        target.isPinned = target.isPinned || source.isPinned
        target.isVIP = target.isVIP || source.isVIP
        for var msg in source.retainedMessages {
            let existingIdx = target.retainedMessages.firstIndex { $0.sharesFoldedDelivery(with: msg) }
                ?? msg.matchingDeliveryIndex(in: target.retainedMessages, batch: source.retainedMessages)
            if let existingIdx {
                var existing = target.retainedMessages[existingIdx]
                let rule = settingsStore.load().mentionRule
                if !existing.foldedReceipts.isEmpty || !msg.foldedReceipts.isEmpty {
                    existing.mergeFoldedReceipts(from: msg, limit: maxReceiptsPerCardRow)
                    // Two cards can independently contain different subsets of the same burst.
                    // Coalesce every overlap, not just the first matching rendered row.
                    var destination = existingIdx
                    for index in target.retainedMessages.indices.reversed() where index != existingIdx {
                        let other = target.retainedMessages[index]
                        if existing.sharesFoldedDelivery(with: other) {
                            existing.mergeFoldedReceipts(from: other, limit: maxReceiptsPerCardRow)
                            target.retainedMessages.remove(at: index)
                            if index < existingIdx { destination -= 1 }
                        }
                    }
                    target.retainedMessages[destination] = existing.mergingDelivery(msg, rule: rule)
                } else {
                    target.retainedMessages[existingIdx] = existing.mergingDelivery(msg, rule: rule)
                }
            } else {
                if msg.channelId == nil, let chId = target.channelId, !chId.isEmpty {
                    msg.channelId = chId
                    msg.channelIdInferredFromTitle = true
                }
                target.retainedMessages.append(msg)
            }
        }
        sortAndCapMessagesLocked(in: &target)
        if (target.channelId == nil || target.channelId?.isEmpty == true), let chId = source.channelId, !chId.isEmpty {
            target.channelId = chId
            for j in target.retainedMessages.indices where target.retainedMessages[j].channelId == nil {
                target.retainedMessages[j].channelId = chId
                target.retainedMessages[j].channelIdInferredFromTitle = true
            }
        }
        if updateTitleFromLatest, let newestTitle = target.retainedMessages.first?.title {
            target.title = newestTitle
        }
        target.summaryText = nil
        target.summaryActionTag = nil
        target.isSummarizing = false
    }

    private func isPreviewOnlyAttachment(_ attachment: NotificationAttachment) -> Bool {
        attachment.title == nil && attachment.text == nil && attachment.titleLink == nil
            && attachment.colorHex == nil && attachment.extraCount == 0 && attachment.extraSearchableText == nil
    }

    func attachAndReclassifyLocked(
        _ notification: inout DoorayNotification,
        attachment: NotificationAttachment,
        rule: MentionRule
    ) -> Bool {
        if let preview = attachment.previewData, isPreviewOnlyAttachment(attachment) {
            if let existing = notification.attachment {
                notification.attachment = NotificationAttachment(
                    title: existing.title, text: existing.text, titleLink: existing.titleLink, colorHex: existing.colorHex,
                    extraCount: existing.extraCount, extraSearchableText: existing.extraSearchableText, previewData: preview
                )
            } else {
                notification.attachment = attachment
            }
            return false
        }
        let previous = notification.priority
        let wasAttachmentMention = previous == .mention
            && NotificationClassifier.attachmentMentionsUser(notification.attachment, rule: rule)
        notification.attachment = attachment
        notification.hasRevisedAttachment = true
        // An attachment revision can retract only the evidence it replaces.
        if wasAttachmentMention {
            notification = reclassifyNotification(notification, rule: rule)
        } else if NotificationClassifier.attachmentMentionsUser(attachment, rule: rule) {
            notification.priority = .mention
        } else if previous == .dm, notification.sender == nil, notification.mediaKind == nil,
                  NotificationClassifier.isStandaloneWebhookBroadcastCandidate(notification.cleanBody) {
            notification.priority = .bot
        }
        if previous != .bot, notification.priority == .bot {
            recordChannelTypeObservationLocked(notification)
        }
        return previous != .mention && notification.priority == .mention
    }

    func appendHighPrioritySoundIfNeededLocked(
        isTest: Bool,
        settings: SettingsSnapshot,
        to effects: inout [BoardEffect]
    ) {
        guard canPresentBackgroundAlertsLocked, !isTest, settings.playSoundOnHighPriority else { return }
        let now = elapsedTime()
        if let lastSoundAt, now - lastSoundAt < .seconds(2) { return }
        lastSoundAt = now
        effects.append(.playHighPrioritySound)
    }

    func mergeRestoredOrWokenCardLocked(_ card: ChannelCard, to effects: inout [BoardEffect]) -> UUID {
        let existing = card.conversationAnchor.flatMap(findCardIndexLocked)
        return mergeRecoveryLocked(prepareRecoveryLocked(card, existing: existing), existing: existing, to: &effects)
    }

    func admitBoardRecoveryLocked(_ card: ChannelCard, preserving recovered: Set<UUID> = [],
                                  to effects: inout [BoardEffect]) -> UUID? {
        let existing = card.conversationAnchor.flatMap(findCardIndexLocked)
        let prepared = prepareRecoveryLocked(card, existing: existing)
        if existing == nil, _snapshot.cards.count >= maxBoardCards {
            // Recoveries must not displace pins or another card restored by this request.
            var victim: (index: Int, order: BoardCardOrder)?
            for (index, active) in _snapshot.cards.enumerated() where !active.isPinned && !recovered.contains(active.id) {
                let order = BoardCardOrder(active)
                if victim.map({ order >= $0.order }) ?? true { victim = (index, order) }
            }
            guard let victim, BoardCardOrder(prepared) <= victim.order else { return nil }
            let removed = _snapshot.cards.remove(at: victim.index)
            cancelInFlightSummaryIfNeededLocked(for: removed, to: &effects)
            autoExpireGraceByCardId.removeValue(forKey: removed.id)
        }
        return mergeRecoveryLocked(prepared, existing: existing, to: &effects)
    }

    private func prepareRecoveryLocked(_ card: ChannelCard, existing: Int?) -> ChannelCard {
        var updated = card
        updated.isVIP = settingsStore.load().isVIPChannel(title: card.title, thread: card.thread)
        if existing == nil { sortAndCapMessagesLocked(in: &updated) }
        return updated
    }

    private func mergeRecoveryLocked(_ card: ChannelCard, existing: Int?, to effects: inout [BoardEffect]) -> UUID {
        let resultId: UUID
        if let existing {
            cancelInFlightSummaryIfNeededLocked(for: _snapshot.cards[existing], to: &effects)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            mergeCardData(into: &_snapshot.cards[existing], from: card, updateTitleFromLatest: false)
            _snapshot.cards[existing].isVIP = card.isVIP
            resultId = _snapshot.cards[existing].id
        } else {
            _snapshot.cards.insert(card, at: 0)
            resultId = card.id
        }
        autoExpireGraceByCardId[resultId] = clock.now()
        return resultId
    }

    func repartitionCardLocked(_ card: inout ChannelCard, settings: SettingsSnapshot) -> [ChannelCard] {
        guard let latest = card.retainedMessages.first else { return [] }
        let primaryID = card.retainedMessages.lazy.compactMap(\.conversationChannelId).first
        card.channelId = primaryID
        card.isVIP = settings.isVIPChannel(title: latest.title, thread: latest.thread)
        guard card.retainedMessages.dropFirst().contains(where: {
            latest.blocksTitleGrouping || $0.blocksTitleGrouping
                || !$0.hasSameConversationScope(as: latest)
                || $0.conversationChannelId != latest.conversationChannelId || $0.thread != latest.thread
        }) else { return [] }
        let groups = Self.groupBanners(card.retainedMessages)
        guard groups.count > 1 else { return [] }

        func partition(_ messages: [DoorayNotification], id: UUID) -> ChannelCard {
            let latest = messages[0]
            var part = ChannelCard(id: id, channelId: messages.lazy.compactMap(\.conversationChannelId).first,
                               title: latest.title, messages: messages, isPinned: card.isPinned,
                               isVIP: settings.isVIPChannel(title: latest.title, thread: latest.thread))
            part.messageDisplayLimit = card.messageDisplayLimit
            return part
        }

        let partitions = groups.enumerated().map { index, messages in
            partition(messages, id: index == 0 ? card.id : UUID())
        }
        card = partitions[0]
        return Array(partitions.dropFirst())
    }

    func repartitionSnoozedCardLocked(at index: Int, settings: SettingsSnapshot) -> Range<Int> {
        let separated = repartitionCardLocked(&_snapshot.snoozedCards[index].card, settings: settings)
        if !separated.isEmpty {
            let wakeAt = _snapshot.snoozedCards[index].wakeAt
            _snapshot.snoozedCards.insert(contentsOf: separated.map { SnoozedCard(card: $0, wakeAt: wakeAt) }, at: index + 1)
        }
        return index..<(index + 1 + separated.count)
    }

    func repartitionBoardCardsLocked(settings: SettingsSnapshot, to effects: inout [BoardEffect]) {
        var separated: [ChannelCard] = []
        for index in _snapshot.cards.indices {
            let original = _snapshot.cards[index]
            let partitions = repartitionCardLocked(&_snapshot.cards[index], settings: settings)
            guard !partitions.isEmpty else { continue }
            cancelInFlightSummaryIfNeededLocked(for: original, to: &effects)
            for card in partitions {
                autoExpireGraceByCardId[card.id] = autoExpireGraceByCardId[original.id]
            }
            separated += partitions
        }
        _snapshot.cards += separated
        mergeCardsWithSameChannelIdLocked(to: &effects)
    }

    func mergeCardsWithSameChannelIdLocked(to effects: inout [BoardEffect]) {
        var merged: [ChannelCard] = []
        for card in _snapshot.cards {
            if let message = card.conversationAnchor,
               let existingIdx = merged.firstIndex(where: { matchesCardConversationLocked($0, item: message) }) {
                cancelInFlightSummaryIfNeededLocked(for: merged[existingIdx], to: &effects)
                cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
                mergeCardData(into: &merged[existingIdx], from: card, updateTitleFromLatest: true)
            } else {
                merged.append(card)
            }
        }
        _snapshot.cards = merged
    }

    struct BoardRecoveryAdmission {
        let count: Int
        let unpinnedRanks: [UUID: BoardCardOrder]
    }

    func boardRecoveryAdmissionLocked() -> BoardRecoveryAdmission {
        var ranks: [UUID: BoardCardOrder] = [:]
        if _snapshot.displayMode == .dedicatedBoard,
           mutedCardRestoreBuffer.contains(where: \.undoRequested)
            || _snapshot.snoozedCards.first.map({ $0.wakeAt <= clock.now() }) == true {
            for card in _snapshot.cards where !card.isPinned { ranks[card.id] = BoardCardOrder(card) }
        }
        return BoardRecoveryAdmission(count: _snapshot.cards.count, unpinnedRanks: ranks)
    }

    func boardRecoveryOpportunityLocked(since before: BoardRecoveryAdmission) -> Bool {
        if _snapshot.cards.count < before.count { return true }
        guard !before.unpinnedRanks.isEmpty else { return false }
        return _snapshot.cards.contains { card in
            guard !card.isPinned, let prior = before.unpinnedRanks[card.id] else { return false }
            return prior < BoardCardOrder(card)
        }
    }

    struct BoardCardOrder: Comparable {
        let isPinned: Bool
        let priority: Int
        let isVIP: Bool
        let latest: Date

        init(_ card: ChannelCard) {
            isPinned = card.isPinned
            priority = card.highestPriority.rawValue
            isVIP = card.isVIP
            latest = card.latestDate ?? .distantPast
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            if lhs.isVIP != rhs.isVIP { return lhs.isVIP }
            return lhs.latest > rhs.latest
        }
    }

    /// Merge matching conversations and optionally fill vacancies; overflow stays in the bounded banner queue.
    @discardableResult
    func transferBannersToBoardLocked(
        settings: SettingsSnapshot, replayRowsByCard: [UUID: Set<UUID>] = [:], fillVacancies: Bool = true,
        to effects: inout [BoardEffect]
    ) -> Set<UUID> {
        guard !bannerNotifications.isEmpty else { return [] }
        let matchedOnly = !fillVacancies || _snapshot.cards.count >= maxBoardCards
        let protectedIDs = matchedOnly ? [] : Set(_snapshot.cards.lazy.map(\.id))
        var destinations: [UUID: UUID] = [:]
        for banner in bannerNotifications {
            if matchedOnly && findCardIndexLocked(banner) == nil { continue }
            let isVIP = settings.isVIPChannel(title: banner.title, thread: banner.thread)
            destinations[banner.id] = upsertBoardNotificationLocked(
                banner, rule: settings.mentionRule, isVIP: isVIP, replayRowsByCard: replayRowsByCard, effects: &effects
            ).cardId
        }
        guard !destinations.isEmpty else { return [] }
        sortAndCapCardsLocked(preserving: protectedIDs, effects: &effects)
        let transferred = Set(_snapshot.cards.lazy.map(\.id)).intersection(destinations.values)
        bannerNotifications.removeAll { banner in
            guard let id = destinations[banner.id], transferred.contains(id) else { return false }
            bannerAdmissionOrder.removeValue(forKey: banner.id)
            return true
        }
        return transferred
    }

    func sortAndCapCardsLocked(preserving protectedIDs: Set<UUID> = [], effects: inout [BoardEffect]) {
        // Precompute sort keys to avoid O(M) highestPriority scans inside the comparator.
        var indexed = _snapshot.cards.map { (card: $0, order: BoardCardOrder($0)) }
        indexed.sort { $0.order < $1.order }
        let overflow = indexed.count - maxBoardCards
        if overflow > 0 {
            if protectedIDs.isEmpty {
                for evicted in indexed.suffix(overflow) {
                    cancelInFlightSummaryIfNeededLocked(for: evicted.card, to: &effects)
                }
                indexed.removeLast(overflow)
            } else {
                let victims = Set(indexed.reversed().lazy.map(\.card.id)
                    .filter { !protectedIDs.contains($0) }.prefix(overflow))
                indexed.removeAll { entry in
                    guard victims.contains(entry.card.id) else { return false }
                    cancelInFlightSummaryIfNeededLocked(for: entry.card, to: &effects)
                    return true
                }
            }
            let liveIds = Set(indexed.lazy.map(\.card.id))
            autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveIds.contains($0.key) }
        }
        _snapshot.cards = indexed.map(\.card)
    }

    func sortAndCapCardsLocked() {
        var ignored: [BoardEffect] = []
        sortAndCapCardsLocked(effects: &ignored)
    }

    func reclassifyNotification(_ msg: DoorayNotification, rule: MentionRule) -> DoorayNotification {
        var updated = msg
        updated.priority = NotificationClassifier.priority(for: updated, rule: rule)
        return applyLearnedNonDMClassificationLocked(updated)
    }

    private func markKnownNonDMLocked(_ key: LearnedRoomKey, normalizedTitle: String) {
        if case .channel = key.room, !knownNonDMChannelIds.contains(key) {
            if knownNonDMChannelIds.count >= 500 {
                let trimCount = min(100, knownNonDMChannelIdOrder.count)
                for oldKey in knownNonDMChannelIdOrder.prefix(trimCount) {
                    knownNonDMChannelIds.remove(oldKey)
                }
                knownNonDMChannelIdOrder.removeFirst(trimCount)
            }
            knownNonDMChannelIds.insert(key)
            knownNonDMChannelIdOrder.append(key)
        }
        guard !normalizedTitle.isEmpty else { return }
        let titleKey = LearnedRoomKey(tenantHost: key.tenantHost, accountGeneration: key.accountGeneration,
                                      channelId: nil, normalizedTitle: normalizedTitle)
        if !knownNonDMChannelTitles.contains(titleKey) {
            if knownNonDMChannelTitles.count >= 500 {
                let trimCount = min(100, knownNonDMChannelTitleOrder.count)
                for oldKey in knownNonDMChannelTitleOrder.prefix(trimCount) {
                    knownNonDMChannelTitles.remove(oldKey)
                }
                knownNonDMChannelTitleOrder.removeFirst(trimCount)
            }
            knownNonDMChannelTitles.insert(titleKey)
            knownNonDMChannelTitleOrder.append(titleKey)
        }
    }

    private func canUseNonDMRoomLearning(for item: DoorayNotification) -> Bool {
        // Shared titles cannot supply room identity, but a channel ID still can.
        !item.isTest && !item.hasUnverifiedTenantOrigin && !item.isVerifiedDirectMessage
            && (!item.blocksTitleGrouping || item.channelId?.isEmpty == false)
    }

    func recordChannelTypeObservationLocked(_ item: DoorayNotification) {
        guard canUseNonDMRoomLearning(for: item) else { return }
        let normTitle = ChannelTitleMatcher.normalize(item.title)
        let key = LearnedRoomKey(tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration,
                                 channelId: item.channelId, normalizedTitle: normTitle)

        if item.priority == .bot || NotificationClassifier.isGroupSystemMessage(item.cleanBody) {
            markKnownNonDMLocked(key, normalizedTitle: normTitle)
            return
        }

        if let sender = item.sender?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty {
            if isKnownNonDMLocked(key) { return }
            if observedSendersByChannelKey[key] == nil {
                if observedSendersByChannelKey.count >= 500 {
                    let trimCount = min(100, observedSendersChannelKeyOrder.count)
                    for oldKey in observedSendersChannelKeyOrder.prefix(trimCount) {
                        observedSendersByChannelKey.removeValue(forKey: oldKey)
                    }
                    observedSendersChannelKeyOrder.removeFirst(trimCount)
                }
                observedSendersChannelKeyOrder.append(key)
            }
            observedSendersByChannelKey[key, default: []].insert(sender)
            if (observedSendersByChannelKey[key]?.count ?? 0) >= 2 {
                markKnownNonDMLocked(key, normalizedTitle: normTitle)
                observedSendersByChannelKey.removeValue(forKey: key)
                observedSendersChannelKeyOrder.removeAll { $0 == key }
            }
        }
    }

    func detectAndLearnBroadcastBotLocked(
        _ item: inout DoorayNotification,
        origin: BatchOrigin,
        enrichmentRequests: inout [(DoorayNotification, String)],
        updatedBannerNotifications: inout [DoorayNotification],
        boardDirty: inout Bool,
        effects: inout [BoardEffect]
    ) {
        // Replaying a historical receipt must neither match nor refresh broadcast evidence.
        guard origin != .replay, !item.isTest, !item.hasUnverifiedTenantOrigin, !item.requiresRoomVerification,
              item.sender == nil,
              NotificationClassifier.isStandaloneWebhookBroadcastCandidate(item.cleanBody) else {
            return
        }
        let body = item.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let normTitle = ChannelTitleMatcher.normalize(item.title)
        let channelKey = LearnedRoomKey(tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration,
                                        channelId: item.channelId, normalizedTitle: normTitle)

        let now = elapsedTime()
        let cutoff = now - .seconds(300)
        recentStandaloneBodies.removeAll { $0.observedAt < cutoff }

        let matchingPrior = recentStandaloneBodies.filter { obs in
            obs.channelKey.tenantHost == channelKey.tenantHost && obs.channelKey.accountGeneration == channelKey.accountGeneration
                && obs.channelKey != channelKey && obs.body == body
        }
        if !matchingPrior.isEmpty {
            item.learnStandaloneBroadcast(matching: body)
            markKnownNonDMLocked(channelKey, normalizedTitle: normTitle)

            let priorIds = Set(matchingPrior.map(\.notificationId))
            for obs in matchingPrior {
                markKnownNonDMLocked(obs.channelKey, normalizedTitle: ChannelTitleMatcher.normalize(obs.title))
            }
            downgradeBroadcastNotificationsLocked(
                matchingIds: priorIds,
                body: body,
                enrichmentRequests: &enrichmentRequests,
                updatedBannerNotifications: &updatedBannerNotifications,
                boardDirty: &boardDirty,
                effects: &effects
            )
        }

        if !recentStandaloneBodies.contains(where: { $0.body == body && $0.channelKey == channelKey && $0.notificationId == item.id }) {
            if recentStandaloneBodies.count >= 40 {
                recentStandaloneBodies.removeFirst()
            }
            recentStandaloneBodies.append(
                StandaloneBodyObservation(
                    body: body,
                    channelKey: channelKey,
                    title: item.title,
                    allowsTitleMapping: item.thread == nil && (item.channelId == nil || item.channelIdInferredFromTitle),
                    observedAt: now,
                    notificationId: item.id
                )
            )
        }
    }

    private func downgradeBroadcastNotificationsLocked(
        matchingIds: Set<UUID>,
        body: String,
        enrichmentRequests: inout [(DoorayNotification, String)],
        updatedBannerNotifications: inout [DoorayNotification],
        boardDirty: inout Bool,
        effects: inout [BoardEffect]
    ) {
        for cIdx in _snapshot.cards.indices {
            let beforeCard = _snapshot.cards[cIdx]
            var cardChanged = false
            for mIdx in _snapshot.cards[cIdx].retainedMessages.indices
            where matchingIds.contains(_snapshot.cards[cIdx].retainedMessages[mIdx].id) {
                if _snapshot.cards[cIdx].retainedMessages[mIdx].learnStandaloneBroadcast(matching: body) {
                    cardChanged = true
                    let upgradedMsg = _snapshot.cards[cIdx].retainedMessages[mIdx]
                    if upgradedMsg.attachment == nil,
                       let resolvedChId = upgradedMsg.channelId ?? _snapshot.cards[cIdx].channelId,
                       DeepLinkValidator.isStrictAsciiDigits(resolvedChId),
                       !enrichmentRequests.contains(where: { $0.0.id == upgradedMsg.id }) {
                        enrichmentRequests.append((upgradedMsg, resolvedChId))
                    }
                }
            }
            if cardChanged {
                invalidateChangedSummaryLocked(for: beforeCard, at: cIdx, to: &effects)
                boardDirty = true
            }
        }

        for bIdx in bannerNotifications.indices
        where matchingIds.contains(bannerNotifications[bIdx].id) {
            if bannerNotifications[bIdx].learnStandaloneBroadcast(matching: body) {
                let updated = bannerNotifications[bIdx]
                updatedBannerNotifications.append(updated)
                if updated.attachment == nil,
                   let chId = updated.channelId,
                   DeepLinkValidator.isStrictAsciiDigits(chId),
                   !enrichmentRequests.contains(where: { $0.0.id == updated.id }) {
                    enrichmentRequests.append((updated, chId))
                }
            }
        }

        for sIdx in _snapshot.snoozedCards.indices {
            for mIdx in _snapshot.snoozedCards[sIdx].card.retainedMessages.indices
            where matchingIds.contains(_snapshot.snoozedCards[sIdx].card.retainedMessages[mIdx].id) {
                if _snapshot.snoozedCards[sIdx].card.retainedMessages[mIdx].learnStandaloneBroadcast(matching: body) {
                    boardDirty = true
                }
            }
        }

        for rIdx in _snapshot.recentNotifications.indices
        where matchingIds.contains(_snapshot.recentNotifications[rIdx].id) {
            _snapshot.recentNotifications[rIdx].learnStandaloneBroadcast(matching: body)
        }

        for index in pausedArrivals.indices where matchingIds.contains(pausedArrivals[index].id) {
            if pausedArrivals[index].learnStandaloneBroadcast(matching: body) {
                boardDirty = true
            }
        }

        for (id, var pending) in pendingFilteredForEnrichment where matchingIds.contains(id) {
            pending.item.learnStandaloneBroadcast(matching: body)
            pendingFilteredForEnrichment[id] = pending
        }
    }

    private func isKnownNonDMLocked(_ key: LearnedRoomKey) -> Bool {
        switch key.room {
        case .channel: return knownNonDMChannelIds.contains(key)
        case .title: return knownNonDMChannelTitles.contains(key)
        }
    }

    func applyLearnedNonDMClassificationLocked(_ item: DoorayNotification) -> DoorayNotification {
        guard item.priority == .dm, canUseNonDMRoomLearning(for: item) else { return item }
        let key = LearnedRoomKey(tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration,
                                 channelId: item.channelId, normalizedTitle: ChannelTitleMatcher.normalize(item.title))
        guard isKnownNonDMLocked(key) else { return item }
        var copy = item
        copy.priority = .group
        return copy
    }

    func rescheduleSnoozeWakeLocked(after cutoff: Date = .distantPast) -> Date? {
        snoozeWakeToken?.cancel()
        snoozeWakeToken = nil
        guard let earliest = _snapshot.snoozedCards.first(where: { $0.wakeAt > cutoff })?.wakeAt else {
            return nil
        }
        let delay = max(0.5, earliest.timeIntervalSince(clock.now()))
        snoozeWakeToken = scheduler.scheduleOnce(after: delay) { [weak self] in
            guard let self else { return }
            // The getter releases the engine lock before the handler reads Focus or calls the engine.
            if let wake = self.onScheduledSnoozeWake {
                wake()
                return
            }
            let effects = self.wakeDueSnoozedCards()
            if !effects.isEmpty {
                self.onScheduledEffects?(effects)
            }
        }
        return earliest
    }
}
