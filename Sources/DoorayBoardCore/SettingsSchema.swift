import Foundation

// MARK: - Settings Options

public enum DisplayMode: String, CaseIterable, Sendable {
    case dedicatedBoard
    case banner

    public static func fromStoredRawValue(_ raw: String?) -> DisplayMode {
        guard let raw else { return .dedicatedBoard }
        if raw == "fullScreen" {
            return .dedicatedBoard
        }
        return DisplayMode(rawValue: raw) ?? .dedicatedBoard
    }

    public var displayTitle: String {
        switch self {
        case .dedicatedBoard: return "전용 보드 (항상 표시)"
        case .banner: return "배너 (자동 닫힘)"
        }
    }
}

public enum BoardPlacement: String, CaseIterable, Sendable {
    case fullScreen
    case window

    public var displayTitle: String {
        switch self {
        case .fullScreen: return "전체 화면"
        case .window: return "창 모드"
        }
    }
}

public enum FilterMode: String, CaseIterable, Sendable {
    case priorityAll
    case humanOnly
    case dmAndMentionOnly

    public var displayTitle: String {
        switch self {
        case .priorityAll: return "우선순위 정렬 (전체)"
        case .humanOnly: return "사람 대화만 (BOT 제외)"
        case .dmAndMentionOnly: return "DM · 멘션만 표시"
        }
    }

    public func allows(_ priority: PriorityTier) -> Bool {
        switch self {
        case .priorityAll:
            return true
        case .humanOnly:
            return priority != .bot
        case .dmAndMentionOnly:
            return priority.isHighPriority
        }
    }
}

public enum BannerPosition: String, CaseIterable, Sendable {
    case topRight
    case topLeft
    case bottomRight
    case topCenter

    public var displayTitle: String {
        switch self {
        case .topRight: return "우상단"
        case .topLeft: return "좌상단"
        case .bottomRight: return "우하단"
        case .topCenter: return "중앙 상단"
        }
    }
}

/// Board/banner text scale as an integer percent; every stored or user-entered value goes through `normalized`.
public enum FontScale {
    public static let minPercent = 70
    public static let maxPercent = 160
    public static let stepPercent = 5
    public static let defaultPercent = 100
    /// Former fixed options, kept as slider tick marks.
    public static let presetPercents = [85, 100, 115, 130]
    /// Pre-percent UserDefaults key holding a `compact`/`normal`/`large`/`extraLarge` raw value; read only for migration.
    public static let legacyStorageKey = "fontScale"

    public static func normalized(_ percent: Int) -> Int {
        normalized(Double(percent))
    }

    public static func normalized(_ percent: Double) -> Int {
        guard percent.isFinite else { return defaultPercent }
        if percent <= Double(minPercent) { return minPercent }
        if percent >= Double(maxPercent) { return maxPercent }
        return Int((percent / Double(stepPercent)).rounded()) * stepPercent
    }

    public static func stepped(_ percent: Int, by steps: Int) -> Int {
        let range = (maxPercent - minPercent) / stepPercent
        let boundedSteps = max(-range, min(range, steps))
        return normalized(normalized(percent) + boundedSteps * stepPercent)
    }

    public static func multiplier(forPercent percent: Int) -> Double {
        Double(normalized(percent)) / 100
    }

    public static func migratedPercent(fromLegacyRawValue raw: String) -> Int? {
        switch raw {
        case "compact": return 85
        case "normal": return 100
        case "large": return 115
        case "extraLarge": return 130
        default: return nil
        }
    }

    public static func displayText(forPercent percent: Int) -> String {
        "\(normalized(percent))%"
    }

    public static func accessibilityValue(forPercent percent: Int) -> String {
        "글자 크기 \(displayText(forPercent: percent))"
    }
}

public enum BackdropOpacityOption: String, CaseIterable, Sendable {
    case solid
    case normal
    case translucent

    public var displayTitle: String {
        switch self {
        case .solid: return "진하게 (94%)"
        case .normal: return "보통 (86%)"
        case .translucent: return "반투명 (72%)"
        }
    }

