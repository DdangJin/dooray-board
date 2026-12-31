import Foundation

// MARK: - Application Constants

public enum AppConstants {
    public static let bundleID = "io.github.ddangjin.dooray-board"
    public static let appVersion = "2.1.2"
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

/// A mention changes presentation priority, never the server's classification.
public enum MessageKind: Equatable, Sendable {
    case dm, group, bot

    var priority: PriorityTier {
        switch self {
        case .dm: .dm
        case .group: .group
        case .bot: .bot
        }
    }
}

public enum MediaKind: Sendable {
    case sticker, photo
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

public struct RoomRuleTarget: Hashable, Sendable {
    public let key: String

    public init?(key: String) {
        guard Self.isValidConversationKey(key) else { return nil }
        self.key = key
    }

    package static func accountKey(_ id: String, accountDiscriminator: String) -> String {
        "a/\(accountDiscriminator)/\(id)"
    }

    package static func isValidConversationKey(_ key: String) -> Bool {
        guard key.hasPrefix("a/") else { return false }
        let scoped = key.dropFirst(2)
        guard let separator = scoped.firstIndex(of: "/") else { return false }
        let discriminator = scoped[..<separator].utf8
        return discriminator.count == 64
            && discriminator.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && DeepLinkValidator.isStrictAsciiDigits(String(key[key.index(after: separator)...]))
    }

    func matches(_ item: DoorayNotification) -> Bool {
        item.matchesRoomRule(key)
    }
}

// The read revision a replay started from. Kept with retained receipts, but out of notification and effect equality.
@propertyWrapper
struct ReplayReadRevision: Equatable, Sendable {
    var wrappedValue: UInt64? = nil

    static func == (_: Self, _: Self) -> Bool { true }
}

public struct DoorayNotification: Equatable, Sendable, Identifiable {
    public private(set) var id: UUID
    public private(set) var title: String
    public private(set) var subtitle: String?

    public private(set) var body: String
    public var sender: String?
    public var cleanBody: String
    /// The room and author of a forwarded message. Kept out of `cleanBody`, because a name in it is not a mention.
    package var forwardedFrom: String?
    /// Set when the message was edited or deleted after delivery.
    public var revision: MessageRevision?
    public let messageKind: MessageKind
    /// Only visible bot messages with a known author may share a repeat row.
    package private(set) var botSenderID: String?
    package private(set) var contentVisibility: MessengerNotificationRule.ContentVisibility = .everything
    public var priority: PriorityTier
    // Live adapter metadata, consumed before filtering; never retained in history.
    package struct QueuedMentionClassification: Equatable, Sendable {
        let rule: MentionRule
        let requiresMention: Bool

        package init(rule: MentionRule, requiresMention: Bool = false) {
            self.rule = rule
            self.requiresMention = requiresMention
        }
    }
    package var queuedMentionClassification: QueuedMentionClassification?
    public private(set) var deliveredDate: Date
    public let isTest: Bool
    public var channelId: String?
    public var attachment: NotificationAttachment?
    // Only the authenticated match is kept; never the member ID.
    package var hasDirectMemberMention = false
    public var repeatCount: Int
    // A folded row keeps its individual receipts, including the first delivery.
    // Its public ID remains a stable row identifier even after a partial read.
    private(set) var foldedReceipts: [NotificationReceipt] = []
    public var thread: ThreadIdentity?
    public var channelSeq: Int64?
    // The host at ingestion, never looked up again when a read or replay is applied.
    package var tenantHost: String?
    // In-process delivery owner shared by room reads and thread reconciliation.
    package var roomReadAccountGeneration: UInt64?
    // Presentation only: historical reads must not discard an explicitly replayed receipt.
    @ReplayReadRevision var replayReadRevision: UInt64?
    // Stable adapter-provided scope for durable preferences; never displayed.
    package var accountDiscriminator: String?

    package var isCaptionedPhoto = false
    package var hasMediaPlaceholder: Bool { !isCaptionedPhoto && mediaKind != nil }
    public var mediaKind: MediaKind?

    public var threadComponents: (parentRoom: String, threadTopic: String)? {
        thread.map { ($0.parentRoom, $0.topic) }
    }

    public var isThread: Bool { thread != nil }

