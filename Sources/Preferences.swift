import AppKit
import Foundation

// MARK: - Logging

private let logDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    df.locale = Locale(identifier: "en_US_POSIX")
    return df
}()

let toastTimeFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "HH:mm"
    df.locale = Locale(identifier: "ko_KR")
    return df
}()

let toastFullDateTimeFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return df
}()

func logMessage(_ message: String) {
    let ts = logDateFormatter.string(from: Date())
    print("[\(ts)] \(message)")
    fflush(stdout)
}

func rotateAppLogIfNeeded() {
    let path = Constants.appLogFilePath
    let maxBytes: UInt64 = 5 * 1024 * 1024
    let keepBytes: Int = 256 * 1024
    var st = stat()
    guard stat(path, &st) == 0 else { return }
    let size = UInt64(max(0, st.st_size))
    guard size > maxBytes else { return }

    guard let fh = FileHandle(forUpdatingAtPath: path) else { return }
    defer { try? fh.close() }
    do {
        let offset = size - UInt64(keepBytes)
        try fh.seek(toOffset: offset)
        var tailData = try fh.readToEnd() ?? Data()
        // Advance past the first newline so multi-byte UTF-8 characters/lines are never split.
        if let newlineIndex = tailData.firstIndex(of: 0x0A), newlineIndex + 1 < tailData.count {
            tailData = Data(tailData[(newlineIndex + 1)...])
        }
        try fh.truncate(atOffset: 0)
        try fh.seek(toOffset: 0)
        try fh.write(contentsOf: tailData)
        logMessage("[app] trimmed app log from \(size) bytes to \(tailData.count) bytes")
    } catch {
        logMessage("[app] failed to rotate app log: \(error)")
    }
}

// MARK: - Constants & Preferences

enum Constants {
    static let bundleID = "io.github.ddangjin.dooray-board"
    static let appVersion = "1.9.1"
    static let testNotificationName = Notification.Name("io.github.ddangjin.dooray-board.test")
    static let clearNotificationName = Notification.Name("io.github.ddangjin.dooray-board.clear")
    static let simulateReadNotificationName = Notification.Name("io.github.ddangjin.dooray-board.simulate-read")
    static let doorayBundleID = "com.dooray.messenger"
    static let doorayAppPath = "/Applications/Dooray Messenger.app"
    static let doorayConfigPath = NSHomeDirectory() + "/Library/Application Support/Dooray Messenger/config.json"
    static let doorayCookieDBPath = NSHomeDirectory() + "/Library/Application Support/Dooray Messenger/Cookies"
    static let doorayLogDirPath = NSHomeDirectory() + "/Library/Logs/Dooray Messenger"
    static let doorayLogFilePath = NSHomeDirectory() + "/Library/Logs/Dooray Messenger/log.log"
    static let dndDirPath = NSHomeDirectory() + "/Library/DoNotDisturb/DB"
    static let dndAssertionsPath = NSHomeDirectory() + "/Library/DoNotDisturb/DB/Assertions.json"
    static let appLogFilePath = NSHomeDirectory() + "/Library/Logs/dooray-board.log"
    static let lockFilePath = "/tmp/dooray-board-\(getuid()).lock"
}

enum MotionPreferences {
    static var shouldReduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            || ProcessInfo.processInfo.isLowPowerModeEnabled
    }
}

enum ContextualSnoozeHelper {
    private static let hmFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    private static let monthDayHmFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "M/d HH:mm"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    static func options(now: Date = Date(), calendar: Calendar = .current) -> [(title: String, duration: TimeInterval)] {
        var result: [(title: String, duration: TimeInterval)] = []
        let startOfToday = calendar.startOfDay(for: now)

        if let today1330 = calendar.date(bySettingHour: 13, minute: 30, second: 0, of: startOfToday),
           let today1400 = calendar.date(bySettingHour: 14, minute: 0, second: 0, of: startOfToday),
           now < today1330 {
            let secs = today1400.timeIntervalSince(now)
            if secs >= 60 {
                result.append(("오늘 오후 2시 (14:00)", secs))
            }
        }

        if let today1730 = calendar.date(bySettingHour: 17, minute: 30, second: 0, of: startOfToday),
           let today1800 = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: startOfToday),
           now < today1730 {
            let secs = today1800.timeIntervalSince(now)
            if secs >= 60 {
                result.append(("오늘 퇴근 전 (18:00)", secs))
            }
        }

        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday),
           let tomorrow0900 = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) {
            let secs = tomorrow0900.timeIntervalSince(now)
            if secs >= 60 {
                result.append(("내일 오전 9시 (내일 09:00)", secs))
            }
        }

        return result
    }

    static func formatWakeTime(_ wakeAt: Date, relativeTo now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(wakeAt, inSameDayAs: now) {
            return hmFormatter.string(from: wakeAt)
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
           calendar.isDate(wakeAt, inSameDayAs: tomorrow) {
            return "내일 \(hmFormatter.string(from: wakeAt))"
        }
        return monthDayHmFormatter.string(from: wakeAt)
    }
}

