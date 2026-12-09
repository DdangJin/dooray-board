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

// MARK: - On-Device Card Summarization Policy

public enum CardSummaryPolicy {
    public static let minMessageCount = 3
    public static let minMultiMessageCombinedLength = 60
    public static let minCombinedLength = 120
    public static let maxSummaryLength = 110

    public static func shouldSummarize(_ card: ChannelCard) -> Bool {
        guard !card.messages.isEmpty, !card.containsOnlyTest else { return false }
        if card.messages.count >= minMessageCount {
            return true
        }
        let totalLength = card.messages.reduce(0) { acc, msg in
            let bodyCount = msg.cleanBody.trimmingCharacters(in: .whitespacesAndNewlines).count
            let attTitleCount = msg.attachment?.title?.count ?? 0
            let attTextCount = msg.attachment?.text?.count ?? 0
            return acc + bodyCount + attTitleCount + attTextCount
        }
        if card.messages.count >= 2 && totalLength >= minMultiMessageCombinedLength {
            return true
        }
        return totalLength >= minCombinedLength
    }

    public static func fingerprint(for card: ChannelCard) -> String {
        var parts: [String] = []
        parts.reserveCapacity(card.messages.count)
        for msg in card.messages {
            let attTitleCount = msg.attachment?.title?.count ?? 0
            let attTextCount = msg.attachment?.text?.count ?? 0
            parts.append("\(msg.id.uuidString):\(msg.cleanBody.count):\(attTitleCount):\(attTextCount)")
        }
        return parts.joined(separator: "|")
    }

    public static func sanitizeSummary(_ raw: String) -> String? {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        var trimmed = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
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
}