    public init(
        id: UUID = UUID(),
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
        channelSeq: Int64? = nil,
        messageKind: MessageKind? = nil,
        mediaKind: MediaKind? = nil,
        botSenderID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.sender = sender
        self.cleanBody = cleanBody ?? body
        let kind = messageKind ?? (priority == .bot ? .bot : priority == .dm ? .dm : .group)
        self.messageKind = thread != nil && kind == .dm ? .group : kind
        self.mediaKind = mediaKind
        self.botSenderID = kind == .bot && DeepLinkValidator.isStrictAsciiDigits(botSenderID) ? botSenderID : nil
        self.priority = priority == .mention ? .mention : self.messageKind.priority
        self.deliveredDate = deliveredDate
        self.isTest = isTest
        self.channelId = channelId
        self.attachment = attachment
        self.repeatCount = max(1, repeatCount)
        self.thread = thread
        self.channelSeq = channelSeq
    }
}

extension DoorayNotification {
    // Enrichment may add a routing ID, never a name suppressed by Messenger.
    package func displayIdentity(_ identity: ThreadIdentity) -> ThreadIdentity {
        guard contentVisibility == .nothing else { return identity }
        return ThreadIdentity(channelId: identity.channelId, parentChannelId: identity.parentChannelId,
                              parentRoom: title, topic: "글타래")
    }

    package mutating func restrictContent(to visibility: MessengerNotificationRule.ContentVisibility) {
        guard visibility != .everything, contentVisibility != .nothing, visibility != contentVisibility else { return }
        contentVisibility = visibility
        if visibility == .nothing {
            title = "Dooray! Messenger"
            sender = nil
            if let thread { self.thread = displayIdentity(thread) }
        }
        subtitle = nil
        forwardedFrom = nil
        body = isThread ? "새 댓글이 도착했습니다." : "새 메시지가 도착했습니다."
        cleanBody = body
        botSenderID = nil
        attachment = nil
        mediaKind = nil
        isCaptionedPhoto = false
        revision = revision?.isDeleted == true ? MessageRevision(isDeleted: true) : nil
    }

    func acceptingQueuedMentionClassification(rule: MentionRule) -> Self? {
        guard let queued = queuedMentionClassification else { return self }
        var item = self
        item.queuedMentionClassification = nil
        if queued.rule != rule {
            item.priority = NotificationClassifier.priority(for: item, rule: rule)
        }
        return queued.requiresMention && item.priority != .mention ? nil : item
    }

    func hasSameConversationScope(as other: Self) -> Bool {
        isTest == other.isTest && tenantHost == other.tenantHost
            && roomReadAccountGeneration == other.roomReadAccountGeneration
            && accountDiscriminator == other.accountDiscriminator
    }

    mutating func foldBotRepeat(_ incoming: Self, receiptLimit: Int) {
        mergeFoldedReceipts(from: incoming, limit: receiptLimit)
        subtitle = incoming.subtitle ?? subtitle
        sender = sender ?? incoming.sender
        channelId = channelId ?? incoming.channelId
        attachment = attachment ?? incoming.attachment
        thread = incoming.thread ?? thread
    }

    // A repeat row shares presentation, not attachment or server identity.
    // Materialize only the affected receipt when more specific evidence arrives.
    mutating func separateReceipt(id: UUID) -> Self? {
        guard let index = foldedReceipts.firstIndex(where: { $0.id == id }) else { return nil }
        let receipt = foldedReceipts.remove(at: index)
        var separate = self
        separate.useReceiptIdentity(receipt)
        separate.repeatCount = receipt.count
        separate.foldedReceipts = []
        if let first = foldedReceipts.first {
            if self.id == id { useReceiptIdentity(first) }
            refreshFoldedDisplay()
        }
        return separate
    }

    private mutating func useReceiptIdentity(_ receipt: NotificationReceipt) {
        id = receipt.id
        channelSeq = receipt.channelSeq
        deliveredDate = receipt.date
        roomReadAccountGeneration = receipt.roomReadAccountGeneration
        replayReadRevision = receipt.replayReadRevision
    }

    /// Only a read that follows this revision retires the message again.
    mutating func markRecalled(at revision: UInt64) {
        replayReadRevision = revision
        for index in foldedReceipts.indices { foldedReceipts[index].replayReadRevision = revision }
    }

    func forEachReceipt(_ visit: (NotificationReceipt) -> Void) {
        if foldedReceipts.isEmpty { visit(NotificationReceipt(self)) }
        else { foldedReceipts.forEach(visit) }
    }

    func representsFoldedDelivery(_ other: Self) -> Bool {
        foldedReceipts.contains { $0.represents(other) }
    }

    package func containsReceipt(id: UUID) -> Bool {
        foldedReceipts.isEmpty ? self.id == id : foldedReceipts.contains { $0.id == id }
    }

