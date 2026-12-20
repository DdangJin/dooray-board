import Foundation

// MARK: - Application Constants

public enum AppConstants {
    public static let bundleID = "io.github.ddangjin.dooray-board"
    public static let appVersion = "1.15.0"
    public static let doorayBundleID = "com.dooray.messenger"
    public static let doorayAppPath = "/Applications/Dooray Messenger.app"

    public static let testNotificationName = "io.github.ddangjin.dooray-board.test"
    public static let clearNotificationName = "io.github.ddangjin.dooray-board.clear"
    public static let simulateReadNotificationName = "io.github.ddangjin.dooray-board.simulate-read"
    public static let remoteControlNotificationName = "io.github.ddangjin.dooray-board.remote-control"

    public static let readSuppressionWindowSeconds: TimeInterval = 1.5
    public static let doorayThreadsOverviewChannelId = "1000000000000000001"

    // Relative paths inside the user's home directory (resolved by Adapters).
    public static let doorayConfigRelativePath = "Library/Application Support/Dooray Messenger/config.json"
    public static let doorayCookieDBRelativePath = "Library/Application Support/Dooray Messenger/Cookies"
    public static let doorayLogDirRelativePath = "Library/Logs/Dooray Messenger"
    public static let doorayLogFileRelativePath = "Library/Logs/Dooray Messenger/log.log"
    public static let userNotedDBDirRelativePath = "Library/Group Containers/group.com.apple.usernoted/db2"
    public static let userNotedDBRelativePath = "Library/Group Containers/group.com.apple.usernoted/db2/db"
    public static let dndDirRelativePath = "Library/DoNotDisturb/DB"
    public static let dndAssertionsRelativePath = "Library/DoNotDisturb/DB/Assertions.json"
    public static let appLogFileRelativePath = "Library/Logs/dooray-board.log"
}

// MARK: - Priority & Colors

public enum PriorityTier: Int, Comparable, Sendable, CaseIterable {
    case mention = 0
    case dm = 1
    case group = 2
    case bot = 3

    public static func < (lhs: PriorityTier, rhs: PriorityTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var isHighPriority: Bool {
        self == .mention || self == .dm
    }

    public var badgeText: String? {
        switch self {
        case .mention: return "@멘션"
        case .dm: return "DM"
        case .group: return nil
        case .bot: return "BOT"
        }
    }

    public var logLabel: String {
        switch self {
        case .mention: return "mention"
        case .dm: return "dm"
        case .group: return "group"
        case .bot: return "bot"
        }
    }
}

public struct RGBColor: Equatable, Sendable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }
}

public enum DoorayColorParser {
    public static let defaultAccent = RGBColor(red: 0.416, green: 0.490, blue: 0.816, alpha: 1.0) // #6a7dd0

    private static let namedColors: [String: RGBColor] = [
        "red": RGBColor(red: 1.0, green: 0.271, blue: 0.227),
        "danger": RGBColor(red: 1.0, green: 0.271, blue: 0.227),
        "orange": RGBColor(red: 1.0, green: 0.624, blue: 0.039),
        "warning": RGBColor(red: 1.0, green: 0.624, blue: 0.039),
        "yellow": RGBColor(red: 1.0, green: 0.839, blue: 0.039),
        "green": RGBColor(red: 0.196, green: 0.843, blue: 0.294),
        "good": RGBColor(red: 0.196, green: 0.843, blue: 0.294),
        "blue": RGBColor(red: 0.039, green: 0.518, blue: 1.0),
        "info": RGBColor(red: 0.039, green: 0.518, blue: 1.0),
        "purple": RGBColor(red: 0.749, green: 0.353, blue: 0.949),
        "gray": RGBColor(red: 0.557, green: 0.557, blue: 0.576),
        "grey": RGBColor(red: 0.557, green: 0.557, blue: 0.576),
    ]

    public static func parse(_ raw: String?) -> RGBColor {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return defaultAccent
        }
        if let named = namedColors[trimmed.lowercased()] {
            return named
        }
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, let value = UInt64(hex, radix: 16) else {
            return defaultAccent
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return RGBColor(red: r, green: g, blue: b, alpha: 1.0)
    }
}

// MARK: - Notifications, Channel Cards & Snooze

public struct NotificationAttachment: Equatable, Sendable {
    public let title: String?
    public let text: String?
    public let titleLink: String?
    public let colorHex: String?
    public let extraCount: Int
    public let extraSearchableText: String?
    public let previewData: Data?

