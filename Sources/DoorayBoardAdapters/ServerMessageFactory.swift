import DoorayBoardCore
import Foundation

/// Builds the notification for a server message, for rooms and threads alike.
enum ServerMessageFactory {
    struct Scope: Sendable {
        let tenantHost: String?
        let accountGeneration: UInt64?
        let tenantDiscriminator: String?
        let accountDiscriminator: String?
    }

    // The wording Messenger uses in place of hidden text.
    private static let hiddenMessage = "새 메시지가 도착했습니다."
    private static let hiddenReply = "새 댓글이 도착했습니다."
    private static let hiddenTitle = "Dooray! Messenger"

    /// - Parameter isDirect: True only for a one-to-one room whose message was not sent by the viewer.
    static func notification(
        for entry: DoorayChannelLogEntry, title: String, thread: ThreadIdentity?, isDirect: Bool,
        viewerId: String?, sender: String?, mentionRule: MentionRule, scope: Scope,
        visibility: MessengerNotificationRule.ContentVisibility = .everything
    ) -> DoorayNotification {
        let isHidden = visibility != .everything
        let hidesNames = visibility == .nothing
        let body = isHidden ? (thread == nil ? hiddenMessage : hiddenReply) : entry.displayText
        var notification = NotificationClassifier.makeNotification(
            title: hidesNames ? hiddenTitle : title, subtitle: nil, body: body, deliveredDate: entry.sentAt, isTest: false,
            channelId: entry.channelId, attachment: isHidden ? nil : entry.attachment, rule: mentionRule,
            explicitSender: hidesNames ? nil : sender, inferSenderFromBody: false,
            thread: hidesNames ? thread.map(withoutNames) : thread, channelSeq: entry.seq,
            originalBody: isHidden ? nil : entry.rawText
        )
        if isDirect {
            notification.hasVerifiedDirectOpponent = true
            if notification.priority != .mention { notification.priority = .dm }
        } else if notification.priority == .dm {
            // The classifier takes a message without a sender for a direct one, but the server names the room's kind.
            notification.priority = entry.isBotMessage ? .bot : .group
        }
        if let viewerId, entry.mentionedMemberIds.contains(viewerId) {
            notification.hasDirectMemberMention = true
            notification.priority = .mention
        }
        notification.tenantHost = scope.tenantHost
        notification.roomReadAccountGeneration = scope.accountGeneration
        notification.tenantDiscriminator = scope.tenantDiscriminator
        notification.accountDiscriminator = scope.accountDiscriminator
        notification.isCaptionedPhoto = !isHidden && entry.isImageFile && body == entry.text
        return notification
    }

    private static func withoutNames(_ thread: ThreadIdentity) -> ThreadIdentity {
        ThreadIdentity(channelId: thread.channelId, parentChannelId: thread.parentChannelId, parentRoom: hiddenTitle, topic: "글타래")
    }
}
