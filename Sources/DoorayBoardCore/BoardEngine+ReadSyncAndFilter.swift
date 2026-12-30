import Foundation

// MARK: - Read Sync, Filtering, Reclassification & Auto-Expire

extension BoardEngine {
    /// Whether the account had already read this message when it arrived.
    func shouldSuppressReadDeliveryLocked(_ item: DoorayNotification) -> Bool {
        isAlreadyReadLocked(NotificationReadMetadata(item))
    }

    private func isAlreadyReadLocked(_ item: NotificationReadMetadata) -> Bool {
        guard !item.isTest, let seq = item.channelSeq, seq > 0, let channelId = item.channelId else { return false }
        let (host, account) = (item.receipt.tenantHost, item.receipt.roomReadAccountGeneration)
        let cursor = item.isThread
            ? threadReadThrough[ThreadAccountChannelKey(tenantHost: host, channelId: channelId, accountGeneration: account)]
            : roomReadCursorLocked(channelId: channelId, tenantHost: host, accountGeneration: account)
        return cursor.map { seq <= $0.through } ?? false
    }

    /// Whether the card shows a message that no later read may report: one brought back after its read, or a deleted one.
    func hasMessageToRetireOnOpeningLocked(_ card: ChannelCard) -> Bool {
        card.retainedMessages.contains { message in
            var retires = false
            message.forEachReceipt { receipt in
                retires = retires || retiresOnOpeningLocked(NotificationReadMetadata(message, receipt: receipt))
            }
            return retires
        }
    }

    private func retiresOnOpeningLocked(_ item: NotificationReadMetadata) -> Bool {
        item.isDeleted || isAlreadyReadLocked(item)
    }

    /// The server has nothing new to report when a room is opened for messages already read or deleted,
    /// so opening it counts as the read. Messages of the card that are still unread wait for their read position.
    @discardableResult
    public func readCardActivationDidSucceed(cardId: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard let anchor = _snapshot.cards.first(where: { $0.id == cardId })?.conversationAnchor,
              let channelId = anchor.conversationChannelId else { return [] }
        return markReadLocked(reason: "openedAgain") {
            $0.channelId == channelId && $0.receipt.tenantHost == anchor.tenantHost
                && $0.receipt.roomReadAccountGeneration == anchor.roomReadAccountGeneration && retiresOnOpeningLocked($0)
        }
    }

    private func roomReadCursorLocked(
        channelId: String, tenantHost: String?, accountGeneration: UInt64?
    ) -> SequenceReadCursor? {
        guard let scope = roomReadScope, scope.tenantHost == tenantHost,
              scope.accountGeneration == accountGeneration else { return nil }
        return roomReadThrough[channelId]
    }

