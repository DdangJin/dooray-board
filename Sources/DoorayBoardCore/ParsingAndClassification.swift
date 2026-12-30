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
    case message([String: Any], forward: Forward?)
    case unsupported(MessageAnomaly)

    /// Where a forwarded message came from. Its text alone would read as the words of whoever forwarded it.
    package struct Forward {
        package let roomTitle: String?
        /// The forwarded row, which names its author the way any row does.
        package let row: [String: Any]
    }

    package static func resolve(_ row: [String: Any]) -> Self {
        guard let value = row["type"] else { return .message(row, forward: nil) }
        let text = row["text"] as? String ?? ""
        let hasPayload = text.first(where: { !$0.isWhitespace }) == "{"
        switch integer(value) {
        case -1, 1:
            return .event
        case 0, 2, 4, sticker, 6:
            return .message(row, forward: nil)
        case 10 where hasPayload:
            guard let reply = object(text) else { return .unsupported(.malformedEnvelope) }
            guard let type = integer(reply["type"]), [0, 2, 4, sticker].contains(type),
                  let content = reply["text"] as? String else { return .unsupported(.unsupportedEnvelope) }
            // An uploaded file stays on the outer row.
            return .message(row.merging(["type": type, "text": content]) { $1 }, forward: nil)
        case forward where hasPayload:
            guard let payload = object(text) else { return .unsupported(.malformedEnvelope) }
            guard let original = payload["log"] as? [String: Any] else { return .unsupported(.unsupportedEnvelope) }
            let resolved = resolve(original)
            guard case .message(let content, _) = resolved else { return resolved }
            return .message(content, forward: Forward(roomTitle: payload["channelTitle"] as? String, row: original))
        default:
            return hasPayload ? .unsupported(.unsupportedLogType) : .message(row, forward: nil)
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
    public static func cleanBodyPreservingPrefix(_ body: String) -> String {
        guard !body.isEmpty else { return body }
        // LF (including CRLF), code fences and mention links are the only structural cases.
        let plain = body.utf8.withContiguousStorageIfAvailable { bytes in
            guard let base = bytes.baseAddress else { return false }
            return memchr(base, 0x0A, bytes.count) == nil
                && memchr(base, 0x60, bytes.count) == nil  // `
                && memchr(base, 0x5D, bytes.count) == nil  // ]
        }
        if plain == true { return body.trimmingCharacters(in: .whitespacesAndNewlines) }
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return cleanLines(lines, keepFences: false, normalizeProse: DoorayTextNormalizer.normalizeMentions)
    }

    /// Server log entries keep delimiters until they are turned into notifications. This keeps
    /// literal code from being normalized as prose when the display body is generated.
    package static func prepareServerLogText(_ body: String, normalizeMentions: (String) -> String) -> String {
        let rawLines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        return cleanLines(rawLines, keepFences: true) {
            normalizeMentions($0).replacingOccurrences(of: "\t", with: " ")
        }
    }

    private static func cleanLines(
        _ rawLines: [String], keepFences: Bool, normalizeProse: (String) -> String
    ) -> String {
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

        for line in rawLines {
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
        return bodyLines.joined(separator: "\n")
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
        guard !text.isEmpty, !rule.keywords.isEmpty || rule.includeChannelMention else { return false }
        // Only ASCII has one UTF-8 byte per UTF-16 unit. Folding it preserves every token boundary.
        let ascii = text.utf8.count == text.utf16.count
        var folded: String?
        func contains(_ token: String) -> Bool {
            let boundary = needsWordBoundary(for: token)
            if ascii, token.utf8.count == token.utf16.count {
                let haystack = folded ?? text.lowercased()
                folded = haystack
                return firstMatch(of: token.lowercased(), in: haystack, from: haystack.startIndex,
                                  needsBoundary: boundary, options: .literal) != nil
            }
            return firstMatch(of: token, in: text, from: text.startIndex, needsBoundary: boundary) != nil
        }
        for kw in rule.keywords {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && contains(trimmed) { return true }
        }
        return rule.includeChannelMention && channelTokens.contains(where: contains)
    }

    private static func firstMatch(
        of token: String, in text: String, from start: String.Index, needsBoundary: Bool,
        options: String.CompareOptions = .caseInsensitive
    ) -> Range<String.Index>? {
        var searchStart = start
        while searchStart < text.endIndex,
              let found = text.range(of: token, options: options, range: searchStart..<text.endIndex) {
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
    public static func containsMentionKeyword(in text: String, rule: MentionRule) -> Bool {
        MentionHighlighter.containsMatch(in: text, rule: rule)
    }

    public static func makeNotification(
        id: UUID = UUID(),
        title: String,
        subtitle: String?,
        body: String,
        deliveredDate: Date,
        isTest: Bool,
        channelId: String? = nil,
        attachment: NotificationAttachment? = nil,
        rule: MentionRule,
        explicitSender: String? = nil,
        thread: ThreadIdentity? = nil,
        channelSeq: Int64? = nil,
        originalBody: String? = nil,
        messageKind: MessageKind = .group,
        mediaKind: MediaKind? = nil,
        botSenderID: String? = nil
    ) -> DoorayNotification {
        let trimmedSender = explicitSender?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var result = DoorayNotification(
            id: id, title: title, subtitle: subtitle, body: originalBody ?? body,
            sender: trimmedSender.isEmpty ? nil : trimmedSender, cleanBody: MessageParser.cleanBodyPreservingPrefix(body),
            deliveredDate: deliveredDate, isTest: isTest, channelId: channelId, attachment: attachment, thread: thread,
            channelSeq: channelSeq, messageKind: messageKind, mediaKind: mediaKind, botSenderID: botSenderID
        )
        result.priority = priority(for: result, rule: rule)
        return result
    }

    package static func attachmentMentionsUser(_ attachment: NotificationAttachment?, rule: MentionRule) -> Bool {
        guard let attachment else { return false }
        let text = [attachment.title ?? "", attachment.text ?? "", attachment.extraSearchableText ?? ""].joined(separator: "\n")
        return containsMentionKeyword(in: text, rule: rule)
    }

    package static func priority(for item: DoorayNotification, rule: MentionRule) -> PriorityTier {
        // The original content is discarded; a placeholder is never evidence of a mention.
        if item.contentVisibility != .everything { return item.hasDirectMemberMention ? .mention : item.priority }
        if item.hasDirectMemberMention { return .mention }
        let base = item.isThread && item.messageKind == .dm ? PriorityTier.group : item.messageKind.priority
        guard !rule.keywords.isEmpty || rule.includeChannelMention else { return base }
        return containsMentionKeyword(in: item.cleanBody, rule: rule)
            || attachmentMentionsUser(item.attachment, rule: rule) ? .mention : base
    }

    /// Whether the message shows a picture that still has to be downloaded.
    public static func shouldEnrich(_ notification: DoorayNotification) -> Bool {
        !notification.isTest && notification.attachment == nil && notification.mediaKind != nil
            && (notification.channelSeq ?? 0) > 0 && DeepLinkValidator.isStrictAsciiDigits(notification.channelId)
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

// MARK: - Channel & Thread Title Formatting

public enum ChannelTitleFormatter {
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

    /// A separator in an ordinary room name is literal, even when masking content.
    public static func displayTitle(
        _ title: String, hidingThreadTopic: Bool = false, thread: ThreadIdentity? = nil
    ) -> String {
        if hidingThreadTopic, let parent = thread?.parentRoom {
            return collapseWhitespace(parent)
        }
        return collapseWhitespace(title)
    }

    /// Topic snippet length of thread titles built from the thread feed.
    public static let threadFeedTopicSnippetLength = 60
    public static let threadFeedTruncationMarker = "…"

    public static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }
}
