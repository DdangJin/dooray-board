import DoorayBoardCore
import Foundation
import SQLite3

public struct DoorayChannelLogEntry: Equatable, Sendable {
    public let id: String
    public let channelId: String
    public let seq: Int64
    public let type: Int
    public let senderId: String?
    public let senderName: String?
    public let sentAt: Date
    public let text: String
    public let isBotMessage: Bool
    public let attachment: NotificationAttachment?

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
        attachment: NotificationAttachment?
    ) {
        self.id = id
        self.channelId = channelId
        self.seq = seq
        self.type = type
        self.senderId = senderId
        self.senderName = senderName
        self.sentAt = sentAt
        self.text = text
        self.isBotMessage = isBotMessage
        self.attachment = attachment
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
        NotificationClassifier.isBotLike(title: notification.title, parsedSender: notification.sender, rawBody: notification.cleanBody)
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
    private var inFlightIds: Set<UUID> = []
    private var inFlightByChannel: [String: [(_ logs: [[String: Any]]?, _ hasPrev: Bool, _ didSucceed: Bool) -> Void]] = [:]
    private var channelLogsCache: [String: (logs: [[String: Any]], hasPrev: Bool, limit: Int, fetchedAt: Date)] = [:]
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
    }

    public func shouldEnrich(_ notification: DoorayNotification) -> Bool {
        guard !notification.isTest,
              notification.attachment == nil,
              DoorayDeepLinkResolver.isStrictAsciiDigits(notification.channelId) else {
            return false
        }
        return notification.priority == .bot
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
                guard attempt == 1,
                      let cached = self.channelLogsCache[channelId],
                      self.clock.now().timeIntervalSince(cached.fetchedAt) < self.channelLogsCacheTTL else {
                    return nil
                }
                return self.matchAttachment(in: cached.logs, for: notification)
            }()
            if let cachedMatch {
                self.inFlightIds.remove(notification.id)
                self.markAttemptedLocked(notification.id)
                self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: cachedMatch)
                return
            }

            self.fetchChannelLogsOnQueue(
                channelId: channelId,
                limit: 10,
                bypassLogCache: true
            ) { [weak self] logs, didSucceed in
                guard let self else { return }
                if let logs,
                   let matched = self.matchAttachment(in: logs, for: notification) {
                    self.inFlightIds.remove(notification.id)
                    self.markAttemptedLocked(notification.id)
                    self.deliverPendingCompletions(for: notification.id, on: cbQueue, attachment: matched)
                    return
                }

                if attempt == 1 && didSucceed {
                    let capturedPurgeGen = self.purgeGeneration
                    self.pendingRetryIds.insert(notification.id)
                    let token = self.scheduler.scheduleOnce(after: 1.0) { [weak self] in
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
                    self.cookieLock.withLock {
                        self.pendingRetryTokens[notification.id] = token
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
                        if let att = self.extractAttachment(from: log) {
                            let rawText = log["text"] as? String
                            let summary = self.cleanAttachmentText(rawText) ?? ""
                            box.lock.lock()
                            box.result = (summary, att)
                            box.lock.unlock()
                            break
                        }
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
            self.channelLogsCache.removeAll()
            if critical {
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
        struct Candidate {
            let attachment: NotificationAttachment
            let normalizedText: String
            let timeDelta: TimeInterval
        }

        let targetClean = notification.cleanBody
        let normalizedTargetRaw = mentionNormalizer(notification.body)
        var candidates: [Candidate] = []

        for log in logs {
            let sentMs: Double
            if let d = log["sentAt"] as? Double {
                sentMs = d
            } else if let n = log["sentAt"] as? Int64 {
                sentMs = Double(n)
            } else if let n = log["sentAt"] as? Int {
                sentMs = Double(n)
            } else {
                continue
            }
            let sentDate = Date(timeIntervalSince1970: sentMs / 1000.0)
            let delta = abs(sentDate.timeIntervalSince(notification.deliveredDate))
            guard delta <= 120.0 else { continue }
            guard let att = extractAttachment(from: log) else { continue }
            let normText = cleanAttachmentText(log["text"] as? String)
                ?? cleanAttachmentText((log["bot"] as? [String: Any])?["name"] as? String)
                ?? cleanAttachmentText(((log["sender"] as? [String: Any])?["bot"] as? [String: Any])?["name"] as? String)
                ?? cleanAttachmentText(log["senderName"] as? String)
                ?? ""
            candidates.append(Candidate(attachment: att, normalizedText: normText, timeDelta: delta))
        }

        let textMatches = candidates.filter { cand in
            let logText = cand.normalizedText
            if !logText.isEmpty && !targetClean.isEmpty && logText.caseInsensitiveCompare(targetClean) == .orderedSame {
                return true
            }
            if logText.count >= 3 && normalizedTargetRaw.range(of: logText, options: .caseInsensitive) != nil {
                return true
            }
            if targetClean.count >= 3 && logText.range(of: targetClean, options: .caseInsensitive) != nil {
                return true
            }
            let attTitle = cand.attachment.title ?? ""
            let attText = cand.attachment.text ?? ""
            if targetClean.count >= 3 && (
                attTitle.range(of: targetClean, options: .caseInsensitive) != nil
                    || attText.range(of: targetClean, options: .caseInsensitive) != nil
            ) {
                return true
            }
            return false
        }

        if let bestText = textMatches.min(by: { $0.timeDelta < $1.timeDelta }) {
            return bestText.attachment
        }

        let closeTimeCandidates = candidates.filter { cand in
            cand.timeDelta <= 15.0 && (cand.normalizedText.isEmpty || targetClean.isEmpty)
        }
        return closeTimeCandidates.min(by: { $0.timeDelta < $1.timeDelta })?.attachment
    }

    private static func deliverCompletion(
        _ completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void,
        on callbackQueue: DispatchQueue?,
        id: UUID,
        attachment: NotificationAttachment?
    ) {
        if let callbackQueue {
            callbackQueue.async {
                completion(id, attachment)
            }
        } else {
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
                logger?.log("[enrich] no matching SESSION cookie found (host=\(normalizedHost), candidates=\(hosts.count))")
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

    private func parseChannelLogEntry(_ log: [String: Any], fallbackChannelId: String) -> DoorayChannelLogEntry? {
        let sentMs: Double
        if let d = log["sentAt"] as? Double {
            sentMs = d
        } else if let n = log["sentAt"] as? Int64 {
            sentMs = Double(n)
        } else if let n = log["sentAt"] as? Int {
            sentMs = Double(n)
        } else {
            return nil
        }
        let seq: Int64
        if let s = log["seq"] as? Int64 {
            seq = s
        } else if let s = log["seq"] as? Int {
            seq = Int64(s)
        } else {
            seq = 0
        }
        let type = log["type"] as? Int ?? 0
        let senderDict = log["sender"] as? [String: Any]
        let senderMember = senderDict?["member"] as? [String: Any]
        let senderBot = senderDict?["bot"] as? [String: Any]
        let botDict = log["bot"] as? [String: Any]

        let rawSenderId = (log["senderId"] as? String)
            ?? (senderMember?["id"] as? String)
        let senderId = rawSenderId?.trimmingCharacters(in: .whitespacesAndNewlines)

        let senderName = cleanAttachmentText(log["senderName"] as? String)
            ?? cleanAttachmentText(log["customName"] as? String)
            ?? cleanAttachmentText(botDict?["name"] as? String)
            ?? cleanAttachmentText(senderBot?["name"] as? String)
            ?? cleanAttachmentText(senderMember?["name"] as? String)

        let isBotMessage = (type == 2 || botDict != nil || senderBot != nil)
        let text = cleanAttachmentText(log["text"] as? String) ?? ""
        let id = (log["id"] as? String) ?? "\(fallbackChannelId):\(seq)"
        let chId = (log["channelId"] as? String) ?? fallbackChannelId
        let attachment = extractAttachment(from: log)

        return DoorayChannelLogEntry(
            id: id,
            channelId: chId,
            seq: seq,
            type: type,
            senderId: senderId?.isEmpty == false ? senderId : nil,
            senderName: senderName,
            sentAt: Date(timeIntervalSince1970: sentMs / 1000.0),
            text: text,
            isBotMessage: isBotMessage,
            attachment: attachment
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
        let now = clock.now()
        if !bypassLogCache,
           let cached = channelLogsCache[channelId],
           cached.limit >= limit,
           now.timeIntervalSince(cached.fetchedAt) < channelLogsCacheTTL {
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
                if let parsedLogs, self.purgeGeneration == generationAtStart {
                    if self.channelLogsCache.count > 40 {
                        let cutoff = self.clock.now().addingTimeInterval(-self.channelLogsCacheTTL)
                        self.channelLogsCache = self.channelLogsCache.filter { $0.value.fetchedAt >= cutoff }
                    }
                    self.channelLogsCache[channelId] = (logs: parsedLogs, hasPrev: hasPrev, limit: limit, fetchedAt: self.clock.now())
                } else if didSucceed && data != nil && parsedLogs == nil {
                    self.logger?.log("[enrich] WAPI JSON missing result.content.logs for channel \(channelId)")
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
        let host = deepLinkResolver.apiHost
        guard let initialCookie = readSessionCookie(forHost: host) else {
            completion(nil, false)
            return
        }
        if isCookieRejected(host: host, cookie: initialCookie, now: clock.now()) {
            invalidateCachedCookie(matching: initialCookie)
            completion(nil, false)
            return
        }

        performLogsRequestAsync(host: host, channelId: channelId, limit: limit, cookie: initialCookie) { [weak self] data, statusCode, didSucceed in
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
                    if let freshCookie = self.readSessionCookie(forHost: retryHost), freshCookie != initialCookie {
                        self.performLogsRequestAsync(host: retryHost, channelId: channelId, limit: limit, cookie: freshCookie) { [weak self] retryData, retryCode, retrySucceed in
                            if Self.authFailureStatusCodes.contains(retryCode) {
                                self?.invalidateCachedCookie(matching: freshCookie)
                                self?.recordRejectedCookie(host: retryHost, cookie: freshCookie, now: self?.clock.now() ?? Date())
                            }
                            completion(retryData, retrySucceed)
                        }
                    } else {
                        self.invalidateCachedCookie(matching: initialCookie)
                        self.recordRejectedCookie(host: retryHost, cookie: initialCookie, now: self.clock.now())
                        completion(nil, false)
                    }
                }
                return
            }
            completion(data, didSucceed)
        }
    }

    private func performLogsRequestAsync(
        host: String?,
        channelId: String,
        limit: Int,
        cookie: String,
        completion: @escaping @Sendable (_ data: Data?, _ statusCode: Int, _ didSucceed: Bool) -> Void
    ) {
        guard let host, !host.isEmpty,
              let url = URL(string: "https://\(host)/messenger/v1/api/channel/\(channelId)/logs?limit=\(limit)") else {
            completion(nil, 0, false)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("SESSION=\(cookie)", forHTTPHeaderField: "Cookie")
        request.setValue("1.1", forHTTPHeaderField: "Dooray-Api-Version")
        request.setValue("WEB", forHTTPHeaderField: "Dooray-Caller")
        request.setValue("https://\(host)", forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        final class RequestState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var task: URLSessionDataTask?
            var timeoutToken: (any SchedulerToken)?
        }

        let state = RequestState()

        let finishOnce: @Sendable (Data?, Int, Bool) -> Void = { data, statusCode, didSucceed in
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
            completion(data, statusCode, didSucceed)
        }

        let dataTask = session.dataTask(with: request) { [weak self] data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                let nsErr = error as NSError
                if !(nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled) {
                    self?.logger?.log("[enrich] WAPI request error for channel \(channelId): \(error.localizedDescription)")
                }
                finishOnce(nil, statusCode, false)
                return
            }
            guard statusCode == 200, let data else {
                if !Self.authFailureStatusCodes.contains(statusCode) {
                    self?.logger?.log("[enrich] WAPI HTTP \(statusCode) for channel \(channelId)")
                }
                finishOnce(nil, statusCode, false)
                return
            }
            finishOnce(data, statusCode, true)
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
            self?.logger?.log("[enrich] WAPI request timed out for channel \(channelId)")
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