    public init(
        title: String?,
        text: String?,
        titleLink: String?,
        colorHex: String?,
        extraCount: Int = 0,
        extraSearchableText: String? = nil,
        previewData: Data? = nil
    ) {
        self.title = title
        self.text = text
        self.titleLink = titleLink
        self.colorHex = colorHex
        self.extraCount = extraCount
        self.extraSearchableText = extraSearchableText
        self.previewData = previewData
    }

    public var hasContent: Bool {
        previewData != nil || !(title ?? "").isEmpty || !(text ?? "").isEmpty
    }

    public var validLinkURL: URL? {
        guard let raw = titleLink,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }
}

public enum MediaKind: Sendable {
    case sticker, photo

    public init?(body: String) {
        switch body {
        case "스티커를 전송했습니다.", "스티커를 보냈습니다.", "[스티커]":
            self = .sticker
        case "이미지를 전송했습니다.", "사진을 전송했습니다.", "이미지를 보냈습니다.", "사진을 보냈습니다.", "[사진]":
            self = .photo
        default:
            guard body.hasPrefix("[사진] ") else { return nil }
            self = .photo
        }
    }
}

public struct ThreadIdentity: Equatable, Sendable {
    public let channelId: String
    public let parentChannelId: String?
    public let parentRoom: String
    public let topic: String

    public init(channelId: String, parentChannelId: String? = nil, parentRoom: String, topic: String) {
        self.channelId = channelId
        self.parentChannelId = parentChannelId
        self.parentRoom = parentRoom
        self.topic = topic
    }
}

public struct DoorayNotification: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let recId: Int64
    public let title: String
    public let subtitle: String?
    public let body: String
    public var sender: String?
    public var cleanBody: String
    public var priority: PriorityTier
    public let deliveredDate: Date
    public let isTest: Bool
    public var channelId: String?
    public var attachment: NotificationAttachment?
    public var repeatCount: Int
    public var thread: ThreadIdentity?
    public var channelLogId: String?
    public var channelSeq: Int64?

    public var mediaKind: MediaKind? { MediaKind(body: cleanBody) }

    public var threadComponents: (parentRoom: String, threadTopic: String)? {
        thread.map { ($0.parentRoom, $0.topic) }
    }

    public var isThread: Bool { thread != nil }

    public init(
        id: UUID = UUID(),
        recId: Int64,
        title: String,
        subtitle: String?,
        body: String,
        sender: String? = nil,
        cleanBody: String? = nil,
        priority: PriorityTier = .group,
        deliveredDate: Date,
        isTest: Bool,
        channelId: String? = nil,
        attachment: NotificationAttachment? = nil,
        repeatCount: Int = 1,
        thread: ThreadIdentity? = nil,
        channelLogId: String? = nil,
        channelSeq: Int64? = nil
    ) {
        self.id = id
        self.recId = recId
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.sender = sender
        self.cleanBody = cleanBody ?? body
        self.priority = priority
        self.deliveredDate = deliveredDate
        self.isTest = isTest
        self.channelId = channelId
        self.attachment = attachment
        self.repeatCount = max(1, repeatCount)
        self.thread = thread
        self.channelLogId = channelLogId
        self.channelSeq = channelSeq
    }
}

extension DoorayNotification {
    func osEnvelope(confirmedBy reply: DoorayNotification? = nil) -> MessageEnvelope {
        guard recId > 0, isThread || (reply?.recId == 0 && reply?.isThread == true) else { return .plain }
        return MessageParser.threadEnvelope(fromOSBody: body)
    }

