import Foundation

// MARK: - Text Normalization & Message Parsing

/// What a server log row shows. Only the row's own `type` says whether `text` is a payload:
/// people and bots also send JSON as ordinary text, so its shape proves nothing.
package enum ServerLogContent {
    package static let sticker = 5
    package static let forward = 9
    package static let unsupportedText = "지원하지 않는 형식의 메시지"

    case event
    /// The row holding the visible `type`, `text`, `file` and `attachments`.
    /// Its ID, sequence, sender and time may belong to a forwarded message, so read those from the original.
    case message([String: Any])
    case unsupported(MessageAnomaly)

    package static func resolve(_ row: [String: Any]) -> Self {
        guard let value = row["type"] else { return .message(row) }
        let text = row["text"] as? String ?? ""
        let hasPayload = text.first(where: { !$0.isWhitespace }) == "{"
        switch integer(value) {
        case -1, 1:
            return .event
        case 0, 2, 4, sticker, 6:
            return .message(row)
        case 10 where hasPayload:
            guard let reply = object(text) else { return .unsupported(.malformedEnvelope) }
            guard let type = integer(reply["type"]), [0, 2, 4, sticker].contains(type),
                  let content = reply["text"] as? String else { return .unsupported(.unsupportedEnvelope) }
            // An uploaded file stays on the outer row.
            return .message(row.merging(["type": type, "text": content]) { $1 })
        case forward where hasPayload:
            guard let payload = object(text) else { return .unsupported(.malformedEnvelope) }
            guard let original = payload["log"] as? [String: Any] else { return .unsupported(.unsupportedEnvelope) }
            return resolve(original)
        default:
            return hasPayload ? .unsupported(.unsupportedLogType) : .message(row)
        }
    }

    private static let translatedKeys = ["text", "title", "value", "pretext", "fallback"]

    /// App messages carry their translations beside the default text: `texts` beside `text`, `titles` beside `title`.
    /// Returns the row, with its attachments and their fields, in the first of `languages` that it offers.
    package static func localized(_ row: [String: Any], languages: [String]) -> [String: Any] {
        var row = row
        for key in translatedKeys {
            guard let translations = row[key + "s"] as? [String: Any], row[key] is String else { continue }
            let text = languages.lazy.compactMap { language in
                translations[language.prefix { $0 != "-" && $0 != "_" }.lowercased()] as? String
            }.first { !$0.isEmpty }
            if let text { row[key] = text }
        }
        for key in ["attachments", "fields"] {
            guard let items = row[key] as? [[String: Any]], !items.isEmpty else { continue }
            row[key] = items.map { localized($0, languages: languages) }
        }
        return row
    }

    /// Every wording of an app message. Messenger announces it in its own language, which may not be the Mac's.
    package static func translations(of row: [String: Any]) -> [String] {
        (row["texts"] as? [String: Any])?.values.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
    }

    /// A link preview updates the row as well, but only the sender's own edit sets this flag.
    package static func isEdited(_ row: [String: Any]) -> Bool { integer(row["flags"]) == 2 }

    /// A deleted message leaves an empty row behind only if a thread hangs from it.
    package static func isDeleted(_ row: [String: Any]) -> Bool {
        let flags = integer(row["flags"])
        return flags == 1 || flags == 3
    }

    package static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    /// For thread titles, which carry a system record without a row type.
    package static func isChannelEvent(_ text: String?) -> Bool {
        guard let text, text.first(where: { !$0.isWhitespace }) == "{", let record = object(text),
              let kind = record["type"] as? String, let payload = record[kind] as? [String: Any],
              let host = payload["host"] else { return false }
        if kind == "createChannel" { return true }
        if kind == "joinMember" { return payload["members"] is [Any] }
        guard kind.hasSuffix("Member") || kind.hasSuffix("Channel") else { return false }
        if let id = host as? String { return DeepLinkValidator.isStrictAsciiDigits(id) }
        guard let id = host as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID() else { return false }
        return DeepLinkValidator.isStrictAsciiDigits(id.stringValue)
    }

    private static func object(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }
}

public enum DoorayTextNormalizer {

    private static let mentionLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[(@[^\]]+)\]\(dooray://[^)]+\)"#,
        options: []
    )

    public static func normalizeMentions(_ raw: String) -> String {
        guard raw.contains("](dooray://"), let regex = mentionLinkRegex else { return raw }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return regex.stringByReplacingMatches(in: raw, options: [], range: range, withTemplate: "$1")
    }
}

public enum MessageParser {
    private static let nonSenderPrefixes: Set<String> = [
        "re", "fwd", "fw", "todo", "note", "info", "warn", "warning", "error", "http", "https", "url",
        "pr", "fyi", "fix", "status", "notice", "update",
        "참고", "결론", "요약", "질문", "알림", "공지", "안내", "확인", "요청", "공유", "이슈", "주의",
        "시간", "장소", "제목", "오류", "원인", "결과", "일정", "내용", "링크", "문의",
        "작업", "일시", "배포", "에러", "답변", "상태",
    ]

