import DoorayBoardCore
import Foundation

// MARK: - Presentation ViewStates & Breakpoints

public enum CardScale: Equatable, Sendable {
    case hero
    case large
    case medium
    case compact
}

public enum HeaderLayoutCompactness: Equatable, Sendable {
    case full       // >= 1180pt
    case compact    // 1080..<1180pt
    case narrow     // 840..<1080pt
    case portrait   // < 840pt

    public static func forWidth(_ width: Double) -> HeaderLayoutCompactness {
        if width < 840 { return .portrait }
        if width < 1080 { return .narrow }
        if width < 1180 { return .compact }
        return .full
    }
}

public struct DisplayPoint: Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct BoardCardViewState: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let priority: PriorityTier
    public let isPinned: Bool
    public let sender: String?
    public let body: String
    public let attachment: NotificationAttachment?
    public let relativeTimeText: String
    public let visualDecayAlpha: Double
    public let unreadCount: Int
    public let accessibilityLabel: String

    public init(
        id: UUID,
        title: String,
        priority: PriorityTier,
        isPinned: Bool,
        sender: String?,
        body: String,
        attachment: NotificationAttachment?,
        relativeTimeText: String,
        visualDecayAlpha: Double,
        unreadCount: Int,
        accessibilityLabel: String
    ) {
        self.id = id
        self.title = title
        self.priority = priority
        self.isPinned = isPinned
        self.sender = sender
        self.body = body
        self.attachment = attachment
        self.relativeTimeText = relativeTimeText
        self.visualDecayAlpha = visualDecayAlpha
        self.unreadCount = unreadCount
        self.accessibilityLabel = accessibilityLabel
    }
}

public struct BotTickerViewState: Equatable, Sendable {
    public let count: Int
    public let badgeText: String
    public let cards: [BoardCardViewState]

    public init(cards: [BoardCardViewState]) {
        self.count = cards.count
        let totalMessages = cards.reduce(0) { $0 + $1.unreadCount }
        self.badgeText = "BOT \(totalMessages)건"
        self.cards = cards
    }
}

public struct BoardHeaderViewState: Equatable, Sendable {
    public let roomCountText: String
    public let highPriorityText: String?
    public let compactness: HeaderLayoutCompactness
    public let isUltraNarrow: Bool
    public let watcherStatusText: String
    public let isPermissionWarning: Bool
    public let pauseStatusText: String?
    public let undoTitle: String?
    public let snoozedCount: Int
    public let isFilterActive: Bool

    public init(
        roomCount: Int,
        highPriorityCount: Int,
        boardWidth: Double,
        watcherStatus: WatcherStatus,
        pauseStatusText: String?,
        undoTitle: String?,
        snoozedCount: Int,
        isFilterActive: Bool
    ) {
        self.roomCountText = "대화방 \(roomCount)개"
        self.highPriorityText = highPriorityCount > 0 ? "중요 \(highPriorityCount)건" : nil
        self.compactness = HeaderLayoutCompactness.forWidth(boardWidth)
        self.isUltraNarrow = boardWidth < 760
        self.watcherStatusText = watcherStatus.menuDescription
        self.isPermissionWarning = watcherStatus.isPermissionDenied
        self.pauseStatusText = pauseStatusText
        self.undoTitle = undoTitle
        self.snoozedCount = snoozedCount
        self.isFilterActive = isFilterActive
    }
}

public struct BoardViewState: Equatable, Sendable {
    public let header: BoardHeaderViewState
    public let mainCards: [BoardCardViewState]
    public let botTicker: BotTickerViewState?
    public let isStandby: Bool
    public let isDimStandby: Bool
    public let standbyDailySummary: String?
    public let pixelShiftOffset: DisplayPoint

    public init(
        header: BoardHeaderViewState,
        mainCards: [BoardCardViewState],
        botTicker: BotTickerViewState?,
        isStandby: Bool,
        isDimStandby: Bool,
        standbyDailySummary: String?,
        pixelShiftOffset: DisplayPoint = DisplayPoint(x: 0, y: 0)
    ) {
        self.header = header
        self.mainCards = mainCards
        self.botTicker = botTicker
        self.isStandby = isStandby
        self.isDimStandby = isDimStandby
        self.standbyDailySummary = standbyDailySummary
        self.pixelShiftOffset = pixelShiftOffset
    }
}