    private var conversationChannelId: String? {
        thread?.channelId ?? channelId.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The same conversation may arrive under different titles. A known channel ID takes precedence.
    public func isSameBannerConversation(as other: DoorayNotification) -> Bool {
        isSameConversation(
            channelId: other.conversationChannelId, title: other.title, thread: other.thread, isTest: other.isTest
        )
    }

    fileprivate func isSameConversation(channelId: String?, title: String, thread: ThreadIdentity?, isTest: Bool) -> Bool {
        guard self.isTest == isTest else { return false }
        if let lhsChannel = conversationChannelId, let channelId, !channelId.isEmpty {
            return lhsChannel == channelId
        }
        guard self.thread == nil, thread == nil else { return false }
        return ChannelTitleMatcher.titlesMatch(self.title, title)
    }

    public func hasSameDeliveryIdentity(as other: DoorayNotification) -> Bool {
        deliveryIdentity(as: other) == true
    }

    /// Only missing evidence (nil), never a conflict, permits OS-to-server fallback.
    private func deliveryIdentity(as other: DoorayNotification) -> Bool? {
        guard isTest == other.isTest else { return false }
        if id == other.id || (recId > 0 && recId == other.recId) { return true }
        let isOS = recId > 0
        let otherIsOS = other.recId > 0
        guard !isTest, !isOS || !otherIsOS else { return false }

        let sameKnownChannel: Bool
        if let lhsChannel = conversationChannelId, let rhsChannel = other.conversationChannelId {
            guard lhsChannel == rhsChannel else { return false }
            sameKnownChannel = true
        } else {
            sameKnownChannel = false
        }

        let log = channelLogId.flatMap { $0.isEmpty ? nil : $0 }
        let otherLog = other.channelLogId.flatMap { $0.isEmpty ? nil : $0 }
        let seq = channelSeq.flatMap { $0 > 0 ? $0 : nil }
        let otherSeq = other.channelSeq.flatMap { $0 > 0 ? $0 : nil }
        if let seq, let otherSeq, seq != otherSeq { return false }
        if let log, let otherLog, log != otherLog { return false }
        if sameKnownChannel {
            if log != nil && log == otherLog { return true }
            if seq != nil && seq == otherSeq { return true }
        }

        guard isOS != otherIsOS,
              (isOS ? log == nil && seq == nil : otherLog == nil && otherSeq == nil) else { return false }
        return nil
    }

    public func matchesDelivery(of other: DoorayNotification, within seconds: TimeInterval = 5) -> Bool {
        deliveryMismatch(of: other, within: seconds) == nil
    }

    package func deliveryMismatch(of other: DoorayNotification, within seconds: TimeInterval) -> MessageAnomaly? {
        if let match = deliveryIdentity(as: other) { return match ? nil : .identityMismatch }
        guard abs(deliveredDate.timeIntervalSince(other.deliveredDate)) <= seconds else { return .timeMismatch }
        if conversationChannelId == nil || other.conversationChannelId == nil {
            guard ChannelTitleMatcher.completeTitlesMatch(title, other.title)
                || (thread.map {
                    ChannelTitleMatcher.matchesThreadTitleVariant(candidateTitle: title, targetTitle: other.title, thread: $0)
                } ?? false)
                || (other.thread.map {
                    ChannelTitleMatcher.matchesThreadTitleVariant(candidateTitle: other.title, targetTitle: title, thread: $0)
                } ?? false) else { return .conversationMismatch }
        }

        let lhsBody = cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhsBody = other.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhsBody.isEmpty, !rhsBody.isEmpty else { return .bodyMismatch }
        if lhsBody != rhsBody && !Self.hasEquivalentMedia(lhsBody, rhsBody) {
            let (os, server) = recId > 0 ? (self, other) : (other, self)
            guard server.recId == 0, server.isThread,
                  os.osEnvelope(confirmedBy: server).text == server.cleanBody else { return .bodyMismatch }
        }

        if let sender, let otherSender = other.sender, sender != otherSender {
            let lhs = ChannelTitleMatcher.normalize(sender)
            let rhs = ChannelTitleMatcher.normalize(otherSender)
            if !lhs.isEmpty, !rhs.isEmpty, lhs != rhs { return .senderMismatch }
        }
        return nil
    }

    /// A generic OS upload notice does not identify which of several files it belongs to.
    public func matchingDeliveryIndex(
        in candidates: [DoorayNotification], batch: [DoorayNotification] = [], within seconds: TimeInterval = 5
    ) -> Int? {
        guard let best = deliveryCandidate(in: candidates, within: seconds) else { return nil }
        let match = candidates[best]
        if batch.count > 1, isUpload, (recId > 0) != (match.recId > 0) {
            // History can contain both sources, including the candidate itself.
            guard let reverse = match.deliveryCandidate(in: batch, within: seconds, oppositeSourceOnly: true),
                  batch[reverse].id == id else { return nil }
        }
        return best
    }

    private func deliveryCandidate(
        in candidates: [DoorayNotification], within seconds: TimeInterval, oppositeSourceOnly: Bool = false
    ) -> Int? {
        var best: Int?
        var distance = TimeInterval.infinity
        var namedMatch = false
        var ambiguous = false
        for (index, other) in candidates.enumerated() {
            if oppositeSourceOnly, (recId > 0) == (other.recId > 0) { continue }
            guard matchesDelivery(of: other, within: seconds) else { continue }
            if id == other.id || (recId > 0 && recId == other.recId) { return index }
            if let channel = conversationChannelId, channel == other.conversationChannelId {
                if let seq = channelSeq, seq > 0, seq == other.channelSeq { return index }
                if let log = channelLogId, !log.isEmpty, log == other.channelLogId { return index }
            }
            if isUpload {
                let named = hasUploadName && other.hasUploadName
                if best != nil && named == namedMatch {
                    ambiguous = true
                } else if best == nil || named {
                    best = index
                    namedMatch = named
                    ambiguous = false
                }
            } else {
                let delta = abs(deliveredDate.timeIntervalSince(other.deliveredDate))
                if delta < distance {
                    distance = delta
                    best = index
                }
            }
        }
        return ambiguous ? nil : best
    }

    var hasUploadName: Bool {
        cleanBody.hasPrefix("[사진] ") || cleanBody.hasPrefix("[파일] ")
    }

    private var isUpload: Bool {
        mediaKind == .photo || Self.isFile(cleanBody)
    }

    private static func isFile(_ body: String) -> Bool {
        switch body {
        case "[파일]", "파일을 보냈습니다.", "파일을 전송했습니다.", "파일을 보냈습니다", "파일을 전송했습니다":
            return true
        default:
            return body.hasPrefix("[파일] ")
        }
    }

    private static func hasEquivalentMedia(_ lhs: String, _ rhs: String) -> Bool {
        func filenamesMatch(prefix: String) -> Bool {
            guard lhs.hasPrefix(prefix), rhs.hasPrefix(prefix) else { return true }
            return lhs.dropFirst(prefix.count) == rhs.dropFirst(prefix.count)
        }

        if let kind = MediaKind(body: lhs), kind == MediaKind(body: rhs) {
            return kind != .photo || filenamesMatch(prefix: "[사진] ")
        }
        return isFile(lhs) && isFile(rhs) && filenamesMatch(prefix: "[파일] ")
    }

}

public struct ChannelCard: Equatable, Sendable, Identifiable {
    public let id: UUID
    public var channelId: String?
    public var title: String
    public var messages: [DoorayNotification]
    public var isPinned: Bool
    public var summaryText: String?
    public var summaryActionTag: String?
    public var isSummarizing: Bool
    public var overflowMessageCount: Int
    public var isVIP: Bool

