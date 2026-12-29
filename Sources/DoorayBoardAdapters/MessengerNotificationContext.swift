import DoorayBoardCore
import Foundation

/// The Messenger notification settings of the connected account, shared by the room and thread watchers.
///
/// Room settings come from the room directory, so a thread can only learn its parent's setting here.
public final class MessengerNotificationContext: @unchecked Sendable {
    private struct Owner: Equatable {
        let tenantHost: String
        let accountGeneration: UInt64
    }

    private let lock = NSLock()
    private var owner: Owner?
    private var rooms: [String: MessengerNotificationRule.Setting] = [:]
    private var account: MessengerNotificationRule.Account?

    public init() {}

    func replace(
        rooms: [String: MessengerNotificationRule.Setting], account: MessengerNotificationRule.Account?,
        tenantHost: String, accountGeneration: UInt64
    ) {
        lock.withLock {
            owner = Owner(tenantHost: tenantHost, accountGeneration: accountGeneration)
            self.rooms = rooms
            self.account = account
        }
    }

    func clear() {
        lock.withLock {
            owner = nil
            rooms.removeAll()
            account = nil
        }
    }

    func roomNotification(
        _ channelId: String?, tenantHost: String?, accountGeneration: UInt64?
    ) -> MessengerNotificationRule.Setting {
        lock.withLock {
            guard let channelId, isOwnedLocked(by: tenantHost, accountGeneration) else { return .unknown }
            return rooms[channelId] ?? .unknown
        }
    }

    func account(tenantHost: String?, accountGeneration: UInt64?) -> MessengerNotificationRule.Account? {
        lock.withLock { isOwnedLocked(by: tenantHost, accountGeneration) ? account : nil }
    }

    private func isOwnedLocked(by tenantHost: String?, _ accountGeneration: UInt64?) -> Bool {
        guard let owner else { return false }
        return owner.tenantHost == tenantHost && owner.accountGeneration == accountGeneration
    }
}

extension MessengerNotificationRule.Setting {
    /// Messenger notifies only for `loud`; it treats every other value, or none, as off.
    init(wireValue: String?) {
        self = wireValue == "loud" ? .on : .off
    }
}

extension MessengerNotificationRule.ContentVisibility {
    init(wireValue: String?) {
        self = switch wireValue {
        case nil, "ALL": .everything
        case "SENDER": .senderOnly
        // An unknown restriction must not reveal more than the user allowed.
        default: .nothing
        }
    }
}

extension MessengerNotificationRule.Message {
    init(_ entry: DoorayChannelLogEntry, viewerId: String?) {
        self.init(
            isOwn: viewerId != nil && entry.senderId == viewerId, isSystem: entry.isSystemEvent, isReasoning: entry.isReasoning,
            hasContent: !entry.displayText.isEmpty || entry.attachment != nil,
            mentionsViewer: viewerId.map(entry.mentionedMemberIds.contains) == true
        )
    }
}

extension MessengerNotificationRule.Account {
    /// Reads the `contents` of the member preferences.
    init?(preferences: [String: Any]) {
        guard let rows = preferences["contents"] as? [[String: Any]] else { return nil }
        func value(of category: String) -> String? {
            let row = rows.first { $0["category"] as? String == category }
            return (row?["value"] as? [String: Any])?[category] as? String
        }
        self.init(
            desktopNotifications: .init(wireValue: value(of: "notification")),
            contentVisibility: .init(wireValue: value(of: "notificationRange"))
        )
    }
}

extension MessengerNotificationRule.ReceiveWindow {
    private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

    /// Reads the `content` of the receive-time setting. `nil` allows notifications at any time.
    init?(setting: [String: Any]) {
        guard let value = setting["value"] as? [String: Any], value["enabled"] as? Bool == true else { return nil }
        let schedule: Schedule
        switch value["type"] as? String {
        case "daily":
            guard let span = Self.span(value["daily"]) else { return nil }
            schedule = .daily(span)
        case "weekday":
            guard let span = Self.span(value["weekday"]) else { return nil }
            schedule = .weekdays(span)
        case "custom":
            guard let days = value["custom"] as? [String: Any] else { return nil }
            schedule = .custom(Self.weekdays.enumerated().reduce(into: [:]) { spans, day in
                spans[day.offset + 1] = Self.span(days[day.element])
            })
        default:
            return nil
        }
        self.init(schedule: schedule)
    }

    private static func span(_ value: Any?) -> Span? {
        guard let value = value as? [String: Any], let start = minute(value["start"]), let end = minute(value["end"]) else { return nil }
        return Span(startMinute: start, endMinute: end)
    }

    private static func minute(_ value: Any?) -> Int? {
        let parts = (value as? String)?.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        guard let parts, parts.count >= 2, let hour = parts[0], let minute = parts[1],
              (0...24).contains(hour), (0...59).contains(minute) else { return nil }
        return hour * 60 + minute
    }
}