    func containsLocalReceipt(matching other: Self) -> Bool {
        guard isTest == other.isTest else { return false }
        return foldedReceipts.isEmpty ? hasSameLocalDelivery(as: other) : representsFoldedDelivery(other)
    }

    func sharesFoldedDelivery(with other: Self) -> Bool {
        representsFoldedDelivery(other) || other.representsFoldedDelivery(self)
            || foldedReceipts.contains { receipt in
                other.foldedReceipts.contains { $0.sameDelivery(as: receipt) }
            }
    }

    mutating func mergeFoldedReceipts(from other: Self, limit: Int) {
        if foldedReceipts.isEmpty { foldedReceipts = [NotificationReceipt(self)] }
        other.forEachReceipt { receipt in
            if !foldedReceipts.contains(where: { $0.sameDelivery(as: receipt) }) { foldedReceipts.append(receipt) }
        }
        if foldedReceipts.count > limit {
            foldedReceipts.sort { $0.date > $1.date }
            foldedReceipts.removeLast(foldedReceipts.count - limit)
        }
        refreshFoldedDisplay()
    }

    /// Returns whether the row has no receipts left. The callback is shared by
    /// sequence reads, date cutoffs and expiry, even when the row is hidden.
    mutating func removeReceipts(where remove: (NotificationReceipt) -> Bool) -> Bool {
        if foldedReceipts.isEmpty { return remove(NotificationReceipt(self)) }
        let before = foldedReceipts.count
        foldedReceipts.removeAll(where: remove)
        if foldedReceipts.isEmpty { return true }
        if foldedReceipts.count != before { refreshFoldedDisplay() }
        return false
    }

    private mutating func refreshFoldedDisplay() {
        repeatCount = foldedReceipts.reduce(0) { $0 + $1.count }
        if let newest = foldedReceipts.max(by: { $0.date < $1.date }) {
            deliveredDate = newest.date
            channelSeq = newest.channelSeq
        }
    }

    mutating func discardPreview() {
        guard let attachment, attachment.previewData != nil else { return }
        self.attachment = NotificationAttachment(
            title: attachment.title, text: attachment.text, titleLink: attachment.titleLink,
            colorHex: attachment.colorHex, extraCount: attachment.extraCount,
            extraSearchableText: attachment.extraSearchableText
        )
    }

    var retainedTextBytes: Int {
        var bytes = body.utf8.count + cleanBody.utf8.count + title.utf8.count
        bytes += sender?.utf8.count ?? 0
        bytes += subtitle?.utf8.count ?? 0
        bytes += thread?.parentRoom.utf8.count ?? 0
        bytes += thread?.topic.utf8.count ?? 0
        bytes += attachment?.title?.utf8.count ?? 0
        bytes += attachment?.text?.utf8.count ?? 0
        bytes += attachment?.extraSearchableText?.utf8.count ?? 0
        bytes += attachment?.titleLink?.utf8.count ?? 0
        bytes += revision?.editedText?.utf8.count ?? 0
        bytes += forwardedFrom?.utf8.count ?? 0
        return bytes
    }

    func precedesOnCard(_ other: Self) -> Bool {
        if deliveredDate != other.deliveredDate { return deliveredDate > other.deliveredDate }
        let channel = conversationChannelId
        let otherChannel = other.conversationChannelId
        if channel != otherChannel { return (channel ?? "") < (otherChannel ?? "") }
        return (channelSeq ?? 0) > (other.channelSeq ?? 0)
    }

    /// Another copy of the same message. This copy stays, and takes only what it lacks.
    func mergingCopy(_ other: Self, rule: MentionRule) -> Self {
        var result = self
        if let revision = other.replayReadRevision { result.replayReadRevision = max(replayReadRevision ?? revision, revision) }
        result.restrictContent(to: other.contentVisibility)
        if result.contentVisibility != .nothing { result.sender = sender ?? other.sender }
        result.hasDirectMemberMention = hasDirectMemberMention || other.hasDirectMemberMention
        if result.contentVisibility == .everything {
            result.subtitle = subtitle ?? other.subtitle
            result.attachment = attachment ?? other.attachment
            result.forwardedFrom = forwardedFrom ?? other.forwardedFrom
        }
        result.repeatCount = max(repeatCount, other.repeatCount)
        if thread == nil || (thread?.parentChannelId == nil && other.thread?.parentChannelId != nil) {
            result.thread = other.thread.map(result.displayIdentity)
        }
        result.priority = NotificationClassifier.priority(for: result, rule: rule)
        return result
    }

