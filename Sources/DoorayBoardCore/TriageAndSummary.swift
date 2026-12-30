import Foundation

// MARK: - Trackpad Swipe Triage Policy

public enum SwipeTriageAction: Equatable, Sendable {
    case none
    case dismiss
    case snooze(TimeInterval)
}

public enum SwipeTriagePolicy {
    public static let activationThreshold: Double = 72.0
    public static let defaultSnoozeDuration: TimeInterval = 30 * 60
    public static let horizontalDominanceRatio: Double = 1.4

    public static func evaluate(
        accumulatedDeltaX: Double,
        accumulatedDeltaY: Double,
        allowSnooze: Bool
    ) -> SwipeTriageAction {
        let absX = abs(accumulatedDeltaX)
        let absY = abs(accumulatedDeltaY)
        guard absX >= activationThreshold, absX > absY * horizontalDominanceRatio else {
            return .none
        }
        if accumulatedDeltaX >= activationThreshold {
            return .dismiss
        }
        if accumulatedDeltaX <= -activationThreshold, allowSnooze {
            return .snooze(defaultSnoozeDuration)
        }
        return .none
    }

    public static func clampedVisualOffset(for deltaX: Double, maxOffset: Double = 24.0) -> Double {
        let limit = max(0, maxOffset)
        return min(limit, max(-limit, deltaX * 0.35))
    }
}

// MARK: - On-Device Card Summarization Availability & Policy

public enum SummarizerAvailability: Equatable, Sendable {
    case available
    case unsupportedOS
    case appleIntelligenceNotEnabled
    case deviceNotEligible
    case modelNotReady
    case unavailable(String)

    public var isAvailable: Bool {
        self == .available
    }

    public var userDescription: String {
        switch self {
        case .available:
            return "Apple Intelligence 온디바이스 요약을 사용할 수 있습니다."
        case .unsupportedOS:
            return "macOS 26 이상에서 Apple Intelligence 온디바이스 요약을 사용할 수 있습니다."
        case .appleIntelligenceNotEnabled:
            return "시스템 설정에서 Apple Intelligence를 켜면 자동 요약을 사용할 수 있습니다."
        case .deviceNotEligible:
            return "현재 기기는 Apple Intelligence 온디바이스 요약을 지원하지 않습니다."
        case .modelNotReady:
            return "Apple Intelligence 온디바이스 모델을 준비 중입니다."
        case .unavailable(let reason):
            return reason
        }
    }
}

public struct CardSummaryResult: Equatable, Sendable {
    public let text: String
    public let actionTag: String?

    public init(text: String, actionTag: String? = nil) {
        self.text = text
        self.actionTag = actionTag
    }
}

public enum CardSummaryOutcome: Equatable, Sendable {
    case success(CardSummaryResult)
    case transientSkip
    case failed
    case timedOut
}

public enum CardSummaryPolicy {
    public static let minMessageCount = 3
    public static let minMultiMessageCombinedLength = 60
    public static let minCombinedLength = 120
    public static let maxSummaryLength = 110

