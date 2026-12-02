import AppKit
import Foundation

// MARK: - Models, Parsing & Classification

enum NotificationPriority: Int, Comparable {
    case mention = 0
    case dm = 1
    case group = 2
    case bot = 3

    static func < (lhs: NotificationPriority, rhs: NotificationPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var isHighPriority: Bool {
        self == .mention || self == .dm
    }

    var badgeText: String? {
        switch self {
        case .mention: return "@멘션"
        case .dm: return "DM"
        case .group: return nil
        case .bot: return "BOT"
        }
    }

    var logLabel: String {
        switch self {
        case .mention: return "mention"
        case .dm: return "dm"
        case .group: return "group"
        case .bot: return "bot"
        }
    }
}

enum DoorayTextNormalizer {
    private static let mentionLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[(@[^\]]+)\]\(dooray://[^)]+\)"#,
        options: []
    )

    static func normalizeMentions(_ raw: String) -> String {
        guard let regex = mentionLinkRegex else { return raw }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return regex.stringByReplacingMatches(in: raw, options: [], range: range, withTemplate: "$1")
    }
}

enum MessageParser {
    static func parse(body: String) -> (sender: String?, cleanBody: String) {
        let normalizedBody = DoorayTextNormalizer.normalizeMentions(body)
        let rawLines = normalizedBody
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        var sender: String?
        var bodyLines: [String] = []

        for (index, rawLine) in rawLines.enumerated() {
            var line = rawLine
            if index == 0, let extracted = extractSenderPrefix(from: line) {
                sender = extracted.sender
                line = extracted.remainder
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Strip markdown code fence lines such as ``` or ```json
            if trimmed.hasPrefix("```") {
                continue
            }
            if trimmed.isEmpty {
                if let last = bodyLines.last, !last.isEmpty {
                    bodyLines.append("")
                }
            } else {
                bodyLines.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        while bodyLines.first?.isEmpty == true { bodyLines.removeFirst() }
        while bodyLines.last?.isEmpty == true { bodyLines.removeLast() }

        let cleaned = bodyLines.joined(separator: "\n")
        if let sender {
            return (sender, cleaned)
        }
        return (nil, cleaned.isEmpty ? normalizedBody.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned)
    }

    private static let nonSenderPrefixes: Set<String> = [
        "re", "fwd", "fw", "todo", "note", "info", "warn", "warning", "error", "http", "https", "url",
        "참고", "결론", "요약", "질문", "알림", "공지", "안내", "확인", "요청", "공유", "이슈", "주의",
    ]

    private static let disallowedSenderChars = CharacterSet(charactersIn: "?!/,;\"'\t[]")
    private static let disallowedDoorayBotSenderChars = CharacterSet(charactersIn: "?/,;\"'\t[]")

    private static func extractSenderPrefix(from firstLine: String) -> (sender: String, remainder: String)? {
        guard let colonRange = firstLine.range(of: ": ") else { return nil }
        let candidate = String(firstLine[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard !candidate.isEmpty, candidate.count <= 30 else { return nil }
        if let firstScalar = candidate.unicodeScalars.first {
            let leadingDisallowed = CharacterSet.decimalDigits.union(CharacterSet(charactersIn: "-•@#*[>"))
            if leadingDisallowed.contains(firstScalar) {
                return nil
            }
        }
        let lower = candidate.lowercased()
        let disallowedSet = lower.hasPrefix("dooray!") ? disallowedDoorayBotSenderChars : disallowedSenderChars
        if candidate.unicodeScalars.contains(where: { disallowedSet.contains($0) }) {
            return nil
        }
        if lower.contains("http") || candidate.contains("//") || nonSenderPrefixes.contains(lower) {
            return nil
        }
        // Avoid clock timestamps like "14:00: ..."
        let digitsAndColons = CharacterSet(charactersIn: "0123456789:")
        if candidate.unicodeScalars.allSatisfy({ digitsAndColons.contains($0) }) {
            return nil
        }
        let remainder = String(firstLine[colonRange.upperBound...])
        return (candidate, remainder)
    }
}

enum MentionHighlighter {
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

    static func matchRanges(in text: String) -> [NSRange] {
        guard !text.isEmpty else { return [] }
        var ranges: [NSRange] = []

        for kw in Preferences.shared.mentionKeywords {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: trimmed, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                ranges.append(NSRange(found, in: text))
                searchStart = found.upperBound
            }
        }

        if Preferences.shared.includeChannelMention {
            for token in ["@channel", "@all"] {
                var searchStart = text.startIndex
                while searchStart < text.endIndex,
                      let found = text.range(of: token, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                    if isTokenBoundary(text, range: found) {
                        ranges.append(NSRange(found, in: text))
                    }
                    searchStart = found.upperBound
                }
            }
        }

        return ranges
    }

    static func attributedString(
        text: String,
        baseFont: NSFont,
        baseColor: NSColor,
        highlightColor: NSColor = (NSColor.systemOrange.blended(withFraction: 0.25, of: .white) ?? NSColor.systemOrange),
        highlightBackground: NSColor? = NSColor.systemOrange.withAlphaComponent(0.24)
    ) -> NSAttributedString {
        let attr = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: baseColor,
            ]
        )
        let ranges = matchRanges(in: text)
        if !ranges.isEmpty {
            let boldFont = NSFont.systemFont(ofSize: baseFont.pointSize, weight: .bold)
            var hlAttrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: highlightColor,
                .font: boldFont,
            ]
            if let highlightBackground {
                hlAttrs[.backgroundColor] = highlightBackground
            }
            for nsRange in ranges where nsRange.location + nsRange.length <= attr.length {
                attr.addAttributes(hlAttrs, range: nsRange)
            }
        }
        return attr
    }
}

enum NotificationClassifier {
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
    ]