    public var thread: ThreadIdentity? { messages.first?.thread }

    public var threadComponents: (parentRoom: String, threadTopic: String)? {
        messages.first?.threadComponents
    }

    public var isThread: Bool { thread != nil }

    public func isSameConversation(as notification: DoorayNotification) -> Bool {
        guard let latest = messages.first else { return false }
        return notification.isSameConversation(
            channelId: thread?.channelId ?? channelId ?? latest.channelId,
            title: title,
            thread: thread,
            isTest: latest.isTest
        )
    }

    public var totalMessageCount: Int {
        messages.count + overflowMessageCount
    }

    public var latestDate: Date? {
        messages.first?.deliveredDate
    }

    public var highestPriority: PriorityTier {
        guard var best = messages.first?.priority else { return .group }
        for msg in messages.dropFirst() where msg.priority < best {
            best = msg.priority
        }
        return best
    }

    public var containsOnlyTest: Bool {
        !messages.isEmpty && messages.allSatisfy(\.isTest)
    }

    public init(
        id: UUID = UUID(),
        channelId: String?,
        title: String,
        messages: [DoorayNotification],
        isPinned: Bool = false,
        summaryText: String? = nil,
        summaryActionTag: String? = nil,
        isSummarizing: Bool = false,
        overflowMessageCount: Int = 0,
        isVIP: Bool = false
    ) {
        self.id = id
        self.channelId = channelId
        self.title = title
        self.messages = messages
        self.isPinned = isPinned
        self.summaryText = summaryText
        self.summaryActionTag = summaryActionTag
        self.isSummarizing = isSummarizing
        self.overflowMessageCount = max(0, overflowMessageCount)
        self.isVIP = isVIP
    }
}

public struct SnoozedCard: Equatable, Sendable, Identifiable {
    public let id: UUID
    public var card: ChannelCard
    public var wakeAt: Date

