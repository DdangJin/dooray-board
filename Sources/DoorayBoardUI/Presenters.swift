import DoorayBoardCore
import Foundation

extension SettingsSnapshot {
    // Window sharing restrictions alone cannot exclude content from modern capture APIs.
    public var masksNotificationContent: Bool { privacyModeEnabled || hideFromScreenSharing }
}

enum ConversationLabel {
    static func title(_ title: String, thread: ThreadIdentity?, masked: Bool) -> String {
        if masked, let thread {
            return ChannelTitleMatcher.displayTitle(thread.parentRoom)
        }
        return ChannelTitleMatcher.displayTitle(title, hidingThreadTopic: masked)
    }
}

enum VIPActionLabel {
    static func title(title: String, thread: ThreadIdentity?, settings: SettingsSnapshot) -> String {
        let explicit = settings.hasExplicitVIPRule(title: title, thread: thread)
        if let thread, settings.isVIPChannel(title: thread.parentRoom) {
            return explicit ? "글타래 VIP 해제 (부모방 VIP 유지)" : "글타래 VIP 별도 지정 (부모방 VIP 적용 중)"
        }
        return explicit ? "VIP 해제" : "VIP 지정"
    }
}

extension DoorayNotification {
    /// The one line that stands for the message. A change outranks the attachment title that otherwise leads.
    var leadingText: String { revision == nil ? attachment?.title ?? cleanBody : annotatedBody }
}

enum MessageCopy {
    static func conversation(_ messages: some Sequence<DoorayNotification>, title: String, calendar: Calendar) -> String {
        var result = "[\(ChannelTitleMatcher.displayTitle(title))]"
        for message in messages {
            let time = message.isTest ? "테스트" : BoardFormatters.formatTime(message.deliveredDate, calendar: calendar)
            result += "\n(\(time)) "
            if let sender = message.sender, !sender.isEmpty { result += "\(sender): " }
            result += message.annotatedBody
            var needsBreak = !message.annotatedBody.isEmpty
            if let title = message.attachment?.title, !title.isEmpty {
                if needsBreak { result += "\n" }
                result += title
                needsBreak = true
            }
            if let text = message.attachment?.text, !text.isEmpty {
                if needsBreak { result += "\n" }
                result += text
            }
        }
        return result
    }

    static func text(for message: DoorayNotification, conversationTitle: String) -> String {
        var header = "[\(ChannelTitleMatcher.displayTitle(conversationTitle))]"
        if let sender = message.sender, !sender.isEmpty {
            header += " \(sender)"
            if !message.annotatedBody.isEmpty { header += ":" }
        }
        if !message.annotatedBody.isEmpty { header += " \(message.annotatedBody)" }
        if let title = message.attachment?.title, !title.isEmpty { header += "\n\(title)" }
        if let text = message.attachment?.text, !text.isEmpty { header += "\n\(text)" }
        return header
    }
}

public struct DefaultBoardPresenter: BoardPresenterProtocol {
    public init() {}

    public func buildViewState(
        snapshot: BoardSnapshot,
        settings: SettingsSnapshot,
        boardWidth: Double,
        now: Date,
        calendar: Calendar,
        motionInput: AccessibilityMotionInput
    ) -> BoardViewState {
        let highMessageCount = snapshot.cards.reduce(0) { $0 + $1.highPriorityMessageCount }
        let header = BoardHeaderViewState(
            roomCount: snapshot.cards.count,
            highPriorityCount: highMessageCount,
            boardWidth: boardWidth,
            connectionStatus: snapshot.connectionStatus,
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
            let latestDate = card.latestDate ?? now
            let relativeTimeText = BoardTimeAndDecay.formatRelativeTime(
                from: latestDate,
                now: now,
                calendar: calendar
            )
            let decayAlpha = BoardTimeAndDecay.visualDecayAlpha(
                latestDate: card.latestDate,
                isPinned: card.isPinned,
                highestPriority: card.highestPriority,
                isHovered: false,
                increaseContrast: motionInput.increaseContrast,
                now: now
            )
            let cardState = BoardCardViewState(
                id: card.id,
                title: card.title,
                priority: card.highestPriority,
                isPinned: card.isPinned,
                sender: latest?.sender,
                body: latest?.annotatedBody ?? "",
                attachment: latest?.attachment,
                relativeTimeText: relativeTimeText,
                visualDecayAlpha: decayAlpha,
                unreadCount: card.totalMessageCount,
                accessibilityLabel: Self.cardAccessibilitySummary(for: card, privacyModeEnabled: settings.masksNotificationContent),
                summaryText: card.summaryText,
                summaryActionTag: card.summaryActionTag,
                isSummarizing: card.isSummarizing
            )
            if hasNonBotOrPinned && !card.isPinned && card.highestPriority == .bot {
                botTickerCards.append(cardState)
            } else {
                mainCards.append(cardState)
            }
        }

        let ticker = botTickerCards.isEmpty ? nil : BotTickerViewState(cards: botTickerCards)
        let isStandby = snapshot.cards.isEmpty
        let isDimStandby = isStandby && (
            settings.dimStandbyMode
                || settings.isQuietHoursActive(at: now, calendar: calendar)
                || settings.isFocusSyncPauseActive(at: now)
        )
        let summary: String?
        if snapshot.dailyHandledCount > 0 {
            if let lastAt = snapshot.lastHandledAt {
                summary = "오늘 확인한 알림 \(snapshot.dailyHandledCount)건 · 마지막 \(BoardFormatters.formatTime(lastAt, calendar: calendar))"
            } else {
                summary = "오늘 확인한 알림 \(snapshot.dailyHandledCount)건"
            }
        } else {
            summary = nil
        }

        let pixelShiftOffset = OLEDPixelShift.offset(
            isDimStandby: isDimStandby,
            at: now,
            motionInput: motionInput
        )

        return BoardViewState(
            header: header,
            mainCards: mainCards,
            botTicker: ticker,
            isStandby: isStandby,
            isDimStandby: isDimStandby,
            standbyDailySummary: summary,
            pixelShiftOffset: pixelShiftOffset
        )
    }

