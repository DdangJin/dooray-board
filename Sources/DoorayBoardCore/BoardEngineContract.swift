import Foundation

// MARK: - Board Engine Snapshot & Effects

public struct BoardSnapshot: Equatable, Sendable {
    public var cards: [ChannelCard]
    public var snoozedCards: [SnoozedCard]
    public var dismissedHistory: [ChannelCard]
    public var watcherStatus: WatcherStatus
    public var highlightedCardId: UUID?
    public var pulseHighPriority: Bool
    public var dailyHandledCount: Int
    public var lastHandledAt: Date?
    public var displayMode: DisplayMode
    public var isBoardHidden: Bool
    public var isScreenLocked: Bool
    public var isDisplaySleeping: Bool

    public init(
        cards: [ChannelCard] = [],
        snoozedCards: [SnoozedCard] = [],
        dismissedHistory: [ChannelCard] = [],
        watcherStatus: WatcherStatus = .initializing,
        highlightedCardId: UUID? = nil,
        pulseHighPriority: Bool = false,
        dailyHandledCount: Int = 0,
        lastHandledAt: Date? = nil,
        displayMode: DisplayMode = .dedicatedBoard,
        isBoardHidden: Bool = false,
        isScreenLocked: Bool = false,
        isDisplaySleeping: Bool = false
    ) {
        self.cards = cards
        self.snoozedCards = snoozedCards
        self.dismissedHistory = dismissedHistory
        self.watcherStatus = watcherStatus
        self.highlightedCardId = highlightedCardId
        self.pulseHighPriority = pulseHighPriority
        self.dailyHandledCount = dailyHandledCount
        self.lastHandledAt = lastHandledAt
        self.displayMode = displayMode
        self.isBoardHidden = isBoardHidden
        self.isScreenLocked = isScreenLocked
        self.isDisplaySleeping = isDisplaySleeping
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
    case dismissBanner(UUID)
    case dismissAllBanners
    case requestAttachmentEnrichment(notification: DoorayNotification, channelId: String)
    case executeActivation(ActivationAction)
    case playHighPrioritySound
    case scheduleNextSnoozeWake(at: Date?)
    case notifyActiveCountChanged(Int)
    case notifyPromotedToMention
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
    func wakeSnoozedCard(cardId: UUID) -> [BoardEffect]
    @discardableResult
    func wakeAllSnoozedCards() -> [BoardEffect]
    @discardableResult
    func wakeDueSnoozedCards() -> [BoardEffect]
    @discardableResult
    func backfillChannelId(title: String, channelId: String) -> (backfilled: [DoorayNotification], effects: [BoardEffect])
    @discardableResult
    func applyAttachment(notificationId: UUID, attachment: NotificationAttachment) -> (applied: Bool, effects: [BoardEffect])
    @discardableResult
    func markChannelRead(channelId: String, knownTitles: Set<String>) -> [BoardEffect]
    @discardableResult
    func markAllRead(includeTest: Bool) -> [BoardEffect]
    @discardableResult
    func hideChannel(title: String) -> [BoardEffect]
    @discardableResult
    func applyFilterChanges() -> [BoardEffect]
    @discardableResult
    func reclassifyAll() -> [BoardEffect]
    @discardableResult
    func pruneExpiredNotifications() -> [BoardEffect]
    @discardableResult
    func activateCard(cardId: UUID, optionPressed: Bool) -> [BoardEffect]
    @discardableResult
    func openTopPriorityCard(optionPressed: Bool) -> (activated: Bool, effects: [BoardEffect])
    @discardableResult
    func openAttachmentLink(cardId: UUID, url: URL) -> [BoardEffect]
    @discardableResult
    func switchDisplayMode() -> [BoardEffect]
    @discardableResult
    func updateWatcherStatus(_ status: WatcherStatus) -> [BoardEffect]
    func purgeCachesOnMemoryPressure(critical: Bool)
}

// MARK: - Stage 2 Minimal Working Skeleton (Full state-machine migration in Stage 3 Worker 1)

public final class BoardEngineSkeleton: BoardEngineProtocol {
    public private(set) var snapshot: BoardSnapshot

    private let clock: any ClockPort
    private let calendar: any CalendarPort
    private let settingsStore: any SettingsStorePort
    private let scheduler: any SchedulerPort