    var conversationChannelId: String? {
        thread?.channelId ?? channelId.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func ruleKey(for id: String?) -> String? {
        guard !isTest, let accountDiscriminator, let id, DeepLinkValidator.isStrictAsciiDigits(id) else { return nil }
        return RoomRuleTarget.accountKey(id, accountDiscriminator: accountDiscriminator)
    }

    package var roomRuleKey: String? { ruleKey(for: conversationChannelId) }
    package var parentRoomRuleKey: String? {
        guard let thread, DeepLinkValidator.isStrictAsciiDigits(thread.channelId) else { return nil }
        return ruleKey(for: thread.parentChannelId)
    }

    func containsRoomRule(where matches: (String) -> Bool) -> Bool {
        guard let key = roomRuleKey else { return false }
        return matches(key) || parentRoomRuleKey.map(matches) == true
    }

    package func matchesRoomRule(_ key: String) -> Bool {
        containsRoomRule { $0 == key }
    }

    /// Without a room ID only the same local delivery can be grouped.
    public func isSameConversation(as other: DoorayNotification) -> Bool {
        guard hasSameConversationScope(as: other) else { return false }
        if hasSameLocalDelivery(as: other) { return true }
        guard let channel = conversationChannelId else { return false }
        return channel == other.conversationChannelId
    }

    package func hasSameLocalDelivery(as other: DoorayNotification) -> Bool {
        isTest == other.isTest && id == other.id
    }

    /// Whether both are the same message: the same room and sequence for the same account.
    public func isSameMessage(as other: DoorayNotification) -> Bool {
        if hasSameLocalDelivery(as: other) { return true }
        guard !isTest, hasSameConversationScope(as: other), let seq = channelSeq, seq > 0, seq == other.channelSeq,
              let channelId = conversationChannelId else { return false }
        return channelId == other.conversationChannelId
    }
}

struct NotificationReceipt: Equatable, Sendable {
    let id: UUID
    let date: Date
    let count: Int
    let tenantHost: String?
    let roomReadAccountGeneration: UInt64?
    let accountDiscriminator: String?
    @ReplayReadRevision fileprivate(set) var replayReadRevision: UInt64?
    let channelSeq: Int64?

    init(_ message: DoorayNotification) {
        id = message.id
        date = message.deliveredDate
        count = message.repeatCount
        tenantHost = message.tenantHost
        roomReadAccountGeneration = message.roomReadAccountGeneration
        accountDiscriminator = message.accountDiscriminator
        replayReadRevision = message.replayReadRevision
        channelSeq = message.channelSeq
    }

    // Receipts are folded only within one room, so the sequence identifies the message.
    func represents(_ message: DoorayNotification) -> Bool {
        sameDelivery(as: Self(message))
    }

    func sameDelivery(as other: Self) -> Bool {
        id == other.id || (tenantHost == other.tenantHost && roomReadAccountGeneration == other.roomReadAccountGeneration
            && accountDiscriminator == other.accountDiscriminator && channelSeq != nil && channelSeq == other.channelSeq)
    }
}

struct NotificationReadMetadata: Equatable, Sendable {
    let receipt: NotificationReceipt
    let channelId: String?
    let channelSeq: Int64?
    let isThread: Bool
    let isDeleted: Bool
    let isTest: Bool

    init(_ message: DoorayNotification, receipt: NotificationReceipt? = nil) {
        self.receipt = receipt ?? NotificationReceipt(message)
        channelId = message.thread?.channelId ?? message.channelId
        channelSeq = self.receipt.channelSeq
        isThread = message.isThread
        isDeleted = message.revision?.isDeleted == true
        isTest = message.isTest
    }
}

public struct ChannelCard: Equatable, Sendable, Identifiable {
    public let id: UUID
    public var channelId: String?
    public var title: String
    // One collection owns all eligible rows. Presentation gets at most the
    // rendered prefix, and removing a row automatically reveals its successor.
    var retainedMessages: [DoorayNotification]
    package var messageDisplayLimit: Int?
    var renderedCount: Int { min(retainedMessages.count, messageDisplayLimit ?? retainedMessages.count) }

    public var messages: [DoorayNotification] {
        get { renderedCount == retainedMessages.count ? retainedMessages : Array(retainedMessages.prefix(renderedCount)) }
        set { retainedMessages.replaceSubrange(..<renderedCount, with: newValue) }
    }
    public var isPinned: Bool
    public var summaryText: String?
    public var summaryActionTag: String?
    public var isSummarizing: Bool
    public var overflowMessageCount: Int { retainedMessages.count - renderedCount }