    public static func cardAccessibilitySummary(
        for card: ChannelCard,
        privacyModeEnabled: Bool = false
    ) -> String {
        let prioLabel = card.highestPriority.badgeText ?? "일반"
        var parts: [String] = []
        if card.isPinned {
            parts.append("고정됨")
        }
        if privacyModeEnabled {
            if let threadParts = card.threadComponents {
                parts.append("글타래")
                parts.append(ChannelTitleMatcher.displayTitle(threadParts.parentRoom))
            } else {
                parts.append(ChannelTitleMatcher.displayTitle(card.title, hidingThreadTopic: true))
            }
            parts.append("\(prioLabel) 알림 \(card.totalMessageCount)건")
            parts.append("내용 가림 적용됨")
            return parts.joined(separator: ", ")
        }
        if let threadParts = card.threadComponents {
            parts.append("글타래")
            parts.append(ChannelTitleMatcher.displayTitle(threadParts.parentRoom))
            parts.append(ChannelTitleMatcher.displayTitle(threadParts.threadTopic))
        } else {
            parts.append(ChannelTitleMatcher.displayTitle(card.title))
        }
        parts.append("\(prioLabel) 알림 \(card.totalMessageCount)건")
        let latest = card.messages.first
        let snippetRaw = latest?.leadingText ?? ""
        let snippet = snippetRaw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = latest?.sender?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let sender, !sender.isEmpty {
            parts.append(snippet.isEmpty ? sender : String("\(sender): \(snippet)".prefix(96)))
        } else if !snippet.isEmpty {
            parts.append(String(snippet.prefix(80)))
        }
        if let summary = card.summaryText?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            parts.append("요약: \(summary)")
        }
        return parts.joined(separator: ", ")
    }
}

public struct DefaultBannerPresenter: BannerPresenterProtocol {
    public init() {}

    public func buildViewState(
        notification: DoorayNotification,
        settings: SettingsSnapshot
    ) -> BannerViewState {
        BannerViewState(
            notificationId: notification.id,
            title: notification.title,
            sender: notification.sender,
            body: notification.annotatedBody,
            priority: notification.priority,
            attachment: notification.attachment,
            accessibilityLabel: Self.accessibilitySummary(
                for: notification,
                privacyModeEnabled: settings.masksNotificationContent
            ),
            displayDuration: settings.toastDuration
        )
    }

    public static func accessibilitySummary(
        for notification: DoorayNotification,
        privacyModeEnabled: Bool = false
    ) -> String {
        if privacyModeEnabled {
            if let threadParts = notification.threadComponents {
                return "글타래, \(ChannelTitleMatcher.displayTitle(threadParts.parentRoom)), 새 알림, 내용 가림 적용됨"
            }
            return "\(ChannelTitleMatcher.displayTitle(notification.title, hidingThreadTopic: true)), 새 알림, 내용 가림 적용됨"
        }
        let titlePart: String
        if let threadParts = notification.threadComponents {
            titlePart = "글타래, \(ChannelTitleMatcher.displayTitle(threadParts.parentRoom)), \(ChannelTitleMatcher.displayTitle(threadParts.threadTopic))"
        } else {
            titlePart = ChannelTitleMatcher.displayTitle(notification.title)
        }
        let bodyText: String
        if let sender = notification.sender, !sender.isEmpty {
            bodyText = notification.annotatedBody.isEmpty ? sender : "\(sender): \(notification.annotatedBody)"
        } else {
            bodyText = notification.annotatedBody
        }
        let attSummaryPart = notification.attachment?.title.map { " · \($0)" } ?? ""
        return bodyText.isEmpty
            ? "\(titlePart)\(attSummaryPart)"
            : "\(titlePart), \(bodyText)\(attSummaryPart)"
    }
}
