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

public enum RoomMuteTarget: Hashable, Sendable {
    case title(String)
    // Unqualified numeric keys are retained for existing rules without a recorded tenant.
    case conversation(String)

    static func conversationKey(_ id: String, tenantDiscriminator: String?) -> String {
        tenantDiscriminator.map { "\($0)/\(id)" } ?? id
    }

    package static func isValidConversationKey(_ key: String) -> Bool {
        guard let separator = key.firstIndex(of: "/") else {
            return DeepLinkValidator.isStrictAsciiDigits(key)
        }
        let discriminator = key[..<separator].utf8
        return discriminator.count == 64
            && discriminator.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && DeepLinkValidator.isStrictAsciiDigits(String(key[key.index(after: separator)...]))
    }

    func matches(_ item: DoorayNotification) -> Bool {
        switch self {
        case .title(let title):
            return ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: item.title, targetTitle: title, thread: item.thread)
        case .conversation(let key):
            func matchesID(_ id: String?) -> Bool {
                guard let id else { return false }
                return key == id || key == Self.conversationKey(id, tenantDiscriminator: item.tenantDiscriminator)
            }
            return matchesID(item.verifiedMuteChannelId) || matchesID(item.verifiedMuteParentId)
        }
    }
}

// Keep replay bookkeeping with retained receipts, but out of notification and effect equality.
@propertyWrapper
struct ReplayReadStamp: Equatable, Sendable {
    struct Value: Sendable {
        let sequenceRevision: UInt64
        let clockGeneration: UInt64?
        let date: Date

        func isOlder(than other: Self) -> Bool {
            (sequenceRevision, clockGeneration ?? 0, date) < (other.sequenceRevision, other.clockGeneration ?? 0, other.date)
        }
    }

    var wrappedValue: Value? = nil

    static func == (_: Self, _: Self) -> Bool { true }
}

public struct DoorayNotification: Equatable, Sendable, Identifiable {
    public private(set) var id: UUID
    public private(set) var recId: Int64
    // SQLite row IDs only identify a delivery within a single database registration.
    package var osDatabaseEpoch: UUID?
    public let title: String
    public private(set) var subtitle: String?

    // Only OS envelopes need a second representation. Copies across history, board and snooze share it.
    private enum SourceBody: Equatable, Sendable {
        case plain(String)
        indirect case inspected(raw: String, envelope: MessageEnvelope, displayBeforeConfirmation: String)

        init(_ raw: String, cleanBody: String?, recId: Int64) {
            if recId > 0 {
                let result = MessageParser.threadEnvelope(fromOSBody: raw)
                if result != .plain {
                    self = .inspected(raw: raw, envelope: result, displayBeforeConfirmation: cleanBody ?? raw)
                    return
                }
            }
            self = .plain(raw)
        }

        var envelope: MessageEnvelope {
            if case .inspected(_, let result, _) = self { return result }
            return .plain
        }
    }

    private var sourceBody: SourceBody
    public var body: String {
        switch sourceBody {
        case .plain(let raw), .inspected(let raw, _, _): raw
        }
    }
    public var sender: String?
    public var cleanBody: String
    // A learned broadcast survives a mention override but does not apply to replacement text.
    private var learnedStandaloneBroadcastBody: String?
    var hasLearnedStandaloneBroadcast: Bool { learnedStandaloneBroadcastBody == cleanBody }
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
    package var channelIdInferredFromTitle = false
    var hasAmbiguousConversationTitle = false
    var requiresRoomVerification = false
    var blocksTitleGrouping: Bool { requiresRoomVerification || hasAmbiguousConversationTitle }
    public var attachment: NotificationAttachment?
    // A completed text fetch supersedes attachment text in older delivery copies.
    var hasRevisedAttachment = false
    // Only the authenticated match is carried across sources; never the member ID.
    package var hasDirectMemberMention = false
    // Evidence for channelId, independent of the current mention-based priority.
    package var hasVerifiedDirectOpponent = false
    var isVerifiedDirectMessage: Bool { hasVerifiedDirectOpponent && !isThread }
    public var repeatCount: Int
    // A folded row keeps its individual receipts, including the first delivery.
    // Its public ID remains a stable row identifier even after a partial read.
    private(set) var foldedReceipts: [NotificationReceipt] = []
    public var thread: ThreadIdentity?
    public var channelLogId: String?
    public var channelSeq: Int64?
    // The host at ingestion, never looked up again when a read or replay is applied.
    package var tenantHost: String?
    // In-process delivery owner shared by room reads and thread reconciliation.
    package var roomReadAccountGeneration: UInt64?
    // Presentation only: historical reads must not discard an explicitly replayed receipt.
    @ReplayReadStamp var replayReadStamp: ReplayReadStamp.Value?
    // An OS row without a verified origin cannot borrow room identity from the current Messenger tenant.
    package var hasUnverifiedTenantOrigin = false
    // Stable adapter-provided scope for durable preferences; never displayed.
    package var tenantDiscriminator: String?