    mutating func boundHiddenPayload(rowLimit: Int, textByteLimit: Int) {
        let visible = renderedCount
        guard visible < retainedMessages.count else { return }
        var remaining = textByteLimit
        var next = visible
        for index in visible..<retainedMessages.count {
            if next == rowLimit { break }
            let cost = retainedMessages[index].retainedTextBytes
            guard cost <= remaining else { continue }
            remaining -= cost
            if next != index || retainedMessages[index].attachment?.previewData != nil {
                var message = retainedMessages[index]
                message.discardPreview()
                retainedMessages[next] = message
            }
            next += 1
        }
        if next < retainedMessages.count { retainedMessages.removeSubrange(next...) }
    }
    public var isVIP: Bool

    public var thread: ThreadIdentity? { retainedMessages.first?.thread }

    public var threadComponents: (parentRoom: String, threadTopic: String)? {
        retainedMessages.first?.threadComponents
    }

    public var isThread: Bool { thread != nil }

    var conversationAnchor: DoorayNotification? {
        retainedMessages.first
    }

    public func isSameConversation(as notification: DoorayNotification) -> Bool {
        conversationAnchor?.isSameConversation(as: notification) == true
    }

    public var totalMessageCount: Int { retainedMessages.count }

    package var retainedMessagesChronologically: [DoorayNotification] {
        // Replay can move an older message into the rendered prefix without changing its receipt date.
        retainedMessages.reversed().sorted { $1.precedesOnCard($0) }
    }

    public var latestDate: Date? {
        retainedMessages.first?.deliveredDate
    }

    @discardableResult
    mutating func removeReceipts(where shouldRemove: (DoorayNotification, NotificationReceipt) -> Bool) -> Bool {
        var next = 0
        var changed = false
        var reordered = false
        for index in retainedMessages.indices {
            let old = retainedMessages[index]
            var message = old
            if message.removeReceipts(where: { shouldRemove(old, $0) }) {
                changed = true
                continue
            }
            if message.repeatCount != old.repeatCount {
                changed = true
                reordered = reordered || message.deliveredDate != old.deliveredDate
                retainedMessages[next] = message
            } else if next != index {
                retainedMessages[next] = old
            }
            next += 1
        }
        if next < retainedMessages.count { retainedMessages.removeSubrange(next...) }
        if reordered { retainedMessages.sort { $0.precedesOnCard($1) } }
        return changed
    }

    package var highPriorityCounts: (mentions: Int, directMessages: Int) {
        var mentions = 0
        var directMessages = 0
        for message in retainedMessages {
            switch message.priority {
            case .mention: mentions += 1
            case .dm: directMessages += 1
            default: break
            }
        }
        return (mentions, directMessages)
    }

    package var highPriorityMessageCount: Int {
        let counts = highPriorityCounts
        return counts.mentions + counts.directMessages
    }

    package var earliestHighPriorityDate: Date? {
        var earliest: Date?
        for message in retainedMessages where message.priority.isHighPriority {
            message.forEachReceipt { receipt in
                if earliest == nil || receipt.date < earliest! { earliest = receipt.date }
            }
        }
        return earliest
    }

    public var highestPriority: PriorityTier {
        guard var best = retainedMessages.first?.priority else { return .group }
        for msg in retainedMessages.dropFirst() where msg.priority < best {
            best = msg.priority
            if best == .mention { break }
        }
        return best
    }

