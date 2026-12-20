import DoorayBoardCore
import Foundation

extension BannerPanel {
    func makeSummaryInput() -> ChannelCard? {
        guard canExpand, isVisible, !isSpaceHidden, !awaitingPresentation,
              let latest = displayMessages.last, !latest.isTest else { return nil }
        var messages: [DoorayNotification] = []
        for message in displayMessages.reversed() where !message.isTest {
            let body = message.hasMediaPlaceholder ? nil : Self.summaryText(message.cleanBody)
            let title = Self.summaryText(message.attachment?.title)
            let text = Self.summaryText(message.attachment?.text)
            guard body != nil || title != nil || text != nil else { continue }
            let attachment = title == nil && text == nil ? nil : NotificationAttachment(
                title: title, text: text, titleLink: nil, colorHex: nil
            )
            messages.append(DoorayNotification(
                id: message.id, recId: message.recId, title: CardSummaryPolicy.sanitizeForPrompt(message.title),
                subtitle: nil, body: body ?? "", sender: message.sender.map(CardSummaryPolicy.sanitizeForPrompt),
                priority: message.priority, deliveredDate: message.deliveredDate, isTest: false,
                channelId: message.channelId, attachment: attachment, repeatCount: message.repeatCount
            ))
            if messages.count == 6 { break }
        }
        let card = ChannelCard(id: summaryCardID, channelId: latest.thread?.channelId ?? latest.channelId,
                               title: CardSummaryPolicy.sanitizeForPrompt(latest.title), messages: messages)
        return CardSummaryPolicy.shouldSummarize(card) ? card : nil
    }

    private static func summaryText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = CardSummaryPolicy.sanitizeForPrompt(raw)
        guard text != "[링크]", MediaKind(body: text) == nil,
              !CardSummaryPolicy.isTrivialAcknowledgment(text) else { return nil }
        return text
    }
}