    static func containsMentionKeyword(in text: String) -> Bool {
        !MentionHighlighter.matchRanges(in: text).isEmpty
    }

    static func isBotLike(title: String, parsedSender: String?) -> Bool {
        if pureBotTitles.contains(title) {
            return true
        }
        if let sender = parsedSender {
            let lowerSender = sender.lowercased()
            if botSenderKeywords.contains(where: { lowerSender == $0 || lowerSender.contains($0) }) {
                return true
            }
            if lowerSender.contains("bot") || lowerSender.contains("alarm") || lowerSender.contains("alert") || lowerSender.contains("notify") || lowerSender.contains("hook") {
                return true
            }
            return false
        }
        let lowerTitle = title.lowercased()
        return lowerTitle.contains("alert") || lowerTitle.contains("alarm") || lowerTitle.contains("watchdog") || lowerTitle.contains("monitoring") || lowerTitle.hasSuffix(" bot")
    }

    static func classify(title: String, rawBody: String, parsedSender: String?) -> NotificationPriority {
        // 1. Direct mention check (highest priority, even inside Dooray! News)
        if containsMentionKeyword(in: rawBody) {
            return .mention
        }

        // 2. Pure bot feeds or bot senders
        if isBotLike(title: title, parsedSender: parsedSender) {
            return .bot
        }

        // 3. Human messages: sender prefix -> group room, no prefix -> 1:1 DM
        return parsedSender != nil ? .group : .dm
    }
}

struct NotificationAttachment: Equatable {
    let title: String?
    let text: String?
    let titleLink: String?
    let colorHex: String?
    let extraCount: Int

    init(title: String?, text: String?, titleLink: String?, colorHex: String?, extraCount: Int = 0) {
        self.title = title
        self.text = text
        self.titleLink = titleLink
        self.colorHex = colorHex
        self.extraCount = extraCount
    }

    var hasContent: Bool {
        !(title ?? "").isEmpty || !(text ?? "").isEmpty
    }
}