    private static let disallowedSenderChars = CharacterSet(charactersIn: "?!,;\"'\t[]")
    private static let disallowedDoorayBotSenderChars = CharacterSet(charactersIn: "?,;\"'\t[]")
    private static let leadingDisallowedSenderChars = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: "-•@#*[>/`"))
    private static let digitsAndColonsChars = CharacterSet(charactersIn: "0123456789:")

    public static func parse(body: String) -> (sender: String?, cleanBody: String) {
        parse(body: body, extractLeadingSender: true)
    }

    public static func cleanBodyPreservingPrefix(_ body: String) -> String {
        parse(body: body, extractLeadingSender: false).cleanBody
    }

    private static func parse(body: String, extractLeadingSender: Bool) -> (sender: String?, cleanBody: String) {
        // An upload label wraps a filename, not prose: whitespace and mention-like text are literal.
        if DoorayNotification.hasUploadName(body) { return (nil, body) }
        if extractLeadingSender, let colon = body.range(of: ": "),
           DoorayNotification.hasUploadName(body[colon.upperBound...]),
           !body[..<colon.lowerBound].contains(where: \.isNewline),
           let prefix = extractSenderPrefix(from: body) {
            return (prefix.sender, prefix.remainder)
        }
        let rawLines = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        return cleanLines(rawLines, extractLeadingSender: extractLeadingSender, keepFences: false,
                          normalizeProse: DoorayTextNormalizer.normalizeMentions)
    }

    /// Server log entries keep delimiters until they are turned into notifications. This keeps
    /// literal code from being normalized as prose when the display body is generated.
    package static func prepareServerLogText(_ body: String, normalizeMentions: (String) -> String) -> String {
        let rawLines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return cleanLines(rawLines, extractLeadingSender: false, keepFences: true) {
            normalizeMentions($0).replacingOccurrences(of: "\t", with: " ")
        }.cleanBody
    }

    private static func cleanLines(
        _ rawLines: [String], extractLeadingSender: Bool, keepFences: Bool, normalizeProse: (String) -> String
    ) -> (sender: String?, cleanBody: String) {
        var sender: String?
        var bodyLines: [String] = []
        var openCode: (start: Int, delimiter: Substring)?
        var hasCode = false
        var pendingBlank = false

        func finishCode(at start: Int) {
            if keepFences || hasCode {
                pendingBlank = false
            } else {
                bodyLines.removeSubrange(start...)
            }
            openCode = nil
        }

        for (index, rawLine) in rawLines.enumerated() {
            var line = rawLine
            if extractLeadingSender, index == 0, let extracted = extractSenderPrefix(from: line) {
                sender = extracted.sender
                line = extracted.remainder
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let code = openCode {
                if trimmed[...] == code.delimiter {
                    if keepFences { bodyLines.append(trimmed) }
                    finishCode(at: code.start)
                } else {
                    bodyLines.append(line)
                    hasCode = hasCode || !trimmed.isEmpty
                }
                continue
            }

            let delimiter = trimmed.prefix { $0 == "`" }
            if delimiter.count >= 3, !trimmed[delimiter.endIndex...].contains("`") {
                openCode = (bodyLines.count, delimiter)
                if pendingBlank { bodyLines.append("") }
                if keepFences { bodyLines.append(trimmed) }
                hasCode = false
            } else {
                let prose = normalizeProse(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if prose.isEmpty {
                    pendingBlank = !bodyLines.isEmpty
                } else {
                    if pendingBlank { bodyLines.append("") }
                    bodyLines.append(prose)
                    pendingBlank = false
                }
            }
        }
        if let code = openCode { finishCode(at: code.start) }
        return (sender, bodyLines.joined(separator: "\n"))
    }

    private static func extractSenderPrefix(from firstLine: String) -> (sender: String, remainder: String)? {
        guard let colonRange = firstLine.range(of: ": ") else { return nil }
        let candidate = String(firstLine[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard !candidate.isEmpty, candidate.count <= 30 else { return nil }
        if let firstScalar = candidate.unicodeScalars.first {
            if leadingDisallowedSenderChars.contains(firstScalar) {
                return nil
            }
        }
        let lower = candidate.lowercased()
        let disallowedSet = lower.hasPrefix("dooray!") ? disallowedDoorayBotSenderChars : disallowedSenderChars
        if candidate.unicodeScalars.contains(where: { disallowedSet.contains($0) }) {
            return nil
        }
        if lower.contains("http") || candidate.contains("//") || candidate.hasSuffix("/") || nonSenderPrefixes.contains(lower) {
            return nil
        }
        // Avoid clock timestamps like "14:00: ..."
        if candidate.unicodeScalars.allSatisfy({ digitsAndColonsChars.contains($0) }) {
            return nil
        }
        if candidate.contains("`"), inlineCodeContainsDelimiter(in: firstLine, at: colonRange.lowerBound) {
            return nil
        }
        let remainder = String(firstLine[colonRange.upperBound...])
        return (candidate, remainder)
    }

    private static func inlineCodeContainsDelimiter(in line: String, at colon: String.Index) -> Bool {
        // Only runs in the short sender candidate can open a span across the colon.
        var remaining = line.prefix { !$0.isNewline }
        while let start = remaining.firstIndex(of: "`"), start < colon {
            let opening = remaining[start...].prefix { $0 == "`" }
            remaining = remaining[opening.endIndex...]
            var search = remaining
            while let end = search.firstIndex(of: "`") {
                let closing = search[end...].prefix { $0 == "`" }
                search = search[closing.endIndex...]
                guard closing == opening else { continue }
                if end > colon { return true }
                remaining = search
                break
            }
        }
        return false
    }
}

// MARK: - Mention Highlighting & Classification

public struct MentionHighlighter: MentionRangeMatching, Sendable {
    private static let channelTokens = ["@channel", "@all"]

    public init() {}

    public func matchRanges(in text: String, rule: MentionRule) -> [TextRange] {
        Self.matchRanges(in: text, rule: rule)
    }

    public static func matchRanges(in text: String, rule: MentionRule) -> [TextRange] {
        guard !text.isEmpty else { return [] }
        var ranges: [TextRange] = []

        func appendMatches(for token: String, needsBoundary: Bool) {
            var searchStart = text.startIndex
            while let found = firstMatch(of: token, in: text, from: searchStart, needsBoundary: needsBoundary) {
                let nsRange = NSRange(found, in: text)
                ranges.append(TextRange(utf16Location: nsRange.location, utf16Length: nsRange.length))
                searchStart = found.upperBound
            }
        }

        for kw in rule.keywords {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            appendMatches(for: trimmed, needsBoundary: needsWordBoundary(for: trimmed))
        }

        if rule.includeChannelMention {
            for token in channelTokens {
                appendMatches(for: token, needsBoundary: true)
            }
        }

        guard ranges.count > 1 else { return ranges }
        ranges.sort { lhs, rhs in
            if lhs.utf16Location != rhs.utf16Location {
                return lhs.utf16Location < rhs.utf16Location
            }
            return lhs.utf16Length > rhs.utf16Length
        }
        var merged: [TextRange] = []
        merged.reserveCapacity(ranges.count)
        for current in ranges {
            if let last = merged.last {
                let lastEnd = last.utf16Location + last.utf16Length
                let currentEnd = current.utf16Location + current.utf16Length
                if current.utf16Location <= lastEnd {
                    let combinedEnd = max(lastEnd, currentEnd)
                    merged[merged.count - 1] = TextRange(
                        utf16Location: last.utf16Location,
                        utf16Length: combinedEnd - last.utf16Location
                    )
                    continue
                }
            }
            merged.append(current)
        }
        return merged
    }

    public static func containsMatch(in text: String, rule: MentionRule) -> Bool {
        guard !text.isEmpty else { return false }
        for kw in rule.keywords {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if firstMatch(of: trimmed, in: text, from: text.startIndex, needsBoundary: needsWordBoundary(for: trimmed)) != nil {
                return true
            }
        }
        return rule.includeChannelMention && channelTokens.contains {
            firstMatch(of: $0, in: text, from: text.startIndex, needsBoundary: true) != nil
        }
    }

    private static func firstMatch(
        of token: String, in text: String, from start: String.Index, needsBoundary: Bool
    ) -> Range<String.Index>? {
        var searchStart = start
        while searchStart < text.endIndex,
              let found = text.range(of: token, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            if !needsBoundary || isTokenBoundary(text, range: found) {
                return found
            }
            // A rejected match can overlap a later match with valid boundaries.
            searchStart = text.unicodeScalars.index(after: found.lowerBound)
        }
        return nil
    }

    private static func needsWordBoundary(for keyword: String) -> Bool {
        // Apply boundary checks when keyword contains ASCII alphanumerics or starts with `@` (prevents @dev matching user@dev.com or @developer, while allowing @홍길동님).
        keyword.unicodeScalars.contains(where: { isAsciiAlphanumeric($0) }) || keyword.hasPrefix("@")
    }

    private static func isEmailOrWordScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 48 && v <= 57)   // 0-9
            || (v >= 65 && v <= 90)   // A-Z
            || (v >= 97 && v <= 122)  // a-z
            || v == 46                // .
            || v == 95                // _
            || v == 45                // -
    }

    private static func isAsciiAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (v >= 48 && v <= 57)   // 0-9
            || (v >= 65 && v <= 90)   // A-Z
            || (v >= 97 && v <= 122)  // a-z
    }

    private static func isTokenBoundary(_ text: String, range: Range<String.Index>) -> Bool {
        let scalars = text.unicodeScalars
        let lower = range.lowerBound.samePosition(in: scalars) ?? range.lowerBound
        let upper = range.upperBound.samePosition(in: scalars) ?? range.upperBound

        if lower > scalars.startIndex {
            let prevIdx = scalars.index(before: lower)
            if isEmailOrWordScalar(scalars[prevIdx]) { return false }
        }
        if upper < scalars.endIndex {
            let next = scalars[upper]
            if next.value == 46 { // '.'
                let afterDot = scalars.index(after: upper)
                if afterDot < scalars.endIndex && isAsciiAlphanumeric(scalars[afterDot]) {
                    return false
                }
            } else if isEmailOrWordScalar(next) {
                return false
            }
        }
        return true
    }
}

