import DoorayBoardCore
import Foundation

public enum StatusBadgeTint: Equatable, Sendable {
    case neutral
    case mention
    case dm
    case warning
}

public struct StatusIconViewState: Equatable, Sendable {
    public let symbolName: String
    public let countTitle: String
    public let tooltip: String
    public let badgeTint: StatusBadgeTint

    public init(
        symbolName: String,
        countTitle: String,
        tooltip: String,
        badgeTint: StatusBadgeTint = .neutral
    ) {
        self.symbolName = symbolName
        self.countTitle = countTitle
        self.tooltip = tooltip
        self.badgeTint = badgeTint
    }
}

public enum StatusIconPresenter {
    public static func build(
        settings: SettingsSnapshot,
        watcherStatus: WatcherStatus,
        visibleCount: Int,
        visibleHighPriorityCount: Int,
        pausedArrivalCount: Int = 0,
        now: Date,
        calendar: Calendar,
        availableUpdateVersion: String? = nil,
        highestPriority: PriorityTier? = nil,
        topUnreadTitles: [String] = [],
        differentiateWithoutColor: Bool = false
    ) -> StatusIconViewState {
        let base = buildCore(
            settings: settings,
            watcherStatus: watcherStatus,
            visibleCount: visibleCount,
            visibleHighPriorityCount: visibleHighPriorityCount,
            pausedArrivalCount: pausedArrivalCount,
            highestPriority: highestPriority,
            topUnreadTitles: topUnreadTitles,
            differentiateWithoutColor: differentiateWithoutColor,
            now: now,
            calendar: calendar
        )
        guard let updateVer = availableUpdateVersion, !updateVer.isEmpty else {
            return base
        }
        return StatusIconViewState(
            symbolName: base.symbolName,
            countTitle: base.countTitle,
            tooltip: "\(base.tooltip)\n새 버전 v\(updateVer) 사용 가능",
            badgeTint: base.badgeTint
        )
    }

    private static func buildCore(
        settings: SettingsSnapshot,
        watcherStatus: WatcherStatus,
        visibleCount: Int,
        visibleHighPriorityCount: Int,
        pausedArrivalCount: Int,
        highestPriority: PriorityTier?,
        topUnreadTitles: [String],
        differentiateWithoutColor: Bool,
        now: Date,
        calendar: Calendar
    ) -> StatusIconViewState {
        let isBoardMode = settings.displayMode == .dedicatedBoard

        if settings.isEffectivelyPaused(at: now, calendar: calendar) {
            let onlyQuietOrFocus = !settings.isPaused
                && (settings.pausedUntil.map { $0 <= now } ?? true)
                && (settings.isQuietHoursActive(at: now, calendar: calendar) || settings.isFocusSyncPauseActive(at: now))
            let symbolName = onlyQuietOrFocus ? "moon.zzz" : "bell.slash"
            let baseText = settings.pauseStatusText(at: now, calendar: calendar) ?? "일시정지됨"
            let arrivalSuffix = pausedArrivalCount > 0 ? " · 도착 \(pausedArrivalCount)건" : ""
            if visibleCount > 0 {
                let countTitle = " \(visibleCount)"
                let countDesc = isBoardMode ? "대화방 \(visibleCount)개" : "미확인 \(visibleCount)건"
                return StatusIconViewState(
                    symbolName: symbolName,
                    countTitle: countTitle,
                    tooltip: "DoorayBoard (\(baseText) · \(countDesc)\(arrivalSuffix))"
                )
            }
            return StatusIconViewState(
                symbolName: symbolName,
                countTitle: pausedArrivalCount > 0 ? " \(pausedArrivalCount)" : "",
                tooltip: "DoorayBoard (\(baseText)\(arrivalSuffix))"
            )
        }

        if watcherStatus.isPermissionDenied {
            return StatusIconViewState(
                symbolName: "exclamationmark.triangle",
                countTitle: "",
                tooltip: "DoorayBoard (전체 디스크 접근 권한 필요)",
                badgeTint: .warning
            )
        }

        if case .error = watcherStatus {
            return StatusIconViewState(
                symbolName: "exclamationmark.triangle",
                countTitle: visibleCount > 0 ? " \(visibleCount)" : "",
                tooltip: "DoorayBoard (감시 오류)",
                badgeTint: .warning
            )
        }

        if isBoardMode && settings.isBoardHidden {
            if visibleCount > 0 {
                return StatusIconViewState(
                    symbolName: "eye.slash",
                    countTitle: " \(visibleCount)",
                    tooltip: "DoorayBoard (보드 숨김 · 대기 중 대화방 \(visibleCount)개)"
                )
            }
            return StatusIconViewState(
                symbolName: "eye.slash",
                countTitle: "",
                tooltip: "DoorayBoard (보드 숨김)"
            )
        }

        if visibleCount > 0 {
            let countTitle = " \(visibleCount)"
            let countDesc = isBoardMode ? "대화방 \(visibleCount)개" : "미확인 \(visibleCount)건"
            var tooltip = visibleHighPriorityCount > 0
                ? "DoorayBoard (\(countDesc) · 중요 \(visibleHighPriorityCount)건)"
                : "DoorayBoard (\(countDesc))"
            if settings.masksNotificationContent {
                tooltip = visibleHighPriorityCount > 0
                    ? "DoorayBoard (\(countDesc) · 중요 \(visibleHighPriorityCount)건 · 내용 가림)"
                    : "DoorayBoard (\(countDesc) · 내용 가림)"
            } else {
                let trimmedTitles = topUnreadTitles
                    .map { ChannelTitleMatcher.displayTitle($0) }
                    .filter { !$0.isEmpty }
                    .prefix(2)
                if !trimmedTitles.isEmpty {
                    tooltip += "\n" + trimmedTitles.joined(separator: ", ")
                }
            }
            let badgeTint: StatusBadgeTint
            if let highestPriority, visibleHighPriorityCount > 0 {
                badgeTint = highestPriority == .mention ? .mention : (highestPriority == .dm ? .dm : .neutral)
            } else if visibleHighPriorityCount > 0 {
                badgeTint = .mention
            } else {
                badgeTint = .neutral
            }
            let symbolName: String
            if differentiateWithoutColor && badgeTint == .mention {
                symbolName = "exclamationmark.bubble.fill"
            } else {
                symbolName = visibleHighPriorityCount > 0 ? "bell.badge.fill" : "bell.badge"
            }
            return StatusIconViewState(
                symbolName: symbolName,
                countTitle: countTitle,
                tooltip: tooltip,
                badgeTint: badgeTint
            )
        }

        return StatusIconViewState(
            symbolName: "bell",
            countTitle: "",
            tooltip: "DoorayBoard (감시 중)"
        )
    }
}