    private static let trivialAckWords: Set<String> = [
        "확인", "확인요", "확인했습니다", "확인했어요", "확인감사", "네", "넵", "네네", "예", "응", "웅", "ㅇㅋ", "ㅇㅇ", "ok", "okay", "confirmed",
        "감사", "감사합니다", "감사해요", "고맙습니다", "고마워요", "수고하셨습니다", "알겠습니다",
    ]
    private static let punctuationAndSymbols = CharacterSet.punctuationCharacters.union(.symbols)
        .union(CharacterSet(charactersIn: "\u{200D}\u{FE0E}\u{FE0F}"))
    private static let actionTagTrimChars = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
    private static let imageMarkdownRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"!\[[^\]]*\]\([^)]+\)"#,
        options: []
    )
    private static let urlRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"https?://\S+"#,
        options: [.caseInsensitive]
    )

    public static func isTrivialAcknowledgment(_ rawBody: String) -> Bool {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let normalized = trimmed
            .trimmingCharacters(in: punctuationAndSymbols)
            .lowercased()
        if normalized.isEmpty {
            // Emoji- or punctuation-only reactions (e.g. "👍", "!")
            return true
        }
        if trivialAckWords.contains(normalized) {
            return true
        }
        var count = 0
        var rest = normalized[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
            let token = rest[..<end].trimmingCharacters(in: punctuationAndSymbols)
            if !token.isEmpty {
                guard count < 4, trivialAckWords.contains(token) else { return false }
                count += 1
            }
            rest = rest[end...].drop(while: \.isWhitespace)
        }
        // Each token could be only symbols, as in "👍 👍".
        return true
    }

    public static func shouldSummarize(_ card: ChannelCard) -> Bool {
        guard !card.retainedMessages.isEmpty, !card.containsOnlyTest else { return false }
        var count = 0
        var length = 0
        for message in card.retainedMessages where isSubstantive(message) {
            count += 1
            if count >= minMessageCount { return true }
            length += message.currentBody.trimmingCharacters(in: .whitespacesAndNewlines).count
            length += message.attachment?.title?.count ?? 0
            length += message.attachment?.text?.count ?? 0
            if length >= (count == 1 ? minCombinedLength : minMultiMessageCombinedLength) { return true }
        }
        return false
    }

    public static func sanitizeForPrompt(_ raw: String) -> String {
        var working = raw.contains("```") ? raw.replacingOccurrences(of: "```", with: " ") : raw
        if working.contains("!["), let imgRegex = imageMarkdownRegex {
            let range = NSRange(working.startIndex..<working.endIndex, in: working)
            working = imgRegex.stringByReplacingMatches(in: working, options: [], range: range, withTemplate: " ")
        }
        return ChannelTitleFormatter.normalize(working)
    }

    package static func isLinkOnlyPromptText(_ text: String) -> Bool {
        if text == "[링크]" { return true }
        guard text.contains("://"), let urlRegex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return urlRegex.firstMatch(in: text, range: range)?.range == range
    }

    package static func promptBodyIndicatesIssue(_ text: String) -> Bool {
        func containsIssue(_ text: String) -> Bool {
            text.contains("장애") || text.contains("오류")
                || text.localizedCaseInsensitiveContains("error") || text.localizedCaseInsensitiveContains("sev1")
        }
        // A URL path is not an issue report.
        return containsIssue(text) && (!text.contains("://") || containsIssue(proseWithoutURLs(text)))
    }

    private static func proseWithoutURLs(_ text: String) -> String {
        guard text.contains("://"), let urlRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return urlRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " ")
    }

    package static func promptSender(_ message: DoorayNotification) -> String {
        if let sender = message.sender {
            let sanitized = sanitizeForPrompt(sender)
            if !sanitized.isEmpty { return sanitized }
        }
        return message.messageKind == .bot ? "봇" : "참여자"
    }

    package static func isBotSummary(_ messages: [DoorayNotification]) -> Bool {
        !messages.isEmpty && messages.allSatisfy { $0.messageKind == .bot }
    }

    package static let compactPromptMessageLimit = 3

    package static func includesCompactAttachments(_ card: ChannelCard) -> Bool {
        card.renderedCount == 1
    }

    /// Select substantive messages from the bounded retention, independent of replay placement.
    package static func promptMessages(for card: ChannelCard) -> [DoorayNotification] {
        var recent = card.retainedMessages
        // Replay can put older rows ahead of newer ones. Keep the existing order for ties.
        if card.messageDisplayLimit != nil,
           zip(recent, recent.dropFirst()).contains(where: { $1.precedesOnCard($0) }) {
            recent.sort { $0.precedesOnCard($1) }
        }
        let substantive = Array(recent.lazy.filter(isSubstantive).prefix(6))
        return substantive.isEmpty ? Array(recent.prefix(6)) : substantive
    }

    // Select before dropping history: acknowledgments can fill every visible row.
    package static func inferenceCard(_ card: ChannelCard) -> ChannelCard {
        var messages = promptMessages(for: card)
        for i in messages.indices where messages[i].attachment?.previewData != nil {
            messages[i].discardPreview()
        }
        return ChannelCard(id: card.id, channelId: card.channelId, title: card.title, messages: messages,
                           isPinned: card.isPinned, isVIP: card.isVIP)
    }

    public static func fingerprint(for card: ChannelCard) -> String {
        let recent = promptMessages(for: card)
        let isBotCard = isBotSummary(recent)

        var hasher = Hasher()
        hasher.combine(sanitizeForPrompt(card.title))
        hasher.combine(isBotCard)
        // Compact is a prefix of this newest-first window; only attachment visibility varies
        // independently of these messages and their full prompt fields.
        for message in recent.reversed() {
            let body = sanitizeForPrompt(message.currentBody)
            let mention = message.priority == .mention
            let indicatesIssue = !mention && promptBodyIndicatesIssue(body)
            hasher.combine(message.id)
            hasher.combine(promptSender(message))
            // The 120-character compact body is determined by the 220-character full body.
            hasher.combine(promptExcerpt(body, limit: 220))
            hasher.combine(max(1, message.repeatCount))
            hasher.combine(mention)
            hasher.combine(indicatesIssue)
            hasher.combine(message.revision?.isDeleted == true)
            hasher.combine(promptOrigin(message))

            if let attachment = message.attachment, attachment.hasContent {
                let text = [attachment.title, attachment.text]
                    .compactMap { $0.map(sanitizeForPrompt) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " / ")
                hasher.combine(text.isEmpty ? nil : promptExcerpt(text, limit: 180))
                hasher.combine(!text.isEmpty && includesCompactAttachments(card))
            } else {
                hasher.combine(nil as String?)
                hasher.combine(false)
            }
        }
        return String(hasher.finalize(), radix: 16)
    }

    /// Without it the summary attributes a forwarded message to the person who forwarded it.
    package static func promptOrigin(_ message: DoorayNotification) -> String? {
        message.forwardedFrom.map { promptExcerpt(sanitizeForPrompt($0), limit: 60) }
    }

    private static func isSubstantive(_ message: DoorayNotification) -> Bool {
        // Preview bytes never reach the prompt, so their arrival cannot change its message window.
        if message.attachment?.title?.isEmpty == false || message.attachment?.text?.isEmpty == false { return true }
        return !message.hasMediaPlaceholder && !isTrivialAcknowledgment(message.currentBody)
    }

    private static func promptExcerpt(_ text: String, limit: Int) -> String {
        guard let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex),
              end != text.endIndex else { return text }
        return String(text[..<text.index(before: end)]) + "…"
    }

    public static func sanitizeSummary(_ raw: String) -> String? {
        var trimmed = sanitizeForPrompt(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        var stripped = true
        while stripped {
            stripped = false
            for prefix in ["요약:", "✨", "•", "-"] where trimmed.hasPrefix(prefix) {
                trimmed = String(trimmed.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
            }
        }
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count > maxSummaryLength {
            return String(trimmed.prefix(maxSummaryLength - 1)) + "…"
        }
        return trimmed
    }

    public static func bannerActionTag(_ raw: String?) -> String? {
        guard let tag = sanitizeActionTag(raw) else { return nil }
        switch tag {
        case "답장 필요", "확인 요청", "승인 요청", "장애 대응", "일정 변경", "완료": return tag
        default: return nil
        }
    }

    public static func sanitizeActionTag(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = sanitizeForPrompt(raw)
            .trimmingCharacters(in: actionTagTrimChars)
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()
        let ignoredTags: Set<String> = [
            "없음", "해당 없음", "해당없음", "빈 문자열", "빈문자열",
            "none", "n/a", "null", "unknown"
        ]
        if ignoredTags.contains(lower) {
            return nil
        }
        if cleaned.count > 14 {
            return String(cleaned.prefix(14)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned
    }
}