public extension SettingsSnapshot {
    var mentionRule: MentionRule {
        MentionRule(keywords: mentionKeywords, includeChannelMention: includeChannelMention)
    }
}

public enum NotificationClassifier {
    private static let pureBotTitles: Set<String> = [
        "Dooray! News",
    ]

    private static let botSenderKeywords: [String] = [
        "dooray!",
        "watchdog",
        "webhook",
        "github",
        "gitlab",
        "jenkins",
        "grafana",
        "sentry",
        "datadog",
        "pagerduty",
        "prometheus",
        "alertmanager",
        "monitor",
        "monitoring",
        "notifier",
        "argocd",
        "kibana",
        "zabbix",
        "opsgenie",
        "sonarqube",
    ]

    private static let standaloneBotTokens: Set<String> = [
        "bot", "monitor", "monitoring", "watchdog", "webhook", "hook",
        "alert", "alarm", "notify", "notifier",
        "github", "gitlab", "jenkins", "grafana", "sentry", "datadog",
        "pagerduty", "prometheus", "alertmanager", "argocd", "kibana",
        "zabbix", "opsgenie", "sonarqube",
    ]

    private static let nonBotSuffixWords: Set<String> = [
        "robot", "reboot", "about", "abbot", "talbot",
    ]

    private static let webhookPrefixTokens: Set<String> = [
        "daily", "weekly", "monthly", "hourly", "cron", "batch", "digest",
        "scheduler", "deploy", "release", "pipeline", "healthcheck",
        "ci", "cd", "sync", "auto", "report", "status", "summary",
    ]

    private static let webhookSuffixTokens: Set<String> = [
        "report", "digest", "summary", "check", "sync", "cron", "job", "pipeline",
        "리포트", "요약", "체크", "알림", "알람", "배치",
    ]

    private static let webhookDelimiterChars = CharacterSet(charactersIn: "-_ \t")
    private static let titleTokenDelimiters = CharacterSet(charactersIn: " \t-_/[]( )")
    private static let standaloneBotTokenDelimiters = CharacterSet(charactersIn: " \t-_/( )")
    private static let conversationalPunctuation = CharacterSet(charactersIn: "?~,;\"'…。")

    private static let groupRoomTopicMarkers: [String] = [
        "센터", "운영환경", "운영", "본부", "스터디", "프로젝트",
        "위원회", "협의체", "현황", "리포트", "브리핑", "점검", "장애", "공지",
    ]

    private static let groupRoomTechTokens: Set<String> = [
        "ai", "qa", "sre", "devops", "tf", "tft",
    ]

    private static let dmShortAckWords: Set<String> = [
        "확인", "넵", "네", "예", "ㅇㅋ", "ok", "okay", "yes", "no",
        "감사", "고맙", "알겠", "안녕", "점심", "수고", "죄송", "잠시만",
    ]

    private static let groupSystemMarkers: [String] = [
        "님이 대화방에 ",
        "님이 대화방에서 ",
        "님을 초대했습니다",
        "님이 초대되었습니다",
        "대화방 이름을 변경",
        "님이 나갔습니다",
        "님이 퇴장했습니다",
        "님이 입장했습니다",
        "대화방 공지를 등록",
        "공지를 등록했습니다",
        "투표를 생성했습니다",
        "투표가 종료되었습니다",
        "대화방 설명을 변경",
    ]

    private static let groupRoomMarkers: [String] = [
        "대화방", "알림방", "알람방", "공지방", "배포방", "대응방",
        "운영방", "개발방", "작업방", "단체방", "단톡방", "프로젝트방",
    ]

    private static let koreanConversationalEndings: [String] = [
        "ㅋㅋ", "ㅎㅎ", "ㅠㅠ",
        "요", "다", "까", "죠", "네", "지", "야", "어", "아", "해", "줘", "함", "됨", "임", "음",
    ]

    public static func containsMentionKeyword(in text: String, rule: MentionRule) -> Bool {
        MentionHighlighter.containsMatch(in: text, rule: rule)
    }