    public var alpha: Double {
        switch self {
        case .solid: return 0.94
        case .normal: return 0.86
        case .translucent: return 0.72
        }
    }
}

public enum AutoExpireOption: Int, CaseIterable, Sendable {
    case off = 0
    case minutes30 = 30
    case hour1 = 60
    case hours3 = 180

    public var displayTitle: String {
        switch self {
        case .off: return "사용 안 함"
        case .minutes30: return "30분 후 정리"
        case .hour1: return "1시간 후 정리"
        case .hours3: return "3시간 후 정리"
        }
    }

    public var seconds: TimeInterval {
        TimeInterval(rawValue * 60)
    }
}

public enum QuietHoursOption: String, CaseIterable, Sendable {
    case off
    case weekdays9to18
    case weekdays9to19
    case weekdays10to19
    case nightOnly22to08
    case custom

    public var displayTitle: String {
        switch self {
        case .off: return "사용 안 함"
        case .weekdays9to18: return "근무 시간 외 자동 (평일 09:00~18:00만 감시)"
        case .weekdays9to19: return "근무 시간 외 자동 (평일 09:00~19:00만 감시)"
        case .weekdays10to19: return "근무 시간 외 자동 (평일 10:00~19:00만 감시)"
        case .nightOnly22to08: return "야간 방해 금지 (22:00~08:00)"
        case .custom: return "사용자 지정 시간대"
        }
    }

    public func isQuiet(
        at date: Date,
        calendar: Calendar,
        customStartMinute: Int = 19 * 60,
        customEndMinute: Int = 9 * 60,
        customWeekdaysOnly: Bool = false
    ) -> Bool {
        if self == .off { return false }
        let comps = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        guard let weekday = comps.weekday, let hour = comps.hour, let minute = comps.minute else {
            return false
        }
        let mins = hour * 60 + minute
        switch self {
        case .off:
            return false
        case .weekdays9to18:
            guard (2...6).contains(weekday) else { return true }
            return mins < 9 * 60 || mins >= 18 * 60
        case .weekdays9to19:
            guard (2...6).contains(weekday) else { return true }
            return mins < 9 * 60 || mins >= 19 * 60
        case .weekdays10to19:
            guard (2...6).contains(weekday) else { return true }
            return mins < 10 * 60 || mins >= 19 * 60
        case .nightOnly22to08:
            return mins >= 22 * 60 || mins < 8 * 60
        case .custom:
            if customWeekdaysOnly && !(2...6).contains(weekday) {
                return true
            }
            let start = max(0, min(1439, customStartMinute))
            let end = max(0, min(1439, customEndMinute))
            if start == end { return false }
            if start < end {
                return mins >= start && mins < end
            } else {
                return mins >= start || mins < end
            }
        }
    }

