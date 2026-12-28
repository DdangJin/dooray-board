import Foundation

// MARK: - Read Sync, Filtering, Reclassification & Auto-Expire

extension BoardEngine {
    func shouldSuppressReadDeliveryLocked(_ item: DoorayNotification) -> Bool {
        readDeliveryRevisionLocked(item) != nil
    }

    private func roomReadCursorLocked(
        channelId: String, tenantHost: String?, accountGeneration: UInt64?
    ) -> SequenceReadCursor? {
        guard let scope = roomReadScope, scope.tenantHost == tenantHost,
              scope.accountGeneration == accountGeneration else { return nil }
        return roomReadThrough[channelId]
    }

    func readDeliveryRevisionLocked(_ item: DoorayNotification, afterRoomCorrelation: Bool = false) -> UInt64? {
        // A missing host on an unverified OS row is not permission to use the active tenant's read state.
        guard !item.hasUnverifiedTenantOrigin else { return nil }
        if let seq = item.channelSeq {
            // Sequenced thread reads are handled by the thread watcher and correlation.
            guard !item.isThread, !item.isTest, !item.channelIdInferredFromTitle,
                  let channelId = item.channelId, seq > 0 else { return nil }
            if let cursor = roomReadCursorLocked(channelId: channelId, tenantHost: item.tenantHost,
                                                 accountGeneration: item.roomReadAccountGeneration) {
                return seq <= cursor.through ? cursor.revision : nil
            }
            // Late identity lets us apply a local read that could not match the unresolved receipt.
            // A server time cutoff is only evidence for deliveries without a sequence.
            guard afterRoomCorrelation else { return nil }
            return readSyncWatcher?.isAlreadyReadLocally(
                channelId: channelId, deliveredDate: item.deliveredDate,
                tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration
            ) == true ? 0 : nil
        }
        if item.isVerifiedThreadDelivery {
            return isVerifiedThreadReceiptReadLocked(item) ? 0 : nil
        }
        return readSyncWatcher?.isAlreadyRead(
            channelId: requiresVerifiedRoomIdentity && item.channelIdInferredFromTitle ? nil : item.channelId,
            title: item.title, deliveredDate: item.deliveredDate,
            tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration
        ) == true ? 0 : nil
    }

    func isVerifiedThreadReceiptReadLocked(_ item: DoorayNotification) -> Bool {
        guard item.isVerifiedThreadDelivery, let id = item.thread?.channelId else { return false }
        return readSyncWatcher?.isAlreadyReadInVerifiedThread(
            channelId: id, deliveredDate: item.deliveredDate,
            tenantHost: item.tenantHost, accountGeneration: item.roomReadAccountGeneration
        ) == true
    }

    @discardableResult
    public func markChannelRead(
        channelId: String, knownTitles: Set<String>, before cutoffDate: Date? = nil, tenantHost: String? = nil,
        accountGeneration: UInt64? = nil
    ) -> [BoardEffect] {
        markChannelRead(channelId: channelId, knownTitles: knownTitles, before: cutoffDate, observedAt: nil,
                        tenantHost: tenantHost, accountGeneration: accountGeneration)
    }

    @discardableResult
    package func markObservedChannelRead(
        channelId: String, knownTitles: Set<String>, observedAt: Date, tenantHost: String?, accountGeneration: UInt64?
    ) -> [BoardEffect] {
        markChannelRead(channelId: channelId, knownTitles: knownTitles,
                        before: observedAt.addingTimeInterval(AppConstants.readSuppressionWindowSeconds),
                        observedAt: observedAt, tenantHost: tenantHost, accountGeneration: accountGeneration)
    }