    public static func isBotLike(title: String, parsedSender: String?, rawBody: String? = nil, isThread: Bool = false) -> Bool {
        let strippedTitle = ChannelTitleMatcher.strippingMultiTenantPrefix(title)
        if pureBotTitles.contains(title) || pureBotTitles.contains(strippedTitle)
            || (!isThread && strippedTitle.lowercased().hasPrefix("dooray!")) {
            return true
        }
        if let sender = parsedSender {
            let lowerSender = sender.lowercased()
            if botSenderKeywords.contains(where: { lowerSender == $0 || lowerSender.contains($0) }) {
                return true
            }
            if lowerSender.contains("봇") || lowerSender.contains("알리미")
                || lowerSender.contains("alarm") || lowerSender.contains("alert")
                || lowerSender.contains("notify") {
                return true
            }
            let senderTokens = lowerSender
                .components(separatedBy: standaloneBotTokenDelimiters)
                .filter { !$0.isEmpty }
            return senderTokens.contains { token in
                if token == "bot" || token == "hook" || token == "webhook" {
                    return true
                }
                if token.count >= 4 && token.hasSuffix("bot") && !nonBotSuffixWords.contains(token) {
                    return true
                }
                return false
            }
        }
        if let rawBody, isStandaloneBotSenderBody(rawBody) {
            return true
        }
        // A confirmed reply in an alert room does not inherit the title-based BOT heuristic.
        if isThread { return false }
        let lowerTitle = strippedTitle.lowercased()
        if lowerTitle.contains("alert") || lowerTitle.contains("alarm") || lowerTitle.contains("watchdog")
            || lowerTitle.contains("monitoring") || lowerTitle.contains("webhook")
            || lowerTitle.contains("모니터링") || lowerTitle.contains("알림봇") || lowerTitle.contains("알람봇")
            || lowerTitle.hasSuffix(" bot") {
            return true
        }
        let titleTokens = lowerTitle
            .components(separatedBy: titleTokenDelimiters)
            .filter { !$0.isEmpty }
        return titleTokens.contains { $0 == "monitor" || $0 == "bot" || $0 == "봇" }
    }

    private static func isStandaloneBotSenderBody(_ rawBody: String) -> Bool {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              trimmed.count <= 36 else {
            return false
        }

        let words = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard (1...4).contains(words.count) else { return false }

        let lower = trimmed.lowercased()
        if trimmed.unicodeScalars.contains(where: { conversationalPunctuation.contains($0) }) {
            return false
        }
        if trimmed.contains("!") && !lower.hasPrefix("dooray!") {
            return false
        }
        if koreanConversationalEndings.contains(where: { lower.hasSuffix($0) }) {
            return false
        }
        if lower.hasPrefix("dooray!") {
            return true
        }

        if trimmed.contains("-") || trimmed.contains("_") {
            let delimTokens = lower
                .components(separatedBy: webhookDelimiterChars)
                .filter { !$0.isEmpty }
            if let first = delimTokens.first, webhookPrefixTokens.contains(first) {
                return true
            }
            if let last = delimTokens.last, webhookSuffixTokens.contains(last) {
                return true
            }
        }

        // Single all-lowercase pure ASCII word (e.g. "monitor", "github", "alert") is usually casual DM text.
        if words.count == 1 && trimmed.unicodeScalars.allSatisfy({ $0.value >= 97 && $0.value <= 122 }) {
            return false
        }

        let tokens = lower
            .components(separatedBy: standaloneBotTokenDelimiters)
            .filter { !$0.isEmpty }
        return tokens.contains { token in
            if standaloneBotTokens.contains(token) {
                return true
            }
            if token.hasSuffix("봇") || token.hasSuffix("알리미") {
                return true
            }
            if token.count >= 4 && token.hasSuffix("bot") && !nonBotSuffixWords.contains(token) {
                return true
            }
            return false
        }
    }

    public static func classify(
        title: String,
        rawBody: String,
        parsedSender: String?,
        rule: MentionRule,
        isThread: Bool = false
    ) -> PriorityTier {
        if containsMentionKeyword(in: rawBody, rule: rule) {
            return .mention
        }
        return classifyWithoutMention(title: title, rawBody: rawBody, parsedSender: parsedSender, isThread: isThread)
    }

    private static func classifyWithoutMention(
        title: String, rawBody: String, parsedSender: String?, isThread: Bool
    ) -> PriorityTier {
        // Pure bot feeds, bot senders, or attachment-only standalone bot sender bodies.
        if isBotLike(title: title, parsedSender: parsedSender, rawBody: rawBody, isThread: isThread) {
            return .bot
        }

        // Human messages: sender prefix, group system event, or group room/thread -> group; otherwise DM.
        if isThread || parsedSender != nil || isGroupSystemMessage(rawBody) || isGroupRoomTitle(title) {
            return .group
        }
        return .dm
    }

    public static func isGroupSystemMessage(_ body: String) -> Bool {
        groupSystemMarkers.contains { body.contains($0) }
    }

    private static func isGroupRoomTitle(_ title: String) -> Bool {
        let stripped = ChannelTitleMatcher.strippingMultiTenantPrefix(title)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return false }

