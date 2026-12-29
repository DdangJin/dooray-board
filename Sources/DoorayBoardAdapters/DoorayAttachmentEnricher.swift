import CoreFoundation
import DoorayBoardCore
import Foundation
import SQLite3

public struct DoorayChannelLogEntry: Equatable, Sendable {
    public let id: String
    public let channelLogId: String?
    public let channelId: String
    public let seq: Int64
    public let type: Int
    public let senderId: String?
    public let senderName: String?
    public let sentAt: Date
    public let text: String
    public let isBotMessage: Bool
    public let mentionedMemberIds: Set<String>
    var rawText: String?
    // The same message in other languages, as notifications would show it.
    var translations: [String] = []
    /// What the row says happened to the message since it was sent.
    var change: MessageChange.Kind?
    var hasUnverifiedMemberSender = false
    /// An AI bot's intermediate output, which Messenger never announces.
    var isReasoning = false
    // The thread started from this row, and when it last received a reply.
    var threadChannelId: String?
    var threadUpdatedAt: Date?
    public let attachment: NotificationAttachment?
    public let fileName: String?
    public let isImageFile: Bool

    static func fileName(in file: [String: Any]?) -> String? {
        if let name = file?["fileName"] as? String, !name.isEmpty { return name }
        if let title = file?["title"] as? String, !title.isEmpty { return title }
        return nil
    }

    private static let maxEditedTextLength = 10_000

    /// An edited row's latest text as a notification would show it.
    static func editedText(of row: [String: Any]) -> String? {
        guard ServerLogContent.isEdited(row) else { return nil }
        var row = row
        if let latest = row[RecentOriginals.latestTextKey] { row["text"] = latest }
        guard case .message(let content) = ServerLogContent.resolve(row), let raw = content["text"] as? String,
              raw != fileName(in: content["file"] as? [String: Any]) else { return nil }
        let text = MessageParser.cleanBodyPreservingPrefix(
            MessageParser.prepareServerLogText(raw, normalizeMentions: DoorayTextNormalizer.normalizeMentions)
        )
        return text.isEmpty ? nil : String(text.prefix(maxEditedTextLength))
    }

    static func matchesChannel(in log: [String: Any], expected: String?) -> Bool {
        // Only an absent field can inherit the request's channel.
        guard let value = log["channelId"] else { return true }
        guard let channelId = value as? String else { return false }
        return expected == nil || channelId == expected
    }

    static func positiveSequence(in log: [String: Any]) -> Int64? {
        guard let seq = wireSequence(log["seq"]), seq > 0 else { return nil }
        return seq
    }

    static func wireSequence(_ value: Any?) -> Int64? {
        let text: String
        if let string = value as? String {
            text = string
        } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            text = number.stringValue
        } else {
            return nil
        }
        guard DoorayDeepLinkResolver.isStrictAsciiDigits(text) else { return nil }
        return Int64(text)
    }

    static func wireTimestampMilliseconds(_ value: Any?) -> Double? {
        // JSONSerialization bridges Boolean literals to NSNumber as well.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let milliseconds = number.doubleValue
        return milliseconds.isFinite ? milliseconds : nil
    }

    /// Dooray names bots on the row but identifies people only by ID.
    var unnamedSenderId: String? {
        guard !isBotMessage, Self.nonempty(senderName) == nil,
              DoorayDeepLinkResolver.isStrictAsciiDigits(senderId) else { return nil }
        return senderId
    }

    func senderName(resolving names: [String: String]) -> String? {
        Self.nonempty(senderName) ?? senderId.flatMap { names[$0] }
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    public var displayText: String {
        // Dooray also sends the filename as text for uploads without a caption.
        if let fileName, !fileName.isEmpty, text.isEmpty || text == fileName {
            return isImageFile ? "[사진] \(fileName)" : "[파일] \(fileName)"
        }
        return text.isEmpty && isImageFile ? "[사진]" : text
    }

    public init(
        id: String,
        channelId: String,
        seq: Int64,
        type: Int,
        senderId: String?,
        senderName: String?,
        sentAt: Date,
        text: String,
        isBotMessage: Bool,
        attachment: NotificationAttachment?,
        fileName: String? = nil,
        isImageFile: Bool = false,
        channelLogId: String? = nil,
        mentionedMemberIds: Set<String> = []
    ) {
        self.id = id
        self.mentionedMemberIds = mentionedMemberIds
        self.channelLogId = channelLogId
        self.channelId = channelId
        self.seq = seq
        self.type = type
        self.senderId = senderId
        self.senderName = senderName
        self.sentAt = sentAt
        self.text = text
        self.isBotMessage = isBotMessage
        self.attachment = attachment
        self.fileName = fileName
        self.isImageFile = isImageFile
    }
}

public struct DoorayThreadChannelSummary: Equatable, Sendable {
    public let isFollowing: Bool
    let hasCompleteMembership: Bool
    public let viewerId: String?
    public let channelId: String
    public let parentChannelId: String?
    public let parentChannelTitle: String?
    public let parentChannelOpponentId: String?
    public let parentChannelLogId: String?
    public let rootMessageText: String?
    public let title: String?
    public let seq: Int64
    public let readSeq: Int64
    public let unreadCount: Int
    public let updatedAt: Date
    public let recentEntries: [DoorayChannelLogEntry]

    public init(
        isFollowing: Bool,
        viewerId: String? = nil,
        channelId: String,
        parentChannelId: String?,
        parentChannelTitle: String?,
        parentChannelOpponentId: String?,
        parentChannelLogId: String?,
        rootMessageText: String?,
        title: String?,
        seq: Int64,
        readSeq: Int64,
        unreadCount: Int,
        updatedAt: Date,
        recentEntries: [DoorayChannelLogEntry],
        hasCompleteMembership: Bool = true
    ) {
        self.channelId = channelId
        self.isFollowing = isFollowing
        self.hasCompleteMembership = hasCompleteMembership
        self.viewerId = viewerId
        self.parentChannelId = parentChannelId
        self.parentChannelTitle = parentChannelTitle
        self.parentChannelOpponentId = parentChannelOpponentId
        self.parentChannelLogId = parentChannelLogId
        self.rootMessageText = rootMessageText
        self.title = title
        self.seq = seq
        self.readSeq = readSeq
        self.unreadCount = unreadCount
        self.updatedAt = updatedAt
        self.recentEntries = recentEntries
    }
}

public struct DoorayThreadChannelsSnapshot: Equatable, Sendable {
    public let threads: [DoorayThreadChannelSummary]
    public let failedChannelIds: Set<String>
    public let nonThreadChannelIds: Set<String>

    public init(
        threads: [DoorayThreadChannelSummary], failedChannelIds: Set<String> = [], nonThreadChannelIds: Set<String> = []
    ) {
        self.threads = threads
        self.failedChannelIds = failedChannelIds
        self.nonThreadChannelIds = nonThreadChannelIds
    }
}

public struct DoorayChannelLogsPage: Equatable, Sendable {
    public let entries: [DoorayChannelLogEntry]
    /// True if earlier rows exist or the server did not say whether they exist.
    public let hasPrev: Bool
    let hasUndecodableRows: Bool

    public init(entries: [DoorayChannelLogEntry], hasPrev: Bool) {
        self.init(entries: entries, hasPrev: hasPrev, hasUndecodableRows: false)
    }

    init(entries: [DoorayChannelLogEntry], hasPrev: Bool, hasUndecodableRows: Bool) {
        self.entries = entries
        self.hasPrev = hasPrev
        self.hasUndecodableRows = hasUndecodableRows
    }
}

public protocol ChannelLogsFetching: AnyObject, Sendable {
    func fetchRecentChannelLogs(
        channelId: String,
        limit: Int,
        bypassLogCache: Bool,
        completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
    )

    func fetchThreadChannels(
        channelIds: [String],
        expectedHost: String?,
        completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
    )

    func resolveMemberNames(
        memberIds: Set<String>,
        completion: @escaping @Sendable ([String: String]) -> Void
    )
}

public extension ChannelLogsFetching {
    func fetchThreadChannels(
        channelIds: [String],
        expectedHost: String?,
        completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
    ) {
        completion(channelIds.isEmpty ? DoorayThreadChannelsSnapshot(threads: []) : nil)
    }

    func resolveMemberNames(
        memberIds: Set<String>,
        completion: @escaping @Sendable ([String: String]) -> Void
    ) {
        _ = memberIds
        completion([:])
    }
}

// A local ownership epoch, not a credential or member identifier.
protocol AuthenticatedSessionObserving: Sendable {
    var authenticatedSessionGeneration: UInt64 { get }
    func beginTrackingThreadSession() -> UInt64
}