    private func markChannelRead(
        channelId: String, knownTitles: Set<String>, before cutoffDate: Date?, observedAt: Date?,
        tenantHost: String?, accountGeneration: UInt64?
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        let clockGeneration = observedAt == nil ? nil : readSyncWatcher?.captureReadClockGeneration()
        let readThrough = cutoffDate == nil ? nil
            : roomReadCursorLocked(channelId: channelId, tenantHost: tenantHost, accountGeneration: accountGeneration)?.through
        return markReadLocked(reason: "channelRead") { item in
            if let tenantHost, item.receipt.tenantHost != tenantHost { return false }
            if let cutoffDate {
                // A room hint may already be queued when this delivery gets verified as a thread.
                guard !item.isVerifiedThreadDelivery, item.receipt.roomReadAccountGeneration == accountGeneration,
                      item.receipt.date <= cutoffDate else { return false }
                // The delivery grace window is not evidence that a later replay was read.
                if let observedAt, item.receipt.wasReplayed(after: observedAt, clockGeneration: clockGeneration) {
                    return false
                }
            }
            // An automatic log cutoff does not advance the server's confirmed position.
            if let readThrough, let seq = item.channelSeq, seq > readThrough,
               item.receipt.tenantHost == tenantHost, item.channelId == channelId,
               !item.isTest, !item.channelIdInferredFromTitle {
                return false
            }
            if requiresVerifiedRoomIdentity { return !item.channelIdInferredFromTitle && item.channelId == channelId }
            if let itemChannel = item.channelId {
                return itemChannel == channelId && (!item.channelIdInferredFromTitle
                    || allowsChannelMappingLocked(item.title, channelId: channelId, settings: settings))
            }
            return !item.isTest
                && matchesChannelMappingLocked(item.title, channelId: channelId, knownTitles: knownTitles, settings: settings)
        }
    }