        if stripped.contains(" | ") { return true }
        var analysisTitle = stripped
        if stripped.hasPrefix("["), let closeIdx = stripped.range(of: "] ") {
            let afterBracket = stripped[closeIdx.upperBound...].trimmingCharacters(in: .whitespaces)
            // Treat "[팀] 백엔드 운영" as a group room while keeping "[플랫폼팀] 홍길동" 1:1 DMs as DM.
            if afterBracket.contains(" ") || afterBracket.count > 5 {
                return true
            }
            analysisTitle = String(afterBracket)
        }
        if let parenRange = analysisTitle.range(of: " (", options: .backwards), analysisTitle.hasSuffix(")") {
            analysisTitle = String(analysisTitle[..<parenRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let words = analysisTitle.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        if words.count >= 3 {
            return true
        }
        if words.count >= 2 {
            let lowerAnalysis = analysisTitle.lowercased()
            if groupRoomTopicMarkers.contains(where: { lowerAnalysis.contains($0) }) {
                return true
            }
            if words.contains(where: { groupRoomTechTokens.contains($0.lowercased()) }) {
                return true
            }
        }
        if groupRoomMarkers.contains(where: { stripped.contains($0) }) {
            return true
        }
        if stripped.count > 2 && (stripped.hasSuffix("채널") || stripped.contains(" 채널")) {
            return true
        }
        return false
    }

    private static func hasNonConversationalSingleLineShape(_ trimmed: String, maxLength: Int) -> Bool {
        guard trimmed.count >= 2,
              trimmed.count <= maxLength,
              !trimmed.contains("\n"),
              !trimmed.contains("\r") else {
            return false
        }
        let words = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard (1...4).contains(words.count) else { return false }
        if trimmed.unicodeScalars.contains(where: { conversationalPunctuation.contains($0) }) {
            return false
        }
        if trimmed.hasSuffix(".") {
            return false
        }
        let lower = trimmed.lowercased()
        if trimmed.contains("!") && !lower.hasPrefix("dooray!") {
            return false
        }
        if koreanConversationalEndings.contains(where: { lower.hasSuffix($0) }) {
            return false
        }
        if dmShortAckWords.contains(lower) {
            return false
        }
        return true
    }

    public static func isStandaloneWebhookBroadcastCandidate(_ rawBody: String) -> Bool {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3,
              hasNonConversationalSingleLineShape(trimmed, maxLength: 40) else {
            return false
        }
        return true
    }

    public static func looksLikeAttachmentOnlyWebhookCandidate(_ rawBody: String) -> Bool {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasNonConversationalSingleLineShape(trimmed, maxLength: 40) else {
            return false
        }
        let words = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        if trimmed.contains("-") || trimmed.contains("_") || trimmed.contains("/") || trimmed.contains("[") || trimmed.contains("]") {
            return true
        }
        let hasAsciiLetter = trimmed.unicodeScalars.contains {
            ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122)
        }
        let hasKoreanHangul = trimmed.unicodeScalars.contains {
            ($0.value >= 0xAC00 && $0.value <= 0xD7AF) || ($0.value >= 0x3131 && $0.value <= 0x318E)
        }
        if hasAsciiLetter && hasKoreanHangul && words.count <= 2 {
            return true
        }
        if trimmed.count >= 5 {
            let scalars = Array(trimmed.unicodeScalars)
            for idx in 1..<scalars.count {
                let prev = scalars[idx - 1].value
                let curr = scalars[idx].value
                if prev >= 97 && prev <= 122 && curr >= 65 && curr <= 90 {
                    return true
                }
            }
        }
        return false
    }

    public static func makeNotification(
        id: UUID = UUID(),
        recId: Int64,
        title: String,
        subtitle: String?,
        body: String,
        deliveredDate: Date,
        isTest: Bool,
        channelId: String? = nil,
        attachment: NotificationAttachment? = nil,
        rule: MentionRule,
        explicitSender: String? = nil,
        inferSenderFromBody: Bool = true,
        thread: ThreadIdentity? = nil,
        channelLogId: String? = nil,
        channelSeq: Int64? = nil,
        originalBody: String? = nil
    ) -> DoorayNotification {
        let trimmedSender = explicitSender?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedSender: String?
        let resolvedCleanBody: String
        if inferSenderFromBody && trimmedSender.isEmpty {
            let parsed = MessageParser.parse(body: body)
            resolvedSender = parsed.sender
            resolvedCleanBody = parsed.cleanBody
        } else {
            resolvedSender = trimmedSender.isEmpty ? nil : trimmedSender
            resolvedCleanBody = MessageParser.cleanBodyPreservingPrefix(body)
        }
        var result = DoorayNotification(
            id: id, recId: recId, title: title, subtitle: subtitle, body: originalBody ?? body,
            sender: resolvedSender, cleanBody: resolvedCleanBody, deliveredDate: deliveredDate,
            isTest: isTest, channelId: channelId, attachment: attachment, thread: thread,
            channelLogId: channelLogId, channelSeq: channelSeq
        )
        result.priority = priority(for: result, rule: rule)
        return result
    }

    package static func attachmentMentionsUser(_ attachment: NotificationAttachment?, rule: MentionRule) -> Bool {
        guard let attachment else { return false }
        let text = [attachment.title ?? "", attachment.text ?? "", attachment.extraSearchableText ?? ""].joined(separator: "\n")
        return containsMentionKeyword(in: text, rule: rule)
    }

    static func priority(for item: DoorayNotification, rule: MentionRule) -> PriorityTier {
        if item.hasDirectMemberMention || containsMentionKeyword(in: item.cleanBody, rule: rule)
            || attachmentMentionsUser(item.attachment, rule: rule) { return .mention }
        if item.isVerifiedDirectMessage { return .dm }
        let base = classifyWithoutMention(
            title: item.title, rawBody: item.cleanBody, parsedSender: item.sender, isThread: item.isThread
        )
        // Reapplying mention rules must not turn a learned standalone broadcast into a DM or group.
        if item.sender == nil, item.mediaKind == nil,
           (item.hasLearnedStandaloneBroadcast || item.priority == .bot || (base == .dm && item.attachment != nil)),
           isStandaloneWebhookBroadcastCandidate(item.cleanBody) { return .bot }
        return base
    }

    public static func shouldEnrich(_ notification: DoorayNotification) -> Bool {
        guard !notification.isTest, !notification.hasUnverifiedTenantOrigin,
              notification.attachment == nil,
              DeepLinkValidator.isStrictAsciiDigits(notification.channelId) else {
            return false
        }
        if notification.mediaKind != nil || notification.priority == .bot
            || isBotLike(
                title: notification.title, parsedSender: notification.sender,
                rawBody: notification.cleanBody, isThread: notification.isThread
            ) {
            return true
        }
        return notification.sender == nil && looksLikeAttachmentOnlyWebhookCandidate(notification.cleanBody)
    }
}

// MARK: - Deep Link Validation

public enum DeepLinkValidator {
    public static func sanitizeDomain(_ raw: String?) -> String? {
        guard var host = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        if host.lowercased().hasPrefix("https://") {
            host = String(host.dropFirst("https://".count))
        } else if host.lowercased().hasPrefix("http://") {
            host = String(host.dropFirst("http://".count))
        }
        while host.hasSuffix("/") {
            host.removeLast()
        }
        guard !host.isEmpty, host.contains("."), !host.contains(".."),
              !host.hasPrefix("."), !host.hasSuffix("."),
              !host.hasPrefix("-"), !host.hasSuffix("-") else {
            return nil
        }
        let validHostScalars = host.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57)   // 0-9
                || (v >= 65 && v <= 90)   // A-Z
                || (v >= 97 && v <= 122)  // a-z
                || v == 46                // .
                || v == 45                // -
        }
        return validHostScalars ? host : nil
    }

    public static func isStrictAsciiDigits(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    public static func buildChannelURL(domain: String?, channelId: String?, memberId: String?) -> URL? {
        guard let sanitizedDomain = sanitizeDomain(domain), !sanitizedDomain.isEmpty,
              isStrictAsciiDigits(channelId), let chId = channelId,
              isStrictAsciiDigits(memberId), let memId = memberId else {
            return nil
        }
        return URL(string: "dooray-messenger-pubo://\(sanitizedDomain)/messenger/channel/\(chId)?memberId=\(memId)")
    }
}

