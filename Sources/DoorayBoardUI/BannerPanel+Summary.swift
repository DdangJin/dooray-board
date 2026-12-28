import DoorayBoardCore
import Foundation

extension BannerPanel {
    func makeSummaryInput() -> ChannelCard? {
        guard canExpand, isVisible, !isSpaceHidden, !awaitingPresentation,
              let latest = displayMessages.last, !latest.isTest else { return nil }
        var messages: [DoorayNotification] = []
        for message in displayMessages.reversed() where !message.isTest {
            let body = message.hasMediaPlaceholder ? nil : Self.summaryText(message.currentBody, isCaption: message.isCaptionedPhoto)
            let title = Self.summaryText(message.attachment?.title)
            let text = Self.summaryText(message.attachment?.text)
            guard body != nil || title != nil || text != nil else { continue }
            let attachment = title == nil && text == nil ? nil : NotificationAttachment(
                title: title, text: text, titleLink: nil, colorHex: nil
            )
            var input = DoorayNotification(
                id: message.id, recId: message.recId, title: CardSummaryPolicy.sanitizeForPrompt(message.title),
                subtitle: nil, body: body ?? "", sender: message.sender.map(CardSummaryPolicy.sanitizeForPrompt),
                priority: message.priority, deliveredDate: message.deliveredDate, isTest: false,
                channelId: message.channelId, attachment: attachment, repeatCount: message.repeatCount
            )
            input.isCaptionedPhoto = message.isCaptionedPhoto
            if message.revision?.isDeleted == true { input.revision = MessageRevision(isDeleted: true) }
            messages.append(input)
            if messages.count == 6 { break }
        }
        let card = ChannelCard(id: summaryCardID, channelId: latest.thread?.channelId ?? latest.channelId,
                               title: CardSummaryPolicy.sanitizeForPrompt(latest.title), messages: messages)
        return CardSummaryPolicy.shouldSummarize(card) ? card : nil
    }

    // Compare against the displayed result's sources, not a newer pending request.
    func canKeepSummary(from previous: ChannelCard?) -> Bool {
        guard let previous, let current = makeSummaryInput(),
              current.channelId == previous.channelId, current.title == previous.title else { return false }
        let oldMessages = previous.messages
        let newMessages = current.messages
        guard oldMessages.count == newMessages.count else { return false }

        func didNotShrink(_ old: String?, _ new: String?) -> Bool {
            old == new || (old?.count ?? 0) <= (new?.count ?? 0)
        }
        return zip(oldMessages, newMessages).allSatisfy { old, new in
            old.id == new.id && old.channelId == new.channelId
                && old.title == new.title && old.sender == new.sender && old.priority == new.priority
                && old.revision == new.revision && old.repeatCount <= new.repeatCount && didNotShrink(old.cleanBody, new.cleanBody)
                && didNotShrink(old.attachment?.title, new.attachment?.title)
                && didNotShrink(old.attachment?.text, new.attachment?.text)
        }
    }

    private static func summaryText(_ raw: String?, isCaption: Bool = false) -> String? {
        guard let raw else { return nil }
        let text = CardSummaryPolicy.sanitizeForPrompt(raw)
        guard !CardSummaryPolicy.isLinkOnlyPromptText(text), isCaption || MediaKind(body: text) == nil,
              !CardSummaryPolicy.isTrivialAcknowledgment(text) else { return nil }
        return text
    }
}