    package func markSimulatedChannelRead(channelId: String, observation: SimulatedChannelRead?) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let cutoff = observation?.observedAt.addingTimeInterval(AppConstants.readSuppressionWindowSeconds)
        return markReadLocked(reason: "channelRead") { item in
            guard item.channelId == channelId else { return false }
            if item.isTest { return true }
            guard let observation, let cutoff else { return false }
            return item.receipt.tenantHost == observation.tenantHost
                && item.receipt.roomReadAccountGeneration == observation.accountGeneration
                && item.receipt.date <= cutoff
        }
    }

    func containsRetainedDeliveryLocked(where matches: (DoorayNotification) -> Bool) -> Bool {
        _snapshot.cards.contains { $0.retainedMessages.contains(where: matches) }
            || _snapshot.snoozedCards.contains { $0.card.retainedMessages.contains(where: matches) }
            || bannerNotifications.contains(where: matches)
            || mutedCardRestoreBuffer.contains { $0.card.retainedMessages.contains(where: matches) }
            || pausedArrivals.contains(where: matches)
            || _snapshot.recentNotifications.contains(where: matches)
    }

    /// True when a verified first detail can reconcile a retained sequenced delivery.
    public func needsInitialThreadRead(
        channelId: String, through seq: Int64, tenantHost: String?, accountGeneration: UInt64?
    ) -> Bool {
        lock.withLock {
            let key = ThreadAccountChannelKey(tenantHost: tenantHost, channelId: channelId, accountGeneration: accountGeneration)
            guard seq > (threadReadThrough[key]?.through ?? 0) else { return false }
            return containsRetainedDeliveryLocked { message in
                !message.isTest && message.channelSeq.map { $0 <= seq } == true && message.conversationChannelId == channelId
                    && message.tenantHost == tenantHost && message.roomReadAccountGeneration == accountGeneration
            }
        }
    }

    @discardableResult
    public func markThreadRead(
        channelId: String, through seq: Int64, tenantHost: String? = nil, accountGeneration: UInt64? = nil, isObserved: Bool = false
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let key = ThreadAccountChannelKey(tenantHost: tenantHost, channelId: channelId, accountGeneration: accountGeneration)
        let known = threadReadThrough[key]?.through ?? 0
        let advancesRead = seq > known || (isObserved && seq == known && seq > 0)
        if advancesRead {
            sequenceReadRevision += 1
            threadReadThrough[key] = SequenceReadCursor(through: seq, revision: sequenceReadRevision)
            threadReadThroughOrder.removeAll { $0 == key }
            threadReadThroughOrder.append(key)
            if threadReadThroughOrder.count > 500 {
                threadReadThrough.removeValue(forKey: threadReadThroughOrder.removeFirst())
            }
        }
        let cursor = threadReadThrough[key]
        let end = isObserved ? endOfDeletionsLocked(after: seq, in: key) : seq
        return markReadLocked(reason: "threadRead") { item in
            guard !item.isTest, item.receipt.tenantHost == tenantHost,
                  item.receipt.roomReadAccountGeneration == accountGeneration else { return false }
            if let revision = item.receipt.replayReadRevision {
                guard let cursor, cursor.through == seq, cursor.revision > revision else { return false }
            }
            return advancesRead && item.channelId == channelId && item.channelSeq.map { $0 <= end } == true
        }
    }

    @discardableResult
    public func markRoomsRead(
        _ receipts: [RoomReadReceipt], tenantHost: String?, accountGeneration: UInt64, replacesDirectory: Bool = false
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        if let scope = roomReadScope {
            guard accountGeneration >= scope.accountGeneration else { return [] }
            if scope.tenantHost != tenantHost || scope.accountGeneration != accountGeneration {
                roomReadThrough = RoomReadEvidence()
            }
        }
        roomReadScope = (tenantHost, accountGeneration)
        if replacesDirectory { roomReadThrough.replaceDirectory(with: receipts) }

        var readsByRoom: [String: (through: Int64, end: Int64)] = [:]
        readsByRoom.reserveCapacity(receipts.count)
        for receipt in receipts {
            // A room ID and sequence may not be known until after this receipt.
            guard let through = receipt.through else { continue }
            // A looked-up position can reach a deletion that the user has not seen yet.
            let end = receipt.isObserved ? endOfDeletionsLocked(after: through, in: ThreadAccountChannelKey(
                tenantHost: tenantHost, channelId: receipt.channelId, accountGeneration: accountGeneration
            )) : through
            readsByRoom[receipt.channelId] = (through, end)
            if let previous = roomReadThrough[receipt.channelId],
               previous.through > through || (previous.through == through && !receipt.isObserved) { continue }
            sequenceReadRevision += 1
            roomReadThrough.record(SequenceReadCursor(through: through, revision: sequenceReadRevision), for: receipt.channelId)
        }
        return markReadLocked(reason: "roomRead") { item in
            guard !item.isTest, item.receipt.tenantHost == tenantHost,
                  item.receipt.roomReadAccountGeneration == accountGeneration,
                  let id = item.channelId, let seq = item.channelSeq, let read = readsByRoom[id] else { return false }
            if let revision = item.receipt.replayReadRevision {
                guard let cursor = roomReadThrough[id], cursor.through == read.through,
                      cursor.revision > revision else { return false }
            }
            return seq <= read.end
        }
    }

    @discardableResult
    public func markAllRead(includeTest: Bool = false) -> [BoardEffect] {
        lock.withLock {
            markReadLocked(reason: "allRead") { includeTest || !$0.isTest }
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
        let admission = boardRecoveryAdmissionLocked()
        // Read sync must not mutate replay history. Bound suppression to IDs in the recent list.
        if !readRecentIDs.isEmpty {
            readRecentIDs.formIntersection(_snapshot.recentNotifications.lazy.map(\.id))
        }
        for message in _snapshot.recentNotifications where shouldRemove(message) {
            readRecentIDs.insert(message.id)
        }
        func removingReadReceipts(from before: ChannelCard) -> ChannelCard? {
            var updated = before
            var handled: [(UUID, PriorityTier)] = []
            guard updated.removeReceipts(where: { message, receipt in
                guard matchesRead(NotificationReadMetadata(message, receipt: receipt)) else { return false }
                if !message.isTest { handled.append((receipt.id, message.priority)) }
                logDecisionLocked("board", "readRemoved", item: message, reason: reason)
                return true
            }) else { return nil }
            if !handled.isEmpty {
                recordHandledReceiptsLocked { record in
                    for (id, priority) in handled { record(id, priority) }
                }
            }
            clearCardSummary(&updated)
            boundCardRetentionLocked(&updated)
            return updated
        }

        for idx in _snapshot.cards.indices {
            let beforeCard = _snapshot.cards[idx]
            guard let updated = removingReadReceipts(from: beforeCard) else { continue }
            boardChanged = true
            cancelInFlightSummaryIfNeededLocked(for: beforeCard, to: &effects)
            _snapshot.cards[idx] = updated
            if updated.retainedMessages.isEmpty {
                autoExpireGraceByCardId.removeValue(forKey: beforeCard.id)
            }
        }
        if boardChanged {
            _snapshot.cards.removeAll { $0.retainedMessages.isEmpty }
        }

        let beforeSnoozed = _snapshot.snoozedCards.count
        var snoozedChanged = false
        for idx in _snapshot.snoozedCards.indices {
            guard let updated = removingReadReceipts(from: _snapshot.snoozedCards[idx].card) else { continue }
            snoozedChanged = true
            _snapshot.snoozedCards[idx].card = updated
        }
        if snoozedChanged {
            _snapshot.snoozedCards.removeAll { $0.card.retainedMessages.isEmpty }
            if _snapshot.snoozedCards.count != beforeSnoozed {
                effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
            }
        }

        var muteUndoPruned = false
        for idx in mutedCardRestoreBuffer.indices.reversed() {
            guard let updated = removingReadReceipts(from: mutedCardRestoreBuffer[idx].card) else { continue }
            muteUndoPruned = true
            if updated.retainedMessages.isEmpty { mutedCardRestoreBuffer.remove(at: idx) }
            else { mutedCardRestoreBuffer[idx].card = updated }
        }

        var bannersChanged = false
        var nextBanner = 0
        var handledBannerReceipts: [(UUID, PriorityTier)] = []
        for index in bannerNotifications.indices {
            let before = bannerNotifications[index]
            var updated = before
            if updated.removeReceipts(where: { receipt in
                guard matchesRead(NotificationReadMetadata(before, receipt: receipt)) else { return false }
                if !before.isTest { handledBannerReceipts.append((receipt.id, before.priority)) }
                logDecisionLocked("toast", "readRemoved", item: before, reason: reason)
                return true
            }) {
                bannersChanged = true
                // Retire only the matching row so other banners keep their navigation state.
                effects.append(.dismissBanner(before.id))
                continue
            }
            if updated.repeatCount != before.repeatCount {
                bannersChanged = true
                if canPresentBackgroundAlertsLocked, !_snapshot.isBannerStackHidden { effects.append(.updateBanner(updated)) }
                bannerNotifications[nextBanner] = updated
            } else if nextBanner != index {
                bannerNotifications[nextBanner] = before
            }
            nextBanner += 1
        }
        let removedBannerRows = nextBanner < bannerNotifications.count
        if removedBannerRows { bannerNotifications.removeSubrange(nextBanner...) }
        if !handledBannerReceipts.isEmpty {
            recordHandledReceiptsLocked { record in
                for (id, priority) in handledBannerReceipts { record(id, priority) }
            }
        }
        let prevPausedCount = _snapshot.pausedArrivalCount
        prunePausedArrivalsLocked { item in
            guard shouldRemove(item) else { return false }
            logDecisionLocked("app", "pausedReadRemoved", item: item, reason: reason)
            return true
        }
        let pausedPruned = _snapshot.pausedArrivalCount != prevPausedCount

        let visibleChanged = boardChanged || snoozedChanged || bannersChanged
        guard visibleChanged || pausedPruned || muteUndoPruned else { return effects }
        let settings = settingsStore.load()
        if visibleChanged {
            _snapshot.highlightedCardId = nil
            _snapshot.pulseHighPriority = false
            if boardChanged {
                sortAndCapCardsLocked(effects: &effects)
            }
            // A pinned wake in banner mode needs space on both surfaces.
            if removedBannerRows || _snapshot.cards.count < admission.count {
                retryDueBannerSnoozesLocked(to: &effects)
            }
            if boardRecoveryOpportunityLocked(since: admission) { retryBoardRecoveriesLocked(to: &effects) }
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

    func clearCardSummary(_ card: inout ChannelCard) {
        card.summaryText = nil
        card.summaryActionTag = nil
        card.isSummarizing = false
    }

    public func roomRuleTarget(for item: DoorayNotification) -> RoomRuleTarget? {
        lock.lock()
        defer { lock.unlock() }

        guard isCurrentRoutingAccount(for: item), let key = item.roomRuleKey else { return nil }
        return RoomRuleTarget(key: key)
    }

    package var recentRuleRooms: [RoomRuleOption] {
        lock.lock()
        defer { lock.unlock() }

        return recentRoomRules.compactMap { entry in
            isCurrentRoutingAccount(tenantHost: entry.tenantHost, accountGeneration: entry.accountGeneration)
                ? entry.option : nil
        }
    }

    private func canAddRoomRuleLocked(_ target: RoomRuleTarget) -> Bool {
        let key = target.key
        if recentRoomRules.contains(where: {
            $0.option.key == key
                && isCurrentRoutingAccount(tenantHost: $0.tenantHost, accountGeneration: $0.accountGeneration)
        }) { return true }
        func owns(_ item: DoorayNotification) -> Bool {
            item.roomRuleKey == key && isCurrentRoutingAccount(for: item)
        }
        return _snapshot.cards.contains { $0.conversationAnchor.map(owns) == true }
            || _snapshot.snoozedCards.contains { $0.card.conversationAnchor.map(owns) == true }
            || _snapshot.dismissedHistory.contains { $0.conversationAnchor.map(owns) == true }
            || bannerNotifications.contains(where: owns)
            || _snapshot.recentNotifications.contains(where: owns)
            || roomDirectory?.ruleRooms.contains { $0.key == key } == true
    }

    @discardableResult
    public func muteRoom(_ target: RoomRuleTarget, duration: TimeInterval? = nil) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let key = target.key
        guard canAddRoomRuleLocked(target) else { return [] }
        let until = duration.map { clock.now().addingTimeInterval(max(60, $0)) }
        _ = settingsStore.update { settings in
            if let until {
                settings.mutedUntilByChannelId[key] = until
            } else {
                settings.hiddenChannelIds.insert(key)
                settings.mutedUntilByChannelId.removeValue(forKey: key)
            }
        }
        return removeMutedChannelStateLocked(target)
    }

    @discardableResult
    public func undoRoomMute(_ target: RoomRuleTarget, temporarily: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let key = target.key
        _ = settingsStore.update { settings in
            if temporarily { settings.mutedUntilByChannelId.removeValue(forKey: key) }
            else { settings.hiddenChannelIds.remove(key) }
        }
        var effects: [BoardEffect] = []
        _ = restoreMutedCardsFromBufferLocked(matching: target, to: &effects)
        return effects
    }

    @discardableResult
    package func unmuteAllChannels(for account: String) -> Bool {
        guard roomDirectory?.currentRoomRuleAccount == account else { return false }

        let prefix = RoomRuleTarget.accountKey("", accountDiscriminator: account)
        var changed = false
        _ = settingsStore.update { settings in
            let hidden = settings.hiddenChannelIds.filter { !$0.hasPrefix(prefix) }
            let temporary = settings.mutedUntilByChannelId.filter { !$0.key.hasPrefix(prefix) }
            changed = hidden.count != settings.hiddenChannelIds.count || temporary.count != settings.mutedUntilByChannelId.count
            settings.hiddenChannelIds = hidden
            settings.mutedUntilByChannelId = temporary
        }
        return changed
    }

    @discardableResult
    public func toggleVIPChannel(_ target: RoomRuleTarget) -> [BoardEffect] {
        changeVIPChannel(target, toggle: true)
    }

    @discardableResult
    package func addVIPChannel(_ target: RoomRuleTarget) -> [BoardEffect] {
        changeVIPChannel(target, toggle: false)
    }

    @discardableResult
    package func removeVIPRule(_ target: RoomRuleTarget) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        var removed = false
        _ = settingsStore.update { removed = $0.vipChannelIds.remove(target.key) != nil }
        return removed ? applyVIPRuleChangeLocked() : []
    }

    private func changeVIPChannel(_ target: RoomRuleTarget, toggle: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let key = target.key
        guard canAddRoomRuleLocked(target) else { return [] }
        var changed = false
        _ = settingsStore.update { settings in
            if toggle, settings.vipChannelIds.remove(key) != nil {
                changed = true
            } else {
                changed = settings.vipChannelIds.insert(key).inserted
            }
        }
        return changed ? applyVIPRuleChangeLocked() : []
    }

    private func applyVIPRuleChangeLocked() -> [BoardEffect] {
        updatePausedCatchUpSnapshotLocked()
        return applyFilterChangesLocked()
    }

    private func removeMutedChannelStateLocked(_ target: RoomRuleTarget) -> [BoardEffect] {
        var effects: [BoardEffect] = []
        let admission = boardRecoveryAdmissionLocked()
        func isMuted(_ card: ChannelCard) -> Bool {
            card.retainedMessages.contains(where: target.matches)
        }
        for index in mutedCardRestoreBuffer.indices where mutedCardRestoreBuffer[index].undoRequested {
            if isMuted(mutedCardRestoreBuffer[index].card) { mutedCardRestoreBuffer[index].undoRequested = false }
        }
        for index in _snapshot.cards.indices.reversed() where isMuted(_snapshot.cards[index]) {
            let card = _snapshot.cards.remove(at: index)
            logMessagesLocked(card.retainedMessages, category: "board", event: "filterRemoved", reason: "mutedChannel")
            recordMutedCardForUndoLocked(card)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            autoExpireGraceByCardId.removeValue(forKey: card.id)
        }

        let beforeSnoozed = _snapshot.snoozedCards.count
        for index in _snapshot.snoozedCards.indices.reversed() where isMuted(_snapshot.snoozedCards[index].card) {
            let card = _snapshot.snoozedCards.remove(at: index).card
            logMessagesLocked(card.retainedMessages, category: "board", event: "filterRemoved", reason: "mutedChannel")
        }
        let snoozedChanged = _snapshot.snoozedCards.count != beforeSnoozed

        let removedBanners = bannerNotifications.filter(target.matches)
        bannerNotifications.removeAll(where: target.matches)
        _snapshot.dismissedHistory.removeAll(where: isMuted)
        for banner in removedBanners {
            logDecisionLocked("toast", "filterRemoved", item: banner, reason: "mutedChannel")
        }
        prunePausedArrivalsLocked(where: target.matches)
        _snapshot.recentNotifications.removeAll(where: target.matches)
        if bannerReplayCursor >= max(1, _snapshot.recentNotifications.count) {
            bannerReplayCursor = 0
        }
        _snapshot.highlightedCardId = nil
        _snapshot.pulseHighPriority = false

        if snoozedChanged {
            let nextWake = rescheduleSnoozeWakeLocked()
            effects.append(.scheduleNextSnoozeWake(at: nextWake))
        }
        for removedBanner in removedBanners {
            effects.append(.dismissBanner(removedBanner.id))
        }
        if !removedBanners.isEmpty || _snapshot.cards.count < admission.count {
            retryDueBannerSnoozesLocked(to: &effects)
        }
        effects.append(.notifyActiveCountChanged(visibleCountLocked))
        effects.append(.renderBoard(_snapshot))
        if boardRecoveryOpportunityLocked(since: admission) { retryBoardRecoveriesLocked(to: &effects) }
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
        guard settings.isNotificationMutedByKeyword(item, isVIP: isVIP) else { return false }
        logDecisionLocked(category, "filterRemoved", item: item, reason: "mutedKeyword")
        return true
    }

    func pruneStateForFilterLocked() -> [BoardEffect] {
        let settings = settingsStore.load()
        var effects: [BoardEffect] = []
        let hasMutedKeywords = !settings.mutedKeywords.isEmpty
        let filtersMessages = settings.filterMode != .priorityAll || hasMutedKeywords

        for i in _snapshot.cards.indices.reversed() {
            let cardVIP = _snapshot.cards[i].conversationAnchor.map(settings.isVIPChannel) ?? false
            if _snapshot.cards[i].isVIP != cardVIP { _snapshot.cards[i].isVIP = cardVIP }
            guard filtersMessages, !_snapshot.cards[i].isPinned, !cardVIP else { continue }

            let original = _snapshot.cards[i]
            _snapshot.cards[i].retainedMessages.removeAll {
                shouldRemoveMessageLocked($0, settings: settings, isVIP: cardVIP, category: "board")
            }
            guard _snapshot.cards[i].totalMessageCount != original.totalMessageCount else { continue }
            cancelInFlightSummaryIfNeededLocked(for: original, to: &effects)
            if _snapshot.cards[i].retainedMessages.isEmpty {
                _snapshot.cards.remove(at: i)
                autoExpireGraceByCardId.removeValue(forKey: original.id)
            } else {
                clearCardSummary(&_snapshot.cards[i])
            }
        }

        let beforeSnoozed = _snapshot.snoozedCards.count
        for i in _snapshot.snoozedCards.indices.reversed() {
            let card = _snapshot.snoozedCards[i].card
            let cardVIP = card.conversationAnchor.map(settings.isVIPChannel) ?? false
            if card.isVIP != cardVIP { _snapshot.snoozedCards[i].card.isVIP = cardVIP }
            guard filtersMessages, !card.isPinned, !cardVIP else { continue }
            _snapshot.snoozedCards[i].card.retainedMessages.removeAll {
                shouldRemoveMessageLocked($0, settings: settings, isVIP: cardVIP, category: "board")
            }
            if _snapshot.snoozedCards[i].card.retainedMessages.isEmpty {
                _snapshot.snoozedCards.remove(at: i)
            } else if _snapshot.snoozedCards[i].card.totalMessageCount != card.totalMessageCount {
                clearCardSummary(&_snapshot.snoozedCards[i].card)
            }
        }
        if _snapshot.snoozedCards.count != beforeSnoozed {
            effects.append(.scheduleNextSnoozeWake(at: rescheduleSnoozeWakeLocked()))
        }

        if filtersMessages {
            bannerNotifications.removeAll { banner in
                let isVIP = settings.isVIPChannel(banner)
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
                                              isVIP: settings.isVIPChannel(item),
                                              category: "app")
                }
            } else {
                updatePausedCatchUpSnapshotLocked()
            }
        }
        return effects
    }

    func applyFilterChangesLocked(
        retryBoardRecoveries: Bool = false, boardAdmissionBeforeChange: BoardRecoveryAdmission? = nil
    ) -> [BoardEffect] {
        let admission = boardAdmissionBeforeChange ?? boardRecoveryAdmissionLocked()
        var effects = applyFilterAndRenderLocked()
        if retryBoardRecoveries || boardRecoveryOpportunityLocked(since: admission) {
            retryBoardRecoveriesLocked(to: &effects)
        }
        return effects
    }

    func applyFilterAndRenderLocked() -> [BoardEffect] {
        let settings = settingsStore.load()
        var effects = pruneStateForFilterLocked()
        retryDueBannerSnoozesLocked(to: &effects)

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
        let admission = boardRecoveryAdmissionLocked()
        var cancelledEffects: [BoardEffect] = []
        for cIdx in _snapshot.cards.indices {
            let beforeCard = _snapshot.cards[cIdx]
            var changed = false
            for mIdx in _snapshot.cards[cIdx].retainedMessages.indices {
                let updated = reclassifyNotification(_snapshot.cards[cIdx].retainedMessages[mIdx], rule: rule)
                if updated.priority != _snapshot.cards[cIdx].retainedMessages[mIdx].priority {
                    changed = true
                }
                _snapshot.cards[cIdx].retainedMessages[mIdx] = updated
            }
            if changed {
                // Reclassification only changes priority here. Filter pruning below
                // clears the summary if any of the underlying messages are removed.
                invalidateChangedSummaryLocked(for: beforeCard, at: cIdx, to: &cancelledEffects)
            }
        }
        for sIdx in _snapshot.snoozedCards.indices {
            for mIdx in _snapshot.snoozedCards[sIdx].card.retainedMessages.indices {
                _snapshot.snoozedCards[sIdx].card.retainedMessages[mIdx] = reclassifyNotification(
                    _snapshot.snoozedCards[sIdx].card.retainedMessages[mIdx],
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
            for mIdx in _snapshot.dismissedHistory[hIdx].retainedMessages.indices {
                _snapshot.dismissedHistory[hIdx].retainedMessages[mIdx] = reclassifyNotification(
                    _snapshot.dismissedHistory[hIdx].retainedMessages[mIdx],
                    rule: rule
                )
            }
        }
        for cIdx in mutedCardRestoreBuffer.indices {
            var changed = false
            for mIdx in mutedCardRestoreBuffer[cIdx].card.retainedMessages.indices {
                let previous = mutedCardRestoreBuffer[cIdx].card.retainedMessages[mIdx]
                let updated = reclassifyNotification(previous, rule: rule)
                if updated.priority != previous.priority {
                    mutedCardRestoreBuffer[cIdx].card.retainedMessages[mIdx] = updated
                    changed = true
                }
            }
            if changed { clearCardSummary(&mutedCardRestoreBuffer[cIdx].card) }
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
        var effects = cancelledEffects + applyFilterChangesLocked(boardAdmissionBeforeChange: admission)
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
            if keepP1 && card.conversationAnchor.map(settings.isVIPChannel) == true { continue }
            let grace = autoExpireGraceByCardId[card.id] ?? .distantPast
            for msg in card.retainedMessages where !msg.isTest && !(keepP1 && msg.priority.isHighPriority) {
                msg.forEachReceipt { receipt in
                    let fireAt = max(receipt.date, grace).addingTimeInterval(expireSeconds + 1.0)
                    if earliest == nil || fireAt < earliest! { earliest = fireAt }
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
        if let expiry = settings.nextTemporaryMuteExpiry, expiry <= now {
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

        let admission = boardRecoveryAdmissionLocked()
        var effects: [BoardEffect] = [.notifyActiveCountChanged(visibleCountLocked)]
        var removedReceipts = false
        for idx in _snapshot.cards.indices {
            let original = _snapshot.cards[idx]
            if original.isPinned || (keepP1 && original.conversationAnchor.map(settings.isVIPChannel) == true) { continue }
            let grace = autoExpireGraceByCardId[original.id] ?? .distantPast
            var updated = original
            guard updated.removeReceipts(where: { message, receipt in
                guard !message.isTest, !(keepP1 && message.priority.isHighPriority),
                      max(receipt.date, grace) < cutoff else { return false }
                logDecisionLocked("board", "dismissed", item: message, reason: "expired")
                return true
            }) else { continue }
            removedReceipts = true
            cancelInFlightSummaryIfNeededLocked(for: original, to: &effects)
            clearCardSummary(&updated)
            boundCardRetentionLocked(&updated)
            _snapshot.cards[idx] = updated
        }
        _snapshot.cards.removeAll { $0.retainedMessages.isEmpty }
        let liveCardIds = Set(_snapshot.cards.map(\.id))
        autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveCardIds.contains($0.key) }

        guard removedReceipts else {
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
        if boardRecoveryOpportunityLocked(since: admission) { retryBoardRecoveriesLocked(to: &effects) }
        return effects
    }
}