    public init(
        clock: any ClockPort,
        calendar: any CalendarPort,
        settingsStore: any SettingsStorePort,
        scheduler: any SchedulerPort
    ) {
        self.clock = clock
        self.calendar = calendar
        self.settingsStore = settingsStore
        self.scheduler = scheduler
        let settings = settingsStore.load()
        self.snapshot = BoardSnapshot(
            displayMode: settings.displayMode,
            isBoardHidden: settings.isBoardHidden
        )
    }

    public func showBatch(_ notifications: [DoorayNotification], bypassFilter: Bool) -> [BoardEffect] {
        let settings = settingsStore.load()
        let now = clock.now()
        if !bypassFilter && settings.isEffectivelyPaused(at: now, calendar: calendar.calendar) {
            return []
        }

        var updated = snapshot
        for notif in notifications where bypassFilter || !settings.hiddenChannelTitles.contains(notif.title) {
            if let idx = updated.cards.firstIndex(where: { card in
                if let lhsId = card.channelId, let rhsId = notif.channelId {
                    return lhsId == rhsId
                }
                return card.title == notif.title
            }) {
                updated.cards[idx].messages.insert(notif, at: 0)
            } else {
                updated.cards.append(
                    ChannelCard(
                        channelId: notif.channelId,
                        title: notif.title,
                        messages: [notif],
                        isPinned: false
                    )
                )
            }
        }
        updated.cards.sort { lhs, rhs in
            if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
            if lhs.highestPriority != rhs.highestPriority { return lhs.highestPriority < rhs.highestPriority }
            return (lhs.latestDate ?? .distantPast) > (rhs.latestDate ?? .distantPast)
        }
        updated.highlightedCardId = updated.cards.first?.id
        snapshot = updated

        var effects: [BoardEffect] = [.notifyActiveCountChanged(updated.cards.count)]
        if settings.displayMode == .dedicatedBoard {
            effects.append(.renderBoard(updated))
        } else if let first = notifications.first {
            effects.append(.showBanner(first))
        }
        return effects
    }

    public func togglePin(cardId: UUID) -> [BoardEffect] {
        guard let idx = snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        snapshot.cards[idx].isPinned.toggle()
        return [.renderBoard(snapshot)]
    }

    public func dismissCard(cardId: UUID) -> [BoardEffect] {
        guard let idx = snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        let removed = snapshot.cards.remove(at: idx)
        snapshot.dismissedHistory.insert(removed, at: 0)
        return [.notifyActiveCountChanged(snapshot.cards.count), .renderBoard(snapshot)]
    }

    public func dismissVisible() -> [BoardEffect] {
        clearBoard(includePinned: false)
    }

    public func clearBoard(includePinned: Bool) -> [BoardEffect] {
        let removed: [ChannelCard]
        if includePinned {
            removed = snapshot.cards
            snapshot.cards.removeAll()
        } else {
            removed = snapshot.cards.filter { !$0.isPinned }
            snapshot.cards.removeAll { !$0.isPinned }
        }
        for card in removed.reversed() {
            snapshot.dismissedHistory.insert(card, at: 0)
        }
        return [.notifyActiveCountChanged(snapshot.cards.count), .renderBoard(snapshot)]
    }

    public func dismissAll() -> [BoardEffect] {
        snapshot.cards.removeAll()
        snapshot.snoozedCards.removeAll()
        return [
            .dismissAllBanners,
            .scheduleNextSnoozeWake(at: nil),
            .notifyActiveCountChanged(0),
            .renderBoard(snapshot),
        ]
    }

    public func restoreLastDismissed() -> (restoredTitle: String?, effects: [BoardEffect]) {
        guard let first = snapshot.dismissedHistory.first else { return (nil, []) }
        return restoreDismissed(cardId: first.id)
    }

    public func restoreDismissed(cardId: UUID) -> (restoredTitle: String?, effects: [BoardEffect]) {
        guard let idx = snapshot.dismissedHistory.firstIndex(where: { $0.id == cardId }) else {
            return (nil, [])
        }
        let card = snapshot.dismissedHistory.remove(at: idx)
        snapshot.cards.append(card)
        return (card.title, [.notifyActiveCountChanged(snapshot.cards.count), .renderBoard(snapshot)])
    }

    public func snoozeCard(cardId: UUID, duration: TimeInterval) -> [BoardEffect] {
        guard let idx = snapshot.cards.firstIndex(where: { $0.id == cardId }) else { return [] }
        let card = snapshot.cards.remove(at: idx)
        let wakeAt = clock.now().addingTimeInterval(duration)
        snapshot.snoozedCards.append(SnoozedCard(card: card, wakeAt: wakeAt))
        return [.notifyActiveCountChanged(snapshot.cards.count), .scheduleNextSnoozeWake(at: wakeAt), .renderBoard(snapshot)]
    }