    package var isCaptionedPhoto = false
    package var hasMediaPlaceholder: Bool { !isCaptionedPhoto && MediaKind(body: cleanBody) != nil }
    public var mediaKind: MediaKind? { isCaptionedPhoto ? .photo : MediaKind(body: cleanBody) }

    public var threadComponents: (parentRoom: String, threadTopic: String)? {
        thread.map { ($0.parentRoom, $0.topic) }
    }

    public var isThread: Bool { thread != nil }
    var isVerifiedThreadDelivery: Bool {
        isThread && !isTest && !hasUnverifiedTenantOrigin && !channelIdInferredFromTitle
    }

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
        sourceBody = SourceBody(body, cleanBody: cleanBody, recId: recId)
        self.sender = sender
        self.cleanBody = (thread == nil ? nil : sourceBody.envelope.text) ?? cleanBody ?? body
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
    func acceptingQueuedMentionClassification(rule: MentionRule) -> Self? {
        guard let queued = queuedMentionClassification else { return self }
        var item = self
        item.queuedMentionClassification = nil
        guard queued.rule != rule else { return item }
        item.priority = NotificationClassifier.priority(for: item, rule: rule)
        return queued.requiresMention && item.priority != .mention ? nil : item
    }

    func hasSameConversationScope(as other: Self) -> Bool {
        isTest == other.isTest && tenantHost == other.tenantHost
            && roomReadAccountGeneration == other.roomReadAccountGeneration
    }

    mutating func confirmThread(_ identity: ThreadIdentity) -> MessageAnomaly? {
        let newlyConfirmed = thread == nil
        thread = identity
        guard newlyConfirmed else { return nil }
        switch sourceBody.envelope {
        case .decoded(let text): cleanBody = text
        case .skipped(let issue): return issue
        default: break
        }
        return nil
    }

    mutating func revokeTitleInferredChannel() {
        if thread != nil, case let .inspected(_, .decoded, originalDisplay) = sourceBody {
            cleanBody = originalDisplay
        }
        channelId = nil
        channelIdInferredFromTitle = false
        thread = nil
        attachment = nil
        hasRevisedAttachment = false
    }

    @discardableResult
    mutating func learnStandaloneBroadcast(matching body: String) -> Bool {
        guard sender == nil,
              cleanBody == body || cleanBody.trimmingCharacters(in: .whitespacesAndNewlines) == body else { return false }
        learnedStandaloneBroadcastBody = cleanBody
        guard priority == .dm || priority == .group else { return false }
        priority = .bot
        return true
    }

    mutating func foldBotRepeat(_ incoming: Self, receiptLimit: Int) {
        mergeFoldedReceipts(from: incoming, limit: receiptLimit)
        subtitle = incoming.subtitle ?? subtitle
        sender = sender ?? incoming.sender
        if channelId == nil {
            channelId = incoming.channelId
            channelIdInferredFromTitle = incoming.channelIdInferredFromTitle
        }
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
        recId = receipt.recId
        osDatabaseEpoch = receipt.epoch
        deliveredDate = receipt.date
        roomReadAccountGeneration = receipt.roomReadAccountGeneration
        replayReadStamp = receipt.replayReadStamp
    }

    func containsOwnedReceipt(id: UUID, matching message: Self) -> Bool {
        let generation = message.roomReadAccountGeneration
        if foldedReceipts.isEmpty {
            return self.id == id && tenantHost == message.tenantHost && roomReadAccountGeneration == generation
        }
        return foldedReceipts.contains {
            $0.id == id && $0.tenantHost == message.tenantHost && $0.roomReadAccountGeneration == generation
        }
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
        if let newest = foldedReceipts.max(by: { $0.date < $1.date }) { deliveredDate = newest.date }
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
        body.utf8.count + cleanBody.utf8.count + title.utf8.count
            + (sender?.utf8.count ?? 0) + (subtitle?.utf8.count ?? 0)
            + (thread?.parentRoom.utf8.count ?? 0) + (thread?.topic.utf8.count ?? 0)
            + (attachment?.title?.utf8.count ?? 0) + (attachment?.text?.utf8.count ?? 0)
            + (attachment?.extraSearchableText?.utf8.count ?? 0)
            + (attachment?.titleLink?.utf8.count ?? 0)
    }