    public func nextTransitionDate(
        after now: Date,
        calendar: Calendar,
        customStartMinute: Int = 19 * 60,
        customEndMinute: Int = 9 * 60,
        customWeekdaysOnly: Bool = false
    ) -> Date? {
        let boundaryMinutes: [(Int, Int)]
        let weekdaysOnly: Bool
        var includesWeekendMidnight = false
        switch self {
        case .off:
            return nil
        case .weekdays9to18:
            boundaryMinutes = [(9, 0), (18, 0)]
            weekdaysOnly = true
        case .weekdays9to19:
            boundaryMinutes = [(9, 0), (19, 0)]
            weekdaysOnly = true
        case .weekdays10to19:
            boundaryMinutes = [(10, 0), (19, 0)]
            weekdaysOnly = true
        case .nightOnly22to08:
            boundaryMinutes = [(8, 0), (22, 0)]
            weekdaysOnly = false
        case .custom:
            let s = max(0, min(1439, customStartMinute))
            let e = max(0, min(1439, customEndMinute))
            if s == e {
                guard customWeekdaysOnly else { return nil }
                boundaryMinutes = []
            } else {
                boundaryMinutes = [(s / 60, s % 60), (e / 60, e % 60)].sorted { ($0.0 * 60 + $0.1) < ($1.0 * 60 + $1.1) }
            }
            weekdaysOnly = customWeekdaysOnly
            // Daytime and empty quiet windows can be active just before or after a quiet weekend.
            includesWeekendMidnight = weekdaysOnly && s <= e
        }

        func quiet(at date: Date) -> Bool {
            isQuiet(
                at: date,
                calendar: calendar,
                customStartMinute: customStartMinute,
                customEndMinute: customEndMinute,
                customWeekdaysOnly: customWeekdaysOnly
            )
        }

        let currentQuiet = quiet(at: now)
        guard let horizon = calendar.date(byAdding: .day, value: 8, to: calendar.startOfDay(for: now)) else {
            return nil
        }

        func nextScheduledBoundary(from start: Date, until end: Date, calendar: Calendar) -> Date? {
            var day = calendar.startOfDay(for: start)
            while day < end {
                let weekday = calendar.component(.weekday, from: day)
                var candidates = boundaryMinutes
                if weekdaysOnly && !(2...6).contains(weekday) {
                    candidates = weekday == 7 && includesWeekendMidnight ? [(0, 0)] : []
                } else if weekday == 2, includesWeekendMidnight, !candidates.contains(where: { $0 == (0, 0) }) {
                    candidates.insert((0, 0), at: 0)
                }
                for (hour, minute) in candidates {
                    if let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 1, of: day),
                       candidate > start, candidate < end, quiet(at: candidate) != currentQuiet {
                        return candidate
                    }
                }
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: day), nextDay > day else { return nil }
                day = nextDay
            }
            return nil
        }

        let timeZone = calendar.timeZone
        var start = now
        while start < horizon {
            let nextJump = timeZone.nextDaylightSavingTimeTransition(after: start)
            let end = min(nextJump ?? horizon, horizon)
            guard end > start,
                  let fixedOffset = TimeZone(secondsFromGMT: timeZone.secondsFromGMT(for: start)) else { return nil }

            // A constant offset makes each local time unique inside this segment. Restricting
            // candidates to the segment skips spring gaps and searches both fall occurrences.
            var segmentCalendar = calendar
            segmentCalendar.timeZone = fixedOffset
            if let scheduled = nextScheduledBoundary(from: start, until: end, calendar: segmentCalendar) {
                return scheduled
            }

            // A clock jump can itself change the state without landing on a schedule boundary.
            guard end < horizon else { return nil }
            if quiet(at: end) != currentQuiet { return end }
            start = end
        }
        return nil
    }
}

// MARK: - Legacy UserDefaults Key Contract (27 Keys, ADR-0005)

public enum SettingsKey: String, CaseIterable, Sendable {
    case displayStyle
    case filterMode
    case includeChannelMention
    case mentionKeywords
    case mutedTitles
    case mutedUntilByTitle
    case mutedChannelIds
    case mutedUntilByChannelId
    case cachedTitleToChannelId
    case cachedAmbiguousTitles
    case doorayMemberId
    case targetDisplayName
    case targetDisplayId
    case targetDisplayUUID
    case toastDuration
    case toastPosition
    case isPaused
    case pausedUntil
    case quietHoursOption
    case quietHoursOverrideUntil
    case focusSyncOverrideUntil
    case syncWithMacOSFocus
    case fontScalePercent
    case backdropOpacity
    case autoExpireMinutes
    case keepHighPriorityOnAutoExpire
    case playSoundOnHighPriority
    case isBoardHidden
    case dimStandbyMode
    case hideFromScreenSharing
    case enableGlobalHotKeys
    case useDeepLinkOnCardClick
    case enableOnDeviceSummary
    case vipChannelTitles
    case privacyModeEnabled
    case mutedKeywords
    case alertSoundName
    case customQuietStartMinute
    case customQuietEndMinute
    case customQuietWeekdaysOnly
    case boardPlacement
    case boardWindowAlwaysOnTop
    case boardWindowFrame
    case boardWindowReferenceVisibleFrame
}

// MARK: - Alert Pause State & Settings Snapshot