enum DisplayStyle: String, CaseIterable {
    case dedicatedBoard
    case banner

    var displayTitle: String {
        switch self {
        case .dedicatedBoard: return "전용 보드 (항상 표시)"
        case .banner: return "배너 (자동 닫힘)"
        }
    }
}

enum FilterMode: String, CaseIterable {
    case priorityAll
    case dmAndMentionOnly

    var displayTitle: String {
        switch self {
        case .priorityAll: return "우선순위 정렬 (전체)"
        case .dmAndMentionOnly: return "DM · 멘션만 표시"
        }
    }
}

enum ToastPosition: String, CaseIterable {
    case topRight
    case topLeft
    case bottomRight
    case topCenter

    var displayTitle: String {
        switch self {
        case .topRight: return "우상단"
        case .topLeft: return "좌상단"
        case .bottomRight: return "우하단"
        case .topCenter: return "중앙 상단"
        }
    }
}

enum FontScaleOption: String, CaseIterable {
    case compact
    case normal
    case large
    case extraLarge

    var displayTitle: String {
        switch self {
        case .compact: return "작게 (85%)"
        case .normal: return "보통 (100%)"
        case .large: return "크게 (115%)"
        case .extraLarge: return "매우 크게 (130%)"
        }
    }

    var multiplier: CGFloat {
        switch self {
        case .compact: return 0.85
        case .normal: return 1.0
        case .large: return 1.15
        case .extraLarge: return 1.3
        }
    }
}

enum BackdropOpacityOption: String, CaseIterable {
    case solid
    case normal
    case translucent

    var displayTitle: String {
        switch self {
        case .solid: return "진하게 (94%)"
        case .normal: return "보통 (86%)"
        case .translucent: return "반투명 (72%)"
        }
    }

    var alpha: CGFloat {
        switch self {
        case .solid: return 0.94
        case .normal: return 0.86
        case .translucent: return 0.72
        }
    }
}

enum AutoExpireOption: Int, CaseIterable {
    case off = 0
    case minutes30 = 30
    case hour1 = 60
    case hours3 = 180

    var displayTitle: String {
        switch self {
        case .off: return "사용 안 함"
        case .minutes30: return "30분 후 정리"
        case .hour1: return "1시간 후 정리"
        case .hours3: return "3시간 후 정리"
        }
    }

    var seconds: TimeInterval {
        TimeInterval(rawValue * 60)
    }
}

enum QuietHoursOption: String, CaseIterable {
    case off
    case weekdays9to18
    case weekdays9to19
    case weekdays10to19
    case nightOnly22to08

    var displayTitle: String {
        switch self {
        case .off: return "사용 안 함"
        case .weekdays9to18: return "근무 시간 외 자동 (평일 09:00~18:00만 감시)"
        case .weekdays9to19: return "근무 시간 외 자동 (평일 09:00~19:00만 감시)"
        case .weekdays10to19: return "근무 시간 외 자동 (평일 10:00~19:00만 감시)"
        case .nightOnly22to08: return "야간 방해 금지 (22:00~08:00)"
        }
    }

