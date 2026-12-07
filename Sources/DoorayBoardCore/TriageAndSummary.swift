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
