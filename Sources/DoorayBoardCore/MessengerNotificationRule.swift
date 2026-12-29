import Foundation

/// Decides whether Dooray Messenger would show a notification for a message.
///
/// The board starts from server messages, so it applies the same conditions itself instead of waiting for macOS.
public enum MessengerNotificationRule {
    public enum Setting: Equatable, Sendable {
        case on, off
        /// The setting has not been read, or belongs to a room the directory does not list.
        case unknown
    }

    /// The hours in which Messenger notifies, in this Mac's time zone.
    public struct ReceiveWindow: Equatable, Sendable {
        /// Minutes since midnight, both ends included. An end before its start never matches.
        public struct Span: Equatable, Sendable {
            public let startMinute: Int
            public let endMinute: Int

            public init(startMinute: Int, endMinute: Int) {
                self.startMinute = startMinute
                self.endMinute = endMinute
            }
        }

        public enum Schedule: Equatable, Sendable {
            case daily(Span)
            case weekdays(Span)
            /// Keyed by `Calendar` weekday, from 1 (Sunday) to 7 (Saturday). A missing day is silent.
            case custom([Int: Span])
        }

        public let schedule: Schedule

        public init(schedule: Schedule) {
            self.schedule = schedule
        }

        func contains(_ date: Date, calendar: Calendar) -> Bool {
            let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
            guard let weekday = parts.weekday, let hour = parts.hour, let minute = parts.minute else { return true }
            let span: Span?
            switch schedule {
            case .daily(let everyDay): span = everyDay
            case .weekdays(let workday): span = (2...6).contains(weekday) ? workday : nil
            case .custom(let days): span = days[weekday]
            }
            guard let span else { return false }
            let now = hour * 60 + minute
            return span.startMinute <= now && now <= span.endMinute
        }
    }

    /// What a notification may reveal.
    public enum ContentVisibility: Equatable, Sendable {
        case everything
        /// The room and the sender, but not what was written.
        case senderOnly
        /// Only that a message arrived.
        case nothing
    }

    public struct Account: Equatable, Sendable {
        public var desktopNotifications: Setting
        public var contentVisibility: ContentVisibility
        /// `nil` allows notifications at any time.
        public var receiveWindow: ReceiveWindow?

        public init(desktopNotifications: Setting, contentVisibility: ContentVisibility = .everything, receiveWindow: ReceiveWindow? = nil) {
            self.desktopNotifications = desktopNotifications
            self.contentVisibility = contentVisibility
            self.receiveWindow = receiveWindow
        }
    }

    public struct Message: Equatable, Sendable {
        public var isOwn: Bool
        public var isSystem: Bool
        public var isReasoning: Bool
        public var hasContent: Bool
        public var mentionsViewer: Bool

        public init(
            isOwn: Bool = false, isSystem: Bool = false, isReasoning: Bool = false, hasContent: Bool = true,
            mentionsViewer: Bool = false
        ) {
            self.isOwn = isOwn
            self.isSystem = isSystem
            self.isReasoning = isReasoning
            self.hasContent = hasContent
            self.mentionsViewer = mentionsViewer
        }
    }

    public enum Conversation: Equatable, Sendable {
        case room(notification: Setting, isDirect: Bool = false)
        case thread(isFollowing: Bool, parentNotification: Setting)
    }

    /// Declared in the order in which the conditions are checked.
    public enum Suppression: String, Sendable {
        case ownMessage, systemMessage, reasoning, empty, notificationsOff, roomOff, settingUnknown, notFollowing, outsideReceiveTime
    }

    /// The first condition that keeps Messenger silent, or `nil` if it notifies.
    ///
    /// Without a group room's setting, only a mention is shown: most rooms are silent, and showing them all would bury the rest.
    public static func suppression(
        of message: Message, in conversation: Conversation, account: Account?, now: Date, calendar: Calendar
    ) -> Suppression? {
        if message.isOwn { return .ownMessage }
        if message.isSystem { return .systemMessage }
        if message.isReasoning { return .reasoning }
        if !message.hasContent { return .empty }
        if account?.desktopNotifications == .off { return .notificationsOff }
        switch conversation {
        case .room(let notification, let isDirect):
            if notification == .off { return .roomOff }
            if notification == .unknown, !isDirect, !message.mentionsViewer { return .settingUnknown }
        case .thread(let isFollowing, let parentNotification):
            if parentNotification == .off { return .roomOff }
            if !isFollowing, !message.mentionsViewer { return .notFollowing }
        }
        if account?.receiveWindow?.contains(now, calendar: calendar) == false { return .outsideReceiveTime }
        return nil
    }
}
