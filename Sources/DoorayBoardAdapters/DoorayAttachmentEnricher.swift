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
    public let attachment: NotificationAttachment?
    public let fileName: String?
    public let isImageFile: Bool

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
        recentEntries: [DoorayChannelLogEntry]
    ) {
        self.channelId = channelId
        self.isFollowing = isFollowing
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

    public init(threads: [DoorayThreadChannelSummary], failedChannelIds: Set<String> = []) {
        self.threads = threads
        self.failedChannelIds = failedChannelIds
    }
}

public struct DoorayChannelLogsPage: Equatable, Sendable {
    public let entries: [DoorayChannelLogEntry]
    public let hasPrev: Bool

    public init(entries: [DoorayChannelLogEntry], hasPrev: Bool) {
        self.entries = entries
        self.hasPrev = hasPrev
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

public final class DoorayAttachmentEnricher: @unchecked Sendable, AttachmentEnricherPort, ChannelLogsFetching {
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
    private let scheduler: any SchedulerPort
    private let logger: (any LoggerPort)?
    private let callbackQueue: DispatchQueue?
    private let mentionNormalizer: @Sendable (String) -> String
    private let isBotLike: @Sendable (DoorayNotification) -> Bool

    private let enrichQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.enrich", qos: .utility)
    private let mediaPreview = MediaPreview()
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

    private var cachedCookie: (host: String, value: String, sig: CookieFileSignature, fetchedAt: Date)?
    private var cachedCookieMiss: (host: String, sig: CookieFileSignature, fetchedAt: Date)?
    private var rejectedCookieCache: [String: (cookie: String, sig: CookieFileSignature, failedAt: Date)] = [:]
    private var _cookieSQLiteReadCount: Int = 0
    private var lastCookieMissLogDate: Date = .distantPast
    private let cookieCacheTTL: TimeInterval = 900.0
    private let cookieMissCacheTTL: TimeInterval = 30.0
    private let rejectedCookieCooldown: TimeInterval = 60.0
    private let channelLogsCacheTTL: TimeInterval = 2.5
    private let memberNameHitTTL: TimeInterval = 86_400.0
    private let memberNameMissTTL: TimeInterval = 300.0
    private let maxMemberNameCacheEntries = 500
    private var inFlightIds: Set<UUID> = []
    private var inFlightByChannel: [String: [(_ logs: [[String: Any]]?, _ hasPrev: Bool, _ didSucceed: Bool) -> Void]] = [:]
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
            }
            return fields
        }
    }

    // The batch and per-channel waiters are owned by enrichQueue until deinit.
    private final class ThreadDetailBatch {
        var remaining: Int
        var summaries: [DoorayThreadChannelSummary] = []
        var failedChannelIds: Set<String>

        init(remaining: Int, failedChannelIds: Set<String>) {
            self.remaining = remaining
            self.failedChannelIds = failedChannelIds
        }
    }

    private var threadDetailWaiters: [String: [(String, ThreadDetail) -> Void]] = [:]
    private var pendingThreadDetails: Set<String> = []
    private var activeThreadDetailCount = 0
    private var detailOfflineUntil: Date = .distantPast
    private var recoveryGeneration: UInt64 = 0
    private var inFlightMemberWaiters: [String: [@Sendable () -> Void]] = [:]
    // Keep wire bytes, not the much larger JSON object graph, between lookups.
    private struct CachedLogs {
        let channelId: String
        let data: Data
        let limit: Int
        let expiresAt: Date
    }
    private var channelLogsCache: [CachedLogs] = []
    private var cachedLogBytes = 0
    private var logExpiryToken: (any SchedulerToken)?
    private var memberNameCache: [String: (name: String?, fetchedAt: Date)] = [:]
    private var purgeGeneration: UInt64 = 0
    private var attemptedIds: [UUID] = []
    private var attemptedIdSet: Set<UUID> = []
    private var pendingRetryIds: Set<UUID> = []
    private var pendingRetryTokens: [UUID: any SchedulerToken] = [:]
    private var pendingCompletions: [UUID: [@Sendable (UUID, NotificationAttachment?) -> Void]] = [:]
    private let maxAttemptedHistory = 300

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
            !pendingRetryIds.isEmpty
        }
    }

    var cachedLogCountForTesting: Int { enrichQueue.sync { channelLogsCache.count } }

    public var attemptedCountForTesting: Int {
        enrichQueue.sync {
            attemptedIds.count
        }
    }

    public init(
        cookieDBPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayCookieDBRelativePath),
        deepLinkResolver: any DeepLinkResolverPort = DoorayDeepLinkResolver(),
        session: URLSession? = nil,
        clock: any ClockPort = SystemClock(),
        scheduler: (any SchedulerPort)? = nil,
        logger: (any LoggerPort)? = nil,
        callbackQueue: DispatchQueue? = .main,
        mentionNormalizer: @escaping @Sendable (String) -> String = DoorayAttachmentEnricher.defaultMentionNormalizer,
        isBotLike: @escaping @Sendable (DoorayNotification) -> Bool = DoorayAttachmentEnricher.defaultIsBotLike
    ) {
        self.cookieDBPath = cookieDBPath
        self.deepLinkResolver = deepLinkResolver
        self.clock = clock
        self.logger = logger
        self.callbackQueue = callbackQueue
        self.mentionNormalizer = mentionNormalizer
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
        let tokens = cookieLock.withLock {
            let values = Array(pendingRetryTokens.values)
            pendingRetryTokens.removeAll()
            return values
        }
        for token in tokens {
            token.cancel()
        }
        let leftover = cookieLock.withLock {
            let entries = pendingCompletions
            pendingCompletions.removeAll()
            return entries
        }
        for (id, callbacks) in leftover {
            for cb in callbacks {
                Self.deliverCompletion(cb, on: callbackQueue, id: id, attachment: nil)
            }
        }
        let leftoverChannelWaiters = Array(inFlightByChannel.values.joined())
        inFlightByChannel.removeAll()
        for waiter in leftoverChannelWaiters {
            waiter(nil, false, false)
        }
        for (id, waiters) in threadDetailWaiters {
            for waiter in waiters {
                waiter(id, .failed)
            }
        }
        let leftoverMemberWaiters = Array(inFlightMemberWaiters.values.joined())
        inFlightMemberWaiters.removeAll()
        for waiter in leftoverMemberWaiters {
            waiter()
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
        performEnrich(
            notification: notification,
            channelId: channelId,
            attempt: 1,
            bypassAttemptCache: bypassAttemptCache,
            completion: completion
        )
    }

    private func performEnrich(
        notification: DoorayNotification,
        channelId: String,
        attempt: Int,
        bypassAttemptCache: Bool,
        expectedPurgeGeneration: UInt64? = nil,
        completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
    ) {
        let cbQueue = callbackQueue
        if attempt == 1 {
            cookieLock.withLock {
                pendingCompletions[notification.id, default: []].append(completion)
            }
        }
        enrichQueue.async { [weak self] in
            guard let self else { return }
            self.pendingRetryIds.remove(notification.id)
            self.cookieLock.withLock {
                _ = self.pendingRetryTokens.removeValue(forKey: notification.id)
            }
            if let expectedGen = expectedPurgeGeneration, self.purgeGeneration != expectedGen {
                self.inFlightIds.remove(notification.id)
                self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: nil)
                return
            }
            if attempt == 1 {
                if self.inFlightIds.contains(notification.id) {
                    return
                }
                if !bypassAttemptCache && self.attemptedIdSet.contains(notification.id) {
                    self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: nil)
                    return
                }
                self.inFlightIds.insert(notification.id)
            }
            guard DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else {
                self.inFlightIds.remove(notification.id)
                self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: nil)
                return
            }

            let cachedMatch: NotificationAttachment? = {
                guard notification.mediaKind == nil, attempt == 1,
                      let cached = self.cachedLogs(channelId: channelId, limit: 0) else {
                    return nil
                }
                return self.matchAttachment(in: cached.logs, for: notification, channelId: channelId)
            }()
            if let cachedMatch {
                self.inFlightIds.remove(notification.id)
                self.markAttemptedLocked(notification.id)
                self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: cachedMatch)
                return
            }

            let attemptStartGen = self.purgeGeneration
            self.fetchChannelLogsOnQueue(
                channelId: channelId,
                limit: 10,
                bypassLogCache: true
            ) { [weak self] logs, didSucceed in
                guard let self else { return }
                if self.purgeGeneration != attemptStartGen {
                    self.inFlightIds.remove(notification.id)
                    self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: nil)
                    return
                }
                if let logs, let path = MediaPreview.path(in: logs, for: notification, channelId: channelId) {
                    let finishDownload = self.logger?.beginMemoryMeasurement(.imageDownload)
                    self.fetchAuthenticatedWAPIAsync(path: path, operation: .mediaPreview) { [weak self] data, success in
                        finishDownload?()
                        guard let self else { return }
                        self.mediaPreview.prepare(success ? data : nil, logger: self.logger) { [weak self] preview in
                            guard let self else { return }
                            self.enrichQueue.async {
                                self.inFlightIds.remove(notification.id)
                                guard self.purgeGeneration == attemptStartGen else {
                                    self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: nil)
                                    return
                                }
                                self.markAttemptedLocked(notification.id)
                                let attachment = preview.map {
                                    NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil, previewData: $0)
                                }
                                self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: attachment)
                            }
                        }
                    }
                    return
                }
                if notification.mediaKind == nil, let logs,
                   let matched = self.matchAttachment(in: logs, for: notification, channelId: channelId) {
                    self.inFlightIds.remove(notification.id)
                    self.markAttemptedLocked(notification.id)
                    self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: matched)
                    return
                }

                if attempt == 1 && didSucceed {
                    let capturedPurgeGen = attemptStartGen
                    self.pendingRetryIds.insert(notification.id)
                    final class RetryStateBox: @unchecked Sendable {
                        let lock = NSLock()
                        var started = false
                    }
                    let retryBox = RetryStateBox()
                    let token = self.scheduler.scheduleOnce(after: 1.0) { [weak self] in
                        retryBox.lock.withLock { retryBox.started = true }
                        guard let self else { return }
                        self.performEnrich(
                            notification: notification,
                            channelId: channelId,
                            attempt: 2,
                            bypassAttemptCache: false,
                            expectedPurgeGeneration: capturedPurgeGen,
                            completion: completion
                        )
                    }
                    let shouldStore = retryBox.lock.withLock { !retryBox.started }
                    if shouldStore {
                        self.cookieLock.withLock {
                            if self.purgeGeneration == capturedPurgeGen {
                                self.pendingRetryTokens[notification.id] = token
                            } else {
                                token.cancel()
                            }
                        }
                    }
                    return
                }

                self.inFlightIds.remove(notification.id)
                if didSucceed {
                    self.markAttemptedLocked(notification.id)
                }
                self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: nil)
            }
        }
    }

    private func deliverPendingCompletions(
        for id: UUID,
        on callbackQueue: DispatchQueue?,
        attachment: NotificationAttachment?
    ) {
        let callbacks = cookieLock.withLock {
            pendingCompletions.removeValue(forKey: id) ?? []
        }
        for cb in callbacks {
            Self.deliverCompletion(cb, on: callbackQueue, id: id, attachment: attachment)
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
            self.fetchChannelLogsOnQueue(channelId: channelId, limit: 5, bypassLogCache: true) { [weak self] logs, _ in
                if let self, let logs {
                    for log in logs.reversed() {
                        let rawText = log["text"] as? String
                        guard (log["channelId"] as? String ?? channelId) == channelId,
                              !Self.isChannelEvent(rawText),
                              let att = self.extractAttachment(from: log) else { continue }
                        let summary = self.cleanAttachmentText(rawText) ?? ""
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
        let retryTokensToCancel = cookieLock.withLock { () -> [any SchedulerToken] in
            cachedCookie = nil
            cachedCookieMiss = nil
            rejectedCookieCache.removeAll()
            guard critical else { return [] }
            let tokens = Array(pendingRetryTokens.values)
            pendingRetryTokens.removeAll()
            return tokens
        }
        for token in retryTokensToCancel {
            token.cancel()
        }
        enrichQueue.async { [weak self] in
            guard let self else { return }
            self.purgeGeneration &+= 1
            self.logExpiryToken?.cancel()
            self.logExpiryToken = nil
            self.channelLogsCache.removeAll()
            self.cachedLogBytes = 0
            if critical {
                self.memberNameCache.removeAll()
                let leftoverCompletions = self.cookieLock.withLock {
                    let entries = self.pendingCompletions
                    self.pendingCompletions.removeAll()
                    return entries
                }
                self.pendingRetryIds.removeAll()
                self.inFlightIds.removeAll()
                for (id, callbacks) in leftoverCompletions {
                    for cb in callbacks {
                        Self.deliverCompletion(cb, on: self.callbackQueue, id: id, attachment: nil)
                    }
                }
                if self.attemptedIds.count > 100 {
                    let excess = self.attemptedIds.count - 100
                    for oldId in self.attemptedIds.prefix(excess) {
                        self.attemptedIdSet.remove(oldId)
                    }
                    self.attemptedIds.removeFirst(excess)
                }
            }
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
                let fieldLines = fields.prefix(4).compactMap { field -> String? in
                    let fTitle = (field["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let fValue = (field["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !fTitle.isEmpty && !fValue.isEmpty {
                        return "\(fTitle): \(fValue)"
                    } else if !fValue.isEmpty {
                        return fValue
                    } else if !fTitle.isEmpty {
                        return fTitle
                    }
                    return nil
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
        matchAttachment(in: logs, for: notification, channelId: notification.channelId)
    }

    private func matchAttachment(
        in logs: [[String: Any]],
        for notification: DoorayNotification,
        channelId: String?
    ) -> NotificationAttachment? {
        func normalizedName(_ name: String?) -> String? {
            guard let name else { return nil }
            let normalized = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return normalized.isEmpty ? nil : normalized
        }

        let targetSender = normalizedName(notification.sender)
        let targetClean = notification.cleanBody
        let normalizedTargetRaw = mentionNormalizer(notification.body)
        let hasSubstringTarget = targetClean.count >= 3
        var bestText: (attachment: NotificationAttachment, exact: Bool, delta: TimeInterval)?
        var fallback: NotificationAttachment?
        var ambiguousFallback = false

        for log in logs {
            if let channelId, let logChannelId = log["channelId"] as? String, logChannelId != channelId { continue }
            guard let sentMs = Self.parseTimestampMs(log["sentAt"]) else { continue }
            let delta = abs(sentMs / 1000.0 - notification.deliveredDate.timeIntervalSince1970)
            let rawText = log["text"] as? String
            guard delta <= 120.0, !Self.isChannelEvent(rawText) else { continue }

            let sender = log["sender"] as? [String: Any]
            let bot = log["bot"] as? [String: Any]
            let senderBot = sender?["bot"] as? [String: Any]
            if let targetSender, let logSender = normalizedName(logSenderName(log, sender: sender, bot: bot)),
               logSender != targetSender { continue }
            guard let attachment = extractAttachment(from: log) else { continue }

            let logText = cleanAttachmentText(rawText)
            let matchText = logText
                ?? cleanAttachmentText(bot?["name"] as? String)
                ?? cleanAttachmentText(senderBot?["name"] as? String)
                ?? cleanAttachmentText(log["senderName"] as? String)
                ?? ""
            let wholeMatch = !matchText.isEmpty && matchText.caseInsensitiveCompare(targetClean) == .orderedSame
            let exact = logText != nil && wholeMatch
            let matches = wholeMatch
                || (matchText.count >= 3 && normalizedTargetRaw.range(of: matchText, options: .caseInsensitive) != nil)
                || (hasSubstringTarget && (
                    matchText.range(of: targetClean, options: .caseInsensitive) != nil
                        || attachment.title?.range(of: targetClean, options: .caseInsensitive) != nil
                        || attachment.text?.range(of: targetClean, options: .caseInsensitive) != nil
                ))
            if matches {
                if let bestText, (bestText.exact && !exact) || (bestText.exact == exact && bestText.delta <= delta) {
                    continue
                }
                bestText = (attachment, exact, delta)
            } else if delta <= 15.0 && (logText == nil || targetClean.isEmpty) {
                if fallback != nil {
                    ambiguousFallback = true
                } else {
                    fallback = attachment
                }
            }
        }

        return bestText?.attachment ?? (ambiguousFallback ? nil : fallback)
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

    private func markAttemptedLocked(_ id: UUID) {
        guard !attemptedIdSet.contains(id) else { return }
        attemptedIds.append(id)
        attemptedIdSet.insert(id)
        if attemptedIds.count > maxAttemptedHistory {
            let evicted = attemptedIds.removeFirst()
            attemptedIdSet.remove(evicted)
        }
    }

    // Security invariant: never log, print, or persist the SESSION cookie value.
    private func readSessionCookie(forHost rawHost: String?) -> String? {
        guard let normalizedHost = DoorayDeepLinkResolver.sanitizeDomain(rawHost)?.lowercased() else {
            return nil
        }
        let hosts = Self.candidateCookieHosts(for: normalizedHost)
        guard !hosts.isEmpty else { return nil }

        let now = clock.now()
        let currentSig = CookieFileSignature.capture(dbPath: cookieDBPath)
        cookieLock.lock()
        if let cached = cachedCookie,
           cached.host == normalizedHost,
           cached.sig == currentSig,
           now.timeIntervalSince(cached.fetchedAt) < cookieCacheTTL {
            let val = cached.value
            cookieLock.unlock()
            return val
        }
        if let miss = cachedCookieMiss,
           miss.host == normalizedHost,
           miss.sig == currentSig,
           now.timeIntervalSince(miss.fetchedAt) < cookieMissCacheTTL {
            cookieLock.unlock()
            return nil
        }
        cookieLock.unlock()

        guard currentSig.db.exists else {
            cookieLock.lock()
            cachedCookieMiss = (host: normalizedHost, sig: currentSig, fetchedAt: now)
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
            let missNow = clock.now()
            cookieLock.lock()
            cachedCookieMiss = (host: normalizedHost, sig: currentSig, fetchedAt: missNow)
            let shouldLog = missNow.timeIntervalSince(lastCookieMissLogDate) >= 600.0
            if shouldLog {
                lastCookieMissLogDate = missNow
            }
            cookieLock.unlock()
            if shouldLog {
                logger?.log("enrich", "sessionCookieNotFound", level: .warning, fields: ["candidateCount": .number(hosts.count)])
            }
            return nil
        }
        let value = String(cString: cStr)
        guard !value.isEmpty else { return nil }

        cookieLock.lock()
        cachedCookieMiss = nil
        cachedCookie = (host: normalizedHost, value: value, sig: currentSig, fetchedAt: clock.now())
        if let rejected = rejectedCookieCache[normalizedHost],
           rejected.cookie != value || rejected.sig != currentSig {
            rejectedCookieCache.removeValue(forKey: normalizedHost)
        }
        cookieLock.unlock()
        return value
    }

    private func isRejectedSignatureActive(host rawHost: String?, now: Date) -> Bool {
        guard let normalizedHost = DoorayDeepLinkResolver.sanitizeDomain(rawHost)?.lowercased() else { return false }
        let hasRejected = cookieLock.withLock {
            rejectedCookieCache[normalizedHost] != nil
        }
        guard hasRejected else { return false }
        let currentSig = CookieFileSignature.capture(dbPath: cookieDBPath)
        return cookieLock.withLock {
            guard let rejected = rejectedCookieCache[normalizedHost] else { return false }
            return rejected.sig == currentSig
                && now.timeIntervalSince(rejected.failedAt) < rejectedCookieCooldown
        }
    }

    private func isCookieRejected(host rawHost: String?, cookie: String, now: Date) -> Bool {
        guard let normalizedHost = DoorayDeepLinkResolver.sanitizeDomain(rawHost)?.lowercased() else { return false }
        let hasRejected = cookieLock.withLock {
            rejectedCookieCache[normalizedHost] != nil
        }
        guard hasRejected else { return false }
        let currentSig = CookieFileSignature.capture(dbPath: cookieDBPath)
        return cookieLock.withLock {
            guard let rejected = rejectedCookieCache[normalizedHost] else { return false }
            guard rejected.cookie == cookie,
                  rejected.sig == currentSig,
                  now.timeIntervalSince(rejected.failedAt) < rejectedCookieCooldown else {
                return false
            }
            return true
        }
    }

    private func recordRejectedCookie(host rawHost: String?, cookie: String, now: Date) {
        guard let normalizedHost = DoorayDeepLinkResolver.sanitizeDomain(rawHost)?.lowercased() else { return }
        let currentSig = CookieFileSignature.capture(dbPath: cookieDBPath)
        cookieLock.withLock {
            rejectedCookieCache[normalizedHost] = (cookie: cookie, sig: currentSig, failedAt: now)
        }
    }

    private func invalidateCachedCookie(matching cookie: String) {
        cookieLock.lock()
        if cachedCookie?.value == cookie {
            cachedCookie = nil
        }
        cachedCookieMiss = nil
        cookieLock.unlock()
    }

    public func fetchRecentChannelLogs(
        channelId: String,
        limit: Int = 10,
        bypassLogCache: Bool = true,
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
            self.fetchChannelLogsPayloadOnQueue(channelId: channelId, limit: limit, bypassLogCache: bypassLogCache) { [weak self] logs, hasPrev, didSucceed in
                guard let self, didSucceed, let logs else {
                    if let cbQueue {
                        cbQueue.async { completion(nil) }
                    } else {
                        completion(nil)
                    }
                    return
                }
                let entries = logs.compactMap { self.parseChannelLogEntry($0, fallbackChannelId: channelId) }
                let page = DoorayChannelLogsPage(entries: entries, hasPrev: hasPrev)
                if let cbQueue {
                    cbQueue.async { completion(page) }
                } else {
                    completion(page)
                }
            }
        }
    }

    public func fetchThreadChannels(
        channelIds: [String],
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
            let batch = ThreadDetailBatch(remaining: validIds.count, failedChannelIds: invalidIds)
            let collect: (String, ThreadDetail) -> Void = { id, result in
                switch result {
                case .thread(let summary): batch.summaries.append(summary)
                case .notThread: break
                case .failed: batch.failedChannelIds.insert(id)
                }
                batch.remaining -= 1
                guard batch.remaining == 0 else { return }

                // A failed read must not turn into a successful empty baseline.
                let snapshot: DoorayThreadChannelsSnapshot?
                if !batch.failedChannelIds.isEmpty && batch.summaries.isEmpty {
                    snapshot = nil
                } else {
                    batch.summaries.sort { lhs, rhs in
                        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                        return lhs.channelId > rhs.channelId
                    }
                    snapshot = DoorayThreadChannelsSnapshot(threads: batch.summaries, failedChannelIds: batch.failedChannelIds)
                }
                Self.deliverOnQueue(cbQueue) { completion(snapshot) }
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

    private func startPendingThreadDetails() {
        guard !pendingThreadDetails.isEmpty else { return }
        // Fail queued waiters together; socket authorization can still probe for recovery.
        if clock.now() < detailOfflineUntil {
            while let id = pendingThreadDetails.popFirst() {
                threadDetailWaiters.removeValue(forKey: id)?.forEach { $0(id, .failed) }
            }
            return
        }
        while activeThreadDetailCount < 4, let id = pendingThreadDetails.popFirst() {
            activeThreadDetailCount += 1
            fetchAuthenticatedWAPIAsync(path: "/messenger/v1/api/channel/\(id)", operation: .threadDetail(id)) { [weak self] data, didSucceed in
                self?.enrichQueue.async { [weak self] in
                    guard let self else { return }
                    let result = didSucceed ? self.decodeThreadDetail(from: data, channelId: id) : .failed
                    if didSucceed, case .failed = result {
                        self.logWAPIFailure(.threadDetail(id), reason: "invalidResponse")
                    }
                    let waiters = self.threadDetailWaiters.removeValue(forKey: id)
                    self.activeThreadDetailCount -= 1
                    waiters?.forEach { $0(id, result) }
                    self.startPendingThreadDetails()
                }
            }
        }
    }

    public func makeThreadEventStream() -> any ThreadEventStreaming {
        ThreadSocket(logger: logger, authorize: { [weak self] in await self?.authorizeThreadSocket() })
    }

    func authorizeThreadSocket() async -> (request: URLRequest, memberId: String)? {
        await withCheckedContinuation { continuation in
            enrichQueue.async { [weak self] in
                guard let self,
                      let host = DoorayDeepLinkResolver.sanitizeDomain(self.deepLinkResolver.apiHost)?.lowercased() else {
                    continuation.resume(returning: nil)
                    return
                }
                self.fetchAuthenticatedWAPIAsync(
                    path: "/messenger/v1/api/members/me?v=0.2.0",
                    operation: .socketAuthorization,
                    expectedHost: host
                ) { [weak self] data, didSucceed in
                    guard let queue = self?.enrichQueue, didSucceed else {
                        continuation.resume(returning: nil)
                        return
                    }
                    queue.async { [weak self] in
                        let authorization = self?.makeThreadSocketAuthorization(from: data, host: host)
                        if authorization != nil {
                            self?.recoveryGeneration &+= 1
                            self?.detailOfflineUntil = .distantPast
                        }
                        continuation.resume(returning: authorization)
                    }
                }
            }
        }
    }

    private func makeThreadSocketAuthorization(from data: Data?, host: String) -> (request: URLRequest, memberId: String)? {
        guard deepLinkResolver.apiHost?.lowercased() == host,
              let content = Self.decodeWAPIResult(from: data)?["content"] as? [String: Any],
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
            let now = self.clock.now()
            var missingIds: [String] = []
            for id in validIds {
                if !self.hasFreshMemberCacheEntryLocked(id: id, now: now) {
                    missingIds.append(id)
                }
            }
            if missingIds.isEmpty {
                let resolved = self.collectCachedMemberNamesLocked(for: validIds, now: now)
                Self.deliverOnQueue(cbQueue) { completion(resolved) }
                return
            }

            final class BatchWaiterState: @unchecked Sendable {
                let lock = NSLock()
                var remaining: Int
                init(count: Int) { self.remaining = count }
            }
            let batchState = BatchWaiterState(count: missingIds.count)
            let completeOne: @Sendable () -> Void = { [weak self] in
                let isDone = batchState.lock.withLock {
                    batchState.remaining -= 1
                    return batchState.remaining == 0
                }
                guard isDone else { return }
                guard let self else {
                    Self.deliverOnQueue(cbQueue) { completion([:]) }
                    return
                }
                let resolved = self.collectCachedMemberNamesLocked(for: validIds, now: self.clock.now())
                Self.deliverOnQueue(cbQueue) { completion(resolved) }
            }

            var idsToFetch: [String] = []
            for id in missingIds {
                self.inFlightMemberWaiters[id, default: []].append(completeOne)
                if self.inFlightMemberWaiters[id]?.count == 1 {
                    idsToFetch.append(id)
                }
            }
            guard !idsToFetch.isEmpty else { return }

            let sortedFetchIds = idsToFetch.sorted()
            let generationAtStart = self.purgeGeneration
            let chunkSize = 50
            for start in stride(from: 0, to: sortedFetchIds.count, by: chunkSize) {
                let chunk = Array(sortedFetchIds[start..<min(start + chunkSize, sortedFetchIds.count)])
                let queryIds = chunk.joined(separator: ",")
                self.fetchAuthenticatedWAPIAsync(
                    path: "/v2/wapi/members?ids=\(queryIds)",
                    operation: .members
                ) { [weak self] data, didSucceed in
                    guard let self else { return }
                    self.enrichQueue.async { [weak self] in
                        guard let self else { return }
                        if didSucceed,
                           let decodedNames = self.decodeMemberNamesPayload(from: data),
                           self.purgeGeneration == generationAtStart {
                            let storeNow = self.clock.now()
                            for id in chunk {
                                if let found = decodedNames[id], !found.isEmpty {
                                    self.memberNameCache[id] = (name: found, fetchedAt: storeNow)
                                } else {
                                    self.memberNameCache[id] = (name: nil, fetchedAt: storeNow)
                                }
                            }
                            self.trimMemberNameCacheIfNeededLocked()
                        }
                        var callbacksToRun: [@Sendable () -> Void] = []
                        for id in chunk {
                            if let waiters = self.inFlightMemberWaiters.removeValue(forKey: id) {
                                callbacksToRun.append(contentsOf: waiters)
                            }
                        }
                        for cb in callbacksToRun {
                            cb()
                        }
                    }
                }
            }
        }
    }

    private func hasFreshMemberCacheEntryLocked(id: String, now: Date) -> Bool {
        guard let cached = memberNameCache[id] else { return false }
        let ttl = cached.name != nil ? memberNameHitTTL : memberNameMissTTL
        return now.timeIntervalSince(cached.fetchedAt) < ttl
    }

    private func collectCachedMemberNamesLocked(for ids: Set<String>, now: Date) -> [String: String] {
        var resolved: [String: String] = [:]
        for id in ids {
            if let cached = memberNameCache[id],
               let name = cached.name,
               !name.isEmpty,
               now.timeIntervalSince(cached.fetchedAt) < memberNameHitTTL {
                resolved[id] = name
            }
        }
        return resolved
    }

    private func trimMemberNameCacheIfNeededLocked() {
        guard memberNameCache.count > maxMemberNameCacheEntries else { return }
        let sortedOldestFirst = memberNameCache.sorted { lhs, rhs in
            lhs.value.fetchedAt < rhs.value.fetchedAt
        }
        let excess = memberNameCache.count - maxMemberNameCacheEntries
        for entry in sortedOldestFirst.prefix(excess) {
            memberNameCache.removeValue(forKey: entry.key)
        }
    }

    private static func parseTimestampMs(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let n = raw as? Int64 { return Double(n) }
        if let n = raw as? Int { return Double(n) }
        return nil
    }

    private static func parseInt64(_ raw: Any?) -> Int64? {
        if let s = raw as? Int64 { return s }
        if let s = raw as? Int { return Int64(s) }
        if let d = raw as? Double { return Int64(exactly: d.rounded(.towardZero)) }
        return nil
    }

    private static func decodeWAPIResult(from data: Data?) -> [String: Any]? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json["result"] as? [String: Any]
    }

    private func decodeMemberNamesPayload(from data: Data?) -> [String: String]? {
        guard let result = Self.decodeWAPIResult(from: data) else { return nil }
        var mapped: [String: String] = [:]
        if let contents = result["contents"] as? [[String: Any]] {
            for item in contents {
                if let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !id.isEmpty,
                   let name = cleanAttachmentText(item["name"] as? String) {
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
        guard let result = Self.decodeWAPIResult(from: data),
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
        let channelLogMap = references?["channelLogMap"] as? [String: [String: Any]] ?? [:]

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
            if let entry = parseChannelLogEntry(rawLog, fallbackChannelId: channelId, referencedLogId: logId) {
                mergedById[entry.id] = entry
            }
        }
        for logId in item["threadLogs"] as? [String] ?? [] {
            // Only listed entries may fall back to the thread ID when no channel was supplied.
            if let rawLog = channelLogMap[logId], rawLog["channelId"] as? String == nil,
               let entry = parseChannelLogEntry(rawLog, fallbackChannelId: channelId, referencedLogId: logId),
               mergedById[entry.id] == nil {
                mergedById[entry.id] = entry
            }
        }
        let recentEntries = mergedById.values.sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            return lhs.sentAt < rhs.sentAt
        }

        let updatedAt = Self.parseTimestampMs(item["updatedAt"])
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
            title: Self.isChannelEvent(rawTitle) ? nil : cleanAttachmentText(rawTitle),
            seq: Self.parseInt64(item["seq"]) ?? 0,
            readSeq: Self.parseInt64(item["readSeq"]) ?? 0,
            unreadCount: Int(Self.parseInt64(item["unreadCount"]) ?? 0),
            updatedAt: updatedAt,
            recentEntries: recentEntries
        ))
    }

    private static func isChannelEvent(_ text: String?) -> Bool {
        guard let text, text.first(where: { !$0.isWhitespace }) == "{",
              let event = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let kind = event["type"] as? String,
              let payload = event[kind] as? [String: Any],
              let host = payload["host"] else { return false }
        if kind == "createChannel" { return true }
        if kind == "joinMember" { return payload["members"] is [Any] }

        guard kind.hasSuffix("Member") || kind.hasSuffix("Channel") else { return false }
        if let id = host as? String { return DoorayDeepLinkResolver.isStrictAsciiDigits(id) }
        guard let id = host as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID() else { return false }
        return DoorayDeepLinkResolver.isStrictAsciiDigits(id.stringValue)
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

    private static func mentionedMembers(in text: String?) -> Set<String> {
        guard let text, text.contains("](dooray://"), let regex = memberMention else { return [] }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return Set(matches.compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        })
    }

    private func parseChannelLogEntry(
        _ log: [String: Any],
        fallbackChannelId: String,
        referencedLogId: String? = nil
    ) -> DoorayChannelLogEntry? {
        guard let sentMs = Self.parseTimestampMs(log["sentAt"]),
              (log["channelId"] as? String ?? fallbackChannelId) == fallbackChannelId else {
            return nil
        }
        let seq = Self.parseInt64(log["seq"]) ?? 0
        let type = log["type"] as? Int ?? 0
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
        let isEvent = Self.isChannelEvent(rawText)
        // A thread reply can have outer log type 10 while its text envelope still uses type 0.
        let messageText = !isEvent && (type == 0 || type == 10) && !isBotMessage && !(log["file"] is [String: Any])
            ? rawText.flatMap(DoorayTextNormalizer.wrappedMessageText) ?? rawText : rawText
        let text = isEvent ? "" : (type == 5 ? "[스티커]" : (cleanAttachmentText(messageText) ?? ""))
        let embeddedID = log["id"] as? String
        let channelLogId = embeddedID?.isEmpty == false ? embeddedID : referencedLogId
        let id = channelLogId ?? "\(fallbackChannelId):\(seq)"

        let fileDict = isEvent ? nil : log["file"] as? [String: Any]
        let mimeType = (fileDict?["mimeType"] as? String)?.lowercased() ?? ""
        let isImageFile = mimeType.hasPrefix("image/")
        let parsedFileName = cleanAttachmentText(fileDict?["fileName"] as? String)
            ?? cleanAttachmentText(fileDict?["title"] as? String)
            ?? (fileDict != nil && !isImageFile ? "첨부파일" : nil)

        return DoorayChannelLogEntry(
            id: id,
            channelId: fallbackChannelId,
            seq: seq,
            type: type,
            senderId: senderId?.isEmpty == false ? senderId : nil,
            senderName: senderName,
            sentAt: Date(timeIntervalSince1970: sentMs / 1000.0),
            text: text,
            isBotMessage: isBotMessage,
            attachment: isEvent ? nil : extractAttachment(from: log),
            fileName: parsedFileName,
            isImageFile: isImageFile,
            channelLogId: channelLogId,
            mentionedMemberIds: isEvent ? [] : Self.mentionedMembers(in: messageText)
        )
    }

    private static func decodeLogsPayload(from data: Data?) -> (logs: [[String: Any]], hasPrev: Bool)? {
        guard let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = json["result"] as? [String: Any],
              let content = result["content"] as? [String: Any],
              let logs = content["logs"] as? [[String: Any]] else {
            return nil
        }
        let hasPrev = content["hasPrev"] as? Bool ?? false
        return (logs: logs, hasPrev: hasPrev)
    }

    private func cachedLogs(channelId: String, limit: Int) -> (logs: [[String: Any]], hasPrev: Bool)? {
        guard let entry = channelLogsCache.last(where: { $0.channelId == channelId }),
              entry.limit >= limit, entry.expiresAt > clock.now() else { return nil }
        return Self.decodeLogsPayload(from: entry.data)
    }

    private func cacheLogs(_ data: Data, channelId: String, limit: Int) {
        let budget = 2 * 1024 * 1024
        if let index = channelLogsCache.firstIndex(where: { $0.channelId == channelId }) {
            cachedLogBytes -= channelLogsCache.remove(at: index).data.count
        }
        guard data.count <= budget else { return }
        let now = clock.now()
        while let oldest = channelLogsCache.first,
              oldest.expiresAt <= now || channelLogsCache.count >= 40 || cachedLogBytes + data.count > budget {
            cachedLogBytes -= channelLogsCache.removeFirst().data.count
        }
        channelLogsCache.append(CachedLogs(channelId: channelId, data: data, limit: limit,
                                          expiresAt: now.addingTimeInterval(channelLogsCacheTTL)))
        cachedLogBytes += data.count
        scheduleLogExpiry(now: now)
    }

    private func scheduleLogExpiry(now: Date) {
        guard logExpiryToken == nil, let first = channelLogsCache.first else { return }
        let generation = purgeGeneration
        logExpiryToken = scheduler.scheduleOnce(after: first.expiresAt.timeIntervalSince(now)) { [weak self] in
            self?.enrichQueue.async { [weak self] in
                guard let self, self.purgeGeneration == generation else { return }
                self.logExpiryToken = nil
                let now = self.clock.now()
                while let first = self.channelLogsCache.first, first.expiresAt <= now {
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
        completion: @escaping (_ logs: [[String: Any]]?, _ didSucceed: Bool) -> Void
    ) {
        fetchChannelLogsPayloadOnQueue(channelId: channelId, limit: limit, bypassLogCache: bypassLogCache) { logs, _, didSucceed in
            completion(logs, didSucceed)
        }
    }

    private func fetchChannelLogsPayloadOnQueue(
        channelId: String,
        limit: Int,
        bypassLogCache: Bool,
        completion: @escaping (_ logs: [[String: Any]]?, _ hasPrev: Bool, _ didSucceed: Bool) -> Void
    ) {
        if !bypassLogCache, let cached = cachedLogs(channelId: channelId, limit: limit) {
            completion(cached.logs, cached.hasPrev, true)
            return
        }

        let coalesceKey = "\(channelId)#\(limit)"
        if inFlightByChannel[coalesceKey] != nil {
            inFlightByChannel[coalesceKey]?.append(completion)
            return
        }
        inFlightByChannel[coalesceKey] = [completion]
        let generationAtStart = purgeGeneration

        fetchChannelLogsAsync(channelId: channelId, limit: limit) { [weak self] data, didSucceed in
            guard let self else { return }
            self.enrichQueue.async { [weak self] in
                guard let self else { return }
                let waiters = self.inFlightByChannel.removeValue(forKey: coalesceKey) ?? []
                let decoded = didSucceed ? Self.decodeLogsPayload(from: data) : nil
                let parsedLogs = decoded?.logs
                let hasPrev = decoded?.hasPrev ?? false
                let resolvedSuccess = didSucceed && (parsedLogs != nil)
                if let data, resolvedSuccess, self.purgeGeneration == generationAtStart {
                    self.cacheLogs(data, channelId: channelId, limit: limit)
                } else if didSucceed && data != nil && parsedLogs == nil {
                    self.logWAPIFailure(.channelLogs(channelId), reason: "invalidResponse")
                }
                for waiter in waiters {
                    waiter(parsedLogs, hasPrev, resolvedSuccess)
                }
            }
        }
    }

    private func fetchChannelLogsAsync(
        channelId: String,
        limit: Int,
        completion: @escaping @Sendable (_ data: Data?, _ didSucceed: Bool) -> Void
    ) {
        fetchAuthenticatedWAPIAsync(
            path: "/messenger/v1/api/channel/\(channelId)/logs?limit=\(limit)",
            operation: .channelLogs(channelId),
            completion: completion
        )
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

    private func fetchAuthenticatedWAPIAsync(
        path: String,
        operation: WAPIOperation,
        expectedHost: String? = nil,
        completion: @escaping @Sendable (_ data: Data?, _ didSucceed: Bool) -> Void
    ) {
        let host = deepLinkResolver.apiHost
        if let expectedHost, host?.lowercased() != expectedHost {
            completion(nil, false)
            return
        }
        let now = clock.now()
        if isRejectedSignatureActive(host: host, now: now) {
            completion(nil, false)
            return
        }
        let initialSig = CookieFileSignature.capture(dbPath: cookieDBPath)
        guard let initialCookie = readSessionCookie(forHost: host) else {
            completion(nil, false)
            return
        }
        if isCookieRejected(host: host, cookie: initialCookie, now: now) {
            invalidateCachedCookie(matching: initialCookie)
            completion(nil, false)
            return
        }

        performAuthenticatedWAPIRequestAsync(host: host, path: path, operation: operation, cookie: initialCookie, expectedHost: expectedHost) { [weak self] data, statusCode, didSucceed in
            guard let self else {
                completion(nil, false)
                return
            }
            if Self.authFailureStatusCodes.contains(statusCode) {
                self.invalidateCachedCookie(matching: initialCookie)
                self.enrichQueue.async { [weak self] in
                    guard let self else {
                        completion(nil, false)
                        return
                    }
                    let retryHost = self.deepLinkResolver.apiHost
                    if let expectedHost, retryHost?.lowercased() != expectedHost {
                        completion(nil, false)
                        return
                    }
                    let currentSig = CookieFileSignature.capture(dbPath: self.cookieDBPath)
                    if currentSig != initialSig,
                       let freshCookie = self.readSessionCookie(forHost: retryHost),
                       freshCookie != initialCookie {
                        self.performAuthenticatedWAPIRequestAsync(host: retryHost, path: path, operation: operation, cookie: freshCookie, expectedHost: expectedHost) { [weak self] retryData, retryCode, retrySucceed in
                            if Self.authFailureStatusCodes.contains(retryCode) {
                                self?.invalidateCachedCookie(matching: freshCookie)
                                self?.recordRejectedCookie(host: retryHost, cookie: freshCookie, now: self?.clock.now() ?? Date())
                                if case .threadDetail = operation {
                                    self?.logWAPIFailure(operation, reason: "authorizationRejected", statusCode: retryCode)
                                }
                            }
                            completion(retryData, retrySucceed)
                        }
                    } else {
                        self.invalidateCachedCookie(matching: initialCookie)
                        self.recordRejectedCookie(host: retryHost, cookie: initialCookie, now: self.clock.now())
                        if case .threadDetail = operation {
                            self.logWAPIFailure(operation, reason: "authorizationRejected", statusCode: statusCode)
                        }
                        completion(nil, false)
                    }
                }
                return
            }
            completion(data, didSucceed)
        }
    }

    private func performAuthenticatedWAPIRequestAsync(
        host: String?,
        path: String,
        operation: WAPIOperation,
        cookie: String,
        expectedHost: String?,
        completion: @escaping @Sendable (_ data: Data?, _ statusCode: Int, _ didSucceed: Bool) -> Void
    ) {
        guard let host, !host.isEmpty,
              let url = URL(string: "https://\(host)\(path)") else {
            completion(nil, 0, false)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("SESSION=\(cookie)", forHTTPHeaderField: "Cookie")
        request.setValue("1.1", forHTTPHeaderField: "Dooray-Api-Version")
        request.setValue("WEB", forHTTPHeaderField: "Dooray-Caller")
        request.setValue("https://\(host)", forHTTPHeaderField: "Origin")
        request.setValue("application/json, image/*", forHTTPHeaderField: "Accept")

        final class RequestState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var task: URLSessionDataTask?
            var timeoutToken: (any SchedulerToken)?
        }

        let state = RequestState()

        let recoveryAtStart = recoveryGeneration
        let finishOnce: @Sendable (Data?, Int, Bool, Bool) -> Void = { [weak self] data, statusCode, didSucceed, offline in
            state.lock.lock()
            if state.finished {
                state.lock.unlock()
                return
            }
            state.finished = true
            let token = state.timeoutToken
            state.timeoutToken = nil
            state.lock.unlock()
            token?.cancel()
            if offline, let self {
                self.enrichQueue.async { [weak self] in
                    // An older request can finish after successful socket reauthorization.
                    guard let self, self.recoveryGeneration == recoveryAtStart else { return }
                    self.detailOfflineUntil = self.clock.now().addingTimeInterval(60)
                }
            }
            completion(data, statusCode, didSucceed)
        }

        let dataTask = session.dataTask(with: request) { [weak self] data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                let nsErr = error as NSError
                if !(nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled) {
                    self?.logWAPIFailure(operation, reason: "transport", errorCode: nsErr.domain == NSURLErrorDomain ? nsErr.code : nil)
                }
                finishOnce(nil, statusCode, false, nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorNotConnectedToInternet)
                return
            }
            if let expectedHost {
                guard let url = response?.url, url.host?.lowercased() == expectedHost,
                      url.scheme == "https", url.port == nil || url.port == 443 else {
                    finishOnce(nil, 0, false, false)
                    return
                }
            }
            guard statusCode == 200, let data else {
                if !Self.authFailureStatusCodes.contains(statusCode) {
                    self?.logWAPIFailure(operation, reason: "httpStatus", statusCode: statusCode)
                }
                finishOnce(nil, statusCode, false, false)
                return
            }
            finishOnce(data, statusCode, true, false)
        }

        state.lock.lock()
        state.task = dataTask
        state.lock.unlock()

        let timeoutToken = scheduler.scheduleOnce(after: 6.5) { [weak self] in
            state.lock.lock()
            if state.finished {
                state.lock.unlock()
                return
            }
            state.finished = true
            let activeTask = state.task
            state.timeoutToken = nil
            state.lock.unlock()
            activeTask?.cancel()
            self?.logWAPIFailure(operation, reason: "timeout")
            completion(nil, 0, false)
        }

        state.lock.lock()
        let alreadyFinished = state.finished
        if !alreadyFinished {
            state.timeoutToken = timeoutToken
        }
        state.lock.unlock()

        if alreadyFinished {
            timeoutToken.cancel()
        } else {
            dataTask.resume()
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