    func precedesOnCard(_ other: Self) -> Bool {
        if deliveredDate != other.deliveredDate { return deliveredDate > other.deliveredDate }
        let channel = conversationChannelId
        let otherChannel = other.conversationChannelId
        if channel != otherChannel { return (channel ?? "") < (otherChannel ?? "") }
        return (channelSeq ?? 0) > (other.channelSeq ?? 0)
    }

    func mergingDelivery(_ other: Self, rule: MentionRule) -> Self {
        var result = self
        if let stamp = other.replayReadStamp, replayReadStamp?.isOlder(than: stamp) ?? true {
            result.replayReadStamp = stamp
        }
        if recId == 0 && other.recId > 0 {
            result.recId = other.recId
            result.osDatabaseEpoch = other.osDatabaseEpoch
            result.roomReadAccountGeneration = other.roomReadAccountGeneration
            result.sourceBody = other.sourceBody
        }
        // Server text includes filenames and canonical sticker labels. A repeated OS delivery
        // must not replace those with its generic placeholder, even after reclassification.
        let serverReply = other.recId == 0 && other.isThread
        if let sender = other.sender, result.sender == nil || serverReply { result.sender = sender }
        if !other.cleanBody.isEmpty
            && (cleanBody.isEmpty || (serverReply && (!hasUploadName || other.hasUploadName || other.isCaptionedPhoto))) {
            result.cleanBody = other.cleanBody
            result.isCaptionedPhoto = other.isCaptionedPhoto
        }
        if result.cleanBody == other.learnedStandaloneBroadcastBody {
            result.learnedStandaloneBroadcastBody = other.learnedStandaloneBroadcastBody
        }
        result.subtitle = subtitle ?? other.subtitle
        result.priority = min(priority, other.priority)
        result.hasDirectMemberMention = hasDirectMemberMention || other.hasDirectMemberMention
        let preferIncomingChannel = channelId == nil
            || (channelIdInferredFromTitle && !other.channelIdInferredFromTitle && other.conversationChannelId != nil)
        if preferIncomingChannel {
            result.channelId = other.channelId ?? other.thread?.channelId
            result.channelIdInferredFromTitle = other.channelIdInferredFromTitle
        }
        result.hasVerifiedDirectOpponent = (hasVerifiedDirectOpponent && result.channelId == channelId)
            || (other.hasVerifiedDirectOpponent && result.channelId == other.channelId)
        if result.conversationChannelId == nil {
            result.hasAmbiguousConversationTitle = hasAmbiguousConversationTitle || other.hasAmbiguousConversationTitle
            result.requiresRoomVerification = requiresRoomVerification || other.requiresRoomVerification
        } else {
            result.hasAmbiguousConversationTitle = false
            result.requiresRoomVerification = false
        }
        if let incoming = other.attachment {
            if let current = attachment {
                let useIncoming = other.hasRevisedAttachment || (serverReply && !hasRevisedAttachment)
                let primary = useIncoming ? incoming : current
                let fallback = useIncoming ? current : incoming
                let revised = useIncoming ? other.hasRevisedAttachment : hasRevisedAttachment
                result.hasRevisedAttachment = revised
                result.attachment = NotificationAttachment(
                    title: primary.title ?? (revised ? nil : fallback.title),
                    text: primary.text ?? (revised ? nil : fallback.text),
                    titleLink: primary.titleLink ?? fallback.titleLink, colorHex: primary.colorHex ?? fallback.colorHex,
                    extraCount: revised ? primary.extraCount : max(primary.extraCount, fallback.extraCount),
                    extraSearchableText: primary.extraSearchableText ?? (revised ? nil : fallback.extraSearchableText),
                    previewData: primary.previewData ?? fallback.previewData
                )
            } else {
                result.attachment = incoming
                result.hasRevisedAttachment = other.hasRevisedAttachment
            }
        }
        result.repeatCount = max(repeatCount, other.repeatCount)
        if (preferIncomingChannel && channelIdInferredFromTitle) || thread == nil
            || (thread?.parentChannelId == nil && other.thread?.parentChannelId != nil) {
            result.thread = other.thread
        }
        result.channelLogId = channelLogId ?? other.channelLogId
        result.channelSeq = channelSeq ?? other.channelSeq
        if result.hasDirectMemberMention || result.isVerifiedDirectMessage {
            result.priority = NotificationClassifier.priority(for: result, rule: rule)
        } else if result.priority == .mention,
                  NotificationClassifier.attachmentMentionsUser(attachment, rule: rule)
                    || NotificationClassifier.attachmentMentionsUser(other.attachment, rule: rule) {
            result.priority = NotificationClassifier.priority(for: result, rule: rule)
        } else if NotificationClassifier.attachmentMentionsUser(result.attachment, rule: rule) {
            result.priority = .mention
        }
        return result
    }