    public init(id: UUID? = nil, card: ChannelCard, wakeAt: Date) {
        self.id = id ?? card.id
        self.card = card
        self.wakeAt = wakeAt
    }
}

// MARK: - Watcher, Focus, Display & Motion Models

public enum WatcherStatus: Equatable, Sendable {
    case initializing
    case watching(appId: Int64, lastRecId: Int64)
    case appNotFound
    case permissionDenied(rc: Int32)
    case error(String)

    public var isPermissionDenied: Bool {
        if case .permissionDenied = self { return true }
        return false
    }

    public var isHealthy: Bool {
        if case .watching = self { return true }
        return false
    }

    public var menuDescription: String {
        switch self {
        case .initializing:
            return "두레이 알림 감시 초기화 중..."
        case .watching:
            return "두레이 알림 감시 중"
        case .appNotFound:
            return "두레이 앱 알림 기록 대기 중"
        case .permissionDenied(let rc):
            return "⚠️ 전체 디스크 접근 권한 필요 (rc=\(rc))"
        case .error(let msg):
            return "⚠️ 감시 오류: \(msg)"
        }
    }
}

public struct DisplayRect: Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct DisplayDescriptor: Equatable, Sendable {
    public let displayId: UInt32
    public let name: String
    public let frame: DisplayRect
    public let visibleFrame: DisplayRect
    public let isPrimary: Bool

    public init(
        displayId: UInt32,
        name: String,
        frame: DisplayRect,
        visibleFrame: DisplayRect,
        isPrimary: Bool
    ) {
        self.displayId = displayId
        self.name = name
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.isPrimary = isPrimary
    }
}

public enum ScreenMatcher {
    public static func defaultDisplayName(from displays: [DisplayDescriptor]) -> String {
        displays.dropFirst().first?.name
            ?? displays.first?.name
            ?? "Built-in Retina Display"
    }

    public static func resolveTargetDisplay(
        named targetName: String,
        preferredDisplayId: UInt32?,
        in displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        if let preferredDisplayId,
           let idMatch = displays.first(where: { $0.displayId == preferredDisplayId && $0.name == targetName }) {
            return idMatch
        }
        if let preferredDisplayId,
           let renamedIdMatch = displays.first(where: {
               $0.displayId == preferredDisplayId
                   && ($0.name.hasPrefix(targetName) || targetName.hasPrefix($0.name))
           }) {
            return renamedIdMatch
        }
        if let exact = displays.first(where: { $0.name == targetName }) {
            return exact
        }
        if let partial = displays.first(where: { $0.name.localizedCaseInsensitiveContains(targetName) }) {
            return partial
        }
        return nil
    }
}

public struct AccessibilityMotionInput: Equatable, Sendable {
    public let reduceMotion: Bool
    public let lowPowerMode: Bool
    public let increaseContrast: Bool
    public let reduceTransparency: Bool
    public let differentiateWithoutColor: Bool

    public init(
        reduceMotion: Bool = false,
        lowPowerMode: Bool = false,
        increaseContrast: Bool = false,
        reduceTransparency: Bool = false,
        differentiateWithoutColor: Bool = false
    ) {
        self.reduceMotion = reduceMotion
        self.lowPowerMode = lowPowerMode
        self.increaseContrast = increaseContrast
        self.reduceTransparency = reduceTransparency
        self.differentiateWithoutColor = differentiateWithoutColor
    }
}

public enum MotionPolicy {
    public static func shouldReduceMotion(input: AccessibilityMotionInput) -> Bool {
        input.reduceMotion || input.lowPowerMode
    }
}

public struct MentionRule: Equatable, Sendable {
    public let keywords: [String]
    public let includeChannelMention: Bool

    public init(keywords: [String] = [], includeChannelMention: Bool = false) {
        self.keywords = keywords
        self.includeChannelMention = includeChannelMention
    }
}

public struct TextRange: Equatable, Sendable {
    public let utf16Location: Int
    public let utf16Length: Int

    public init(utf16Location: Int, utf16Length: Int) {
        self.utf16Location = utf16Location
        self.utf16Length = utf16Length
    }
}

public protocol MentionRangeMatching: Sendable {
    func matchRanges(in text: String, rule: MentionRule) -> [TextRange]
}

public enum FocusReadResult: Equatable, Sendable {
    case active(endDate: Date?)
    case inactive
    case noAccess
    case transientParseError
}

public enum HotKeyAction: Equatable, Sendable, CaseIterable {
    case toggleHideBoard
    case togglePause
    case clearBoard
    case undoDismissed
    case openTopPriorityRoom
}
