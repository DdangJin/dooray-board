import Foundation

// MARK: - Activation, Deep-Link Policy & Display Lifecycle

package struct CardRoomOpening: Equatable {
    package let click: Bool
    package let optionClick: Bool
    private let roomURL: URL?

    package init(click: Bool, optionClick: Bool, roomURL: URL? = nil) {
        self.click = click
        self.optionClick = optionClick
        self.roomURL = roomURL
    }

    package func matches(_ current: Self, optionPressed: Bool = false) -> Bool {
        let opensRoom = optionPressed ? optionClick : click
        let currentlyOpensRoom = optionPressed ? current.optionClick : current.click
        return opensRoom == currentlyOpensRoom && (!opensRoom || roomURL == current.roomURL)
    }
}

public enum DoorayMemberID {
    private static let newsTitles = ["Dooray! News", "Dooray! 뉴스", "두레이! 뉴스"]

    public static func resolve(configured: String?, lookup: (String) -> String?) -> String? {
        if let configured, !configured.isEmpty { return configured }
        for title in newsTitles {
            if let id = lookup(title) { return id }
        }
        return nil
    }
}

extension BoardEngine {
    public static func shouldUseDeepLink(
        channelId: String?,
        activeChannelId: String?,
        isDoorayRunning: Bool,
        preferDeepLink: Bool,
        optionPressed: Bool
    ) -> Bool {
        guard DeepLinkValidator.isStrictAsciiDigits(channelId), let chId = channelId else {
            return false
        }
        if isDoorayRunning, activeChannelId == chId {
            return false
        }
        if !isDoorayRunning {
            return true
        }
        return optionPressed ? !preferDeepLink : preferDeepLink
    }

    @discardableResult
    public func activateCard(cardId: UUID, optionPressed: Bool = false) -> [BoardEffect] {
        let context = prepareActivationContext(cardId: cardId)
        guard let context else { return [] }
        return completeActivation(context: context, optionPressed: optionPressed)
    }

    package func activateCard(cardId: UUID, optionPressed: Bool, matching opening: CardRoomOpening) -> [BoardEffect] {
        guard opening.matches(cardRoomOpening(cardId: cardId), optionPressed: optionPressed),
              let context = prepareActivationContext(cardId: cardId) else { return [] }
        return completeActivation(context: context, optionPressed: optionPressed, matching: opening)
    }

    package func recentShortcutCardID(notificationID: UUID, displayMode: DisplayMode) -> UUID? {
        lock.withLock {
            if displayMode == .banner {
                return bannerNotifications.first { $0.containsReceipt(id: notificationID) }?.id
            }
            return _snapshot.cards.first { card in
                card.retainedMessages.contains { $0.containsReceipt(id: notificationID) }
            }?.id
        }
    }

    package func cardRoomOpening(cardId: UUID) -> CardRoomOpening {
        guard let context = prepareActivationContext(cardId: cardId, backfillCard: false) else {
            return CardRoomOpening(click: false, optionClick: false)
        }
        let prefersDeepLink = context.settings.useDeepLinkOnCardClick
        let isRunning = workspace?.isDoorayMessengerRunning() ?? true
        // Resolve only the gesture that asks for a deep link. A stopped Messenger uses the same link for either gesture.
        guard let url = activationURL(
            context: context, optionPressed: !prefersDeepLink,
            isRunning: isRunning, activeChannelId: readSyncWatcher?.activeChannelId
        ) else { return CardRoomOpening(click: false, optionClick: false) }
        return CardRoomOpening(click: !isRunning || prefersDeepLink, optionClick: !isRunning || !prefersDeepLink, roomURL: url)
    }

    private struct ActivationContext {
        let navChannelId: String?
        let directChannelId: String?
        let threadId: String?
        let channelSeq: Int64?
        let memberId: String?
        let settings: SettingsSnapshot
        let mappingHost: String?
        let originHost: String?
        let accountGeneration: UInt64?
        let bannerNotificationId: UUID?
        let boardCardsMutated: Bool
        let cancelledEffects: [BoardEffect]
        let visibleCountAfter: Int
        let snapshotAfter: BoardSnapshot
    }

