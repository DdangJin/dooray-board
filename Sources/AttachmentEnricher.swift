import Foundation
import SQLite3

// MARK: - Dooray Attachment Enricher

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

final class DoorayAttachmentEnricher {
    private let cookieDBPath: String
    private let enrichQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.enrich", qos: .utility)
    private let cookieLock = NSLock()
    private let redirectDelegate = NoRedirectSessionDelegate()
    private let session: URLSession
    private var cachedCookie: (host: String, value: String, fetchedAt: Date)?
    private var lastCookieMissLogDate: Date = .distantPast
    private let cookieCacheTTL: TimeInterval = 60.0
    private var inFlightIds: Set<UUID> = []
    private var attemptedIds: [UUID] = []
    private var attemptedIdSet: Set<UUID> = []
    private let maxAttemptedHistory = 300

    init(cookieDBPath: String = Constants.doorayCookieDBPath) {
        self.cookieDBPath = cookieDBPath
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.0
        cfg.timeoutIntervalForResource = 6.0
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg, delegate: redirectDelegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    func shouldEnrich(_ notification: DoorayNotification) -> Bool {
        guard !notification.isTest,
              notification.attachment == nil,
              DoorayDeepLinkResolver.isStrictAsciiDigits(notification.channelId) else {
            return false
        }
        return notification.priority == .bot || NotificationClassifier.isBotLike(title: notification.title, parsedSender: notification.sender)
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

    func enrich(
        _ notification: DoorayNotification,
        attempt: Int = 1,
        bypassAttemptCache: Bool = false,
        completion: @escaping (NotificationAttachment?) -> Void
    ) {
        enrichQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            if attempt == 1 {
                if self.inFlightIds.contains(notification.id)
                    || (!bypassAttemptCache && self.attemptedIdSet.contains(notification.id)) {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                self.inFlightIds.insert(notification.id)
            }
            guard let chId = notification.channelId, DoorayDeepLinkResolver.isStrictAsciiDigits(chId) else {
                self.inFlightIds.remove(notification.id)
                DispatchQueue.main.async { completion(nil) }
                return
            }

            self.fetchChannelLogsAsync(channelId: chId, limit: 10) { [weak self] logs, didSucceed in
                guard let self else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                self.enrichQueue.async { [weak self] in
                    guard let self else {
                        DispatchQueue.main.async { completion(nil) }
                        return
                    }
                    if let logs, let matched = self.matchAttachment(in: logs, for: notification) {
                        self.inFlightIds.remove(notification.id)
                        self.markAttemptedLocked(notification.id)
                        DispatchQueue.main.async {
                            completion(matched)
                        }
                        return
                    }

                    if attempt == 1 && didSucceed {
                        self.enrichQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                            guard let self else {
                                DispatchQueue.main.async { completion(nil) }
                                return
                            }
                            self.enrich(notification, attempt: 2, completion: completion)
                        }
                        return
                    }

                    self.inFlightIds.remove(notification.id)
                    if didSucceed {
                        self.markAttemptedLocked(notification.id)
                    }
                    DispatchQueue.main.async {
                        completion(nil)
                    }
                }
            }
        }
    }

    func probeLatestAttachment(channelId: String) -> (summary: String, attachment: NotificationAttachment)? {
        guard DoorayDeepLinkResolver.isStrictAsciiDigits(channelId) else { return nil }
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var fetchedLogs: [[String: Any]]?

        enrichQueue.async { [weak self] in
            guard let self else {
                semaphore.signal()
                return
            }
            self.fetchChannelLogsAsync(channelId: channelId, limit: 5) { logs, _ in
                lock.lock()
                fetchedLogs = logs
                lock.unlock()
                semaphore.signal()
            }
        }

        if semaphore.wait(timeout: .now() + 15.0) == .timedOut {
            return nil
        }
        lock.lock()
        let logs = fetchedLogs
        lock.unlock()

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

    func purgeCachesOnMemoryPressure(critical: Bool) {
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

    private static let publicMultiPartSuffixes: Set<String> = [
        "co.kr", "or.kr", "go.kr", "ac.kr", "ne.kr", "re.kr",
        "co.jp", "ne.jp", "or.jp",
        "co.uk", "org.uk",
        "com.au", "com.cn", "com.tw", "com.sg", "com.hk",
    ]

    static func candidateCookieHosts(for rawHost: String? = DoorayDeepLinkResolver.apiHost) -> [String] {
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

    func readSessionCookieForTesting(host: String?) -> String? {
        readSessionCookie(forHost: host)
    }

    // Security invariant: never log, print, or persist the SESSION cookie value.
    private func readSessionCookie(forHost rawHost: String? = DoorayDeepLinkResolver.apiHost) -> String? {
        guard let normalizedHost = DoorayDeepLinkResolver.sanitizeDomain(rawHost)?.lowercased() else {
            return nil
        }
        let hosts = Self.candidateCookieHosts(for: normalizedHost)
        guard !hosts.isEmpty else { return nil }

        cookieLock.lock()
        if let cached = cachedCookie,
           cached.host == normalizedHost,
           Date().timeIntervalSince(cached.fetchedAt) < cookieCacheTTL {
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
            let now = Date()
            cookieLock.lock()
            let shouldLog = now.timeIntervalSince(lastCookieMissLogDate) >= 600.0
            if shouldLog {
                lastCookieMissLogDate = now
            }
            cookieLock.unlock()
            if shouldLog {
                logMessage("[enrich] no matching SESSION cookie found (host=\(normalizedHost), candidates=\(hosts.count))")
            }
            return nil
        }
        let value = String(cString: cStr)
        guard !value.isEmpty else { return nil }

        cookieLock.lock()
        cachedCookie = (host: normalizedHost, value: value, fetchedAt: Date())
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

    private static let authFailureStatusCodes: Set<Int> = [301, 302, 303, 307, 308, 401, 403]

    private func fetchChannelLogsAsync(
        channelId: String,
        limit: Int,
        completion: @escaping (_ logs: [[String: Any]]?, _ didSucceed: Bool) -> Void
    ) {
        guard let initialCookie = readSessionCookie() else {
            completion(nil, false)
            return
        }

        performLogsRequestAsync(channelId: channelId, limit: limit, cookie: initialCookie) { [weak self] firstAttempt in
            guard let self else {
                completion(nil, false)
                return
            }
            if Self.authFailureStatusCodes.contains(firstAttempt.statusCode) {
                self.invalidateCachedCookie(matching: initialCookie)
                self.enrichQueue.async { [weak self] in
                    guard let self else {
                        completion(nil, false)
                        return
                    }
                    if let freshCookie = self.readSessionCookie(), freshCookie != initialCookie {
                        self.performLogsRequestAsync(channelId: channelId, limit: limit, cookie: freshCookie) { [weak self] retryAttempt in
                            if Self.authFailureStatusCodes.contains(retryAttempt.statusCode) {
                                self?.invalidateCachedCookie(matching: freshCookie)
                            }
                            completion(retryAttempt.logs, retryAttempt.didSucceed)
                        }
                    } else {
                        self.invalidateCachedCookie(matching: initialCookie)
                        completion(nil, false)
                    }
                }
                return
            }
            completion(firstAttempt.logs, firstAttempt.didSucceed)
        }
    }

    private func performLogsRequestAsync(
        channelId: String,
        limit: Int,
        cookie: String,
        completion: @escaping (_ result: (logs: [[String: Any]]?, statusCode: Int, didSucceed: Bool)) -> Void
    ) {
        guard let host = DoorayDeepLinkResolver.apiHost, !host.isEmpty,
              let url = URL(string: "https://\(host)/messenger/v1/api/channel/\(channelId)/logs?limit=\(limit)") else {
            completion((nil, 0, false))
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("SESSION=\(cookie)", forHTTPHeaderField: "Cookie")
        request.setValue("1.1", forHTTPHeaderField: "Dooray-Api-Version")
        request.setValue("WEB", forHTTPHeaderField: "Dooray-Caller")
        request.setValue("https://\(host)", forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let stateLock = NSLock()
        var finished = false
        var task: URLSessionDataTask?
        var timeoutItem: DispatchWorkItem?

        let finishOnce: ((logs: [[String: Any]]?, statusCode: Int, didSucceed: Bool)) -> Void = { result in
            stateLock.lock()
            if finished {
                stateLock.unlock()
                return
            }
            finished = true
            let item = timeoutItem
            stateLock.unlock()
            item?.cancel()
            completion(result)
        }

        task = session.dataTask(with: request) { data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                let nsErr = error as NSError
                if !(nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled) {
                    logMessage("[enrich] WAPI request error for channel \(channelId): \(error.localizedDescription)")
                }
                finishOnce((nil, statusCode, false))
                return
            }
            guard statusCode == 200, let data else {
                if !Self.authFailureStatusCodes.contains(statusCode) {
                    logMessage("[enrich] WAPI HTTP \(statusCode) for channel \(channelId)")
                }
                finishOnce((nil, statusCode, false))
                return
            }

            do {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let result = json["result"] as? [String: Any],
                      let content = result["content"] as? [String: Any],
                      let logs = content["logs"] as? [[String: Any]] else {
                    finishOnce((nil, statusCode, false))
                    return
                }
                finishOnce((logs, statusCode, true))
            } catch {
                logMessage("[enrich] WAPI JSON parse failed for channel \(channelId): \(error)")
                finishOnce((nil, statusCode, false))
            }
        }

        let workItem = DispatchWorkItem {
            stateLock.lock()
            if finished {
                stateLock.unlock()
                return
            }
            finished = true
            let activeTask = task
            stateLock.unlock()
            activeTask?.cancel()
            logMessage("[enrich] WAPI request timed out for channel \(channelId)")
            completion((nil, 0, false))
        }
        stateLock.lock()
        timeoutItem = workItem
        stateLock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6.5, execute: workItem)
        task?.resume()
    }

    private func cleanAttachmentText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = DoorayTextNormalizer.normalizeMentions(raw)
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

    func extractAttachment(from log: [String: Any]) -> NotificationAttachment? {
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

    func matchAttachment(in logs: [[String: Any]], for notification: DoorayNotification) -> NotificationAttachment? {
        struct Candidate {
            let attachment: NotificationAttachment
            let normalizedText: String
            let timeDelta: TimeInterval
        }

        let targetClean = notification.cleanBody
        let normalizedTargetRaw = DoorayTextNormalizer.normalizeMentions(notification.body)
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
}