public enum AlertPauseState: Equatable, Sendable {
    case active
    case manualPaused
    case pausedUntil(Date)
    case focusSyncPaused
    case quietHoursPaused
}

package struct TitleMappingScope: Equatable, Sendable {
    package let discriminator: String
    package let historyCutoff: Date?
    package let accountDiscriminator: String?

    package init(discriminator: String, historyCutoff: Date?, accountDiscriminator: String? = nil) {
        self.discriminator = discriminator
        self.historyCutoff = historyCutoff
        self.accountDiscriminator = accountDiscriminator
    }
}

/// Threads seen recently, by last activity, so that a restart can follow them again. Belongs to one account.
package struct KnownThreads: Equatable, Sendable {
    package let accountDiscriminator: String
    package var activityById: [String: Date]

    package init(accountDiscriminator: String, activityById: [String: Date]) {
        self.accountDiscriminator = accountDiscriminator
        self.activityById = activityById
    }
}

public struct SettingsSnapshot: Equatable, Sendable {
    public var displayMode: DisplayMode
    public var filterMode: FilterMode
    public var includeChannelMention: Bool
    public var mentionKeywords: [String]
    /// Canonical domain name for the legacy `"mutedTitles"` UserDefaults key.
    public var hiddenChannelTitles: Set<String>
    public var mutedUntilByTitle: [String: Date]
    public var hiddenChannelIds: Set<String>
    public var mutedUntilByChannelId: [String: Date]
    public var cachedTitleToChannelId: [String: String]
    public var cachedAmbiguousTitles: Set<String>
    package var cachedServerOnlyTitles: Set<String> = []
    package var cachedTitleMappingScope: TitleMappingScope?
    package var knownThreads: KnownThreads?
    public var doorayMemberId: String?
    public var targetDisplayName: String?
    public var targetDisplayId: UInt32?
    public var targetDisplayUUID: String?
    public var toastDuration: Double
    public var bannerPosition: BannerPosition
    public var isPaused: Bool
    public var pausedUntil: Date?
    public var quietHoursOption: QuietHoursOption
    public var quietHoursOverrideUntil: Date?
    public var focusSyncOverrideUntil: Date?
    public var syncWithMacOSFocus: Bool
    /// Always within `FontScale.minPercent...maxPercent` on a `FontScale.stepPercent` grid.
    public var fontScalePercent: Int {
        didSet { fontScalePercent = FontScale.normalized(fontScalePercent) }
    }
    public var backdropOpacity: BackdropOpacityOption
    public var autoExpireOption: AutoExpireOption
    public var keepHighPriorityOnAutoExpire: Bool
    public var playSoundOnHighPriority: Bool
    public var isBoardHidden: Bool
    public var dimStandbyMode: Bool
    public var hideFromScreenSharing: Bool
    public var enableGlobalHotKeys: Bool
    public var useDeepLinkOnCardClick: Bool
    public var enableOnDeviceSummary: Bool
    public var vipChannelTitles: Set<String>
    public var privacyModeEnabled: Bool
    public var mutedKeywords: [String]
    public var alertSoundName: String
    public var customQuietStartMinute: Int
    public var customQuietEndMinute: Int
    public var customQuietWeekdaysOnly: Bool
    public var boardPlacement: BoardPlacement
    /// Applies only while `boardPlacement == .window`.
    public var boardWindowAlwaysOnTop: Bool
    /// Last user-committed window-mode frame in global screen coordinates (AppKit, bottom-left origin).
    public var boardWindowFrame: DisplayRect?
    /// Display area at commit time, to distinguish display changes from intentional overhang.
    package var boardWindowReferenceVisibleFrame: DisplayRect?

    // Transient runtime overrides (never persisted to UserDefaults).
    public var cliDisplayOverride: String?
    public var isMacOSFocusActive: Bool