    private func prepareActivationContext(cardId: UUID, backfillCard: Bool = true) -> ActivationContext? {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        var channelId: String?
        let mappingHost = deepLinkResolver?.apiHost?.lowercased()
        let originHost: String?
        let accountGeneration: UInt64?
        let mayNavigate: Bool
        let cardTitle: String
        let anchor: DoorayNotification?
        let thread: ThreadIdentity?
        let channelSeq: Int64?
        var bannerNotificationId: UUID?
        var boardCardsMutated = false
        var preEffects: [BoardEffect] = []

        if let cardIdx = _snapshot.cards.firstIndex(where: { $0.id == cardId }) {
            thread = _snapshot.cards[cardIdx].thread
            channelSeq = _snapshot.cards[cardIdx].retainedMessages.first?.channelSeq
            cardTitle = _snapshot.cards[cardIdx].title
            anchor = _snapshot.cards[cardIdx].conversationAnchor
            originHost = anchor?.tenantHost
            accountGeneration = anchor?.roomReadAccountGeneration
            mayNavigate = anchor.map(canUseCurrentTitleMapping(for:)) ?? false
            if mayNavigate, let anchor {
                channelId = _snapshot.cards[cardIdx].channelId.flatMap { validatedActivationChannelId($0, for: anchor) }
                    ?? unverifiedRoomLocked(for: anchor, settings: settings)
            }
            if mayNavigate, !requiresVerifiedRoomIdentity, _snapshot.cards[cardIdx].channelId == nil,
               !_snapshot.cards[cardIdx].containsOnlyTest,
               let resolved = lookupChannelIdForTitleLocked(cardTitle, settings: settings),
               !resolved.isEmpty {
                channelId = resolved
                if backfillCard, isCurrentRoutingAccount(tenantHost: originHost, accountGeneration: accountGeneration) {
                    let beforeCount = _snapshot.cards.count
                    let beforeIds = _snapshot.cards.map(\.id)
                    _snapshot.cards[cardIdx].channelId = resolved
                    for j in _snapshot.cards[cardIdx].retainedMessages.indices where _snapshot.cards[cardIdx].retainedMessages[j].channelId == nil {
                        _snapshot.cards[cardIdx].retainedMessages[j].channelId = resolved
                        _snapshot.cards[cardIdx].retainedMessages[j].channelIdInferredFromTitle = true
                    }
                    mergeCardsWithSameChannelIdLocked(to: &preEffects)
                    sortAndCapCardsLocked(effects: &preEffects)
                    if settings.displayMode == .dedicatedBoard, _snapshot.cards.count < beforeCount,
                       !transferBannersToBoardLocked(settings: settings, to: &preEffects).isEmpty,
                       !_snapshot.isScreenLocked, !settings.isBoardHidden {
                        syncSummaryAndAppendRequestsLocked(settings: settings, to: &preEffects)
                    }
                    boardCardsMutated = (_snapshot.cards.count != beforeCount) || (_snapshot.cards.map(\.id) != beforeIds)
                }
            }
        } else if let banner = bannerNotifications.first(where: { $0.id == cardId }) {
            thread = banner.thread
            channelSeq = banner.channelSeq
            cardTitle = banner.title
            anchor = banner
            originHost = banner.tenantHost
            accountGeneration = banner.roomReadAccountGeneration
            mayNavigate = canUseCurrentTitleMapping(for: banner)
            if mayNavigate {
                if let id = banner.channelId {
                    channelId = validatedActivationChannelId(id, for: banner)
                } else if !requiresVerifiedRoomIdentity, !banner.isTest {
                    channelId = lookupChannelIdForTitleLocked(cardTitle, settings: settings)
                }
                if channelId == nil { channelId = unverifiedRoomLocked(for: banner, settings: settings) }
            }
            bannerNotificationId = cardId
        } else {
            return nil
        }

        var navChannelId = channelId
        if mayNavigate, navChannelId == nil, requiresVerifiedRoomIdentity {
            navChannelId = thread?.parentChannelId ?? anchor.flatMap { unverifiedParentRoomLocked(for: $0, settings: settings) }
        } else if mayNavigate, navChannelId == nil, let parentTitle = thread?.parentRoom {
            navChannelId = lookupChannelIdForTitleLocked(parentTitle, settings: settings)
            if navChannelId == nil {
                let strippedParent = ChannelTitleMatcher.strippingMultiTenantPrefix(parentTitle)
                if strippedParent != parentTitle {
                    navChannelId = lookupChannelIdForTitleLocked(strippedParent, settings: settings)
                }
            }
        }

        return ActivationContext(
            navChannelId: navChannelId,
            directChannelId: channelId,
            threadId: thread?.channelId,
            channelSeq: channelSeq,
            memberId: mayNavigate ? activationMemberIDLocked(settings: settings) : nil,
            settings: settings,
            mappingHost: mappingHost,
            originHost: originHost,
            accountGeneration: accountGeneration,
            bannerNotificationId: bannerNotificationId,
            boardCardsMutated: boardCardsMutated,
            cancelledEffects: preEffects,
            visibleCountAfter: visibleCountLocked,
            snapshotAfter: _snapshot
        )
    }

    /// The only listed room the title names. It identifies where to go, not which message was
    /// delivered, so it never becomes the notification's own room.
    private func unverifiedRoomLocked(for item: DoorayNotification, settings: SettingsSnapshot) -> String? {
        // Without a known tenant, the title may belong to another organization's directory.
        guard requiresVerifiedRoomIdentity, !item.isTest, item.tenantHost != nil, item.thread == nil,
              item.channelId == nil || item.channelIdInferredFromTitle else { return nil }
        return lookupChannelIdForTitleLocked(item.title, settings: settings)
    }