    private func comparisonBody(against other: Self) -> String {
        if !isThread, other.isThread, other.recId == 0, let decoded = sourceBody.envelope.text {
            return decoded
        }
        return cleanBody
    }

    var conversationChannelId: String? {
        thread?.channelId ?? channelId.flatMap { $0.isEmpty ? nil : $0 }
    }

    var verifiedMuteChannelId: String? {
        guard !isTest, !channelIdInferredFromTitle, DeepLinkValidator.isStrictAsciiDigits(conversationChannelId) else { return nil }
        return conversationChannelId
    }

    var verifiedMuteParentId: String? {
        verifiedMuteChannelId == nil ? nil : thread?.parentChannelId
    }

    /// The same conversation may arrive under different titles. A known channel ID takes precedence.
    public func isSameBannerConversation(as other: DoorayNotification) -> Bool {
        isSameConversation(as: other)
    }

    fileprivate func isSameConversation(
        as other: DoorayNotification, otherChannelId: String? = nil, otherTitle: String? = nil
    ) -> Bool {
        guard hasSameConversationScope(as: other) else { return false }
        if hasUnverifiedTenantOrigin || other.hasUnverifiedTenantOrigin {
            return hasSameLocalDelivery(as: other)
        }
        if let channelId = conversationChannelId, let otherId = other.conversationChannelId ?? otherChannelId {
            return channelId == otherId
        }
        if hasSameLocalDelivery(as: other) { return true }
        guard thread == nil, other.thread == nil,
              !blocksTitleGrouping, !other.blocksTitleGrouping else { return false }
        return ChannelTitleMatcher.titlesMatch(title, otherTitle ?? other.title)
    }

    package func hasSameOSRecord(as other: DoorayNotification) -> Bool {
        isTest == other.isTest && roomReadAccountGeneration == other.roomReadAccountGeneration
            && recId > 0 && recId == other.recId && osDatabaseEpoch == other.osDatabaseEpoch
    }

    package func hasSameLocalDelivery(as other: DoorayNotification) -> Bool {
        isTest == other.isTest && (id == other.id || hasSameOSRecord(as: other))
    }

    public func hasSameDeliveryIdentity(as other: DoorayNotification) -> Bool {
        deliveryIdentity(as: other) == true
    }

