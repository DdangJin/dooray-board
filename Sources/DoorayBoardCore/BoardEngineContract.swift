import Foundation

// MARK: - Board Engine Snapshot & Effects

public struct BoardSnapshot: Equatable, Sendable {
    public var cards: [ChannelCard]
    public var snoozedCards: [SnoozedCard]
    public var dismissedHistory: [ChannelCard]
    public var recentNotifications: [DoorayNotification]
    public var connectionStatus: ServerConnectionStatus
    public var highlightedCardId: UUID?
    public var pulseHighPriority: Bool
    public var dailyHandledCount: Int
    public var dailyHandledHighPriorityCount: Int
    public var lastHandledAt: Date?
    public var displayMode: DisplayMode
    public var isBoardHidden: Bool
    public var isBannerStackHidden = false
    public var isScreenLocked: Bool
    public var isDisplaySleeping: Bool
    public var pausedArrivalCount: Int
    public var pausedCatchUpSummary: String?

    public init(
        cards: [ChannelCard] = [],
        snoozedCards: [SnoozedCard] = [],
        dismissedHistory: [ChannelCard] = [],
        recentNotifications: [DoorayNotification] = [],
        connectionStatus: ServerConnectionStatus = .connecting,
        highlightedCardId: UUID? = nil,
        pulseHighPriority: Bool = false,
        dailyHandledCount: Int = 0,
        dailyHandledHighPriorityCount: Int = 0,
        lastHandledAt: Date? = nil,
        displayMode: DisplayMode = .dedicatedBoard,
        isBoardHidden: Bool = false,
        isScreenLocked: Bool = false,
        isDisplaySleeping: Bool = false,
        pausedArrivalCount: Int = 0,
        pausedCatchUpSummary: String? = nil
    ) {
        self.cards = cards
        self.snoozedCards = snoozedCards
        self.dismissedHistory = dismissedHistory
        self.recentNotifications = recentNotifications
        self.connectionStatus = connectionStatus
        self.highlightedCardId = highlightedCardId
        self.pulseHighPriority = pulseHighPriority
        self.dailyHandledCount = dailyHandledCount
        self.dailyHandledHighPriorityCount = dailyHandledHighPriorityCount
        self.lastHandledAt = lastHandledAt
        self.displayMode = displayMode
        self.isBoardHidden = isBoardHidden
        self.isScreenLocked = isScreenLocked
        self.isDisplaySleeping = isDisplaySleeping
        self.pausedArrivalCount = pausedArrivalCount
        self.pausedCatchUpSummary = pausedCatchUpSummary
    }

    public func isRoomVisible(for notification: DoorayNotification) -> Bool {
        cards.contains { $0.isSameConversation(as: notification) }
    }

    public func isNotificationVisible(_ notification: DoorayNotification) -> Bool {
        cards.contains { card in
            card.messages.contains { $0.containsLocalReceipt(matching: notification) }
        }
    }

    public var nextReplayableNotification: DoorayNotification? {
        nextReplayableNotification(in: recentNotifications)
    }

    package func nextReplayableNotification(settings: SettingsSnapshot, at now: Date) -> DoorayNotification? {
        nextReplayableNotification(in: recentNotifications.lazy.filter { !settings.excludesRecentNotification($0, at: now) })
    }

    private func nextReplayableNotification(in candidates: some Sequence<DoorayNotification>) -> DoorayNotification? {
        var missingReceipt: DoorayNotification?
        for item in candidates {
            if !isRoomVisible(for: item) { return item }
            if missingReceipt == nil, !isNotificationVisible(item) { missingReceipt = item }
        }
        return missingReceipt
    }
}

public enum ActivationAction: Equatable, Sendable {
    case openDeepLink(URL)
    case activateMessenger
    case openExternalURL(URL)
}

public enum BoardEffect: Equatable, Sendable {
    case renderBoard(BoardSnapshot)
    case showBanner(DoorayNotification)
    case updateBanner(DoorayNotification)
    case replaceBannerReceiptRow(UUID, with: [DoorayNotification])
    case dismissBanner(UUID)
    case dismissAllBanners
    case requestAttachmentEnrichment(notification: DoorayNotification, channelId: String)
    case executeActivation(ActivationAction)
    case executeBannerActivation(ActivationAction, notificationId: UUID)
    case playHighPrioritySound
    case scheduleNextSnoozeWake(at: Date?)
    case notifyActiveCountChanged(Int)
    case notifyPromotedToMention
    case requestCardSummary(card: ChannelCard, fingerprint: String)
    case cancelCardSummary(cardId: UUID)
}