    private func unverifiedParentRoomLocked(for item: DoorayNotification, settings: SettingsSnapshot) -> String? {
        guard !item.isTest, item.tenantHost != nil, item.thread == nil else { return nil }
        return ChannelTitleMatcher.possibleParentTitles(fromThreadTitle: item.title).lazy
            .compactMap { self.lookupChannelIdForTitleLocked($0, settings: settings) }.first
    }

    private func validatedActivationChannelId(_ id: String, for item: DoorayNotification) -> String? {
        requiresVerifiedRoomIdentity && item.channelIdInferredFromTitle ? nil : id
    }

    private func activationMemberIDLocked(settings: SettingsSnapshot) -> String? {
        // The title is only a fallback: losing the directory must not disable links to verified rooms.
        let accountMember = deepLinkResolver?.apiHost.flatMap { accountMemberId?($0.lowercased()) }
        let configured = settings.doorayMemberId.flatMap { $0.isEmpty ? nil : $0 }
        return DoorayMemberID.resolve(configured: configured ?? accountMember) { title in
            lookupChannelIdForTitleLocked(title, settings: settings)
        }
    }

    private func activationURL(
        context: ActivationContext, optionPressed: Bool, isRunning: Bool, activeChannelId: String?
    ) -> URL? {
        guard Self.shouldUseDeepLink(
            channelId: context.navChannelId,
            activeChannelId: activeChannelId,
            isDoorayRunning: isRunning,
            preferDeepLink: context.settings.useDeepLinkOnCardClick,
            optionPressed: optionPressed
        ) else { return nil }
        guard let url = deepLinkResolver?.buildChannelURL(channelId: context.navChannelId, memberId: context.memberId) else { return nil }
        let urlHost = url.host?.lowercased()
        if let originHost = context.originHost, urlHost != originHost { return nil }
        if readSyncWatcher?.ownsTitleMappingCache == true, urlHost != context.mappingHost { return nil }
        guard isCurrentRoutingAccount(tenantHost: context.originHost, accountGeneration: context.accountGeneration) else { return nil }
        return url
    }

    private func matchesCurrentActivationSession(_ context: ActivationContext) -> Bool {
        guard let host = context.originHost, let activationAccountGeneration else { return true }
        guard let generation = context.accountGeneration else { return false }
        return activationAccountGeneration(host) == generation
    }

    private func completeActivation(
        context: ActivationContext, optionPressed: Bool, matching opening: CardRoomOpening? = nil
    ) -> [BoardEffect] {
        // Recheck the session only for actual activation, outside BoardEngine.lock.
        // Render-time labels use the passive routing state.
        let isRunning = workspace?.isDoorayMessengerRunning() ?? true
        let activeCh = readSyncWatcher?.activeChannelId

        let candidateURL = activationURL(
            context: context, optionPressed: optionPressed, isRunning: isRunning, activeChannelId: activeCh
        )
        let url = candidateURL != nil && matchesCurrentActivationSession(context) ? candidateURL : nil
        let current = CardRoomOpening(click: url != nil, optionClick: url != nil, roomURL: url)
        let action: ActivationAction?
        if let opening, !opening.matches(current, optionPressed: optionPressed) {
            action = nil
        } else if let url {
            action = .openDeepLink(url)
            logger?.log("activate", "deepLink", fields: [
                "hasChannelId": .bool(context.navChannelId != nil),
                "parentFallback": .bool(context.directChannelId == nil && context.navChannelId != nil),
                "threadId": .id(context.threadId),
                "seq": .number(context.channelSeq),
            ])
        } else {
            action = .activateMessenger
            logger?.log("activate", "activateMessenger", fields: [
                "hasChannelId": .bool(context.navChannelId != nil),
                "activeMatch": .bool(activeCh != nil && activeCh == context.navChannelId),
                "threadId": .id(context.threadId),
                "seq": .number(context.channelSeq),
            ])
        }

        var effects = context.cancelledEffects
        if let action {
            if let id = context.bannerNotificationId {
                effects.append(.executeBannerActivation(action, notificationId: id))
            } else {
                effects.append(.executeActivation(action))
            }
        }
        if context.boardCardsMutated {
            effects.append(.notifyActiveCountChanged(context.visibleCountAfter))
            if context.settings.displayMode == .dedicatedBoard && !context.snapshotAfter.isScreenLocked && !context.settings.isBoardHidden {
                effects.append(.renderBoard(context.snapshotAfter))
            }
        }
        return effects
    }