    public var containsOnlyTest: Bool {
        !retainedMessages.isEmpty && retainedMessages.allSatisfy(\.isTest)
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
        isVIP: Bool = false
    ) {
        self.id = id
        self.channelId = channelId
        self.title = title
        self.retainedMessages = messages
        self.isPinned = isPinned
        self.summaryText = summaryText
        self.summaryActionTag = summaryActionTag
        self.isSummarizing = isSummarizing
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

// MARK: - Connection, Focus, Display & Motion Models

/// Whether messages from the Dooray server are arriving.
public enum ServerConnectionStatus: String, Equatable, Sendable {
    case connecting
    case connected
    /// Connected, but the server did not say which rooms notify.
    case limited
    case reconnecting
    /// Messenger has no usable session, so there is nothing to connect with.
    case signedOut

    public var needsAttention: Bool {
        switch self {
        case .connecting, .connected: false
        case .limited, .reconnecting, .signedOut: true
        }
    }

    /// A few words for a badge, or `nil` while there is nothing to point out.
    public var badgeTitle: String? {
        switch self {
        case .connecting, .connected: nil
        case .limited: "알림 설정 확인 불가"
        case .reconnecting: "연결 끊김"
        case .signedOut: "로그인 필요"
        }
    }

    public var menuDescription: String {
        switch self {
        case .connecting: "두레이 서버에 연결 중..."
        case .connected: "두레이 알림 수신 중"
        case .limited: "⚠️ 방별 알림 설정을 확인할 수 없어 1:1과 직접 멘션만 표시 중"
        case .reconnecting: "⚠️ 두레이 서버에 다시 연결 중"
        case .signedOut: "⚠️ 두레이 메신저 로그인 필요"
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
    /// Identifies the physical monitor; macOS can assign a new `displayId` when it reconnects.
    public let uuid: String?

    public init(
        displayId: UInt32,
        name: String,
        frame: DisplayRect,
        visibleFrame: DisplayRect,
        isPrimary: Bool,
        uuid: String? = nil
    ) {
        self.displayId = displayId
        self.name = name
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.isPrimary = isPrimary
        self.uuid = uuid
    }
}

public enum ScreenMatcher {
    package static func configurationKey(for displays: [DisplayDescriptor]) -> String? {
        guard !displays.isEmpty else { return nil }
        var uuids = Set<String>(minimumCapacity: displays.count)
        for display in displays {
            guard display.displayId != 0, let uuid = display.uuid, !uuid.isEmpty,
                  !uuid.contains(","), uuids.insert(uuid).inserted else { return nil }
        }
        return uuids.sorted().joined(separator: ",")
    }

    public static func defaultDisplay(from displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        displays.dropFirst().first ?? displays.first
    }

    public static func defaultDisplayName(from displays: [DisplayDescriptor]) -> String {
        defaultDisplay(from: displays)?.name ?? "Built-in Retina Display"
    }

    public static func resolveTargetDisplay(
        named targetName: String?,
        preferredDisplayId: UInt32?,
        preferredDisplayUUID: String? = nil,
        in displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        if let preferredDisplayUUID {
            if let sameMonitor = displays.first(where: { $0.uuid == preferredDisplayUUID }) { return sameMonitor }
            if preferredDisplayId == nil { return nil }
        }
        if targetName == nil, preferredDisplayId == nil {
            return defaultDisplay(from: displays)
        }
        let targetName = targetName ?? defaultDisplayName(from: displays)
        if let preferredDisplayId {
            guard let preferred = displays.first(where: { $0.displayId == preferredDisplayId }),
                  matchesDisplayIdentity(preferred, name: targetName, id: preferredDisplayId, uuid: preferredDisplayUUID)
            else { return nil }
            return preferred
        }
        if let exact = displays.first(where: { $0.name == targetName }) {
            return exact
        }
        if let partial = displays.first(where: { $0.name.localizedCaseInsensitiveContains(targetName) }) {
            return partial
        }
        return nil
    }

    public static func resolveTargetDisplay(
        for settings: SettingsSnapshot,
        in displays: [DisplayDescriptor]
    ) -> DisplayDescriptor? {
        if let override = settings.cliDisplayOverride {
            return resolveTargetDisplay(named: override, preferredDisplayId: nil, in: displays)
        }
        return resolveTargetDisplay(
            named: settings.targetDisplayName,
            preferredDisplayId: settings.targetDisplayId,
            preferredDisplayUUID: settings.targetDisplayUUID,
            in: displays
        )
    }

    static func matchesDisplayIdentity(_ display: DisplayDescriptor, name: String, id: UInt32, uuid: String?) -> Bool {
        if let currentUUID = display.uuid, let uuid {
            return currentUUID == uuid
        }
        // macOS can reuse IDs; require the name too, allowing only duplicate-display numbering.
        return display.displayId == id && areCompatibleDisplayNames(display.name, name)
    }

    private static func areCompatibleDisplayNames(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        func baseName(_ name: String) -> Substring {
            guard let suffix = name.firstMatch(of: #/ \([1-9][0-9]*\)\z/#),
                  suffix.range.lowerBound != name.startIndex else { return name[...] }
            return name[..<suffix.range.lowerBound]
        }
        let lhsBase = baseName(lhs)
        let rhsBase = baseName(rhs)
        return lhsBase == rhsBase || lhsBase == rhs[...] || rhsBase == lhs[...]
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