extension NSColor {
    static func fromDoorayColor(_ raw: String?) -> NSColor {
        let fallback = NSColor(calibratedRed: 0.416, green: 0.490, blue: 0.816, alpha: 1.0) // #6a7dd0
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return fallback
        }
        switch trimmed.lowercased() {
        case "red", "danger": return .systemRed
        case "orange", "warning": return .systemOrange
        case "yellow": return .systemYellow
        case "green", "good": return .systemGreen
        case "blue", "info": return .systemBlue
        case "purple": return .systemPurple
        case "gray", "grey": return .systemGray
        default: break
        }
        let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard hex.count == 6, let value = UInt64(hex, radix: 16) else {
            return fallback
        }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(calibratedRed: r, green: g, blue: b, alpha: 1.0)
    }
}

struct DoorayNotification {
    let id: UUID
    let recId: Int64
    let title: String
    let subtitle: String?
    let body: String
    let sender: String?
    let cleanBody: String
    var priority: NotificationPriority
    let deliveredDate: Date
    let isTest: Bool
    var channelId: String?
    var attachment: NotificationAttachment?

    init(
        id: UUID = UUID(),
        recId: Int64,
        title: String,
        subtitle: String?,
        body: String,
        deliveredDate: Date,
        isTest: Bool,
        channelId: String? = nil,
        attachment: NotificationAttachment? = nil
    ) {
        self.id = id
        self.recId = recId
        self.title = title
        self.subtitle = subtitle
        self.body = body
        let parsed = MessageParser.parse(body: body)
        self.sender = parsed.sender
        self.cleanBody = parsed.cleanBody
        var resolvedPriority = NotificationClassifier.classify(title: title, rawBody: parsed.cleanBody, parsedSender: parsed.sender)
        if let attachment, resolvedPriority != .mention {
            let combined = [attachment.title ?? "", attachment.text ?? ""].joined(separator: "\n")
            if NotificationClassifier.containsMentionKeyword(in: combined) {
                resolvedPriority = .mention
            }
        }
        self.priority = resolvedPriority
        self.deliveredDate = deliveredDate
        self.isTest = isTest
        self.channelId = channelId
        self.attachment = attachment
    }
}

struct ChannelCardGroup {
    let id: UUID
    var channelId: String?
    var title: String
    var messages: [DoorayNotification]
    var isPinned: Bool

    var latestDate: Date { messages.first?.deliveredDate ?? Date() }
    var highestPriority: NotificationPriority {
        messages.map(\.priority).min() ?? .group
    }
    var containsOnlyTest: Bool {
        messages.allSatisfy(\.isTest)
    }

    init(id: UUID = UUID(), channelId: String?, title: String, messages: [DoorayNotification], isPinned: Bool = false) {
        self.id = id
        self.channelId = channelId
        self.title = title
        self.messages = messages
        self.isPinned = isPinned
    }
}

enum WatcherStatus: Equatable {
    case initializing
    case watching(appId: Int64, lastRecId: Int64)
    case appNotFound
    case permissionDenied(rc: Int32)
    case error(String)

    var isPermissionDenied: Bool {
        if case .permissionDenied = self { return true }
        return false
    }

    var isHealthy: Bool {
        if case .watching = self { return true }
        return false
    }

    var menuDescription: String {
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

// MARK: - Screen Resolver

final class ScreenResolver {
    static func displayId(for screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func defaultDisplayName() -> String {
        NSScreen.screens.dropFirst().first?.localizedName
            ?? NSScreen.screens.first?.localizedName
            ?? "Built-in Retina Display"
    }

    static func resolveTargetScreen(
        named targetName: String,
        preferredDisplayId: UInt32? = Preferences.shared.effectiveTargetDisplayId
    ) -> NSScreen? {
        let screens = NSScreen.screens
        if let preferredDisplayId,
           let idMatch = screens.first(where: { displayId(for: $0) == preferredDisplayId && $0.localizedName == targetName }) {
            return idMatch
        }
        if let exact = screens.first(where: { $0.localizedName == targetName }) {
            return exact
        }
        if let partial = screens.first(where: { $0.localizedName.localizedCaseInsensitiveContains(targetName) }) {
            return partial
        }
        return nil
    }
}


extension NotificationAttachment {
    var validLinkURL: URL? {
        guard let raw = titleLink,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }
}