    @discardableResult
    public func activateNotification(
        notificationId: UUID,
        fallbackCandidates: [DoorayNotification] = [],
        optionPressed: Bool = false
    ) -> [BoardEffect] {
        enum Target {
            case cardOrBanner(UUID)
            case recentContext(ActivationContext)
        }
        let resolved: Target? = lock.withLock {
            if let banner = bannerNotifications.first(where: { $0.containsReceipt(id: notificationId) }) {
                return .cardOrBanner(banner.id)
            }
            if let card = _snapshot.cards.first(where: { card in
                card.id == notificationId || card.retainedMessages.contains { $0.containsReceipt(id: notificationId) }
            }) {
                return .cardOrBanner(card.id)
            }
            let settings = settingsStore.load()
            let candidates = mergedRecentCandidatesLocked(fallbackCandidates: fallbackCandidates, settings: settings)
            guard let recent = candidates.first(where: { $0.id == notificationId }) else {
                return nil
            }
            let mappingHost = deepLinkResolver?.apiHost?.lowercased()
            let mayNavigate = canUseCurrentTitleMapping(for: recent)
            var directChannelId = mayNavigate ? recent.channelId.flatMap { validatedActivationChannelId($0, for: recent) } : nil
            if mayNavigate, !requiresVerifiedRoomIdentity, recent.channelId == nil,
               !recent.isTest,
               let mapped = lookupChannelIdForTitleLocked(recent.title, settings: settings),
               !mapped.isEmpty {
                directChannelId = mapped
            }
            if mayNavigate, directChannelId == nil { directChannelId = unverifiedRoomLocked(for: recent, settings: settings) }
            var navChannelId = directChannelId
            if mayNavigate, navChannelId == nil, requiresVerifiedRoomIdentity {
                navChannelId = recent.thread?.parentChannelId
                    ?? unverifiedParentRoomLocked(for: recent, settings: settings)
            } else if mayNavigate, navChannelId == nil, let parentTitle = recent.thread?.parentRoom {
                navChannelId = lookupChannelIdForTitleLocked(parentTitle, settings: settings)
                if navChannelId == nil {
                    let strippedParent = ChannelTitleMatcher.strippingMultiTenantPrefix(parentTitle)
                    if strippedParent != parentTitle {
                        navChannelId = lookupChannelIdForTitleLocked(strippedParent, settings: settings)
                    }
                }
            }
            let context = ActivationContext(
                navChannelId: navChannelId,
                directChannelId: directChannelId,
                threadId: recent.thread?.channelId,
                channelSeq: recent.channelSeq,
                memberId: mayNavigate ? activationMemberIDLocked(settings: settings) : nil,
                settings: settings,
                mappingHost: mappingHost,
                originHost: recent.tenantHost,
                accountGeneration: recent.roomReadAccountGeneration,
                bannerNotificationId: nil,
                boardCardsMutated: false,
                cancelledEffects: [],
                visibleCountAfter: visibleCountLocked,
                snapshotAfter: _snapshot
            )
            return .recentContext(context)
        }
        switch resolved {
        case .cardOrBanner(let targetId):
            return activateCard(cardId: targetId, optionPressed: optionPressed)
        case .recentContext(let context):
            return completeActivation(context: context, optionPressed: optionPressed)
        case nil:
            return []
        }
    }

    @discardableResult
    public func openTopPriorityCard(
        optionPressed: Bool = false,
        topmostBannerId: UUID? = nil
    ) -> (activated: Bool, effects: [BoardEffect]) {
        let targetId: UUID? = lock.withLock {
            let topBoard = _snapshot.cards.first { $0.highestPriority == .mention }
                ?? _snapshot.cards.first { $0.highestPriority == .dm }
            if settingsStore.load().displayMode == .dedicatedBoard {
                return topWaitingHighPriorityBannerIDLocked(outranking: topBoard)
                    ?? (topBoard ?? _snapshot.cards.first)?.id
            }

            let topBanner = bannerNotifications.reversed().lazy
                .filter { $0.priority.isHighPriority }
                .min { $0.priority < $1.priority }
            if let topBoard, topBoard.highestPriority < (topBanner?.priority ?? .group) {
                return topBoard.id
            }
            if let topBanner { return topBanner.id }
            if let topmostBannerId, bannerNotifications.contains(where: { $0.id == topmostBannerId }) {
                return topmostBannerId
            }
            return bannerNotifications.last?.id ?? _snapshot.cards.first?.id
        }

        guard let targetId else { return (false, []) }
        let effects = activateCard(cardId: targetId, optionPressed: optionPressed)
        return (!effects.isEmpty, effects)
    }