// MARK: - Contextual Snooze Helper

public enum SnoozeSchedule: Equatable, Sendable {
    case after(TimeInterval)
    case at(Date)

    public func wakeDate(relativeTo now: Date) -> Date? {
        switch self {
        case .after(let duration):
            return now.addingTimeInterval(max(60, duration))
        case .at(let wakeAt):
            return wakeAt > now ? wakeAt : nil
        }
    }
}

public enum ContextualSnoozeHelper {
    public static func options(now: Date, calendar: Calendar) -> [(title: String, wakeAt: Date)] {
        var result: [(title: String, wakeAt: Date)] = []
        let startOfToday = calendar.startOfDay(for: now)

        if let today1330 = calendar.date(bySettingHour: 13, minute: 30, second: 0, of: startOfToday),
           let today1400 = calendar.date(bySettingHour: 14, minute: 0, second: 0, of: startOfToday),
           now < today1330 {
            let secs = today1400.timeIntervalSince(now)
            if secs >= 60 {
                result.append(("오늘 오후 2시 (14:00)", today1400))
            }
        }

        if let today1730 = calendar.date(bySettingHour: 17, minute: 30, second: 0, of: startOfToday),
           let today1800 = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: startOfToday),
           now < today1730 {
            let secs = today1800.timeIntervalSince(now)
            if secs >= 60 {
                result.append(("오늘 퇴근 전 (18:00)", today1800))
            }
        }

        let comps = calendar.dateComponents([.weekday, .hour], from: now)
        let weekday = comps.weekday ?? 0
        let hour = comps.hour ?? 0
        let daysUntilMonday: Int? = {
            if weekday == 6 && hour >= 17 { return 3 } // Friday evening
            if weekday == 7 { return 2 }               // Saturday
            if weekday == 1 { return 1 }               // Sunday
            return nil
        }()

        if let days = daysUntilMonday,
           let nextMonday = calendar.date(byAdding: .day, value: days, to: startOfToday),
           let monday0900 = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: nextMonday) {
            let secs = monday0900.timeIntervalSince(now)
            if secs >= 60 {
                let label = formatWakeTime(monday0900, relativeTo: now, calendar: calendar)
                result.append(("월요일 오전 9시 (\(label))", monday0900))
            }
        } else if let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday),
                  let tomorrow0900 = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) {
            let secs = tomorrow0900.timeIntervalSince(now)
            if secs >= 60 {
                result.append(("내일 오전 9시 (내일 09:00)", tomorrow0900))
            }
        }

        return result
    }

    public static func formatWakeTime(_ wakeAt: Date, relativeTo now: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: wakeAt)
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let hm = String(format: "%02d:%02d", hour, minute)

        if calendar.isDate(wakeAt, inSameDayAs: now) {
            return hm
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
           calendar.isDate(wakeAt, inSameDayAs: tomorrow) {
            return "내일 \(hm)"
        }
        return String(format: "%d/%d %@", month, day, hm)
    }
}

// MARK: - Channel & Thread Title Matching