    package func markSimulatedChannelRead(channelId: String, observation: SimulatedChannelRead?) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let cutoff = observation?.observedAt.addingTimeInterval(AppConstants.readSuppressionWindowSeconds)
        return markReadLocked(reason: "channelRead") { item in
            guard item.channelId == channelId, !item.channelIdInferredFromTitle else { return false }
            if item.isTest { return true }
            guard let observation, let cutoff else { return false }
            return item.receipt.tenantHost == observation.tenantHost
                && item.receipt.roomReadAccountGeneration == observation.accountGeneration
                && item.receipt.date <= cutoff
        }
    }

    /// A confirmed reply can survive the watcher's tracking window, including in snooze.
    public func hasRetainedVerifiedThread(channelId: String, tenantHost: String?, accountGeneration: UInt64?) -> Bool {
        lock.withLock {
            containsRetainedDeliveryLocked { message in
                message.thread?.channelId == channelId && message.isVerifiedThreadDelivery
                    && message.tenantHost == tenantHost && message.roomReadAccountGeneration == accountGeneration
            }
        }
    }

    private func containsRetainedDeliveryLocked(where matches: (DoorayNotification) -> Bool) -> Bool {
        _snapshot.cards.contains { $0.retainedMessages.contains(where: matches) }
            || _snapshot.snoozedCards.contains { $0.card.retainedMessages.contains(where: matches) }
            || bannerNotifications.contains(where: matches)
            || mutedCardRestoreBuffer.contains { $0.card.retainedMessages.contains(where: matches) }
            || pausedArrivals.contains(where: matches)
            || pendingFilteredForEnrichment.values.contains { matches($0.item) }
            || _snapshot.recentNotifications.contains(where: matches)
    }

    /// True when a verified first detail can reconcile a retained sequenced delivery.
    public func needsInitialThreadRead(
        channelId: String, through seq: Int64, tenantHost: String?, accountGeneration: UInt64?
    ) -> Bool {
        lock.withLock {
            let key = ThreadAccountChannelKey(tenantHost: tenantHost, channelId: channelId, accountGeneration: accountGeneration)
            guard seq > (threadReadThrough[key]?.through ?? 0) else { return false }
            func covered(_ message: DoorayNotification) -> Bool {
                guard !message.isTest, let messageSeq = message.channelSeq, messageSeq <= seq,
                      (message.thread?.channelId ?? message.channelId) == channelId,
                      message.tenantHost == tenantHost, message.roomReadAccountGeneration == accountGeneration else { return false }
                return !requiresVerifiedRoomIdentity || !message.channelIdInferredFromTitle
            }
            return containsRetainedDeliveryLocked(where: covered)
        }
    }

    @discardableResult
    public func markThreadRead(
        channelId: String, through seq: Int64, knownTitles: Set<String> = [], unsequencedThrough cutoff: Date? = nil,
        tenantHost: String? = nil, accountGeneration: UInt64? = nil
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let key = ThreadAccountChannelKey(tenantHost: tenantHost, channelId: channelId, accountGeneration: accountGeneration)
        let advancesRead = seq > (threadReadThrough[key]?.through ?? 0)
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
        let settings = settingsStore.load()
        return markReadLocked(reason: "threadRead") { item in
            guard !item.isTest, item.receipt.tenantHost == tenantHost,
                  item.receipt.roomReadAccountGeneration == accountGeneration else { return false }
            if let revision = item.receipt.replayReadStamp?.sequenceRevision {
                guard let cursor, cursor.through == seq, cursor.revision > revision else { return false }
            }
            let itemChannel = item.channelId
            if requiresVerifiedRoomIdentity && (itemChannel == nil || item.channelIdInferredFromTitle) { return false }
            if let itemSeq = item.channelSeq {
                return advancesRead && itemChannel == channelId && itemSeq <= seq
            }
            guard let cutoff, item.receipt.date <= cutoff else { return false }
            if let itemChannel {
                return itemChannel == channelId && (!item.channelIdInferredFromTitle
                    || allowsChannelMappingLocked(item.title, channelId: channelId, settings: settings))
            }
            return matchesChannelMappingLocked(item.title, channelId: channelId, knownTitles: knownTitles, settings: settings)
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

        var receiptsByRoom: [String: RoomReadReceipt] = [:]
        receiptsByRoom.reserveCapacity(receipts.count)
        for receipt in receipts {
            receiptsByRoom[receipt.channelId] = receipt
            // A room ID and sequence may not be known until after this receipt.
            guard let through = receipt.through else { continue }
            if let previous = roomReadThrough[receipt.channelId], previous.through >= through { continue }
            sequenceReadRevision += 1
            roomReadThrough.record(SequenceReadCursor(through: through, revision: sequenceReadRevision), for: receipt.channelId)
        }
        let settings = settingsStore.load()
        var roomsByTitle: [String: String?] = [:]
        // An inferred ID can be stale. Only the current, unambiguous title mapping identifies those rooms.
        // Such a delivery has no sequence, so only a cutoff for the whole room can retire it.
        func room(of item: NotificationReadMetadata) -> String? {
            if let id = item.channelId, !item.channelIdInferredFromTitle { return id }
            if let known = roomsByTitle[item.title] { return known }
            let id = lookupChannelIdForTitleLocked(item.title, settings: settings)
            roomsByTitle[item.title] = .some(id)
            return id
        }
        return markReadLocked(reason: "roomRead") { item in
            guard !item.isTest, item.receipt.tenantHost == tenantHost,
                  item.receipt.roomReadAccountGeneration == accountGeneration,
                  let id = room(of: item), let receipt = receiptsByRoom[id] else { return false }
            if let revision = item.receipt.replayReadStamp?.sequenceRevision {
                guard let cursor = roomReadThrough[id], cursor.through == receipt.through,
                      cursor.revision > revision else { return false }
            }
            if let seq = item.channelSeq { return receipt.through.map { seq <= $0 } ?? false }
            return receipt.unsequencedThrough.map { item.receipt.date <= $0 } ?? false
        }
    }

    // A receipt can precede the server metadata on an OS delivery. Only a later
    // read can retire an explicitly replayed copy of the same delivery.
    func retireResolvedReadsLocked(_ reads: [UUID: UInt64], reason: LogValue) -> [BoardEffect] {
        markReadLocked(reason: reason, retryRecoveries: false) { item in
            guard let revision = reads[item.receipt.id] else { return false }
            return item.receipt.replayReadStamp.map { $0.sequenceRevision < revision } ?? true
        }
    }

    @discardableResult
    public func markAllRead(includeTest: Bool = false) -> [BoardEffect] {
        markAllRead(includeTest: includeTest, before: nil)
    }

    @discardableResult
    public func markAllRead(
        includeTest: Bool = false, before cutoffDate: Date?, tenantHost: String? = nil, accountGeneration: UInt64? = nil
    ) -> [BoardEffect] {
        markAllRead(includeTest: includeTest, before: cutoffDate, tenantHost: tenantHost,
                    accountGeneration: accountGeneration, protectsLaterReplay: false)
    }

    @discardableResult
    package func markObservedAllRead(before observation: Date, tenantHost: String?, accountGeneration: UInt64?) -> [BoardEffect] {
        markAllRead(includeTest: false, before: observation, tenantHost: tenantHost,
                    accountGeneration: accountGeneration, protectsLaterReplay: true)
    }

    private func markAllRead(
        includeTest: Bool, before cutoffDate: Date?, tenantHost: String?, accountGeneration: UInt64?, protectsLaterReplay: Bool
    ) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let clockGeneration = protectsLaterReplay ? readSyncWatcher?.captureReadClockGeneration() : nil
        return markReadLocked(reason: "allRead") { item in
            guard includeTest || !item.isTest else { return false }
            if let tenantHost, item.receipt.tenantHost != tenantHost { return false }
            guard let cutoffDate else { return true }
            return item.receipt.roomReadAccountGeneration == accountGeneration && item.receipt.date <= cutoffDate
                && (!protectsLaterReplay || !item.receipt.wasReplayed(after: cutoffDate, clockGeneration: clockGeneration))
        }
    }

    private func markReadLocked(
        reason: LogValue,
        retryRecoveries: Bool = true,
        where matchesRead: (NotificationReadMetadata) -> Bool
    ) -> [BoardEffect] {
        func shouldRemove(_ item: DoorayNotification) -> Bool {
            matchesRead(NotificationReadMetadata(item))
        }

        var effects: [BoardEffect] = []
        var boardChanged = false
        let admission = retryRecoveries ? boardRecoveryAdmissionLocked() : nil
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
        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter { _, pending in
            guard shouldRemove(pending.item) else { return true }
            logDecisionLocked("app", "pendingReadRemoved", item: pending.item, reason: reason)
            return false
        }
        pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }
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
            if let admission {
                // A pinned wake in banner mode needs space on both surfaces.
                if removedBannerRows || _snapshot.cards.count < admission.count {
                    retryDueBannerSnoozesLocked(to: &effects)
                }
                if boardRecoveryOpportunityLocked(since: admission) { retryBoardRecoveriesLocked(to: &effects) }
            }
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

    package func roomMuteTarget(for item: DoorayNotification) -> RoomMuteTarget? {
        lock.lock()
        defer { lock.unlock() }
        return roomMuteTargetLocked(for: RoomMuteSource(item), settings: settingsStore.load())
    }

    package func recentTitleRuleState(settings: SettingsSnapshot) -> (titles: [String], sources: [String: RoomMuteSource]) {
        lock.lock()
        defer { lock.unlock() }

        var sources: [String: RoomMuteSource] = [:]
        for entry in recentRoomTitles {
            if let source = recentTitleRuleSourceLocked(entry, settings: settings) {
                sources[source.title] = source
            }
        }
        return (recentRoomTitles.map(\.source.title), sources)
    }

    package func applyRecentTitleRule(_ source: RoomMuteSource, vip: Bool) -> [BoardEffect]? {
        lock.lock()
        defer { lock.unlock() }

        guard let entry = recentRoomTitles.first(where: { $0.source.title == source.title }),
              recentTitleRuleSourceLocked(entry, settings: settingsStore.load()) == source else { return nil }
        return vip ? addVIPChannel(title: source.title) : muteRoom(.title(source.title))
    }

    private func recentTitleRuleSourceLocked(_ entry: RecentRoomTitle, settings: SettingsSnapshot) -> RoomMuteSource? {
        let original = entry.source
        guard !original.hasUnverifiedTenantOrigin else { return nil }
        // A retained delivery can acquire verified room or parent information after it was received.
        let source = _snapshot.recentNotifications.first {
            $0.id == entry.deliveryID && $0.title == original.title
        }.map(RoomMuteSource.init) ?? original
        // Settings shows one row per title. A room-only rule needs the actual card or banner.
        // With an account-owned directory, an unverified room cannot outlive reuse of its title.
        guard (!requiresVerifiedRoomIdentity || source.verifiedChannelId != nil),
              roomMuteTargetLocked(for: source, settings: settings) == .title(source.title) else { return nil }
        return source
    }

    private func roomMuteTargetLocked(for item: RoomMuteSource, settings: SettingsSnapshot) -> RoomMuteTarget? {
        // An unknown OS origin is not a local delivery and cannot authorize a title rule.
        guard !item.hasUnverifiedTenantOrigin else { return nil }

        let title = item.title
        let id = item.verifiedChannelId
        var firstKey = id.map { TenantChannelKey(tenantHost: item.tenantHost, channelId: $0) }
        func isDistinct(_ candidate: String, tenantHost: String?) -> Bool {
            let candidateKey = TenantChannelKey(tenantHost: tenantHost, channelId: candidate)
            if let firstKey { return firstKey != candidateKey }
            firstKey = candidateKey
            return false
        }
        func competingRoom(_ otherTitle: String, _ otherId: String, _ tenantHost: String?, _ thread: ThreadIdentity?) -> Bool {
            if ChannelTitleMatcher.matchesTitleSettingKey(title, title: otherTitle, thread: thread),
               isDistinct(otherId, tenantHost: tenantHost) {
                return true
            }
            guard item.thread == nil, let thread, let parentId = thread.parentChannelId,
                  DeepLinkValidator.isStrictAsciiDigits(parentId),
                  ChannelTitleMatcher.titlesMatch(title, thread.parentRoom) else { return false }
            return isDistinct(parentId, tenantHost: tenantHost)
        }
        func competingDelivery(_ other: DoorayNotification) -> Bool {
            // A saved action may predate verification of the same delivery.
            guard let otherId = other.verifiedMuteChannelId else { return false }
            return competingRoom(other.title, otherId, other.tenantHost, other.thread)
        }
        let ownsTitleMapping = readSyncWatcher?.ownsTitleMappingCache == true
        let currentAccount = isCurrentRoutingAccount(tenantHost: item.tenantHost, accountGeneration: item.accountGeneration)
        // A complete refresh can reassign a unique title before the new room delivers anything.
        func directoryTitleConflicts() -> Bool {
            guard ownsTitleMapping, item.tenantHost != nil, let id,
                  let mappedId = readSyncWatcher?.lookupChannelId(forTitle: title) else { return false }
            return id != mappedId
        }
        // The current directory cannot prove that a name from a previous account is unique.
        let requiresScopedMute = !currentAccount || item.hasAmbiguousConversationTitle
            || readSyncWatcher?.isTitleMappingAmbiguous(title) == true
            || directoryTitleConflicts()
            || (!ownsTitleMapping
                && settings.cachedAmbiguousTitles.contains {
                    ChannelTitleMatcher.matchesTitleSettingKey($0, title: title, thread: item.thread)
                })
            || _snapshot.recentNotifications.contains(where: competingDelivery)
            || bannerNotifications.contains(where: competingDelivery)
            || pausedArrivals.contains(where: competingDelivery)
            || _snapshot.cards.contains { $0.retainedMessages.contains(where: competingDelivery) }
            || _snapshot.snoozedCards.contains { $0.card.retainedMessages.contains(where: competingDelivery) }
            || _snapshot.dismissedHistory.contains { $0.retainedMessages.contains(where: competingDelivery) }
            || mutedTitleAliases.contains {
                guard let otherId = $0.channelId else { return false }
                return competingRoom($0.title, otherId, $0.tenantHost, $0.thread)
            }
        if !requiresScopedMute { return .title(title) }
        // An individual rule requires verified room identity, including its opaque tenant scope if present.
        guard let id, item.tenantDiscriminator != nil
                || (currentAccount && item.tenantHost == nil && !ownsTitleMapping) else { return nil }
        return .conversation(RoomMuteTarget.conversationKey(id, tenantDiscriminator: item.tenantDiscriminator))
    }

    package struct RoomMuteSource: Equatable, Sendable {
        package let title: String
        let verifiedChannelId: String?
        let thread: ThreadIdentity?
        let tenantHost: String?
        let accountGeneration: UInt64?
        let tenantDiscriminator: String?
        let hasUnverifiedTenantOrigin: Bool
        let hasAmbiguousConversationTitle: Bool

        package init(_ item: DoorayNotification) {
            title = item.title
            verifiedChannelId = item.verifiedMuteChannelId
            thread = item.thread
            tenantHost = item.tenantHost
            accountGeneration = item.roomReadAccountGeneration
            tenantDiscriminator = item.tenantDiscriminator
            hasUnverifiedTenantOrigin = item.hasUnverifiedTenantOrigin
            hasAmbiguousConversationTitle = item.hasAmbiguousConversationTitle
        }
    }

    package var settingsThreadParents: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        var parents: [String: String] = [:]
        func record(_ item: DoorayNotification) {
            if let thread = item.thread { parents[item.title] = thread.parentRoom }
        }
        for alias in mutedTitleAliases {
            if let thread = alias.thread { parents[alias.title] = thread.parentRoom }
        }
        for cards in [_snapshot.cards, _snapshot.dismissedHistory, mutedCardRestoreBuffer.map(\.card)] {
            for card in cards { card.retainedMessages.forEach(record) }
        }
        for entry in _snapshot.snoozedCards { entry.card.retainedMessages.forEach(record) }
        pausedArrivals.forEach(record)
        bannerNotifications.forEach(record)
        _snapshot.recentNotifications.forEach(record)
        return parents
    }

    package var mutedConversationTitles: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        var result: [String: String] = [:]
        for alias in mutedTitleAliases {
            if let id = alias.channelId {
                result[id] = alias.title
                if let discriminator = alias.tenantDiscriminator {
                    result[RoomMuteTarget.conversationKey(id, tenantDiscriminator: discriminator)] = alias.title
                }
            }
        }
        return result
    }

    @discardableResult
    public func hideChannel(title: String) -> [BoardEffect] {
        muteRoom(.title(title))
    }

    @discardableResult
    public func muteChannelTemporarily(title: String, duration: TimeInterval) -> [BoardEffect] {
        muteRoom(.title(title), duration: duration)
    }

    package func muteRoom(_ target: RoomMuteTarget, duration: TimeInterval? = nil) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let until = duration.map { clock.now().addingTimeInterval(max(60, $0)) }
        _ = settingsStore.update { settings in
            switch target {
            case .title(let title):
                if let until {
                    settings.mutedUntilByTitle[title] = until
                } else {
                    settings.hiddenChannelTitles.insert(title)
                    removeTemporaryMuteKeys(title: title, thread: threadForTitleActionLocked(title), settings: &settings)
                }
            case .conversation(let id):
                if let until {
                    settings.mutedUntilByChannelId[id] = until
                } else {
                    settings.hiddenChannelIds.insert(id)
                    settings.mutedUntilByChannelId.removeValue(forKey: id)
                }
            }
        }
        return removeMutedChannelStateLocked(target)
    }

    @discardableResult
    public func unmuteTemporaryChannel(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let thread = threadForTitleActionLocked(title)
        _ = settingsStore.update { settings in
            removeTemporaryMuteKeys(title: title, thread: thread, settings: &settings)
        }
        return []
    }

    @discardableResult
    public func undoMuteChannel(title: String) -> [BoardEffect] {
        undoRoomMute(.title(title), temporarily: false)
    }

    @discardableResult
    public func undoTemporaryMuteChannel(title: String) -> [BoardEffect] {
        undoRoomMute(.title(title), temporarily: true)
    }

    package func undoRoomMute(_ target: RoomMuteTarget, temporarily: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        _ = settingsStore.update { settings in
            switch target {
            case .title(let title):
                let thread = threadForTitleActionLocked(title)
                if temporarily {
                    removeTemporaryMuteKeys(title: title, thread: thread, settings: &settings)
                } else {
                    settings.hiddenChannelTitles = settings.hiddenChannelTitles.filter {
                        !ChannelTitleMatcher.matchesTitleSettingKey($0, title: title, thread: thread)
                    }
                }
            case .conversation(let id):
                if temporarily { settings.mutedUntilByChannelId.removeValue(forKey: id) }
                else { settings.hiddenChannelIds.remove(id) }
            }
        }
        var effects: [BoardEffect] = []
        _ = restoreMutedCardsFromBufferLocked(matching: target, to: &effects)
        return effects
    }

    @discardableResult
    public func unmuteAllChannels() -> [BoardEffect] {
        _ = settingsStore.update { settings in
            settings.hiddenChannelTitles.removeAll()
            settings.mutedUntilByTitle.removeAll()
            settings.hiddenChannelIds.removeAll()
            settings.mutedUntilByChannelId.removeAll()
        }
        return []
    }

    @discardableResult
    public func toggleVIPChannel(title: String) -> [BoardEffect] {
        changeVIPChannel(title: title, toggle: true)
    }

    package func addVIPChannel(title: String) -> [BoardEffect] {
        changeVIPChannel(title: title, toggle: false)
    }

    package func removeVIPRule(title: String) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        var removed = false
        _ = settingsStore.update { removed = $0.vipChannelTitles.remove(title) != nil }
        guard removed else { return [] }
        return applyVIPRuleChangeLocked()
    }

    private func changeVIPChannel(title: String, toggle: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let thread = threadForTitleActionLocked(title)
        var changed = false
        _ = settingsStore.update { settings in
            if toggle {
                let matching = settings.vipChannelTitles.filter {
                    ChannelTitleMatcher.matchesTitleSettingKey($0, title: title, thread: thread)
                }
                if !matching.isEmpty {
                    settings.vipChannelTitles.subtract(matching)
                    changed = true
                    return
                }
            } else if settings.hasExplicitVIPRule(title: title, thread: thread) {
                return
            }
            changed = settings.vipChannelTitles.insert(title).inserted
        }
        guard changed else { return [] }
        return applyVIPRuleChangeLocked()
    }

    private func applyVIPRuleChangeLocked() -> [BoardEffect] {
        updatePausedCatchUpSnapshotLocked()
        return applyFilterChangesLocked()
    }

    private func threadForTitleActionLocked(_ title: String) -> ThreadIdentity? {
        // A title can refer to more than one conversation. In that case, only its exact setting key is safe.
        var thread: ThreadIdentity?
        func record(_ identity: ThreadIdentity?) -> Bool {
            guard let identity, thread == nil || thread?.channelId == identity.channelId else { return false }
            thread = identity
            return true
        }
        for items in [bannerNotifications, _snapshot.recentNotifications, pausedArrivals] {
            for item in items where item.title == title && !item.isTest {
                guard record(item.thread) else { return nil }
            }
        }
        for cards in [_snapshot.cards, _snapshot.dismissedHistory, mutedCardRestoreBuffer.map(\.card)] {
            for card in cards where card.title == title {
                if let item = card.retainedMessages.first, !item.isTest, !record(item.thread) { return nil }
            }
        }
        for entry in _snapshot.snoozedCards where entry.card.title == title {
            if let item = entry.card.retainedMessages.first, !item.isTest, !record(item.thread) { return nil }
        }
        if thread == nil {
            for alias in mutedTitleAliases where alias.title == title {
                guard record(alias.thread) else { return nil }
            }
        }
        return thread
    }

    private func removeTemporaryMuteKeys(title: String, thread: ThreadIdentity?, settings: inout SettingsSnapshot) {
        settings.mutedUntilByTitle = settings.mutedUntilByTitle.filter {
            !ChannelTitleMatcher.matchesTitleSettingKey($0.key, title: title, thread: thread)
        }
    }

    private func rememberMutedTitleAliasLocked(_ title: String, item: DoorayNotification?) {
        guard let item, !item.isTest else { return }
        let channelId = item.verifiedMuteChannelId
        mutedTitleAliases.removeAll {
            $0.title == title && $0.channelId == channelId && $0.tenantHost == item.tenantHost
                && $0.thread?.channelId == item.thread?.channelId
        }
        mutedTitleAliases.append((title, channelId, item.tenantHost, item.tenantDiscriminator, item.thread))
        if mutedTitleAliases.count > 100 {
            mutedTitleAliases.removeFirst()
        }
    }

    private func removeMutedChannelStateLocked(_ target: RoomMuteTarget) -> [BoardEffect] {
        var effects: [BoardEffect] = []
        let admission = boardRecoveryAdmissionLocked()
        let groupedIDs: Set<UUID>
        switch target {
        case .title:
            groupedIDs = Set(bannerGroupsLocked.lazy.filter { $0.contains(where: target.matches) }.joined().map(\.id))
        case .conversation:
            groupedIDs = []
        }
        func matchesMuted(_ item: DoorayNotification) -> Bool {
            groupedIDs.contains(item.id) || target.matches(item)
        }
        for index in mutedCardRestoreBuffer.indices.reversed() where mutedCardRestoreBuffer[index].undoRequested {
            let (removed, remaining) = splitCardForMuteLocked(mutedCardRestoreBuffer[index].card, target: target)
            guard let removed else { continue }
            if let remaining {
                mutedCardRestoreBuffer[index].card = remaining
                mutedCardRestoreBuffer.insert(MutedCardRecovery(card: removed), at: index + 1)
            } else {
                mutedCardRestoreBuffer[index].undoRequested = false
            }
        }
        var didSplitCard = false
        for index in _snapshot.cards.indices.reversed() {
            let card = _snapshot.cards[index]
            let (removed, remaining) = splitCardForMuteLocked(card, target: target)
            guard let removed else { continue }
            logMessagesLocked(removed.retainedMessages, category: "board", event: "filterRemoved", reason: "mutedChannel")
            rememberMutedTitleAliasLocked(removed.title, item: removed.retainedMessages.first)
            recordMutedCardForUndoLocked(removed)
            cancelInFlightSummaryIfNeededLocked(for: card, to: &effects)
            if let remaining {
                _snapshot.cards[index] = remaining
                didSplitCard = true
            } else {
                _snapshot.cards.remove(at: index)
                autoExpireGraceByCardId.removeValue(forKey: card.id)
            }
        }
        if didSplitCard {
            sortAndCapCardsLocked()
        }

        let beforeSnoozed = _snapshot.snoozedCards.count
        for index in _snapshot.snoozedCards.indices.reversed() {
            let (removed, remaining) = splitCardForMuteLocked(_snapshot.snoozedCards[index].card, target: target)
            guard let removed else { continue }
            logMessagesLocked(removed.retainedMessages, category: "board", event: "filterRemoved", reason: "mutedChannel")
            rememberMutedTitleAliasLocked(removed.title, item: removed.retainedMessages.first)
            if let remaining { _snapshot.snoozedCards[index].card = remaining }
            else { _snapshot.snoozedCards.remove(at: index) }
        }
        let snoozedChanged = _snapshot.snoozedCards.count != beforeSnoozed

        let removedBanners = bannerNotifications.filter(matchesMuted)
        bannerNotifications.removeAll(where: matchesMuted)
        for index in _snapshot.dismissedHistory.indices.reversed() {
            let (removed, remaining) = splitCardForMuteLocked(_snapshot.dismissedHistory[index], target: target)
            guard let removed else { continue }
            rememberMutedTitleAliasLocked(removed.title, item: removed.retainedMessages.first)
            if let remaining { _snapshot.dismissedHistory[index] = remaining }
            else { _snapshot.dismissedHistory.remove(at: index) }
        }
        func rememberIfMuted(_ item: DoorayNotification) -> Bool {
            guard matchesMuted(item) else { return false }
            rememberMutedTitleAliasLocked(item.title, item: item)
            return true
        }
        for banner in removedBanners {
            logDecisionLocked("toast", "filterRemoved", item: banner, reason: "mutedChannel")
            rememberMutedTitleAliasLocked(banner.title, item: banner)
        }
        prunePausedArrivalsLocked(where: rememberIfMuted)
        _snapshot.recentNotifications.removeAll(where: rememberIfMuted)
        if bannerReplayCursor >= max(1, _snapshot.recentNotifications.count) {
            bannerReplayCursor = 0
        }
        pendingFilteredForEnrichment = pendingFilteredForEnrichment.filter {
            !rememberIfMuted($0.value.item)
        }
        pendingFilteredOrder.removeAll { pendingFilteredForEnrichment[$0] == nil }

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
        if didSplitCard {
            let settings = settingsStore.load()
            if settings.displayMode == .dedicatedBoard, !_snapshot.isScreenLocked, !settings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: settings, to: &effects)
            }
        }
        effects.append(.renderBoard(_snapshot))
        if boardRecoveryOpportunityLocked(since: admission) { retryBoardRecoveriesLocked(to: &effects) }
        return effects
    }

    private func splitCardForMuteLocked(_ card: ChannelCard, target: RoomMuteTarget) -> (removed: ChannelCard?, remaining: ChannelCard?) {
        switch target {
        case .title(let title):
            return ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: card.title, targetTitle: title, thread: card.thread)
                ? (card, nil) : (nil, card)
        case .conversation:
            guard card.retainedMessages.contains(where: target.matches) else { return (nil, card) }
            // Grouping can include title-inferred messages. Never remove those as part of an ID rule.
            let retained = card.retainedMessages.filter { !target.matches($0) }
            guard let latest = retained.first else { return (card, nil) }
            let removedMessages = card.retainedMessages.filter(target.matches)
            let removedLatest = removedMessages[0]
            var removed = ChannelCard(channelId: removedLatest.conversationChannelId, title: removedLatest.title,
                                      messages: removedMessages, isPinned: card.isPinned, isVIP: card.isVIP)
            var remaining = card
            remaining.retainedMessages = retained
            remaining.channelId = latest.verifiedMuteChannelId
            remaining.title = latest.title
            clearCardSummary(&remaining)
            removed.messageDisplayLimit = card.messageDisplayLimit
            return (removed, remaining)
        }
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
            let cardVIP = settings.isVIPChannel(title: _snapshot.cards[i].title, thread: _snapshot.cards[i].retainedMessages.first?.thread)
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
            let cardVIP = settings.isVIPChannel(title: card.title, thread: card.retainedMessages.first?.thread)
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
                let isVIP = settings.isVIPChannel(title: banner.title, thread: banner.thread)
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
                                              isVIP: settings.isVIPChannel(title: item.title, thread: item.thread),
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
            if keepP1 && settings.isVIPChannel(title: card.title, thread: card.retainedMessages.first?.thread) { continue }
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
            if original.isPinned || (keepP1 && settings.isVIPChannel(title: original.title, thread: original.thread)) { continue }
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
