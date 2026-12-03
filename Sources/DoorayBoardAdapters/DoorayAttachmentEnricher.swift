import DoorayBoardCore
import Foundation
import SQLite3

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

public final class DoorayAttachmentEnricher: @unchecked Sendable, AttachmentEnricherPort {
    private static let defaultMentionLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[(@[^\]]+)\]\(dooray://[^)]+\)"#,
        options: []
    )

    private static let botSenderKeywords: [String] = [
        "dooray!", "watchdog", "webhook", "github", "gitlab", "jenkins",
        "grafana", "sentry", "datadog", "pagerduty", "prometheus", "alertmanager",
    ]

    public static let defaultMentionNormalizer: @Sendable (String) -> String = { raw in
        guard let regex = defaultMentionLinkRegex else { return raw }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return regex.stringByReplacingMatches(in: raw, options: [], range: range, withTemplate: "$1")
    }

    public static let defaultIsBotLike: @Sendable (DoorayNotification) -> Bool = { notification in
        if notification.title == "Dooray! News" {
            return true
        }
        if let sender = notification.sender {
            let lowerSender = sender.lowercased()
            if botSenderKeywords.contains(where: { lowerSender == $0 || lowerSender.contains($0) }) {
                return true
            }
            return lowerSender.contains("bot")
                || lowerSender.contains("alarm")
                || lowerSender.contains("alert")
                || lowerSender.contains("notify")
                || lowerSender.contains("hook")
        }
        let lowerTitle = notification.title.lowercased()
        return lowerTitle.contains("alert")
            || lowerTitle.contains("alarm")
            || lowerTitle.contains("watchdog")
            || lowerTitle.contains("monitoring")
            || lowerTitle.hasSuffix(" bot")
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

    private var cachedCookie: (host: String, value: String, fetchedAt: Date)?
    private var lastCookieMissLogDate: Date = .distantPast
    private let cookieCacheTTL: TimeInterval = 60.0
    private var inFlightIds: Set<UUID> = []
    private var attemptedIds: [UUID] = []
    private var attemptedIdSet: Set<UUID> = []
    private var pendingRetryIds: Set<UUID> = []
    private let maxAttemptedHistory = 300

    public var hasCachedCookieForTesting: Bool {
        cookieLock.lock()
        defer { cookieLock.unlock() }
        return cachedCookie != nil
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
    }

    public func shouldEnrich(_ notification: DoorayNotification) -> Bool {
        guard !notification.isTest,
              notification.attachment == nil,
              DoorayDeepLinkResolver.isStrictAsciiDigits(notification.channelId) else {
            return false
        }
        return notification.priority == .bot || isBotLike(notification)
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
        completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
    ) {
        enrichQueue.async { [weak self] in
            guard let self else {
                completion(notification.id, nil)
                return
            }
            self.pendingRetryIds.remove(notification.id)
            if attempt == 1 {
                if self.inFlightIds.contains(notification.id)
                    || (!bypassAttemptCache && self.attemptedIdSet.contains(notification.id)) {
                    self.deliverCompletion(completion, id: notification.id, attachment: nil)
                    return
                }
                self.inFlightIds.insert(notification.id)
            }
            guard DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else {
                self.inFlightIds.remove(notification.id)
                self.deliverCompletion(completion, id: notification.id, attachment: nil)
                return
            }

            self.fetchChannelLogsAsync(channelId: channelId, limit: 10) { [weak self] logs, didSucceed in
                guard let self else {
                    completion(notification.id, nil)
                    return
                }
                self.enrichQueue.async { [weak self] in
                    guard let self else {
                        completion(notification.id, nil)
                        return
                    }
                    if let logs, let matched = self.matchAttachment(in: logs, for: notification) {
                        self.inFlightIds.remove(notification.id)
                        self.markAttemptedLocked(notification.id)
                        self.deliverCompletion(completion, id: notification.id, attachment: matched)
                        return
                    }

                    if attempt == 1 && didSucceed {
                        self.pendingRetryIds.insert(notification.id)
                        self.scheduler.scheduleOnce(after: 1.0) { [weak self] in
                            self?.performEnrich(
                                notification: notification,
                                channelId: channelId,
                                attempt: 2,
                                bypassAttemptCache: false,
                                completion: completion
                            )
                        }
                        return
                    }

                    self.inFlightIds.remove(notification.id)
                    if didSucceed {
                        self.markAttemptedLocked(notification.id)
                    }
                    self.deliverCompletion(completion, id: notification.id, attachment: nil)
                }
            }
        }
    }

    public func probeLatestAttachment(channelId: String) -> (summary: String, attachment: NotificationAttachment)? {
        guard DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else { return nil }
        final class ProbeBox: @unchecked Sendable {
            let lock = NSLock()
            var fetchedLogs: [[String: Any]]?
        }
        let semaphore = DispatchSemaphore(value: 0)
        let box = ProbeBox()

        enrichQueue.async { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            self.fetchChannelLogsAsync(channelId: channelId, limit: 5) { logs, _ in
                box.lock.lock()
                box.fetchedLogs = logs
                box.lock.unlock()
                semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + 15.0) == .timedOut {
            return nil
        }
        box.lock.lock()
        let logs = box.fetchedLogs
        box.lock.unlock()

        guard let logs else { return nil }
        for log in logs.reversed() {
            if let att = extractAttachment(from: log) {
                let rawText = log["text"] as? String
                let summary = cleanAttachmentText(rawText) ?? ""
                return (summary, att)
            }
        }
        return nil
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        cookieLock.lock()
        cachedCookie = nil
        cookieLock.unlock()
        if critical {
            enrichQueue.async { [weak self] in
                guard let self else { return }
                if self.attemptedIds.count > 100 {
                    let excess = self.attemptedIds.count - 100
                    for _ in 0..<excess {
                        let evicted = self.attemptedIds.removeFirst()
                        self.attemptedIdSet.remove(evicted)
                    }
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

    public func extractAttachment(from log: [String: Any]) -> NotificationAttachment? {
        guard let attachments = log["attachments"] as? [[String: Any]] else { return nil }
        var firstValid: NotificationAttachment?
        var validCount = 0

        for item in attachments {
            var title = cleanAttachmentText(item["title"] as? String)
            var text = cleanAttachmentText(item["text"] as? String)
            if text == nil, let fields = item["fields"] as? [[String: Any]], !fields.isEmpty {
                let fieldLines = fields.compactMap { field -> String? in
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
                if !fieldLines.isEmpty {
                    text = cleanAttachmentText(fieldLines.joined(separator: "\n"))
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
                }
            }
        }
        guard let firstValid else { return nil }
        let extra = max(0, validCount - 1)
        return NotificationAttachment(
            title: firstValid.title,
            text: firstValid.text,
            titleLink: firstValid.titleLink,
            colorHex: firstValid.colorHex,
            extraCount: extra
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
            guard let att = extractAttachment(from: log) else { continue }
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
            let normText = cleanAttachmentText(log["text"] as? String) ?? ""
            candidates.append(Candidate(attachment: att, normalizedText: normText, timeDelta: delta))
        }

        let textMatches = candidates.filter { cand in
            let logText = cand.normalizedText
            if !logText.isEmpty && !targetClean.isEmpty && logText == targetClean {
                return true
            }
            if logText.count >= 3 && normalizedTargetRaw.contains(logText) {
                return true
            }
            if targetClean.count >= 3 && logText.contains(targetClean) {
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

    private func deliverCompletion(
        _ completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void,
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
        cookieLock.lock()
        if let cached = cachedCookie,
           cached.host == normalizedHost,
           now.timeIntervalSince(cached.fetchedAt) < cookieCacheTTL {
            let val = cached.value
            cookieLock.unlock()
            return val
        }
        cookieLock.unlock()

        guard FileManager.default.fileExists(atPath: cookieDBPath) else {
            return nil
        }

        var srcDb: OpaquePointer?
        guard sqlite3_open_v2(cookieDBPath, &srcDb, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let srcDb else {
            if let srcDb { sqlite3_close(srcDb) }
            return nil
        }
        defer { sqlite3_close(srcDb) }
        sqlite3_busy_timeout(srcDb, 500)

        var memDb: OpaquePointer?
        guard sqlite3_open(":memory:", &memDb) == SQLITE_OK, let memDb else {
            if let memDb { sqlite3_close(memDb) }
            return nil
        }
        defer { sqlite3_close(memDb) }

        guard let backup = sqlite3_backup_init(memDb, "main", srcDb, "main") else {
            return nil
        }
        let stepRC = sqlite3_backup_step(backup, -1)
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
        cachedCookie = (host: normalizedHost, value: value, fetchedAt: clock.now())
        cookieLock.unlock()
        return value
    }

    private func invalidateCachedCookie(matching cookie: String) {
        cookieLock.lock()
        if cachedCookie?.value == cookie {
            cachedCookie = nil
        }
        cookieLock.unlock()
    }

    private func fetchChannelLogsAsync(
        channelId: String,
        limit: Int,
        completion: @escaping @Sendable (_ logs: [[String: Any]]?, _ didSucceed: Bool) -> Void
    ) {
        let host = deepLinkResolver.apiHost
        guard let initialCookie = readSessionCookie(forHost: host) else {
            completion(nil, false)
            return
        }

        performLogsRequestAsync(host: host, channelId: channelId, limit: limit, cookie: initialCookie) { [weak self] logs, statusCode, didSucceed in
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
                        self.performLogsRequestAsync(host: retryHost, channelId: channelId, limit: limit, cookie: freshCookie) { [weak self] retryLogs, retryCode, retrySucceed in
                            if Self.authFailureStatusCodes.contains(retryCode) {
                                self?.invalidateCachedCookie(matching: freshCookie)
                            }
                            completion(retryLogs, retrySucceed)
                        }
                    } else {
                        self.invalidateCachedCookie(matching: initialCookie)
                        completion(nil, false)
                    }
                }
                return
            }
            completion(logs, didSucceed)
        }
    }

    private func performLogsRequestAsync(
        host: String?,
        channelId: String,
        limit: Int,
        cookie: String,
        completion: @escaping @Sendable (_ logs: [[String: Any]]?, _ statusCode: Int, _ didSucceed: Bool) -> Void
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

        let finishOnce: @Sendable ([[String: Any]]?, Int, Bool) -> Void = { logs, statusCode, didSucceed in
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
            completion(logs, statusCode, didSucceed)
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

            do {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let result = json["result"] as? [String: Any],
                      let content = result["content"] as? [String: Any],
                      let logs = content["logs"] as? [[String: Any]] else {
                    finishOnce(nil, statusCode, false)
                    return
                }
                finishOnce(logs, statusCode, true)
            } catch {
                self?.logger?.log("[enrich] WAPI JSON parse failed for channel \(channelId): \(error)")
                finishOnce(nil, statusCode, false)
            }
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