    public init(
        displayMode: DisplayMode = .dedicatedBoard,
        filterMode: FilterMode = .priorityAll,
        includeChannelMention: Bool = false,
        mentionKeywords: [String] = [],
        hiddenChannelTitles: Set<String> = [],
        mutedUntilByTitle: [String: Date] = [:],
        hiddenChannelIds: Set<String> = [],
        mutedUntilByChannelId: [String: Date] = [:],
        cachedTitleToChannelId: [String: String] = [:],
        cachedAmbiguousTitles: Set<String> = [],
        doorayMemberId: String? = nil,
        targetDisplayName: String? = nil,
        targetDisplayId: UInt32? = nil,
        targetDisplayUUID: String? = nil,
        toastDuration: Double = 6.0,
        bannerPosition: BannerPosition = .topRight,
        isPaused: Bool = false,
        pausedUntil: Date? = nil,
        quietHoursOption: QuietHoursOption = .off,
        quietHoursOverrideUntil: Date? = nil,
        focusSyncOverrideUntil: Date? = nil,
        syncWithMacOSFocus: Bool = false,
        fontScalePercent: Int = FontScale.defaultPercent,
        backdropOpacity: BackdropOpacityOption = .normal,
        autoExpireOption: AutoExpireOption = .off,
        keepHighPriorityOnAutoExpire: Bool = true,
        playSoundOnHighPriority: Bool = false,
        isBoardHidden: Bool = false,
        dimStandbyMode: Bool = false,
        hideFromScreenSharing: Bool = false,
        enableGlobalHotKeys: Bool = true,
        useDeepLinkOnCardClick: Bool = true,
        enableOnDeviceSummary: Bool = true,
        vipChannelTitles: Set<String> = [],
        privacyModeEnabled: Bool = false,
        mutedKeywords: [String] = [],
        alertSoundName: String = "Glass",
        customQuietStartMinute: Int = 19 * 60,
        customQuietEndMinute: Int = 9 * 60,
        customQuietWeekdaysOnly: Bool = false,
        boardPlacement: BoardPlacement = .fullScreen,
        boardWindowAlwaysOnTop: Bool = false,
        boardWindowFrame: DisplayRect? = nil,
        cliDisplayOverride: String? = nil,
        isMacOSFocusActive: Bool = false
    ) {
        self.displayMode = displayMode
        self.filterMode = filterMode
        self.includeChannelMention = includeChannelMention
        self.mentionKeywords = mentionKeywords
        self.hiddenChannelTitles = hiddenChannelTitles
        self.mutedUntilByTitle = mutedUntilByTitle
        self.hiddenChannelIds = hiddenChannelIds
        self.mutedUntilByChannelId = mutedUntilByChannelId
        self.cachedTitleToChannelId = cachedTitleToChannelId
        self.cachedAmbiguousTitles = cachedAmbiguousTitles
        self.doorayMemberId = doorayMemberId
        self.targetDisplayName = targetDisplayName
        self.targetDisplayId = targetDisplayId
        self.targetDisplayUUID = targetDisplayUUID
        self.toastDuration = toastDuration
        self.bannerPosition = bannerPosition
        self.isPaused = isPaused
        self.pausedUntil = pausedUntil
        self.quietHoursOption = quietHoursOption
        self.quietHoursOverrideUntil = quietHoursOverrideUntil
        self.focusSyncOverrideUntil = focusSyncOverrideUntil
        self.syncWithMacOSFocus = syncWithMacOSFocus
        self.fontScalePercent = FontScale.normalized(fontScalePercent)
        self.backdropOpacity = backdropOpacity
        self.autoExpireOption = autoExpireOption
        self.keepHighPriorityOnAutoExpire = keepHighPriorityOnAutoExpire
        self.playSoundOnHighPriority = playSoundOnHighPriority
        self.isBoardHidden = isBoardHidden
        self.dimStandbyMode = dimStandbyMode
        self.hideFromScreenSharing = hideFromScreenSharing
        self.enableGlobalHotKeys = enableGlobalHotKeys
        self.useDeepLinkOnCardClick = useDeepLinkOnCardClick
        self.enableOnDeviceSummary = enableOnDeviceSummary
        self.vipChannelTitles = vipChannelTitles
        self.privacyModeEnabled = privacyModeEnabled
        self.mutedKeywords = mutedKeywords
        self.alertSoundName = alertSoundName
        self.customQuietStartMinute = max(0, min(1439, customQuietStartMinute))
        self.customQuietEndMinute = max(0, min(1439, customQuietEndMinute))
        self.customQuietWeekdaysOnly = customQuietWeekdaysOnly
        self.boardPlacement = boardPlacement
        self.boardWindowAlwaysOnTop = boardWindowAlwaysOnTop
        self.boardWindowFrame = boardWindowFrame
        self.cliDisplayOverride = cliDisplayOverride
        self.isMacOSFocusActive = isMacOSFocusActive
    }