// MARK: - Frozen Domain Engine Contract

public protocol BoardEngineProtocol: AnyObject {
    var snapshot: BoardSnapshot { get }

    @discardableResult
    func showBatch(_ notifications: [DoorayNotification], bypassFilter: Bool) -> [BoardEffect]
    @discardableResult
    func togglePin(cardId: UUID) -> [BoardEffect]
    @discardableResult
    func dismissCard(cardId: UUID) -> [BoardEffect]
    @discardableResult
    func dismissVisible() -> [BoardEffect]
    @discardableResult
    func clearBoard(includePinned: Bool) -> [BoardEffect]
    @discardableResult
    func dismissAll() -> [BoardEffect]
    @discardableResult
    func restoreLastDismissed() -> (restoredTitle: String?, effects: [BoardEffect])
    @discardableResult
    func restoreDismissed(cardId: UUID) -> (restoredTitle: String?, effects: [BoardEffect])
    @discardableResult
    func snoozeCard(cardId: UUID, duration: TimeInterval) -> [BoardEffect]
    @discardableResult
    func snoozeCard(cardId: UUID, schedule: SnoozeSchedule) -> [BoardEffect]
    @discardableResult
    func wakeSnoozedCard(cardId: UUID) -> [BoardEffect]
    @discardableResult
    func wakeAllSnoozedCards() -> [BoardEffect]
    @discardableResult
    func wakeDueSnoozedCards() -> [BoardEffect]
    @discardableResult
    func backfillChannelId(title: String, channelId: String, tenantHost: String?, accountGeneration: UInt64?)
        -> (backfilled: [DoorayNotification], effects: [BoardEffect])
    @discardableResult
    func applyAttachment(notificationId: UUID, channelId: String?, attachment: NotificationAttachment) -> (applied: Bool, effects: [BoardEffect])
    @discardableResult
    func applyMessageChange(_ change: MessageChange, tenantHost: String?, accountGeneration: UInt64?) -> [BoardEffect]
    @discardableResult
    func markChannelRead(
        channelId: String, knownTitles: Set<String>, before cutoffDate: Date?, tenantHost: String?, accountGeneration: UInt64?
    ) -> [BoardEffect]
    @discardableResult
    func markAllRead(includeTest: Bool) -> [BoardEffect]
    @discardableResult
    func markAllRead(includeTest: Bool, before: Date?, tenantHost: String?, accountGeneration: UInt64?) -> [BoardEffect]
    @discardableResult
    func hideChannel(title: String) -> [BoardEffect]
    @discardableResult
    func toggleVIPChannel(title: String) -> [BoardEffect]
    @discardableResult
    func undoMuteChannel(title: String) -> [BoardEffect]
    @discardableResult
    func undoTemporaryMuteChannel(title: String) -> [BoardEffect]
    @discardableResult
    func openPausedArrivals() -> [BoardEffect]
    @discardableResult
    func applyFilterChanges() -> [BoardEffect]
    @discardableResult
    func reclassifyAll() -> [BoardEffect]
    @discardableResult
    func pruneExpiredNotifications() -> [BoardEffect]
    @discardableResult
    func activateCard(cardId: UUID, optionPressed: Bool) -> [BoardEffect]
    @discardableResult
    func openTopPriorityCard(optionPressed: Bool, topmostBannerId: UUID?) -> (activated: Bool, effects: [BoardEffect])
    /// Retire an active banner after the workspace accepts room navigation or an attachment URL.
    @discardableResult
    func bannerActivationDidSucceed(notificationId: UUID) -> [BoardEffect]
    @discardableResult
    func switchDisplayMode() -> [BoardEffect]
    @discardableResult
    func updateConnectionStatus(_ status: ServerConnectionStatus) -> [BoardEffect]
    @discardableResult
    func applyCardSummary(cardId: UUID, fingerprint: String, summary: String?) -> [BoardEffect]
    @discardableResult
    func refreshSummariesForSettingsChange() -> [BoardEffect]
    func nextAutoExpireDate(settings: SettingsSnapshot, now: Date) -> Date?
    @discardableResult
    func purgeCachesOnMemoryPressure(critical: Bool) -> [BoardEffect]
}