private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class DoorayAttachmentEnricher: @unchecked Sendable, AttachmentEnricherPort, RoomDirectoryFetching,
    ChannelLogsFetching, AuthenticatedSessionObserving {
    public static let defaultMentionNormalizer: @Sendable (String) -> String = { raw in
        DoorayTextNormalizer.normalizeMentions(raw)
    }

    public static let defaultIsBotLike: @Sendable (DoorayNotification) -> Bool = { notification in
        NotificationClassifier.isBotLike(title: notification.title, parsedSender: notification.sender, rawBody: notification.cleanBody, isThread: notification.isThread)
    }

    private static let publicMultiPartSuffixes: Set<String> = [
        "co.kr", "or.kr", "go.kr", "ac.kr", "ne.kr", "re.kr",
        "co.jp", "ne.jp", "or.jp",
        "co.uk", "org.uk",
        "com.au", "com.cn", "com.tw", "com.sg", "com.hk",
    ]

    private static let authFailureStatusCodes: Set<Int> = [301, 302, 303, 307, 308, 401, 403]

    private let cookieDBPath: String
    private let deepLinkResolver: any DeepLinkResolverPort
    private let clock: any ClockPort
    private let uptime: @Sendable () -> TimeInterval
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private var envelopeAnomalies = AnomalyCounter()
    private let callbackQueue: DispatchQueue?
    private let mentionNormalizer: @Sendable (String) -> String
    private let preferredLanguages: @Sendable () -> [String]
    private let isBotLike: @Sendable (DoorayNotification) -> Bool

    private let enrichQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.enrich", qos: .utility)
    private let mediaPreview = MediaPreview()
    let recentOriginals = RecentOriginals()
    private let cookieLock = NSLock()
    private let redirectDelegate = NoRedirectSessionDelegate()
    private let session: URLSession
    private let ownsSession: Bool

    private struct CookieFileSignature: Equatable {
        let db: StatSnapshot
        let wal: StatSnapshot

        static func capture(dbPath: String) -> CookieFileSignature {
            CookieFileSignature(
                db: StatSnapshot.capture(path: dbPath),
                wal: StatSnapshot.capture(path: dbPath + "-wal")
            )
        }
    }

    private struct SessionCookie: Equatable {
        let host: String
        let value: String
        let sig: CookieFileSignature
    }

    private var cachedCookie: (session: SessionCookie, fetchedAtUptime: TimeInterval)?
    private var cachedCookieMiss: (host: String, sig: CookieFileSignature, fetchedAtUptime: TimeInterval)?
    private var rejectedCookieCache: [String: (cookie: String, sig: CookieFileSignature, failedAtUptime: TimeInterval)] = [:]
    private var _cookieSQLiteReadCount: Int = 0
    private var lastCookieMissLogUptime: TimeInterval?
    private let cookieCacheTTL: TimeInterval = 900.0
    private let cookieMissCacheTTL: TimeInterval = 30.0
    private let rejectedCookieCooldown: TimeInterval = 60.0
    private let channelLogsCacheTTL: TimeInterval = 2.5
    private let memberNameHitTTL: TimeInterval = 86_400.0
    private let memberNameMissTTL: TimeInterval = 300.0
    private let maxMemberNameCacheEntries = 500
    private struct ChannelLogsRequest: Hashable {
        let channelId: String
        let limit: Int
        let generation: UInt64
        let requiredAccount: String?
        let roomConnectionID: UUID?
    }

    private struct ChannelLogsWaiter {
        let completion: (_ logs: [[String: Any]]?, _ hasPrev: Bool, _ didSucceed: Bool) -> Void
        let enrichment: EnrichmentKey?
    }

    private var inFlightByChannel: [ChannelLogsRequest: [ChannelLogsWaiter]] = [:]
    private enum ThreadDetail {
        case thread(DoorayThreadChannelSummary)
        case notThread
        case failed
    }

    private enum WAPIOperation: Sendable {
        case mediaPreview
        case threadDetail(String)
        case socketAuthorization
        case members
        case channelLogs(String)
        case rooms(String?)
        case notificationSettings

        var measurement: MemoryOperation? {
            switch self {
            case .threadDetail: .threadDetailRequest
            case .channelLogs: .channelLogsRequest
            case .members: .memberRequest
            case .socketAuthorization: .socketAuthorization
            case .rooms, .notificationSettings: nil
            case .mediaPreview: nil // Already covers the entire download, including any retry.
            }
        }

        func failureFields(reason: LogValue, statusCode: Int?, errorCode: Int?) -> [String: LogValue] {
            var fields: [String: LogValue] = ["reason": reason]
            if let statusCode { fields["statusCode"] = .number(statusCode) }
            if let errorCode { fields["errorCode"] = .number(errorCode) }
            switch self {
            case .mediaPreview:
                fields["operation"] = "mediaPreview"
            case .threadDetail(let id):
                fields["operation"] = "threadDetail"
                fields["threadId"] = .id(id)
            case .socketAuthorization:
                fields["operation"] = "socketAuthorization"
            case .members:
                fields["operation"] = "members"
            case .channelLogs(let id):
                fields["operation"] = "channelLogs"
                fields["channelId"] = .id(id)
            case .rooms(let id):
                fields["operation"] = "rooms"
                fields["channelId"] = .id(id)
            case .notificationSettings:
                fields["operation"] = "notificationSettings"
            }
            return fields
        }
    }

    // The batch and per-channel waiters are owned by enrichQueue until deinit.
    private final class ThreadDetailBatch {
        var remaining: Int
        var summaries: [DoorayThreadChannelSummary] = []
        var nonThreadChannelIds: Set<String> = []
        var failedChannelIds: Set<String>

        init(remaining: Int, failedChannelIds: Set<String>) {
            self.remaining = remaining
            self.failedChannelIds = failedChannelIds
        }
    }

    private var threadDetailWaiters: [String: [(String, ThreadDetail) -> Void]] = [:]
    private var pendingThreadDetails: Set<String> = []
    private var activeThreadDetails: [String: WAPIRequestCancellation] = [:]
    private var detailOfflineUntilUptime: TimeInterval?
    private var recoveryGeneration: UInt64 = 0
    // Like thread details, member-name batches and their waiters are owned by enrichQueue until deinit.
    private final class MemberNameBatch {
        var remaining: Int
        var names: [String: String]

        init(remaining: Int, names: [String: String]) {
            self.remaining = remaining
            self.names = names
        }
    }

    private struct MemberNameKey: Hashable {
        let id: String
        let requiredAccount: String?
    }

    private struct MemberNameRequest: Hashable {
        let member: MemberNameKey
        let generation: UInt64
    }

    private var inFlightMemberWaiters: [MemberNameRequest: [(String, String?) -> Void]] = [:]
    // Keep wire bytes, not the much larger JSON object graph, between lookups.
    private struct CachedLogs {
        let channelId: String
        let requiredAccount: String?
        let data: Data
        let limit: Int
        let expiryUptime: TimeInterval
    }
    private var channelLogsCache: [CachedLogs] = []
    private var cachedLogBytes = 0
    private var logExpiryToken: (any SchedulerToken)?
    private var memberNameCache: [MemberNameKey: (name: String?, fetchedAtUptime: TimeInterval)] = [:]
    private var purgeGeneration: UInt64 = 0
    private struct Tenant: Equatable, Sendable {
        var host: String?
        var generation: UInt64 = 0
    }

    // Critical pressure invalidates queued attachment results before asynchronous cleanup runs.
    private let attachmentDeliveryLock = NSLock()
    private var criticalAttachmentGeneration: UInt64 = 0
    private var appliedCriticalAttachmentGeneration: UInt64 = 0 // enrichQueue only

    // Tenant changes end result ownership independently of memory pressure.
    private let tenantLock = NSLock()
    private var observedTenant = Tenant()
    private var observedSession: (signature: CookieFileSignature, value: String?)?
    private var authenticatedMember: (owner: Tenant, discriminator: String, id: String)?
    // Before the first profile, only the credential session can own server reads.
    // Legacy-only log processing does not claim that ownership.
    private enum ProvisionalScope { case legacy, legacyAfterBoundary, trackingThreads }
    private var provisionalScope = ProvisionalScope.legacy
    private var profiledLogHosts: Set<String> = [] // Process-local evidence, never persisted.
    private var accountGeneration: UInt64 = 0
    private var tenant = Tenant() // Last generation applied to state on enrichQueue.
    private struct EnrichmentKey: Hashable {
        let notificationId: UUID
        let channelId: String
    }
    private var attemptedKeys: [EnrichmentKey] = []
    private var attemptedKeySet: Set<EnrichmentKey> = []
    // A late callback may finish only the flight that owns it, never a replacement for the same key.
    private struct EnrichmentFlight {
        let generation: UInt64
        let notification: DoorayNotification
        let channelId: String
        let canRetryWithFreshSession: Bool
        let requiredAccount: String?
        var callbacks: [@Sendable (UUID, NotificationAttachment?) -> Void]
        var retry: (serial: UInt64, token: any SchedulerToken, awaitingProfile: Bool)?
    }

    private var enrichmentFlights: [EnrichmentKey: EnrichmentFlight] = [:]
    private var retrySerial: UInt64 = 0
    private let maxAttemptedHistory = 300

    private struct AttachmentRow: Hashable {
        enum Identity: Hashable { case id(String), sequence(Int64) }
        let channelId: String
        let identity: Identity
    }

    private let attachmentClaimLock = NSLock()
    private var attachmentClaims: [AttachmentRow: UUID] = [:]
    private var attachmentClaimOrder: [EnrichmentKey] = []
    private var attachmentRowsByDelivery: [EnrichmentKey: (id: AttachmentRow?, sequence: AttachmentRow?, sentAt: TimeInterval)] = [:]
    private var retiredAttachmentRows: [(id: AttachmentRow?, sequence: AttachmentRow?)] = []
    private var retiredAttachmentSentAt: [String: TimeInterval] = [:]
    private var retiredAttachmentChannels: [String] = []
    private static let attachmentBurstWindow: TimeInterval = 5
    private static let enrichmentLogLimit = 10

    // Each photo path includes the room and file identity. Stickers can legitimately share one asset.
    // Owned by enrichQueue; reserve before downloading so coalesced log waiters cannot reuse it.
    private var photoReservations: Set<String> = []
    private var photoClaims: [String: UUID] = [:]
    private var photoClaimOrder: [String] = []

    public var hasCachedCookieForTesting: Bool {
        cookieLock.lock()
        defer { cookieLock.unlock() }
        return cachedCookie != nil
    }

    public var cookieSQLiteReadCountForTesting: Int {
        cookieLock.lock()
        defer { cookieLock.unlock() }
        return _cookieSQLiteReadCount
    }

    public var hasPendingRetryForTesting: Bool {
        enrichQueue.sync {
            enrichmentFlights.values.contains { $0.retry != nil }
        }
    }

    var cachedLogCountForTesting: Int { enrichQueue.sync { channelLogsCache.count } }

    public var attemptedCountForTesting: Int {
        enrichQueue.sync {
            attemptedKeys.count
        }
    }

    public init(
        cookieDBPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayCookieDBRelativePath),
        deepLinkResolver: any DeepLinkResolverPort = DoorayDeepLinkResolver(),
        session: URLSession? = nil,
        clock: any ClockPort = SystemClock(),
        logCacheUptime: @escaping @Sendable () -> TimeInterval = {
            Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        },
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        mentionNormalizer: @escaping @Sendable (String) -> String = DoorayAttachmentEnricher.defaultMentionNormalizer,
        preferredLanguages: @escaping @Sendable () -> [String] = { Locale.preferredLanguages },
        isBotLike: @escaping @Sendable (DoorayNotification) -> Bool = DoorayAttachmentEnricher.defaultIsBotLike
    ) {
        self.cookieDBPath = cookieDBPath
        self.deepLinkResolver = deepLinkResolver
        self.clock = clock
        self.uptime = logCacheUptime
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.mentionNormalizer = mentionNormalizer
        self.preferredLanguages = preferredLanguages
        self.isBotLike = isBotLike
        self.scheduler = scheduler ?? DispatchScheduler(queue: enrichQueue)

        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 4.0
            cfg.timeoutIntervalForResource = 6.0
            cfg.httpShouldSetCookies = false
            cfg.httpCookieAcceptPolicy = .never
            cfg.urlCache = nil
            self.session = URLSession(configuration: cfg, delegate: redirectDelegate, delegateQueue: nil)
            self.ownsSession = true
        }
    }

    deinit {
        logExpiryToken?.cancel()
        if ownsSession {
            session.invalidateAndCancel()
        }
        cancelEnrichmentFlights()
        let leftoverChannelWaiters = Array(inFlightByChannel.values.joined())
        inFlightByChannel.removeAll()
        for waiter in leftoverChannelWaiters {
            waiter.completion(nil, false, false)
        }
        for request in activeThreadDetails.values { request.cancel() }
        for (id, waiters) in threadDetailWaiters {
            for waiter in waiters {
                waiter(id, .failed)
            }
        }
        for (request, waiters) in inFlightMemberWaiters {
            for waiter in waiters {
                waiter(request.member.id, nil)
            }
        }
    }

    public func shouldEnrich(_ notification: DoorayNotification) -> Bool {
        guard !notification.isTest,
              notification.attachment == nil,
              DoorayDeepLinkResolver.isStrictAsciiDigits(notification.channelId) else {
            return false
        }
        return notification.mediaKind != nil || notification.priority == .bot
            || isBotLike(notification)
            || (notification.sender == nil
                && NotificationClassifier.looksLikeAttachmentOnlyWebhookCandidate(notification.cleanBody))
    }

    public func enrich(
        notification: DoorayNotification,
        channelId: String,
        completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
    ) {
        enrich(notification: notification, channelId: channelId, bypassAttemptCache: false, completion: completion)
    }

    public func enrich(
        notification: DoorayNotification,
        channelId: String,
        bypassAttemptCache: Bool,
        completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
    ) {
        let cbQueue = callbackQueue
        let key = EnrichmentKey(notificationId: notification.id, channelId: channelId)
        enrichQueue.async { [weak self] in
            guard let self else {
                Self.deliverCompletion(completion, on: cbQueue, id: key.notificationId, attachment: nil)
                return
            }
            let tenant = self.currentTenant()
            let (profile, generation) = self.tenantLock.withLock {
                (self.authenticatedMember, self.accountGeneration)
            }
            let confirmed = profile?.owner == tenant
            // A known host's replacement session must confirm its member before enriching.
            // Without a previous profile, keep the credential-only path.
            guard let host = tenant.host, notification.tenantHost == nil || notification.tenantHost == host,
                  notification.roomReadAccountGeneration.map({ $0 == generation }) ?? true,
                  profile?.owner.host != host || confirmed else {
                Self.deliverCompletion(completion, on: cbQueue, id: key.notificationId, attachment: nil)
                return
            }
            if self.enrichmentFlights[key] != nil {
                self.enrichmentFlights[key]?.callbacks.append(completion)
                return
            }
            guard (bypassAttemptCache || !self.attemptedKeySet.contains(key)),
                  DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else {
                Self.deliverCompletion(completion, on: cbQueue, id: key.notificationId, attachment: nil)
                return
            }
            self.startEnrichment(
                notification: notification, key: key, tenant: tenant, callbacks: [completion],
                canRetryWithFreshSession: true, requiredAccount: confirmed ? profile?.discriminator : nil
            )
        }
    }

    private func startEnrichment(
        notification: DoorayNotification, key: EnrichmentKey, tenant: Tenant,
        callbacks: [@Sendable (UUID, NotificationAttachment?) -> Void], canRetryWithFreshSession: Bool,
        requiredAccount: String?
    ) {
        let generation = purgeGeneration
        enrichmentFlights[key] = EnrichmentFlight(
            generation: generation, notification: notification, channelId: key.channelId,
            canRetryWithFreshSession: canRetryWithFreshSession, requiredAccount: requiredAccount, callbacks: callbacks
        )
        if let requiredAccount {
            let confirmed = confirmedAccount(for: tenant)
            guard confirmed == requiredAccount else {
                if confirmed == nil, !canRetryWithFreshSession {
                    awaitProfileForEnrichment(key, generation: generation)
                } else {
                    finishEnrichment(key, generation: generation, attachment: nil)
                }
                return
            }
        }

        // Join an ongoing fetch so its earlier deliveries match first. Only an exact
        // text match is strong enough to claim a row without looking for fresher logs.
        let request = ChannelLogsRequest(
            channelId: key.channelId, limit: Self.enrichmentLogLimit, generation: generation,
            requiredAccount: requiredAccount, roomConnectionID: nil
        )
        if notification.mediaKind == nil, inFlightByChannel[request] == nil,
           let cached = cachedLogs(channelId: key.channelId, limit: 0, requiredAccount: requiredAccount),
           let attachment = matchEnrichmentAttachmentLocked(
               in: cached.logs, for: notification, channelId: key.channelId, scope: .cached
           ) {
            finishEnrichment(key, generation: generation, attachment: attachment, markAttempted: true)
            return
        }
        performEnrichLocked(notification: notification, key: key, tenant: tenant, generation: generation, mayRetry: true)
    }

    private func awaitProfileForEnrichment(_ key: EnrichmentKey, generation: UInt64) {
        retrySerial &+= 1
        let serial = retrySerial
        // Allow an independently triggered profile request to finish; never start one here.
        let token = scheduler.scheduleOnce(after: 7) { [weak self] in
            self?.enrichQueue.async { [weak self] in
                guard let self, self.enrichmentFlights[key]?.retry?.serial == serial else { return }
                self.finishEnrichment(key, generation: generation, attachment: nil)
            }
        }
        enrichmentFlights[key]?.retry = (serial, token, true)
    }

    private func resumeEnrichmentsAfterProfile(tenant: Tenant) {
        // Preserve the order of deliveries on the rejected page when rejoining their fetch.
        let waiting = enrichmentFlights.compactMap { key, flight in
            flight.retry.flatMap { $0.awaitingProfile ? (key: key, serial: $0.serial) : nil }
        }.sorted { $0.serial < $1.serial }
        for (key, _) in waiting {
            guard let flight = enrichmentFlights[key] else { continue }
            guard flight.generation == purgeGeneration, hasConfirmedAccount(flight.requiredAccount, for: tenant) else {
                finishEnrichment(key, generation: flight.generation, attachment: nil)
                continue
            }
            flight.retry?.token.cancel()
            enrichmentFlights[key]?.retry = nil
            performEnrichLocked(
                notification: flight.notification, key: key, tenant: tenant,
                generation: flight.generation, mayRetry: true
            )
        }
    }

    private func performEnrichLocked(
        notification: DoorayNotification,
        key: EnrichmentKey,
        tenant: Tenant,
        generation: UInt64,
        mayRetry: Bool
    ) {
        guard let flight = enrichmentFlights[key], flight.generation == generation else { return }
        let requiredAccount = flight.requiredAccount
        let channelId = key.channelId
        fetchChannelLogsOnQueue(
            channelId: channelId, limit: Self.enrichmentLogLimit, bypassLogCache: true, tenant: tenant,
            requiredAccount: requiredAccount, enrichment: key
        ) { [weak self] logs, didSucceed in
            guard let self, self.enrichmentFlights[key]?.generation == generation else { return }
            guard self.purgeGeneration == generation,
                  self.hasConfirmedAccount(requiredAccount, for: tenant) else {
                self.finishEnrichment(key, generation: generation, attachment: nil)
                return
            }
            let isPhoto = notification.mediaKind == .photo
            if let logs, let path = MediaPreview.path(in: logs, for: notification, channelId: channelId),
               !isPhoto || self.reservePhoto(path, for: key.notificationId) {
                let finishDownload = self.logger?.beginMemoryMeasurement(.imageDownload)
                self.fetchAuthenticatedWAPIAsync(
                    path: path, operation: .mediaPreview, tenant: tenant, requiredAccount: requiredAccount
                ) { [weak self] data, owner in
                    finishDownload?()
                    guard let self else { return }
                    let currentData = owner == tenant && self.observeTenant() == tenant
                        && self.hasConfirmedAccount(requiredAccount, for: tenant) ? data : nil
                    self.mediaPreview.prepare(currentData, logger: self.logger) { [weak self] preview in
                        self?.enrichQueue.async { [weak self] in
                            guard let self else { return }
                            guard self.currentTenant() == tenant, self.purgeGeneration == generation else {
                                self.finishEnrichment(key, generation: generation, attachment: nil)
                                return
                            }
                            let isVerified = self.hasConfirmedAccount(requiredAccount, for: tenant)
                            if isPhoto {
                                self.finishPhoto(path, for: key.notificationId, succeeded: isVerified && preview != nil)
                            }
                            let attachment = (isVerified ? preview : nil).map {
                                NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: $0)
                            }
                            self.finishEnrichment(key, generation: generation, attachment: attachment, markAttempted: isVerified)
                        }
                    }
                }
                return
            }
            if notification.mediaKind == nil, let logs,
               let attachment = self.matchEnrichmentAttachmentLocked(in: logs, for: notification, channelId: channelId) {
                self.finishEnrichment(key, generation: generation, attachment: attachment, markAttempted: true)
                return
            }
            if mayRetry && didSucceed {
                self.retrySerial &+= 1
                let serial = self.retrySerial
                let token = self.scheduler.scheduleOnce(after: 1.0) { [weak self] in
                    self?.enrichQueue.async { [weak self] in
                        guard let self, self.enrichmentFlights[key]?.retry?.serial == serial else { return }
                        guard self.currentTenant() == tenant, self.purgeGeneration == generation,
                              self.hasConfirmedAccount(requiredAccount, for: tenant) else {
                            self.finishEnrichment(key, generation: generation, attachment: nil)
                            return
                        }
                        self.enrichmentFlights[key]?.retry = nil
                        self.performEnrichLocked(
                            notification: notification, key: key, tenant: tenant, generation: generation, mayRetry: false
                        )
                    }
                }
                self.enrichmentFlights[key]?.retry = (serial, token, false)
                return
            }
            self.finishEnrichment(key, generation: generation, attachment: nil, markAttempted: didSucceed)
        }
    }

    private func reservePhoto(_ path: String, for delivery: UUID) -> Bool {
        if let owner = photoClaims[path] { return owner == delivery }
        return photoReservations.insert(path).inserted
    }

    private func finishPhoto(_ path: String, for delivery: UUID, succeeded: Bool) {
        guard photoReservations.remove(path) != nil, succeeded else { return }
        photoClaims[path] = delivery
        photoClaimOrder.append(path)
        if photoClaimOrder.count > maxAttemptedHistory {
            photoClaims.removeValue(forKey: photoClaimOrder.removeFirst())
        }
    }

    private func matchEnrichmentAttachmentLocked(
        in logs: [[String: Any]], for notification: DoorayNotification, channelId: String,
        scope: AttachmentMatchScope = .fresh
    ) -> NotificationAttachment? {
        if !logs.isEmpty, !notification.cleanBody.isEmpty,
           notification.channelLogId == nil, notification.channelSeq == nil {
            let sender = Self.normalizedAttachmentSender(notification.sender)
            let earlierRetries = enrichmentFlights.values.filter { flight in
                let earlier = flight.notification
                let interval = notification.deliveredDate.timeIntervalSince(earlier.deliveredDate)
                // Equal delivery times retain the OS database's record order.
                let precedes = interval > 0 || (interval == 0 && earlier.recId > 0
                    && earlier.recId < notification.recId && earlier.osDatabaseEpoch == notification.osDatabaseEpoch)
                return flight.retry?.awaitingProfile == false && flight.generation == purgeGeneration && flight.channelId == channelId
                    && hasConfirmedAccount(flight.requiredAccount, for: tenant)
                    && earlier.mediaKind == nil && precedes && interval <= Self.attachmentBurstWindow
                    && earlier.cleanBody.caseInsensitiveCompare(notification.cleanBody) == .orderedSame
                    && Self.normalizedAttachmentSender(earlier.sender) == sender
                    && (sender != nil || earlier.title == notification.title)
            }.sorted {
                ($0.notification.deliveredDate, $0.notification.recId)
                    < ($1.notification.deliveredDate, $1.notification.recId)
            }

            // A page that arrived during another delivery's retry delay may already contain its row.
            for flight in earlierRetries {
                let earlier = flight.notification
                let attachment = attachmentClaimLock.withLock {
                    claimMatchingAttachmentLocked(in: logs, for: earlier, channelId: channelId, scope: .recentExact)
                }
                if let attachment {
                    let key = EnrichmentKey(notificationId: earlier.id, channelId: channelId)
                    finishEnrichment(key, generation: flight.generation, attachment: attachment, markAttempted: true)
                }
            }
        }
        return attachmentClaimLock.withLock {
            claimMatchingAttachmentLocked(in: logs, for: notification, channelId: channelId, scope: scope)
        }
    }

    private func finishEnrichment(
        _ key: EnrichmentKey, generation: UInt64, attachment: NotificationAttachment?, markAttempted: Bool = false
    ) {
        guard enrichmentFlights[key]?.generation == generation,
              let flight = enrichmentFlights.removeValue(forKey: key) else { return }
        flight.retry?.token.cancel()
        let isCurrent = purgeGeneration == generation && hasConfirmedAccount(flight.requiredAccount, for: tenant)
        if isCurrent && markAttempted { markAttemptedLocked(key) }
        let deliveryGeneration = appliedCriticalAttachmentGeneration
        for callback in flight.callbacks {
            deliverTenantResult(
                isCurrent ? attachment : nil, fallback: nil, tenant: tenant, requiredAccount: flight.requiredAccount
            ) { [weak self] result in
                guard let result, let self,
                      self.attachmentDeliveryLock.withLock({ self.criticalAttachmentGeneration == deliveryGeneration }) else {
                    callback(key.notificationId, nil)
                    return
                }
                callback(key.notificationId, result)
            }
        }
    }

    private func cancelEnrichmentFlights() {
        let flights = enrichmentFlights
        enrichmentFlights.removeAll()
        for (key, flight) in flights {
            flight.retry?.token.cancel()
            for callback in flight.callbacks {
                Self.deliverCompletion(callback, on: callbackQueue, id: key.notificationId, attachment: nil)
            }
        }
    }

    public func probeLatestAttachment(channelId: String) -> (summary: String, attachment: NotificationAttachment)? {
        guard DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else { return nil }
        final class ProbeBox: @unchecked Sendable {
            let lock = NSLock()
            var result: (summary: String, attachment: NotificationAttachment)?
        }
        let semaphore = DispatchSemaphore(value: 0)
        let box = ProbeBox()

        enrichQueue.async { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            let tenant = self.currentTenant()
            self.fetchChannelLogsOnQueue(channelId: channelId, limit: 5, bypassLogCache: true, tenant: tenant) { [weak self] logs, _ in
                if let self, let logs {
                    for log in logs.reversed() {
                        guard DoorayChannelLogEntry.matchesChannel(in: log, expected: channelId),
                              case .message(let content) = ServerLogContent.resolve(log),
                              let att = self.extractAttachment(from: content) else { continue }
                        let summary = self.cleanAttachmentText(content["text"] as? String) ?? ""
                        box.lock.lock()
                        box.result = (summary, att)
                        box.lock.unlock()
                        break
                    }
                }
                semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + 15.0) == .timedOut {
            return nil
        }
        box.lock.lock()
        let probeResult = box.result
        box.lock.unlock()
        return probeResult
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        if critical {
            attachmentDeliveryLock.withLock { criticalAttachmentGeneration &+= 1 }
            recentOriginals.removeAll()
        }
        cookieLock.withLock {
            cachedCookie = nil
            cachedCookieMiss = nil
            rejectedCookieCache.removeAll()
        }
        enrichQueue.async { [weak self] in
            guard let self else { return }
            self.invalidateLogCache()
            if critical {
                self.appliedCriticalAttachmentGeneration &+= 1
                self.memberNameCache.removeAll()
                self.cancelEnrichmentFlights()
                if self.attemptedKeys.count > 100 {
                    let excess = self.attemptedKeys.count - 100
                    for key in self.attemptedKeys.prefix(excess) {
                        self.attemptedKeySet.remove(key)
                    }
                    self.attemptedKeys.removeFirst(excess)
                }
            }
        }
    }

    private func invalidateLogCache() {
        purgeGeneration &+= 1
        photoReservations.removeAll()
        logExpiryToken?.cancel()
        logExpiryToken = nil
        channelLogsCache.removeAll()
        cachedLogBytes = 0
    }

    var authenticatedSessionGeneration: UInt64 { observeTenant().generation }

    func beginTrackingThreadSession() -> UInt64 {
        observeTenant(trackingThreads: true).generation
    }

    // A passive snapshot of delivery ownership. After a profile confirms the
    // member, credential rotation alone does not identify another account.
    public var observedAccountGeneration: UInt64 { tenantLock.withLock { accountGeneration } }

    // A changed session is not the connected member until its own profile confirms it.
    public func confirmedRoomAccountGeneration(forHost host: String?, memberId: String? = nil) -> UInt64? {
        guard let host else { return nil }
        let tenant = observeTenant()
        guard tenant.host == host else { return nil }
        let expected = memberId.map { DoorayDeepLinkResolver.accountDiscriminator(host: host, memberId: $0) }
        return tenantLock.withLock {
            guard observedTenant == tenant, let member = authenticatedMember, member.owner == tenant,
                  expected == nil || member.discriminator == expected else { return nil }
            return accountGeneration
        }
    }

    /// The member that owns the observed session, for building links. Memory only.
    public func confirmedMemberId(forHost host: String?) -> String? {
        tenantLock.withLock {
            guard let member = authenticatedMember, member.owner == observedTenant, member.owner.host == host else { return nil }
            return member.id
        }
    }

    // Messenger rewrites the cookie file every few minutes without changing the session.
    // Compare the value only when the file changed, and leave adopting a different one
    // to the normal session observer. Called under tenantLock.
    private func isObservedSessionCurrentLocked() -> Bool {
        guard let observedSession, let value = observedSession.value, let host = observedTenant.host else { return false }
        let signature = CookieFileSignature.capture(dbPath: cookieDBPath)
        if observedSession.signature == signature { return true }
        guard readSessionCookie(host: host, sig: signature)?.value == value else { return false }
        self.observedSession = (signature, value)
        return true
    }

    // The log watcher consumes observed ownership without requesting a profile. A changed
    // session can invalidate that snapshot before a normal session observer runs,
    // including while the connection is paused.
    public func observedLogAccount(forHost host: String?) -> DoorayLogWatcher.AccountScope {
        tenantLock.withLock {
            if let host, let member = authenticatedMember, member.owner.host == host, member.owner == observedTenant,
               isObservedSessionCurrentLocked() {
                return .init(generation: accountGeneration, discriminator: member.discriminator,
                             session: .confirmed(member.owner.generation))
            }
            if let host {
                let provisionalFilesChanged = authenticatedMember == nil && provisionalScope == .trackingThreads
                    && observedTenant.host == host && observedSession?.value != nil && !isObservedSessionCurrentLocked()
                if profiledLogHosts.contains(host) || provisionalFilesChanged {
                    return .init(generation: accountGeneration, session: .awaitingProfile)
                }
            }
            return .init(generation: accountGeneration)
        }
    }

    public func matchesObservedThreadViewer(host: String, memberId: String) -> Bool {
        guard let observed = tenantLock.withLock({
            authenticatedMember.flatMap { $0.owner.host == host ? $0.discriminator : nil }
        }) else { return true }
        return observed == DoorayDeepLinkResolver.accountDiscriminator(host: host, memberId: memberId)
    }

    private func confirmedAccount(for tenant: Tenant) -> String? {
        tenantLock.withLock {
            guard let member = authenticatedMember, member.owner == tenant else { return nil }
            return member.discriminator
        }
    }

    private func confirmedRoomAccount(for scope: RoomRequestScope, tenant: Tenant) -> String? {
        guard tenant.host == scope.host else { return nil }
        return tenantLock.withLock {
            guard observedTenant == tenant, let member = authenticatedMember,
                  member.owner == tenant, accountGeneration == scope.accountGeneration else { return nil }
            return member.discriminator
        }
    }

    private func hasConfirmedAccount(_ required: String?, for tenant: Tenant) -> Bool {
        guard let required else { return true }
        return confirmedAccount(for: tenant) == required
    }

    private func recordAuthenticatedMember(_ id: String, host: String, owner: Tenant) -> Bool {
        let discriminator = DoorayDeepLinkResolver.accountDiscriminator(host: host, memberId: id)
        return tenantLock.withLock {
            guard observedTenant == owner else { return false }
            if let previous = authenticatedMember {
                if previous.discriminator != discriminator { accountGeneration &+= 1 }
            } else if provisionalScope == .legacyAfterBoundary {
                accountGeneration &+= 1
            }
            authenticatedMember = (owner, discriminator, id)
            profiledLogHosts.insert(host)
            return true
        }
    }

    // Host alone doesn't identify the authenticated session. Recheck the selected
    // credential only when the cookie files change; unrelated DB writes keep ownership.
    private func observeTenant(trackingThreads: Bool = false) -> Tenant {
        tenantLock.withLock {
            let host = DoorayDeepLinkResolver.sanitizeDomain(deepLinkResolver.apiHost)?.lowercased()
            let hostChanged = host != observedTenant.host
            if hostChanged {
                observedSession = nil
            }
            var sessionChanged = false
            if let host {
                let signature = CookieFileSignature.capture(dbPath: cookieDBPath)
                if observedSession?.signature != signature {
                    let value = readSessionCookie(host: host, sig: signature)?.value
                    sessionChanged = value != observedSession?.value
                    // Retry observation if a transient read failed and wasn't a confirmed miss.
                    if value != nil || cookieLock.withLock({ cachedCookieMiss?.host == host && cachedCookieMiss?.sig == signature }) {
                        observedSession = (signature, value)
                    } else {
                        observedSession = nil
                    }
                }
            }
            if hostChanged || sessionChanged {
                if authenticatedMember == nil, observedTenant.generation != 0 {
                    if provisionalScope == .trackingThreads {
                        accountGeneration &+= 1
                    } else {
                        provisionalScope = .legacyAfterBoundary
                    }
                }
                observedTenant = Tenant(host: host, generation: observedTenant.generation &+ 1)
            }
            if authenticatedMember == nil, trackingThreads {
                if provisionalScope == .legacyAfterBoundary { accountGeneration &+= 1 }
                provisionalScope = .trackingThreads
            }
            return observedTenant
        }
    }

    private func currentTenant() -> Tenant {
        let observed = observeTenant()
        guard observed != tenant else { return tenant }
        tenant = observed

        invalidateLogCache()
        memberNameCache.removeAll()
        photoClaims.removeAll()
        photoClaimOrder.removeAll()
        attemptedKeys.removeAll()
        attemptedKeySet.removeAll()
        attachmentClaimLock.withLock {
            attachmentClaims.removeAll()
            attachmentClaimOrder.removeAll()
            attachmentRowsByDelivery.removeAll()
            retiredAttachmentRows.removeAll()
            retiredAttachmentSentAt.removeAll()
            retiredAttachmentChannels.removeAll()
        }
        detailOfflineUntilUptime = nil
        let oldDetails = threadDetailWaiters
        let oldRequests = activeThreadDetails
        threadDetailWaiters.removeAll()
        pendingThreadDetails.removeAll()
        activeThreadDetails.removeAll()
        for request in oldRequests.values { request.cancel() }
        cancelEnrichmentFlights()
        for (id, waiters) in oldDetails {
            for waiter in waiters { waiter(id, .failed) }
        }
        return tenant
    }

    private func deliverTenantResult<Result: Sendable>(
        _ result: Result, fallback: Result, tenant: Tenant, requiredAccount: String? = nil,
        completion: @escaping @Sendable (Result) -> Void
    ) {
        if let callbackQueue {
            callbackQueue.async { [weak self] in
                guard let self, self.observeTenant() == tenant,
                      self.hasConfirmedAccount(requiredAccount, for: tenant) else {
                    completion(fallback)
                    return
                }
                completion(result)
            }
        } else {
            completion(observeTenant() == tenant && hasConfirmedAccount(requiredAccount, for: tenant) ? result : fallback)
        }
    }

    public static func candidateCookieHosts(for rawHost: String?) -> [String] {
        guard let host = DoorayDeepLinkResolver.sanitizeDomain(rawHost)?.lowercased(),
              !host.isEmpty else {
            return []
        }
        var result: [String] = []
        var seen: Set<String> = []
        func appendHost(_ h: String) {
            if !h.isEmpty && seen.insert(h).inserted {
                result.append(h)
            }
        }

        appendHost(".\(host)")
        appendHost(host)

        let parts = host.split(separator: ".").map(String.init)
        if parts.count >= 4 {
            let parent3 = parts.suffix(3).joined(separator: ".")
            if !publicMultiPartSuffixes.contains(parent3) {
                appendHost(".\(parent3)")
            }
        }
        if parts.count >= 3 {
            let parent2 = parts.suffix(2).joined(separator: ".")
            if !publicMultiPartSuffixes.contains(parent2) {
                appendHost(".\(parent2)")
            }
        }
        return result
    }

    public func readSessionCookieForTesting(host: String?) -> String? {
        readSessionCookie(forHost: host)
    }

    public func hasSessionCookie(forHost rawHost: String?) -> Bool {
        readSessionCookie(forHost: rawHost) != nil
    }

    public func extractAttachment(from log: [String: Any]) -> NotificationAttachment? {
        guard let attachments = log["attachments"] as? [[String: Any]] else { return nil }
        var firstValid: NotificationAttachment?
        var fallbackBodyText: String?
        var extraParts: [String] = []
        var validCount = 0

        for item in attachments {
            var title = cleanAttachmentText(item["title"] as? String)
            var text = cleanAttachmentText(item["text"] as? String)
            if let fields = item["fields"] as? [[String: Any]], !fields.isEmpty {
                var fieldLines: [String] = []
                for field in fields {
                    let fTitle = (field["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let fValue = (field["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let separator = fTitle.isEmpty || fValue.isEmpty ? "" : (fTitle.hasSuffix(":") ? " " : ": ")
                    let line = fTitle + separator + fValue
                    if fieldLines.count < 4 {
                        if !line.isEmpty { fieldLines.append(line) }
                    } else if let searchable = cleanAttachmentText(line) {
                        extraParts.append(searchable)
                    }
                }
                if let formattedFields = cleanAttachmentText(fieldLines.joined(separator: "\n")) {
                    if let existingText = text, !existingText.isEmpty {
                        text = "\(existingText)\n\(formattedFields)"
                    } else {
                        text = formattedFields
                    }
                }
            }
            let pretext = cleanAttachmentText(item["pretext"] as? String)
            let fallback = cleanAttachmentText(item["fallback"] as? String)
            if text == nil {
                text = pretext ?? fallback
            } else if title == nil, let pretext, pretext != text {
                title = pretext
            }
            let titleLink = (item["titleLink"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let colorHex = (item["color"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = NotificationAttachment(
                title: title,
                text: text,
                titleLink: titleLink?.isEmpty == false ? titleLink : nil,
                colorHex: colorHex?.isEmpty == false ? colorHex : nil
            )
            if candidate.hasContent {
                validCount += 1
                if firstValid == nil {
                    firstValid = candidate
                } else {
                    let parts = [candidate.title, candidate.text]
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if !parts.isEmpty {
                        let joined = parts.joined(separator: "\n")
                        if (firstValid?.text ?? "").isEmpty, fallbackBodyText == nil {
                            fallbackBodyText = joined
                        } else {
                            extraParts.append(joined)
                        }
                    }
                }
            }
        }
        guard let firstValid else { return nil }
        let extra = max(0, validCount - 1)
        let extraSearchable = extraParts.isEmpty ? nil : extraParts.joined(separator: "\n")
        return NotificationAttachment(
            title: firstValid.title,
            text: (firstValid.text?.isEmpty == false) ? firstValid.text : fallbackBodyText,
            titleLink: firstValid.titleLink,
            colorHex: firstValid.colorHex,
            extraCount: extra,
            extraSearchableText: extraSearchable
        )
    }

    public func matchAttachment(in logs: [[String: Any]], for notification: DoorayNotification) -> NotificationAttachment? {
        attachmentClaimLock.withLock {
            claimMatchingAttachmentLocked(in: logs, for: notification, channelId: notification.channelId)
        }
    }

    private enum AttachmentMatchScope {
        case fresh, cached, recentExact
    }

    private struct AttachmentMatch {
        let attachment: NotificationAttachment
        let id: AttachmentRow?
        let sequence: AttachmentRow?
        let sequenceNumber: Int64?
        let exact: Bool
        let sentAt: TimeInterval
        let delta: TimeInterval
        let sender: String?

        var hasIdentity: Bool { id != nil || sequence != nil }
    }

    private static func normalizedAttachmentSender(_ name: String?) -> String? {
        guard let name else { return nil }
        let normalized = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return normalized.isEmpty ? nil : normalized
    }

    private func claimMatchingAttachmentLocked(
        in logs: [[String: Any]], for notification: DoorayNotification, channelId: String?,
        scope: AttachmentMatchScope = .fresh
    ) -> NotificationAttachment? {
        let targetSender = Self.normalizedAttachmentSender(notification.sender)
        let targetClean = notification.cleanBody
        let normalizedTargetRaw = mentionNormalizer(notification.body)
        let hasSubstringTarget = targetClean.count >= 3
        let deliveredAt = notification.deliveredDate.timeIntervalSince1970
        let logID = notification.channelLogId.flatMap { $0.isEmpty ? nil : $0 }
        let sequence = notification.channelSeq.flatMap { $0 > 0 ? $0 : nil }
        let hasExplicitIdentity = logID != nil || sequence != nil
        let requestedOwnership = channelId.flatMap {
            attachmentRowsByDelivery[EnrichmentKey(notificationId: notification.id, channelId: $0)]
        }
        var bestText: AttachmentMatch?
        var ambiguousBest = false
        var unorderedBest = false
        var oldestRecent: AttachmentMatch?
        var ambiguousOldest = false
        var unorderedOldest = false
        var competingSenders = false
        var fallback: AttachmentMatch?
        var ambiguousFallback = false

        func claim(_ match: AttachmentMatch) -> NotificationAttachment {
            if let channel = (match.id ?? match.sequence)?.channelId {
                let delivery = EnrichmentKey(notificationId: notification.id, channelId: channel)
                let owned = attachmentRowsByDelivery[delivery]
                let id = owned?.id ?? match.id
                let sequence = owned?.sequence ?? match.sequence
                if let id { attachmentClaims[id] = notification.id }
                if let sequence { attachmentClaims[sequence] = notification.id }
                attachmentRowsByDelivery[delivery] = (id, sequence, owned?.sentAt ?? match.sentAt)
                if owned == nil {
                    attachmentClaimOrder.append(delivery)
                    if attachmentClaimOrder.count > maxAttemptedHistory {
                        retireAttachmentClaimLocked()
                    }
                }
            }
            return match.attachment
        }

        for log in logs {
            guard DoorayChannelLogEntry.matchesChannel(in: log, expected: channelId),
                  let sentMs = DoorayChannelLogEntry.wireTimestampMilliseconds(log["sentAt"]) else { continue }
            let logChannelId = log["channelId"] as? String
            let embeddedID = log["id"] as? String
            let embeddedSequence = DoorayChannelLogEntry.positiveSequence(in: log)
            if let logID, logID != embeddedID { continue }
            if let sequence, sequence != embeddedSequence { continue }
            let channel = channelId ?? logChannelId
            let rowID = channel.flatMap { channel in
                embeddedID.flatMap { $0.isEmpty ? nil : AttachmentRow(channelId: channel, identity: .id($0)) }
            }
            let rowSequence = channel.flatMap { channel in
                embeddedSequence.map { AttachmentRow(channelId: channel, identity: .sequence($0)) }
            }
            if let rowID, let owner = attachmentClaims[rowID], owner != notification.id { continue }
            if let rowSequence, let owner = attachmentClaims[rowSequence], owner != notification.id { continue }
            let owned = channelId != nil ? requestedOwnership : logChannelId.flatMap {
                attachmentRowsByDelivery[EnrichmentKey(notificationId: notification.id, channelId: $0)]
            }
            if let owned {
                if let id = owned.id, let rowID, id != rowID { continue }
                if let seq = owned.sequence, let rowSequence, seq != rowSequence { continue }
                guard (rowID != nil && rowID == owned.id)
                    || (rowSequence != nil && rowSequence == owned.sequence) else { continue }
            }
            let sentAt = sentMs / 1000.0
            let delta = abs(sentAt - deliveredAt)
            let recent = sentAt <= deliveredAt && delta <= Self.attachmentBurstWindow
            guard delta <= 120.0, scope != .recentExact || recent,
                  case .message(let content) = ServerLogContent.resolve(log) else { continue }
            // The timestamp floor protects inferred matches; for an explicit identity,
            // distinguish an old claimed row from an unseen row with the same timestamp.
            if owned == nil, let channel, let retired = retiredAttachmentSentAt[channel], sentAt <= retired {
                guard hasExplicitIdentity, !retiredAttachmentRows.contains(where: {
                    (rowID != nil && $0.id == rowID) || (rowSequence != nil && $0.sequence == rowSequence)
                }) else { continue }
            }

            let sender = log["sender"] as? [String: Any]
            let bot = log["bot"] as? [String: Any]
            let senderBot = sender?["bot"] as? [String: Any]
            let logSender = Self.normalizedAttachmentSender(logSenderName(log, sender: sender, bot: bot))
            if let targetSender, let logSender, logSender != targetSender { continue }

            let logText = ServerLogContent.translations(of: content).lazy.compactMap { self.cleanAttachmentText($0) }
                .first { $0.caseInsensitiveCompare(targetClean) == .orderedSame }
                ?? cleanAttachmentText(content["text"] as? String)
            let matchText = logText
                ?? cleanAttachmentText(bot?["name"] as? String)
                ?? cleanAttachmentText(senderBot?["name"] as? String)
                ?? cleanAttachmentText(log["senderName"] as? String)
                ?? ""
            let wholeMatch = !matchText.isEmpty && matchText.caseInsensitiveCompare(targetClean) == .orderedSame
            let exact = logText != nil && wholeMatch
            guard scope == .fresh || exact, let attachment = extractAttachment(from: content) else { continue }
            let matches = wholeMatch
                || (matchText.count >= 3 && normalizedTargetRaw.range(of: matchText, options: .caseInsensitive) != nil)
                || (hasSubstringTarget && (
                    matchText.range(of: targetClean, options: .caseInsensitive) != nil
                        || attachment.title?.range(of: targetClean, options: .caseInsensitive) != nil
                        || attachment.text?.range(of: targetClean, options: .caseInsensitive) != nil
                ))
            let candidate = AttachmentMatch(
                attachment: attachment, id: rowID, sequence: rowSequence, sequenceNumber: embeddedSequence,
                exact: exact, sentAt: sentAt, delta: delta, sender: logSender
            )
            if matches {
                if exact, candidate.hasIdentity, recent {
                    if let oldest = oldestRecent {
                        competingSenders = competingSenders || logSender != oldest.sender
                        if sentAt < oldest.sentAt {
                            oldestRecent = candidate
                            ambiguousOldest = false
                            unorderedOldest = false
                        } else if sentAt == oldest.sentAt {
                            if let seq = embeddedSequence, let oldestSeq = oldest.sequenceNumber, seq != oldestSeq {
                                if seq < oldestSeq {
                                    oldestRecent = candidate
                                    ambiguousOldest = false
                                }
                            } else if candidate.id != oldest.id || candidate.sequence != oldest.sequence
                                || candidate.attachment != oldest.attachment {
                                if embeddedSequence == nil || oldest.sequenceNumber == nil {
                                    unorderedOldest = true
                                } else {
                                    ambiguousOldest = true
                                }
                            }
                        }
                    } else {
                        oldestRecent = candidate
                    }
                }
                if let bestText, bestText.exact == exact, bestText.delta == delta {
                    ambiguousBest = ambiguousBest || bestText.attachment != attachment
                        || bestText.id != candidate.id || bestText.sequence != candidate.sequence
                    unorderedBest = unorderedBest || bestText.sentAt != sentAt || bestText.sender != logSender
                        || !bestText.hasIdentity || !candidate.hasIdentity
                } else if bestText == nil || (exact && bestText?.exact == false)
                    || (bestText?.exact == exact && delta < (bestText?.delta ?? .infinity)) {
                    bestText = candidate
                    ambiguousBest = false
                    unorderedBest = false
                }
            } else if delta <= 15.0 && (logText == nil || targetClean.isEmpty) {
                if fallback != nil {
                    ambiguousFallback = true
                } else {
                    fallback = candidate
                }
            }
        }

        // A known delivery keeps its row; otherwise consume a tight burst of delayed exact
        // matches in send order. Do not reorder matches across distinct senders or trust a tie.
        if let bestText {
            if ambiguousBest && unorderedBest { return nil }
            if bestText.exact, bestText.delta <= Self.attachmentBurstWindow, bestText.sentAt <= deliveredAt,
               bestText.hasIdentity, !competingSenders, let oldestRecent {
                return ambiguousOldest || unorderedOldest ? nil : claim(oldestRecent)
            }
            if scope == .recentExact { return nil }
            return ambiguousBest ? nil : claim(bestText)
        }
        return ambiguousFallback ? nil : fallback.map(claim)
    }

    private func retireAttachmentClaimLocked() {
        guard let expired = attachmentRowsByDelivery.removeValue(forKey: attachmentClaimOrder.removeFirst()),
              let channel = (expired.id ?? expired.sequence)?.channelId else { return }
        if let id = expired.id { attachmentClaims.removeValue(forKey: id) }
        if let sequence = expired.sequence { attachmentClaims.removeValue(forKey: sequence) }
        retiredAttachmentRows.append((expired.id, expired.sequence))
        if retiredAttachmentRows.count > maxAttemptedHistory { retiredAttachmentRows.removeFirst() }
        if let previous = retiredAttachmentSentAt[channel] {
            retiredAttachmentSentAt[channel] = max(previous, expired.sentAt)
            retiredAttachmentChannels.removeAll { $0 == channel }
        } else {
            retiredAttachmentSentAt[channel] = expired.sentAt
        }
        retiredAttachmentChannels.append(channel)
        if retiredAttachmentChannels.count > maxAttemptedHistory {
            retiredAttachmentSentAt.removeValue(forKey: retiredAttachmentChannels.removeFirst())
        }
    }

    private static func deliverOnQueue(
        _ callbackQueue: DispatchQueue?,
        _ block: @escaping @Sendable () -> Void
    ) {
        if let callbackQueue {
            callbackQueue.async(execute: block)
        } else {
            block()
        }
    }

    private static func deliverCompletion(
        _ completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void,
        on callbackQueue: DispatchQueue?,
        id: UUID,
        attachment: NotificationAttachment?
    ) {
        deliverOnQueue(callbackQueue) {
            completion(id, attachment)
        }
    }

    private func markAttemptedLocked(_ key: EnrichmentKey) {
        guard attemptedKeySet.insert(key).inserted else { return }
        attemptedKeys.append(key)
        if attemptedKeys.count > maxAttemptedHistory {
            attemptedKeySet.remove(attemptedKeys.removeFirst())
        }
    }

    // Security invariant: never log, print, or persist the SESSION cookie value.
    private func readSessionCookie(forHost rawHost: String?) -> String? {
        guard let host = DoorayDeepLinkResolver.sanitizeDomain(rawHost)?.lowercased() else { return nil }
        let sig = CookieFileSignature.capture(dbPath: cookieDBPath)
        return readSessionCookie(host: host, sig: sig)?.value
    }

    private func readSessionCookie(host normalizedHost: String, sig currentSig: CookieFileSignature) -> SessionCookie? {
        let hosts = Self.candidateCookieHosts(for: normalizedHost)
        guard !hosts.isEmpty else { return nil }

        let now = uptime()
        cookieLock.lock()
        if let cached = cachedCookie,
           cached.session.host == normalizedHost,
           cached.session.sig == currentSig,
           now - cached.fetchedAtUptime < cookieCacheTTL {
            cookieLock.unlock()
            return cached.session
        }
        if let miss = cachedCookieMiss,
           miss.host == normalizedHost,
           miss.sig == currentSig,
           now - miss.fetchedAtUptime < cookieMissCacheTTL {
            cookieLock.unlock()
            return nil
        }
        cookieLock.unlock()

        guard currentSig.db.exists else {
            cookieLock.lock()
            cachedCookieMiss = (host: normalizedHost, sig: currentSig, fetchedAtUptime: now)
            cookieLock.unlock()
            return nil
        }

        var srcDb: OpaquePointer?
        guard sqlite3_open_v2(cookieDBPath, &srcDb, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let srcDb else {
            if let srcDb { sqlite3_close(srcDb) }
            return nil
        }
        defer { sqlite3_close(srcDb) }
        sqlite3_busy_timeout(srcDb, 500)
        cookieLock.withLock { _cookieSQLiteReadCount += 1 }

        var memDb: OpaquePointer?
        guard sqlite3_open(":memory:", &memDb) == SQLITE_OK, let memDb else {
            if let memDb { sqlite3_close(memDb) }
            return nil
        }
        defer { sqlite3_close(memDb) }

        guard let backup = sqlite3_backup_init(memDb, "main", srcDb, "main") else {
            return nil
        }
        var stepRC = SQLITE_OK
        var busyRetries = 0
        repeat {
            stepRC = sqlite3_backup_step(backup, 64)
            if stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED {
                busyRetries += 1
                if busyRetries > 8 { break }
                usleep(2_000)
            }
        } while stepRC == SQLITE_OK || stepRC == SQLITE_BUSY || stepRC == SQLITE_LOCKED
        let finishRC = sqlite3_backup_finish(backup)
        guard stepRC == SQLITE_DONE && finishRC == SQLITE_OK else {
            return nil
        }

        let exactDotHost = ".\(normalizedHost)"
        let placeholders = Array(repeating: "?", count: hosts.count).joined(separator: ", ")
        let sql = """
            SELECT value FROM cookies
            WHERE host_key IN (\(placeholders)) AND name = 'SESSION' AND value != ''
            ORDER BY CASE WHEN host_key IN (?, ?) THEN 0 ELSE 1 END,
                     last_access_utc DESC,
                     creation_utc DESC
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(memDb, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, host) in hosts.enumerated() {
            _ = host.withCString { cStr in
                sqlite3_bind_text(stmt, Int32(idx + 1), cStr, -1, transient)
            }
        }
        let exactDotIdx = Int32(hosts.count + 1)
        let exactHostIdx = Int32(hosts.count + 2)
        _ = exactDotHost.withCString { cStr in
            sqlite3_bind_text(stmt, exactDotIdx, cStr, -1, transient)
        }
        _ = normalizedHost.withCString { cStr in
            sqlite3_bind_text(stmt, exactHostIdx, cStr, -1, transient)
        }

        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            let missNow = uptime()
            cookieLock.lock()
            cachedCookieMiss = (host: normalizedHost, sig: currentSig, fetchedAtUptime: missNow)
            let shouldLog = lastCookieMissLogUptime.map { missNow - $0 >= 600.0 } ?? true
            if shouldLog {
                lastCookieMissLogUptime = missNow
            }
            cookieLock.unlock()
            if shouldLog {
                logger?.log("enrich", "sessionCookieNotFound", level: .warning, fields: ["candidateCount": .number(hosts.count)])
            }
            return nil
        }
        let value = String(cString: cStr)
        guard !value.isEmpty else { return nil }

        return cookieLock.withLock {
            guard CookieFileSignature.capture(dbPath: cookieDBPath) == currentSig else { return nil }
            let session = SessionCookie(host: normalizedHost, value: value, sig: currentSig)
            cachedCookieMiss = nil
            cachedCookie = (session: session, fetchedAtUptime: uptime())
            if let rejected = rejectedCookieCache[normalizedHost],
               rejected.cookie != value || rejected.sig != currentSig {
                rejectedCookieCache.removeValue(forKey: normalizedHost)
            }
            return session
        }
    }

    private func isRejectedSignatureActive(host: String, sig: CookieFileSignature) -> Bool {
        cookieLock.withLock {
            guard let rejected = rejectedCookieCache[host] else { return false }
            return rejected.sig == sig
                && uptime() - rejected.failedAtUptime < rejectedCookieCooldown
        }
    }

    private func recordRejectedCookie(_ session: SessionCookie) {
        cookieLock.withLock {
            if cachedCookie?.session == session {
                cachedCookie = nil
            }
            // A late rejection must not replace a cooldown for the current file.
            guard CookieFileSignature.capture(dbPath: cookieDBPath) == session.sig else { return }
            rejectedCookieCache[session.host] = (cookie: session.value, sig: session.sig, failedAtUptime: uptime())
        }
    }

    public func fetchRecentChannelLogs(
        channelId: String,
        limit: Int = 10,
        bypassLogCache: Bool = true,
        completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
    ) {
        fetchRecentChannelLogs(channelId: channelId, limit: limit, bypassLogCache: bypassLogCache,
                               roomScope: nil, completion: completion)
    }

    public func fetchRecentChannelLogs(
        channelId: String, limit: Int, roomScope: RoomRequestScope,
        completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
    ) {
        fetchRecentChannelLogs(channelId: channelId, limit: limit, bypassLogCache: true,
                               roomScope: roomScope, completion: completion)
    }

    private func fetchRecentChannelLogs(
        channelId: String, limit: Int, bypassLogCache: Bool, roomScope: RoomRequestScope?,
        completion: @escaping @Sendable (DoorayChannelLogsPage?) -> Void
    ) {
        let cbQueue = callbackQueue
        guard DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else {
            if let cbQueue {
                cbQueue.async { completion(nil) }
            } else {
                completion(nil)
            }
            return
        }
        enrichQueue.async { [weak self] in
            guard let self else {
                if let cbQueue {
                    cbQueue.async { completion(nil) }
                } else {
                    completion(nil)
                }
                return
            }
            let tenant = self.currentTenant()
            let requiredAccount = roomScope.flatMap { self.confirmedRoomAccount(for: $0, tenant: tenant) }
            guard roomScope == nil || requiredAccount != nil else {
                Self.deliverOnQueue(cbQueue) { completion(nil) }
                return
            }
            self.fetchChannelLogsPayloadOnQueue(
                channelId: channelId, limit: limit, bypassLogCache: bypassLogCache, tenant: tenant,
                requiredAccount: requiredAccount, roomConnectionID: roomScope?.logConnectionID
            ) { [weak self] logs, hasPrev, didSucceed in
                guard let self, didSucceed, let logs else {
                    if let cbQueue {
                        cbQueue.async { completion(nil) }
                    } else {
                        completion(nil)
                    }
                    return
                }
                var hasUndecodableRows = false
                let entries = logs.compactMap { log -> DoorayChannelLogEntry? in
                    let entry = self.parseChannelLogEntry(log, fallbackChannelId: channelId)
                    // Keep the row's usable fields without treating its unknown sequence as read evidence.
                    if entry == nil || entry?.seq == 0 { hasUndecodableRows = true }
                    return entry
                }
                let page = DoorayChannelLogsPage(
                    entries: entries, hasPrev: hasPrev, hasUndecodableRows: hasUndecodableRows
                )
                self.deliverTenantResult(page, fallback: nil, tenant: tenant, requiredAccount: requiredAccount, completion: completion)
            }
        }
    }

    public func fetchThreadChannels(
        channelIds: [String],
        expectedHost: String? = nil,
        completion: @escaping @Sendable (DoorayThreadChannelsSnapshot?) -> Void
    ) {
        let cbQueue = callbackQueue
        guard !channelIds.isEmpty else {
            Self.deliverOnQueue(cbQueue) { completion(DoorayThreadChannelsSnapshot(threads: [])) }
            return
        }
        var validIds: Set<String> = []
        var invalidIds: Set<String> = []
        for id in channelIds {
            if DoorayDeepLinkResolver.isStrictAsciiDigits(id) {
                validIds.insert(id)
            } else {
                invalidIds.insert(id)
            }
        }
        guard !validIds.isEmpty else {
            Self.deliverOnQueue(cbQueue) { completion(nil) }
            return
        }

        enrichQueue.async { [weak self, validIds, invalidIds] in
            guard let self else {
                Self.deliverOnQueue(cbQueue) { completion(nil) }
                return
            }
            let tenant = self.currentTenant()
            guard expectedHost == nil || tenant.host == expectedHost else {
                Self.deliverOnQueue(cbQueue) { completion(nil) }
                return
            }
            let batch = ThreadDetailBatch(remaining: validIds.count, failedChannelIds: invalidIds)
            let collect: (String, ThreadDetail) -> Void = { [weak self] id, result in
                switch result {
                case .thread(let summary): batch.summaries.append(summary)
                case .notThread: batch.nonThreadChannelIds.insert(id)
                case .failed: batch.failedChannelIds.insert(id)
                }
                batch.remaining -= 1
                guard batch.remaining == 0 else { return }

                // A failed read must not turn into a successful empty baseline.
                let snapshot: DoorayThreadChannelsSnapshot?
                if batch.summaries.isEmpty && batch.nonThreadChannelIds.isEmpty {
                    snapshot = nil
                } else {
                    batch.summaries.sort { lhs, rhs in
                        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                        return lhs.channelId > rhs.channelId
                    }
                    snapshot = DoorayThreadChannelsSnapshot(
                        threads: batch.summaries, failedChannelIds: batch.failedChannelIds,
                        nonThreadChannelIds: batch.nonThreadChannelIds
                    )
                }
                if let self {
                    self.deliverTenantResult(snapshot, fallback: nil, tenant: tenant, completion: completion)
                } else {
                    Self.deliverOnQueue(cbQueue) { completion(nil) }
                }
            }
            for id in validIds {
                if self.threadDetailWaiters[id] == nil {
                    self.pendingThreadDetails.insert(id)
                }
                self.threadDetailWaiters[id, default: []].append(collect)
            }
            self.startPendingThreadDetails()
        }
    }

    public func fetchRooms(
        channelId: String?, expectedHost: String?, expectedAccountGeneration: UInt64? = nil,
        completion: @escaping @Sendable ([DoorayRoomSummary]?) -> Void
    ) {
        let cbQueue = callbackQueue
        guard channelId.map(DoorayDeepLinkResolver.isStrictAsciiDigits) ?? true else {
            Self.deliverOnQueue(cbQueue) { completion(nil) }
            return
        }
        enrichQueue.async { [weak self] in
            guard let self else {
                Self.deliverOnQueue(cbQueue) { completion(nil) }
                return
            }
            let tenant = self.currentTenant()
            let (profile, generation) = self.tenantLock.withLock {
                (self.authenticatedMember, self.accountGeneration)
            }
            let confirmed = profile?.owner == tenant
            guard expectedHost == nil || tenant.host == expectedHost,
                  expectedAccountGeneration.map({ confirmed && $0 == generation }) ?? true,
                  profile?.owner.host != tenant.host || confirmed else {
                Self.deliverOnQueue(cbQueue) { completion(nil) }
                return
            }
            let requiredAccount = confirmed ? profile?.discriminator : nil
            self.fetchAuthenticatedWAPIAsync(
                path: channelId.map { "/messenger/v1/api/channel/\($0)" } ?? "/messenger/v1/api/channels",
                operation: .rooms(channelId), tenant: tenant, requiredAccount: requiredAccount
            ) { [weak self] data, owner in
                guard let self else {
                    Self.deliverOnQueue(cbQueue) { completion(nil) }
                    return
                }
                let rooms = owner == tenant ? data.flatMap { DoorayRoomSummary.decode($0, requestedRoom: channelId) } : nil
                if owner == tenant, rooms == nil { self.logWAPIFailure(.rooms(channelId), reason: "invalidResponse") }
                self.deliverTenantResult(rooms, fallback: nil, tenant: tenant, requiredAccount: requiredAccount, completion: completion)
            }
        }
    }

    public func fetchNotificationAccount(
        roomScope: RoomRequestScope, completion: @escaping @Sendable (MessengerNotificationRule.Account?) -> Void
    ) {
        let cbQueue = callbackQueue
        enrichQueue.async { [weak self] in
            guard let self else { return Self.deliverOnQueue(cbQueue) { completion(nil) } }
            let tenant = self.currentTenant()
            guard let requiredAccount = self.confirmedRoomAccount(for: roomScope, tenant: tenant) else {
                return Self.deliverOnQueue(cbQueue) { completion(nil) }
            }
            self.fetchNotificationSettingOnQueue(
                "/messenger/v1/api/member/preferences", tenant: tenant, requiredAccount: requiredAccount,
                decode: MessengerNotificationRule.Account.init(preferences:)
            ) { [weak self] account in
                guard let self, let account else { return Self.deliverOnQueue(cbQueue) { completion(nil) } }
                self.fetchNotificationSettingOnQueue(
                    "/v2/wapi/members/me/settings/stream.push.receive-time", tenant: tenant, requiredAccount: requiredAccount,
                    decode: { ($0["content"] as? [String: Any]).flatMap(MessengerNotificationRule.ReceiveWindow.init(setting:)) }
                ) { [weak self] window in
                    guard let self else { return Self.deliverOnQueue(cbQueue) { completion(nil) } }
                    var account = account
                    account.receiveWindow = window
                    self.deliverTenantResult(account, fallback: nil, tenant: tenant, requiredAccount: requiredAccount, completion: completion)
                }
            }
        }
    }

    public func fetchHasUnreadThreads(roomScope: RoomRequestScope, completion: @escaping @Sendable (Bool) -> Void) {
        let cbQueue = callbackQueue
        enrichQueue.async { [weak self] in
            guard let self else { return Self.deliverOnQueue(cbQueue) { completion(true) } }
            let tenant = self.currentTenant()
            guard let requiredAccount = self.confirmedRoomAccount(for: roomScope, tenant: tenant) else {
                return Self.deliverOnQueue(cbQueue) { completion(true) }
            }
            self.fetchNotificationSettingOnQueue(
                "/messenger/v2/api/thread-channels/status", tenant: tenant, requiredAccount: requiredAccount,
                decode: { ($0["content"] as? [String: Any])?["hasUnread"] as? Bool }
            ) { [weak self] hasUnread in
                guard let self else { return Self.deliverOnQueue(cbQueue) { completion(true) } }
                self.deliverTenantResult(hasUnread ?? true, fallback: true, tenant: tenant, requiredAccount: requiredAccount, completion: completion)
            }
        }
    }

    /// Whether requests can be authenticated: Messenger has a session that the server has not turned down.
    public func hasUsableSession(forHost host: String) -> Bool {
        let signature = CookieFileSignature.capture(dbPath: cookieDBPath)
        return !isRejectedSignatureActive(host: host, sig: signature) && readSessionCookie(host: host, sig: signature) != nil
    }

    private func fetchNotificationSettingOnQueue<Setting: Sendable>(
        _ path: String, tenant: Tenant, requiredAccount: String, decode: @escaping @Sendable ([String: Any]) -> Setting?,
        completion: @escaping @Sendable (Setting?) -> Void
    ) {
        fetchAuthenticatedWAPIAsync(
            path: path, operation: .notificationSettings, expectedHost: tenant.host, tenant: tenant, requiredAccount: requiredAccount
        ) { [weak self] data, owner in
            guard let self else { return completion(nil) }
            let setting = owner == tenant ? self.decodeWAPIResult(from: data).flatMap(decode) : nil
            self.enrichQueue.async { completion(setting) }
        }
    }

    private func startPendingThreadDetails() {
        let tenant = currentTenant()
        guard !pendingThreadDetails.isEmpty else { return }
        // Fail queued waiters together; socket authorization can still probe for recovery.
        if let detailOfflineUntilUptime, uptime() < detailOfflineUntilUptime {
            while let id = pendingThreadDetails.popFirst() {
                threadDetailWaiters.removeValue(forKey: id)?.forEach { $0(id, .failed) }
            }
            return
        }
        while activeThreadDetails.count < 4, let id = pendingThreadDetails.popFirst() {
            let request = WAPIRequestCancellation()
            activeThreadDetails[id] = request
            fetchAuthenticatedWAPIAsync(
                path: "/messenger/v1/api/channel/\(id)", operation: .threadDetail(id), tenant: tenant,
                cancellation: request
            ) { [weak self] data, owner in
                self?.enrichQueue.async { [weak self] in
                    guard let self, self.activeThreadDetails[id] === request else { return }
                    self.activeThreadDetails.removeValue(forKey: id)
                    defer { self.startPendingThreadDetails() }
                    guard self.currentTenant() == tenant else { return }
                    let result = owner == tenant ? self.decodeThreadDetail(from: data, channelId: id) : .failed
                    if owner == tenant, case .failed = result {
                        self.logWAPIFailure(.threadDetail(id), reason: "invalidResponse")
                    }
                    let waiters = self.threadDetailWaiters.removeValue(forKey: id)
                    waiters?.forEach { $0(id, result) }
                }
            }
        }
    }

    public func makeThreadEventStream() -> any ThreadEventStreaming {
        ThreadSocket(logger: logger, originals: recentOriginals, authorize: { [weak self] in await self?.authorizeThreadSocket() })
    }

    func authorizeThreadSocket() async -> (request: URLRequest, memberId: String)? {
        let cancellation = WAPIRequestCancellation()
        let authorization: (request: URLRequest, memberId: String)? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enrichQueue.async { [weak self] in
                    guard !cancellation.isCancelled, let self else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let tenant = self.currentTenant()
                    guard let host = tenant.host else {
                        continuation.resume(returning: nil)
                        return
                    }
                    self.fetchAuthenticatedWAPIAsync(
                        path: "/messenger/v1/api/members/me?v=0.2.0",
                        operation: .socketAuthorization,
                        expectedHost: host, tenant: tenant,
                        cancellation: cancellation
                    ) { [weak self] data, owner in
                        guard let queue = self?.enrichQueue, let owner else {
                            continuation.resume(returning: nil)
                            return
                        }
                        queue.async { [weak self] in
                            guard !cancellation.isCancelled,
                                  let self, self.currentTenant() == owner,
                                  let authorization = self.makeThreadSocketAuthorization(from: data, host: host),
                                  self.observeTenant() == owner, !cancellation.isCancelled,
                                  self.recordAuthenticatedMember(authorization.memberId, host: host, owner: owner) else {
                                continuation.resume(returning: nil)
                                return
                            }
                            self.recoveryGeneration &+= 1
                            self.detailOfflineUntilUptime = nil
                            self.resumeEnrichmentsAfterProfile(tenant: owner)
                            continuation.resume(returning: authorization)
                        }
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
        return Task.isCancelled ? nil : authorization
    }

    private func makeThreadSocketAuthorization(from data: Data?, host: String) -> (request: URLRequest, memberId: String)? {
        guard deepLinkResolver.apiHost?.lowercased() == host,
              let content = decodeWAPIResult(from: data)?["content"] as? [String: Any],
              let memberId = content["id"] as? String,
              DoorayDeepLinkResolver.isStrictAsciiDigits(memberId),
              let token = content["accessToken"] as? String, !token.isEmpty,
              let path = content["websocketUrl"] as? String, path.hasPrefix("/"), !path.hasPrefix("//"),
              var components = URLComponents(string: path), components.scheme == nil, components.host == nil,
              components.query == nil, components.fragment == nil,
              !components.path.hasPrefix("//"), !components.path.contains("\\"),
              let cookie = readSessionCookie(forHost: host),
              deepLinkResolver.apiHost?.lowercased() == host else {
            return nil
        }

        components.scheme = "wss"
        components.host = host
        components.queryItems = [URLQueryItem(name: "token", value: token)]
        // Preserve a literal plus even when the server decodes form-style query values.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url, url.host == host else { return nil }

        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("https://\(host)", forHTTPHeaderField: "Origin")
        request.setValue("SESSION=\(cookie)", forHTTPHeaderField: "Cookie")
        return (request, memberId)
    }

    public func resolveMemberNames(
        memberIds: Set<String>,
        completion: @escaping @Sendable ([String: String]) -> Void
    ) {
        resolveMemberNames(memberIds: memberIds, expectedRoomScope: nil, completion: completion)
    }

    public func resolveMemberNames(
        memberIds: Set<String>, roomScope: RoomRequestScope,
        completion: @escaping @Sendable ([String: String]) -> Void
    ) {
        resolveMemberNames(memberIds: memberIds, expectedRoomScope: roomScope, completion: completion)
    }

    private func resolveMemberNames(
        memberIds: Set<String>, expectedRoomScope: RoomRequestScope?,
        completion: @escaping @Sendable ([String: String]) -> Void
    ) {
        let cbQueue = callbackQueue
        let validIds = Set(
            memberIds
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { DoorayDeepLinkResolver.isStrictAsciiDigits($0) }
        )
        guard !validIds.isEmpty else {
            Self.deliverOnQueue(cbQueue) { completion([:]) }
            return
        }

        enrichQueue.async { [weak self] in
            guard let self else {
                Self.deliverOnQueue(cbQueue) { completion([:]) }
                return
            }
            let tenant = self.currentTenant()
            let requiredAccount = expectedRoomScope.flatMap { self.confirmedRoomAccount(for: $0, tenant: tenant) }
            guard expectedRoomScope == nil || requiredAccount != nil else {
                Self.deliverOnQueue(cbQueue) { completion([:]) }
                return
            }
            let now = self.uptime()
            var cachedNames: [String: String] = [:]
            var missingIds: [String] = []
            for id in validIds {
                let member = MemberNameKey(id: id, requiredAccount: requiredAccount)
                if let cached = self.memberNameCache[member],
                   now - cached.fetchedAtUptime < (cached.name == nil ? self.memberNameMissTTL : self.memberNameHitTTL) {
                    cachedNames[id] = cached.name
                } else {
                    missingIds.append(id)
                }
            }
            if missingIds.isEmpty {
                self.deliverTenantResult(cachedNames, fallback: [:], tenant: tenant, requiredAccount: requiredAccount, completion: completion)
                return
            }

            // Eviction limits retention between batches, not the result of an active lookup.
            let batch = MemberNameBatch(remaining: missingIds.count, names: cachedNames)
            let completeOne: (String, String?) -> Void = { [weak self] id, name in
                batch.names[id] = name
                batch.remaining -= 1
                guard batch.remaining == 0 else { return }
                if let self {
                    self.deliverTenantResult(batch.names, fallback: [:], tenant: tenant, requiredAccount: requiredAccount, completion: completion)
                } else {
                    Self.deliverOnQueue(cbQueue) { completion([:]) }
                }
            }

            let generationAtStart = self.purgeGeneration
            var idsToFetch: [String] = []
            for id in missingIds {
                let request = MemberNameRequest(
                    member: MemberNameKey(id: id, requiredAccount: requiredAccount), generation: generationAtStart
                )
                self.inFlightMemberWaiters[request, default: []].append(completeOne)
                if self.inFlightMemberWaiters[request]?.count == 1 {
                    idsToFetch.append(id)
                }
            }
            guard !idsToFetch.isEmpty else { return }

            let sortedFetchIds = idsToFetch.sorted()
            let chunkSize = 50
            for start in stride(from: 0, to: sortedFetchIds.count, by: chunkSize) {
                let chunk = Array(sortedFetchIds[start..<min(start + chunkSize, sortedFetchIds.count)])
                let queryIds = chunk.joined(separator: ",")
                self.fetchAuthenticatedWAPIAsync(
                    path: "/v2/wapi/members?ids=\(queryIds)",
                    operation: .members, expectedHost: expectedRoomScope?.host,
                    tenant: tenant, requiredAccount: requiredAccount
                ) { [weak self] data, owner in
                    guard let self else { return }
                    self.enrichQueue.async { [weak self] in
                        guard let self else { return }
                        let isCurrent = self.isCurrentNameLookup(
                            owner: owner, tenant: tenant, requiredAccount: requiredAccount, generation: generationAtStart
                        )
                        guard isCurrent, let names = self.decodeMemberNamesPayload(from: data) else {
                            return self.finishNameLookup(chunk, names: nil, requiredAccount: requiredAccount, generation: generationAtStart)
                        }
                        self.finishNameLookup(chunk.filter { names[$0] != nil }, names: names,
                                              requiredAccount: requiredAccount, generation: generationAtStart)
                        for id in chunk where names[id] == nil {
                            self.fetchAppName(id, tenant: tenant, requiredAccount: requiredAccount, generation: generationAtStart)
                        }
                    }
                }
            }
        }
    }

    /// A message sent by an app command carries the app's ID as its sender, and the member list does not know apps.
    private func fetchAppName(_ id: String, tenant: Tenant, requiredAccount: String?, generation: UInt64) {
        fetchAuthenticatedWAPIAsync(
            path: "/messenger/v1/api/apps/\(id)", operation: .members, expectedHost: tenant.host,
            tenant: tenant, requiredAccount: requiredAccount
        ) { [weak self] data, owner in
            self?.enrichQueue.async { [weak self] in
                guard let self else { return }
                let isCurrent = self.isCurrentNameLookup(
                    owner: owner, tenant: tenant, requiredAccount: requiredAccount, generation: generation
                )
                // An answer without an app is a miss, while no answer leaves the ID to the next lookup.
                let names = isCurrent && data != nil ? self.decodeMemberNamesPayload(from: data) ?? [:] : nil
                self.finishNameLookup([id], names: names, requiredAccount: requiredAccount, generation: generation)
            }
        }
    }

    private func isCurrentNameLookup(owner: Tenant?, tenant: Tenant, requiredAccount: String?, generation: UInt64) -> Bool {
        currentTenant() == tenant && owner == tenant && purgeGeneration == generation
            && hasConfirmedAccount(requiredAccount, for: tenant)
    }

    private func finishNameLookup(_ ids: [String], names: [String: String]?, requiredAccount: String?, generation: UInt64) {
        if let names {
            let now = uptime()
            for id in ids {
                memberNameCache[MemberNameKey(id: id, requiredAccount: requiredAccount)] = (name: names[id], fetchedAtUptime: now)
            }
            trimMemberNameCacheIfNeededLocked()
        }
        for id in ids {
            let request = MemberNameRequest(member: MemberNameKey(id: id, requiredAccount: requiredAccount), generation: generation)
            inFlightMemberWaiters.removeValue(forKey: request)?.forEach { $0(id, names?[id]) }
        }
    }

    private func trimMemberNameCacheIfNeededLocked() {
        guard memberNameCache.count > maxMemberNameCacheEntries else { return }
        let sortedOldestFirst = memberNameCache.sorted { lhs, rhs in
            lhs.value.fetchedAtUptime < rhs.value.fetchedAtUptime
        }
        let excess = memberNameCache.count - maxMemberNameCacheEntries
        for entry in sortedOldestFirst.prefix(excess) {
            memberNameCache.removeValue(forKey: entry.key)
        }
    }

    private func decodeWAPIResult(from data: Data?) -> [String: Any]? {
        guard let data else { return nil }
        let finish = logger?.beginMemoryMeasurement(.wapiParse)
        defer { finish?() }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return json?["result"] as? [String: Any]
    }

    private func decodeMemberNamesPayload(from data: Data?) -> [String: String]? {
        guard let result = decodeWAPIResult(from: data) else { return nil }
        var mapped: [String: String] = [:]
        if let contents = result["contents"] as? [[String: Any]] {
            var conflicts: Set<String> = []
            for item in contents {
                guard let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !id.isEmpty, !conflicts.contains(id),
                      let name = cleanAttachmentText(item["name"] as? String) else { continue }
                if let previous = mapped[id] {
                    if ChannelTitleMatcher.normalize(previous) != ChannelTitleMatcher.normalize(name) {
                        conflicts.insert(id)
                        mapped[id] = nil
                    }
                } else {
                    mapped[id] = name
                }
            }
            return mapped
        }
        if let single = result["content"] as? [String: Any],
           let id = (single["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty,
           let name = cleanAttachmentText(single["name"] as? String) {
            mapped[id] = name
            return mapped
        }
        return nil
    }

    private func decodeThreadDetail(from data: Data?, channelId: String) -> ThreadDetail {
        guard let result = decodeWAPIResult(from: data),
              let item = result["content"] as? [String: Any],
              item["channelId"] as? String == channelId,
              let type = item["type"] as? String, !type.isEmpty else {
            return .failed
        }
        guard type == "thread" else { return .notThread }
        guard let parentChannelId = item["parentChannelId"] as? String,
              DoorayDeepLinkResolver.isStrictAsciiDigits(parentChannelId),
              parentChannelId != channelId else {
            return .failed
        }
        let references = result["references"] as? [String: Any]
        let channelMap = references?["channelMap"] as? [String: [String: Any]] ?? [:]
        let languages = preferredLanguages()
        let channelLogMap = (references?["channelLogMap"] as? [String: [String: Any]] ?? [:])
            .mapValues { ServerLogContent.localized($0, languages: languages) }

        let parentInfo = channelMap[parentChannelId]
        let parentTitle = cleanAttachmentText(parentInfo?["title"] as? String)
        let parentOpponentRaw = (parentInfo?["opponentId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parentOpponentId = parentOpponentRaw?.isEmpty == false ? parentOpponentRaw : nil
        let parentLogRaw = (item["parentChannelLogId"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parentLogId = parentLogRaw?.isEmpty == false ? parentLogRaw : nil
        let rootMessageText: String? = parentLogId.flatMap { logId in
            guard let root = channelLogMap[logId],
                  let entry = parseChannelLogEntry(root, fallbackChannelId: parentChannelId, referencedLogId: logId) else {
                return nil
            }
            let text = entry.displayText
            if !text.isEmpty { return text }
            if let title = entry.attachment?.title, !title.isEmpty { return title }
            if let body = entry.attachment?.text, !body.isEmpty { return body }
            return nil
        }

        var mergedById: [String: DoorayChannelLogEntry] = [:]
        for (logId, rawLog) in channelLogMap where rawLog["channelId"] as? String == channelId {
            let original = recentOriginals.restoringText(of: rawLog, channelId: channelId)
            if let entry = parseChannelLogEntry(original, fallbackChannelId: channelId, referencedLogId: logId) {
                mergedById[entry.id] = entry
            }
        }
        for logId in item["threadLogs"] as? [String] ?? [] {
            // Only listed entries may fall back to the thread ID when no channel was supplied.
            if let rawLog = channelLogMap[logId], rawLog["channelId"] == nil,
               let entry = parseChannelLogEntry(rawLog, fallbackChannelId: channelId, referencedLogId: logId),
               mergedById[entry.id] == nil {
                mergedById[entry.id] = entry
            }
        }
        let recentEntries = mergedById.values.sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.sentAt < rhs.sentAt
        }

        let updatedAt = DoorayChannelLogEntry.wireTimestampMilliseconds(item["updatedAt"])
            .map { Date(timeIntervalSince1970: $0 / 1000.0) } ?? clock.now()
        let rawTitle = item["title"] as? String
        let viewerId = (item["memberId"] as? String).flatMap {
            DoorayDeepLinkResolver.isStrictAsciiDigits($0) ? $0 : nil
        }
        let members = item["members"] as? [String]
        return .thread(DoorayThreadChannelSummary(
            isFollowing: viewerId.map { members?.contains($0) == true } ?? false,
            viewerId: viewerId,
            channelId: channelId,
            parentChannelId: parentChannelId,
            parentChannelTitle: parentTitle,
            parentChannelOpponentId: parentOpponentId,
            parentChannelLogId: parentLogId,
            rootMessageText: rootMessageText,
            title: ServerLogContent.isChannelEvent(rawTitle) ? nil : cleanAttachmentText(rawTitle),
            seq: DoorayChannelLogEntry.wireSequence(item["seq"]) ?? 0,
            readSeq: DoorayChannelLogEntry.wireSequence(item["readSeq"]) ?? 0,
            unreadCount: Int(DoorayChannelLogEntry.wireSequence(item["unreadCount"]) ?? 0),
            updatedAt: updatedAt,
            recentEntries: recentEntries,
            hasCompleteMembership: members != nil && viewerId != nil
        ))
    }


    private func logSenderName(_ log: [String: Any], sender: [String: Any]?, bot: [String: Any]?) -> String? {
        cleanAttachmentText(log["senderName"] as? String)
            ?? cleanAttachmentText(log["customName"] as? String)
            ?? cleanAttachmentText(bot?["name"] as? String)
            ?? cleanAttachmentText((sender?["bot"] as? [String: Any])?["name"] as? String)
            ?? cleanAttachmentText((sender?["member"] as? [String: Any])?["name"] as? String)
    }

    // Normalization replaces the link with a display name, which is not a unique identity.
    private static let memberMention = try? NSRegularExpression(
        pattern: #"\[@[^\]\r\n]+\]\(dooray://[0-9]+/members/([0-9]+)(?:\s+"[^"\r\n]*")?\)"#
    )

    private static func collectMentionedMembers(in prose: String, into ids: inout Set<String>) {
        guard prose.contains("](dooray://"), let regex = memberMention else { return }
        for match in regex.matches(in: prose, range: NSRange(prose.startIndex..., in: prose)) {
            if let range = Range(match.range(at: 1), in: prose) {
                ids.insert(String(prose[range]))
            }
        }
    }

    private func parseChannelLogEntry(
        _ log: [String: Any],
        fallbackChannelId: String,
        referencedLogId: String? = nil
    ) -> DoorayChannelLogEntry? {
        guard DoorayChannelLogEntry.matchesChannel(in: log, expected: fallbackChannelId),
              let sentMs = DoorayChannelLogEntry.wireTimestampMilliseconds(log["sentAt"]) else {
            return nil
        }
        let seq = DoorayChannelLogEntry.wireSequence(log["seq"]) ?? 0
        let logType = ServerLogContent.integer(log["type"])
        let type = logType ?? 0
        let senderDict = log["sender"] as? [String: Any]
        let senderMember = senderDict?["member"] as? [String: Any]
        let senderBot = senderDict?["bot"] as? [String: Any]
        let botDict = log["bot"] as? [String: Any]

        let rawSenderId = (log["senderId"] as? String)
            ?? (senderMember?["id"] as? String)
        let senderId = rawSenderId?.trimmingCharacters(in: .whitespacesAndNewlines)

        let senderName = logSenderName(log, sender: senderDict, bot: botDict)

        let isBotMessage = (type == 2 || botDict != nil || senderBot != nil)
        let rawText = log["text"] as? String
        // Keep the sequence number even when a page contains only system events.
        var isEvent = false
        var content = log
        switch ServerLogContent.resolve(log) {
        case .event: isEvent = true
        case .message(let row): content = row
        case .unsupported(let issue):
            envelopeAnomalies.record(issue, source: "server", logType: logType, logger: logger)
            content["text"] = ServerLogContent.unsupportedText
        }
        let messageText = content["text"] as? String
        let isSticker = ServerLogContent.integer(content["type"]) == ServerLogContent.sticker
        var mentionedMemberIds: Set<String> = []
        let translations = isEvent ? [] : ServerLogContent.translations(of: content).filter { $0 != messageText }
            .map { MessageParser.prepareServerLogText($0, normalizeMentions: mentionNormalizer) }
        let text = isEvent ? "" : (isSticker ? "[스티커]" : MessageParser.prepareServerLogText(messageText ?? "") { prose in
            // A forwarded mention was addressed in another conversation.
            if type != ServerLogContent.forward { Self.collectMentionedMembers(in: prose, into: &mentionedMemberIds) }
            return mentionNormalizer(prose)
        })
        let embeddedID = log["id"] as? String
        let channelLogId = embeddedID?.isEmpty == false ? embeddedID : referencedLogId
        let id = channelLogId ?? "\(fallbackChannelId):\(seq)"

        let fileDict = isEvent ? nil : content["file"] as? [String: Any]
        let mimeType = (fileDict?["mimeType"] as? String)?.lowercased() ?? ""
        let isImageFile = mimeType.hasPrefix("image/")
        let parsedFileName = DoorayChannelLogEntry.fileName(in: fileDict)
            ?? (fileDict != nil && !isImageFile ? "첨부파일" : nil)

        var entry = DoorayChannelLogEntry(
            id: id,
            channelId: fallbackChannelId,
            seq: seq,
            type: type,
            senderId: senderId?.isEmpty == false ? senderId : nil,
            senderName: senderName,
            sentAt: Date(timeIntervalSince1970: sentMs / 1000.0),
            text: parsedFileName != nil && messageText == parsedFileName ? "" : text,
            isBotMessage: isBotMessage,
            attachment: isEvent ? nil : extractAttachment(from: content),
            fileName: parsedFileName,
            isImageFile: isImageFile,
            channelLogId: channelLogId,
            mentionedMemberIds: mentionedMemberIds
        )
        if !isEvent { entry.rawText = rawText }
        entry.isReasoning = log["isReasoning"] as? Bool == true
        entry.translations = translations
        entry.change = ServerLogContent.isDeleted(log) ? .deleted : DoorayChannelLogEntry.editedText(of: log).map { .edited($0) }
        if let thread = log["thread"] as? [String: Any], let id = thread["channelId"] as? String,
           DoorayDeepLinkResolver.isStrictAsciiDigits(id) {
            entry.threadChannelId = id
            entry.threadUpdatedAt = DoorayChannelLogEntry.wireTimestampMilliseconds(thread["lastUpdatedAt"])
                .map { Date(timeIntervalSince1970: $0 / 1000.0) }
        }
        if senderId != nil {
            let embeddedId = (senderMember?["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let explicitName = cleanAttachmentText(log["senderName"] as? String).map(ChannelTitleMatcher.normalize)
            let embeddedName = cleanAttachmentText(senderMember?["name"] as? String).map(ChannelTitleMatcher.normalize)
            entry.hasUnverifiedMemberSender = (embeddedId != nil && embeddedId != senderId)
                || (explicitName != nil && embeddedName != nil && explicitName != embeddedName)
                || senderName.map(ChannelTitleMatcher.normalize) != (explicitName ?? embeddedName)
        }
        return entry
    }

    private func decodeLogsPayload(from data: Data?) -> (logs: [[String: Any]], hasPrev: Bool)? {
        guard let result = decodeWAPIResult(from: data),
              let content = result["content"] as? [String: Any],
              let logs = content["logs"] as? [[String: Any]] else {
            return nil
        }
        // Keep usable entries even when paging is unknown. JSON numbers can
        // bridge to Bool, but only an explicit JSON false rules out earlier rows.
        let languages = preferredLanguages()
        let flag = content["hasPrev"] as? NSNumber
        let hasPrev = flag.map { CFGetTypeID($0) != CFBooleanGetTypeID() || $0.boolValue } ?? true
        return (logs: logs.map { ServerLogContent.localized($0, languages: languages) }, hasPrev: hasPrev)
    }

    private func cachedLogs(channelId: String, limit: Int, requiredAccount: String?) -> (logs: [[String: Any]], hasPrev: Bool)? {
        guard let entry = channelLogsCache.last(where: { $0.channelId == channelId && $0.requiredAccount == requiredAccount }),
              entry.limit >= limit, entry.expiryUptime > uptime() else { return nil }
        guard let page = decodeLogsPayload(from: entry.data) else { return nil }
        guard limit > 0, page.logs.count > limit else { return page }
        return (Array(page.logs.suffix(limit)), true)
    }

    private func cacheLogs(_ data: Data, channelId: String, limit: Int, requiredAccount: String?) {
        let budget = 2 * 1024 * 1024
        if let index = channelLogsCache.firstIndex(where: { $0.channelId == channelId }) {
            cachedLogBytes -= channelLogsCache.remove(at: index).data.count
        }
        guard data.count <= budget else { return }
        // Use uptime like the short scheduler deadline, not the adjustable wall clock.
        let now = uptime()
        while let oldest = channelLogsCache.first,
              oldest.expiryUptime <= now || channelLogsCache.count >= 40 || cachedLogBytes + data.count > budget {
            cachedLogBytes -= channelLogsCache.removeFirst().data.count
        }
        channelLogsCache.append(CachedLogs(channelId: channelId, requiredAccount: requiredAccount, data: data, limit: limit,
                                          expiryUptime: now + channelLogsCacheTTL))
        cachedLogBytes += data.count
        scheduleLogExpiry(now: now)
    }

    private func scheduleLogExpiry(now: TimeInterval) {
        guard logExpiryToken == nil, let first = channelLogsCache.first else { return }
        let generation = purgeGeneration
        logExpiryToken = scheduler.scheduleOnce(after: first.expiryUptime - now) { [weak self] in
            self?.enrichQueue.async { [weak self] in
                guard let self, self.purgeGeneration == generation else { return }
                self.logExpiryToken = nil
                let now = self.uptime()
                while let first = self.channelLogsCache.first, first.expiryUptime <= now {
                    self.cachedLogBytes -= self.channelLogsCache.removeFirst().data.count
                }
                self.scheduleLogExpiry(now: now)
            }
        }
    }

    private func fetchChannelLogsOnQueue(
        channelId: String,
        limit: Int,
        bypassLogCache: Bool,
        tenant: Tenant,
        requiredAccount: String? = nil,
        enrichment: EnrichmentKey? = nil,
        completion: @escaping (_ logs: [[String: Any]]?, _ didSucceed: Bool) -> Void
    ) {
        fetchChannelLogsPayloadOnQueue(
            channelId: channelId, limit: limit, bypassLogCache: bypassLogCache, tenant: tenant,
            requiredAccount: requiredAccount, enrichment: enrichment
        ) { logs, _, didSucceed in
            completion(logs, didSucceed)
        }
    }

    private func fetchChannelLogsPayloadOnQueue(
        channelId: String,
        limit: Int,
        bypassLogCache: Bool,
        tenant: Tenant,
        requiredAccount: String? = nil,
        roomConnectionID: UUID? = nil,
        enrichment: EnrichmentKey? = nil,
        completion: @escaping (_ logs: [[String: Any]]?, _ hasPrev: Bool, _ didSucceed: Bool) -> Void
    ) {
        let recentOriginals = recentOriginals
        let completion = { (logs: [[String: Any]]?, hasPrev: Bool, didSucceed: Bool) in
            completion(logs.map { recentOriginals.restore($0, channelId: channelId, hasPrev: hasPrev) }, hasPrev, didSucceed)
        }
        if !bypassLogCache, let cached = cachedLogs(channelId: channelId, limit: limit, requiredAccount: requiredAccount) {
            completion(cached.logs, cached.hasPrev, true)
            return
        }

        // A scoped room lookup must not join an unscoped request that can retry on rotation
        // or a request from an earlier socket connection, even for the same account.
        let coalesceKey = ChannelLogsRequest(
            channelId: channelId, limit: limit, generation: purgeGeneration,
            requiredAccount: requiredAccount, roomConnectionID: roomConnectionID
        )
        let waiter = ChannelLogsWaiter(completion: completion, enrichment: enrichment)
        inFlightByChannel[coalesceKey, default: []].append(waiter)
        guard inFlightByChannel[coalesceKey]?.count == 1 else { return }

        fetchAuthenticatedWAPIAsync(
            path: "/messenger/v1/api/channel/\(channelId)/logs?limit=\(limit)",
            operation: .channelLogs(channelId), expectedHost: requiredAccount == nil ? nil : tenant.host,
            tenant: tenant, requiredAccount: requiredAccount,
            onFreshSession: { [weak self] replacement in
                self?.restartEnrichmentsForFreshSession(request: coalesceKey, tenant: replacement) ?? false
            }
        ) { [weak self] data, owner in
            guard let self else { return }
            self.enrichQueue.async { [weak self] in
                guard let self else { return }
                let waiters = self.inFlightByChannel.removeValue(forKey: coalesceKey) ?? []
                guard self.currentTenant() == tenant else {
                    for waiter in waiters { waiter.completion(nil, false, false) }
                    return
                }
                let didSucceed = owner == tenant
                let decoded = didSucceed ? self.decodeLogsPayload(from: data) : nil
                let parsedLogs = decoded?.logs
                let hasPrev = decoded?.hasPrev ?? false
                let resolvedSuccess = didSucceed && (parsedLogs != nil)
                if let data, resolvedSuccess, self.purgeGeneration == coalesceKey.generation,
                   requiredAccount == nil || waiters.contains(where: { $0.enrichment != nil }) {
                    self.cacheLogs(data, channelId: channelId, limit: limit, requiredAccount: requiredAccount)
                } else if didSucceed && data != nil && parsedLogs == nil {
                    self.logWAPIFailure(.channelLogs(channelId), reason: "invalidResponse")
                }
                for waiter in waiters {
                    waiter.completion(parsedLogs, hasPrev, resolvedSuccess)
                }
            }
        }
    }

    // Only attachments awaiting this rejected log request may retry. Start from
    // scratch under the fresh credential; old logs, cache entries and other
    // callbacks cannot cross the session boundary.
    private func restartEnrichmentsForFreshSession(request: ChannelLogsRequest, tenant replacement: Tenant) -> Bool {
        guard let waiters = inFlightByChannel[request], waiters.contains(where: { $0.enrichment != nil }) else {
            return false
        }
        let retry = waiters.compactMap { waiter -> (EnrichmentKey, EnrichmentFlight)? in
            guard let key = waiter.enrichment, let flight = enrichmentFlights[key],
                  flight.generation == request.generation, flight.canRetryWithFreshSession else { return nil }
            enrichmentFlights.removeValue(forKey: key)
            return (key, flight)
        }
        // A known original member requires the replacement session's own
        // profile observation. Rotation alone proves neither a switch nor continuity.
        let requiredAccount = confirmedAccount(for: tenant)
        let current = currentTenant()
        for (key, flight) in retry {
            if replacement == current {
                startEnrichment(
                    notification: flight.notification, key: key, tenant: replacement,
                    callbacks: flight.callbacks, canRetryWithFreshSession: false,
                    requiredAccount: flight.requiredAccount ?? requiredAccount
                )
            } else {
                for callback in flight.callbacks {
                    Self.deliverCompletion(callback, on: callbackQueue, id: key.notificationId, attachment: nil)
                }
            }
        }
        return true
    }

    private func logWAPIFailure(
        _ operation: WAPIOperation,
        reason: LogValue,
        statusCode: Int? = nil,
        errorCode: Int? = nil
    ) {
        logger?.log("enrich", "wapiRequestFailed", level: .warning, fields: operation.failureFields(
            reason: reason, statusCode: statusCode, errorCode: errorCode
        ))
    }

    // One authorization can span both HTTP attempts. Cancellation latches even between attempts.
    private final class WAPIRequestCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var cancelAttempt: (@Sendable () -> Void)?

        var isCancelled: Bool { lock.withLock { cancelled } }

        func install(_ action: @escaping @Sendable () -> Void) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                cancelAttempt = action
                return true
            }
        }

        func clearAttempt() {
            lock.withLock { cancelAttempt = nil }
        }

        func cancel() {
            let action = lock.withLock {
                cancelled = true
                let action = cancelAttempt
                cancelAttempt = nil
                return action
            }
            action?()
        }
    }

    private func fetchAuthenticatedWAPIAsync(
        path: String,
        operation: WAPIOperation,
        expectedHost: String? = nil,
        tenant: Tenant,
        requiredAccount: String? = nil,
        cancellation: WAPIRequestCancellation? = nil,
        onFreshSession: (@Sendable (Tenant) -> Bool)? = nil,
        completion: @escaping @Sendable (_ data: Data?, _ owner: Tenant?) -> Void
    ) {
        guard cancellation?.isCancelled != true,
              let host = tenant.host, observeTenant() == tenant,
              expectedHost == nil || host == expectedHost else {
            completion(nil, nil)
            return
        }
        let initialSig = CookieFileSignature.capture(dbPath: cookieDBPath)
        guard !isRejectedSignatureActive(host: host, sig: initialSig),
              let initialCookie = readSessionCookie(host: host, sig: initialSig),
              !isRejectedSignatureActive(host: host, sig: initialSig) else {
            completion(nil, nil)
            return
        }

        performAuthenticatedWAPIRequestAsync(
            path: path, operation: operation, cookie: initialCookie, expectedHost: expectedHost, tenant: tenant,
            requiredAccount: requiredAccount, cancellation: cancellation
        ) { [weak self] data, statusCode, didSucceed in
            guard let self, cancellation?.isCancelled != true else {
                completion(nil, nil)
                return
            }
            if Self.authFailureStatusCodes.contains(statusCode) {
                self.enrichQueue.async { [weak self] in
                    guard let self, cancellation?.isCancelled != true else {
                        completion(nil, nil)
                        return
                    }
                    let currentSig = CookieFileSignature.capture(dbPath: self.cookieDBPath)
                    let replacement = self.observeTenant()
                    guard self.tenant == tenant, replacement.host == host,
                          replacement.generation == tenant.generation &+ 1,
                          currentSig != initialCookie.sig,
                          !self.isRejectedSignatureActive(host: host, sig: currentSig),
                          let freshCookie = self.readSessionCookie(host: host, sig: currentSig),
                          freshCookie.value != initialCookie.value else {
                        _ = self.currentTenant()
                        if cancellation?.isCancelled != true {
                            self.recordRejectedCookie(initialCookie)
                        }
                        if case .threadDetail = operation, cancellation?.isCancelled != true {
                            self.logWAPIFailure(operation, reason: "authorizationRejected", statusCode: statusCode)
                        }
                        completion(nil, nil)
                        return
                    }
                    if onFreshSession?(replacement) == true {
                        completion(nil, nil)
                        return
                    }
                    // Transport may retry once, but the payload belongs to the
                    // retry's credential, never to the original request's owner.
                    guard self.currentTenant() == replacement else {
                        completion(nil, nil)
                        return
                    }
                    self.performAuthenticatedWAPIRequestAsync(
                        path: path, operation: operation, cookie: freshCookie, expectedHost: expectedHost,
                        tenant: replacement, requiredAccount: requiredAccount, cancellation: cancellation
                    ) { [weak self] retryData, retryStatus, retrySucceeded in
                        guard cancellation?.isCancelled != true else {
                            completion(nil, nil)
                            return
                        }
                        if Self.authFailureStatusCodes.contains(retryStatus) {
                            self?.recordRejectedCookie(freshCookie)
                        }
                        completion(retryData, retrySucceeded ? replacement : nil)
                    }
                }
                return
            }
            completion(data, didSucceed ? tenant : nil)
        }
    }

    private func performAuthenticatedWAPIRequestAsync(
        path: String,
        operation: WAPIOperation,
        cookie: SessionCookie,
        expectedHost: String?,
        tenant: Tenant,
        requiredAccount: String?,
        cancellation: WAPIRequestCancellation?,
        completion: @escaping @Sendable (_ data: Data?, _ statusCode: Int, _ didSucceed: Bool) -> Void
    ) {
        let host = cookie.host
        guard cancellation?.isCancelled != true, observeTenant() == tenant, let url = URL(string: "https://\(host)\(path)") else {
            completion(nil, 0, false)
            return
        }
        // Check ownership of the actual credential before sending either attempt.
        if let requiredAccount {
            let confirmed = tenantLock.withLock {
                observedTenant == tenant && observedSession?.value == cookie.value
                    && authenticatedMember?.owner == tenant && authenticatedMember?.discriminator == requiredAccount
            }
            guard confirmed else {
                completion(nil, 0, false)
                return
            }
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("SESSION=\(cookie.value)", forHTTPHeaderField: "Cookie")
        request.setValue("1.1", forHTTPHeaderField: "Dooray-Api-Version")
        request.setValue("WEB", forHTTPHeaderField: "Dooray-Caller")
        request.setValue("https://\(host)", forHTTPHeaderField: "Origin")
        request.setValue("application/json, image/*", forHTTPHeaderField: "Accept")

        final class RequestState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var watchdog: (any SchedulerToken)?
        }

        let state = RequestState()
        let recoveryAtStart = recoveryGeneration
        let finishRequest = operation.measurement.flatMap { logger?.beginMemoryMeasurement($0) }
        let claimCompletion: @Sendable () -> Bool = {
            state.lock.lock()
            guard !state.finished else {
                state.lock.unlock()
                return false
            }
            state.finished = true
            let watchdog = state.watchdog
            state.watchdog = nil
            state.lock.unlock()
            cancellation?.clearAttempt()
            watchdog?.cancel()
            finishRequest?()
            return true
        }

        let dataTask = session.dataTask(with: request) { [weak self] data, response, error in
            guard claimCompletion() else { return }
            guard cancellation?.isCancelled != true else {
                completion(nil, 0, false)
                return
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                let nsErr = error as NSError
                if !(nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled) {
                    self?.logWAPIFailure(operation, reason: "transport", errorCode: nsErr.domain == NSURLErrorDomain ? nsErr.code : nil)
                }
                if nsErr.domain == NSURLErrorDomain, nsErr.code == NSURLErrorNotConnectedToInternet, let self {
                    self.enrichQueue.async { [weak self] in
                        // An older request can finish after successful socket reauthorization.
                        guard let self, self.currentTenant() == tenant,
                              self.recoveryGeneration == recoveryAtStart,
                              cancellation?.isCancelled != true else { return }
                        self.detailOfflineUntilUptime = self.uptime() + 60
                    }
                }
                completion(nil, statusCode, false)
                return
            }
            if let expectedHost {
                guard let url = response?.url, url.host?.lowercased() == expectedHost,
                      url.scheme == "https", url.port == nil || url.port == 443 else {
                    completion(nil, 0, false)
                    return
                }
            }
            guard statusCode == 200, let data else {
                if !Self.authFailureStatusCodes.contains(statusCode) {
                    self?.logWAPIFailure(operation, reason: "httpStatus", statusCode: statusCode)
                }
                completion(nil, statusCode, false)
                return
            }
            completion(data, statusCode, true)
        }

        if let cancellation {
            let cancel: @Sendable () -> Void = { [weak dataTask] in
                guard claimCompletion() else { return }
                dataTask?.cancel()
                completion(nil, 0, false)
            }
            guard cancellation.install(cancel) else {
                cancel()
                return
            }
        }

        let watchdog = scheduler.scheduleOnce(after: 6.5) { [weak self, weak dataTask] in
            guard claimCompletion() else { return }
            dataTask?.cancel()
            if cancellation?.isCancelled != true {
                self?.logWAPIFailure(operation, reason: "timeout")
            }
            completion(nil, 0, false)
        }
        let started = state.lock.withLock {
            guard !state.finished else { return false }
            state.watchdog = watchdog
            return true
        }

        if started {
            dataTask.resume()
        } else {
            watchdog.cancel()
        }
    }

    private func cleanAttachmentText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = mentionNormalizer(raw)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\t", with: " ")
        var lines = normalized
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        while lines.last?.isEmpty == true { lines.removeLast() }

        var collapsed: [String] = []
        for line in lines {
            if line.isEmpty {
                if collapsed.last?.isEmpty == false {
                    collapsed.append("")
                }
            } else {
                collapsed.append(line)
            }
        }
        let joined = collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }
}