    public func wakeSnoozedCard(cardId: UUID) -> [BoardEffect] {
        guard let idx = snapshot.snoozedCards.firstIndex(where: { $0.id == cardId }) else { return [] }
        let snoozed = snapshot.snoozedCards.remove(at: idx)
        snapshot.cards.append(snoozed.card)
        return [.notifyActiveCountChanged(snapshot.cards.count), .renderBoard(snapshot)]
    }

    public func wakeAllSnoozedCards() -> [BoardEffect] {
        let cards = snapshot.snoozedCards.map(\.card)
        snapshot.snoozedCards.removeAll()
        snapshot.cards.append(contentsOf: cards)
        return [.notifyActiveCountChanged(snapshot.cards.count), .scheduleNextSnoozeWake(at: nil), .renderBoard(snapshot)]
    }

    public func wakeDueSnoozedCards() -> [BoardEffect] {
        let now = clock.now()
        let due = snapshot.snoozedCards.filter { $0.wakeAt <= now }
        guard !due.isEmpty else { return [] }
        snapshot.snoozedCards.removeAll { $0.wakeAt <= now }
        snapshot.cards.append(contentsOf: due.map(\.card))
        let nextWake = snapshot.snoozedCards.map(\.wakeAt).min()
        return [.notifyActiveCountChanged(snapshot.cards.count), .scheduleNextSnoozeWake(at: nextWake), .renderBoard(snapshot)]
    }

    public func backfillChannelId(title: String, channelId: String) -> (backfilled: [DoorayNotification], effects: [BoardEffect]) {
        _ = (title, channelId)
        return ([], [])
    }

    public func applyAttachment(notificationId: UUID, attachment: NotificationAttachment) -> (applied: Bool, effects: [BoardEffect]) {
        _ = (notificationId, attachment)
        return (false, [])
    }

    public func markChannelRead(channelId: String, knownTitles: Set<String>) -> [BoardEffect] {
        _ = (channelId, knownTitles)
        return []
    }

    public func markAllRead(includeTest: Bool) -> [BoardEffect] {
        _ = includeTest
        return []
    }

    public func hideChannel(title: String) -> [BoardEffect] {
        _ = settingsStore.update { $0.hiddenChannelTitles.insert(title) }
        snapshot.cards.removeAll { $0.title == title }
        return [.notifyActiveCountChanged(snapshot.cards.count), .renderBoard(snapshot)]
    }

    public func applyFilterChanges() -> [BoardEffect] {
        [.renderBoard(snapshot)]
    }

    public func reclassifyAll() -> [BoardEffect] {
        [.renderBoard(snapshot)]
    }

    public func pruneExpiredNotifications() -> [BoardEffect] {
        []
    }

    public func activateCard(cardId: UUID, optionPressed: Bool) -> [BoardEffect] {
        _ = (cardId, optionPressed)
        return [.executeActivation(.activateMessenger)]
    }

    public func openTopPriorityCard(optionPressed: Bool) -> (activated: Bool, effects: [BoardEffect]) {
        guard let first = snapshot.cards.first else { return (false, []) }
        return (true, activateCard(cardId: first.id, optionPressed: optionPressed))
    }

    public func openAttachmentLink(cardId: UUID, url: URL) -> [BoardEffect] {
        _ = cardId
        return [.executeActivation(.openExternalURL(url))]
    }

    public func switchDisplayMode() -> [BoardEffect] {
        let updatedSettings = settingsStore.update { settings in
            let next: DisplayMode = (settings.displayMode == .dedicatedBoard) ? .banner : .dedicatedBoard
            settings.displayMode = next
            if next == .dedicatedBoard {
                settings.isBoardHidden = false
            }
        }
        snapshot.displayMode = updatedSettings.displayMode
        snapshot.isBoardHidden = updatedSettings.isBoardHidden
        _ = scheduler
        return [.renderBoard(snapshot)]
    }

    public func updateWatcherStatus(_ status: WatcherStatus) -> [BoardEffect] {
        guard snapshot.watcherStatus != status else { return [] }
        snapshot.watcherStatus = status
        return [.renderBoard(snapshot)]
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        if critical {
            snapshot.dismissedHistory = Array(snapshot.dismissedHistory.prefix(5))
        }
    }
}
