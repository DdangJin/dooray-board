import DoorayBoardCore
import Foundation

/// Builds the notification for a server message, for rooms and threads alike.
enum ServerMessageFactory {
    struct Scope: Sendable {
        let tenantHost: String?
        let accountGeneration: UInt64?
        let accountDiscriminator: String?
    }

    static func redacted(_ item: DoorayNotification, visibility: MessengerNotificationRule.ContentVisibility) -> DoorayNotification {
        var result = item
        result.restrictContent(to: visibility)
        return result
    }

    /// - Parameter isDirect: True only for a one-to-one room whose message was not sent by the viewer.
    static func notification(
        for entry: DoorayChannelLogEntry, title: String, thread: ThreadIdentity?, isDirect: Bool,
        viewerId: String?, sender: String?, mentionRule: MentionRule, scope: Scope,
        visibility: MessengerNotificationRule.ContentVisibility = .everything, isBotRoom: Bool = false
    ) -> DoorayNotification {
        let directMention = viewerId.map(entry.mentionedMemberIds.contains) ?? false
        // Hidden content only matters while keyword classification is still undecided.
        let needsContent = visibility == .everything || (!directMention && (!mentionRule.keywords.isEmpty || mentionRule.includeChannelMention))
        let body = needsContent ? entry.displayText : ""
        let kind: MessageKind = isBotRoom || entry.isBotMessage ? .bot : (isDirect && thread == nil ? .dm : .group)
        var notification = NotificationClassifier.makeNotification(
            title: title, subtitle: nil, body: body, deliveredDate: entry.sentAt, isTest: false,
            channelId: entry.channelId, attachment: needsContent ? entry.attachment : nil, rule: mentionRule,
            explicitSender: sender, thread: thread, channelSeq: entry.seq,
            originalBody: entry.rawText, messageKind: kind, mediaKind: entry.mediaKind, botSenderID: entry.senderId
        )
        if entry.fileName != nil, entry.text.isEmpty { notification.cleanBody = body }
        if needsContent { notification.forwardedFrom = entry.forward?.origin }
        if directMention {
            notification.hasDirectMemberMention = true
            notification.priority = .mention
        }
        notification.tenantHost = scope.tenantHost
        notification.roomReadAccountGeneration = scope.accountGeneration
        notification.accountDiscriminator = scope.accountDiscriminator
        notification.isCaptionedPhoto = entry.isImageFile && body == entry.text
        notification.restrictContent(to: visibility)
        return notification
    }
}