    public var fontScaleMultiplier: Double {
        FontScale.multiplier(forPercent: fontScalePercent)
    }

    public func isQuietHoursActive(at now: Date, calendar: Calendar) -> Bool {
        guard quietHoursOption.isQuiet(
            at: now,
            calendar: calendar,
            customStartMinute: customQuietStartMinute,
            customEndMinute: customQuietEndMinute,
            customWeekdaysOnly: customQuietWeekdaysOnly
        ) else { return false }
        if let overrideUntil = quietHoursOverrideUntil, overrideUntil > now {
            return false
        }
        return true
    }

    public func isFocusSyncPauseActive(at now: Date) -> Bool {
        guard syncWithMacOSFocus && isMacOSFocusActive else { return false }
        if let overrideUntil = focusSyncOverrideUntil, overrideUntil > now {
            return false
        }
        return true
    }

    public func pauseState(at now: Date, calendar: Calendar) -> AlertPauseState {
        if isPaused {
            return .manualPaused
        }
        if let until = pausedUntil, until > now {
            return .pausedUntil(until)
        }
        if isFocusSyncPauseActive(at: now) {
            return .focusSyncPaused
        }
        if isQuietHoursActive(at: now, calendar: calendar) {
            return .quietHoursPaused
        }
        return .active
    }

    public func isEffectivelyPaused(at now: Date, calendar: Calendar) -> Bool {
        pauseState(at: now, calendar: calendar) != .active
    }

    public func hasExpiredPauseTimer(at now: Date) -> Bool {
        guard !isPaused else { return false }
        if let until = pausedUntil, until <= now {
            return true
        }
        if let overrideUntil = quietHoursOverrideUntil, overrideUntil <= now {
            return true
        }
        if let focusOverrideUntil = focusSyncOverrideUntil, focusOverrideUntil <= now {
            return true
        }
        return false
    }

    public func pauseStatusText(at now: Date, calendar: Calendar) -> String? {
        switch pauseState(at: now, calendar: calendar) {
        case .active:
            return nil
        case .manualPaused:
            return "⏸ 일시정지됨"
        case .pausedUntil(let until):
            let hm = Self.formatHourMinute(until, calendar: calendar)
            return "⏸ \(hm)까지 일시정지"
        case .focusSyncPaused:
            return "🌙 macOS 집중 모드"
        case .quietHoursPaused:
            return "🌙 방해 금지 중"
        }
    }

    public mutating func resumeFromPause(at now: Date, calendar: Calendar) {
        isPaused = false
        pausedUntil = nil
        quietHoursOverrideUntil = quietHoursOption.isQuiet(
            at: now,
            calendar: calendar,
            customStartMinute: customQuietStartMinute,
            customEndMinute: customQuietEndMinute,
            customWeekdaysOnly: customQuietWeekdaysOnly
        )
            ? now.addingTimeInterval(3600)
            : nil
        focusSyncOverrideUntil = (syncWithMacOSFocus && isMacOSFocusActive)
            ? now.addingTimeInterval(3600)
            : nil
    }

