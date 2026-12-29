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
    public let summaryText: String?
    public let summaryActionTag: String?
    public let isSummarizing: Bool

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
        accessibilityLabel: String,
        summaryText: String? = nil,
        summaryActionTag: String? = nil,
        isSummarizing: Bool = false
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
        self.summaryText = summaryText
        self.summaryActionTag = summaryActionTag
        self.isSummarizing = isSummarizing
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
    public let connectionStatusText: String
    public let isConnectionWarning: Bool
    public let pauseStatusText: String?
    public let undoTitle: String?
    public let snoozedCount: Int
    public let isFilterActive: Bool

    public init(
        roomCount: Int,
        highPriorityCount: Int,
        boardWidth: Double,
        connectionStatus: ServerConnectionStatus,
        pauseStatusText: String?,
        undoTitle: String?,
        snoozedCount: Int,
        isFilterActive: Bool
    ) {
        self.roomCountText = "대화방 \(roomCount)개"
        self.highPriorityText = highPriorityCount > 0 ? "중요 \(highPriorityCount)건" : nil
        self.compactness = HeaderLayoutCompactness.forWidth(boardWidth)
        self.isUltraNarrow = boardWidth < 760
        self.connectionStatusText = connectionStatus.menuDescription
        self.isConnectionWarning = connectionStatus.needsAttention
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

// MARK: - Frozen Presenter Protocols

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