    func isQuiet(at date: Date = Date()) -> Bool {
        if self == .off { return false }
        let cal = Calendar.current
        let comps = cal.dateComponents([.weekday, .hour, .minute], from: date)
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
        }
    }

    func nextTransitionDate(after now: Date = Date()) -> Date? {
        if self == .off { return nil }
        let cal = Calendar.current
        let boundaryHours: [Int]
        let weekdaysOnly: Bool
        switch self {
        case .off:
            return nil
        case .weekdays9to18:
            boundaryHours = [9, 18]
            weekdaysOnly = true
        case .weekdays9to19:
            boundaryHours = [9, 19]
            weekdaysOnly = true
        case .weekdays10to19:
            boundaryHours = [10, 19]
            weekdaysOnly = true
        case .nightOnly22to08:
            boundaryHours = [8, 22]
            weekdaysOnly = false
        }

        let startOfToday = cal.startOfDay(for: now)
        for dayOffset in 0...7 {
            guard let dayDate = cal.date(byAdding: .day, value: dayOffset, to: startOfToday) else { continue }
            if weekdaysOnly {
                let wd = cal.component(.weekday, from: dayDate)
                if !(2...6).contains(wd) { continue }
            }
            for hour in boundaryHours {
                if let candidate = cal.date(bySettingHour: hour, minute: 0, second: 1, of: dayDate),
                   candidate > now {
                    return candidate
                }
            }
        }
        return nil
    }
}

