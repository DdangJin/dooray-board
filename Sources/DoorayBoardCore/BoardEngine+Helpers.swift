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

    /// A thread confirmed after its reply was read supplies the title and parent room.
    func applyingConfirmedThreadLocked(_ notification: DoorayNotification, settings: SettingsSnapshot) -> DoorayNotification {
        guard !notification.isTest, let id = notification.channelId,
              let thread = confirmedThreads[ThreadAccountChannelKey(
                  tenantHost: notification.tenantHost, channelId: id, accountGeneration: notification.roomReadAccountGeneration
              )], notification.thread != thread else { return notification }
        var copy = notification
        copy.thread = thread
        return reclassifyNotification(copy, rule: settings.mentionRule)
    }

    func isCurrentRoutingAccount(for item: DoorayNotification) -> Bool {
        isCurrentRoutingAccount(tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration)
    }

    func isCurrentRoutingAccount(tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        if tenantHost == nil && accountGeneration == nil { return true } // Local deliveries.
        if let tenantHost, tenantHost != deepLinkResolver?.apiHost?.lowercased() { return false }
        return readSyncWatcher?.isCurrentRoutingAccount(tenantHost: tenantHost, accountGeneration: accountGeneration)
            ?? (accountGeneration == nil)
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

    /// The same message can arrive again, for example after a reconnect. The first copy stays as it is shown.
    /// A paused arrival being opened keeps its own ID and is not a repeat.
    func isRepeatedDeliveryLocked(_ item: DoorayNotification, settings: SettingsSnapshot) -> Bool {
        guard !item.isTest else { return false }
        func isCopy(_ message: DoorayNotification) -> Bool {
            message.isSameMessage(as: item) || message.representsFoldedDelivery(item)
        }
        func contains(_ card: ChannelCard) -> Bool { card.retainedMessages.contains(where: isCopy) }
        var repeated = false
        if let index = pausedArrivals.firstIndex(where: isCopy) {
            if pausedArrivals[index].id == item.id, !settings.isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar) {
                pausedArrivals.remove(at: index)
                updatePausedCatchUpSnapshotLocked()
            } else {
                repeated = true
            }
        }
        repeated = repeated || _snapshot.cards.contains(where: contains) || bannerNotifications.contains(where: isCopy)
            || _snapshot.snoozedCards.contains { contains($0.card) } || _snapshot.dismissedHistory.contains(where: contains)
            || mutedCardRestoreBuffer.contains { contains($0.card) }
        if !repeated, let recent = _snapshot.recentNotifications.first(where: isCopy) {
            repeated = recent.id != item.id || _snapshot.isBannerStackHidden
                || readRecentIDs.contains(recent.id) || countedHandledMessageIds.contains(recent.id)
        }
        if repeated { logDecisionLocked("app", "filtered", item: item, reason: "repeatedDelivery") }
        return repeated
    }

    func recordRecentNotificationLocked(_ notification: DoorayNotification) {
        if let idx = _snapshot.recentNotifications.firstIndex(where: { $0.isSameMessage(as: notification) }) {
            _snapshot.recentNotifications[idx] = _snapshot.recentNotifications[idx].mergingCopy(
                notification, rule: settingsStore.load().mentionRule
            )
        } else if insertRecentNotificationLocked(notification, beforeEqualDates: true) {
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

        let existingIDs = Set(candidates.map(\.id))
        for raw in fallbackCandidates {
            var item = applyingConfirmedThreadLocked(raw, settings: settings)
            applyKnownRevisionLocked(to: &item)
            item = reclassifyNotification(item, rule: settings.mentionRule)
            if let index = candidates.firstIndex(where: { $0.isSameMessage(as: item) }) {
                candidates[index] = candidates[index].mergingCopy(item, rule: settings.mentionRule)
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
        var replayed = applyingConfirmedThreadLocked(raw, settings: settings)
        applyKnownRevisionLocked(to: &replayed)
        replayed.replayReadStamp = .init(
            sequenceRevision: sequenceReadRevision, clockGeneration: readSyncWatcher?.captureReadClockGeneration(),
            date: clock.now()
        )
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
           let index = mutedCardRestoreBuffer.firstIndex(where: { $0.card.isSameConversation(as: message) }) {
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
            guard let item = card.retainedMessages.first else { continue }
            let requested = target.map { $0.matches(item) } ?? entry.undoRequested
            guard requested, !settings.isChannelMuted(item, at: now) else {
                remaining.append(MutedCardRecovery(card: card, undoRequested: !requested && entry.undoRequested))
                continue
            }
            filterCardForUndoLocked(&card, settings: settings)
            guard !card.retainedMessages.isEmpty else { continue }
            guard let id = admitBoardRecoveryLocked(card, preserving: recovered, to: &effects) else {
                remaining.append(MutedCardRecovery(card: card, undoRequested: true))
                continue
            }
            recovered.insert(id)
            restoredId = id
        }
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
        _snapshot.cards.firstIndex { $0.isSameConversation(as: item) }
    }

    func upsertBoardNotificationLocked(
        _ notification: DoorayNotification,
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
                                   : nil) ?? beforeCard.retainedMessages.firstIndex(where: { $0.isSameMessage(as: incoming) }) {
                var existing = beforeCard.retainedMessages[dupIdx]
                if !incoming.foldedReceipts.isEmpty || (replaying && !existing.foldedReceipts.isEmpty) {
                    existing.mergeFoldedReceipts(from: incoming, limit: maxReceiptsPerCardRow)
                }
                incoming = existing.mergingCopy(incoming, rule: rule)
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

    private func isCoalescableBotRepeat(existing: DoorayNotification, incoming: DoorayNotification) -> Bool {
        existing.isTest == incoming.isTest
            && existing.priority == .bot && incoming.priority == .bot
            && abs(incoming.deliveredDate.timeIntervalSince(existing.deliveredDate)) <= 300
            && existing.sender == incoming.sender && existing.cleanBody == incoming.cleanBody
            && existing.attachment == incoming.attachment
            && existing.mediaKind == nil && incoming.mediaKind == nil
            && existing.revision == nil && incoming.revision == nil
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
        let existingGroup = groups.first { $0[0].isSameConversation(as: notification) }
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

    /// Groups deliveries by conversation, in arrival order.
    package static func groupBanners(_ notifications: [DoorayNotification]) -> [[DoorayNotification]] {
        var groups: [[DoorayNotification]] = []
        for item in notifications {
            if let idx = groups.firstIndex(where: { $0[0].isSameConversation(as: item) }) {
                groups[idx].append(item)
            } else {
                groups.append([item])
            }
        }
        return groups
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
        while let idx = _snapshot.snoozedCards.firstIndex(where: { $0.card.isSameConversation(as: item) }) {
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
        for msg in source.retainedMessages {
            let existingIdx = target.retainedMessages.firstIndex { $0.sharesFoldedDelivery(with: msg) }
                ?? target.retainedMessages.firstIndex { $0.isSameMessage(as: msg) }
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
                    target.retainedMessages[destination] = existing.mergingCopy(msg, rule: rule)
                } else {
                    target.retainedMessages[existingIdx] = existing.mergingCopy(msg, rule: rule)
                }
            } else {
                target.retainedMessages.append(msg)
            }
        }
        sortAndCapMessagesLocked(in: &target)
        if updateTitleFromLatest, let newestTitle = target.retainedMessages.first?.title {
            target.title = newestTitle
        }
        target.summaryText = nil
        target.summaryActionTag = nil
        target.isSummarizing = false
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
        settings: SettingsSnapshot, replayRowsByCard: [UUID: Set<UUID>] = [:],
        to effects: inout [BoardEffect]
    ) -> Set<UUID> {
        guard !bannerNotifications.isEmpty else { return [] }
        let matchedOnly = _snapshot.cards.count >= maxBoardCards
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
        !item.isTest && !item.isVerifiedDirectMessage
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
        updatedBannerNotifications: inout [DoorayNotification],
        boardDirty: inout Bool,
        effects: inout [BoardEffect]
    ) {
        // Replaying a historical receipt must neither match nor refresh broadcast evidence.
        guard origin != .replay, !item.isTest,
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
                    observedAt: now,
                    notificationId: item.id
                )
            )
        }
    }

    private func downgradeBroadcastNotificationsLocked(
        matchingIds: Set<UUID>,
        body: String,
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
                updatedBannerNotifications.append(bannerNotifications[bIdx])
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
