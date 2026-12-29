import DoorayBoardCore
import Foundation

/// Builds the notification for a server message, for rooms and threads alike.
enum ServerMessageFactory {
    struct Scope: Sendable {
        let tenantHost: String?
        let accountGeneration: UInt64?
        let tenantDiscriminator: String?
    }

    /// - Parameter isDirect: True only for a one-to-one room whose message was not sent by the viewer.
    static func notification(
        for entry: DoorayChannelLogEntry, title: String, thread: ThreadIdentity?, isDirect: Bool,
        viewerId: String?, sender: String?, mentionRule: MentionRule, scope: Scope
    ) -> DoorayNotification {
        let body = entry.displayText
        var notification = NotificationClassifier.makeNotification(
            recId: 0, title: title, subtitle: nil, body: body, deliveredDate: entry.sentAt, isTest: false,
            channelId: entry.channelId, attachment: entry.attachment, rule: mentionRule, explicitSender: sender,
            inferSenderFromBody: false, thread: thread, channelLogId: entry.channelLogId, channelSeq: entry.seq,
            originalBody: entry.rawText
        )
        if isDirect {
            notification.hasVerifiedDirectOpponent = true
            if notification.priority != .mention { notification.priority = .dm }
        }
        if let viewerId, entry.mentionedMemberIds.contains(viewerId) {
            notification.hasDirectMemberMention = true
            notification.priority = .mention
        }
        notification.tenantHost = scope.tenantHost
        notification.roomReadAccountGeneration = scope.accountGeneration
        notification.tenantDiscriminator = scope.tenantDiscriminator
        notification.isCaptionedPhoto = entry.isImageFile && body == entry.text
        return notification
    }
}
