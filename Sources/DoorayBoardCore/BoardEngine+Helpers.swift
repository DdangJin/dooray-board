import Foundation

// MARK: - Internal State Helpers

extension BoardEngine {
    var visibleCountLocked: Int {
        _snapshot.displayMode == .dedicatedBoard ? _snapshot.cards.count : bannerGroupsLocked.count
    }

    func isTitleHiddenLocked(_ title: String, in hiddenTitles: Set<String>) -> Bool {
        guard !hiddenTitles.isEmpty else { return false }
        if hiddenTitles.contains(title) { return true }
        return hiddenTitles.contains { ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: title, targetTitle: $0) }
    }

    func isChannelMutedLocked(_ title: String, settings: SettingsSnapshot, now: Date) -> Bool {
        if isTitleHiddenLocked(title, in: settings.hiddenChannelTitles) {
            return true
        }
        guard !settings.mutedUntilByTitle.isEmpty else { return false }
        for (mutedTitle, until) in settings.mutedUntilByTitle where until > now {
            if mutedTitle == title || ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: title, targetTitle: mutedTitle) {
                return true
            }
        }
        return false
    }

    func recordFailedSummaryLocked(_ fingerprint: String) {
        guard !failedSummaryFingerprints.contains(fingerprint) else { return }
        if failedSummaryFingerprints.count >= 100, !failedSummaryFingerprintOrder.isEmpty {
            let oldest = failedSummaryFingerprintOrder.removeFirst()
            failedSummaryFingerprints.remove(oldest)
        }
        failedSummaryFingerprints.insert(fingerprint)
        failedSummaryFingerprintOrder.append(fingerprint)
    }

    func resolveChannelIdIfMissingLocked(_ notification: DoorayNotification, settings: SettingsSnapshot) -> DoorayNotification {
        var copy = notification
        if copy.channelId == nil {
            copy.channelId = lookupChannelIdForTitleLocked(copy.title, settings: settings)
        }
        return copy
    }

    func lookupChannelIdForTitleLocked(_ title: String, settings: SettingsSnapshot) -> String? {
        readSyncWatcher?.lookupChannelId(forTitle: title)
            ?? ChannelTitleMatcher.lookupChannelId(forTitle: title, in: settings.cachedTitleToChannelId)
    }

    func canQueueForMentionPromotionLocked(_ item: DoorayNotification, settings: SettingsSnapshot) -> Bool {
        (!settings.mentionKeywords.isEmpty || settings.includeChannelMention)
            && NotificationClassifier.shouldEnrich(item)
    }

    func enqueuePendingEnrichmentLocked(_ item: DoorayNotification) {
        if pendingFilteredForEnrichment[item.id] != nil {
            pendingFilteredForEnrichment[item.id] = item
            return
        }
        while pendingFilteredForEnrichment.count >= maxPendingFiltered, !pendingFilteredOrder.isEmpty {
            let oldestKey = pendingFilteredOrder.removeFirst()
            pendingFilteredForEnrichment.removeValue(forKey: oldestKey)
        }
        pendingFilteredForEnrichment[item.id] = item
        pendingFilteredOrder.append(item.id)
    }

    func cacheAttachmentLocked(_ attachment: NotificationAttachment, for notificationId: UUID) {
        // Visible cards, recent items and undo history already retain previews.
        guard attachment.previewData == nil else { return }
        if attachmentCache[notificationId] != nil {
            attachmentCache[notificationId] = attachment
            attachmentCacheOrder.removeAll { $0 == notificationId }
            attachmentCacheOrder.append(notificationId)
            return
        }
        while attachmentCache.count >= maxAttachmentCache, !attachmentCacheOrder.isEmpty {
            let oldestId = attachmentCacheOrder.removeFirst()
            attachmentCache.removeValue(forKey: oldestId)
        }
        attachmentCache[notificationId] = attachment
        attachmentCacheOrder.append(notificationId)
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
                if _snapshot.cards[i].summaryText != nil || _snapshot.cards[i].summaryActionTag != nil || _snapshot.cards[i].isSummarizing {
                    _snapshot.cards[i].summaryText = nil
                    _snapshot.cards[i].summaryActionTag = nil
                    _snapshot.cards[i].isSummarizing = false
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
                if !inFlightSummaryFingerprints.contains(fp) && !failedSummaryFingerprints.contains(fp) {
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

    func updateAttachmentInDismissedHistoryLocked(
        notificationId: UUID,
        attachment: NotificationAttachment,
        mentionsUser: Bool
    ) {
        for hIdx in _snapshot.dismissedHistory.indices {
            if let mIdx = _snapshot.dismissedHistory[hIdx].messages.firstIndex(where: { $0.id == notificationId }) {
                _ = attachAndPromoteLocked(
                    &_snapshot.dismissedHistory[hIdx].messages[mIdx],
                    attachment: attachment,
                    mentionsUser: mentionsUser
                )
            }
        }
        for rIdx in _snapshot.recentNotifications.indices where _snapshot.recentNotifications[rIdx].id == notificationId {
            _ = attachAndPromoteLocked(
                &_snapshot.recentNotifications[rIdx],
                attachment: attachment,
                mentionsUser: mentionsUser
            )
        }
    }

    private func isMediaEquivalentBody(_ lhs: String, _ rhs: String) -> Bool {
        if let kind = MediaKind(body: lhs), kind == MediaKind(body: rhs) { return true }
        func isFile(_ text: String) -> Bool {
            text.hasPrefix("[파일]") || text.contains("파일을 보냈습니다")
        }
        return isFile(lhs) && isFile(rhs)
    }

    private func isThreadDualSourcePair(_ lhs: DoorayNotification, _ rhs: DoorayNotification) -> Bool {
        guard (lhs.recId == 0) != (rhs.recId == 0) else { return false }
        guard abs(lhs.deliveredDate.timeIntervalSince(rhs.deliveredDate)) <= 5.0 else { return false }
        if let sA = lhs.sender?.trimmingCharacters(in: .whitespacesAndNewlines), !sA.isEmpty,
           let sB = rhs.sender?.trimmingCharacters(in: .whitespacesAndNewlines), !sB.isEmpty,
           sA != sB {
            return false
        }
        let bA = lhs.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let bB = rhs.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
        return bA == bB || isMediaEquivalentBody(bA, bB)
    }

    private func isDuplicateRecentNotificationLocked(
        _ candidate: DoorayNotification,
        existing: DoorayNotification
    ) -> Bool {
        if existing.id == candidate.id { return true }
        if candidate.recId > 0 && existing.recId == candidate.recId { return true }
        let sameChannel: Bool = {
            if let chA = candidate.channelId, !chA.isEmpty,
               let chB = existing.channelId, !chB.isEmpty {
                return chA == chB
            }
            return ChannelTitleMatcher.titlesMatch(candidate.title, existing.title)
        }()
        guard sameChannel else { return false }
        if isThreadDualSourcePair(candidate, existing) {
            return true
        }
        if let chA = candidate.channelId, !chA.isEmpty, chA == existing.channelId,
           abs(candidate.deliveredDate.timeIntervalSince(existing.deliveredDate)) <= 5.0,
           candidate.cleanBody == existing.cleanBody {
            return true
        }
        return false
    }

    func recordRecentNotificationLocked(_ notification: DoorayNotification, insertAtFront: Bool) {
        var copy = notification
        if copy.attachment == nil, let cachedAtt = attachmentCache[copy.id] {
            copy.attachment = cachedAtt
        }
        if let idx = _snapshot.recentNotifications.firstIndex(where: { existing in
            isDuplicateRecentNotificationLocked(copy, existing: existing)
        }) {
            let existing = _snapshot.recentNotifications[idx]
            let mergedRecId = max(copy.recId, existing.recId)
            let mergedAtt = copy.attachment ?? existing.attachment
            let mergedChId = copy.channelId ?? existing.channelId
            let mergedSender = copy.sender ?? existing.sender
            copy = DoorayNotification(
                id: copy.id,
                recId: mergedRecId,
                title: copy.title,
                subtitle: copy.subtitle ?? existing.subtitle,
                body: copy.body,
                sender: mergedSender,
                cleanBody: copy.cleanBody.count >= existing.cleanBody.count ? copy.cleanBody : existing.cleanBody,
                priority: min(copy.priority, existing.priority),
                deliveredDate: max(copy.deliveredDate, existing.deliveredDate),
                isTest: copy.isTest && existing.isTest,
                channelId: mergedChId,
                attachment: mergedAtt,
                repeatCount: max(copy.repeatCount, existing.repeatCount)
            )
            if insertAtFront {
                _snapshot.recentNotifications.remove(at: idx)
                _snapshot.recentNotifications.insert(copy, at: 0)
                bannerReplayCursor = 0
            } else {
                _snapshot.recentNotifications[idx] = copy
            }
        } else if insertAtFront {
            _snapshot.recentNotifications.insert(copy, at: 0)
            bannerReplayCursor = 0
        } else {
            _snapshot.recentNotifications.append(copy)
        }
        if _snapshot.recentNotifications.count > maxRecentNotifications {
            _snapshot.recentNotifications = Array(_snapshot.recentNotifications.prefix(maxRecentNotifications))
        }
    }

    func mergedRecentCandidatesLocked(
        fallbackCandidates: [DoorayNotification],
        settings: SettingsSnapshot
    ) -> [DoorayNotification] {
        let now = clock.now()
        // Filter existing snapshot entries when muted room or muted keywords changed in Settings
        _snapshot.recentNotifications.removeAll { item in
            if isChannelMutedLocked(item.title, settings: settings, now: now) { return true }
            let isVIP = settings.isVIPChannel(title: item.title)
            if isNotificationMutedByKeywordLocked(item, settings: settings, isVIP: isVIP) { return true }
            return false
        }
        guard !fallbackCandidates.isEmpty else {
            return _snapshot.recentNotifications
        }

        for raw in fallbackCandidates {
            var item = resolveChannelIdIfMissingLocked(raw, settings: settings)
            if let dupIdx = _snapshot.recentNotifications.firstIndex(where: { isDuplicateRecentNotificationLocked(item, existing: $0) }) {
                let existing = _snapshot.recentNotifications[dupIdx]
                if existing.recId == 0 && item.recId > 0 {
                    _snapshot.recentNotifications[dupIdx] = DoorayNotification(
                        id: existing.id,
                        recId: item.recId,
                        title: existing.title,
                        subtitle: existing.subtitle ?? item.subtitle,
                        body: existing.body,
                        sender: existing.sender ?? item.sender,
                        cleanBody: existing.cleanBody.isEmpty ? item.cleanBody : existing.cleanBody,
                        priority: min(existing.priority, item.priority),
                        deliveredDate: max(existing.deliveredDate, item.deliveredDate),
                        isTest: existing.isTest && item.isTest,
                        channelId: existing.channelId ?? item.channelId,
                        attachment: existing.attachment ?? item.attachment,
                        repeatCount: max(existing.repeatCount, item.repeatCount)
                    )
                }
                continue
            }
            let isFull = _snapshot.recentNotifications.count >= maxRecentNotifications
            if isFull,
               let oldestDate = _snapshot.recentNotifications.last?.deliveredDate,
               item.deliveredDate <= oldestDate {
                continue
            }

            item = applyLearnedNonDMClassificationLocked(item)
            if item.attachment == nil, let cachedAtt = attachmentCache[item.id] {
                item.attachment = cachedAtt
            }
            item = reclassifyNotification(item, rule: settings.mentionRule)
            if isChannelMutedLocked(item.title, settings: settings, now: now) { continue }
            let isVIP = settings.isVIPChannel(title: item.title)
            if isNotificationMutedByKeywordLocked(item, settings: settings, isVIP: isVIP) { continue }
            if !isVIP && !settings.filterMode.allows(item.priority) { continue }

            if let insertIdx = _snapshot.recentNotifications.firstIndex(where: { item.deliveredDate > $0.deliveredDate }) {
                _snapshot.recentNotifications.insert(item, at: insertIdx)
            } else {
                _snapshot.recentNotifications.append(item)
            }
            if _snapshot.recentNotifications.count > maxRecentNotifications {
                _snapshot.recentNotifications = Array(_snapshot.recentNotifications.prefix(maxRecentNotifications))
            }
        }
        return _snapshot.recentNotifications
    }

    func isRecentNotificationVisibleLocked(_ item: DoorayNotification, displayMode: DisplayMode) -> Bool {
        if displayMode == .dedicatedBoard {
            return _snapshot.isNotificationVisible(item)
        }
        return bannerNotifications.contains { banner in
            banner.id == item.id || (item.recId > 0 && banner.recId == item.recId)
        }
    }

    func prepareForReplayLocked(_ raw: DoorayNotification, settings: SettingsSnapshot) -> DoorayNotification {
        var replayed = resolveChannelIdIfMissingLocked(raw, settings: settings)
        if replayed.attachment == nil {
            replayed.attachment = attachmentCache[replayed.id]
        }
        replayed = reclassifyNotification(replayed, rule: settings.mentionRule)
        return replayed
    }

    func grantReplayGraceLocked(for notifications: [DoorayNotification]) {
        let now = clock.now()
        for item in notifications {
            if let idx = findCardIndexLocked(channelId: item.channelId, title: item.title) {
                autoExpireGraceByCardId[_snapshot.cards[idx].id] = now
            }
        }
    }

    func recordRecentTitleLocked(_ title: String) {
        _recentTitles.removeAll { $0 == title }
        _recentTitles.insert(title, at: 0)
        if _recentTitles.count > maxRecentTitles {
            _recentTitles = Array(_recentTitles.prefix(maxRecentTitles))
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
        let now = clock.now()
        _ = rolloverDailyCountIfNeededLocked(now: now)

        var added = 0
        var addedHighPriority = 0
        for msg in messages where !msg.isTest {
            if countedHandledMessageIds.insert(msg.id).inserted {
                countedHandledMessageOrder.append(msg.id)
                added += 1
                if msg.priority.isHighPriority {
                    addedHighPriority += 1
                }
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
            $0.priority.isHighPriority || settings.isVIPChannel(title: $0.title)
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

    func isNotificationMutedByKeywordLocked(
        _ item: DoorayNotification,
        settings: SettingsSnapshot,
        isVIP: Bool
    ) -> Bool {
        guard !item.isTest, !isVIP, item.priority != .mention else { return false }
        guard !settings.mutedKeywords.isEmpty else { return false }
        let combined = [
            item.cleanBody,
            item.attachment?.title ?? "",
            item.attachment?.text ?? "",
            item.attachment?.extraSearchableText ?? "",
        ].joined(separator: "\n")
        return settings.matchesMutedKeyword(text: combined)
    }

    func recordMutedCardForUndoLocked(_ card: ChannelCard) {
        mutedCardRestoreBuffer.removeAll { ChannelTitleMatcher.titlesMatch($0.title, card.title) }
        mutedCardRestoreBuffer.insert(card, at: 0)
        if mutedCardRestoreBuffer.count > 10 {
            mutedCardRestoreBuffer = Array(mutedCardRestoreBuffer.prefix(10))
        }
    }

    func restoreMutedCardsFromBufferLocked(matchingTitle title: String, to effects: inout [BoardEffect]) -> Bool {
        let matching = mutedCardRestoreBuffer.filter {
            ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: $0.title, targetTitle: title)
        }
        guard !matching.isEmpty else { return false }
        mutedCardRestoreBuffer.removeAll {
            ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: $0.title, targetTitle: title)
        }
        var restoredId: UUID?
        for card in matching.reversed() {
            restoredId = mergeRestoredOrWokenCardLocked(card, to: &effects)
        }
        sortAndCapCardsLocked(effects: &effects)
        _snapshot.highlightedCardId = restoredId
        _snapshot.pulseHighPriority = false
        let settings = settingsStore.load()
        if settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        return true
    }

    func cancelInFlightSummaryIfNeededLocked(for card: ChannelCard, to effects: inout [BoardEffect]) {
        let fp = CardSummaryPolicy.fingerprint(for: card)
        let wasInFlight = inFlightSummaryFingerprints.remove(fp) != nil
        if wasInFlight || card.isSummarizing {
            effects.append(.cancelCardSummary(cardId: card.id))
        }
    }

    func archiveDismissedLocked(_ card: ChannelCard) {
        guard !card.messages.isEmpty else { return }
        var copy = card
        copy.isPinned = false
        _snapshot.dismissedHistory.removeAll { $0.id == copy.id }
        _snapshot.dismissedHistory.insert(copy, at: 0)
        if _snapshot.dismissedHistory.count > maxDismissedHistory {
            _snapshot.dismissedHistory = Array(_snapshot.dismissedHistory.prefix(maxDismissedHistory))
        }
    }

    func findCardIndexLocked(channelId: String?, title: String) -> Int? {
        if let chId = channelId, !chId.isEmpty {
            if let idx = _snapshot.cards.firstIndex(where: { $0.channelId == chId }) {
                return idx
            }
        }
        return _snapshot.cards.firstIndex(where: {
            ChannelTitleMatcher.titlesMatch($0.title, title)
                && ($0.channelId == nil || $0.channelId?.isEmpty == true
                    || channelId == nil || channelId?.isEmpty == true
                    || $0.channelId == channelId)
        })
    }

    func upsertBoardNotificationLocked(
        _ notification: DoorayNotification,
        rule: MentionRule,
        isVIP: Bool = false,
        effects: inout [BoardEffect]
    ) -> (cardId: UUID, messageCount: Int, wasCoalesced: Bool) {
        if let existingIdx = findCardIndexLocked(channelId: notification.channelId, title: notification.title) {
            let beforeCard = _snapshot.cards[existingIdx]
            let beforeFP = CardSummaryPolicy.fingerprint(for: beforeCard)
            var incoming = notification
            var didCoalesce = false
            if let dupIdx = _snapshot.cards[existingIdx].messages.firstIndex(where: {
                $0.id == incoming.id
                    || (incoming.recId > 0 && $0.recId == incoming.recId)
                    || isThreadDualSourcePair($0, incoming)
            }) {
                let prev = _snapshot.cards[existingIdx].messages[dupIdx]
                let mergedRecId = max(incoming.recId, prev.recId)
                let mergedAtt = incoming.attachment ?? prev.attachment
                let mergedChId = incoming.channelId ?? prev.channelId
                let mergedSender = incoming.sender ?? prev.sender
                var mergedPrio = min(incoming.priority, prev.priority)
                if mergedPrio != .mention, let att = mergedAtt {
                    let combined = [att.title ?? "", att.text ?? "", att.extraSearchableText ?? ""].joined(separator: "\n")
                    if NotificationClassifier.containsMentionKeyword(in: combined, rule: rule) {
                        mergedPrio = .mention
                    }
                }
                incoming = DoorayNotification(
                    id: incoming.id,
                    recId: mergedRecId,
                    title: incoming.title,
                    subtitle: incoming.subtitle ?? prev.subtitle,
                    body: incoming.body.count >= prev.body.count ? incoming.body : prev.body,
                    sender: mergedSender,
                    cleanBody: incoming.cleanBody.count >= prev.cleanBody.count ? incoming.cleanBody : prev.cleanBody,
                    priority: mergedPrio,
                    deliveredDate: max(incoming.deliveredDate, prev.deliveredDate),
                    isTest: incoming.isTest && prev.isTest,
                    channelId: mergedChId,
                    attachment: mergedAtt,
                    repeatCount: max(incoming.repeatCount, prev.repeatCount)
                )
                _snapshot.cards[existingIdx].messages[dupIdx] = incoming
            } else if incoming.priority == .bot,
                      let burstIdx = _snapshot.cards[existingIdx].messages.firstIndex(where: { existing in
                          isCoalescableBotRepeat(existing: existing, incoming: incoming)
                      }) {
                // Alert-storm calming: fold repeated identical bot alerts within 300s
                didCoalesce = true
                var folded = _snapshot.cards[existingIdx].messages[burstIdx]
                let latestDate = max(folded.deliveredDate, incoming.deliveredDate)
                let newRepeatCount = folded.repeatCount + max(1, incoming.repeatCount)
                folded = DoorayNotification(
                    id: folded.id,
                    recId: max(folded.recId, incoming.recId),
                    title: incoming.title,
                    subtitle: incoming.subtitle ?? folded.subtitle,
                    body: incoming.body,
                    sender: folded.sender ?? incoming.sender,
                    cleanBody: folded.cleanBody,
                    priority: folded.priority,
                    deliveredDate: latestDate,
                    isTest: folded.isTest && incoming.isTest,
                    channelId: folded.channelId ?? incoming.channelId,
                    attachment: folded.attachment ?? incoming.attachment,
                    repeatCount: newRepeatCount
                )
                _snapshot.cards[existingIdx].messages[burstIdx] = folded
            } else {
                _snapshot.cards[existingIdx].messages.append(incoming)
            }
            _snapshot.cards[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
            if _snapshot.cards[existingIdx].messages.count > maxMessagesPerCard {
                let overflow = _snapshot.cards[existingIdx].messages.count - maxMessagesPerCard
                _snapshot.cards[existingIdx].overflowMessageCount += overflow
                _snapshot.cards[existingIdx].messages = Array(_snapshot.cards[existingIdx].messages.prefix(maxMessagesPerCard))
            }
            if _snapshot.cards[existingIdx].messages.first?.id == incoming.id {
                _snapshot.cards[existingIdx].title = incoming.title
            }
            if _snapshot.cards[existingIdx].channelId == nil, let chId = incoming.channelId {
                _snapshot.cards[existingIdx].channelId = chId
                for j in _snapshot.cards[existingIdx].messages.indices where _snapshot.cards[existingIdx].messages[j].channelId == nil {
                    _snapshot.cards[existingIdx].messages[j].channelId = chId
                }
            }
            _snapshot.cards[existingIdx].isVIP = isVIP
            let afterFP = CardSummaryPolicy.fingerprint(for: _snapshot.cards[existingIdx])
            if afterFP != beforeFP {
                cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects)
                _snapshot.cards[existingIdx].isSummarizing = false
            }
            return (_snapshot.cards[existingIdx].id, _snapshot.cards[existingIdx].messages.count, didCoalesce)
        } else {
            let newCard = ChannelCard(
                channelId: notification.channelId,
                title: notification.title,
                messages: [notification],
                isPinned: false,
                isVIP: isVIP
            )
            _snapshot.cards.insert(newCard, at: 0)
            return (newCard.id, 1, false)
        }
    }

    private func isCoalescableBotRepeat(existing: DoorayNotification, incoming: DoorayNotification) -> Bool {
        guard existing.priority == .bot,
              incoming.priority == .bot,
              abs(incoming.deliveredDate.timeIntervalSince(existing.deliveredDate)) <= 300.0,
              (existing.sender ?? "") == (incoming.sender ?? ""),
              existing.cleanBody == incoming.cleanBody,
              (existing.attachment?.title ?? "") == (incoming.attachment?.title ?? ""),
              (existing.attachment?.text ?? "") == (incoming.attachment?.text ?? "") else {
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

    func upsertBannerLocked(_ notification: DoorayNotification) {
        if let idx = bannerNotifications.firstIndex(where: { $0.id == notification.id }) {
            bannerNotifications[idx] = notification
            return
        }
        var groups = bannerGroupsLocked
        // Same key as `bannerGroupsLocked` (the group's first notification), so a joining notification never
        // opens an extra group that skipped the eviction below.
        if groups.contains(where: { $0[0].isSameBannerConversation(as: notification) }) {
            bannerNotifications.append(notification)
            return
        }
        while groups.count >= maxVisibleBanners {
            // Evict the oldest lowest-priority conversation (bot -> group -> dm -> mention) before dropping active P1 banners
            var victimIdx = 0
            for idx in groups.indices where Self.bannerGroupPriority(groups[idx]) > Self.bannerGroupPriority(groups[victimIdx]) {
                victimIdx = idx
            }
            _ = removeBannerGroupLocked(containing: groups[victimIdx][0].id)
            groups.remove(at: victimIdx)
        }
        bannerNotifications.append(notification)
    }

    /// One entry per visible banner (notifications of one conversation share a banner), each in arrival order,
    /// ordered by the conversation's first arrival.
    var bannerGroupsLocked: [[DoorayNotification]] {
        var groups: [[DoorayNotification]] = []
        for item in bannerNotifications {
            if let idx = groups.firstIndex(where: { $0[0].isSameBannerConversation(as: item) }) {
                groups[idx].append(item)
            } else {
                groups.append([item])
            }
        }
        return groups
    }

    static func bannerGroupPriority(_ group: [DoorayNotification]) -> PriorityTier {
        group.map(\.priority).min() ?? .bot
    }

    /// Removes every banner notification coalesced with `id` (the conversation's whole banner), in arrival order.
    func removeBannerGroupLocked(containing id: UUID) -> [DoorayNotification] {
        guard let group = bannerGroupsLocked.first(where: { $0.contains { $0.id == id } }) else { return [] }
        let groupIds = Set(group.map(\.id))
        bannerNotifications.removeAll { groupIds.contains($0.id) }
        return group
    }

    func wakeMatchingSnoozedCardIfNeededLocked(channelId: String?, title: String, mergeIntoBoard: Bool = true, to effects: inout [BoardEffect]) -> Bool {
        var wokeAny = false
        while let idx = _snapshot.snoozedCards.firstIndex(where: { entry in
            if let chId = channelId, !chId.isEmpty,
               let entryChId = entry.card.channelId, !entryChId.isEmpty {
                return entryChId == chId
            }
            return (entry.card.channelId == nil || entry.card.channelId?.isEmpty == true
                    || channelId == nil || channelId?.isEmpty == true)
                && ChannelTitleMatcher.titlesMatch(entry.card.title, title)
        }) {
            let entry = _snapshot.snoozedCards.remove(at: idx)
            if mergeIntoBoard {
                _ = mergeRestoredOrWokenCardLocked(entry.card, to: &effects)
            }
            wokeAny = true
            logger?.log("[board] auto-woke snoozed room '\(entry.card.title)' on new message")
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
        for var msg in source.messages {
            if let existingIdx = target.messages.firstIndex(where: {
                $0.id == msg.id || (msg.recId > 0 && $0.recId == msg.recId)
            }) {
                if target.messages[existingIdx].attachment == nil, let att = msg.attachment {
                    target.messages[existingIdx].attachment = att
                }
                if target.messages[existingIdx].channelId == nil, let chId = msg.channelId, !chId.isEmpty {
                    target.messages[existingIdx].channelId = chId
                }
                if target.messages[existingIdx].priority != .mention && msg.priority == .mention {
                    target.messages[existingIdx].priority = .mention
                }
                target.messages[existingIdx].repeatCount = max(target.messages[existingIdx].repeatCount, msg.repeatCount)
            } else {
                if msg.channelId == nil, let chId = target.channelId, !chId.isEmpty {
                    msg.channelId = chId
                }
                target.messages.append(msg)
            }
        }
        target.messages.sort { $0.deliveredDate > $1.deliveredDate }
        target.overflowMessageCount += source.overflowMessageCount
        if target.messages.count > maxMessagesPerCard {
            let overflow = target.messages.count - maxMessagesPerCard
            target.overflowMessageCount += overflow
            target.messages = Array(target.messages.prefix(maxMessagesPerCard))
        }
        if (target.channelId == nil || target.channelId?.isEmpty == true), let chId = source.channelId, !chId.isEmpty {
            target.channelId = chId
            for j in target.messages.indices where target.messages[j].channelId == nil {
                target.messages[j].channelId = chId
            }
        }
        if updateTitleFromLatest, let newestTitle = target.messages.first?.title {
            target.title = newestTitle
        }
        target.summaryText = nil
        target.summaryActionTag = nil
        target.isSummarizing = false
    }

    func attachAndPromoteLocked(
        _ notification: inout DoorayNotification,
        attachment: NotificationAttachment,
        mentionsUser: Bool
    ) -> Bool {
        notification.attachment = attachment
        if notification.priority != .mention && mentionsUser {
            notification.priority = .mention
            return true
        }
        if notification.priority == .dm,
           notification.sender == nil,
           NotificationClassifier.isStandaloneWebhookBroadcastCandidate(notification.cleanBody) {
            notification.priority = .bot
            recordChannelTypeObservationLocked(notification)
        }
        return false
    }

    func appendHighPrioritySoundIfNeededLocked(
        isTest: Bool,
        settings: SettingsSnapshot,
        now: Date,
        to effects: inout [BoardEffect]
    ) {
        guard !isTest,
              settings.playSoundOnHighPriority,
              now.timeIntervalSince(lastSoundDate) >= 2.0 else {
            return
        }
        lastSoundDate = now
        effects.append(.playHighPrioritySound)
    }

    func mergeRestoredOrWokenCardLocked(_ card: ChannelCard, to effects: inout [BoardEffect]) -> UUID {
        let now = clock.now()
        var syncedCard = card
        syncedCard.isVIP = settingsStore.load().isVIPChannel(title: card.title)
        let resultId: UUID
        if let existingIdx = findCardIndexLocked(channelId: card.channelId, title: card.title) {
            let before = _snapshot.cards[existingIdx]
            cancelInFlightSummaryIfNeededLocked(for: before, to: &effects)
            cancelInFlightSummaryIfNeededLocked(for: syncedCard, to: &effects)
            mergeCardData(into: &_snapshot.cards[existingIdx], from: syncedCard, updateTitleFromLatest: false)
            _snapshot.cards[existingIdx].isVIP = syncedCard.isVIP
            resultId = _snapshot.cards[existingIdx].id
        } else {
            _snapshot.cards.insert(syncedCard, at: 0)
            resultId = syncedCard.id
        }
        autoExpireGraceByCardId[resultId] = now
        return resultId
    }

    func mergeCardsWithSameChannelIdLocked(to effects: inout [BoardEffect]) {
        var merged: [ChannelCard] = []
        for card in _snapshot.cards {
            if let chId = card.channelId, !chId.isEmpty,
               let existingIdx = merged.firstIndex(where: { $0.channelId == chId }) {
                cancelInFlightSummaryIfNeededLocked(for: merged[existingIdx], to: &effects)
                cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
                mergeCardData(into: &merged[existingIdx], from: card, updateTitleFromLatest: true)
            } else {
                merged.append(card)
            }
        }
        _snapshot.cards = merged
    }

    func sortAndCapCardsLocked(effects: inout [BoardEffect]) {
        // Precompute sort keys to avoid O(M) highestPriority scans inside the comparator.
        var indexed = _snapshot.cards.map { card in
            (
                card: card,
                isPinned: card.isPinned,
                isVIP: card.isVIP,
                priority: card.highestPriority.rawValue,
                latest: card.latestDate ?? .distantPast
            )
        }
        indexed.sort { a, b in
            if a.isPinned != b.isPinned { return a.isPinned }
            if a.priority != b.priority { return a.priority < b.priority }
            if a.isVIP != b.isVIP { return a.isVIP }
            return a.latest > b.latest
        }
        if indexed.count > maxBoardCards {
            for evicted in indexed.dropFirst(maxBoardCards) {
                cancelInFlightSummaryIfNeededLocked(for: evicted.card, to: &effects)
            }
            _snapshot.cards = indexed.prefix(maxBoardCards).map(\.card)
            let liveIds = Set(_snapshot.cards.map(\.id))
            autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveIds.contains($0.key) }
        } else {
            _snapshot.cards = indexed.map(\.card)
        }
    }

    func sortAndCapCardsLocked() {
        var ignored: [BoardEffect] = []
        sortAndCapCardsLocked(effects: &ignored)
    }

    func reclassifyNotification(_ msg: DoorayNotification, rule: MentionRule) -> DoorayNotification {
        var updated = msg
        var prio = NotificationClassifier.classify(
            title: updated.title,
            rawBody: updated.cleanBody,
            parsedSender: updated.sender,
            rule: rule
        )
        if let att = updated.attachment, prio != .mention {
            let combined = [att.title ?? "", att.text ?? "", att.extraSearchableText ?? ""].joined(separator: "\n")
            if NotificationClassifier.containsMentionKeyword(in: combined, rule: rule) {
                prio = .mention
            } else if prio == .dm,
                      updated.sender == nil,
                      NotificationClassifier.isStandaloneWebhookBroadcastCandidate(updated.cleanBody) {
                prio = .bot
            }
        }
        updated.priority = prio
        return applyLearnedNonDMClassificationLocked(updated)
    }

    func markKnownNonDMLocked(channelId: String?, title: String) {
        let normTitle = ChannelTitleMatcher.normalize(title)
        let chId = (channelId?.isEmpty == false) ? channelId : nil
        if let chId, !knownNonDMChannelIds.contains(chId) {
            if knownNonDMChannelIds.count >= 500 {
                let trimCount = min(100, knownNonDMChannelIdOrder.count)
                for oldId in knownNonDMChannelIdOrder.prefix(trimCount) {
                    knownNonDMChannelIds.remove(oldId)
                }
                knownNonDMChannelIdOrder.removeFirst(trimCount)
            }
            knownNonDMChannelIds.insert(chId)
            knownNonDMChannelIdOrder.append(chId)
        }
        if !normTitle.isEmpty, !knownNonDMChannelTitles.contains(normTitle) {
            if knownNonDMChannelTitles.count >= 500 {
                let trimCount = min(100, knownNonDMChannelTitleOrder.count)
                for oldTitle in knownNonDMChannelTitleOrder.prefix(trimCount) {
                    knownNonDMChannelTitles.remove(oldTitle)
                }
                knownNonDMChannelTitleOrder.removeFirst(trimCount)
            }
            knownNonDMChannelTitles.insert(normTitle)
            knownNonDMChannelTitleOrder.append(normTitle)
        }
    }

    func recordChannelTypeObservationLocked(_ item: DoorayNotification) {
        guard !item.isTest else { return }
        let normTitle = ChannelTitleMatcher.normalize(item.title)
        let chId = (item.channelId?.isEmpty == false) ? item.channelId : nil

        if item.priority == .bot || NotificationClassifier.isGroupSystemMessage(item.cleanBody) {
            markKnownNonDMLocked(channelId: chId, title: item.title)
            return
        }

        if let sender = item.sender?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty {
            let alreadyKnownById = chId.map { knownNonDMChannelIds.contains($0) } ?? false
            let alreadyKnownByTitle = !normTitle.isEmpty && knownNonDMChannelTitles.contains(normTitle)
            if alreadyKnownById || alreadyKnownByTitle {
                return
            }
            let key = chId.map { "id:\($0)" } ?? "title:\(normTitle)"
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
                markKnownNonDMLocked(channelId: chId, title: item.title)
                observedSendersByChannelKey.removeValue(forKey: key)
                observedSendersChannelKeyOrder.removeAll { $0 == key }
            }
        }
    }

    func detectAndLearnBroadcastBotLocked(
        _ item: inout DoorayNotification,
        now: Date,
        enrichmentRequests: inout [(DoorayNotification, String)],
        updatedBannerNotifications: inout [DoorayNotification],
        boardDirty: inout Bool,
        effects: inout [BoardEffect]
    ) {
        guard !item.isTest,
              item.sender == nil,
              NotificationClassifier.isStandaloneWebhookBroadcastCandidate(item.cleanBody) else {
            return
        }
        let body = item.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let normTitle = ChannelTitleMatcher.normalize(item.title)
        let chId = (item.channelId?.isEmpty == false) ? item.channelId : nil
        let channelKey = chId.map { "id:\($0)" } ?? "title:\(normTitle)"

        recentStandaloneBodies.removeAll { now.timeIntervalSince($0.date) > 300.0 }

        let matchingPrior = recentStandaloneBodies.filter { obs in
            obs.body == body && obs.channelKey != channelKey
        }
        if !matchingPrior.isEmpty {
            if item.priority == .dm || item.priority == .group {
                item.priority = .bot
            }
            markKnownNonDMLocked(channelId: chId, title: item.title)

            let priorIds = Set(matchingPrior.map(\.notificationId))
            for obs in matchingPrior {
                markKnownNonDMLocked(channelId: obs.channelId, title: obs.title)
            }
            downgradeBroadcastNotificationsLocked(
                matchingIds: priorIds,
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
                    channelId: chId,
                    title: item.title,
                    date: now,
                    notificationId: item.id
                )
            )
        }
    }

    private func downgradeBroadcastNotificationsLocked(
        matchingIds: Set<UUID>,
        enrichmentRequests: inout [(DoorayNotification, String)],
        updatedBannerNotifications: inout [DoorayNotification],
        boardDirty: inout Bool,
        effects: inout [BoardEffect]
    ) {
        for cIdx in _snapshot.cards.indices {
            let beforeCard = _snapshot.cards[cIdx]
            var cardChanged = false
            for mIdx in _snapshot.cards[cIdx].messages.indices
            where matchingIds.contains(_snapshot.cards[cIdx].messages[mIdx].id) {
                let prio = _snapshot.cards[cIdx].messages[mIdx].priority
                if prio == .dm || prio == .group {
                    _snapshot.cards[cIdx].messages[mIdx].priority = .bot
                    cardChanged = true
                    let upgradedMsg = _snapshot.cards[cIdx].messages[mIdx]
                    if upgradedMsg.attachment == nil,
                       let resolvedChId = upgradedMsg.channelId ?? _snapshot.cards[cIdx].channelId,
                       DeepLinkValidator.isStrictAsciiDigits(resolvedChId),
                       !enrichmentRequests.contains(where: { $0.0.id == upgradedMsg.id }) {
                        enrichmentRequests.append((upgradedMsg, resolvedChId))
                    }
                }
            }
            if cardChanged {
                cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects)
                _snapshot.cards[cIdx].summaryText = nil
                _snapshot.cards[cIdx].summaryActionTag = nil
                _snapshot.cards[cIdx].isSummarizing = false
                boardDirty = true
            }
        }

        for bIdx in bannerNotifications.indices
        where matchingIds.contains(bannerNotifications[bIdx].id) {
            let prio = bannerNotifications[bIdx].priority
            if prio == .dm || prio == .group {
                bannerNotifications[bIdx].priority = .bot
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
            for mIdx in _snapshot.snoozedCards[sIdx].card.messages.indices
            where matchingIds.contains(_snapshot.snoozedCards[sIdx].card.messages[mIdx].id) {
                let prio = _snapshot.snoozedCards[sIdx].card.messages[mIdx].priority
                if prio == .dm || prio == .group {
                    _snapshot.snoozedCards[sIdx].card.messages[mIdx].priority = .bot
                }
            }
        }

        for rIdx in _snapshot.recentNotifications.indices
        where matchingIds.contains(_snapshot.recentNotifications[rIdx].id) {
            let prio = _snapshot.recentNotifications[rIdx].priority
            if prio == .dm || prio == .group {
                _snapshot.recentNotifications[rIdx].priority = .bot
            }
        }

        for (id, var pending) in pendingFilteredForEnrichment where matchingIds.contains(id) {
            if pending.priority == .dm || pending.priority == .group {
                pending.priority = .bot
                pendingFilteredForEnrichment[id] = pending
            }
        }
    }

    func applyLearnedNonDMClassificationLocked(_ item: DoorayNotification) -> DoorayNotification {
        guard !item.isTest, item.priority == .dm else { return item }
        let normTitle = ChannelTitleMatcher.normalize(item.title)
        let isKnownById = item.channelId.map { !$0.isEmpty && knownNonDMChannelIds.contains($0) } ?? false
        let isKnownByTitle = !normTitle.isEmpty && knownNonDMChannelTitles.contains(normTitle)
        guard isKnownById || isKnownByTitle else { return item }
        var copy = item
        copy.priority = .group
        return copy
    }

    func rescheduleSnoozeWakeLocked() -> Date? {
        snoozeWakeToken?.cancel()
        snoozeWakeToken = nil
        guard let earliest = _snapshot.snoozedCards.map(\.wakeAt).min() else {
            return nil
        }
        let delay = max(0.5, earliest.timeIntervalSince(clock.now()))
        snoozeWakeToken = scheduler.scheduleOnce(after: delay) { [weak self] in
            guard let self else { return }
            let effects = self.wakeDueSnoozedCards()
            if !effects.isEmpty {
                self.onScheduledEffects?(effects)
            }
        }
        return earliest
    }
}