    public func isChannelMuted(_ title: String, at now: Date, thread: ThreadIdentity? = nil) -> Bool {
        if hiddenChannelTitles.contains(title)
            || hiddenChannelTitles.contains(where: {
                ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: title, targetTitle: $0, thread: thread)
            }) {
            return true
        }
        if let until = mutedUntilByTitle[title], until > now {
            return true
        }
        return mutedUntilByTitle.contains {
            $0.value > now && ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: title, targetTitle: $0.key, thread: thread)
        }
    }

    func isChannelMuted(_ item: DoorayNotification, at now: Date) -> Bool {
        if !hiddenChannelIds.isEmpty || !mutedUntilByChannelId.isEmpty {
            func muted(_ id: String) -> Bool {
                func isActive(_ key: String) -> Bool {
                    hiddenChannelIds.contains(key) || (mutedUntilByChannelId[key].map { $0 > now } ?? false)
                }
                if isActive(id) { return true }
                guard let discriminator = item.tenantDiscriminator else { return false }
                return isActive(RoomMuteTarget.conversationKey(id, tenantDiscriminator: discriminator))
            }
            if let id = item.verifiedMuteChannelId, muted(id) { return true }
            if let parent = item.verifiedMuteParentId, muted(parent) { return true }
        }
        return isChannelMuted(item.title, at: now, thread: item.thread)
    }

    public var hiddenRoomRuleCount: Int { hiddenChannelTitles.count + hiddenChannelIds.count }

    package var nextTemporaryMuteExpiry: Date? {
        switch (mutedUntilByTitle.values.min(), mutedUntilByChannelId.values.min()) {
        case let (lhs?, rhs?): min(lhs, rhs)
        case let (lhs, rhs): lhs ?? rhs
        }
    }

    public func activeTemporaryMuteCount(at now: Date) -> Int {
        mutedUntilByTitle.values.count(where: { $0 > now }) + mutedUntilByChannelId.values.count(where: { $0 > now })
    }

    public func matchesMutedKeyword(text: String) -> Bool {
        guard !mutedKeywords.isEmpty, !text.isEmpty else { return false }
        for raw in mutedKeywords {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if text.range(of: trimmed, options: [.caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    func isNotificationMutedByKeyword(_ item: DoorayNotification, isVIP: Bool) -> Bool {
        guard !item.isTest, !isVIP, item.priority != .mention, !mutedKeywords.isEmpty else { return false }
        let combined = [
            item.cleanBody,
            item.attachment?.title ?? "",
            item.attachment?.text ?? "",
            item.attachment?.extraSearchableText ?? "",
        ].joined(separator: "\n")
        return matchesMutedKeyword(text: combined)
    }

    func excludesRecentNotification(
        _ item: DoorayNotification, at now: Date, applyPriorityFilter: Bool = false
    ) -> Bool {
        if isChannelMuted(item, at: now) { return true }
        let isVIP = isVIPChannel(title: item.title, thread: item.thread)
        return isNotificationMutedByKeyword(item, isVIP: isVIP)
            || (applyPriorityFilter && !isVIP && !filterMode.allows(item.priority))
    }

    public func activeTemporaryMutes(at now: Date) -> [(title: String, until: Date)] {
        mutedUntilByTitle
            .filter { $0.value > now }
            .map { (title: $0.key, until: $0.value) }
            .sorted {
                if $0.until != $1.until { return $0.until < $1.until }
                return $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
    }

    public mutating func pruneExpiredTemporaryMutes(at now: Date) {
        mutedUntilByTitle = mutedUntilByTitle.filter { $0.value > now }
        mutedUntilByChannelId = mutedUntilByChannelId.filter { $0.value > now }
    }

    public func isVIPChannel(title: String, thread: ThreadIdentity? = nil) -> Bool {
        if vipChannelTitles.contains(title) { return true }
        return vipChannelTitles.contains {
            ChannelTitleMatcher.matchesRoomOrParent(candidateTitle: title, targetTitle: $0, thread: thread)
        }
    }

    package func hasExplicitVIPRule(title: String, thread: ThreadIdentity?) -> Bool {
        vipChannelTitles.contains { ChannelTitleMatcher.matchesTitleSettingKey($0, title: title, thread: thread) }
    }

    private static func formatHourMinute(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        return String(format: "%02d:%02d", hour, minute)
    }
}