    @discardableResult
    public func bannerActivationDidSucceed(notificationId: UUID) -> [BoardEffect] {
        lock.withLock {
            let group = removeBannerGroupLocked(containing: notificationId)
            guard !group.isEmpty else { return [] }
            var effects: [BoardEffect] = []
            removeBoardCopiesLocked(group, to: &effects)
            recordHandledMessagesLocked(group)
            effects.append(contentsOf: group.map { .dismissBanner($0.id) })
            retryDueBannerSnoozesLocked(to: &effects)
            effects.append(.notifyActiveCountChanged(visibleCountLocked))
            return effects
        }
    }

    @discardableResult
    public func switchDisplayMode() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let current = settingsStore.load().displayMode
        let next: DisplayMode = (current == .dedicatedBoard) ? .banner : .dedicatedBoard
        return setDisplayModeLocked(next)
    }

    @discardableResult
    public func setDisplayMode(_ mode: DisplayMode) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }
        return setDisplayModeLocked(mode)
    }

    func setDisplayModeLocked(_ mode: DisplayMode) -> [BoardEffect] {
        let previousMode = _snapshot.displayMode
        let updatedSettings = settingsStore.update { settings in
            settings.displayMode = mode
            settings.isBoardHidden = false
        }
        _snapshot.displayMode = updatedSettings.displayMode
        _snapshot.isBoardHidden = updatedSettings.isBoardHidden

        var effects: [BoardEffect] = []
        var restoredBanners: [BoardEffect] = []
        var wakeReportedCount = false
        if updatedSettings.displayMode == .dedicatedBoard {
            _snapshot.isBannerStackHidden = false
            let transferred = transferBannersToBoardLocked(settings: updatedSettings, to: &effects)
            effects.append(.dismissAllBanners)
            if previousMode == .banner {
                let effectCountBeforeRecovery = effects.count
                retryBoardRecoveriesLocked(preserving: transferred, to: &effects)
                if effects.count > effectCountBeforeRecovery { return effects }
            }
            if !_snapshot.isScreenLocked && !updatedSettings.isBoardHidden {
                syncSummaryAndAppendRequestsLocked(settings: updatedSettings, to: &effects)
            }
        } else if previousMode == .dedicatedBoard && !_snapshot.isScreenLocked {
            // Settle admission before revealing the stack; a wake can evict a waiting banner.
            _snapshot.isBannerStackHidden = true
            retryDueBannerSnoozesLocked(to: &effects)
            wakeReportedCount = !effects.isEmpty
            restoredBanners = revealBannerStackLocked()
        }
        if !wakeReportedCount { effects.append(.notifyActiveCountChanged(visibleCountLocked)) }
        effects.append(.renderBoard(_snapshot))
        effects.append(contentsOf: restoredBanners)
        return effects
    }

    public func recentHistory(
        fallbackCandidates: [DoorayNotification] = [],
        presentedBanners: [DoorayNotification]? = nil,
        isBoardPresented: Bool = true
    ) -> [RecentNotificationMenuItem] {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        let candidates = mergedRecentCandidatesLocked(fallbackCandidates: fallbackCandidates, settings: settings)
        return recentHistoryItemsLocked(
            candidates, displayMode: settings.displayMode, presentedBanners: presentedBanners,
            isBoardPresented: isBoardPresented
        )
    }

    package func recentHistoryForControls(
        fallbackCandidates: [DoorayNotification], presentedBanners: [DoorayNotification], isBoardPresented: Bool
    ) -> (items: [RecentNotificationMenuItem], bannerReplayAllCount: Int) {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        // Keeping controls current must not refill engine history after a pressure purge.
        var candidates = _snapshot.recentNotifications
        mergeRecentCandidatesLocked(into: &candidates, fallbackCandidates: fallbackCandidates, settings: settings)
        let items = recentHistoryItemsLocked(
            candidates, displayMode: settings.displayMode, presentedBanners: presentedBanners,
            isBoardPresented: isBoardPresented
        )
        let replayCount = settings.displayMode == .banner && !_snapshot.isScreenLocked
            ? preparedDisappearedReplayLocked(candidates, maxCount: nil, settings: settings).count
            : 0
        return (items, replayCount)
    }

    func recentHistorySnippet(for item: DoorayNotification) -> String {
        let body = item.annotatedBody.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? item.attachment?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : body
    }

    private func recentHistoryItemsLocked(
        _ candidates: [DoorayNotification], displayMode: DisplayMode, presentedBanners: [DoorayNotification]?,
        isBoardPresented: Bool
    ) -> [RecentNotificationMenuItem] {
        candidates.map { item in
            let isResident = isRecentNotificationVisibleLocked(item, displayMode: displayMode)
            let isVisible: Bool
            if displayMode == .dedicatedBoard {
                isVisible = isBoardPresented && isResident
            } else if let presentedBanners {
                isVisible = presentedBanners.contains { $0.containsLocalReceipt(matching: item) }
            } else {
                isVisible = isResident
            }
            var row = RecentNotificationMenuItem(
                id: item.id,
                title: item.title,
                sender: item.sender,
                snippet: recentHistorySnippet(for: item),
                priority: item.priority,
                deliveredDate: item.deliveredDate,
                isCurrentlyVisible: isVisible,
                thread: item.thread
            )
            // The row follows presentation; Replay Latest skips resident banners even while hidden.
            if displayMode == .banner {
                row.isReplayLatestCandidate = !_snapshot.isScreenLocked && !isResident
            }
            return row
        }
    }

    public func nextDisappearedReplayCandidate(fallbackCandidates: [DoorayNotification] = []) -> DoorayNotification? {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        let candidates = mergedRecentCandidatesLocked(fallbackCandidates: fallbackCandidates, settings: settings)
        guard !candidates.isEmpty else { return nil }
        if settings.displayMode == .dedicatedBoard {
            return _snapshot.nextReplayableNotification
        }
        return nextDisappearedBannerIndexLocked(in: candidates).map { candidates[$0] }
    }

    private func nextDisappearedBannerIndexLocked(in candidates: [DoorayNotification]) -> Int? {
        // A deliberately hidden stack is still active. Skip its messages without moving the cursor here.
        let start = bannerReplayCursor % candidates.count
        return candidates.indices[start...].first { !isRecentNotificationVisibleLocked(candidates[$0], displayMode: .banner) }
            ?? candidates.indices[..<start].first { !isRecentNotificationVisibleLocked(candidates[$0], displayMode: .banner) }
    }

    @discardableResult
    public func replayLatest(fallbackCandidates: [DoorayNotification] = []) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard !_snapshot.isScreenLocked else { return [] }
        let settings = settingsStore.load()
        let candidates = mergedRecentCandidatesLocked(fallbackCandidates: fallbackCandidates, settings: settings)
        guard !candidates.isEmpty else { return [] }

        if settings.displayMode == .dedicatedBoard {
            let target = _snapshot.nextReplayableNotification ?? candidates[0]
            return showBatchLocked([prepareForReplayLocked(target, settings: settings)], bypassFilter: true, origin: .replay)
        }

        guard let idx = nextDisappearedBannerIndexLocked(in: candidates) else { return [] }
        let target = prepareForReplayLocked(candidates[idx], settings: settings)
        let effects = showBatchLocked([target], bypassFilter: true, origin: .replay)
        if isRecentNotificationVisibleLocked(target, displayMode: .banner) {
            bannerReplayCursor = (idx + 1) % candidates.count
        }
        return effects
    }

    package func replayBoardHeaderNotification(id: UUID) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let settings = settingsStore.load()
        guard settings.displayMode == .dedicatedBoard, !settings.isBoardHidden, !_snapshot.isScreenLocked else { return [] }
        // Unlike the global replay action, a titled header control must not choose another target.
        guard _snapshot.dismissedHistory.isEmpty,
              let target = _snapshot.nextReplayableNotification(settings: settings, at: clock.now()), target.id == id else {
            return [.renderBoard(_snapshot)]
        }
        return showBatchLocked([prepareForReplayLocked(target, settings: settings)], bypassFilter: true, origin: .replay)
    }

    @discardableResult
    public func replayNotification(id: UUID, fallbackCandidates: [DoorayNotification] = []) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard !_snapshot.isScreenLocked else { return [] }
        let settings = settingsStore.load()
        let candidates = mergedRecentCandidatesLocked(fallbackCandidates: fallbackCandidates, settings: settings)
        guard let target = candidates.first(where: { $0.id == id }) else { return [] }

        return showBatchLocked([prepareForReplayLocked(target, settings: settings)], bypassFilter: true, origin: .replay)
    }

    private func preparedDisappearedReplayLocked(
        _ candidates: [DoorayNotification], maxCount: Int?, settings: SettingsSnapshot
    ) -> [DoorayNotification] {
        if settings.displayMode == .dedicatedBoard {
            let missingRooms = candidates.filter { !_snapshot.isRoomVisible(for: $0) }
            let missing = missingRooms.isEmpty ? candidates.filter { !_snapshot.isNotificationVisible($0) } : missingRooms
            return missing.prefix(maxCount ?? 5).reversed().map { prepareForReplayLocked($0, settings: settings) }
        }

        let missing = candidates.lazy.filter { !self.isRecentNotificationVisibleLocked($0, displayMode: .banner) }
        let prepared = Array(missing.prefix(maxCount ?? candidates.count).reversed().map {
            self.prepareForReplayLocked($0, settings: settings)
        })
        guard prepared.count > maxVisibleBanners else { return prepared }

        // Group in insertion order, including resident banners, just as admission will.
        let groups = Self.groupBanners(bannerNotifications + prepared)
        guard groups.count > maxVisibleBanners else { return prepared }
        var groupsByLastID: [UUID: [DoorayNotification]] = [:]
        for group in groups {
            if let last = group.last { groupsByLastID[last.id] = group }
        }

        // Rank groups by their newest disappeared delivery, then keep every eligible
        // delivery in the selected groups in its original replay order.
        var selectedCount = 0
        var excludedIDs: Set<UUID> = []
        for item in prepared.reversed() {
            guard let group = groupsByLastID[item.id] else { continue }
            if selectedCount < maxVisibleBanners {
                selectedCount += 1
            } else {
                excludedIDs.formUnion(group.lazy.map(\.id))
            }
        }
        return excludedIDs.isEmpty ? prepared : prepared.filter { !excludedIDs.contains($0.id) }
    }

    /// An explicit `maxCount` caps individual deliveries. Otherwise banner replay
    /// uses the recent history window and the stack's group limit.
    @discardableResult
    public func replayAllDisappeared(maxCount: Int? = nil, fallbackCandidates: [DoorayNotification] = []) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard maxCount.map({ $0 > 0 }) ?? true, !_snapshot.isScreenLocked else { return [] }
        let settings = settingsStore.load()
        let candidates = mergedRecentCandidatesLocked(fallbackCandidates: fallbackCandidates, settings: settings)
        let prepared = preparedDisappearedReplayLocked(candidates, maxCount: maxCount, settings: settings)
        return showBatchLocked(prepared, bypassFilter: true, origin: .replay)
    }

    @discardableResult
    public func consumePausedArrivalCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let count = _snapshot.pausedArrivalCount
        pausedArrivals.removeAll()
        updatePausedCatchUpSnapshotLocked()
        return count
    }

    @discardableResult
    public func openPausedArrivals() -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard !_snapshot.isScreenLocked, !pausedArrivals.isEmpty else { return [] }

        let settings = settingsStore.load()
        let now = clock.now()
        let prepared = pausedArrivals.compactMap { bufferedItem -> DoorayNotification? in
            let item = prepareForReplayLocked(bufferedItem, settings: settings)
            if settings.isChannelMuted(item, at: now) {
                return nil
            }
            let isVIP = settings.isVIPChannel(title: item.title, thread: item.thread)
            if shouldRemoveMessageLocked(item, settings: settings, isVIP: isVIP, category: "app") {
                return nil
            }
            if shouldSuppressReadDeliveryLocked(item) {
                return nil
            }
            return item
        }
        // Filtered or read deliveries are no longer eligible. Capacity alone must not discard them.
        if prepared.count < pausedArrivals.count {
            let eligibleIDs = Set(prepared.map(\.id))
            prunePausedArrivalsLocked { !eligibleIDs.contains($0.id) }
        }
        guard !prepared.isEmpty else {
            return [.notifyActiveCountChanged(visibleCountLocked)]
        }

        return showBatchLocked(prepared, bypassFilter: true, origin: .replay)
    }

    @discardableResult
    public func setBoardHidden(_ hidden: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let updated = settingsStore.update { $0.isBoardHidden = hidden }
        _snapshot.isBoardHidden = updated.isBoardHidden
        _snapshot.displayMode = updated.displayMode
        guard updated.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked else {
            return []
        }
        var effects: [BoardEffect] = []
        if !hidden {
            syncSummaryAndAppendRequestsLocked(settings: updated, to: &effects)
        }
        effects.append(.renderBoard(_snapshot))
        return effects
    }

    @discardableResult
    public func setScreenLocked(_ locked: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard _snapshot.isScreenLocked != locked else { return [] }
        _snapshot.isScreenLocked = locked

        if locked {
            _snapshot.isBannerStackHidden = false
            var effects: [BoardEffect] = [.dismissAllBanners]
            if _snapshot.displayMode == .banner && !bannerNotifications.isEmpty {
                bannerNotifications.removeAll()
                bannerAdmissionOrder.removeAll()
                effects.append(.notifyActiveCountChanged(0))
            }
            effects.append(.renderBoard(_snapshot))
            return effects
        }

        let restoreWaitingBanners = _snapshot.displayMode == .banner && !bannerNotifications.isEmpty
        var rawEffects: [BoardEffect] = []
        _ = rolloverDailyCountIfNeededLocked(now: clock.now())
        rawEffects.append(contentsOf: pruneExpiredNotificationsLocked())
        rawEffects.append(contentsOf: wakeDueSnoozedCardsLocked())
        let settings = settingsStore.load()
        if settings.displayMode == .dedicatedBoard && !settings.isBoardHidden {
            syncSummaryAndAppendRequestsLocked(settings: settings, to: &rawEffects)
        }
        var effects: [BoardEffect] = rawEffects.filter {
            switch $0 {
            case .renderBoard: return false
            case .showBanner where restoreWaitingBanners: return false
            default: return true
            }
        }
        if settings.displayMode == .dedicatedBoard {
            effects.append(.renderBoard(_snapshot))
        } else if restoreWaitingBanners {
            effects.append(contentsOf: revealBannerStackLocked())
        }
        return effects
    }

    @discardableResult
    public func setDisplaySleeping(_ sleeping: Bool) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        guard _snapshot.isDisplaySleeping != sleeping else { return [] }
        _snapshot.isDisplaySleeping = sleeping
        if !sleeping {
            _ = rolloverDailyCountIfNeededLocked(now: clock.now())
        }
        return [.renderBoard(_snapshot)]
    }

    @discardableResult
    public func updateWatcherStatus(_ status: WatcherStatus) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let oldStatus = _snapshot.watcherStatus
        guard oldStatus != status else { return [] }
        _snapshot.watcherStatus = status
        if case .watching(let oldAppId, _) = oldStatus,
           case .watching(let newAppId, _) = status,
           oldAppId == newAppId {
            return []
        }
        return [.renderBoard(_snapshot)]
    }

    @discardableResult
    public func purgeCachesOnMemoryPressure(critical: Bool) -> [BoardEffect] {
        purgeCachesOnMemoryPressure(critical: critical, retainingAttachmentsFor: [])
    }

    package func purgeCachesOnMemoryPressure(critical: Bool, retainingAttachmentsFor fallbackIDs: Set<UUID>) -> [BoardEffect] {
        lock.lock()
        defer { lock.unlock() }

        let maxHistory = critical ? 5 : 8
        if _snapshot.dismissedHistory.count > maxHistory {
            _snapshot.dismissedHistory = Array(_snapshot.dismissedHistory.prefix(maxHistory))
        }
        let maxRecent = critical ? 5 : 10
        if _snapshot.recentNotifications.count > maxRecent {
            _snapshot.recentNotifications = Array(_snapshot.recentNotifications.prefix(maxRecent))
            if bannerReplayCursor >= _snapshot.recentNotifications.count {
                bannerReplayCursor = 0
            }
        }
        if critical && pausedArrivals.count > maxRecent {
            pausedArrivals = Array(pausedArrivals.suffix(maxRecent))
            updatePausedCatchUpSnapshotLocked()
        } else {
            prunePausedArrivalsLocked { _ in false }
        }
        if critical {
            messageRevisions.removeAll()
            messageRevisionOrder.removeAll()
        }
        let maxHandledIds = critical ? 500 : 1000
        if countedHandledMessageOrder.count > maxHandledIds {
            let excess = countedHandledMessageOrder.count - maxHandledIds
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        if critical && recentRoomTitles.count > 5 {
            recentRoomTitles.removeLast(recentRoomTitles.count - 5)
        }
        let maxSummaries = critical ? 40 : 100
        if summaryCacheOrder.count > maxSummaries {
            let excess = summaryCacheOrder.count - maxSummaries
            for oldFp in summaryCacheOrder.prefix(excess) {
                summaryCache.removeValue(forKey: oldFp)
            }
            summaryCacheOrder.removeFirst(excess)
        }
        var summaryDisplayChanged = false
        if critical {
            inFlightSummaryFingerprints.removeAll()
            for i in _snapshot.cards.indices where _snapshot.cards[i].isSummarizing {
                _snapshot.cards[i].isSummarizing = false
                summaryDisplayChanged = true
            }
            clearSummaryFailuresLocked()
            // Watcher history can replay a receipt even after its engine history row was filtered out.
            var liveIds = fallbackIDs
            for card in _snapshot.cards { liveIds.formUnion(card.retainedMessages.map(\.id)) }
            for entry in _snapshot.snoozedCards { liveIds.formUnion(entry.card.retainedMessages.map(\.id)) }
            for card in _snapshot.dismissedHistory { liveIds.formUnion(card.retainedMessages.map(\.id)) }
            for msg in _snapshot.recentNotifications { liveIds.insert(msg.id) }
            for msg in bannerNotifications { liveIds.insert(msg.id) }
            attachmentCache = attachmentCache.filter { liveIds.contains($0.key) }
            attachmentCacheOrder.removeAll { attachmentCache[$0] == nil }
            let liveCardIds = Set(_snapshot.cards.map(\.id))
            autoExpireGraceByCardId = autoExpireGraceByCardId.filter { liveCardIds.contains($0.key) }
            pendingFilteredForEnrichment.removeAll()
            pendingFilteredOrder.removeAll()
            observedSendersByChannelKey.removeAll()
            observedSendersChannelKeyOrder.removeAll()
        }
        guard summaryDisplayChanged else { return [] }
        let settings = settingsStore.load()
        guard settings.displayMode == .dedicatedBoard && !_snapshot.isScreenLocked && !settings.isBoardHidden else {
            return []
        }
        return [.renderBoard(_snapshot)]
    }
}