public struct BannerViewState: Equatable, Sendable {
    public let notificationId: UUID
    public let title: String
    public let sender: String?
    public let body: String
    public let priority: PriorityTier
    public let attachment: NotificationAttachment?
    public let accessibilityLabel: String
    public let displayDuration: TimeInterval

    public init(
        notificationId: UUID,
        title: String,
        sender: String?,
        body: String,
        priority: PriorityTier,
        attachment: NotificationAttachment?,
        accessibilityLabel: String,
        displayDuration: TimeInterval
    ) {
        self.notificationId = notificationId
        self.title = title
        self.sender = sender
        self.body = body
        self.priority = priority
        self.attachment = attachment
        self.accessibilityLabel = accessibilityLabel
        self.displayDuration = displayDuration
    }
}

// MARK: - Frozen Presenter Protocols & Stage 2 Skeletons

public protocol BoardPresenterProtocol: Sendable {
    func buildViewState(
        snapshot: BoardSnapshot,
        settings: SettingsSnapshot,
        boardWidth: Double,
        now: Date,
        calendar: Calendar,
        motionInput: AccessibilityMotionInput
    ) -> BoardViewState
}

public protocol BannerPresenterProtocol: Sendable {
    func buildViewState(
        notification: DoorayNotification,
        settings: SettingsSnapshot
    ) -> BannerViewState
}

public struct BoardPresenter: BoardPresenterProtocol {
    public init() {}

    public func buildViewState(
        snapshot: BoardSnapshot,
        settings: SettingsSnapshot,
        boardWidth: Double,
        now: Date,
        calendar: Calendar,
        motionInput: AccessibilityMotionInput
    ) -> BoardViewState {
        _ = motionInput
        let highCount = snapshot.cards.filter { $0.highestPriority.isHighPriority }.count
        let header = BoardHeaderViewState(
            roomCount: snapshot.cards.count,
            highPriorityCount: highCount,
            boardWidth: boardWidth,
            watcherStatus: snapshot.watcherStatus,
            pauseStatusText: settings.pauseStatusText(at: now, calendar: calendar),
            undoTitle: snapshot.dismissedHistory.first?.title,
            snoozedCount: snapshot.snoozedCards.count,
            isFilterActive: settings.filterMode != .priorityAll
        )

        let hasNonBotOrPinned = snapshot.cards.contains { $0.isPinned || $0.highestPriority != .bot }
        var mainCards: [BoardCardViewState] = []
        var botTickerCards: [BoardCardViewState] = []

        for card in snapshot.cards {
            let latest = card.messages.first
            let cardState = BoardCardViewState(
                id: card.id,
                title: card.title,
                priority: card.highestPriority,
                isPinned: card.isPinned,
                sender: latest?.sender,
                body: latest?.cleanBody ?? "",
                attachment: latest?.attachment,
                relativeTimeText: "방금",
                visualDecayAlpha: 1.0,
                unreadCount: card.messages.count,
                accessibilityLabel: "\(card.title) 알림 \(card.messages.count)건"
            )
            if hasNonBotOrPinned && !card.isPinned && card.highestPriority == .bot {
                botTickerCards.append(cardState)
            } else {
                mainCards.append(cardState)
            }
        }

        let ticker = botTickerCards.isEmpty ? nil : BotTickerViewState(cards: botTickerCards)
        let isStandby = snapshot.cards.isEmpty
        return BoardViewState(
            header: header,
            mainCards: mainCards,
            botTicker: ticker,
            isStandby: isStandby,
            isDimStandby: isStandby && settings.dimStandbyMode,
            standbyDailySummary: snapshot.dailyHandledCount > 0 ? "오늘 확인한 알림 \(snapshot.dailyHandledCount)건" : nil
        )
    }
}

public struct BannerPresenter: BannerPresenterProtocol {
    public init() {}

    public func buildViewState(
        notification: DoorayNotification,
        settings: SettingsSnapshot
    ) -> BannerViewState {
        BannerViewState(
            notificationId: notification.id,
            title: notification.title,
            sender: notification.sender,
            body: notification.cleanBody,
            priority: notification.priority,
            attachment: notification.attachment,
            accessibilityLabel: "\(notification.title): \(notification.cleanBody)",
            displayDuration: settings.toastDuration
        )
    }
}