    /// Only missing or title-inferred identity permits OS-to-server body matching;
    /// contradictory explicit channel IDs, log IDs, or sequences never do.
    private func deliveryIdentity(as other: DoorayNotification) -> Bool? {
        guard isTest == other.isTest, roomReadAccountGeneration == other.roomReadAccountGeneration else { return false }
        if hasSameLocalDelivery(as: other) { return true }
        guard !hasUnverifiedTenantOrigin, !other.hasUnverifiedTenantOrigin,
              tenantHost == other.tenantHost else { return false }
        let isOS = recId > 0
        let otherIsOS = other.recId > 0
        guard !isTest, !isOS || !otherIsOS else { return false }

        let sameKnownChannel: Bool
        if let lhsChannel = conversationChannelId, let rhsChannel = other.conversationChannelId {
            guard lhsChannel == rhsChannel || channelIdInferredFromTitle || other.channelIdInferredFromTitle else {
                return false
            }
            sameKnownChannel = lhsChannel == rhsChannel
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

    private enum Comparison {
        case match, unrelated, nearMiss(MessageAnomaly)
    }

    public func matchesDelivery(of other: DoorayNotification, within seconds: TimeInterval = 5) -> Bool {
        if case .match = compareDelivery(other, within: seconds, diagnose: false) { return true }
        return false
    }

    private func compareDelivery(_ other: Self, within seconds: TimeInterval, diagnose: Bool) -> Comparison {
        let identity = deliveryIdentity(as: other)
        if identity == true { return .match }
        if identity == false {
            // Only compare conflicting OS metadata for diagnosis, never to override an ID conflict.
            guard diagnose, !hasUnverifiedTenantOrigin, !other.hasUnverifiedTenantOrigin,
                  tenantHost == other.tenantHost, recId == 0, other.recId > 0, !isTest, !other.isTest,
                  other.channelSeq != nil || other.channelLogId != nil else { return .unrelated }
            if let channel = conversationChannelId, let candidate = other.conversationChannelId,
               channel != candidate { return .unrelated }
        }
        let delta = abs(deliveredDate.timeIntervalSince(other.deliveredDate))
        let late = delta > seconds
        if late && (!diagnose || identity == false || delta > 2 * seconds) { return .unrelated }
        if conversationChannelId == nil || other.conversationChannelId == nil
            || (conversationChannelId != other.conversationChannelId
                && (channelIdInferredFromTitle || other.channelIdInferredFromTitle)) {
            guard ChannelTitleMatcher.completeTitlesMatch(title, other.title)
                || (thread.map {
                    ChannelTitleMatcher.matchesThreadTitleVariant(candidateTitle: title, targetTitle: other.title, thread: $0)
                } ?? false)
                || (other.thread.map {
                    ChannelTitleMatcher.matchesThreadTitleVariant(candidateTitle: other.title, targetTitle: title, thread: $0)
                } ?? false) else { return .unrelated }
        }

        let selfBody = comparisonBody(against: other)
        let otherBody = other.comparisonBody(against: self)
        let lhs = Self.hasUploadName(selfBody) ? selfBody : selfBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = Self.hasUploadName(otherBody) ? otherBody : otherBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lhs.isEmpty, !rhs.isEmpty else { return .unrelated }
        let sameBody = lhs == rhs || (!isCaptionedPhoto && !other.isCaptionedPhoto && Self.hasEquivalentMedia(lhs, rhs))
        if !sameBody {
            guard diagnose, !late, identity == nil, sender != nil, other.sender != nil,
                  min(lhs.utf8.count, rhs.utf8.count) >= 8,
                  lhs.hasPrefix(rhs) || rhs.hasPrefix(lhs) else { return .unrelated }
        }
        if let sender, let otherSender = other.sender, sender != otherSender {
            let a = ChannelTitleMatcher.normalize(sender)
            let b = ChannelTitleMatcher.normalize(otherSender)
            if !a.isEmpty, !b.isEmpty, a != b {
                return diagnose && sameBody && !late && identity == nil ? .nearMiss(.senderMismatch) : .unrelated
            }
        }
        if !sameBody { return .nearMiss(.bodyMismatch) }
        if late { return .nearMiss(.timeMismatch) }
        if identity == false { return .nearMiss(.identityMismatch) }
        return .match
    }

    public func matchingDeliveryIndex(
        in candidates: [DoorayNotification], batch: [DoorayNotification] = [], within seconds: TimeInterval = 5
    ) -> Int? {
        deliverySelection(in: candidates, batch: batch, within: seconds, diagnose: false).index
    }

    package func deliverySelection(
        in candidates: [Self], batch: [Self], within seconds: TimeInterval, diagnose: Bool
    ) -> (index: Int?, reason: MessageAnomaly?) {
        let selection = deliveryCandidate(in: candidates, within: seconds, diagnosticBatch: diagnose ? batch : nil)
        guard let best = selection.index else { return selection }
        let match = candidates[best]
        // A generic upload must uniquely identify the same message in both directions.
        if batch.count > 1, (recId > 0) != (match.recId > 0), isUpload(against: match) {
            guard let reverse = match.deliveryCandidate(in: batch, within: seconds, oppositeSourceOnly: true).index,
                  batch[reverse].id == id else { return (nil, .ambiguous) }
        }
        return selection
    }

    private func deliveryCandidate(
        in candidates: [Self], within seconds: TimeInterval, oppositeSourceOnly: Bool = false,
        diagnosticBatch: [Self]? = nil
    ) -> (index: Int?, reason: MessageAnomaly?) {
        var best: Int?
        var distance = TimeInterval.infinity
        var namedMatch = false
        var ambiguous = false
        var reason: MessageAnomaly?
        for (index, other) in candidates.enumerated() {
            if oppositeSourceOnly, (recId > 0) == (other.recId > 0) { continue }
            switch compareDelivery(other, within: seconds, diagnose: diagnosticBatch != nil && best == nil && reason == nil) {
            case .unrelated: continue
            case .nearMiss(let issue):
                if let batch = diagnosticBatch,
                   !batch.contains(where: { $0.id != id && $0.matchesDelivery(of: other, within: seconds) }) {
                    reason = issue
                }
                continue
            case .match: break
            }
            if hasSameLocalDelivery(as: other) { return (index, nil) }
            if let channel = conversationChannelId, channel == other.conversationChannelId {
                if let seq = channelSeq, seq > 0, seq == other.channelSeq { return (index, nil) }
                if let log = channelLogId, !log.isEmpty, log == other.channelLogId { return (index, nil) }
            }
            if isUpload(against: other) {
                let named = !isCaptionedPhoto && !other.isCaptionedPhoto
                    && Self.hasUploadName(comparisonBody(against: other))
                    && Self.hasUploadName(other.comparisonBody(against: self))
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
        if ambiguous { return (nil, .ambiguous) }
        return (best, best == nil ? reason : nil)
    }

    private var hasUploadName: Bool { Self.hasUploadName(cleanBody) }

    static func hasUploadName(_ body: some StringProtocol) -> Bool {
        body.hasPrefix("[사진] ") || body.hasPrefix("[파일] ")
    }

    package func isUpload(against other: Self) -> Bool {
        let body = comparisonBody(against: other)
        return isCaptionedPhoto || other.isCaptionedPhoto
            || MediaKind(body: body) == .photo || Self.isFile(body)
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

struct NotificationReceipt: Equatable, Sendable {
    let id: UUID
    let date: Date
    let count: Int
    let tenantHost: String?
    let roomReadAccountGeneration: UInt64?
    @ReplayReadStamp private(set) var replayReadStamp: ReplayReadStamp.Value?
    fileprivate let recId: Int64
    fileprivate let epoch: UUID?

    init(_ message: DoorayNotification) {
        id = message.id
        date = message.deliveredDate
        count = message.repeatCount
        tenantHost = message.tenantHost
        roomReadAccountGeneration = message.roomReadAccountGeneration
        replayReadStamp = message.replayReadStamp
        recId = message.recId
        epoch = message.osDatabaseEpoch
    }

    func wasReplayed(after observation: Date, clockGeneration: UInt64?) -> Bool {
        guard let replayReadStamp, replayReadStamp.clockGeneration == clockGeneration else { return false }
        return replayReadStamp.date > observation
    }

    func represents(_ message: DoorayNotification) -> Bool {
        roomReadAccountGeneration == message.roomReadAccountGeneration
            && (id == message.id || (recId > 0 && recId == message.recId && epoch == message.osDatabaseEpoch))
    }

    func sameDelivery(as other: Self) -> Bool {
        roomReadAccountGeneration == other.roomReadAccountGeneration
            && (id == other.id || (recId > 0 && recId == other.recId && epoch == other.epoch))
    }
}

struct NotificationReadMetadata: Equatable, Sendable {
    let receipt: NotificationReceipt
    let channelId: String?
    let channelSeq: Int64?
    let channelIdInferredFromTitle: Bool
    let title: String
    let isTest: Bool
    let isVerifiedThreadDelivery: Bool

    init(_ message: DoorayNotification, receipt: NotificationReceipt? = nil) {
        self.receipt = receipt ?? NotificationReceipt(message)
        channelId = message.thread?.channelId ?? message.channelId
        channelSeq = self.receipt.id == message.id ? message.channelSeq : nil
        channelIdInferredFromTitle = message.channelIdInferredFromTitle
        title = message.title
        isTest = message.isTest
        isVerifiedThreadDelivery = message.isVerifiedThreadDelivery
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
        guard let latest = retainedMessages.first else { return nil }
        guard latest.conversationChannelId == nil, let channelId else { return latest }
        return retainedMessages.first { $0.conversationChannelId == channelId } ?? latest
    }

    public func isSameConversation(as notification: DoorayNotification) -> Bool {
        guard let anchor = conversationAnchor else { return false }
        return notification.isSameConversation(as: anchor, otherChannelId: channelId, otherTitle: title)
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
        if targetName == nil, preferredDisplayId == nil {
            return defaultDisplay(from: displays)
        }
        let targetName = targetName ?? defaultDisplayName(from: displays)
        if let preferredDisplayUUID, let sameMonitor = displays.first(where: { $0.uuid == preferredDisplayUUID }) {
            return sameMonitor
        }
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