public enum ChannelTitleMatcher {
    public static func normalize(_ title: String) -> String {
        var result = ""
        result.reserveCapacity(title.count)
        var inWhitespace = true
        for scalar in title.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !inWhitespace {
                    result.append(" ")
                    inWhitespace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                inWhitespace = false
            }
        }
        if result.last == " " {
            result.removeLast()
        }
        return result
    }

    /// Matching-only form of a title (never for display or prompts): `normalize` plus every run of `$`
    /// collapsed to one, because Dooray's `노티 ::` log line records an OS banner title `a$$b` as `a$b`.
    public static func comparisonKey(_ title: String) -> String {
        let norm = normalize(title)
        guard norm.contains("$$") else { return norm }
        var result = ""
        result.reserveCapacity(norm.utf8.count)
        var previousWasDollar = false
        for scalar in norm.unicodeScalars {
            let isDollar = scalar == "$"
            if !(isDollar && previousWasDollar) {
                result.unicodeScalars.append(scalar)
            }
            previousWasDollar = isDollar
        }
        return result
    }

    public static func strippingMultiTenantPrefix(_ title: String) -> String {
        stripTenantInfo(from: title).stripped
    }

    public static func stripTenantInfo(from title: String) -> (stripped: String, hadPrefix: Bool) {
        guard title.hasPrefix("["),
              let closeBracket = title.range(of: "] ") else {
            return (title, false)
        }
        let tag = title[title.index(after: title.startIndex)..<closeBracket.lowerBound]
        guard !tag.isEmpty, tag.count <= 24 else { return (title, false) }
        let isTenantTag = tag.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 65 && v <= 90)    // A-Z
                || (v >= 48 && v <= 57)   // 0-9
                || v == 45                // -
                || v == 95                // _
        }
        guard isTenantTag else { return (title, false) }
        return (String(title[closeBracket.upperBound...]), true)
    }

    /// The topic is whitespace-collapsed to one line (a thread title may carry the whole multi-line root
    /// message); the parent stays as written because it is also used to match stored room titles.
    public static func splitThreadTitle(_ title: String) -> (parentRoom: String, threadTopic: String)? {
        guard let pipeRange = title.range(of: " | ") else { return nil }
        let parent = String(title[..<pipeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !parent.isEmpty else { return nil }
        let topic = collapseWhitespace(String(title[pipeRange.upperBound...]))
        return (parentRoom: parent, threadTopic: topic.isEmpty ? "글타래" : topic)
    }

    /// Every reading of the parent in an unverified thread title, longest first: a room name can contain the separator.
    package static func possibleParentTitles(fromThreadTitle title: String) -> [String] {
        var parents: [String] = []
        var end = title.endIndex
        while let separator = title.range(of: " | ", options: .backwards, range: title.startIndex..<end) {
            let parent = title[..<separator.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !parent.isEmpty { parents.append(parent) }
            end = separator.lowerBound
        }
        return parents
    }

    public static func parentRoomTitle(fromThreadTitle title: String) -> String? {
        splitThreadTitle(title)?.parentRoom
    }

    /// Single-line form for labels, never a storage or lookup key. In privacy mode, mask an
    /// unconfirmed title conservatively without treating the separator as proof of a thread.
    public static func displayTitle(
        _ title: String, hidingThreadTopic: Bool = false, thread: ThreadIdentity? = nil
    ) -> String {
        if hidingThreadTopic, let parent = thread?.parentRoom ?? parentRoomTitle(fromThreadTitle: title) {
            return collapseWhitespace(parent)
        }
        return collapseWhitespace(title)
    }

    public static func matchesRoomOrParent(
        candidateTitle: String, targetTitle: String, thread: ThreadIdentity? = nil
    ) -> Bool {
        guard let thread else { return titlesMatch(candidateTitle, targetTitle) }
        return completeTitlesMatch(candidateTitle, targetTitle)
            || titlesMatch(thread.parentRoom, targetTitle)
            || matchesThreadTitleVariant(candidateTitle: candidateTitle, targetTitle: targetTitle, thread: thread)
    }

    /// Match a stored rule for the conversation itself, not one inherited from its parent.
    static func matchesTitleSettingKey(_ key: String, title: String, thread: ThreadIdentity?) -> Bool {
        guard let thread else { return titlesMatch(title, key) }
        if completeTitlesMatch(title, key) { return true }
        return matchesThreadTitleVariant(candidateTitle: title, targetTitle: key, thread: thread)
    }

    /// Compare title variants only when the caller knows they describe threads. For titles backed
    /// by an identity, `matchesThreadTitleVariant` also handles separators inside the verified parent name.
    public static func threadTitlesMatch(_ lhs: String, _ rhs: String) -> Bool {
        if completeTitlesMatch(lhs, rhs) { return true }
        guard let threadA = splitThreadTitle(lhs),
              let threadB = splitThreadTitle(rhs),
              completeTitlesMatch(threadA.parentRoom, threadB.parentRoom) else { return false }
        return threadTopicsMatch(threadA.threadTopic, in: lhs, threadB.threadTopic, in: rhs)
    }

    static func matchesThreadTitleVariant(candidateTitle: String, targetTitle: String, thread: ThreadIdentity) -> Bool {
        guard let targetTopic = threadTopic(in: targetTitle, parent: thread.parentRoom) else { return false }
        let sourceTopic = threadTopic(in: candidateTitle, parent: thread.parentRoom)
        return threadTopicsMatch(
            sourceTopic ?? thread.topic, in: sourceTopic == nil ? "" : candidateTitle, targetTopic, in: targetTitle
        )
    }

    private static func threadTopic(in title: String, parent: String) -> String? {
        var start = title.startIndex
        while let separator = title.range(of: " | ", range: start..<title.endIndex) {
            if completeTitlesMatch(String(title[..<separator.lowerBound]), parent) {
                let topic = collapseWhitespace(String(title[separator.upperBound...]))
                return topic.isEmpty ? "글타래" : topic
            }
            start = separator.upperBound
        }
        return nil
    }

    private static func threadTopicsMatch(_ lhs: String, in lhsTitle: String, _ rhs: String, in rhsTitle: String) -> Bool {
        let feedA = feedSnippetPrefix(lhs)
        let feedB = feedSnippetPrefix(rhs)
        let topicA = comparisonKey(feedA ?? lhs)
        let topicB = comparisonKey(feedB ?? rhs)
        if topicA == topicB { return true }
        let aIsShorter = topicA.count <= topicB.count
        let (shortTopic, longTopic) = aIsShorter ? (topicA, topicB) : (topicB, topicA)
        let shortRawTitle = aIsShorter ? lhsTitle : rhsTitle
        // A complete topic that prefixes a sibling is distinct; require evidence of truncation.
        let isFeedSnippet = (aIsShorter ? feedA : feedB) != nil
        let isOSCut = shortTopic.count >= minOSTruncatedTopicLength && isOSTruncatedTitle(shortRawTitle)
        return !shortTopic.isEmpty && (isFeedSnippet || isOSCut) && longTopic.hasPrefix(shortTopic)
    }

    static func completeTitlesMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let normA = comparisonKey(lhs)
        guard !normA.isEmpty else { return false }
        return isExactNormalizedMatch(normA: normA, infoA: stripTenantInfo(from: normA), rhs: rhs)
    }

    /// Topic snippet length of thread titles built from the thread feed.
    public static let threadFeedTopicSnippetLength = 60
    /// Appended to a cut feed snippet so a complete topic of the same length is never mistaken for a cut one.
    public static let threadFeedTruncationMarker = "…"

    private static func feedSnippetPrefix(_ topic: String) -> String? {
        guard topic.hasSuffix(threadFeedTruncationMarker) else { return nil }
        let prefix = topic.dropLast(threadFeedTruncationMarker.count).trimmingCharacters(in: .whitespaces)
        // The feed collapses whitespace before cutting and may trim one space from the end of the cut.
        guard (threadFeedTopicSnippetLength - 1...threadFeedTopicSnippetLength).contains(prefix.count) else { return nil }
        return prefix
    }

    public static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    private static let osTruncatedTitleUTF16Length = 128
    private static let minOSTruncatedTopicLength = 10

    /// A title at the OS truncation boundary may be either complete or cut.
    public static func isOSTruncatedTitle(_ title: String) -> Bool {
        title.utf16.count == osTruncatedTitleUTF16Length
            || stripTenantInfo(from: title).stripped.utf16.count == osTruncatedTitleUTF16Length
    }

    public static func titlesMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let normA = comparisonKey(lhs)
        guard !normA.isEmpty else { return false }
        let normB = comparisonKey(rhs)
        guard !normB.isEmpty else { return false }
        let infoA = stripTenantInfo(from: normA)
        let infoB = stripTenantInfo(from: normB)
        if isExactNormalizedMatch(normA: normA, infoA: infoA, normB: normB, infoB: infoB) {
            return true
        }
        return isTruncatedPrefixMatch(rawA: lhs, normA: normA, infoA: infoA, rawB: rhs, normB: normB, infoB: infoB)
    }

    enum CachedTitleMapping: Equatable {
        case unique(String), ambiguous

        var id: String? {
            if case .unique(let id) = self { return id }
            return nil
        }
    }

    static func cachedTitleMapping(
        forTitle title: String, in ids: [String: String], ambiguousTitles: Set<String>
    ) -> CachedTitleMapping? {
        guard !ids.isEmpty || !ambiguousTitles.isEmpty else { return nil }
        let norm = comparisonKey(title)
        guard !norm.isEmpty else { return nil }
        let info = stripTenantInfo(from: norm)
        let boundary = isOSTruncatedTitle(title)
        let visibleLength = info.stripped.utf16.count
        var qualified: CachedTitleMapping?
        var normalized: CachedTitleMapping?
        var prefix: CachedTitleMapping?
        var longerPrefix: CachedTitleMapping?

        func combine(_ candidate: CachedTitleMapping, into current: inout CachedTitleMapping?) {
            current = current == nil || current == candidate ? candidate : .ambiguous
        }

        func collect(_ key: String, _ candidate: CachedTitleMapping) {
            let keyNorm = comparisonKey(key)
            guard !keyNorm.isEmpty else { return }
            let keyInfo = stripTenantInfo(from: keyNorm)
            if info.hadPrefix && norm == keyNorm {
                combine(candidate, into: &qualified)
            } else if isExactNormalizedMatch(normA: norm, infoA: info, normB: keyNorm, infoB: keyInfo) {
                combine(candidate, into: &normalized)
            } else if isTruncatedPrefixMatch(rawA: title, normA: norm, infoA: info, rawB: key, normB: keyNorm, infoB: keyInfo) {
                combine(candidate, into: &prefix)
                if boundary && keyInfo.stripped.utf16.count > visibleLength {
                    combine(candidate, into: &longerPrefix)
                }
            }
        }

        for (key, id) in ids { collect(key, .unique(id)) }
        for key in ambiguousTitles { collect(key, .ambiguous) }
        // Match the seeded watcher's precedence: only a qualified exact title
        // can outrank an unqualified alias, and an OS-cut title may still be incomplete.
        if let exact = qualified ?? normalized {
            return longerPrefix != nil && longerPrefix != exact ? .ambiguous : exact
        }
        return prefix
    }

    public static func lookupChannelId(
        forTitle title: String,
        in titleToChannelId: [String: String],
        lastSeenAt: [String: Date] = [:]
    ) -> String? {
        if let exact = titleToChannelId[title] {
            return exact
        }
        let normTitle = comparisonKey(title)
        guard !normTitle.isEmpty else { return nil }
        let titleInfo = stripTenantInfo(from: normTitle)
        let titleUTF16Count = title.utf16.count

        let normMatches = titleToChannelId.keys.filter { key in
            isExactNormalizedMatch(normA: normTitle, infoA: titleInfo, rhs: key)
        }
        if let best = bestKey(from: normMatches, lastSeenAt: lastSeenAt) {
            return titleToChannelId[best]
        }
        let prefixMatches = titleToChannelId.keys.filter { key in
            guard max(titleUTF16Count, key.utf16.count) >= osTruncatedTitleUTF16Length else { return false }
            let normB = comparisonKey(key)
            guard !normB.isEmpty else { return false }
            return isTruncatedPrefixMatch(
                rawA: title,
                normA: normTitle,
                infoA: titleInfo,
                rawB: key,
                normB: normB,
                infoB: stripTenantInfo(from: normB)
            )
        }
        if let best = bestKey(from: prefixMatches, lastSeenAt: lastSeenAt) {
            return titleToChannelId[best]
        }
        return nil
    }

    private static func isExactNormalizedMatch(
        normA: String,
        infoA: (stripped: String, hadPrefix: Bool),
        rhs: String
    ) -> Bool {
        let normB = comparisonKey(rhs)
        guard !normB.isEmpty else { return false }
        return isExactNormalizedMatch(
            normA: normA,
            infoA: infoA,
            normB: normB,
            infoB: stripTenantInfo(from: normB)
        )
    }

    private static func isExactNormalizedMatch(
        normA: String,
        infoA: (stripped: String, hadPrefix: Bool),
        normB: String,
        infoB: (stripped: String, hadPrefix: Bool)
    ) -> Bool {
        if normA == normB { return true }
        // Prevent cross-tenant collisions when both sides carry distinct [TENANT] prefixes.
        guard !(infoA.hadPrefix && infoB.hadPrefix) else { return false }
        return !infoA.stripped.isEmpty && infoA.stripped == infoB.stripped
    }

    private static func isTruncatedPrefixMatch(
        rawA: String,
        normA: String,
        infoA: (stripped: String, hadPrefix: Bool),
        rawB: String,
        normB: String,
        infoB: (stripped: String, hadPrefix: Bool)
    ) -> Bool {
        guard max(rawA.utf16.count, rawB.utf16.count) >= osTruncatedTitleUTF16Length else { return false }
        if isPairTruncatedPrefix(rawA: rawA, normA: normA, rawB: rawB, normB: normB) {
            return true
        }
        guard !(infoA.hadPrefix && infoB.hadPrefix), infoA.hadPrefix || infoB.hadPrefix else { return false }
        return isPairTruncatedPrefix(rawA: rawA, normA: infoA.stripped, rawB: rawB, normB: infoB.stripped)
    }

    private static func isPairTruncatedPrefix(rawA: String, normA: String, rawB: String, normB: String) -> Bool {
        guard !normA.isEmpty, !normB.isEmpty else { return false }
        // Never match a parent room name against a thread title ("room | body").
        guard normA.contains(" | ") == normB.contains(" | ") else { return false }
        let (shortRaw, shortNorm, longNorm) = normA.utf16.count <= normB.utf16.count
            ? (rawA, normA, normB)
            : (rawB, normB, normA)
        // A long title alone is not evidence that its shorter prefix was cut.
        return isOSTruncatedTitle(shortRaw) && longNorm.hasPrefix(shortNorm)
    }

    private static func bestKey(from candidates: [String], lastSeenAt: [String: Date]) -> String? {
        candidates.max { a, b in
            let dateA = lastSeenAt[a] ?? Date.distantPast
            let dateB = lastSeenAt[b] ?? Date.distantPast
            if dateA != dateB { return dateA < dateB }
            if a.utf16.count != b.utf16.count { return a.utf16.count < b.utf16.count }
            return a < b
        }
    }
}