final class Preferences {
    static let shared = Preferences()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let displayStyle = "displayStyle"
        static let filterMode = "filterMode"
        static let includeChannelMention = "includeChannelMention"
        static let mentionKeywords = "mentionKeywords"
        static let mutedTitles = "mutedTitles"
        static let cachedTitleToChannelId = "cachedTitleToChannelId"
        static let doorayMemberId = "doorayMemberId"
        static let targetDisplayName = "targetDisplayName"
        static let targetDisplayId = "targetDisplayId"
        static let toastDuration = "toastDuration"
        static let toastPosition = "toastPosition"
        static let isPaused = "isPaused"
        static let pausedUntil = "pausedUntil"
        static let quietHoursOption = "quietHoursOption"
        static let quietHoursOverrideUntil = "quietHoursOverrideUntil"
        static let focusSyncOverrideUntil = "focusSyncOverrideUntil"
        static let syncWithMacOSFocus = "syncWithMacOSFocus"
        static let fontScale = "fontScale"
        static let backdropOpacity = "backdropOpacity"
        static let autoExpireMinutes = "autoExpireMinutes"
        static let keepHighPriorityOnAutoExpire = "keepHighPriorityOnAutoExpire"
        static let playSoundOnHighPriority = "playSoundOnHighPriority"
        static let isBoardHidden = "isBoardHidden"
        static let dimStandbyMode = "dimStandbyMode"
        static let hideFromScreenSharing = "hideFromScreenSharing"
        static let enableGlobalHotKeys = "enableGlobalHotKeys"
        static let useDeepLinkOnCardClick = "useDeepLinkOnCardClick"
    }

    var cliDisplayOverride: String?

    private init() {}

    var displayStyle: DisplayStyle {
        get {
            guard let raw = defaults.string(forKey: Keys.displayStyle) else {
                return .dedicatedBoard
            }
            if raw == "fullScreen" {
                return .dedicatedBoard
            }
            return DisplayStyle(rawValue: raw) ?? .dedicatedBoard
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.displayStyle)
        }
    }

    var filterMode: FilterMode {
        get {
            guard let raw = defaults.string(forKey: Keys.filterMode),
                  let mode = FilterMode(rawValue: raw) else {
                return .priorityAll
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.filterMode)
        }
    }

    var includeChannelMention: Bool {
        get { defaults.bool(forKey: Keys.includeChannelMention) }
        set { defaults.set(newValue, forKey: Keys.includeChannelMention) }
    }

    var mentionKeywords: [String] {
        get {
            if let arr = defaults.stringArray(forKey: Keys.mentionKeywords) {
                return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            }
            return []
        }
        set {
            let cleaned = newValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            defaults.set(cleaned, forKey: Keys.mentionKeywords)
        }
    }

    var mutedTitles: Set<String> {
        get {
            Set(defaults.stringArray(forKey: Keys.mutedTitles) ?? [])
        }
        set {
            defaults.set(Array(newValue).sorted(), forKey: Keys.mutedTitles)
        }
    }

    func muteTitle(_ title: String) {
        var set = mutedTitles
        set.insert(title)
        mutedTitles = set
    }

    func unmuteTitle(_ title: String) {
        var set = mutedTitles
        set.remove(title)
        mutedTitles = set
    }

    func isMuted(_ title: String) -> Bool {
        mutedTitles.contains(title)
    }

    var cachedTitleToChannelId: [String: String] {
        get {
            (defaults.dictionary(forKey: Keys.cachedTitleToChannelId) as? [String: String]) ?? [:]
        }
        set {
            defaults.set(newValue, forKey: Keys.cachedTitleToChannelId)
        }
    }

    var doorayMemberId: String? {
        get { defaults.string(forKey: Keys.doorayMemberId) }
        set { defaults.set(newValue, forKey: Keys.doorayMemberId) }
    }

    var targetDisplayName: String {
        get {
            if let cliDisplayOverride, !cliDisplayOverride.isEmpty {
                return cliDisplayOverride
            }
            if let saved = defaults.string(forKey: Keys.targetDisplayName), !saved.isEmpty {
                return saved
            }
            return ScreenResolver.defaultDisplayName()
        }
        set {
            cliDisplayOverride = nil
            defaults.set(newValue, forKey: Keys.targetDisplayName)
        }
    }

    var hasSavedTargetDisplay: Bool {
        if let saved = defaults.string(forKey: Keys.targetDisplayName), !saved.isEmpty {
            return true
        }
        return false
    }

    var targetDisplayId: UInt32? {
        get {
            guard defaults.object(forKey: Keys.targetDisplayId) != nil else { return nil }
            let val = defaults.integer(forKey: Keys.targetDisplayId)
            return (val > 0 && val <= Int(UInt32.max)) ? UInt32(val) : nil
        }
        set {
            if let newValue, newValue > 0 {
                defaults.set(Int(newValue), forKey: Keys.targetDisplayId)
            } else {
                defaults.removeObject(forKey: Keys.targetDisplayId)
            }
        }
    }

    var effectiveTargetDisplayId: UInt32? {
        cliDisplayOverride == nil ? targetDisplayId : nil
    }

    var toastDuration: Double {
        get {
            if defaults.object(forKey: Keys.toastDuration) == nil {
                return 6.0
            }
            return defaults.double(forKey: Keys.toastDuration)
        }
        set {
            defaults.set(newValue, forKey: Keys.toastDuration)
        }
    }

    var toastPosition: ToastPosition {
        get {
            guard let raw = defaults.string(forKey: Keys.toastPosition),
                  let pos = ToastPosition(rawValue: raw) else {
                return .topRight
            }
            return pos
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.toastPosition)
        }
    }

    var isPaused: Bool {
        get { defaults.bool(forKey: Keys.isPaused) }
        set { defaults.set(newValue, forKey: Keys.isPaused) }
    }

    var pausedUntil: Date? {
        get {
            let ts = defaults.double(forKey: Keys.pausedUntil)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: Keys.pausedUntil)
            } else {
                defaults.removeObject(forKey: Keys.pausedUntil)
            }
        }
    }

    var quietHoursOption: QuietHoursOption {
        get {
            guard let raw = defaults.string(forKey: Keys.quietHoursOption),
                  let opt = QuietHoursOption(rawValue: raw) else {
                return .off
            }
            return opt
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.quietHoursOption) }
    }

    var quietHoursOverrideUntil: Date? {
        get {
            let ts = defaults.double(forKey: Keys.quietHoursOverrideUntil)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: Keys.quietHoursOverrideUntil)
            } else {
                defaults.removeObject(forKey: Keys.quietHoursOverrideUntil)
            }
        }
    }

    var focusSyncOverrideUntil: Date? {
        get {
            let ts = defaults.double(forKey: Keys.focusSyncOverrideUntil)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: Keys.focusSyncOverrideUntil)
            } else {
                defaults.removeObject(forKey: Keys.focusSyncOverrideUntil)
            }
        }
    }

    var syncWithMacOSFocus: Bool {
        get { defaults.bool(forKey: Keys.syncWithMacOSFocus) }
        set { defaults.set(newValue, forKey: Keys.syncWithMacOSFocus) }
    }

    var isMacOSFocusCurrentlyActive: Bool = false

    var isQuietHoursActive: Bool {
        let now = Date()
        guard quietHoursOption.isQuiet(at: now) else { return false }
        if let overrideUntil = quietHoursOverrideUntil, overrideUntil > now {
            return false
        }
        return true
    }

    var isFocusSyncPauseActive: Bool {
        let now = Date()
        guard syncWithMacOSFocus && isMacOSFocusCurrentlyActive else { return false }
        if let overrideUntil = focusSyncOverrideUntil, overrideUntil > now {
            return false
        }
        return true
    }

    // Side-effect-free check; expired timers are cleared by resumeFromPause() / handlePauseStateTransition().
    var isEffectivelyPaused: Bool {
        if isPaused { return true }
        if let until = pausedUntil, until > Date() {
            return true
        }
        return isQuietHoursActive || isFocusSyncPauseActive
    }

    var hasExpiredPauseTimer: Bool {
        guard !isPaused else { return false }
        let now = Date()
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

    var pauseStatusText: String? {
        if isPaused {
            return "⏸ 일시정지됨"
        }
        if let until = pausedUntil, until > Date() {
            return "⏸ \(toastTimeFormatter.string(from: until))까지 일시정지"
        }
        if isFocusSyncPauseActive {
            return "🌙 macOS 집중 모드"
        }
        if isQuietHoursActive {
            return "🌙 방해 금지 중"
        }
        return nil
    }

    func resumeFromPause() {
        let now = Date()
        isPaused = false
        pausedUntil = nil
        quietHoursOverrideUntil = quietHoursOption.isQuiet(at: now) ? now.addingTimeInterval(3600) : nil
        focusSyncOverrideUntil = (syncWithMacOSFocus && isMacOSFocusCurrentlyActive)
            ? now.addingTimeInterval(3600)
            : nil
    }

    func snooze(minutes: Int) {
        isPaused = false
        pausedUntil = Date().addingTimeInterval(Double(minutes) * 60.0)
    }

    var fontScale: FontScaleOption {
        get {
            guard let raw = defaults.string(forKey: Keys.fontScale),
                  let opt = FontScaleOption(rawValue: raw) else {
                return .normal
            }
            return opt
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.fontScale) }
    }

    var backdropOpacity: BackdropOpacityOption {
        get {
            guard let raw = defaults.string(forKey: Keys.backdropOpacity),
                  let opt = BackdropOpacityOption(rawValue: raw) else {
                return .normal
            }
            return opt
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.backdropOpacity) }
    }

    var autoExpireOption: AutoExpireOption {
        get {
            guard defaults.object(forKey: Keys.autoExpireMinutes) != nil else {
                return .off
            }
            return AutoExpireOption(rawValue: defaults.integer(forKey: Keys.autoExpireMinutes)) ?? .off
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.autoExpireMinutes) }
    }

    var keepHighPriorityOnAutoExpire: Bool {
        get {
            if defaults.object(forKey: Keys.keepHighPriorityOnAutoExpire) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.keepHighPriorityOnAutoExpire)
        }
        set { defaults.set(newValue, forKey: Keys.keepHighPriorityOnAutoExpire) }
    }

    var playSoundOnHighPriority: Bool {
        get { defaults.bool(forKey: Keys.playSoundOnHighPriority) }
        set { defaults.set(newValue, forKey: Keys.playSoundOnHighPriority) }
    }

    var isBoardHidden: Bool {
        get { defaults.bool(forKey: Keys.isBoardHidden) }
        set { defaults.set(newValue, forKey: Keys.isBoardHidden) }
    }

    var dimStandbyMode: Bool {
        get { defaults.bool(forKey: Keys.dimStandbyMode) }
        set { defaults.set(newValue, forKey: Keys.dimStandbyMode) }
    }

    var hideFromScreenSharing: Bool {
        get { defaults.bool(forKey: Keys.hideFromScreenSharing) }
        set { defaults.set(newValue, forKey: Keys.hideFromScreenSharing) }
    }

    var enableGlobalHotKeys: Bool {
        get {
            if defaults.object(forKey: Keys.enableGlobalHotKeys) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.enableGlobalHotKeys)
        }
        set { defaults.set(newValue, forKey: Keys.enableGlobalHotKeys) }
    }

    var useDeepLinkOnCardClick: Bool {
        get {
            if defaults.object(forKey: Keys.useDeepLinkOnCardClick) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.useDeepLinkOnCardClick)
        }
        set { defaults.set(newValue, forKey: Keys.useDeepLinkOnCardClick) }
    }
}

