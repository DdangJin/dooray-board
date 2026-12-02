import AppKit
import Carbon.HIToolbox
import Foundation
import SQLite3

// MARK: - Logging

private let logDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    df.locale = Locale(identifier: "en_US_POSIX")
    return df
}()

private let toastTimeFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "HH:mm"
    df.locale = Locale(identifier: "ko_KR")
    return df
}()

func logMessage(_ message: String) {
    let ts = logDateFormatter.string(from: Date())
    print("[\(ts)] \(message)")
    fflush(stdout)
}

private func rotateAppLogIfNeeded() {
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

private enum Constants {
    static let bundleID = "io.github.ddangjin.dooray-board"
    static let appVersion = "1.8.0"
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
}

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

// MARK: - UserNoted Watcher

private struct StatSnapshot: Equatable {
    let exists: Bool
    let mtimeSec: Int
    let mtimeNsec: Int
    let size: Int64
    let inode: UInt64

    static func capture(path: String) -> StatSnapshot {
        var st = stat()
        if stat(path, &st) != 0 {
            return StatSnapshot(exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0, inode: 0)
        }
        return StatSnapshot(
            exists: true,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size,
            inode: st.st_ino
        )
    }
}

private struct FileSignature: Equatable {
    let db: StatSnapshot
    let wal: StatSnapshot

    static func capture(dbPath: String, walPath: String) -> FileSignature {
        FileSignature(
            db: StatSnapshot.capture(path: dbPath),
            wal: StatSnapshot.capture(path: walPath)
        )
    }
}

final class UserNotedWatcher {
    private let dbDirPath: String
    private let dbPath: String
    private let walPath: String

    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.watcher", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var pollTimer: DispatchSourceTimer?

    private var lastSignature: FileSignature?
    private var lastDbInode: UInt64 = 0
    private var lastRetryDate: Date = .distantPast
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var initialized = false
    private var shouldEmitOnFirstInit = false
    private var appId: Int64?
    private var lastSeenRecId: Int64 = 0

    private let statusLock = NSLock()
    private var _status: WatcherStatus = .initializing
    private(set) var status: WatcherStatus {
        get {
            statusLock.lock()
            defer { statusLock.unlock() }
            return _status
        }
        set {
            statusLock.lock()
            let changed = (_status != newValue)
            _status = newValue
            statusLock.unlock()
            if changed {
                logMessage("[watcher] status -> \(newValue)")
                DispatchQueue.main.async { [weak self] in
                    self?.onStatusChange?(newValue)
                }
            }
        }
    }

    private(set) var latestNotification: DoorayNotification?

    var onNewNotifications: (([DoorayNotification]) -> Void)?
    var onStatusChange: ((WatcherStatus) -> Void)?

    init() {
        let home = NSHomeDirectory()
        self.dbDirPath = home + "/Library/Group Containers/group.com.apple.usernoted/db2"
        self.dbPath = self.dbDirPath + "/db"
        self.walPath = self.dbPath + "-wal"
    }

    func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.lastRetryDate = Date()
            self.checkNow(force: true)
            self.setupDirectoryWatcher()
            self.schedulePollTimerLocked()
        }
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isDisplaySleeping != sleeping else { return }
            self.isDisplaySleeping = sleeping
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
            if !sleeping {
                self.checkNow(force: false)
            }
        }
    }

    func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
        }
    }

    func stop() {
        watchQueue.sync {
            isRunning = false
            pollTimer?.cancel()
            pollTimer = nil
            if let source = dirSource {
                dirSource = nil
                dirFD = -1
                source.cancel()
            } else if dirFD >= 0 {
                close(dirFD)
                dirFD = -1
            }
        }
    }

    private func setupDirectoryWatcher() {
        guard isRunning, dirSource == nil else { return }
        let fd = open(dbDirPath, O_EVTONLY)
        guard fd >= 0 else {
            logMessage("[watcher] unable to open db2 dir for kqueue watch (errno=\(errno)); relying on timer polling")
            return
        }
        dirFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
            queue: watchQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, self.isRunning else { return }
            if let source {
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.dirSource = nil
                    self.dirFD = -1
                    source.cancel()
                    self.setupDirectoryWatcher()
                }
            }
            if !self.status.isHealthy {
                let now = Date()
                guard now.timeIntervalSince(self.lastRetryDate) >= 3.0 else { return }
                self.lastRetryDate = now
                self.checkNow(force: true)
                return
            }
            self.checkNow(force: false)
        }
        source.setCancelHandler {
            close(fd)
        }
        dirSource = source
        source.resume()
    }

    private func schedulePollTimerLocked() {
        pollTimer?.cancel()
        pollTimer = nil
        guard isRunning else { return }
        let interval: TimeInterval = isDisplaySleeping ? 3.0 : (isLowPowerMode ? 2.0 : 0.5)
        let leeway: DispatchTimeInterval = isDisplaySleeping ? .milliseconds(500) : (isLowPowerMode ? .milliseconds(250) : .milliseconds(100))
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            self?.timerTick()
        }
        pollTimer = timer
        timer.resume()
    }

    private func timerTick() {
        guard isRunning else { return }
        if !status.isHealthy {
            let now = Date()
            if now.timeIntervalSince(lastRetryDate) >= 3.0 {
                lastRetryDate = now
                checkNow(force: true)
            }
            return
        }
        if dirSource == nil {
            setupDirectoryWatcher()
        }
        checkNow(force: false)
    }

    private func checkNow(force: Bool) {
        let sig = FileSignature.capture(dbPath: dbPath, walPath: walPath)
        if sig.db.exists {
            if lastDbInode != 0 && sig.db.inode != lastDbInode {
                appId = nil
                initialized = false
                shouldEmitOnFirstInit = true
                lastSeenRecId = 0
                logMessage("[watcher] DB inode changed (\(lastDbInode) -> \(sig.db.inode)); re-resolving app_id")
            }
            lastDbInode = sig.db.inode
        }
        if !force, let lastSignature, sig == lastSignature {
            return
        }

        // Pre-check POSIX readability to distinguish TCC denial cleanly
        if access(dbPath, R_OK) != 0 {
            let err = errno
            lastSignature = nil
            if err == EPERM || err == EACCES {
                status = .permissionDenied(rc: SQLITE_CANTOPEN)
            } else {
                status = .error("DB 파일 접근 실패 (errno=\(err))")
            }
            return
        }

        var db: OpaquePointer?
        let openRC = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil)
        guard openRC == SQLITE_OK, let db else {
            let rc = openRC
            if db != nil { sqlite3_close(db) }
            lastSignature = nil
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
                status = .permissionDenied(rc: rc)
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                logMessage("[watcher] SQLite open busy/locked (rc=\(rc)), will retry")
            } else {
                status = .error("SQLite open rc=\(rc)")
            }
            return
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 500)

        // Resolve app_id if needed
        let resolvedAppId: Int64
        if let existing = appId {
            resolvedAppId = existing
        } else {
            switch queryAppId(db: db) {
            case .success(let found?):
                appId = found
                resolvedAppId = found
            case .success(nil):
                shouldEmitOnFirstInit = true
                lastSignature = sig
                status = .appNotFound
                return
            case .failure(let err):
                handleSQLiteError(err)
                return
            }
        }

        // First initialization: capture MAX(rec_id) without emitting old alerts,
        // except when recovering from .appNotFound or DB recreation during a live session.
        if !initialized {
            if shouldEmitOnFirstInit {
                lastSeenRecId = 0
                initialized = true
                shouldEmitOnFirstInit = false
                if self.dirSource == nil {
                    self.setupDirectoryWatcher()
                }
                status = .watching(appId: resolvedAppId, lastRecId: 0)
                logMessage("[watcher] DB recovered: app_id=\(resolvedAppId); emitting newly arrived notification(s)")
            } else {
                switch queryMaxRecId(db: db, appId: resolvedAppId) {
                case .success(let maxId):
                    lastSeenRecId = maxId
                    if let latest = queryLatestNotification(db: db, appId: resolvedAppId) {
                        DispatchQueue.main.async { [weak self] in
                            self?.latestNotification = latest
                        }
                    }
                    initialized = true
                    lastSignature = sig
                    if self.dirSource == nil {
                        self.setupDirectoryWatcher()
                    }
                    status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
                    logMessage("[watcher] DB access OK: app_id=\(resolvedAppId), initial lastSeenRecId=\(lastSeenRecId)")
                case .failure(let err):
                    handleSQLiteError(err)
                }
                return
            }
        }

        // Subsequent checks: guard against DB reset/compaction
        switch queryMaxRecId(db: db, appId: resolvedAppId) {
        case .success(let maxId):
            if maxId < lastSeenRecId {
                logMessage("[watcher] DB rec_id decreased (\(maxId) < \(lastSeenRecId)), resetting cursor")
                lastSeenRecId = maxId
                lastSignature = sig
                status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
                return
            }
            if maxId == lastSeenRecId {
                lastSignature = sig
                status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
                return
            }
        case .failure(let err):
            handleSQLiteError(err)
            return
        }

        switch queryNewNotifications(db: db, appId: resolvedAppId, afterRecId: lastSeenRecId) {
        case .success(let result):
            if result.highestRecId > lastSeenRecId {
                lastSeenRecId = result.highestRecId
            }
            lastSignature = sig
            status = .watching(appId: resolvedAppId, lastRecId: lastSeenRecId)
            let items = result.items
            guard !items.isEmpty else { return }

            let capped = items.count > 20 ? Array(items.suffix(20)) : items
            logMessage("[watcher] detected \(items.count) new Dooray notification(s), emitting \(capped.count)")
            DispatchQueue.main.async { [weak self] in
                if let last = capped.last {
                    self?.latestNotification = last
                }
                self?.onNewNotifications?(capped)
            }
        case .failure(let err):
            handleSQLiteError(err)
        }
    }

    private enum SQLiteQueryError: Error {
        case code(Int32, String)
    }

    private func handleSQLiteError(_ error: SQLiteQueryError) {
        lastSignature = nil
        switch error {
        case .code(let rc, let msg):
            if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
                status = .permissionDenied(rc: rc)
            } else if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                logMessage("[watcher] SQLite busy/locked (rc=\(rc)), will retry")
            } else {
                status = .error("SQLite rc=\(rc): \(msg)")
            }
        }
    }

    private func queryAppId(db: OpaquePointer) -> Result<Int64?, SQLiteQueryError> {
        let sql = "SELECT app_id FROM app WHERE identifier = ? LIMIT 1"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        Constants.doorayBundleID.withCString { cStr in
            _ = sqlite3_bind_text(stmt, 1, cStr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let stepRC = sqlite3_step(stmt)
        if stepRC == SQLITE_ROW {
            return .success(sqlite3_column_int64(stmt, 0))
        } else if stepRC == SQLITE_DONE {
            return .success(nil)
        } else {
            return .failure(.code(stepRC, String(cString: sqlite3_errmsg(db))))
        }
    }

    private func queryMaxRecId(db: OpaquePointer, appId: Int64) -> Result<Int64, SQLiteQueryError> {
        let sql = "SELECT COALESCE(MAX(rec_id), 0) FROM record WHERE app_id = ?"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, appId)
        let stepRC = sqlite3_step(stmt)
        if stepRC == SQLITE_ROW {
            return .success(sqlite3_column_int64(stmt, 0))
        } else {
            return .failure(.code(stepRC, String(cString: sqlite3_errmsg(db))))
        }
    }

    private func queryLatestNotification(db: OpaquePointer, appId: Int64) -> DoorayNotification? {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? ORDER BY rec_id DESC LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, appId)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return parseNotificationRow(stmt: stmt)
    }

    private func queryNewNotifications(
        db: OpaquePointer,
        appId: Int64,
        afterRecId: Int64
    ) -> Result<(items: [DoorayNotification], highestRecId: Int64), SQLiteQueryError> {
        let sql = "SELECT rec_id, delivered_date, data FROM record WHERE app_id = ? AND rec_id > ? ORDER BY rec_id ASC"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK, let stmt else {
            return .failure(.code(prepRC, String(cString: sqlite3_errmsg(db))))
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, appId)
        sqlite3_bind_int64(stmt, 2, afterRecId)

        var results: [DoorayNotification] = []
        var highestRecId = afterRecId
        while true {
            let stepRC = sqlite3_step(stmt)
            if stepRC == SQLITE_ROW {
                let recId = sqlite3_column_int64(stmt, 0)
                highestRecId = max(highestRecId, recId)
                if let item = parseNotificationRow(stmt: stmt) {
                    results.append(item)
                }
            } else if stepRC == SQLITE_DONE {
                break
            } else {
                return .failure(.code(stepRC, String(cString: sqlite3_errmsg(db))))
            }
        }
        return .success((items: results, highestRecId: highestRecId))
    }

    private func parseNotificationRow(stmt: OpaquePointer) -> DoorayNotification? {
        let recId = sqlite3_column_int64(stmt, 0)
        let deliveredSec = sqlite3_column_double(stmt, 1)
        let deliveredDate = deliveredSec > 0 ? Date(timeIntervalSinceReferenceDate: deliveredSec) : Date()

        guard let blobPtr = sqlite3_column_blob(stmt, 2) else {
            return nil
        }
        let blobLen = Int(sqlite3_column_bytes(stmt, 2))
        guard blobLen > 0 else { return nil }
        let data = Data(bytes: blobPtr, count: blobLen)

        do {
            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let req = plist["req"] as? [String: Any] else {
                return nil
            }
            let rawTitle = (req["titl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawTitle?.isEmpty == false) ? rawTitle! : "Dooray Messenger"
            let rawSubtitle = (req["subt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let subtitle = (rawSubtitle?.isEmpty == false) ? rawSubtitle : nil
            let body = (req["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            return DoorayNotification(
                recId: recId,
                title: title,
                subtitle: subtitle,
                body: body,
                deliveredDate: deliveredDate,
                isTest: false
            )
        } catch {
            logMessage("[watcher] plist parse failed for rec_id=\(recId): \(error)")
            return nil
        }
    }
}

// MARK: - Dooray Deep Link Resolver

enum DoorayDeepLinkResolver {
    private static let domainLock = NSLock()
    private static var cachedDomain: String?

    static func sanitizeDomain(_ raw: String?) -> String? {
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

    static func resolveDomain() -> String? {
        domainLock.lock()
        if let cached = cachedDomain, !cached.isEmpty {
            domainLock.unlock()
            return cached
        }
        domainLock.unlock()

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: Constants.doorayConfigPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let domains = obj["tenantDomains"] as? [[String: Any]] else {
            return nil
        }

        let resolved: String?
        if let def = domains.first(where: { ($0["default"] as? Bool) == true }),
           let cleaned = sanitizeDomain(def["domain"] as? String) {
            resolved = cleaned
        } else if let first = domains.first,
                  let cleaned = sanitizeDomain(first["domain"] as? String) {
            resolved = cleaned
        } else {
            resolved = nil
        }

        if let resolved, !resolved.isEmpty {
            domainLock.lock()
            cachedDomain = resolved
            domainLock.unlock()
        }
        return resolved
    }

    static var apiHost: String? { resolveDomain() }

    static func isStrictAsciiDigits(_ value: String?) -> Bool {
        guard let value, !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    static func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        guard let domain = resolveDomain(), !domain.isEmpty,
              isStrictAsciiDigits(channelId), let chId = channelId,
              isStrictAsciiDigits(memberId), let memId = memberId else {
            return nil
        }
        return URL(string: "dooray-messenger-pubo://\(domain)/messenger/channel/\(chId)?memberId=\(memId)")
    }
}

// MARK: - Dooray Messenger Log Watcher (Read-Sync)

final class DoorayLogWatcher {
    private enum PendingBlock {
        case tenantData
        case countStore
    }

    private let logDirPath = Constants.doorayLogDirPath
    private let logFilePath = Constants.doorayLogFilePath
    private let watchQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.dooraylog", qos: .utility)

    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var pollTimer: DispatchSourceTimer?

    private var currentInode: UInt64 = 0
    private var currentOffset: UInt64 = 0
    private var lastLogStat: StatSnapshot?
    private var isRunning = false
    private var isDisplaySleeping = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var partialDataBuffer = Data()
    private var pendingBlock: PendingBlock?

    private let mapLock = NSLock()
    private var titleToChannelId: [String: String] = [:]
    private var channelIdToTitles: [String: Set<String>] = [:]
    private var titleLastSeenAt: [String: Date] = [:]
    private var lastReadAtByChannel: [String: Date] = [:]
    private var lastAllReadAt: Date?
    private var currentActiveChannelId: String?
    private var currentUnreadCount: Int?

    var onChannelMappingDiscovered: ((_ title: String, _ channelId: String) -> Void)?
    var onChannelRead: ((_ channelId: String, _ titles: Set<String>) -> Void)?
    var onAllRead: (() -> Void)?

    func start() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.seedFromExistingLog()
            self.setupDirectoryWatcher()
            self.schedulePollTimerLocked()
        }
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isDisplaySleeping != sleeping else { return }
            self.isDisplaySleeping = sleeping
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
            if !sleeping {
                self.readNewBytes(emitEvents: true)
            }
        }
    }

    func setLowPowerMode(_ enabled: Bool) {
        watchQueue.async { [weak self] in
            guard let self, self.isLowPowerMode != enabled else { return }
            self.isLowPowerMode = enabled
            guard self.isRunning else { return }
            self.schedulePollTimerLocked()
        }
    }

    func stop() {
        watchQueue.sync {
            isRunning = false
            pollTimer?.cancel()
            pollTimer = nil
            if let source = dirSource {
                dirSource = nil
                dirFD = -1
                source.cancel()
            } else if dirFD >= 0 {
                close(dirFD)
                dirFD = -1
            }
        }
    }

    func lookupChannelId(forTitle title: String) -> String? {
        mapLock.lock()
        defer { mapLock.unlock() }
        return titleToChannelId[title]
    }

    func isAlreadyRead(channelId: String?, title: String, deliveredDate: Date) -> Bool {
        mapLock.lock()
        let allRead = lastAllReadAt
        let resolvedChId = (channelId?.isEmpty == false) ? channelId : titleToChannelId[title]
        let channelRead = resolvedChId.flatMap { lastReadAtByChannel[$0] }
        mapLock.unlock()

        if let allRead, deliveredDate <= allRead.addingTimeInterval(1.5) {
            return true
        }
        if let channelRead, deliveredDate <= channelRead.addingTimeInterval(1.5) {
            return true
        }
        return false
    }

    func recordSimulatedRead(channelId: String?) {
        let now = Date()
        mapLock.lock()
        if let chId = channelId, !chId.isEmpty {
            lastReadAtByChannel[chId] = now
        } else {
            lastAllReadAt = now
        }
        mapLock.unlock()
    }

    private func titlesForChannel(_ channelId: String) -> Set<String> {
        mapLock.lock()
        defer { mapLock.unlock() }
        return channelIdToTitles[channelId] ?? []
    }

    private func pruneMappingsLocked(limit: Int = 500) {
        guard titleToChannelId.count > limit else { return }
        let sortedOldestFirst = titleToChannelId.keys.sorted { lhs, rhs in
            if lhs == "Dooray! News" { return false }
            if rhs == "Dooray! News" { return true }
            let lDate = titleLastSeenAt[lhs] ?? Date.distantPast
            let rDate = titleLastSeenAt[rhs] ?? Date.distantPast
            if lDate != rDate { return lDate < rDate }
            return lhs < rhs
        }
        let excess = titleToChannelId.count - limit
        for key in sortedOldestFirst.prefix(excess) {
            if let chId = titleToChannelId.removeValue(forKey: key) {
                channelIdToTitles[chId]?.remove(key)
                if channelIdToTitles[chId]?.isEmpty == true {
                    channelIdToTitles.removeValue(forKey: chId)
                }
            }
            titleLastSeenAt.removeValue(forKey: key)
        }
    }

    private func recordMapping(title: String, channelId: String, persist: Bool) {
        mapLock.lock()
        let prev = titleToChannelId[title]
        let changed = (prev != channelId)
        if let prev, prev != channelId {
            channelIdToTitles[prev]?.remove(title)
            if channelIdToTitles[prev]?.isEmpty == true {
                channelIdToTitles.removeValue(forKey: prev)
            }
        }
        titleToChannelId[title] = channelId
        channelIdToTitles[channelId, default: []].insert(title)
        titleLastSeenAt[title] = Date()
        pruneMappingsLocked(limit: 500)
        let snapshot = (persist && changed) ? titleToChannelId : nil
        mapLock.unlock()

        if let snapshot {
            Preferences.shared.cachedTitleToChannelId = snapshot
        }
    }

    private func recordChannelReadTime(_ channelId: String, at date: Date = Date()) {
        mapLock.lock()
        lastReadAtByChannel[channelId] = date
        if lastReadAtByChannel.count > 200 {
            let staleCutoff = date.addingTimeInterval(-43200)
            lastReadAtByChannel = lastReadAtByChannel.filter { $0.value >= staleCutoff }
        }
        mapLock.unlock()
    }

    private func recordAllReadTime(at date: Date = Date()) {
        mapLock.lock()
        lastAllReadAt = date
        mapLock.unlock()
    }

    private func seedFromExistingLog() {
        // 1. Seed from persisted UserDefaults cache
        let cached = Preferences.shared.cachedTitleToChannelId
        if !cached.isEmpty {
            mapLock.lock()
            for (t, ch) in cached {
                titleToChannelId[t] = ch
                channelIdToTitles[ch, default: []].insert(t)
                titleLastSeenAt[t] = Date.distantPast
            }
            pruneMappingsLocked(limit: 500)
            mapLock.unlock()
        }

        // 2. Seed from the newest rotated daily log file (YYYY-MM-DD.log) if present
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: logDirPath) {
            let dailyLogs = entries.filter { name in
                name.count == 14 && name.hasSuffix(".log") &&
                name.range(of: #"^\d{4}-\d{2}-\d{2}\.log$"#, options: .regularExpression) != nil
            }.sorted(by: >)
            if let latestRotated = dailyLogs.first {
                let rotatedPath = logDirPath + "/" + latestRotated
                seedStaticFile(atPath: rotatedPath)
            }
        }

        // 3. Seed from current log.log and position cursor at EOF
        if FileManager.default.fileExists(atPath: logFilePath) {
            currentInode = 0
            currentOffset = 0
            partialDataBuffer.removeAll(keepingCapacity: false)
            pendingBlock = nil
            readNewBytes(emitEvents: false)
        } else {
            logMessage("[dooray-log] log.log not present yet; waiting")
        }

        mapLock.lock()
        pruneMappingsLocked(limit: 500)
        let snapshot = titleToChannelId
        let titleCount = snapshot.count
        mapLock.unlock()
        Preferences.shared.cachedTitleToChannelId = snapshot

        let activeStr = currentActiveChannelId ?? "nil"
        let unreadStr = currentUnreadCount.map(String.init) ?? "nil"
        logMessage("[dooray-log] seeded: titles=\(titleCount) (incl. cache+rotated), activeChannel=\(activeStr), unread=\(unreadStr), offset=\(currentOffset)")
    }

    private func seedStaticFile(atPath path: String) {
        guard let fh = FileHandle(forReadingAtPath: path),
              let data = try? fh.readToEnd(), !data.isEmpty else {
            return
        }
        try? fh.close()
        let text = String(decoding: data, as: UTF8.self)
        pendingBlock = nil
        for rawLine in text.components(separatedBy: "\n") {
            processLine(rawLine, emitEvents: false)
        }
        pendingBlock = nil
    }

    private func setupDirectoryWatcher() {
        guard isRunning, dirSource == nil else { return }
        let fd = open(logDirPath, O_EVTONLY)
        guard fd >= 0 else {
            logMessage("[dooray-log] unable to open Dooray log dir (errno=\(errno)); relying on timer polling")
            return
        }
        dirFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
            queue: watchQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, self.isRunning else { return }
            if let source {
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.dirSource = nil
                    self.dirFD = -1
                    source.cancel()
                    self.setupDirectoryWatcher()
                }
            }
            self.readNewBytes(emitEvents: true)
        }
        source.setCancelHandler {
            close(fd)
        }
        dirSource = source
        source.resume()
    }

    private func schedulePollTimerLocked() {
        pollTimer?.cancel()
        pollTimer = nil
        guard isRunning else { return }
        let interval: TimeInterval = isDisplaySleeping ? 3.0 : (isLowPowerMode ? 2.0 : 0.5)
        let leeway: DispatchTimeInterval = isDisplaySleeping ? .milliseconds(500) : (isLowPowerMode ? .milliseconds(250) : .milliseconds(100))
        let timer = DispatchSource.makeTimerSource(queue: watchQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        timer.setEventHandler { [weak self] in
            self?.readNewBytes(emitEvents: true)
        }
        pollTimer = timer
        timer.resume()
    }

    private func readNewBytes(emitEvents: Bool) {
        if emitEvents {
            guard isRunning else { return }
            if dirSource == nil {
                setupDirectoryWatcher()
            }
        }
        let preStat = StatSnapshot.capture(path: logFilePath)
        guard preStat.exists else {
            lastLogStat = preStat
            return
        }
        if emitEvents, let prevStat = lastLogStat, prevStat == preStat, currentOffset > 0 {
            return
        }

        guard let fh = FileHandle(forReadingAtPath: logFilePath) else { return }
        defer { try? fh.close() }

        var st = stat()
        guard fstat(fh.fileDescriptor, &st) == 0 else { return }
        let fileSize = UInt64(max(0, st.st_size))

        if currentInode != 0 && (st.st_ino != currentInode || fileSize < currentOffset) {
            currentInode = st.st_ino
            currentOffset = 0
            partialDataBuffer.removeAll(keepingCapacity: false)
            pendingBlock = nil
            if emitEvents {
                logMessage("[dooray-log] rotation detected, resetting offset to 0")
            }
        } else if currentInode == 0 {
            currentInode = st.st_ino
        }

        let fstatSnapshot = StatSnapshot(
            exists: true,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: Int64(currentOffset),
            inode: currentInode
        )

        guard fileSize > currentOffset else {
            lastLogStat = fstatSnapshot
            return
        }

        do {
            try fh.seek(toOffset: currentOffset)
            let data = try fh.readToEnd() ?? Data()
            guard !data.isEmpty else {
                lastLogStat = fstatSnapshot
                return
            }
            currentOffset += UInt64(data.count)
            lastLogStat = StatSnapshot(
                exists: true,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec,
                size: Int64(currentOffset),
                inode: currentInode
            )

            partialDataBuffer.append(data)
            let newlineByte: UInt8 = 0x0A
            var lineStart = partialDataBuffer.startIndex
            while let nlIdx = partialDataBuffer[lineStart...].firstIndex(of: newlineByte) {
                let lineData = partialDataBuffer[lineStart..<nlIdx]
                let line = String(decoding: lineData, as: UTF8.self)
                processLine(line, emitEvents: emitEvents)
                lineStart = partialDataBuffer.index(after: nlIdx)
            }
            if lineStart < partialDataBuffer.endIndex {
                let remaining = Data(partialDataBuffer[lineStart...])
                partialDataBuffer = remaining.count > 1_048_576 ? Data() : remaining
            } else {
                partialDataBuffer.removeAll(keepingCapacity: true)
            }
        } catch {
            if emitEvents {
                logMessage("[dooray-log] read error: \(error)")
            }
        }
    }

    private func processLine(_ rawLine: String, emitEvents: Bool) {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))

        if let block = pendingBlock {
            pendingBlock = nil
            var handled = false
            switch block {
            case .tenantData:
                if let range = line.range(of: " -> ") {
                    handled = true
                    let lhsRaw = String(line[..<range.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let lhsUnquoted = lhsRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let rhsRaw = String(line[range.upperBound...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let unquoted = rhsRaw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    if DoorayDeepLinkResolver.isStrictAsciiDigits(unquoted) {
                        currentActiveChannelId = unquoted
                        if emitEvents {
                            recordChannelReadTime(unquoted)
                            let titles = titlesForChannel(unquoted)
                            logMessage("[dooray-log] channel opened -> \(unquoted)")
                            DispatchQueue.main.async { [weak self] in
                                self?.onChannelRead?(unquoted, titles)
                            }
                        }
                    } else if DoorayDeepLinkResolver.isStrictAsciiDigits(lhsUnquoted)
                                && (unquoted.isEmpty || unquoted == "null" || unquoted == "undefined") {
                        currentActiveChannelId = nil
                    }
                }

            case .countStore:
                if let range = line.range(of: " -> ") {
                    let lhsStr = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let rhsStr = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let oldCount = Int(lhsStr), let newCount = Int(rhsStr) {
                        handled = true
                        currentUnreadCount = newCount
                        if emitEvents {
                            if newCount == 0 && oldCount > 0 {
                                recordAllReadTime()
                                logMessage("[dooray-log] unread count 0 -> allRead")
                                DispatchQueue.main.async { [weak self] in
                                    self?.onAllRead?()
                                }
                            } else if newCount < oldCount, let active = currentActiveChannelId {
                                recordChannelReadTime(active)
                                let titles = titlesForChannel(active)
                                logMessage("[dooray-log] unread decreased (\(oldCount)->\(newCount)) on active channel \(active)")
                                DispatchQueue.main.async { [weak self] in
                                    self?.onChannelRead?(active, titles)
                                }
                            }
                        }
                    }
                }
            }
            if handled {
                return
            }
        }

        if line.contains("TenantDataStore.data :: Set") {
            pendingBlock = .tenantData
            return
        }

        if line.contains("CountStore.data :: Set") {
            pendingBlock = .countStore
            return
        }

        if let markerRange = line.range(of: "노티 :: {") {
            let jsonStart = line.index(before: markerRange.upperBound)
            let jsonSlice = String(line[jsonStart...])
            guard let jsonData = jsonSlice.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let channelId = obj["channelId"] as? String, !channelId.isEmpty,
                  let rawTitle = obj["title"] as? String else {
                return
            }
            let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return }

            recordMapping(title: title, channelId: channelId, persist: emitEvents)
            if emitEvents {
                DispatchQueue.main.async { [weak self] in
                    self?.onChannelMappingDiscovered?(title, channelId)
                }
            }
        }
    }
}

final class FocusModeWatcher {
    enum FocusReadResult {
        case active(earliestEndDate: Date?)
        case inactive
        case noAccess
        case transientParseError
    }

    private let focusQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.focus", qos: .utility)
    private var dirSource: DispatchSourceFileSystemObject?
    private var dirFD: Int32 = -1
    private var expiryTimer: DispatchSourceTimer?
    private var parseRetryWorkItem: DispatchWorkItem?
    private var isRunning = false
    private var hasConfirmedInitialState = false
    private let stateLock = NSLock()
    private var _isFocusActive = false

    var isFocusActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isFocusActive
    }

    var onFocusStateChanged: ((Bool) -> Void)?

    static func parseAssertionsData(_ data: Data, now: Date = Date()) -> FocusReadResult {
        let nowRef = now.timeIntervalSinceReferenceDate
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .transientParseError
        }
        let dataArr = json["data"] as? [[String: Any]] ?? []
        var active = false
        var earliestEndRef: Double?
        for entry in dataArr {
            guard let records = entry["storeAssertionRecords"] as? [[String: Any]] else { continue }
            for rec in records {
                let details = rec["assertionDetails"] as? [String: Any]
                if let endNum = details?["assertionDetailsUserVisibleEndDate"] as? NSNumber {
                    let endRef = endNum.doubleValue
                    if endRef > nowRef {
                        active = true
                        if earliestEndRef == nil || endRef < earliestEndRef! {
                            earliestEndRef = endRef
                        }
                    }
                } else {
                    active = true
                }
            }
        }
        guard active else { return .inactive }
        return .active(earliestEndDate: earliestEndRef.map { Date(timeIntervalSinceReferenceDate: $0) })
    }

    static func readCurrentFocusState() -> FocusReadResult {
        let url = URL(fileURLWithPath: Constants.dndAssertionsPath)
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let err as NSError {
            if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError)
                || (err.domain == NSPOSIXErrorDomain && err.code == Int(ENOENT)) {
                return .inactive
            }
            if (err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError)
                || (err.domain == NSPOSIXErrorDomain && (err.code == Int(EPERM) || err.code == Int(EACCES))) {
                return .noAccess
            }
            return .transientParseError
        }
        return parseAssertionsData(data)
    }

    func start() {
        focusQueue.async { [weak self] in
            guard let self else { return }
            self.isRunning = true
            self.checkNowLocked()
            self.setupDirectoryWatcher()
        }
    }

    func stop() {
        focusQueue.sync {
            isRunning = false
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            expiryTimer?.cancel()
            expiryTimer = nil
            if let source = dirSource {
                dirSource = nil
                dirFD = -1
                source.cancel()
            } else if dirFD >= 0 {
                close(dirFD)
                dirFD = -1
            }
        }
    }

    func checkNow() {
        focusQueue.async { [weak self] in
            self?.checkNowLocked()
        }
    }

    private func setupDirectoryWatcher() {
        guard isRunning, dirSource == nil else { return }
        let fd = open(Constants.dndDirPath, O_EVTONLY)
        guard fd >= 0 else { return }
        dirFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
            queue: focusQueue
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, self.isRunning else { return }
            if let source {
                let flags = source.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.dirSource = nil
                    self.dirFD = -1
                    source.cancel()
                    self.setupDirectoryWatcher()
                }
            }
            self.checkNowLocked()
        }
        source.setCancelHandler {
            close(fd)
        }
        dirSource = source
        source.resume()
    }

    private func scheduleExpiryTimerLocked(for endDate: Date?) {
        expiryTimer?.cancel()
        expiryTimer = nil
        guard isRunning, let endDate else { return }
        let delay = max(0.2, endDate.timeIntervalSinceNow + 0.5)
        let timer = DispatchSource.makeTimerSource(queue: focusQueue)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.checkNowLocked()
        }
        expiryTimer = timer
        timer.resume()
    }

    private func checkNowLocked(allowRetry: Bool = true) {
        guard isRunning else { return }
        if dirSource == nil {
            setupDirectoryWatcher()
        }
        let state = Self.readCurrentFocusState()
        let active: Bool
        var confirmedRead = false
        switch state {
        case .active(let earliestEndDate):
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            scheduleExpiryTimerLocked(for: earliestEndDate)
            active = true
            confirmedRead = true
        case .inactive:
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            scheduleExpiryTimerLocked(for: nil)
            active = false
            confirmedRead = true
        case .noAccess:
            parseRetryWorkItem?.cancel()
            parseRetryWorkItem = nil
            scheduleExpiryTimerLocked(for: nil)
            active = false
        case .transientParseError:
            if allowRetry && parseRetryWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.isRunning else { return }
                    self.parseRetryWorkItem = nil
                    self.checkNowLocked(allowRetry: false)
                }
                parseRetryWorkItem = item
                focusQueue.asyncAfter(deadline: .now() + 0.25, execute: item)
            }
            return
        }

        let isFirstConfirmedInactive = confirmedRead && !hasConfirmedInitialState && !active
        if confirmedRead {
            hasConfirmedInitialState = true
        }

        stateLock.lock()
        let changed = (_isFocusActive != active)
        _isFocusActive = active
        stateLock.unlock()

        if changed {
            logMessage("[focus] macOS Focus state -> \(active ? "ON" : "OFF")")
        }
        if changed || isFirstConfirmedInactive {
            DispatchQueue.main.async { [weak self] in
                self?.onFocusStateChanged?(active)
            }
        }
    }
}

final class GlobalHotKeyManager {
    private static let signature: OSType = 0x4442_484B // 'DBHK'
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var eventHandler: EventHandlerRef?

    var onToggleHideBoard: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onClearBoard: (() -> Void)?
    var onUndoDismissed: (() -> Void)?
    var onOpenTopPriorityRoom: (() -> Void)?

    deinit {
        unregisterAll()
    }

    func registerAll() {
        unregisterAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, theEvent, userData -> OSStatus in
                guard let userData, let theEvent else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    theEvent,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == GlobalHotKeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                let id = hotKeyID.id
                DispatchQueue.main.async {
                    manager.handleHotKey(id: id)
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandler
        )
        guard installStatus == noErr else {
            logMessage("[hotkey] failed to install Carbon event handler: \(installStatus)")
            return
        }

        let modifiers = UInt32(cmdKey | optionKey | controlKey)
        let mappings: [(id: UInt32, keyCode: UInt32)] = [
            (1, UInt32(kVK_ANSI_B)),
            (2, UInt32(kVK_ANSI_P)),
            (3, UInt32(kVK_ANSI_C)),
            (4, UInt32(kVK_ANSI_Z)),
            (5, UInt32(kVK_ANSI_O)),
        ]
        var registeredCount = 0
        for entry in mappings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: GlobalHotKeyManager.signature, id: entry.id)
            let status = RegisterEventHotKey(
                entry.keyCode,
                modifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
                registeredCount += 1
            } else {
                logMessage("[hotkey] could not register hotkey id=\(entry.id) (status=\(status))")
            }
        }
        if registeredCount == 0 {
            unregisterAll()
            logMessage("[hotkey] no global hotkeys could be registered; removed handler")
            return
        }
        logMessage("[hotkey] registered \(registeredCount)/\(mappings.count) global hotkeys (Ctrl+Opt+Cmd+B/P/C/Z/O)")
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func handleHotKey(id: UInt32) {
        guard !hotKeyRefs.isEmpty, Preferences.shared.enableGlobalHotKeys else { return }
        switch id {
        case 1: onToggleHideBoard?()
        case 2: onTogglePause?()
        case 3: onClearBoard?()
        case 4: onUndoDismissed?()
        case 5: onOpenTopPriorityRoom?()
        default: break
        }
    }
}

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
    private let enrichQueue = DispatchQueue(label: "io.github.ddangjin.dooray-board.enrich", qos: .utility)
    private let cookieLock = NSLock()
    private let redirectDelegate = NoRedirectSessionDelegate()
    private let session: URLSession
    private var cachedCookie: (value: String, fetchedAt: Date)?
    private let cookieCacheTTL: TimeInterval = 60.0
    private var inFlightIds: Set<UUID> = []
    private var attemptedIds: [UUID] = []
    private var attemptedIdSet: Set<UUID> = []
    private let maxAttemptedHistory = 300

    init() {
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

    static func candidateCookieHosts(for rawHost: String? = DoorayDeepLinkResolver.apiHost) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func appendHost(_ h: String) {
            if !h.isEmpty && seen.insert(h).inserted {
                result.append(h)
            }
        }
        if let host = rawHost?.lowercased(), !host.isEmpty {
            appendHost(".\(host)")
            appendHost(host)
            let sharedTenantRoots: Set<String> = ["dooray.com", "gov-dooray.com"]
            let parts = host.split(separator: ".").map(String.init)
            if parts.count >= 3 {
                let parent2 = parts.suffix(2).joined(separator: ".")
                if !sharedTenantRoots.contains(parent2) {
                    appendHost(".\(parent2)")
                }
            }
            if parts.count >= 4 {
                let parent3 = parts.suffix(3).joined(separator: ".")
                if !sharedTenantRoots.contains(parent3) {
                    appendHost(".\(parent3)")
                }
            }
        }
        return result
    }

    // Security invariant: never log, print, or persist the SESSION cookie value.
    private func readSessionCookie() -> String? {
        let hosts = Self.candidateCookieHosts()
        guard !hosts.isEmpty else { return nil }

        cookieLock.lock()
        if let cached = cachedCookie, Date().timeIntervalSince(cached.fetchedAt) < cookieCacheTTL {
            let val = cached.value
            cookieLock.unlock()
            return val
        }
        cookieLock.unlock()

        let dbPath = Constants.doorayCookieDBPath
        guard FileManager.default.fileExists(atPath: dbPath) else {
            return nil
        }

        var srcDb: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &srcDb, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let srcDb else {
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

        let placeholders = Array(repeating: "?", count: hosts.count).joined(separator: ", ")
        let sql = """
            SELECT value FROM cookies
            WHERE host_key IN (\(placeholders)) AND name = 'SESSION' AND value != ''
            ORDER BY last_access_utc DESC, creation_utc DESC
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

        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        let value = String(cString: cStr)
        guard !value.isEmpty else { return nil }

        cookieLock.lock()
        cachedCookie = (value: value, fetchedAt: Date())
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

    private func extractAttachment(from log: [String: Any]) -> NotificationAttachment? {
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

    private func matchAttachment(in logs: [[String: Any]], for notification: DoorayNotification) -> NotificationAttachment? {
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

// MARK: - Shared Interactive Controls & Toast Card UI

final class PillActionButton: NSView {
    private let stack = NSStackView()
    private let leadingImageView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let trailingImageView = NSImageView()

    private let baseAlpha: CGFloat
    private let hoverAlpha: CGFloat
    private let borderAlpha: CGFloat
    private let buttonFontSize: CGFloat
    private let buttonIconSize: CGFloat
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateColors() }
    }
    private var isPressed = false {
        didSet { updateColors() }
    }

    var onTap: (() -> Void)?

    init(
        title: String? = nil,
        leadingSymbol: String? = nil,
        trailingSymbol: String? = nil,
        fontSize: CGFloat = 11.5,
        iconSize: CGFloat = 12,
        height: CGFloat = 26,
        horizontalPadding: CGFloat = 10,
        cornerRadius: CGFloat = 8,
        baseAlpha: CGFloat = 0.16,
        hoverAlpha: CGFloat = 0.28,
        borderAlpha: CGFloat = 0.28,
        toolTip: String? = nil,
        onTap: (() -> Void)? = nil
    ) {
        self.baseAlpha = baseAlpha
        self.hoverAlpha = hoverAlpha
        self.borderAlpha = borderAlpha
        self.buttonFontSize = fontSize
        self.buttonIconSize = iconSize
        self.onTap = onTap
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.borderWidth = 1.0
        layer?.masksToBounds = true
        self.toolTip = toolTip

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        addSubview(stack)

        if let leadingSymbol, let img = NSImage(systemSymbolName: leadingSymbol, accessibilityDescription: title) {
            let cfg = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .semibold)
            leadingImageView.image = img.withSymbolConfiguration(cfg) ?? img
            leadingImageView.contentTintColor = NSColor.white.withAlphaComponent(0.95)
            leadingImageView.translatesAutoresizingMaskIntoConstraints = false
            leadingImageView.setContentHuggingPriority(.required, for: .horizontal)
            leadingImageView.setContentCompressionResistancePriority(.required, for: .horizontal)
            stack.addArrangedSubview(leadingImageView)
        }

        titleLabel.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        if let title, !title.isEmpty {
            titleLabel.stringValue = title
            titleLabel.isHidden = false
        } else {
            titleLabel.isHidden = true
        }
        stack.addArrangedSubview(titleLabel)
        stack.detachesHiddenViews = true

        if let trailingSymbol, let img = NSImage(systemSymbolName: trailingSymbol, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: max(9, iconSize - 2), weight: .bold)
            trailingImageView.image = img.withSymbolConfiguration(cfg) ?? img
            trailingImageView.contentTintColor = NSColor.white.withAlphaComponent(0.85)
            trailingImageView.translatesAutoresizingMaskIntoConstraints = false
            trailingImageView.setContentHuggingPriority(.required, for: .horizontal)
            trailingImageView.setContentCompressionResistancePriority(.required, for: .horizontal)
            stack.addArrangedSubview(trailingImageView)
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPadding),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail
        updateColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ text: String?, toolTip: String? = nil) {
        if let text, !text.isEmpty {
            titleLabel.stringValue = text
            titleLabel.isHidden = false
        } else {
            titleLabel.stringValue = ""
            titleLabel.isHidden = true
        }
        if let toolTip {
            self.toolTip = toolTip
        }
    }

    func setLeadingSymbol(_ symbolName: String) {
        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: buttonIconSize, weight: .semibold)
            leadingImageView.image = img.withSymbolConfiguration(cfg) ?? img
        }
    }

    func syncHoverFromCursor() {
        guard let win = window else {
            if isHovered { isHovered = false }
            return
        }
        let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        let localPt = convert(winPt, from: nil)
        let inside = visibleRect.contains(localPt)
        if isHovered != inside {
            isHovered = inside
        }
    }

    private func updateColors() {
        let bgAlpha: CGFloat
        if isPressed {
            bgAlpha = min(1.0, max(hoverAlpha, baseAlpha) + 0.12)
        } else {
            bgAlpha = isHovered ? hoverAlpha : baseAlpha
        }
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(
            (isHovered || isPressed) ? min(1.0, borderAlpha + 0.16) : borderAlpha
        ).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
        isPressed = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? {
        let text = titleLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let digitsOnly = !text.isEmpty && text.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
        if text.isEmpty || digitsOnly {
            return toolTip ?? (text.isEmpty ? nil : text)
        }
        return text
    }
    override func accessibilityHelp() -> String? { toolTip }
    override func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onTap?()
        }
    }
}

private final class ClickableAttachmentBox: NSView {
    private let isPrimary: Bool
    private var trackingArea: NSTrackingArea?
    var accessibilitySummary: String?
    private var isHovered = false {
        didSet { updateAppearance() }
    }

    var onTap: (() -> Void)? {
        didSet {
            if onTap == nil {
                isHovered = false
            }
            window?.invalidateCursorRects(for: self)
            updateAppearance()
        }
    }

    init(isPrimary: Bool) {
        self.isPrimary = isPrimary
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        let canOpen = (onTap != nil)
        layer?.backgroundColor = NSColor.white.withAlphaComponent(
            (canOpen && isHovered) ? 0.14 : (isPrimary ? 0.08 : 0.05)
        ).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = (canOpen && isHovered)
            ? NSColor.systemBlue.withAlphaComponent(0.65).cgColor
            : NSColor.white.withAlphaComponent(0.10).cgColor
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { onTap != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { onTap != nil ? .link : nil }
    override func accessibilityLabel() -> String? { accessibilitySummary ?? toolTip }
    override func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onTap != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if onTap != nil, let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func syncHoverFromCursor() {
        var inside = false
        if onTap != nil, let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
        }
        if isHovered != inside {
            isHovered = inside
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if onTap != nil { isHovered = true }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        if onTap == nil {
            super.mouseDown(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let onTap {
            let pt = convert(event.locationInWindow, from: nil)
            if bounds.contains(pt) {
                onTap()
            }
            return
        }
        super.mouseUp(with: event)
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

final class ToastCardView: NSView {
    var onActivate: (() -> Void)?
    var onDismiss: (() -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var accessibilitySummary: String?

    private var trackingArea: NSTrackingArea?
    private var isCursorInside = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isCursorInside != inside {
            isCursorInside = inside
            onHoverChanged?(inside)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isCursorInside = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isCursorInside = false
        onHoverChanged?(false)
    }

    override func viewDidHide() {
        super.viewDidHide()
        if isCursorInside {
            isCursorInside = false
            onHoverChanged?(false)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { accessibilitySummary ?? toolTip ?? "두레이 알림 배너" }
    override func accessibilityPerformPress() -> Bool {
        guard let onActivate else { return false }
        onActivate()
        return true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onActivate?()
        }
    }

    override func rightMouseDown(with event: NSEvent) {}

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismiss?()
        }
    }
}

final class ToastPanel: NSPanel {
    var notification: DoorayNotification
    var cardSize: NSSize
    private var dismissTimer: Timer?
    private weak var copyButton: PillActionButton?
    private var copyFeedbackWorkItem: DispatchWorkItem?
    private var isHovered = false
    private var isClosing = false

    deinit {
        dismissTimer?.invalidate()
        copyFeedbackWorkItem?.cancel()
    }

    var onDismissRequested: ((ToastPanel) -> Void)?
    var onActivateRequested: ((ToastPanel) -> Void)?
    var onOpenAttachmentLinkRequested: ((ToastPanel, URL) -> Void)?

    private static let cardWidth: CGFloat = 360
    private static let minCardHeight: CGFloat = 78
    private static let maxCardHeight: CGFloat = 224

    private static let doorayIcon: NSImage = {
        let icon: NSImage
        if FileManager.default.fileExists(atPath: Constants.doorayAppPath) {
            icon = NSWorkspace.shared.icon(forFile: Constants.doorayAppPath)
        } else {
            icon = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "Dooray") ?? NSImage()
        }
        icon.size = NSSize(width: 38, height: 38)
        return icon
    }()

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(notification: DoorayNotification) {
        self.notification = notification
        let calculatedHeight = ToastPanel.measureHeight(for: notification)
        self.cardSize = NSSize(width: ToastPanel.cardWidth, height: calculatedHeight)

        super.init(
            contentRect: NSRect(origin: .zero, size: self.cardSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.isFloatingPanel = true
        self.appearance = NSAppearance(named: .darkAqua)
        self.sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
        self.level = .statusBar
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.isMovable = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false

        buildUI()
    }

    func updateSharingType() {
        sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
    }

    private static func displayBodyText(for notification: DoorayNotification) -> String {
        if let sender = notification.sender, !sender.isEmpty {
            return notification.cleanBody.isEmpty ? sender : "\(sender): \(notification.cleanBody)"
        }
        return notification.cleanBody
    }

    private static func formattedAttachmentTitle(for att: NotificationAttachment, linkURL: URL?) -> String? {
        let extraSuffix = att.extraCount > 0 ? " (+\(att.extraCount)개 첨부)" : ""
        if let attTitle = att.title, !attTitle.isEmpty {
            return (linkURL != nil ? "\(attTitle) ↗" : attTitle) + extraSuffix
        }
        if linkURL != nil {
            return "링크 열기 ↗" + extraSuffix
        }
        if att.extraCount > 0 {
            return "첨부 +\(att.extraCount)개"
        }
        return nil
    }

    private static func measureHeight(for notification: DoorayNotification) -> CGFloat {
        let textWidth = cardWidth - 14 - 38 - 12 - 14
        var contentHeight: CGFloat = 14 + 20 // top padding + title row

        if let subtitle = notification.subtitle, !subtitle.isEmpty {
            contentHeight += 2 + 16
        }

        let bodyText = displayBodyText(for: notification)
        if !bodyText.isEmpty {
            let bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)
            let rect = (bodyText as NSString).boundingRect(
                with: NSSize(width: textWidth, height: 60),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: bodyFont]
            )
            let lineHeight: CGFloat = 17
            let clampedBodyHeight = min(ceil(rect.height), lineHeight * 3)
            contentHeight += 4 + max(lineHeight, clampedBodyHeight)
        }

        if let att = notification.attachment, att.hasContent {
            var attHeight: CGFloat = 12
            let linkURL = att.validLinkURL
            if let displayAttTitle = formattedAttachmentTitle(for: att, linkURL: linkURL) {
                let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
                let rect = (displayAttTitle as NSString).boundingRect(
                    with: NSSize(width: textWidth - 18, height: 22),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: titleFont]
                )
                attHeight += min(ceil(rect.height), 18)
            }
            if let attText = att.text, !attText.isEmpty {
                let textFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
                let rect = (attText as NSString).boundingRect(
                    with: NSSize(width: textWidth - 18, height: 40),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    attributes: [.font: textFont]
                )
                attHeight += 4 + min(ceil(rect.height), 32)
            }
            contentHeight += 6 + attHeight
        }

        contentHeight += 14 // bottom padding
        return min(max(contentHeight, minCardHeight), maxCardHeight)
    }

    func update(with notification: DoorayNotification) {
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
        self.notification = notification
        let newHeight = ToastPanel.measureHeight(for: notification)
        let oldFrame = self.frame
        self.cardSize = NSSize(width: ToastPanel.cardWidth, height: newHeight)
        buildUI()
        let deltaH = newHeight - oldFrame.height
        let newY = (Preferences.shared.toastPosition == .bottomRight)
            ? oldFrame.origin.y
            : oldFrame.origin.y - deltaH
        let updatedFrame = NSRect(
            x: oldFrame.origin.x,
            y: newY,
            width: ToastPanel.cardWidth,
            height: newHeight
        )
        setFrame(updatedFrame, display: true)

        let insideUpdated = updatedFrame.contains(NSEvent.mouseLocation)
        if isHovered != insideUpdated {
            handleHoverChanged(insideUpdated)
        }
    }

    private func buildUI() {
        let rootRect = NSRect(origin: .zero, size: cardSize)

        let cardView = ToastCardView(frame: rootRect)
        cardView.wantsLayer = true
        let summaryBody = ToastPanel.displayBodyText(for: notification)
        let attSummaryPart = notification.attachment?.title.map { " · \($0)" } ?? ""
        cardView.accessibilitySummary = summaryBody.isEmpty
            ? "\(notification.title)\(attSummaryPart)"
            : "\(notification.title), \(summaryBody)\(attSummaryPart)"
        cardView.onActivate = { [weak self] in
            guard let self else { return }
            self.onActivateRequested?(self)
        }
        cardView.onDismiss = { [weak self] in
            guard let self else { return }
            self.onDismissRequested?(self)
        }
        cardView.onHoverChanged = { [weak self] hovered in
            self?.handleHoverChanged(hovered)
        }

        let effectView = NSVisualEffectView(frame: rootRect)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 16
        effectView.layer?.masksToBounds = true
        switch notification.priority {
        case .mention:
            effectView.layer?.borderWidth = 1.6
            effectView.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
        case .dm:
            effectView.layer?.borderWidth = 1.4
            effectView.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.82).cgColor
        case .group, .bot:
            let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            effectView.layer?.borderWidth = 1.0
            effectView.layer?.borderColor = NSColor.white.withAlphaComponent(contrast ? 0.34 : 0.18).cgColor
        }
        cardView.addSubview(effectView)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = ToastPanel.doorayIcon
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 9
        iconView.layer?.masksToBounds = true
        effectView.addSubview(iconView)

        let titleLabel = NSTextField(labelWithString: notification.title)
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let timeText = notification.isTest
            ? "테스트"
            : toastTimeFormatter.string(from: notification.deliveredDate)
        let timeLabel = NSTextField(labelWithString: timeText)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        timeLabel.toolTip = toastFullDateTimeFormatter.string(from: notification.deliveredDate)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let bannerCopyButton = PillActionButton(
            leadingSymbol: "doc.on.doc",
            iconSize: 9.5,
            height: 20,
            horizontalPadding: 5,
            cornerRadius: 10,
            baseAlpha: 0.12,
            hoverAlpha: 0.24,
            borderAlpha: 0.18,
            toolTip: notification.attachment?.validLinkURL != nil ? "첨부 링크 복사" : "메시지 복사",
            onTap: { [weak self] in
                guard let self else { return }
                let item = self.notification
                let payload: String
                if let url = item.attachment?.validLinkURL {
                    payload = url.absoluteString
                } else {
                    var parts: [String] = []
                    if let sender = item.sender, !sender.isEmpty {
                        parts.append(item.cleanBody.isEmpty ? "[\(item.title)] \(sender)" : "[\(item.title)] \(sender): \(item.cleanBody)")
                    } else if !item.cleanBody.isEmpty {
                        parts.append("[\(item.title)] \(item.cleanBody)")
                    } else {
                        parts.append("[\(item.title)]")
                    }
                    if let attTitle = item.attachment?.title, !attTitle.isEmpty {
                        parts.append(attTitle)
                    }
                    if let attText = item.attachment?.text, !attText.isEmpty {
                        parts.append(attText)
                    }
                    payload = parts.joined(separator: "\n")
                }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(payload, forType: .string)
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                self.copyFeedbackWorkItem?.cancel()
                self.copyButton?.setLeadingSymbol("checkmark")
                let restore = DispatchWorkItem { [weak self] in
                    self?.copyButton?.setLeadingSymbol("doc.on.doc")
                }
                self.copyFeedbackWorkItem = restore
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: restore)
            }
        )
        self.copyButton = bannerCopyButton

        let closeButton = PillActionButton(
            leadingSymbol: "xmark",
            iconSize: 9.5,
            height: 20,
            horizontalPadding: 5,
            cornerRadius: 10,
            baseAlpha: 0.12,
            hoverAlpha: 0.24,
            borderAlpha: 0.18,
            toolTip: "배너 닫기",
            onTap: { [weak self] in
                guard let self else { return }
                self.onDismissRequested?(self)
            }
        )

        var headerViews: [NSView] = []
        if notification.priority.isHighPriority, let badgeText = notification.priority.badgeText {
            let badgeBox = NSView()
            badgeBox.translatesAutoresizingMaskIntoConstraints = false
            badgeBox.wantsLayer = true
            badgeBox.layer?.cornerRadius = 5
            badgeBox.layer?.backgroundColor = (notification.priority == .mention ? NSColor.systemOrange : NSColor.systemBlue).cgColor
            let badgeLbl = NSTextField(labelWithString: badgeText)
            badgeLbl.translatesAutoresizingMaskIntoConstraints = false
            badgeLbl.font = NSFont.systemFont(ofSize: 9.5, weight: .bold)
            badgeLbl.textColor = .white
            badgeBox.addSubview(badgeLbl)
            NSLayoutConstraint.activate([
                badgeLbl.leadingAnchor.constraint(equalTo: badgeBox.leadingAnchor, constant: 5),
                badgeLbl.trailingAnchor.constraint(equalTo: badgeBox.trailingAnchor, constant: -5),
                badgeLbl.topAnchor.constraint(equalTo: badgeBox.topAnchor, constant: 1.5),
                badgeLbl.bottomAnchor.constraint(equalTo: badgeBox.bottomAnchor, constant: -1.5),
            ])
            badgeBox.setContentHuggingPriority(.required, for: .horizontal)
            badgeBox.setContentCompressionResistancePriority(.required, for: .horizontal)
            headerViews.append(badgeBox)
        }
        headerViews.append(contentsOf: [titleLabel, timeLabel, bannerCopyButton, closeButton])

        let headerRow = NSStackView(views: headerViews)
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6

        var stackViews: [NSView] = [headerRow]

        if let subtitle = notification.subtitle, !subtitle.isEmpty {
            let subtitleLabel = NSTextField(labelWithString: subtitle)
            subtitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.68)
            subtitleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.maximumNumberOfLines = 1
            stackViews.append(subtitleLabel)
        }

        let hasBannerBody = !notification.cleanBody.isEmpty || !(notification.sender ?? "").isEmpty
        if hasBannerBody {
            let bodyLabel = NSTextField(wrappingLabelWithString: "")
            let bodyFont = NSFont.systemFont(ofSize: 13, weight: .regular)
            let bodyColor = NSColor.white.withAlphaComponent(0.92)
            let attrBody = NSMutableAttributedString()
            if let sender = notification.sender, !sender.isEmpty {
                let senderColor: NSColor = (notification.priority == .mention)
                    ? (NSColor.systemOrange.blended(withFraction: 0.35, of: .white) ?? .white)
                    : NSColor(calibratedRed: 0.56, green: 0.80, blue: 1.0, alpha: 0.94)
                let senderText = notification.cleanBody.isEmpty ? sender : "\(sender): "
                attrBody.append(NSAttributedString(string: senderText, attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: senderColor,
                ]))
            }
            if !notification.cleanBody.isEmpty {
                attrBody.append(MentionHighlighter.attributedString(
                    text: notification.cleanBody,
                    baseFont: bodyFont,
                    baseColor: bodyColor
                ))
            }
            bodyLabel.attributedStringValue = attrBody
            bodyLabel.usesSingleLineMode = false
            bodyLabel.lineBreakMode = .byTruncatingTail
            bodyLabel.maximumNumberOfLines = 3
            bodyLabel.isSelectable = false
            bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            stackViews.append(bodyLabel)
        }

        if let att = notification.attachment, att.hasContent {
            let attBox = ClickableAttachmentBox(isPrimary: true)
            attBox.layer?.cornerRadius = 6

            let linkURL = att.validLinkURL

            let bar = NSView()
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.wantsLayer = true
            bar.layer?.backgroundColor = NSColor.fromDoorayColor(att.colorHex).cgColor
            attBox.addSubview(bar)

            var attViews: [NSView] = []
            if let displayAttTitle = ToastPanel.formattedAttachmentTitle(for: att, linkURL: linkURL) {
                let lbl = NSTextField(labelWithString: "")
                let titleFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
                lbl.attributedStringValue = MentionHighlighter.attributedString(
                    text: displayAttTitle,
                    baseFont: titleFont,
                    baseColor: NSColor.systemBlue
                )
                lbl.lineBreakMode = .byTruncatingTail
                lbl.maximumNumberOfLines = 1
                attViews.append(lbl)
            }
            if let attText = att.text, !attText.isEmpty {
                let lbl = NSTextField(wrappingLabelWithString: "")
                let textFont = NSFont.systemFont(ofSize: 11.5, weight: .regular)
                lbl.attributedStringValue = MentionHighlighter.attributedString(
                    text: attText,
                    baseFont: textFont,
                    baseColor: NSColor.white.withAlphaComponent(0.84)
                )
                lbl.usesSingleLineMode = false
                lbl.lineBreakMode = .byTruncatingTail
                lbl.maximumNumberOfLines = 2
                lbl.isSelectable = false
                lbl.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                attViews.append(lbl)
            }

            let attStack = NSStackView(views: attViews)
            attStack.translatesAutoresizingMaskIntoConstraints = false
            attStack.orientation = .vertical
            attStack.alignment = .leading
            attStack.spacing = 2
            attBox.addSubview(attStack)

            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(equalTo: attBox.leadingAnchor),
                bar.topAnchor.constraint(equalTo: attBox.topAnchor),
                bar.bottomAnchor.constraint(equalTo: attBox.bottomAnchor),
                bar.widthAnchor.constraint(equalToConstant: 3),

                attStack.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 8),
                attStack.trailingAnchor.constraint(equalTo: attBox.trailingAnchor, constant: -8),
                attStack.topAnchor.constraint(equalTo: attBox.topAnchor, constant: 5),
                attStack.bottomAnchor.constraint(equalTo: attBox.bottomAnchor, constant: -5),
            ])

            for sub in attViews {
                sub.widthAnchor.constraint(equalTo: attStack.widthAnchor).isActive = true
            }

            var attParts: [String] = []
            if let attTitle = att.title, !attTitle.isEmpty { attParts.append(attTitle) }
            if let attText = att.text, !attText.isEmpty { attParts.append(attText) }
            if linkURL != nil { attParts.append("링크 열기") }
            if !attParts.isEmpty {
                attBox.accessibilitySummary = attParts.joined(separator: ", ")
            }
            if let linkURL {
                attBox.toolTip = "클릭하여 브라우저에서 열기: \(linkURL.absoluteString)"
                attBox.onTap = { [weak self] in
                    guard let self else { return }
                    self.onOpenAttachmentLinkRequested?(self, linkURL)
                }
            }
            stackViews.append(attBox)
        }

        let textStack = NSStackView(views: stackViews)
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        effectView.addSubview(textStack)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 14),
            iconView.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 14),
            iconView.widthAnchor.constraint(equalToConstant: 38),
            iconView.heightAnchor.constraint(equalToConstant: 38),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 12),
            textStack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -14),
            textStack.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 12),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: effectView.bottomAnchor, constant: -12),
            headerRow.widthAnchor.constraint(equalTo: textStack.widthAnchor),
        ])

        for sub in stackViews where sub !== headerRow && sub !== stackViews.first {
            sub.widthAnchor.constraint(equalTo: textStack.widthAnchor).isActive = true
        }

        self.contentView = cardView
    }

    func scheduleDismiss(after duration: Double) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard duration > 0, !isHovered, !isClosing else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.onDismissRequested?(self)
        }
    }

    func cancelTimer() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
    }

    private func handleHoverChanged(_ hovered: Bool) {
        isHovered = hovered
        if hovered {
            cancelTimer()
        } else {
            let dur = Preferences.shared.toastDuration
            if dur > 0 {
                scheduleDismiss(after: min(dur, 2.5))
            }
        }
    }

    func markClosing() {
        isClosing = true
        cancelTimer()
    }

    override func close() {
        cancelTimer()
        super.close()
    }
}

// MARK: - Dedicated Always-On Board Panel

enum CardScale {
    case hero
    case large
    case medium
    case compact
    case dense

    var titleFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 30
        case .large: base = 21
        case .medium: base = 19
        case .compact: base = 16
        case .dense: base = 15
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var titleMaxLines: Int {
        return 1
    }

    var subtitleFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 18
        case .large: base = 15
        case .medium: base = 13
        case .compact: base = 12
        case .dense: base = 11
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var bodyFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 22
        case .large: base = 17
        case .medium: base = 15
        case .compact: base = 14
        case .dense: base = 13
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var bodyMaxLines: Int {
        switch self {
        case .hero: return 6
        case .large: return 7
        case .medium: return 4
        case .compact: return 4
        case .dense: return 3
        }
    }

    var timeFontSize: CGFloat {
        let base: CGFloat
        switch self {
        case .hero: base = 16
        case .large: base = 13
        case .medium, .compact: base = 12
        case .dense: base = 11
        }
        return round(base * Preferences.shared.fontScale.multiplier)
    }

    var padding: CGFloat {
        switch self {
        case .hero: return 28
        case .large: return 20
        case .medium: return 16
        case .compact, .dense: return 14
        }
    }

    var stackSpacing: CGFloat {
        switch self {
        case .hero: return 12
        case .large: return 9
        case .medium: return 6
        case .compact, .dense: return 5
        }
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private let toastShortDateTimeFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "M/d HH:mm"
    return df
}()

private let toastFullDateTimeFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return df
}()

private func formatRelativeTime(from date: Date, now: Date = Date()) -> String {
    let diff = max(0, Int(now.timeIntervalSince(date)))
    if diff < 60 { return "방금 전" }
    if diff < 3600 { return "\(diff / 60)분 전" }
    if diff < 86400 { return "\(diff / 3600)시간 전" }
    if Calendar.current.isDateInYesterday(date) { return "어제" }
    return "\(diff / 86400)일 전"
}

private func formatCardTimeText(
    date: Date,
    priority: NotificationPriority,
    earliestHighPriorityDate: Date? = nil,
    scale: CardScale,
    isTest: Bool,
    now: Date = Date()
) -> (text: String, isOverdue: Bool) {
    let rel = formatRelativeTime(from: date, now: now)
    let sameDay = Calendar.current.isDate(date, inSameDayAs: now)
    let abs = sameDay ? toastTimeFormatter.string(from: date) : toastShortDateTimeFormatter.string(from: date)
    let overdueRef = earliestHighPriorityDate ?? date
    let elapsed = now.timeIntervalSince(overdueRef)
    let overdue = priority.isHighPriority && elapsed >= 600
    let text: String
    if isTest {
        text = (scale == .hero || scale == .large) ? "테스트 · \(rel)" : rel
    } else if scale == .hero || scale == .large {
        text = "\(abs) · \(rel)"
    } else {
        text = rel
    }
    return (text, overdue)
}

final class BoardCardView: NSView {
    private let group: ChannelCardGroup
    private let isHighlighted: Bool
    private let scale: CardScale
    private let onActivate: () -> Void
    private let onDismiss: () -> Void
    private let onMute: () -> Void
    private let onTogglePin: () -> Void
    private let onSnooze: ((TimeInterval) -> Void)?
    private let onOpenAttachmentLink: (URL) -> Void

    private var trackingArea: NSTrackingArea?
    private var copyButton: PillActionButton!
    private var snoozeButton: PillActionButton!
    private var pinButton: PillActionButton!
    private var closeButton: PillActionButton!
    private var muteButton: PillActionButton!
    private var copyFeedbackWorkItem: DispatchWorkItem?
    private var mainStackView: NSStackView?
    private var actionRowView: NSStackView?
    private let accentStripeView = NSView()
    let timeLabel = NSTextField(labelWithString: "")

    private var isHovered = false {
        didSet {
            updateAppearance()
            updateActionRowAlpha()
            applyVisualDecay(now: Date())
        }
    }

    init(
        frame: NSRect,
        group: ChannelCardGroup,
        isHighlighted: Bool,
        scale: CardScale,
        onActivate: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        onMute: @escaping () -> Void,
        onTogglePin: @escaping () -> Void,
        onSnooze: ((TimeInterval) -> Void)? = nil,
        onOpenAttachmentLink: @escaping (URL) -> Void
    ) {
        self.group = group
        self.isHighlighted = isHighlighted
        self.scale = scale
        self.onActivate = onActivate
        self.onDismiss = onDismiss
        self.onMute = onMute
        self.onTogglePin = onTogglePin
        self.onSnooze = onSnooze
        self.onOpenAttachmentLink = onOpenAttachmentLink
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        updateAppearance()
        buildContent()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        copyFeedbackWorkItem?.cancel()
    }

    func updateRelativeTime(now: Date = Date()) {
        let earliestP1Date = group.messages
            .filter { $0.priority.isHighPriority }
            .map(\.deliveredDate)
            .min()
        let info = formatCardTimeText(
            date: group.latestDate,
            priority: group.highestPriority,
            earliestHighPriorityDate: earliestP1Date,
            scale: scale,
            isTest: group.containsOnlyTest,
            now: now
        )
        timeLabel.stringValue = info.text
        timeLabel.toolTip = toastFullDateTimeFormatter.string(from: group.latestDate)
        timeLabel.textColor = info.isOverdue
            ? NSColor.systemYellow
            : NSColor.white.withAlphaComponent(0.64)
        applyVisualDecay(now: now)
    }

    private func applyVisualDecay(now: Date) {
        guard let mainStackView else { return }
        let targetAlpha: CGFloat
        if isHovered
            || group.isPinned
            || group.highestPriority.isHighPriority
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            targetAlpha = 1.0
        } else {
            let age = now.timeIntervalSince(group.latestDate)
            if age < 900 {
                targetAlpha = 1.0
            } else if age < 3600 {
                targetAlpha = 0.84
            } else {
                targetAlpha = 0.68
            }
        }
        if MotionPreferences.shouldReduceMotion || window == nil {
            mainStackView.alphaValue = targetAlpha
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                mainStackView.animator().alphaValue = targetAlpha
            }
        }
    }

    func triggerBorderPulse() {
        guard !MotionPreferences.shouldReduceMotion,
              let layer else { return }
        let baseWidth: CGFloat = baseBorderWidth()
        let anim = CABasicAnimation(keyPath: "borderWidth")
        anim.fromValue = baseWidth
        anim.toValue = 4.2
        anim.duration = 0.38
        anim.autoreverses = true
        anim.repeatCount = 3
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(anim, forKey: "priorityPulse")
    }

    private func baseBorderWidth() -> CGFloat {
        switch group.highestPriority {
        case .mention: return 1.8
        case .dm: return 1.6
        case .group: return group.isPinned ? 1.6 : (isHighlighted ? 1.4 : 1.0)
        case .bot: return group.isPinned ? 1.5 : 1.0
        }
    }

    private func updateActionRowAlpha() {
        guard let actionRowView else { return }
        let idleAlpha: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.78 : 0.42
        let targetAlpha: CGFloat = isHovered ? 1.0 : idleAlpha
        if MotionPreferences.shouldReduceMotion || window == nil {
            actionRowView.alphaValue = targetAlpha
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            actionRowView.animator().alphaValue = targetAlpha
        }
    }

    private func copyLatestPayload() {
        guard let latest = group.messages.first else { return }
        let copiedLink: Bool
        let payload: String
        if let linkURL = latest.attachment?.validLinkURL {
            payload = linkURL.absoluteString
            copiedLink = true
        } else {
            copiedLink = false
            var parts: [String] = []
            if let sender = latest.sender, !sender.isEmpty {
                parts.append(latest.cleanBody.isEmpty ? "[\(group.title)] \(sender)" : "[\(group.title)] \(sender): \(latest.cleanBody)")
            } else if !latest.cleanBody.isEmpty {
                parts.append("[\(group.title)] \(latest.cleanBody)")
            } else {
                parts.append("[\(group.title)]")
            }
            if let attTitle = latest.attachment?.title, !attTitle.isEmpty {
                parts.append(attTitle)
            }
            if let attText = latest.attachment?.text, !attText.isEmpty {
                parts.append(attText)
            }
            payload = parts.joined(separator: "\n")
        }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(payload, forType: .string)
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)

        copyFeedbackWorkItem?.cancel()
        let isCompactCopy = (scale == .compact || scale == .dense || bounds.width < 480)
        copyButton.setLeadingSymbol("checkmark")
        copyButton.setTitle(isCompactCopy ? nil : (copiedLink ? "링크 복사됨" : "복사됨"))
        let restore = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copyButton.setLeadingSymbol("doc.on.doc")
            self.copyButton.setTitle(nil)
        }
        copyFeedbackWorkItem = restore
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.3, execute: restore)
    }

    private func showSnoozeMenu() {
        let menu = NSMenu()
        let presets: [(String, TimeInterval)] = [
            ("15분 뒤 다시 알림", 15 * 60),
            ("30분 뒤 다시 알림", 30 * 60),
            ("1시간 뒤 다시 알림", 60 * 60),
            ("3시간 뒤 다시 알림", 3 * 60 * 60),
        ]
        for (title, sec) in presets {
            let item = NSMenuItem(title: title, action: #selector(cardSnoozeOptionSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sec
            menu.addItem(item)
        }
        let contextual = ContextualSnoozeHelper.options()
        if !contextual.isEmpty {
            menu.addItem(.separator())
            for entry in contextual {
                let item = NSMenuItem(title: entry.title, action: #selector(cardSnoozeOptionSelected(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.duration
                menu.addItem(item)
            }
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: snoozeButton.bounds.height + 6 + menu.size.height), in: snoozeButton)
        snoozeButton.syncHoverFromCursor()
        syncHoverFromCursor()
    }

    @objc private func cardSnoozeOptionSelected(_ sender: NSMenuItem) {
        guard let seconds = sender.representedObject as? TimeInterval, seconds > 0 else { return }
        onSnooze?(seconds)
    }

    private func updateAppearance() {
        let prio = group.highestPriority
        let contrastBoost: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.15 : 0
        layer?.borderWidth = baseBorderWidth()
        switch prio {
        case .mention:
            layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isHovered ? 0.22 : 0.13).cgColor
            layer?.borderColor = NSColor.systemOrange.withAlphaComponent(min(1.0, (isHovered ? 0.95 : 0.85) + contrastBoost)).cgColor
        case .dm:
            layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(isHovered ? 0.20 : 0.12).cgColor
            layer?.borderColor = NSColor.systemBlue.withAlphaComponent(min(1.0, (isHovered ? 0.95 : 0.82) + contrastBoost)).cgColor
        case .group:
            if group.isPinned {
                layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(isHovered ? 0.14 : 0.08).cgColor
                layer?.borderColor = NSColor.systemYellow.withAlphaComponent(min(1.0, (isHovered ? 0.85 : 0.58) + contrastBoost)).cgColor
            } else if isHighlighted {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.15 : 0.10).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(min(1.0, (isHovered ? 0.42 : 0.30) + contrastBoost)).cgColor
            } else {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.12 : 0.08).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(min(1.0, (isHovered ? 0.26 : 0.15) + contrastBoost)).cgColor
            }
        case .bot:
            if group.isPinned {
                layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(isHovered ? 0.12 : 0.065).cgColor
                layer?.borderColor = NSColor.systemYellow.withAlphaComponent(min(1.0, (isHovered ? 0.80 : 0.52) + contrastBoost)).cgColor
            } else {
                layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.09 : 0.045).cgColor
                layer?.borderColor = NSColor.white.withAlphaComponent(min(1.0, (isHovered ? 0.18 : 0.09) + contrastBoost)).cgColor
            }
        }
    }

    private func buildContent() {
        let pad = scale.padding
        let prio = group.highestPriority

        let stripeColor: NSColor?
        switch prio {
        case .mention: stripeColor = NSColor.systemOrange
        case .dm: stripeColor = NSColor.systemBlue
        case .group, .bot: stripeColor = group.isPinned ? NSColor.systemYellow : nil
        }
        if let stripeColor {
            accentStripeView.translatesAutoresizingMaskIntoConstraints = false
            accentStripeView.wantsLayer = true
            accentStripeView.layer?.backgroundColor = stripeColor.withAlphaComponent(0.92).cgColor
            addSubview(accentStripeView)
            NSLayoutConstraint.activate([
                accentStripeView.leadingAnchor.constraint(equalTo: leadingAnchor),
                accentStripeView.topAnchor.constraint(equalTo: topAnchor),
                accentStripeView.bottomAnchor.constraint(equalTo: bottomAnchor),
                accentStripeView.widthAnchor.constraint(equalToConstant: 3.5),
            ])
        }

        var topRowViews: [NSView] = []

        if group.isPinned {
            topRowViews.append(
                makePill(
                    text: "📌 고정",
                    background: NSColor.systemYellow.withAlphaComponent(0.28),
                    textColor: NSColor.systemYellow
                )
            )
        }

        if let badgeText = prio.badgeText {
            let badgeColor: NSColor
            switch prio {
            case .mention: badgeColor = NSColor.systemOrange
            case .dm: badgeColor = NSColor.systemBlue
            case .bot: badgeColor = NSColor.white.withAlphaComponent(0.20)
            case .group: badgeColor = NSColor.systemGray
            }
            topRowViews.append(makePill(text: badgeText, background: badgeColor, textColor: .white))
        }

        let titleLabel = NSTextField(wrappingLabelWithString: group.title)
        titleLabel.font = NSFont.systemFont(ofSize: scale.titleFontSize, weight: .bold)
        titleLabel.textColor = prio == .bot ? NSColor.white.withAlphaComponent(0.84) : .white
        titleLabel.usesSingleLineMode = (scale.titleMaxLines == 1)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = scale.titleMaxLines
        titleLabel.isSelectable = false
        titleLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topRowViews.append(titleLabel)

        if group.messages.count > 1 {
            topRowViews.append(
                makePill(
                    text: "\(group.messages.count)건",
                    background: NSColor.white.withAlphaComponent(0.18),
                    textColor: NSColor.white.withAlphaComponent(0.92)
                )
            )
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        topRowViews.append(spacer)

        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: scale.timeFontSize, weight: .medium)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        updateRelativeTime()
        topRowViews.append(timeLabel)

        let topRow = NSStackView(views: topRowViews)
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.setContentCompressionResistancePriority(.required, for: .vertical)

        var verticalViews: [NSView] = [topRow]

        let maxMessagesToShow: Int
        switch scale {
        case .hero, .large: maxMessagesToShow = 3
        case .medium, .compact: maxMessagesToShow = 2
        case .dense: maxMessagesToShow = 1
        }

        if group.messages.count > maxMessagesToShow {
            let hiddenCount = group.messages.count - maxMessagesToShow
            let foldedLbl = NSTextField(labelWithString: "이전 메시지 \(hiddenCount)건 더 있음")
            foldedLbl.font = NSFont.systemFont(ofSize: max(10, scale.timeFontSize - 1), weight: .medium)
            foldedLbl.textColor = NSColor.white.withAlphaComponent(0.46)
            foldedLbl.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
            verticalViews.append(foldedLbl)
        }

        let visibleMessages = Array(group.messages.prefix(maxMessagesToShow).reversed())
        for (msgIdx, msg) in visibleMessages.enumerated() {
            if msgIdx > 0 {
                let sep = NSView()
                sep.translatesAutoresizingMaskIntoConstraints = false
                sep.wantsLayer = true
                sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
                sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
                verticalViews.append(sep)
            }

            let isPrimaryMsg = (msgIdx == visibleMessages.count - 1)
            let fontSize = isPrimaryMsg ? scale.bodyFontSize : max(12, scale.bodyFontSize - 3)
            let maxLines: Int
            if visibleMessages.count == 1 {
                maxLines = scale.bodyMaxLines
            } else if isPrimaryMsg {
                maxLines = max(2, scale.bodyMaxLines - 2)
            } else {
                maxLines = 2
            }

            let hasBodyOrSender = !msg.cleanBody.isEmpty || !(msg.sender ?? "").isEmpty
            if hasBodyOrSender || msg.attachment?.hasContent != true {
                let msgLabel = NSTextField(wrappingLabelWithString: "")
                msgLabel.attributedStringValue = formatMessageAttributedString(
                    message: msg,
                    fontSize: fontSize,
                    isPrimary: isPrimaryMsg,
                    isBotCard: prio == .bot,
                    showTimeCue: visibleMessages.count > 1 && !isPrimaryMsg
                )
                msgLabel.usesSingleLineMode = false
                msgLabel.lineBreakMode = .byTruncatingTail
                msgLabel.maximumNumberOfLines = (msg.attachment?.hasContent == true) ? min(maxLines, 2) : maxLines
                msgLabel.isSelectable = false
                msgLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                verticalViews.append(msgLabel)
            }

            if let att = msg.attachment, att.hasContent {
                verticalViews.append(
                    makeAttachmentView(
                        attachment: att,
                        scale: scale,
                        isPrimary: isPrimaryMsg,
                        messageCount: visibleMessages.count
                    )
                )
            }
        }

        let mainStack = NSStackView(views: verticalViews)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = scale.stackSpacing
        self.mainStackView = mainStack
        addSubview(mainStack)
        applyVisualDecay(now: Date())

        // Bottom action strip (high-visibility PillActionButtons)
        let isCompactScale = (scale == .compact || scale == .dense)
        let btnHeight: CGFloat = isCompactScale ? 22 : 26
        let btnFontSize: CGFloat = isCompactScale ? 10.5 : 11.5
        let btnPad: CGFloat = isCompactScale ? 8 : 10
        let btnIconSize: CGFloat = isCompactScale ? 10.5 : 11.5

        copyButton = PillActionButton(
            leadingSymbol: "doc.on.doc",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 6 : 8,
            cornerRadius: 8,
            baseAlpha: 0.14,
            hoverAlpha: 0.28,
            borderAlpha: 0.24,
            toolTip: group.messages.first?.attachment?.validLinkURL != nil ? "첨부 링크 복사" : "최신 메시지 복사",
            onTap: { [weak self] in
                self?.copyLatestPayload()
            }
        )

        snoozeButton = PillActionButton(
            leadingSymbol: "clock",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 6 : 8,
            cornerRadius: 8,
            baseAlpha: 0.14,
            hoverAlpha: 0.28,
            borderAlpha: 0.24,
            toolTip: "나중에 다시 보기 (카드 임시 보류)",
            onTap: { [weak self] in
                self?.showSnoozeMenu()
            }
        )
        snoozeButton.isHidden = (onSnooze == nil)

        pinButton = PillActionButton(
            leadingSymbol: group.isPinned ? "pin.fill" : "pin",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 6 : 8,
            cornerRadius: 8,
            baseAlpha: group.isPinned ? 0.28 : 0.14,
            hoverAlpha: 0.36,
            borderAlpha: group.isPinned ? 0.55 : 0.24,
            toolTip: group.isPinned ? "상단 고정 해제" : "상단에 고정 (모두 지우기·자동 정리에서 보호)",
            onTap: { [weak self] in
                self?.onTogglePin()
            }
        )

        muteButton = PillActionButton(
            title: isCompactScale ? "숨김" : "숨기기",
            leadingSymbol: "bell.slash.fill",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: btnPad,
            cornerRadius: 8,
            baseAlpha: 0.16,
            hoverAlpha: 0.28,
            borderAlpha: 0.28,
            toolTip: "이 대화방 알림 숨기기",
            onTap: { [weak self] in
                self?.onMute()
            }
        )

        closeButton = PillActionButton(
            title: isCompactScale ? nil : "닫기",
            leadingSymbol: "xmark",
            fontSize: btnFontSize,
            iconSize: btnIconSize,
            height: btnHeight,
            horizontalPadding: isCompactScale ? 7 : btnPad,
            cornerRadius: 8,
            baseAlpha: 0.16,
            hoverAlpha: 0.28,
            borderAlpha: 0.28,
            toolTip: "두레이를 열지 않고 카드만 닫기",
            onTap: { [weak self] in
                self?.onDismiss()
            }
        )

        var actionViews: [NSView] = []
        if scale == .hero || scale == .large {
            let openHint = NSTextField(labelWithString: "클릭하여 대화방 열기")
            openHint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
            openHint.textColor = NSColor.white.withAlphaComponent(0.42)
            openHint.lineBreakMode = .byTruncatingTail
            openHint.maximumNumberOfLines = 1
            openHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            actionViews.append(openHint)
        }
        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        actionSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actionViews.append(actionSpacer)
        actionViews.append(copyButton)
        actionViews.append(snoozeButton)
        actionViews.append(pinButton)
        actionViews.append(muteButton)
        actionViews.append(closeButton)

        let actionRow = NSStackView(views: actionViews)
        actionRow.translatesAutoresizingMaskIntoConstraints = false
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 6
        actionRow.setContentCompressionResistancePriority(.required, for: .vertical)
        let idleAlpha: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.78 : 0.42
        actionRow.alphaValue = isHovered ? 1.0 : idleAlpha
        self.actionRowView = actionRow
        addSubview(actionRow)

        let bottomPad = max(10, pad - 6)
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            mainStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            mainStack.topAnchor.constraint(equalTo: topAnchor, constant: pad),
            mainStack.bottomAnchor.constraint(lessThanOrEqualTo: actionRow.topAnchor, constant: -8),
            topRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),

            actionRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            actionRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            actionRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomPad),
        ])

        for subview in verticalViews where subview !== topRow {
            subview.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
        }
    }

    private func makeAttachmentView(
        attachment: NotificationAttachment,
        scale: CardScale,
        isPrimary: Bool,
        messageCount: Int
    ) -> NSView {
        let container = ClickableAttachmentBox(isPrimary: isPrimary)

        let accentBar = NSView()
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true
        accentBar.layer?.backgroundColor = NSColor.fromDoorayColor(attachment.colorHex).cgColor
        container.addSubview(accentBar)

        let titleBaseSize: CGFloat
        let textBaseSize: CGFloat
        let textMaxLinesSingle: Int
        let vPad: CGFloat
        switch scale {
        case .hero:
            titleBaseSize = 16
            textBaseSize = 15
            textMaxLinesSingle = 6
            vPad = 10
        case .large:
            titleBaseSize = 14
            textBaseSize = 13.5
            textMaxLinesSingle = 5
            vPad = 8
        case .medium:
            titleBaseSize = 12.5
            textBaseSize = 12
            textMaxLinesSingle = 3
            vPad = 7
        case .compact:
            titleBaseSize = 11.5
            textBaseSize = 11
            textMaxLinesSingle = 2
            vPad = 6
        case .dense:
            titleBaseSize = 11.5
            textBaseSize = 11
            textMaxLinesSingle = 1
            vPad = 5
        }

        let fontMultiplier = Preferences.shared.fontScale.multiplier
        let titleSize = round((isPrimary ? titleBaseSize : max(10.5, titleBaseSize - 2)) * fontMultiplier)
        let textSize = round((isPrimary ? textBaseSize : max(10.0, textBaseSize - 1.5)) * fontMultiplier)
        let textMaxLines = (messageCount == 1) ? textMaxLinesSingle : (isPrimary ? 2 : 1)

        let linkURL = attachment.validLinkURL
        let extraSuffix = attachment.extraCount > 0 ? " (+\(attachment.extraCount)개 첨부)" : ""
        let titleBaseColor = NSColor(calibratedRed: 0.49, green: 0.74, blue: 1.0, alpha: isPrimary ? 0.98 : 0.78)
        let titleFont = NSFont.systemFont(ofSize: titleSize, weight: .semibold)

        var innerViews: [NSView] = []
        if let title = attachment.title, !title.isEmpty {
            let displayTitle = (linkURL != nil ? "\(title) ↗" : title) + extraSuffix
            let titleLbl = NSTextField(wrappingLabelWithString: "")
            titleLbl.attributedStringValue = MentionHighlighter.attributedString(
                text: displayTitle,
                baseFont: titleFont,
                baseColor: titleBaseColor
            )
            titleLbl.usesSingleLineMode = (scale != .hero && scale != .large)
            titleLbl.lineBreakMode = .byTruncatingTail
            titleLbl.maximumNumberOfLines = (scale == .hero || scale == .large) ? 2 : 1
            titleLbl.isSelectable = false
            innerViews.append(titleLbl)
        } else if linkURL != nil || attachment.extraCount > 0 {
            let labelStr = (linkURL != nil ? "링크 열기 ↗" : "첨부") + extraSuffix
            let linkLbl = NSTextField(labelWithString: labelStr)
            linkLbl.font = titleFont
            linkLbl.textColor = titleBaseColor
            linkLbl.isSelectable = false
            innerViews.append(linkLbl)
        }

        if let text = attachment.text, !text.isEmpty {
            let textLbl = NSTextField(wrappingLabelWithString: "")
            textLbl.attributedStringValue = MentionHighlighter.attributedString(
                text: text,
                baseFont: NSFont.systemFont(ofSize: textSize, weight: .regular),
                baseColor: NSColor.white.withAlphaComponent(isPrimary ? 0.88 : 0.68)
            )
            textLbl.usesSingleLineMode = false
            textLbl.lineBreakMode = .byTruncatingTail
            textLbl.maximumNumberOfLines = textMaxLines
            textLbl.isSelectable = false
            textLbl.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            innerViews.append(textLbl)
        }

        let stack = NSStackView(views: innerViews)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            accentBar.topAnchor.constraint(equalTo: container.topAnchor),
            accentBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            accentBar.widthAnchor.constraint(equalToConstant: 3.5),

            stack.leadingAnchor.constraint(equalTo: accentBar.trailingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: vPad),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -vPad),
        ])

        for sub in innerViews {
            sub.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        var attSummaryParts: [String] = []
        if let attTitle = attachment.title, !attTitle.isEmpty { attSummaryParts.append(attTitle) }
        if let attText = attachment.text, !attText.isEmpty { attSummaryParts.append(attText) }
        if linkURL != nil { attSummaryParts.append("링크 열기") }
        if !attSummaryParts.isEmpty {
            container.accessibilitySummary = attSummaryParts.joined(separator: ", ")
        }

        if let linkURL {
            container.toolTip = "클릭하여 브라우저에서 열기: \(linkURL.absoluteString)"
            container.onTap = { [weak self] in
                self?.onOpenAttachmentLink(linkURL)
            }
        }

        return container
    }

    private func makePill(text: String, background: NSColor, textColor: NSColor) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.backgroundColor = background.cgColor
        container.layer?.cornerRadius = 6

        let lbl = NSTextField(labelWithString: text)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.font = NSFont.systemFont(ofSize: round(10 * Preferences.shared.fontScale.multiplier), weight: .bold)
        lbl.textColor = textColor
        container.addSubview(lbl)
        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            lbl.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            lbl.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            lbl.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
        ])
        container.setContentHuggingPriority(.required, for: .horizontal)
        container.setContentCompressionResistancePriority(.required, for: .horizontal)
        return container
    }

    private func formatMessageAttributedString(
        message: DoorayNotification,
        fontSize: CGFloat,
        isPrimary: Bool,
        isBotCard: Bool,
        showTimeCue: Bool = false
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseAlpha: CGFloat = isBotCard ? (isPrimary ? 0.78 : 0.62) : (isPrimary ? 0.94 : 0.72)
        let bodyColor = NSColor.white.withAlphaComponent(baseAlpha)

        if showTimeCue {
            let cueAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: max(10, fontSize - 2), weight: .regular),
                .foregroundColor: NSColor.white.withAlphaComponent(0.45),
            ]
            result.append(NSAttributedString(string: "\(toastTimeFormatter.string(from: message.deliveredDate))  ", attributes: cueAttr))
        }

        if let sender = message.sender, !sender.isEmpty {
            let senderColor: NSColor
            if message.priority == .mention {
                senderColor = NSColor.systemOrange.blended(withFraction: 0.35, of: .white) ?? .white
            } else {
                senderColor = NSColor(calibratedRed: 0.56, green: 0.80, blue: 1.0, alpha: isPrimary ? 0.96 : 0.78)
            }
            let senderAttr: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                .foregroundColor: senderColor,
            ]
            let senderText = message.cleanBody.isEmpty ? sender : "\(sender)  "
            result.append(NSAttributedString(string: senderText, attributes: senderAttr))
        }

        if !message.cleanBody.isEmpty {
            result.append(
                MentionHighlighter.attributedString(
                    text: message.cleanBody,
                    baseFont: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                    baseColor: bodyColor
                )
            )
        }
        return result
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func syncHoverFromCursor() {
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
        }
        if isHovered != inside {
            isHovered = inside
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? {
        let prioLabel = group.highestPriority.badgeText ?? "일반"
        let latest = group.messages.first
        let snippetRaw = latest?.attachment?.title ?? latest?.cleanBody ?? ""
        let snippet = snippetRaw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if snippet.isEmpty {
            return "\(group.title), \(prioLabel) 알림 \(group.messages.count)건"
        }
        return "\(group.title), \(prioLabel) 알림 \(group.messages.count)건, \(String(snippet.prefix(80)))"
    }
    override func accessibilityPerformPress() -> Bool {
        onActivate()
        return true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let copyRect = convert(copyButton.bounds, from: copyButton)
        let snoozeRect = convert(snoozeButton.bounds, from: snoozeButton)
        let pinRect = convert(pinButton.bounds, from: pinButton)
        let closeRect = convert(closeButton.bounds, from: closeButton)
        let muteRect = convert(muteButton.bounds, from: muteButton)
        if copyRect.contains(pt)
            || (!snoozeButton.isHidden && snoozeRect.contains(pt))
            || pinRect.contains(pt)
            || closeRect.contains(pt)
            || muteRect.contains(pt) {
            return
        }
        if bounds.contains(pt) {
            onActivate()
        }
    }

    override func rightMouseDown(with event: NSEvent) {}

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismiss()
        }
    }
}

final class BotTickerBarView: NSView {
    private var closeButton: PillActionButton!
    private let onActivate: (NSView) -> Void
    private let onDismissAll: () -> Void
    private let accessibilitySummaryText: String
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(isHovered ? 0.11 : 0.06).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(isHovered ? 0.24 : 0.13).cgColor
        }
    }

    init(
        frame: NSRect,
        botGroups: [ChannelCardGroup],
        onActivate: @escaping (NSView) -> Void,
        onDismissAll: @escaping () -> Void
    ) {
        self.onActivate = onActivate
        self.onDismissAll = onDismissAll
        let totalCount = botGroups.reduce(0) { $0 + $1.messages.count }
        self.accessibilitySummaryText = "봇 및 뉴스 알림 \(botGroups.count)개 대화방, 총 \(totalCount)건"
        super.init(frame: frame)

        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
        toolTip = "클릭하여 봇/뉴스 알림 목록 보기 (우클릭: 모두 비우기)"

        let badgeContainer = NSView()
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.wantsLayer = true
        badgeContainer.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        badgeContainer.layer?.cornerRadius = 6
        let fontMultiplier = Preferences.shared.fontScale.multiplier
        let botTotalMsgs = botGroups.reduce(0) { $0 + $1.messages.count }
        let badgeLabel = NSTextField(labelWithString: "BOT \(botTotalMsgs)건")
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = NSFont.systemFont(ofSize: round(10 * fontMultiplier), weight: .bold)
        badgeLabel.textColor = NSColor.white.withAlphaComponent(0.90)
        badgeContainer.addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.leadingAnchor.constraint(equalTo: badgeContainer.leadingAnchor, constant: 6),
            badgeLabel.trailingAnchor.constraint(equalTo: badgeContainer.trailingAnchor, constant: -6),
            badgeLabel.topAnchor.constraint(equalTo: badgeContainer.topAnchor, constant: 2),
            badgeLabel.bottomAnchor.constraint(equalTo: badgeContainer.bottomAnchor, constant: -2),
        ])
        badgeContainer.setContentHuggingPriority(.required, for: .horizontal)
        badgeContainer.setContentCompressionResistancePriority(.required, for: .horizontal)

        let summaryParts = botGroups.prefix(4).map { grp -> String in
            let latest = grp.messages.first
            let snippet = (latest?.cleanBody ?? "").replacingOccurrences(of: "\n", with: " ")
            let attTitle = (latest?.attachment?.title ?? "").replacingOccurrences(of: "\n", with: " ")
            if !attTitle.isEmpty && !snippet.isEmpty {
                return "[\(grp.title)] \(snippet) — \(attTitle)"
            }
            if !attTitle.isEmpty {
                return "[\(grp.title)] \(attTitle)"
            }
            if snippet.isEmpty { return "[\(grp.title)]" }
            return "[\(grp.title)] \(snippet)"
        }
        let summaryText = summaryParts.joined(separator: "   ·   ")

        let summaryLabel = NSTextField(labelWithString: summaryText)
        summaryLabel.font = NSFont.systemFont(ofSize: round(12.5 * fontMultiplier), weight: .regular)
        summaryLabel.textColor = NSColor.white.withAlphaComponent(0.76)
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton = PillActionButton(
            leadingSymbol: "xmark",
            iconSize: round(10 * fontMultiplier),
            height: round(22 * fontMultiplier),
            horizontalPadding: 6,
            cornerRadius: round(11 * fontMultiplier),
            baseAlpha: 0.12,
            hoverAlpha: 0.26,
            borderAlpha: 0.22,
            toolTip: "봇/뉴스 알림 모두 비우기",
            onTap: { [weak self] in
                self?.onDismissAll()
            }
        )

        let row = NSStackView(views: [badgeContainer, summaryLabel, closeButton])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func syncHoverFromCursor() {
        guard let win = window else {
            if isHovered { isHovered = false }
            return
        }
        let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        let localPt = convert(winPt, from: nil)
        let inside = visibleRect.contains(localPt)
        if isHovered != inside {
            isHovered = inside
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { accessibilitySummaryText }
    override func accessibilityPerformPress() -> Bool {
        onActivate(self)
        return true
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let closeRect = convert(closeButton.bounds, from: closeButton)
        if closeRect.contains(pt) {
            return
        }
        if bounds.contains(pt) {
            onActivate(self)
        }
    }

    override func rightMouseDown(with event: NSEvent) {}

    override func rightMouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            onDismissAll()
        }
    }
}

private final class ClickablePillView: NSView {
    private var trackingArea: NSTrackingArea?
    private var isHovered = false {
        didSet { updateHoverBorder() }
    }

    var onTap: (() -> Void)? {
        didSet {
            if onTap == nil {
                isHovered = false
            }
            window?.invalidateCursorRects(for: self)
            updateHoverBorder()
        }
    }

    private func updateHoverBorder() {
        wantsLayer = true
        if onTap != nil && isHovered {
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
        } else {
            layer?.borderWidth = 0
            layer?.borderColor = nil
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func isAccessibilityElement() -> Bool { onTap != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { onTap != nil ? .button : nil }
    override func accessibilityLabel() -> String? {
        if let lbl = subviews.compactMap({ $0 as? NSTextField }).first {
            let text = lbl.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return toolTip
    }
    override func accessibilityPerformPress() -> Bool {
        guard let onTap else { return false }
        onTap()
        return true
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onTap != nil {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if onTap != nil, let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func syncHoverFromCursor() {
        var inside = false
        if onTap != nil, let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
        }
        if isHovered != inside {
            isHovered = inside
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if onTap != nil { isHovered = true }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        if onTap == nil {
            super.mouseDown(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if let onTap {
            let pt = convert(event.locationInWindow, from: nil)
            if bounds.contains(pt) {
                onTap()
            }
            return
        }
        super.mouseUp(with: event)
    }
}

private final class HoverTrackingHeaderView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?
    private(set) var isHovered = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func syncHoverFromCursor() {
        guard let win = window else {
            if isHovered {
                isHovered = false
                onHoverChanged?(false)
            }
            return
        }
        let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
        let localPt = convert(winPt, from: nil)
        let inside = visibleRect.contains(localPt)
        if isHovered != inside {
            isHovered = inside
            onHoverChanged?(inside)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .activeAlways, .inVisibleRect]
        var inside = false
        if let win = window {
            let winPt = win.convertFromScreen(NSRect(origin: NSEvent.mouseLocation, size: .zero)).origin
            let localPt = convert(winPt, from: nil)
            inside = visibleRect.contains(localPt)
            if inside {
                options.insert(.assumeInside)
            }
        }
        if isHovered != inside {
            isHovered = inside
            onHoverChanged?(inside)
        }
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        onHoverChanged?(false)
    }

    override func viewDidHide() {
        super.viewDidHide()
        if isHovered {
            isHovered = false
            onHoverChanged?(false)
        }
    }
}

final class DedicatedBoardPanel: NSPanel, NSWindowDelegate {
    private static let headerHeight: CGFloat = 48
    private static let outerPadding: CGFloat = 16
    private static let cardGap: CGFloat = 12

    private static let koreanDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "M월 d일 (E)"
        df.locale = Locale(identifier: "ko_KR")
        return df
    }()

    private static let doorayIcon: NSImage = {
        let icon: NSImage
        if FileManager.default.fileExists(atPath: Constants.doorayAppPath) {
            icon = NSWorkspace.shared.icon(forFile: Constants.doorayAppPath)
        } else {
            icon = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "Dooray") ?? NSImage()
        }
        return icon
    }()

    private var groups: [ChannelCardGroup] = []
    private var snoozedSummaries: [(id: UUID, title: String, wakeAt: Date)] = []
    private var watcherStatus: WatcherStatus = .initializing
    private var undoTitle: String?
    var dailySummaryProvider: (() -> String?)?
    private var clockTimer: Timer?
    private var cardViews: [BoardCardView] = []
    private weak var activeScrollView: NSScrollView?
    private var savedScrollY: CGFloat = 0
    private var isDisplaySleeping = false
    private var isHeaderHovered = false

    private let backdropTintView = NSView()
    private let headerView = HoverTrackingHeaderView()
    private var headerLeftStack: NSStackView!
    private var headerRightStack: NSStackView!
    private var headerTitleLabel: NSTextField!
    private let statusPill = ClickablePillView()
    private let statusPillLabel = NSTextField(labelWithString: "")
    private let watcherErrorPill = ClickablePillView()
    private let watcherErrorPillLabel = NSTextField(labelWithString: "")
    private let pausedPill = ClickablePillView()
    private let pausedPillLabel = NSTextField(labelWithString: "")
    private let snoozedPill = ClickablePillView()
    private let snoozedPillLabel = NSTextField(labelWithString: "")
    private let priorityPill = NSView()
    private let priorityPillLabel = NSTextField(labelWithString: "")
    private let filterPill = ClickablePillView()
    private let filterPillLabel = NSTextField(labelWithString: "")
    private let headerClockLabel = NSTextField(labelWithString: "")
    private var hideBoardButton: PillActionButton!
    private var displayButton: PillActionButton!
    private var displayButtonMaxWidthConstraint: NSLayoutConstraint?
    private var settingsButton: PillActionButton!
    private var undoButton: PillActionButton!
    private var clearAllButton: PillActionButton!
    private let canvasContainer = NSView()

    // Standby views (updated on clock tick when empty)
    private weak var standbyIconView: NSImageView?
    private weak var standbyClockLabel: NSTextField?
    private weak var standbyDateLabel: NSTextField?
    private weak var standbySummaryLabel: NSTextField?
    private weak var standbyCenterXConstraint: NSLayoutConstraint?
    private weak var standbyCenterYConstraint: NSLayoutConstraint?
    private weak var botTickerView: BotTickerBarView?
    private var pixelShiftStep: Int = 0
    private var lastPixelShiftMinute: Int = -1

    var onGroupActivate: ((UUID) -> Void)?
    var onGroupDismiss: ((UUID) -> Void)?
    var onGroupMute: ((String) -> Void)?
    var onGroupTogglePin: ((UUID) -> Void)?
    var onGroupSnooze: ((UUID, TimeInterval) -> Void)?
    var onWakeSnoozedGroup: ((UUID) -> Void)?
    var onWakeAllSnoozed: (() -> Void)?
    var onGroupOpenLink: ((UUID, URL) -> Void)?
    var onDismissBotGroups: (() -> Void)?
    var onHideBoard: (() -> Void)?
    var onSelectDisplay: ((String, UInt32?) -> Void)?
    var onPromptCustomDisplay: (() -> Void)?
    var onOpenSettingsMenu: ((NSView) -> Void)?
    var onOpenFullDiskAccess: (() -> Void)?
    var onTogglePause: (() -> Void)?
    var onResetFilterToAll: (() -> Void)?
    var onPauseStateTransition: (() -> Void)?
    var onUndoDismissed: (() -> Void)?
    var onClearAll: (() -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect) {
        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.appearance = NSAppearance(named: .darkAqua)
        self.isFloatingPanel = true
        self.sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        self.hidesOnDeactivate = false
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.isMovable = false
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false
        self.delegate = self

        buildShell(size: frame.size)
        syncClockTimerState()
        refreshAll(highlightedGroupId: nil, pulseHighPriority: false)
    }

    func updateSharingType() {
        sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        syncClockTimerState()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        syncClockTimerState()
    }

    private func syncClockTimerState() {
        let shouldRun = !isDisplaySleeping && occlusionState.contains(.visible)
        if shouldRun {
            if clockTimer == nil {
                startClockTimer()
            } else {
                updateClocks()
            }
        } else {
            clockTimer?.invalidate()
            clockTimer = nil
        }
    }

    deinit {
        clockTimer?.invalidate()
    }

    override func close() {
        delegate = nil
        clockTimer?.invalidate()
        clockTimer = nil
        super.close()
    }

    func update(
        groups: [ChannelCardGroup],
        watcherStatus: WatcherStatus,
        highlightedGroupId: UUID?,
        pulseHighPriority: Bool,
        undoTitle: String? = nil,
        snoozedSummaries: [(id: UUID, title: String, wakeAt: Date)] = []
    ) {
        self.groups = groups
        self.watcherStatus = watcherStatus
        self.undoTitle = undoTitle
        self.snoozedSummaries = snoozedSummaries
        refreshAll(highlightedGroupId: highlightedGroupId, pulseHighPriority: pulseHighPriority)
    }

    func updateWatcherStatus(_ status: WatcherStatus) {
        self.watcherStatus = status
        updateHeaderControls()
        if groups.isEmpty {
            rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
        }
    }

    func refreshHeaderFilterPill() {
        updateHeaderControls()
    }

    func syncHeaderHoverFromCursor() {
        headerView.syncHoverFromCursor()
    }

    var headerLeftFrameForTesting: NSRect { headerLeftStack.frame }
    var headerRightFrameForTesting: NSRect { headerRightStack.frame }

    func refreshPauseState() {
        updateHeaderControls()
        if groups.isEmpty {
            rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
        } else {
            updateBackdropForCurrentState()
        }
    }

    func refreshClock() {
        updateClocks()
    }

    func refreshAppearance() {
        updateBackdropForCurrentState()
        rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
    }

    private static let pixelShiftOrbit: [(CGFloat, CGFloat)] = [
        (0, -6), (8, -10), (14, -6), (18, 0),
        (14, 6), (6, 8), (0, 6), (-8, 2),
        (-14, -4), (-18, -8), (-12, -12), (-4, -10),
    ]

    private var shouldDimStandby: Bool {
        groups.isEmpty && (
            Preferences.shared.dimStandbyMode
                || Preferences.shared.isQuietHoursActive
                || Preferences.shared.isFocusSyncPauseActive
        )
    }

    private func updateBackdropForCurrentState() {
        if shouldDimStandby {
            // True OLED black to minimize burn-in & glare on external OLEDs
            backdropTintView.layer?.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 1.0).cgColor
            standbyIconView?.alphaValue = 0.45
            standbyClockLabel?.textColor = NSColor.white.withAlphaComponent(0.42)
            standbyDateLabel?.textColor = NSColor.white.withAlphaComponent(0.30)
            let keepHeaderBright = !snoozedSummaries.isEmpty || watcherStatus.isPermissionDenied
            headerView.alphaValue = (isHeaderHovered || keepHeaderBright) ? 1.0 : 0.38
        } else {
            let alpha = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
                ? 0.96
                : Preferences.shared.backdropOpacity.alpha
            backdropTintView.layer?.backgroundColor = NSColor(
                calibratedWhite: 0.06,
                alpha: alpha
            ).cgColor
            standbyIconView?.alphaValue = 1.0
            standbyClockLabel?.textColor = .white
            standbyDateLabel?.textColor = NSColor.white.withAlphaComponent(0.65)
            headerView.alphaValue = 1.0
        }
    }

    func updateBoardFrame(_ frame: NSRect) {
        guard self.frame != frame else { return }
        setFrame(frame, display: true)
        updateHeaderControls()
        rebuildCanvas(highlightedGroupId: nil, pulseHighPriority: false)
    }

    private func startClockTimer() {
        clockTimer?.invalidate()
        let timer = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.updateClocks()
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        clockTimer = timer
        updateClockLabelsOnly()
    }

    private func updateClockLabelsOnly(now: Date = Date()) {
        let timeStr = toastTimeFormatter.string(from: now)
        headerClockLabel.stringValue = timeStr
        standbyClockLabel?.stringValue = timeStr
        standbyDateLabel?.stringValue = DedicatedBoardPanel.koreanDateFormatter.string(from: now)
        let summary = dailySummaryProvider?()
        if let summary, !summary.isEmpty {
            standbySummaryLabel?.stringValue = summary
            standbySummaryLabel?.isHidden = false
        } else {
            standbySummaryLabel?.stringValue = ""
            standbySummaryLabel?.isHidden = true
        }
        if shouldDimStandby && !MotionPreferences.shouldReduceMotion {
            let minuteBucket = Int(now.timeIntervalSince1970 / 60.0)
            if minuteBucket != lastPixelShiftMinute {
                lastPixelShiftMinute = minuteBucket
                pixelShiftStep = (pixelShiftStep + 1) % DedicatedBoardPanel.pixelShiftOrbit.count
            }
            let offset = DedicatedBoardPanel.pixelShiftOrbit[pixelShiftStep]
            standbyCenterXConstraint?.constant = offset.0
            standbyCenterYConstraint?.constant = offset.1
        } else {
            standbyCenterXConstraint?.constant = 0
            standbyCenterYConstraint?.constant = -6
        }
        for card in cardViews {
            card.updateRelativeTime(now: now)
        }
    }

    private func updateClocks() {
        updateClockLabelsOnly()
        let wasPaused = !pausedPill.isHidden
        let isNowPaused = Preferences.shared.isEffectivelyPaused
        if wasPaused != isNowPaused || Preferences.shared.hasExpiredPauseTimer {
            onPauseStateTransition?()
        }
    }

    private func buildShell(size: NSSize) {
        let rootRect = NSRect(origin: .zero, size: size)

        let effectView = NSVisualEffectView(frame: rootRect)
        effectView.autoresizingMask = [.width, .height]
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active

        backdropTintView.frame = rootRect
        backdropTintView.autoresizingMask = [.width, .height]
        backdropTintView.wantsLayer = true
        backdropTintView.layer?.backgroundColor = NSColor(
            calibratedWhite: 0.06,
            alpha: Preferences.shared.backdropOpacity.alpha
        ).cgColor
        effectView.addSubview(backdropTintView)

        // Top Header Bar
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.onHoverChanged = { [weak self] inside in
            guard let self else { return }
            self.isHeaderHovered = inside
            let keepHeaderBright = !self.snoozedSummaries.isEmpty || self.watcherStatus.isPermissionDenied
            if self.shouldDimStandby && !keepHeaderBright {
                self.headerView.alphaValue = inside ? 1.0 : 0.38
            } else {
                self.headerView.alphaValue = 1.0
            }
        }
        backdropTintView.addSubview(headerView)

        let divider = NSView()
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
        headerView.addSubview(divider)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let iconImg = (DedicatedBoardPanel.doorayIcon.copy() as? NSImage) ?? DedicatedBoardPanel.doorayIcon
        iconImg.size = NSSize(width: 24, height: 24)
        iconView.image = iconImg
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 6
        iconView.layer?.masksToBounds = true

        let titleLabel = NSTextField(labelWithString: "Dooray 알림")
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        self.headerTitleLabel = titleLabel

        configureHeaderPill(statusPill, label: statusPillLabel)
        configureHeaderPill(watcherErrorPill, label: watcherErrorPillLabel)
        configureHeaderPill(pausedPill, label: pausedPillLabel)
        configureHeaderPill(snoozedPill, label: snoozedPillLabel)
        configureHeaderPill(priorityPill, label: priorityPillLabel)
        configureHeaderPill(filterPill, label: filterPillLabel)

        statusPillLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filterPillLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 680), for: .horizontal)
        pausedPillLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 700), for: .horizontal)
        priorityPillLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        snoozedPillLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        watcherErrorPillLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerLeft = NSStackView(views: [iconView, titleLabel, statusPill, watcherErrorPill, pausedPill, snoozedPill, priorityPill, filterPill])
        headerLeft.translatesAutoresizingMaskIntoConstraints = false
        headerLeft.orientation = .horizontal
        headerLeft.alignment = .centerY
        headerLeft.spacing = frame.width < 940 ? 6 : 8
        headerLeft.detachesHiddenViews = true
        headerLeft.setHuggingPriority(.required, for: .horizontal)
        self.headerLeftStack = headerLeft

        headerClockLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium)
        headerClockLabel.textColor = NSColor.white.withAlphaComponent(0.78)
        headerClockLabel.setContentHuggingPriority(.required, for: .horizontal)
        headerClockLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        hideBoardButton = PillActionButton(
            leadingSymbol: "eye.slash",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 8,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "보드 일시 숨기기 (메뉴 막대에서 다시 보이기)",
            onTap: { [weak self] in
                self?.onHideBoard?()
            }
        )

        displayButton = PillActionButton(
            title: Preferences.shared.targetDisplayName,
            leadingSymbol: "display",
            trailingSymbol: "chevron.down",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 10,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "알림 보드를 표시할 모니터 변경",
            onTap: { [weak self] in
                self?.displayButtonTapped()
            }
        )

        settingsButton = PillActionButton(
            title: "설정",
            leadingSymbol: "gearshape.fill",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 10,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "필터 · 숨긴 대화방 · 표시 방식 설정",
            onTap: { [weak self] in
                guard let self else { return }
                self.onOpenSettingsMenu?(self.settingsButton)
            }
        )

        clearAllButton = PillActionButton(
            title: "모두 지우기",
            leadingSymbol: "trash",
            fontSize: 12,
            iconSize: 11,
            height: 24,
            horizontalPadding: 10,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "보드에 표시 중인 알림 모두 지우기",
            onTap: { [weak self] in
                self?.onClearAll?()
            }
        )

        undoButton = PillActionButton(
            leadingSymbol: "arrow.uturn.backward",
            fontSize: 12,
            iconSize: 12,
            height: 24,
            horizontalPadding: 8,
            cornerRadius: 11,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.24,
            toolTip: "방금 닫은 카드 되돌리기",
            onTap: { [weak self] in
                self?.onUndoDismissed?()
            }
        )
        undoButton.isHidden = true

        let maxDispW = displayButton.widthAnchor.constraint(lessThanOrEqualToConstant: frame.width < 1180 ? 140 : 210)
        self.displayButtonMaxWidthConstraint = maxDispW
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),
            maxDispW,
        ])

        let headerRight = NSStackView(views: [hideBoardButton, displayButton, settingsButton, headerClockLabel, undoButton, clearAllButton])
        headerRight.translatesAutoresizingMaskIntoConstraints = false
        headerRight.orientation = .horizontal
        headerRight.alignment = .centerY
        headerRight.spacing = frame.width < 940 ? 6 : 8
        headerRight.detachesHiddenViews = true
        headerRight.setHuggingPriority(.required, for: .horizontal)
        self.headerRightStack = headerRight

        headerView.addSubview(headerLeft)
        headerView.addSubview(headerRight)

        canvasContainer.translatesAutoresizingMaskIntoConstraints = false
        backdropTintView.addSubview(canvasContainer)

        NSLayoutConstraint.activate([
            headerView.leadingAnchor.constraint(equalTo: backdropTintView.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: backdropTintView.trailingAnchor),
            headerView.topAnchor.constraint(equalTo: backdropTintView.topAnchor),
            headerView.heightAnchor.constraint(equalToConstant: DedicatedBoardPanel.headerHeight),

            headerLeft.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 20),
            headerLeft.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            headerRight.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -20),
            headerRight.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),

            headerLeft.trailingAnchor.constraint(lessThanOrEqualTo: headerRight.leadingAnchor, constant: -12),

            divider.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            canvasContainer.leadingAnchor.constraint(equalTo: backdropTintView.leadingAnchor),
            canvasContainer.trailingAnchor.constraint(equalTo: backdropTintView.trailingAnchor),
            canvasContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            canvasContainer.bottomAnchor.constraint(equalTo: backdropTintView.bottomAnchor),
        ])

        self.contentView = effectView
    }

    private func configureHeaderPill(_ container: NSView, label: NSTextField) {
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -9),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
        ])
    }

    private func displayButtonTapped() {
        let menu = NSMenu()
        let activeName = Preferences.shared.targetDisplayName
        let activeScreen = ScreenResolver.resolveTargetScreen(named: activeName)
        let activeScreenId = activeScreen.flatMap { ScreenResolver.displayId(for: $0) }
        for (idx, screen) in NSScreen.screens.enumerated() {
            let w = Int(screen.frame.width)
            let h = Int(screen.frame.height)
            let mainTag = (idx == 0) ? " · 주 모니터" : ""
            let dispId = ScreenResolver.displayId(for: screen)
            let item = NSMenuItem(
                title: "\(screen.localizedName) (\(w)×\(h)\(mainTag))",
                action: #selector(boardDisplaySelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            var payload: [String: Any] = ["name": screen.localizedName]
            if let dispId { payload["id"] = dispId }
            item.representedObject = payload
            let isSelected = (activeScreenId != nil && dispId == activeScreenId)
                || (activeScreenId == nil && screen.localizedName == activeName)
            item.state = isSelected ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let customItem = NSMenuItem(
            title: "모니터 이름 직접 입력...",
            action: #selector(boardCustomDisplayTapped),
            keyEquivalent: ""
        )
        customItem.target = self
        menu.addItem(customItem)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: displayButton)
        displayButton.syncHoverFromCursor()
        headerView.syncHoverFromCursor()
    }

    @objc private func boardDisplaySelected(_ sender: NSMenuItem) {
        if let payload = sender.representedObject as? [String: Any],
           let name = payload["name"] as? String {
            onSelectDisplay?(name, payload["id"] as? UInt32)
        } else if let name = sender.representedObject as? String {
            onSelectDisplay?(name, nil)
        }
    }

    @objc private func boardCustomDisplayTapped() {
        onPromptCustomDisplay?()
    }

    private func refreshAll(highlightedGroupId: UUID?, pulseHighPriority: Bool) {
        updateHeaderControls()
        rebuildCanvas(highlightedGroupId: highlightedGroupId, pulseHighPriority: pulseHighPriority)
    }

    private func updateHeaderControls() {
        let isNarrowHeader = frame.width < 1180
        let isUltraNarrowHeader = frame.width < 840
        headerLeftStack?.spacing = frame.width < 940 ? 6 : 8
        headerRightStack?.spacing = frame.width < 940 ? 6 : 8
        headerTitleLabel.isHidden = frame.width < 1080
        displayButtonMaxWidthConstraint?.constant = isUltraNarrowHeader ? 96 : (isNarrowHeader ? 140 : 210)
        if frame.width < 760 {
            displayButton.setTitle(nil, toolTip: "알림 보드 모니터: \(Preferences.shared.targetDisplayName)")
        } else {
            displayButton.setTitle(Preferences.shared.targetDisplayName, toolTip: "알림 보드를 표시할 모니터 변경")
        }
        let mutedCount = Preferences.shared.mutedTitles.count
        if isNarrowHeader {
            settingsButton.setTitle(
                mutedCount > 0 ? "\(mutedCount)" : nil,
                toolTip: "필터 · 숨긴 대화방(\(mutedCount)) · 표시 방식 설정"
            )
        } else {
            settingsButton.setTitle(
                mutedCount > 0 ? "설정 · 숨김 \(mutedCount)" : "설정",
                toolTip: "필터 · 숨긴 대화방 · 표시 방식 설정"
            )
        }

        if let undoTitle, !undoTitle.isEmpty {
            undoButton.isHidden = false
            undoButton.toolTip = "↩ '\(undoTitle)' 되돌리기"
        } else {
            undoButton.isHidden = true
        }

        if watcherStatus.isPermissionDenied {
            watcherErrorPill.isHidden = false
            watcherErrorPill.onTap = { [weak self] in
                self?.onOpenFullDiskAccess?()
            }
            watcherErrorPill.toolTip = "클릭하여 전체 디스크 접근 권한 설정 열기"
            watcherErrorPill.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.28).cgColor
            watcherErrorPillLabel.textColor = NSColor.systemYellow
            watcherErrorPillLabel.stringValue = "⚠️ 권한 필요"
        } else if case .error = watcherStatus {
            watcherErrorPill.isHidden = false
            watcherErrorPill.onTap = nil
            watcherErrorPill.toolTip = "usernoted DB 감시 오류"
            watcherErrorPill.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor
            watcherErrorPillLabel.textColor = NSColor.systemRed
            watcherErrorPillLabel.stringValue = "⚠️ 감시 오류"
        } else {
            watcherErrorPill.isHidden = true
            watcherErrorPill.onTap = nil
            watcherErrorPill.toolTip = nil
        }

        if !groups.isEmpty {
            let totalMsgs = groups.reduce(0) { $0 + $1.messages.count }
            statusPill.isHidden = false
            statusPill.onTap = nil
            statusPill.toolTip = nil
            statusPill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
            statusPillLabel.textColor = .white
            statusPillLabel.stringValue = if isNarrowHeader {
                totalMsgs > groups.count ? "\(groups.count)개 · \(totalMsgs)건" : "대화방 \(groups.count)개"
            } else {
                totalMsgs > groups.count ? "대화방 \(groups.count)개 · \(totalMsgs)건" : "대화방 \(groups.count)개"
            }
            clearAllButton.isHidden = false
            let hasPinned = groups.contains { $0.isPinned }
            let hasUnpinned = groups.contains { !$0.isPinned }
            if hasPinned && hasUnpinned {
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "고정 제외 지우기",
                    toolTip: "고정(📌)된 카드는 유지하고 나머지 알림만 지웁니다"
                )
            } else if hasPinned {
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "고정 포함 지우기",
                    toolTip: "남아 있는 고정(📌) 카드까지 모두 지웁니다"
                )
            } else {
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "모두 지우기",
                    toolTip: "보드에 표시 중인 알림 모두 지우기"
                )
            }
        } else if watcherStatus.isPermissionDenied || !watcherErrorPill.isHidden {
            statusPill.isHidden = true
            statusPill.onTap = nil
            statusPill.toolTip = nil
            clearAllButton.isHidden = true
        } else if Preferences.shared.isEffectivelyPaused {
            statusPill.isHidden = true
            statusPill.onTap = nil
            statusPill.toolTip = nil
            clearAllButton.isHidden = true
        } else {
            statusPill.isHidden = false
            statusPill.onTap = nil
            statusPill.toolTip = nil
            statusPill.layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.22).cgColor
            statusPillLabel.textColor = NSColor.systemGreen
            statusPillLabel.stringValue = "● 대기 중"
            clearAllButton.isHidden = true
        }

        if Preferences.shared.isEffectivelyPaused {
            pausedPill.isHidden = false
            pausedPill.onTap = { [weak self] in
                self?.onTogglePause?()
            }
            pausedPill.toolTip = (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
                ? "클릭하여 1시간 동안 알림 재개"
                : "클릭하여 알림 재개"
            pausedPill.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(0.26).cgColor
            pausedPillLabel.textColor = NSColor.systemYellow
            if isNarrowHeader {
                if Preferences.shared.isPaused {
                    pausedPillLabel.stringValue = "⏸ 정지"
                } else if let until = Preferences.shared.pausedUntil, until > Date() {
                    pausedPillLabel.stringValue = "⏸ \(toastTimeFormatter.string(from: until))"
                } else if Preferences.shared.isFocusSyncPauseActive {
                    pausedPillLabel.stringValue = "🌙 집중"
                } else if Preferences.shared.isQuietHoursActive {
                    pausedPillLabel.stringValue = "🌙 방해금지"
                } else {
                    pausedPillLabel.stringValue = "⏸ 정지"
                }
            } else {
                pausedPillLabel.stringValue = Preferences.shared.pauseStatusText ?? "⏸ 일시정지됨"
            }
        } else {
            pausedPill.isHidden = true
            pausedPill.onTap = nil
            pausedPill.toolTip = nil
        }

        let highMsgCount = groups.reduce(0) { acc, grp in
            acc + grp.messages.filter { $0.priority.isHighPriority }.count
        }
        if highMsgCount > 0 {
            let hasMention = groups.contains { $0.highestPriority == .mention }
            priorityPill.isHidden = false
            priorityPill.layer?.backgroundColor = (hasMention ? NSColor.systemOrange : NSColor.systemBlue).cgColor
            priorityPillLabel.textColor = .white
            priorityPillLabel.stringValue = isUltraNarrowHeader ? "⚡\(highMsgCount)" : "중요 \(highMsgCount)건"
        } else {
            priorityPill.isHidden = true
        }

        if Preferences.shared.filterMode == .dmAndMentionOnly {
            filterPill.isHidden = false
            filterPill.onTap = { [weak self] in
                self?.onResetFilterToAll?()
            }
            filterPill.toolTip = "클릭하여 전체 알림 보기로 전환"
            filterPill.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.45).cgColor
            filterPillLabel.textColor = .white
            filterPillLabel.stringValue = isNarrowHeader ? "DM·멘션" : "DM·멘션 집중"
        } else {
            filterPill.isHidden = true
            filterPill.onTap = nil
            filterPill.toolTip = nil
        }

        if !snoozedSummaries.isEmpty {
            snoozedPill.isHidden = false
            snoozedPill.onTap = { [weak self] in
                self?.showSnoozedMenu()
            }
            snoozedPill.toolTip = "임시 보류 중인 대화방 확인 및 즉시 다시 보기"
            snoozedPill.layer?.backgroundColor = NSColor.systemIndigo.withAlphaComponent(0.32).cgColor
            snoozedPillLabel.textColor = .white
            snoozedPillLabel.stringValue = isUltraNarrowHeader ? "⏰ \(snoozedSummaries.count)" : "⏰ 보류 \(snoozedSummaries.count)건"
        } else {
            snoozedPill.isHidden = true
            snoozedPill.onTap = nil
            snoozedPill.toolTip = nil
        }

        updateClockLabelsOnly()
    }

    private func showSnoozedMenu() {
        let menu = NSMenu()
        for entry in snoozedSummaries {
            let timeStr = ContextualSnoozeHelper.formatWakeTime(entry.wakeAt)
            let item = NSMenuItem(
                title: "⏰ \(entry.title) (\(timeStr) 복귀 · 지금 보기)",
                action: #selector(wakeSnoozedMenuItemTapped(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = entry.id.uuidString
            menu.addItem(item)
        }
        if snoozedSummaries.count > 1 {
            menu.addItem(.separator())
            let allItem = NSMenuItem(
                title: "보류 중인 카드 모두 지금 다시 보기",
                action: #selector(wakeAllSnoozedMenuItemTapped),
                keyEquivalent: ""
            )
            allItem.target = self
            menu.addItem(allItem)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: snoozedPill)
        snoozedPill.syncHoverFromCursor()
        headerView.syncHoverFromCursor()
    }

    @objc private func wakeSnoozedMenuItemTapped(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onWakeSnoozedGroup?(id)
    }

    @objc private func wakeAllSnoozedMenuItemTapped() {
        onWakeAllSnoozed?()
    }

    private func rebuildCanvas(highlightedGroupId: UUID?, pulseHighPriority: Bool) {
        if let sv = activeScrollView {
            savedScrollY = sv.contentView.bounds.origin.y
        }
        activeScrollView = nil
        for sub in canvasContainer.subviews {
            sub.removeFromSuperview()
        }
        cardViews.removeAll()
        botTickerView = nil
        standbyIconView = nil
        standbyClockLabel = nil
        standbyDateLabel = nil
        standbySummaryLabel = nil
        standbyCenterXConstraint = nil
        standbyCenterYConstraint = nil

        let totalSize = frame.size
        let pad = DedicatedBoardPanel.outerPadding
        let gap = DedicatedBoardPanel.cardGap
        let canvasW = max(200, totalSize.width - pad * 2)
        let canvasH = max(160, totalSize.height - DedicatedBoardPanel.headerHeight - pad * 2)

        if groups.isEmpty {
            savedScrollY = 0
            buildStandbyView(in: canvasContainer)
            updateBackdropForCurrentState()
            return
        }
        updateBackdropForCurrentState()

        let mainGroups = groups.filter { $0.isPinned || $0.highestPriority != .bot }
        let botGroups = groups.filter { !$0.isPinned && $0.highestPriority == .bot }

        let displayGroups: [ChannelCardGroup]
        let upperCanvasY: CGFloat
        let upperCanvasH: CGFloat

        if !mainGroups.isEmpty && !botGroups.isEmpty {
            let tickerH: CGFloat = ceil(38 * Preferences.shared.fontScale.multiplier)
            let tickerGap: CGFloat = 10
            let tickerFrame = NSRect(x: pad, y: pad, width: canvasW, height: tickerH)
            let ticker = BotTickerBarView(
                frame: tickerFrame,
                botGroups: botGroups,
                onActivate: { [weak self] anchor in
                    self?.showBotTickerMenu(from: anchor, botGroups: botGroups)
                },
                onDismissAll: { [weak self] in
                    self?.onDismissBotGroups?()
                }
            )
            botTickerView = ticker
            canvasContainer.addSubview(ticker)

            displayGroups = mainGroups
            upperCanvasY = pad + tickerH + tickerGap
            upperCanvasH = max(140, canvasH - tickerH - tickerGap)
        } else {
            displayGroups = groups
            upperCanvasY = pad
            upperCanvasH = canvasH
        }

        let count = displayGroups.count
        if count >= 7 {
            buildScrollableGrid(
                displayGroups: displayGroups,
                canvasX: pad,
                canvasY: upperCanvasY,
                canvasW: canvasW,
                canvasH: upperCanvasH,
                gap: gap,
                highlightedGroupId: highlightedGroupId,
                pulseHighPriority: pulseHighPriority
            )
            return
        }
        savedScrollY = 0

        let flippedCanvas = FlippedView(frame: NSRect(x: pad, y: upperCanvasY, width: canvasW, height: upperCanvasH))
        canvasContainer.addSubview(flippedCanvas)

        let specs = computeCardSpecs(count: count, width: canvasW, height: upperCanvasH, gap: gap)
        for (idx, grp) in displayGroups.enumerated() where idx < specs.count {
            let (rect, scale) = specs[idx]
            let isTarget = (highlightedGroupId == grp.id)
            let card = makeCardView(frame: rect, group: grp, isHighlighted: isTarget || idx == 0, scale: scale)
            flippedCanvas.addSubview(card)
            cardViews.append(card)
            if isTarget {
                animateCardEntrance(card)
                if pulseHighPriority {
                    card.triggerBorderPulse()
                }
            }
        }
    }

    private func buildStandbyView(in container: NSView) {
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        let iconImg = (DedicatedBoardPanel.doorayIcon.copy() as? NSImage) ?? DedicatedBoardPanel.doorayIcon
        iconImg.size = NSSize(width: 52, height: 52)
        iconView.image = iconImg
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 12
        iconView.layer?.masksToBounds = true
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 52),
            iconView.heightAnchor.constraint(equalToConstant: 52),
        ])

        let now = Date()
        let bigClock = NSTextField(labelWithString: toastTimeFormatter.string(from: now))
        bigClock.font = NSFont.monospacedDigitSystemFont(ofSize: 56, weight: .light)
        bigClock.textColor = .white

        let dateLbl = NSTextField(labelWithString: DedicatedBoardPanel.koreanDateFormatter.string(from: now))
        dateLbl.font = NSFont.systemFont(ofSize: 18, weight: .regular)
        dateLbl.textColor = NSColor.white.withAlphaComponent(0.65)

        let statusMsg: String
        let statusColor: NSColor
        if watcherStatus.isPermissionDenied {
            statusMsg = "전체 디스크 접근 권한을 허용해 주세요"
            statusColor = NSColor.systemYellow
        } else if case .error(let msg) = watcherStatus {
            statusMsg = "알림 감시 오류: \(msg)"
            statusColor = NSColor.systemRed
        } else if Preferences.shared.isEffectivelyPaused {
            if Preferences.shared.isPaused {
                statusMsg = "알림이 일시정지되었습니다"
            } else if let until = Preferences.shared.pausedUntil, until > Date() {
                statusMsg = "\(toastTimeFormatter.string(from: until))까지 알림이 일시정지되었습니다"
            } else if Preferences.shared.isFocusSyncPauseActive {
                statusMsg = "macOS 집중 모드가 활성화되어 알림이 일시정지되었습니다"
            } else if Preferences.shared.isQuietHoursActive {
                statusMsg = "방해 금지 시간 중입니다 (\(Preferences.shared.quietHoursOption.displayTitle))"
            } else {
                statusMsg = "알림이 일시정지되었습니다"
            }
            statusColor = NSColor.systemYellow
        } else if watcherStatus == .appNotFound {
            statusMsg = "두레이 앱 알림 기록 대기 중"
            statusColor = NSColor.white.withAlphaComponent(0.55)
        } else if !snoozedSummaries.isEmpty, let earliest = snoozedSummaries.map({ $0.wakeAt }).min() {
            let wakeText = ContextualSnoozeHelper.formatWakeTime(earliest, relativeTo: now)
            statusMsg = "임시 보류 중인 알림 \(snoozedSummaries.count)건 (\(wakeText) 복귀)"
            statusColor = NSColor.systemIndigo.blended(withFraction: 0.45, of: .white) ?? .white
        } else if Preferences.shared.filterMode == .dmAndMentionOnly {
            statusMsg = "1:1 DM · @멘션 알림 대기 중"
            statusColor = NSColor.white.withAlphaComponent(0.55)
        } else {
            statusMsg = "새로운 두레이 알림 대기 중"
            statusColor = NSColor.white.withAlphaComponent(0.50)
        }

        let subtitleLbl = NSTextField(labelWithString: statusMsg)
        subtitleLbl.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        subtitleLbl.textColor = statusColor

        let currentSummary = dailySummaryProvider?() ?? ""
        let summaryLbl = NSTextField(labelWithString: currentSummary)
        summaryLbl.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        summaryLbl.textColor = NSColor.white.withAlphaComponent(0.36)
        summaryLbl.isHidden = currentSummary.isEmpty

        var stackViews: [NSView] = [iconView, bigClock, dateLbl, subtitleLbl, summaryLbl]
        if watcherStatus.isPermissionDenied {
            let fdaButton = PillActionButton(
                title: "전체 디스크 접근 권한 설정 열기",
                leadingSymbol: "lock.shield.fill",
                fontSize: 13,
                iconSize: 13,
                height: 34,
                horizontalPadding: 14,
                cornerRadius: 10,
                baseAlpha: 0.22,
                hoverAlpha: 0.34,
                borderAlpha: 0.42,
                toolTip: "시스템 설정 → 개인정보 보호 및 보안 → 전체 디스크 접근 권한 열기",
                onTap: { [weak self] in
                    self?.onOpenFullDiskAccess?()
                }
            )
            stackViews.append(fdaButton)
        } else if Preferences.shared.isEffectivelyPaused {
            let resumeButton = PillActionButton(
                title: (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
                    ? "1시간 알림 재개"
                    : "알림 재개",
                leadingSymbol: "play.fill",
                fontSize: 13,
                iconSize: 12,
                height: 32,
                horizontalPadding: 14,
                cornerRadius: 10,
                baseAlpha: 0.20,
                hoverAlpha: 0.32,
                borderAlpha: 0.38,
                toolTip: "일시정지 해제 및 알림 감시 재개",
                onTap: { [weak self] in
                    self?.onTogglePause?()
                }
            )
            stackViews.append(resumeButton)
        } else if !snoozedSummaries.isEmpty {
            let wakeAllButton = PillActionButton(
                title: "보류 알림 모두 지금 보기",
                leadingSymbol: "clock.arrow.circlepath",
                fontSize: 13,
                iconSize: 12,
                height: 32,
                horizontalPadding: 14,
                cornerRadius: 10,
                baseAlpha: 0.20,
                hoverAlpha: 0.32,
                borderAlpha: 0.38,
                toolTip: "임시 보류된 대화방 카드를 보드에 즉시 복귀시킵니다",
                onTap: { [weak self] in
                    self?.onWakeAllSnoozed?()
                }
            )
            stackViews.append(wakeAllButton)
        }

        let stack = NSStackView(views: stackViews)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.detachesHiddenViews = true
        stack.spacing = 8
        stack.setCustomSpacing(12, after: iconView)
        stack.setCustomSpacing(16, after: dateLbl)
        if watcherStatus.isPermissionDenied || Preferences.shared.isEffectivelyPaused || !snoozedSummaries.isEmpty {
            stack.setCustomSpacing(14, after: summaryLbl)
        }

        container.addSubview(stack)
        let initialOffset: (CGFloat, CGFloat) = (shouldDimStandby && !MotionPreferences.shouldReduceMotion)
            ? DedicatedBoardPanel.pixelShiftOrbit[pixelShiftStep % DedicatedBoardPanel.pixelShiftOrbit.count]
            : (0, -6)
        let centerX = stack.centerXAnchor.constraint(equalTo: container.centerXAnchor, constant: initialOffset.0)
        let centerY = stack.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: initialOffset.1)
        NSLayoutConstraint.activate([centerX, centerY])

        self.standbyIconView = iconView
        self.standbyClockLabel = bigClock
        self.standbyDateLabel = dateLbl
        self.standbySummaryLabel = summaryLbl
        self.standbyCenterXConstraint = centerX
        self.standbyCenterYConstraint = centerY
    }

    private func buildScrollableGrid(
        displayGroups: [ChannelCardGroup],
        canvasX: CGFloat,
        canvasY: CGFloat,
        canvasW: CGFloat,
        canvasH: CGFloat,
        gap: CGFloat,
        highlightedGroupId: UUID?,
        pulseHighPriority: Bool
    ) {
        let scrollView = NSScrollView(frame: NSRect(x: canvasX, y: canvasY, width: canvasW, height: canvasH))
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let cols = canvasW < 840 ? 2 : 3
        let cardW = floor((canvasW - gap * CGFloat(cols - 1)) / CGFloat(cols))
        let cardH: CGFloat = ceil(186 * Preferences.shared.fontScale.multiplier)
        let rows = Int(ceil(Double(displayGroups.count) / Double(cols)))
        let docH = max(canvasH, CGFloat(rows) * cardH + CGFloat(max(0, rows - 1)) * gap)

        let docView = FlippedView(frame: NSRect(x: 0, y: 0, width: canvasW, height: docH))
        var highlightedRect: NSRect?
        for (idx, grp) in displayGroups.enumerated() {
            let row = idx / cols
            let col = idx % cols
            let x = CGFloat(col) * (cardW + gap)
            let y = CGFloat(row) * (cardH + gap)
            let rect = NSRect(x: x, y: y, width: cardW, height: cardH)
            let isTarget = (highlightedGroupId == grp.id)
            if isTarget {
                highlightedRect = rect
            }
            let card = makeCardView(frame: rect, group: grp, isHighlighted: isTarget || idx == 0, scale: .dense)
            docView.addSubview(card)
            cardViews.append(card)
            if isTarget {
                animateCardEntrance(card)
                if pulseHighPriority {
                    card.triggerBorderPulse()
                }
            }
        }

        scrollView.documentView = docView
        canvasContainer.addSubview(scrollView)
        activeScrollView = scrollView
        let maxScrollY = max(0, docH - canvasH)
        let clampedY = max(0, min(savedScrollY, maxScrollY))
        var targetY = clampedY
        if let highlightedRect {
            if highlightedRect.minY < clampedY {
                targetY = max(0, highlightedRect.minY)
            } else if highlightedRect.maxY > clampedY + canvasH {
                targetY = min(maxScrollY, highlightedRect.maxY - canvasH)
            }
        }
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func buildBotTickerMenu(for botGroups: [ChannelCardGroup]) -> NSMenu {
        let menu = NSMenu()
        for grp in botGroups {
            let latest = grp.messages.first
            let rawSnippet = (latest?.attachment?.title ?? latest?.cleanBody ?? "")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = rawSnippet.isEmpty ? "" : " — \(String(rawSnippet.prefix(34)))"
            let itemTitle = "[\(grp.title)] (\(grp.messages.count)건)\(snippet)"

            let item = NSMenuItem(title: itemTitle, action: #selector(botTickerOpenGroup(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = grp.id.uuidString
            item.toolTip = "클릭하여 Dooray에서 바로 열기"
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let manageRoot = NSMenuItem(title: "개별 관리 (고정 · 링크 · 숨기기 · 닫기)", action: nil, keyEquivalent: "")
        let manageSub = NSMenu()
        for grp in botGroups {
            let subRoot = NSMenuItem(title: "[\(grp.title)] (\(grp.messages.count)건)", action: nil, keyEquivalent: "")
            let sub = NSMenu()

            let pinSub = NSMenuItem(title: "📌 상단 고정", action: #selector(botTickerPinGroup(_:)), keyEquivalent: "")
            pinSub.target = self
            pinSub.representedObject = grp.id.uuidString
            sub.addItem(pinSub)

            if let url = grp.messages.compactMap({ $0.attachment?.validLinkURL }).first {
                let linkSub = NSMenuItem(title: "🔗 첨부 링크 열기", action: #selector(botTickerOpenAttachmentLink(_:)), keyEquivalent: "")
                linkSub.target = self
                linkSub.representedObject = ["id": grp.id.uuidString, "url": url]
                sub.addItem(linkSub)
            }

            let muteSub = NSMenuItem(title: "🔕 이 대화방 숨기기", action: #selector(botTickerMuteGroup(_:)), keyEquivalent: "")
            muteSub.target = self
            muteSub.representedObject = grp.title
            sub.addItem(muteSub)

            let dismissSub = NSMenuItem(title: "✕ 이 알림 닫기", action: #selector(botTickerDismissGroup(_:)), keyEquivalent: "")
            dismissSub.target = self
            dismissSub.representedObject = grp.id.uuidString
            sub.addItem(dismissSub)

            subRoot.submenu = sub
            manageSub.addItem(subRoot)
        }
        manageRoot.submenu = manageSub
        menu.addItem(manageRoot)

        let clearAll = NSMenuItem(title: "✕ 봇/뉴스 알림 모두 비우기", action: #selector(botTickerDismissAll), keyEquivalent: "")
        clearAll.target = self
        menu.addItem(clearAll)
        return menu
    }

    private func showBotTickerMenu(from anchor: NSView, botGroups: [ChannelCardGroup]) {
        let menu = buildBotTickerMenu(for: botGroups)
        let desiredY = anchor.bounds.height + 6 + menu.size.height
        let maxY = max(anchor.bounds.height + 6, frame.height - DedicatedBoardPanel.headerHeight - 24)
        menu.popUp(positioning: nil, at: NSPoint(x: 12, y: min(desiredY, maxY)), in: anchor)
        botTickerView?.syncHoverFromCursor()
    }

    @objc private func botTickerOpenGroup(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onGroupActivate?(id)
    }

    @objc private func botTickerPinGroup(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onGroupTogglePin?(id)
    }

    @objc private func botTickerOpenAttachmentLink(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let str = info["id"] as? String,
              let id = UUID(uuidString: str),
              let url = info["url"] as? URL else { return }
        onGroupOpenLink?(id, url)
    }

    @objc private func botTickerMuteGroup(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        onGroupMute?(title)
    }

    @objc private func botTickerDismissGroup(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onGroupDismiss?(id)
    }

    @objc private func botTickerDismissAll() {
        onDismissBotGroups?()
    }

    private func computeCardSpecs(count: Int, width: CGFloat, height: CGFloat, gap: CGFloat) -> [(NSRect, CardScale)] {
        let halfW = floor((width - gap) / 2.0)
        let rightHalfW = width - gap - halfW
        let halfH = floor((height - gap) / 2.0)
        let bottomHalfH = height - gap - halfH
        let thirdW = floor((width - gap * 2.0) / 3.0)
        let isPortrait = height > width * 1.15

        if isPortrait {
            switch count {
            case 1:
                return [(NSRect(x: 0, y: 0, width: width, height: height), .hero)]
            case 2:
                return [
                    (NSRect(x: 0, y: 0, width: width, height: halfH), .large),
                    (NSRect(x: 0, y: halfH + gap, width: width, height: bottomHalfH), .large),
                ]
            case 3:
                if width < 700 {
                    let h1 = floor((height - gap * 2.0) * 0.40)
                    let rem = height - gap * 2.0 - h1
                    let h2 = floor(rem / 2.0)
                    let h3 = rem - h2
                    return [
                        (NSRect(x: 0, y: 0, width: width, height: h1), .large),
                        (NSRect(x: 0, y: h1 + gap, width: width, height: h2), .medium),
                        (NSRect(x: 0, y: h1 + gap + h2 + gap, width: width, height: h3), .medium),
                    ]
                } else {
                    let topH = floor((height - gap) * 0.44)
                    let botH = height - gap - topH
                    return [
                        (NSRect(x: 0, y: 0, width: width, height: topH), .large),
                        (NSRect(x: 0, y: topH + gap, width: halfW, height: botH), .medium),
                        (NSRect(x: halfW + gap, y: topH + gap, width: rightHalfW, height: botH), .medium),
                    ]
                }
            case 4:
                if width < 700 {
                    let rowH = floor((height - gap * 3.0) / 4.0)
                    let lastH = height - (rowH * 3.0 + gap * 3.0)
                    return [
                        (NSRect(x: 0, y: 0, width: width, height: rowH), .compact),
                        (NSRect(x: 0, y: rowH + gap, width: width, height: rowH), .compact),
                        (NSRect(x: 0, y: (rowH + gap) * 2.0, width: width, height: rowH), .compact),
                        (NSRect(x: 0, y: (rowH + gap) * 3.0, width: width, height: lastH), .compact),
                    ]
                } else {
                    return [
                        (NSRect(x: 0, y: 0, width: halfW, height: halfH), .medium),
                        (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: halfH), .medium),
                        (NSRect(x: 0, y: halfH + gap, width: halfW, height: bottomHalfH), .medium),
                        (NSRect(x: halfW + gap, y: halfH + gap, width: rightHalfW, height: bottomHalfH), .medium),
                    ]
                }
            case 5:
                let rowH = floor((height - gap * 2.0) / 3.0)
                let lastH = height - (rowH * 2.0 + gap * 2.0)
                return [
                    (NSRect(x: 0, y: 0, width: width, height: rowH), .medium),
                    (NSRect(x: 0, y: rowH + gap, width: halfW, height: rowH), .compact),
                    (NSRect(x: halfW + gap, y: rowH + gap, width: rightHalfW, height: rowH), .compact),
                    (NSRect(x: 0, y: (rowH + gap) * 2.0, width: halfW, height: lastH), .compact),
                    (NSRect(x: halfW + gap, y: (rowH + gap) * 2.0, width: rightHalfW, height: lastH), .compact),
                ]
            case 6:
                let rowH = floor((height - gap * 2.0) / 3.0)
                let lastH = height - (rowH * 2.0 + gap * 2.0)
                return [
                    (NSRect(x: 0, y: 0, width: halfW, height: rowH), .compact),
                    (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: rowH), .compact),
                    (NSRect(x: 0, y: rowH + gap, width: halfW, height: rowH), .compact),
                    (NSRect(x: halfW + gap, y: rowH + gap, width: rightHalfW, height: rowH), .compact),
                    (NSRect(x: 0, y: (rowH + gap) * 2.0, width: halfW, height: lastH), .compact),
                    (NSRect(x: halfW + gap, y: (rowH + gap) * 2.0, width: rightHalfW, height: lastH), .compact),
                ]
            default:
                return []
            }
        }

        switch count {
        case 1:
            return [(NSRect(x: 0, y: 0, width: width, height: height), .hero)]
        case 2:
            return [
                (NSRect(x: 0, y: 0, width: halfW, height: height), .large),
                (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: height), .large),
            ]
        case 3:
            let leftW = floor((width - gap) * 0.524)
            let rightW = width - gap - leftW
            return [
                (NSRect(x: 0, y: 0, width: leftW, height: height), .large),
                (NSRect(x: leftW + gap, y: 0, width: rightW, height: halfH), .medium),
                (NSRect(x: leftW + gap, y: halfH + gap, width: rightW, height: bottomHalfH), .medium),
            ]
        case 4:
            return [
                (NSRect(x: 0, y: 0, width: halfW, height: halfH), .medium),
                (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: halfH), .medium),
                (NSRect(x: 0, y: halfH + gap, width: halfW, height: bottomHalfH), .medium),
                (NSRect(x: halfW + gap, y: halfH + gap, width: rightHalfW, height: bottomHalfH), .medium),
            ]
        case 5:
            let thirdW3 = width - (thirdW * 2.0 + gap * 2.0)
            return [
                (NSRect(x: 0, y: 0, width: halfW, height: halfH), .medium),
                (NSRect(x: halfW + gap, y: 0, width: rightHalfW, height: halfH), .medium),
                (NSRect(x: 0, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: thirdW + gap, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: (thirdW + gap) * 2.0, y: halfH + gap, width: thirdW3, height: bottomHalfH), .compact),
            ]
        case 6:
            let thirdW3 = width - (thirdW * 2.0 + gap * 2.0)
            return [
                (NSRect(x: 0, y: 0, width: thirdW, height: halfH), .compact),
                (NSRect(x: thirdW + gap, y: 0, width: thirdW, height: halfH), .compact),
                (NSRect(x: (thirdW + gap) * 2.0, y: 0, width: thirdW3, height: halfH), .compact),
                (NSRect(x: 0, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: thirdW + gap, y: halfH + gap, width: thirdW, height: bottomHalfH), .compact),
                (NSRect(x: (thirdW + gap) * 2.0, y: halfH + gap, width: thirdW3, height: bottomHalfH), .compact),
            ]
        default:
            return []
        }
    }

    private func makeCardView(frame: NSRect, group: ChannelCardGroup, isHighlighted: Bool, scale: CardScale) -> BoardCardView {
        let groupId = group.id
        let roomTitle = group.title
        return BoardCardView(
            frame: frame,
            group: group,
            isHighlighted: isHighlighted,
            scale: scale,
            onActivate: { [weak self] in
                self?.onGroupActivate?(groupId)
            },
            onDismiss: { [weak self] in
                self?.onGroupDismiss?(groupId)
            },
            onMute: { [weak self] in
                self?.onGroupMute?(roomTitle)
            },
            onTogglePin: { [weak self] in
                self?.onGroupTogglePin?(groupId)
            },
            onSnooze: { [weak self] duration in
                self?.onGroupSnooze?(groupId, duration)
            },
            onOpenAttachmentLink: { [weak self] url in
                self?.onGroupOpenLink?(groupId, url)
            }
        )
    }

    private func animateCardEntrance(_ card: NSView) {
        if MotionPreferences.shouldReduceMotion {
            card.alphaValue = 1.0
            return
        }
        card.alphaValue = 0.25
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            card.animator().alphaValue = 1.0
        }
    }
}

final class ToastManager {
    private let maxVisibleToasts = 4
    private let maxBoardGroups = 30
    private let maxMessagesPerGroup = 8
    private let maxDismissedHistory = 15
    private let margin: CGFloat = 16
    private let gap: CGFloat = 10

    private var activePanels: [ToastPanel] = []
    private var boardPanel: DedicatedBoardPanel?
    private(set) var boardGroups: [ChannelCardGroup] = []
    private(set) var snoozedCards: [(group: ChannelCardGroup, wakeAt: Date)] = []
    private var snoozedWakeTimer: Timer?
    private(set) var dismissedHistory: [ChannelCardGroup] = []
    private var lastWatcherStatus: WatcherStatus = .initializing
    private(set) var recentTitles: [String] = []
    private(set) var isScreenLocked = false
    private var isDisplaySleeping = false
    private var dailyHandledCount = 0
    private var dailyCountDayKey = ""
    private var lastHandledDate: Date?
    private var countedHandledMessageIds: Set<UUID> = []
    private var countedHandledMessageOrder: [UUID] = []

    private static let dayKeyFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.locale = Locale(identifier: "en_US_POSIX")
        return df
    }()

    var onActiveCountChanged: ((Int) -> Void)?
    var onPromotedToMention: (() -> Void)?
    var resolveMemberId: (() -> String?)?
    var onSelectDisplayRequested: ((String, UInt32?) -> Void)?
    var onPromptCustomDisplayRequested: (() -> Void)?
    var onOpenSettingsMenuRequested: ((NSView) -> Void)?
    var onOpenFullDiskAccessRequested: (() -> Void)?
    var onTogglePauseRequested: (() -> Void)?
    var onResetFilterToAllRequested: (() -> Void)?
    var onHideBoardRequested: (() -> Void)?
    var onPauseStateTransitionRequested: (() -> Void)?

    private var dailySummaryText: String? {
        let today = ToastManager.dayKeyFormatter.string(from: Date())
        guard dailyCountDayKey == today, dailyHandledCount > 0, let lastHandledDate else {
            return nil
        }
        return "오늘 확인한 알림 \(dailyHandledCount)건 · 마지막 \(toastTimeFormatter.string(from: lastHandledDate))"
    }

    private func recordHandledMessages(_ messages: [DoorayNotification]) {
        let now = Date()
        let today = ToastManager.dayKeyFormatter.string(from: now)
        if dailyCountDayKey != today {
            dailyCountDayKey = today
            dailyHandledCount = 0
            countedHandledMessageIds.removeAll(keepingCapacity: false)
            countedHandledMessageOrder.removeAll(keepingCapacity: false)
        }
        var added = 0
        for msg in messages where !msg.isTest {
            if countedHandledMessageIds.insert(msg.id).inserted {
                countedHandledMessageOrder.append(msg.id)
                added += 1
            }
        }
        if countedHandledMessageOrder.count > 2000 {
            let excess = countedHandledMessageOrder.count - 2000
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        guard added > 0 else { return }
        dailyHandledCount += added
        lastHandledDate = now
    }

    func purgeCachesOnMemoryPressure(critical: Bool) {
        let maxHistory = critical ? 5 : 8
        if dismissedHistory.count > maxHistory {
            dismissedHistory = Array(dismissedHistory.prefix(maxHistory))
        }
        let maxHandledIds = critical ? 500 : 1000
        if countedHandledMessageOrder.count > maxHandledIds {
            let excess = countedHandledMessageOrder.count - maxHandledIds
            for oldId in countedHandledMessageOrder.prefix(excess) {
                countedHandledMessageIds.remove(oldId)
            }
            countedHandledMessageOrder.removeFirst(excess)
        }
        if critical && recentTitles.count > 5 {
            recentTitles = Array(recentTitles.prefix(5))
        }
    }

    func stop() {
        snoozedWakeTimer?.invalidate()
        snoozedWakeTimer = nil
    }

    var totalHighPriorityRoomCount: Int {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            return boardGroups.filter { $0.highestPriority.isHighPriority }.count
        }
        return activePanels.filter { $0.notification.priority.isHighPriority }.count
    }

    var hasPinnedGroups: Bool {
        Preferences.shared.displayStyle == .dedicatedBoard && boardGroups.contains { $0.isPinned }
    }

    var hasUnpinnedGroups: Bool {
        Preferences.shared.displayStyle == .dedicatedBoard
            ? boardGroups.contains { !$0.isPinned }
            : !activePanels.isEmpty
    }

    func cachedAttachment(forNotificationId id: UUID) -> NotificationAttachment? {
        for grp in boardGroups {
            if let att = grp.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        for entry in snoozedCards {
            if let att = entry.group.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        if let att = activePanels.first(where: { $0.notification.id == id })?.notification.attachment {
            return att
        }
        for grp in dismissedHistory {
            if let att = grp.messages.first(where: { $0.id == id })?.attachment {
                return att
            }
        }
        return nil
    }

    var activePanelsCountForTesting: Int { activePanels.count }
    var visibleCount: Int {
        Preferences.shared.displayStyle == .dedicatedBoard ? boardGroups.count : activePanels.count
    }

    var visibleHighPriorityCount: Int {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            return boardGroups.reduce(0) { acc, grp in
                acc + grp.messages.filter { $0.priority.isHighPriority }.count
            }
        }
        return activePanels.filter { $0.notification.priority.isHighPriority }.count
    }

    var activeCount: Int { visibleCount }

    var activeHighPriorityItems: [(id: UUID, title: String, priority: NotificationPriority, snippet: String)] {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            return boardGroups
                .filter { $0.highestPriority.isHighPriority }
                .prefix(6)
                .map { grp in
                    let raw = grp.messages.first?.attachment?.title ?? grp.messages.first?.cleanBody ?? ""
                    let clean = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    return (id: grp.id, title: grp.title, priority: grp.highestPriority, snippet: clean)
                }
        }
        return activePanels.reversed()
            .filter { $0.notification.priority.isHighPriority }
            .prefix(6)
            .map { p in
                let raw = p.notification.attachment?.title ?? p.notification.cleanBody
                let clean = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                return (id: p.notification.id, title: p.notification.title, priority: p.notification.priority, snippet: clean)
            }
    }

    private var currentSnoozedSummaries: [(id: UUID, title: String, wakeAt: Date)] {
        snoozedCards
            .sorted { $0.wakeAt < $1.wakeAt }
            .map { (id: $0.group.id, title: $0.group.title, wakeAt: $0.wakeAt) }
    }

    private func updateBoardPanel(highlightedGroupId: UUID? = nil, pulseHighPriority: Bool = false) {
        boardPanel?.update(
            groups: boardGroups,
            watcherStatus: lastWatcherStatus,
            highlightedGroupId: highlightedGroupId,
            pulseHighPriority: pulseHighPriority,
            undoTitle: dismissedHistory.first?.title,
            snoozedSummaries: currentSnoozedSummaries
        )
    }

    func syncBoardHeaderHover() {
        boardPanel?.syncHeaderHoverFromCursor()
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        boardPanel?.setDisplaySleeping(sleeping)
    }

    func setScreenLocked(_ locked: Bool) {
        guard isScreenLocked != locked else { return }
        isScreenLocked = locked
        if locked {
            closeBoardPanel()
            dismissAllBanners(animated: false, countAsHandled: false)
            logMessage("[app] screen locked; overlay panels hidden")
        } else {
            pruneExpiredNotifications()
            wakeDueSnoozedGroups()
            ensureBoardVisibleIfNeeded()
            refreshPauseState()
            logMessage("[app] screen unlocked; overlay panels restored")
        }
    }

    func refreshSharingType() {
        boardPanel?.updateSharingType()
        for p in activePanels {
            p.updateSharingType()
        }
    }

    func ensureBoardVisibleIfNeeded(refreshHeader: Bool = true) {
        let targetName = Preferences.shared.targetDisplayName
        guard !isScreenLocked,
              Preferences.shared.displayStyle == .dedicatedBoard,
              !Preferences.shared.isBoardHidden else {
            closeBoardPanel()
            return
        }
        guard let screen = ScreenResolver.resolveTargetScreen(named: targetName) else {
            closeBoardPanel()
            return
        }

        if let existing = boardPanel {
            existing.updateSharingType()
            existing.updateBoardFrame(screen.frame)
            if refreshHeader {
                existing.refreshHeaderFilterPill()
            }
            existing.orderFrontRegardless()
            return
        }

        let panel = DedicatedBoardPanel(frame: screen.frame)
        panel.onGroupActivate = { [weak self] id in
            guard let self else { return }
            let chId = self.boardGroups.first(where: { $0.id == id })?.channelId
            self.openDoorayApp(channelId: chId)
            self.removeBoardGroup(id: id)
        }
        panel.onGroupDismiss = { [weak self] id in
            self?.removeBoardGroup(id: id)
        }
        panel.onGroupMute = { [weak self] title in
            self?.muteRoom(title: title)
        }
        panel.onGroupTogglePin = { [weak self] id in
            self?.togglePin(id: id)
        }
        panel.onGroupSnooze = { [weak self] id, duration in
            self?.snoozeGroup(id: id, duration: duration)
        }
        panel.onWakeSnoozedGroup = { [weak self] id in
            self?.wakeSnoozedGroup(id: id)
        }
        panel.onWakeAllSnoozed = { [weak self] in
            self?.wakeAllSnoozedGroups()
        }
        panel.onGroupOpenLink = { [weak self] id, url in
            NSWorkspace.shared.open(url)
            self?.removeBoardGroup(id: id)
            logMessage("[board] opened attachment link: \(url.absoluteString)")
        }
        panel.onDismissBotGroups = { [weak self] in
            self?.dismissBotGroups()
        }
        panel.onHideBoard = { [weak self] in
            self?.onHideBoardRequested?()
        }
        panel.onSelectDisplay = { [weak self] name, displayId in
            self?.onSelectDisplayRequested?(name, displayId)
        }
        panel.onPromptCustomDisplay = { [weak self] in
            self?.onPromptCustomDisplayRequested?()
        }
        panel.onOpenSettingsMenu = { [weak self] anchor in
            self?.onOpenSettingsMenuRequested?(anchor)
        }
        panel.onOpenFullDiskAccess = { [weak self] in
            self?.onOpenFullDiskAccessRequested?()
        }
        panel.onTogglePause = { [weak self] in
            self?.onTogglePauseRequested?()
        }
        panel.onResetFilterToAll = { [weak self] in
            self?.onResetFilterToAllRequested?()
        }
        panel.onPauseStateTransition = { [weak self] in
            self?.onPauseStateTransitionRequested?()
        }
        panel.onUndoDismissed = { [weak self] in
            _ = self?.restoreLastDismissed()
        }
        panel.onClearAll = { [weak self] in
            self?.clearBoard()
        }
        panel.dailySummaryProvider = { [weak self] in
            self?.dailySummaryText
        }
        panel.setDisplaySleeping(isDisplaySleeping)
        panel.update(
            groups: boardGroups,
            watcherStatus: lastWatcherStatus,
            highlightedGroupId: nil,
            pulseHighPriority: false,
            undoTitle: dismissedHistory.first?.title,
            snoozedSummaries: currentSnoozedSummaries
        )
        panel.orderFrontRegardless()
        boardPanel = panel
        logMessage("[board] opened always-on board on '\(screen.localizedName)' frame=\(NSStringFromRect(screen.frame))")
    }

    func updateWatcherStatus(_ status: WatcherStatus) {
        lastWatcherStatus = status
        boardPanel?.updateWatcherStatus(status)
    }

    private func recordRecentTitle(_ title: String) {
        recentTitles.removeAll { $0 == title }
        recentTitles.insert(title, at: 0)
        if recentTitles.count > 15 {
            recentTitles = Array(recentTitles.prefix(15))
        }
    }

    func show(_ notification: DoorayNotification, bypassFilter: Bool = false) {
        showBatch([notification], bypassFilter: bypassFilter)
    }

    func showBatch(_ notifications: [DoorayNotification], bypassFilter: Bool = false) {
        guard !notifications.isEmpty else { return }

        if Preferences.shared.displayStyle != .dedicatedBoard {
            for notification in notifications {
                showBanner(notification, bypassFilter: bypassFilter)
            }
            return
        }

        var acceptedCount = 0
        var lastTargetGroupId: UUID?
        var anyHighPriority = false
        var lastTitle = ""
        var lastPriority: NotificationPriority = .group
        var lastMsgCount = 0
        var wokeSnoozed = false

        for notification in notifications {
            recordRecentTitle(notification.title)
            if !bypassFilter && Preferences.shared.isMuted(notification.title) {
                logMessage("[board] muted title='\(notification.title)'; skipping")
                continue
            }
            if !bypassFilter && Preferences.shared.filterMode == .dmAndMentionOnly && !notification.priority.isHighPriority {
                logMessage("[board] filtered out (\(notification.priority.logLabel)) title='\(notification.title)'")
                continue
            }
            if wakeMatchingSnoozedGroupIfNeeded(channelId: notification.channelId, title: notification.title) {
                wokeSnoozed = true
            }
            let (groupId, msgCount) = upsertBoardNotification(notification)
            acceptedCount += 1
            lastTargetGroupId = groupId
            lastTitle = notification.title
            lastPriority = notification.priority
            lastMsgCount = msgCount
            if notification.priority.isHighPriority {
                anyHighPriority = true
            }
        }

        guard acceptedCount > 0 else { return }
        if wokeSnoozed {
            scheduleSnoozedWakeTimer()
        }

        for p in activePanels {
            dismiss(p, animated: false, countAsHandled: false, relayout: false)
        }

        sortAndCapGroups()
        onActiveCountChanged?(visibleCount)

        let targetName = Preferences.shared.targetDisplayName
        let resolvedScreen = ScreenResolver.resolveTargetScreen(named: targetName)

        if isScreenLocked || Preferences.shared.isBoardHidden {
            logMessage("[board] \(isScreenLocked ? "screen locked" : "board hidden"); queued batch=\(acceptedCount) groups=\(boardGroups.count) last='\(lastTitle)'")
            return
        }

        guard let screen = resolvedScreen else {
            logMessage("[board] target display '\(targetName)' disconnected; queued batch=\(acceptedCount) groups=\(boardGroups.count) last='\(lastTitle)'")
            return
        }

        ensureBoardVisibleIfNeeded(refreshHeader: false)
        updateBoardPanel(highlightedGroupId: lastTargetGroupId, pulseHighPriority: anyHighPriority)
        if acceptedCount == 1 {
            logMessage("[board] groups=\(boardGroups.count) msgs=\(lastMsgCount) prio=\(lastPriority.logLabel) on '\(screen.localizedName)' title='\(lastTitle)'")
        } else {
            logMessage("[board] coalesced batch=\(acceptedCount) groups=\(boardGroups.count) on '\(screen.localizedName)' last='\(lastTitle)'")
        }
    }

    private func wakeMatchingSnoozedGroupIfNeeded(channelId: String?, title: String) -> Bool {
        var wokeAny = false
        while let idx = snoozedCards.firstIndex(where: { entry in
            if let chId = channelId, !chId.isEmpty {
                return entry.group.channelId == chId || (entry.group.channelId == nil && entry.group.title == title)
            }
            return entry.group.title == title
        }) {
            let entry = snoozedCards.remove(at: idx)
            _ = mergeRestoredOrWokenGroup(entry.group)
            wokeAny = true
            logMessage("[board] auto-woke snoozed room '\(entry.group.title)' on new message")
        }
        return wokeAny
    }

    private func upsertBoardNotification(_ notification: DoorayNotification) -> (UUID, Int) {
        if let existingIdx = findGroupIndex(channelId: notification.channelId, title: notification.title) {
            var incoming = notification
            if let dupIdx = boardGroups[existingIdx].messages.firstIndex(where: { $0.id == incoming.id }) {
                let prev = boardGroups[existingIdx].messages[dupIdx]
                if incoming.attachment == nil { incoming.attachment = prev.attachment }
                if incoming.channelId == nil { incoming.channelId = prev.channelId }
                if incoming.priority != .mention, let att = incoming.attachment {
                    let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
                    if NotificationClassifier.containsMentionKeyword(in: combined) {
                        incoming.priority = .mention
                    }
                }
                boardGroups[existingIdx].messages[dupIdx] = incoming
            } else {
                boardGroups[existingIdx].messages.append(incoming)
            }
            boardGroups[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
            if boardGroups[existingIdx].messages.count > maxMessagesPerGroup {
                boardGroups[existingIdx].messages = Array(boardGroups[existingIdx].messages.prefix(maxMessagesPerGroup))
            }
            if boardGroups[existingIdx].messages.first?.id == incoming.id {
                boardGroups[existingIdx].title = incoming.title
            }
            if boardGroups[existingIdx].channelId == nil, let chId = incoming.channelId {
                boardGroups[existingIdx].channelId = chId
                for j in boardGroups[existingIdx].messages.indices where boardGroups[existingIdx].messages[j].channelId == nil {
                    boardGroups[existingIdx].messages[j].channelId = chId
                }
            }
            return (boardGroups[existingIdx].id, boardGroups[existingIdx].messages.count)
        } else {
            let newGroup = ChannelCardGroup(
                channelId: notification.channelId,
                title: notification.title,
                messages: [notification]
            )
            boardGroups.insert(newGroup, at: 0)
            return (newGroup.id, 1)
        }
    }

    private func showBanner(_ notification: DoorayNotification, bypassFilter: Bool) {
        recordRecentTitle(notification.title)

        if !bypassFilter && Preferences.shared.isMuted(notification.title) {
            logMessage("[toast] muted title='\(notification.title)'; skipping")
            return
        }
        if !bypassFilter && Preferences.shared.filterMode == .dmAndMentionOnly && !notification.priority.isHighPriority {
            logMessage("[toast] filtered out (\(notification.priority.logLabel)) title='\(notification.title)'")
            return
        }

        if wakeMatchingSnoozedGroupIfNeeded(channelId: notification.channelId, title: notification.title) {
            scheduleSnoozedWakeTimer()
            sortAndCapGroups()
        }

        let targetName = Preferences.shared.targetDisplayName
        let resolvedScreen = ScreenResolver.resolveTargetScreen(named: targetName)

        if isScreenLocked {
            logMessage("[toast] screen locked; skipping banner '\(notification.title)'")
            return
        }

        guard let screen = resolvedScreen else {
            logMessage("[toast] target display '\(targetName)' not connected; skipping banner '\(notification.title)'")
            return
        }

        // Banner mode: ensure dedicated board panel is closed
        closeBoardPanel()

        if let existingPanel = activePanels.first(where: { $0.notification.id == notification.id }) {
            existingPanel.update(with: notification)
            relayoutIfNeeded()
            existingPanel.scheduleDismiss(after: Preferences.shared.toastDuration)
            logMessage("[toast] updated existing banner title='\(notification.title)'")
            return
        }

        // Enforce max visible stack
        while activePanels.count >= maxVisibleToasts, let oldest = activePanels.first {
            dismiss(oldest, animated: false, countAsHandled: false)
        }

        let panel = ToastPanel(notification: notification)
        panel.onDismissRequested = { [weak self] p in
            self?.dismiss(p, animated: true)
        }
        panel.onActivateRequested = { [weak self] p in
            self?.activateDoorayAndDismiss(p)
        }
        panel.onOpenAttachmentLinkRequested = { [weak self] p, url in
            NSWorkspace.shared.open(url)
            self?.dismiss(p, animated: true)
            logMessage("[toast] opened banner attachment link: \(url.absoluteString)")
        }

        activePanels.append(panel)
        onActiveCountChanged?(activeCount)

        let frames = computeFrames(for: activePanels, on: screen)
        guard let newFrame = frames.last else { return }

        if MotionPreferences.shouldReduceMotion {
            for (idx, p) in activePanels.enumerated() where idx < frames.count {
                p.setFrame(frames[idx], display: true)
            }
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        } else {
            let position = Preferences.shared.toastPosition
            let startOffset: CGFloat = (position == .bottomRight) ? -14 : 14
            let initialFrame = newFrame.offsetBy(dx: 0, dy: startOffset)

            panel.alphaValue = 0
            panel.setFrame(initialFrame, display: false)
            panel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (idx, p) in activePanels.enumerated() {
                    if idx < frames.count {
                        p.animator().setFrame(frames[idx], display: true)
                    }
                }
                panel.animator().alphaValue = 1.0
            }
        }

        panel.scheduleDismiss(after: Preferences.shared.toastDuration)
        logMessage("[toast] shown on '\(screen.localizedName)' frame=\(NSStringFromRect(newFrame)) title='\(notification.title)'")
    }

    private func findGroupIndex(channelId: String?, title: String) -> Int? {
        if let chId = channelId, !chId.isEmpty {
            if let idx = boardGroups.firstIndex(where: { $0.channelId == chId }) {
                return idx
            }
        }
        return boardGroups.firstIndex(where: { $0.title == title && ($0.channelId == nil || channelId == nil || $0.channelId == channelId) })
    }

    private func sortAndCapGroups() {
        boardGroups.sort { a, b in
            if a.isPinned != b.isPinned {
                return a.isPinned
            }
            if a.highestPriority != b.highestPriority {
                return a.highestPriority < b.highestPriority
            }
            return a.latestDate > b.latestDate
        }
        if boardGroups.count > maxBoardGroups {
            boardGroups = Array(boardGroups.prefix(maxBoardGroups))
        }
    }

    func switchDisplayStyle() {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            dismissAllBanners(animated: true, countAsHandled: false)
            ensureBoardVisibleIfNeeded()
        } else {
            closeBoardPanel()
        }
        onActiveCountChanged?(visibleCount)
    }

    func activateGroupOrBanner(id: UUID) {
        if let grp = boardGroups.first(where: { $0.id == id }) {
            openDoorayApp(channelId: grp.channelId)
            removeBoardGroup(id: id)
            return
        }
        if let panel = activePanels.first(where: { $0.notification.id == id }) {
            activateDoorayAndDismiss(panel)
        }
    }

    func relayoutIfNeeded() {
        ensureBoardVisibleIfNeeded()

        guard !activePanels.isEmpty else { return }
        let targetName = Preferences.shared.targetDisplayName
        guard let screen = ScreenResolver.resolveTargetScreen(named: targetName) else {
            dismissAllBanners(animated: false, countAsHandled: false)
            return
        }

        let frames = computeFrames(for: activePanels, on: screen)
        if MotionPreferences.shouldReduceMotion {
            for (idx, p) in activePanels.enumerated() where idx < frames.count {
                p.setFrame(frames[idx], display: true)
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (idx, p) in activePanels.enumerated() {
                    if idx < frames.count {
                        p.animator().setFrame(frames[idx], display: true)
                    }
                }
            }
        }
    }

    func clearBoard(includePinned: Bool = false) {
        let hasUnpinned = boardGroups.contains { !$0.isPinned }
        if !includePinned && hasUnpinned {
            for grp in boardGroups where !grp.isPinned {
                recordHandledMessages(grp.messages)
            }
            for grp in boardGroups.reversed() where !grp.isPinned {
                archiveDismissed(grp)
            }
            boardGroups.removeAll { !$0.isPinned }
            logMessage("[board] cleared unpinned cards (pinned preserved=\(boardGroups.count))")
        } else {
            for grp in boardGroups {
                recordHandledMessages(grp.messages)
            }
            for grp in boardGroups.reversed() {
                archiveDismissed(grp)
            }
            boardGroups.removeAll()
            logMessage("[board] cleared")
        }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
    }

    func applyFilterChanges() {
        if Preferences.shared.filterMode == .dmAndMentionOnly {
            var filtered: [ChannelCardGroup] = []
            var removedOriginals: [ChannelCardGroup] = []
            for var grp in boardGroups {
                if grp.isPinned {
                    filtered.append(grp)
                    continue
                }
                let original = grp
                grp.messages.removeAll { !$0.priority.isHighPriority && !$0.isTest }
                if grp.messages.isEmpty {
                    removedOriginals.append(original)
                } else {
                    filtered.append(grp)
                }
            }
            for original in removedOriginals.reversed() {
                archiveDismissed(original)
            }
            boardGroups = filtered

            var filteredSnoozed: [(group: ChannelCardGroup, wakeAt: Date)] = []
            var snoozedChanged = false
            for var entry in snoozedCards {
                if entry.group.isPinned {
                    filteredSnoozed.append(entry)
                    continue
                }
                let beforeCount = entry.group.messages.count
                entry.group.messages.removeAll { !$0.priority.isHighPriority && !$0.isTest }
                if entry.group.messages.count != beforeCount {
                    snoozedChanged = true
                }
                if !entry.group.messages.isEmpty {
                    filteredSnoozed.append(entry)
                }
            }
            if snoozedChanged {
                snoozedCards = filteredSnoozed
                scheduleSnoozedWakeTimer()
            }

            let filteredBanners = activePanels.filter { !$0.notification.priority.isHighPriority && !$0.notification.isTest }
            for p in filteredBanners {
                dismiss(p, animated: true, countAsHandled: false)
            }
        }
        sortAndCapGroups()
        updateBoardPanel()
        boardPanel?.refreshHeaderFilterPill()
        onActiveCountChanged?(visibleCount)
    }

    private func reclassifyNotification(_ msg: DoorayNotification) -> DoorayNotification {
        var updated = msg
        var prio = NotificationClassifier.classify(title: updated.title, rawBody: updated.cleanBody, parsedSender: updated.sender)
        if let att = updated.attachment, prio != .mention {
            let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
            if NotificationClassifier.containsMentionKeyword(in: combined) {
                prio = .mention
            }
        }
        updated.priority = prio
        return updated
    }

    func reclassifyAllAndRefresh() {
        for gIdx in boardGroups.indices {
            for mIdx in boardGroups[gIdx].messages.indices {
                boardGroups[gIdx].messages[mIdx] = reclassifyNotification(boardGroups[gIdx].messages[mIdx])
            }
        }
        for sIdx in snoozedCards.indices {
            for mIdx in snoozedCards[sIdx].group.messages.indices {
                snoozedCards[sIdx].group.messages[mIdx] = reclassifyNotification(snoozedCards[sIdx].group.messages[mIdx])
            }
        }
        for p in activePanels {
            p.update(with: reclassifyNotification(p.notification))
        }
        applyFilterChanges()
    }

    func refreshPauseState() {
        boardPanel?.refreshPauseState()
    }

    func refreshClock() {
        boardPanel?.refreshClock()
    }

    func refreshAppearance() {
        boardPanel?.refreshAppearance()
        for p in activePanels {
            p.update(with: p.notification)
        }
    }

    func pruneExpiredNotifications(now: Date = Date()) {
        let expireOpt = Preferences.shared.autoExpireOption
        guard expireOpt != .off else { return }
        let cutoff = now.addingTimeInterval(-expireOpt.seconds)
        let keepP1 = Preferences.shared.keepHighPriorityOnAutoExpire

        var removedMessages = 0
        for idx in boardGroups.indices {
            if boardGroups[idx].isPinned { continue }
            let beforeCount = boardGroups[idx].messages.count
            boardGroups[idx].messages.removeAll { msg in
                if msg.isTest { return false }
                if keepP1 && msg.priority.isHighPriority { return false }
                return msg.deliveredDate < cutoff
            }
            removedMessages += (beforeCount - boardGroups[idx].messages.count)
        }
        let beforeGroups = boardGroups.count
        boardGroups.removeAll { $0.messages.isEmpty }
        let removedGroups = beforeGroups - boardGroups.count

        if removedMessages > 0 || removedGroups > 0 {
            sortAndCapGroups()
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
            logMessage("[board] auto-expired \(removedMessages) message(s), \(removedGroups) group(s) (ttl=\(expireOpt.rawValue)m, keepP1=\(keepP1))")
        }
    }

    func muteRoom(title: String) {
        Preferences.shared.muteTitle(title)
        boardGroups.removeAll { $0.title == title }
        let beforeSnoozed = snoozedCards.count
        snoozedCards.removeAll { $0.group.title == title }
        if snoozedCards.count != beforeSnoozed {
            scheduleSnoozedWakeTimer()
        }
        let matchingBanners = activePanels.filter { $0.notification.title == title }
        for p in matchingBanners {
            dismiss(p, animated: true, countAsHandled: false)
        }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
        logMessage("[board] muted room '\(title)'")
    }

    @discardableResult
    func backfillChannelId(title: String, channelId: String) -> [DoorayNotification] {
        var backfilled: [DoorayNotification] = []
        var updated = false
        for i in boardGroups.indices where !boardGroups[i].containsOnlyTest {
            if boardGroups[i].channelId == nil && boardGroups[i].title == title {
                boardGroups[i].channelId = channelId
                for j in boardGroups[i].messages.indices {
                    if boardGroups[i].messages[j].channelId == nil {
                        boardGroups[i].messages[j].channelId = channelId
                        backfilled.append(boardGroups[i].messages[j])
                    }
                }
                updated = true
            }
        }
        for i in snoozedCards.indices where !snoozedCards[i].group.containsOnlyTest {
            if snoozedCards[i].group.channelId == nil && snoozedCards[i].group.title == title {
                snoozedCards[i].group.channelId = channelId
                for j in snoozedCards[i].group.messages.indices where snoozedCards[i].group.messages[j].channelId == nil {
                    snoozedCards[i].group.messages[j].channelId = channelId
                    backfilled.append(snoozedCards[i].group.messages[j])
                }
            }
        }
        if updated {
            // Merge groups that now share the same channelId
            var merged: [ChannelCardGroup] = []
            for grp in boardGroups {
                if let chId = grp.channelId, let existingIdx = merged.firstIndex(where: { $0.channelId == chId }) {
                    merged[existingIdx].isPinned = merged[existingIdx].isPinned || grp.isPinned
                    for msg in grp.messages where !merged[existingIdx].messages.contains(where: { $0.id == msg.id }) {
                        merged[existingIdx].messages.append(msg)
                    }
                    merged[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
                    if merged[existingIdx].messages.count > maxMessagesPerGroup {
                        merged[existingIdx].messages = Array(merged[existingIdx].messages.prefix(maxMessagesPerGroup))
                    }
                    if let newestTitle = merged[existingIdx].messages.first?.title {
                        merged[existingIdx].title = newestTitle
                    }
                } else {
                    merged.append(grp)
                }
            }
            boardGroups = merged
            sortAndCapGroups()
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
            logMessage("[board] backfilled channelId=\(channelId) for title='\(title)'")
        }
        for p in activePanels where !p.notification.isTest {
            if p.notification.channelId == nil && p.notification.title == title {
                p.notification.channelId = channelId
                backfilled.append(p.notification)
            }
        }
        return backfilled
    }

    @discardableResult
    func applyAttachment(notificationId: UUID, attachment: NotificationAttachment) -> Bool {
        guard attachment.hasContent else { return false }

        let combined = [attachment.title ?? "", attachment.text ?? ""].joined(separator: "\n")
        let mentionsUser = NotificationClassifier.containsMentionKeyword(in: combined)

        for gIdx in boardGroups.indices {
            if let mIdx = boardGroups[gIdx].messages.firstIndex(where: { $0.id == notificationId }) {
                boardGroups[gIdx].messages[mIdx].attachment = attachment
                var upgradedToMention = false
                if boardGroups[gIdx].messages[mIdx].priority != .mention && mentionsUser {
                    boardGroups[gIdx].messages[mIdx].priority = .mention
                    upgradedToMention = true
                }
                let groupId = boardGroups[gIdx].id
                let roomTitle = boardGroups[gIdx].title
                sortAndCapGroups()
                updateBoardPanel(
                    highlightedGroupId: upgradedToMention ? groupId : nil,
                    pulseHighPriority: upgradedToMention
                )
                let attTitle = attachment.title ?? ""
                logMessage("[enrich] attached title='\(attTitle)' to '\(roomTitle)' (promotedToMention=\(upgradedToMention))")
                if upgradedToMention {
                    onPromotedToMention?()
                }
                return true
            }
        }

        for sIdx in snoozedCards.indices {
            if let mIdx = snoozedCards[sIdx].group.messages.firstIndex(where: { $0.id == notificationId }) {
                snoozedCards[sIdx].group.messages[mIdx].attachment = attachment
                var upgradedToMention = false
                if snoozedCards[sIdx].group.messages[mIdx].priority != .mention && mentionsUser {
                    snoozedCards[sIdx].group.messages[mIdx].priority = .mention
                    upgradedToMention = true
                }
                let attTitle = attachment.title ?? ""
                let roomTitle = snoozedCards[sIdx].group.title
                if upgradedToMention {
                    let entry = snoozedCards.remove(at: sIdx)
                    scheduleSnoozedWakeTimer()
                    let wokenGroupId = mergeRestoredOrWokenGroup(entry.group)
                    sortAndCapGroups()
                    if Preferences.shared.displayStyle == .dedicatedBoard {
                        updateBoardPanel(highlightedGroupId: wokenGroupId, pulseHighPriority: true)
                    } else if let latestMsg = entry.group.messages.first {
                        showBanner(latestMsg, bypassFilter: true)
                    }
                    onActiveCountChanged?(visibleCount)
                    logMessage("[enrich] attached & auto-woke snoozed room '\(roomTitle)' title='\(attTitle)' (promotedToMention=true)")
                    onPromotedToMention?()
                } else {
                    logMessage("[enrich] attached title='\(attTitle)' to snoozed room '\(roomTitle)' (promotedToMention=false)")
                }
                return true
            }
        }

        for p in activePanels where p.notification.id == notificationId {
            var updated = p.notification
            updated.attachment = attachment
            var upgradedToMention = false
            if updated.priority != .mention && mentionsUser {
                updated.priority = .mention
                upgradedToMention = true
            }
            p.update(with: updated)
            relayoutIfNeeded()
            let attTitle = attachment.title ?? ""
            logMessage("[enrich] attached to banner title='\(attTitle)' room='\(updated.title)' (promotedToMention=\(upgradedToMention))")
            if upgradedToMention {
                onPromotedToMention?()
            }
            return true
        }

        return false
    }

    func markChannelRead(channelId: String, knownTitles: Set<String>) {
        let removedGroups = boardGroups.filter { grp in
            grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        for grp in removedGroups {
            recordHandledMessages(grp.messages)
        }
        let beforeBoard = boardGroups.count
        boardGroups.removeAll { grp in
            grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        let removedBoard = beforeBoard - boardGroups.count

        let removedSnoozedEntries = snoozedCards.filter { entry in
            let grp = entry.group
            return grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        for entry in removedSnoozedEntries {
            recordHandledMessages(entry.group.messages)
        }
        let beforeSnoozed = snoozedCards.count
        snoozedCards.removeAll { entry in
            let grp = entry.group
            return grp.channelId == channelId || (grp.channelId == nil && !grp.containsOnlyTest && knownTitles.contains(grp.title))
        }
        let removedSnoozed = beforeSnoozed - snoozedCards.count
        if removedSnoozed > 0 {
            scheduleSnoozedWakeTimer()
        }

        let matchingBanners = activePanels.filter { p in
            p.notification.channelId == channelId || (p.notification.channelId == nil && !p.notification.isTest && knownTitles.contains(p.notification.title))
        }
        for p in matchingBanners {
            dismiss(p, animated: true, countAsHandled: true)
        }

        if removedBoard > 0 || removedSnoozed > 0 {
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
        }
        let totalRemoved = removedBoard + removedSnoozed + matchingBanners.count
        if totalRemoved > 0 {
            logMessage("[board] auto-dismissed \(totalRemoved) read group(s) for channel \(channelId) (remaining=\(boardGroups.count))")
        }
    }

    func markAllRead(includeTest: Bool = false) {
        let beforeBoard = boardGroups.count
        var removedMessages = 0
        for idx in boardGroups.indices {
            let toRemove = boardGroups[idx].messages.filter { includeTest || !$0.isTest }
            recordHandledMessages(toRemove)
            let beforeMsgs = boardGroups[idx].messages.count
            boardGroups[idx].messages.removeAll { includeTest || !$0.isTest }
            removedMessages += (beforeMsgs - boardGroups[idx].messages.count)
        }
        boardGroups.removeAll { $0.messages.isEmpty }
        let removedBoard = beforeBoard - boardGroups.count

        let beforeSnoozed = snoozedCards.count
        for idx in snoozedCards.indices {
            let toRemove = snoozedCards[idx].group.messages.filter { includeTest || !$0.isTest }
            recordHandledMessages(toRemove)
            let beforeMsgs = snoozedCards[idx].group.messages.count
            snoozedCards[idx].group.messages.removeAll { includeTest || !$0.isTest }
            removedMessages += (beforeMsgs - snoozedCards[idx].group.messages.count)
        }
        snoozedCards.removeAll { $0.group.messages.isEmpty }
        let removedSnoozed = beforeSnoozed - snoozedCards.count
        if removedSnoozed > 0 {
            scheduleSnoozedWakeTimer()
        }

        let matchingBanners = activePanels.filter { p in
            includeTest || !p.notification.isTest
        }
        for p in matchingBanners {
            dismiss(p, animated: true, countAsHandled: true)
        }

        if removedMessages > 0 || removedBoard > 0 || removedSnoozed > 0 {
            sortAndCapGroups()
            updateBoardPanel()
            onActiveCountChanged?(visibleCount)
        }
        let totalRemoved = removedBoard + removedSnoozed + matchingBanners.count
        if totalRemoved > 0 {
            logMessage("[board] auto-dismissed \(totalRemoved) group(s) (unread=0, remaining=\(boardGroups.count))")
        }
    }

    func dismissVisible() {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            clearBoard()
        } else {
            dismissAllBanners(animated: true, countAsHandled: true)
        }
    }

    func dismissAll() {
        if !snoozedCards.isEmpty {
            snoozedCards.removeAll()
            scheduleSnoozedWakeTimer()
        }
        clearBoard(includePinned: true)
        dismissAllBanners(animated: true, countAsHandled: true)
    }

    private func dismissAllBanners(animated: Bool = true, countAsHandled: Bool = false) {
        let copy = activePanels
        for p in copy {
            dismiss(p, animated: animated, countAsHandled: countAsHandled)
        }
    }

    private func archiveDismissed(_ group: ChannelCardGroup) {
        guard !group.messages.isEmpty else { return }
        var copy = group
        copy.isPinned = false
        dismissedHistory.removeAll { $0.id == copy.id }
        dismissedHistory.insert(copy, at: 0)
        if dismissedHistory.count > maxDismissedHistory {
            dismissedHistory = Array(dismissedHistory.prefix(maxDismissedHistory))
        }
    }

    func togglePin(id: UUID) {
        guard let idx = boardGroups.firstIndex(where: { $0.id == id }) else { return }
        boardGroups[idx].isPinned.toggle()
        let pinned = boardGroups[idx].isPinned
        let title = boardGroups[idx].title
        sortAndCapGroups()
        updateBoardPanel()
        logMessage("[board] \(pinned ? "pinned" : "unpinned") room '\(title)'")
    }

    func snoozeGroup(id: UUID, duration: TimeInterval) {
        guard let idx = boardGroups.firstIndex(where: { $0.id == id }) else { return }
        var grp = boardGroups.remove(at: idx)
        let wakeAt = Date().addingTimeInterval(max(60, duration))
        if let existingSnoozedIdx = snoozedCards.firstIndex(where: { entry in
            if entry.group.id == grp.id { return true }
            if let chId = grp.channelId, !chId.isEmpty {
                return entry.group.channelId == chId
            }
            return entry.group.title == grp.title && (entry.group.channelId == nil || grp.channelId == nil)
        }) {
            let existing = snoozedCards.remove(at: existingSnoozedIdx).group
            grp.isPinned = grp.isPinned || existing.isPinned
            if grp.channelId == nil { grp.channelId = existing.channelId }
            for msg in existing.messages where !grp.messages.contains(where: { $0.id == msg.id }) {
                grp.messages.append(msg)
            }
            grp.messages.sort { $0.deliveredDate > $1.deliveredDate }
            if grp.messages.count > maxMessagesPerGroup {
                grp.messages = Array(grp.messages.prefix(maxMessagesPerGroup))
            }
        }
        snoozedCards.append((group: grp, wakeAt: wakeAt))
        snoozedCards.sort { $0.wakeAt < $1.wakeAt }
        scheduleSnoozedWakeTimer()
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
        logMessage("[board] snoozed room '\(grp.title)' until \(ContextualSnoozeHelper.formatWakeTime(wakeAt))")
    }

    func wakeSnoozedGroup(id: UUID) {
        guard let idx = snoozedCards.firstIndex(where: { $0.group.id == id }) else { return }
        let entry = snoozedCards.remove(at: idx)
        let targetId = mergeRestoredOrWokenGroup(entry.group)
        scheduleSnoozedWakeTimer()
        sortAndCapGroups()
        if Preferences.shared.displayStyle == .dedicatedBoard {
            updateBoardPanel(
                highlightedGroupId: targetId,
                pulseHighPriority: entry.group.highestPriority.isHighPriority
            )
        } else if let latestMsg = entry.group.messages.first {
            showBanner(latestMsg, bypassFilter: true)
        }
        onActiveCountChanged?(visibleCount)
        logMessage("[board] woke snoozed room '\(entry.group.title)'")
    }

    func wakeAllSnoozedGroups() {
        guard !snoozedCards.isEmpty else { return }
        let all = snoozedCards
        snoozedCards.removeAll()
        scheduleSnoozedWakeTimer()
        for entry in all {
            _ = mergeRestoredOrWokenGroup(entry.group)
        }
        sortAndCapGroups()
        if Preferences.shared.displayStyle == .dedicatedBoard {
            updateBoardPanel()
        } else {
            for entry in all {
                if let latestMsg = entry.group.messages.first {
                    showBanner(latestMsg, bypassFilter: true)
                }
            }
        }
        onActiveCountChanged?(visibleCount)
        logMessage("[board] woke all snoozed groups (\(all.count))")
    }

    func wakeDueSnoozedGroups(now: Date = Date()) {
        guard !snoozedCards.isEmpty else {
            scheduleSnoozedWakeTimer()
            return
        }
        let due = snoozedCards.filter { $0.wakeAt <= now }
        guard !due.isEmpty else {
            scheduleSnoozedWakeTimer()
            return
        }
        snoozedCards.removeAll { $0.wakeAt <= now }
        scheduleSnoozedWakeTimer()
        var lastId: UUID?
        var anyHighPriority = false
        for entry in due {
            lastId = mergeRestoredOrWokenGroup(entry.group)
            if entry.group.highestPriority.isHighPriority {
                anyHighPriority = true
            }
        }
        sortAndCapGroups()
        if Preferences.shared.displayStyle == .dedicatedBoard {
            updateBoardPanel(highlightedGroupId: lastId, pulseHighPriority: anyHighPriority)
        } else {
            for entry in due {
                if let latestMsg = entry.group.messages.first {
                    showBanner(latestMsg, bypassFilter: true)
                }
            }
        }
        onActiveCountChanged?(visibleCount)
        logMessage("[board] auto-woke \(due.count) due snoozed group(s)")
    }

    @discardableResult
    func openTopPriorityRoom() -> Bool {
        if Preferences.shared.displayStyle == .dedicatedBoard {
            guard let target = boardGroups.first(where: { $0.highestPriority.isHighPriority }) ?? boardGroups.first else {
                return false
            }
            openDoorayApp(channelId: target.channelId)
            removeBoardGroup(id: target.id)
            return true
        }
        guard let panel = activePanels.reversed().first(where: { $0.notification.priority.isHighPriority }) ?? activePanels.last else {
            return false
        }
        activateDoorayAndDismiss(panel)
        return true
    }

    private func scheduleSnoozedWakeTimer() {
        snoozedWakeTimer?.invalidate()
        snoozedWakeTimer = nil
        guard let earliest = snoozedCards.map({ $0.wakeAt }).min() else { return }
        let interval = max(0.5, earliest.timeIntervalSinceNow)
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            self?.wakeDueSnoozedGroups()
        }
        timer.tolerance = 1.0
        RunLoop.main.add(timer, forMode: .common)
        snoozedWakeTimer = timer
    }

    private func mergeRestoredOrWokenGroup(_ grp: ChannelCardGroup) -> UUID {
        if let existingIdx = findGroupIndex(channelId: grp.channelId, title: grp.title) {
            boardGroups[existingIdx].isPinned = boardGroups[existingIdx].isPinned || grp.isPinned
            for msg in grp.messages where !boardGroups[existingIdx].messages.contains(where: { $0.id == msg.id }) {
                boardGroups[existingIdx].messages.append(msg)
            }
            boardGroups[existingIdx].messages.sort { $0.deliveredDate > $1.deliveredDate }
            if boardGroups[existingIdx].messages.count > maxMessagesPerGroup {
                boardGroups[existingIdx].messages = Array(boardGroups[existingIdx].messages.prefix(maxMessagesPerGroup))
            }
            if boardGroups[existingIdx].channelId == nil, let chId = grp.channelId {
                boardGroups[existingIdx].channelId = chId
                for j in boardGroups[existingIdx].messages.indices where boardGroups[existingIdx].messages[j].channelId == nil {
                    boardGroups[existingIdx].messages[j].channelId = chId
                }
            }
            return boardGroups[existingIdx].id
        } else {
            boardGroups.insert(grp, at: 0)
            return grp.id
        }
    }

    @discardableResult
    func restoreLastDismissed() -> String? {
        guard let first = dismissedHistory.first else { return nil }
        return restoreDismissed(id: first.id)
    }

    @discardableResult
    func restoreDismissed(id: UUID) -> String? {
        guard let idx = dismissedHistory.firstIndex(where: { $0.id == id }) else { return nil }
        let restored = dismissedHistory.remove(at: idx)
        let targetGroupId = mergeRestoredOrWokenGroup(restored)
        sortAndCapGroups()
        updateBoardPanel(highlightedGroupId: targetGroupId, pulseHighPriority: false)
        onActiveCountChanged?(visibleCount)
        logMessage("[board] restored dismissed card '\(restored.title)'")
        return restored.title
    }

    private func removeBoardGroup(id: UUID) {
        if let idx = boardGroups.firstIndex(where: { $0.id == id }) {
            recordHandledMessages(boardGroups[idx].messages)
            archiveDismissed(boardGroups[idx])
            boardGroups.remove(at: idx)
        }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
    }

    private func dismissBotGroups() {
        let targets = boardGroups.filter { !$0.isPinned && $0.highestPriority == .bot }
        guard !targets.isEmpty else { return }
        for grp in targets {
            recordHandledMessages(grp.messages)
        }
        for grp in targets.reversed() {
            archiveDismissed(grp)
        }
        boardGroups.removeAll { !$0.isPinned && $0.highestPriority == .bot }
        updateBoardPanel()
        onActiveCountChanged?(visibleCount)
        logMessage("[board] dismissed \(targets.count) bot group(s)")
    }

    private func closeBoardPanel() {
        guard let panel = boardPanel else { return }
        boardPanel = nil
        panel.orderOut(nil)
        panel.close()
    }

    private func dismiss(_ panel: ToastPanel, animated: Bool, countAsHandled: Bool = true, relayout: Bool = true) {
        guard let idx = activePanels.firstIndex(where: { $0 === panel }) else { return }
        if countAsHandled {
            recordHandledMessages([panel.notification])
        }
        panel.markClosing()
        activePanels.remove(at: idx)
        onActiveCountChanged?(visibleCount)

        let finishClose: () -> Void = {
            panel.orderOut(nil)
            panel.close()
        }

        if animated && !MotionPreferences.shouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: finishClose)
            if relayout { relayoutIfNeeded() }
        } else {
            finishClose()
            if relayout { relayoutIfNeeded() }
        }
    }

    private func openDoorayApp(channelId: String? = nil) {
        if let url = DoorayDeepLinkResolver.buildChannelURL(channelId: channelId, memberId: resolveMemberId?()) {
            logMessage("[toast] opening Dooray deep link: \(url.absoluteString)")
            if NSWorkspace.shared.open(url) {
                return
            }
        }
        let appURL = URL(fileURLWithPath: Constants.doorayAppPath)
        if FileManager.default.fileExists(atPath: appURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, err in
                if let err {
                    logMessage("[toast] failed to open Dooray Messenger: \(err)")
                }
            }
        }
    }

    private func activateDoorayAndDismiss(_ panel: ToastPanel) {
        openDoorayApp(channelId: panel.notification.channelId)
        dismiss(panel, animated: true)
    }

    private func computeFrames(for panels: [ToastPanel], on screen: NSScreen) -> [NSRect] {
        let vf = screen.visibleFrame
        let position = Preferences.shared.toastPosition

        // Newest toast is at the edge (closest to anchor), older ones stack away
        var result = Array(repeating: NSRect.zero, count: panels.count)

        switch position {
        case .topRight, .topLeft, .topCenter:
            var cursorY = vf.maxY - margin
            for i in stride(from: panels.count - 1, through: 0, by: -1) {
                let size = panels[i].cardSize
                let x: CGFloat
                switch position {
                case .topRight:
                    x = vf.maxX - size.width - margin
                case .topLeft:
                    x = vf.minX + margin
                case .topCenter:
                    x = vf.midX - size.width / 2.0
                case .bottomRight:
                    x = vf.maxX - size.width - margin
                }
                let y = cursorY - size.height
                result[i] = NSRect(x: x, y: y, width: size.width, height: size.height)
                cursorY = y - gap
            }
        case .bottomRight:
            var cursorY = vf.minY + margin
            for i in stride(from: panels.count - 1, through: 0, by: -1) {
                let size = panels[i].cardSize
                let x = vf.maxX - size.width - margin
                let y = cursorY
                result[i] = NSRect(x: x, y: y, width: size.width, height: size.height)
                cursorY = y + size.height + gap
            }
        }

        return result
    }
}

// MARK: - AppDelegate & Menu Bar

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let watcher = UserNotedWatcher()
    private let doorayLogWatcher = DoorayLogWatcher()
    private let focusWatcher = FocusModeWatcher()
    private let hotKeyManager = GlobalHotKeyManager()
    private let attachmentEnricher = DoorayAttachmentEnricher()
    private let toastManager = ToastManager()
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var sleepDisplayObserver: NSObjectProtocol?
    private var wakeDisplayObserver: NSObjectProtocol?
    private var clockChangeObserver: NSObjectProtocol?
    private var tzChangeObserver: NSObjectProtocol?
    private var lockObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var sessionResignObserver: NSObjectProtocol?
    private var sessionBecomeObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var distObserver: NSObjectProtocol?
    private var clearObserver: NSObjectProtocol?
    private var simulateReadObserver: NSObjectProtocol?
    private var snoozeTimer: Timer?
    private var autoExpireTimer: Timer?
    private var autoExpireTickCount = 0
    private var lastSoundDate: Date = .distantPast
    private var lastFocusActiveLogState = false
    private var lastEffectivePauseState = false

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "편집")
        editMenu.addItem(withTitle: "실행 취소", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "오려두기", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "복사", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "붙여넣기", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "모두 선택", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()

        if !Preferences.shared.hasSavedTargetDisplay,
           Preferences.shared.cliDisplayOverride == nil,
           NSScreen.screens.count > 1,
           let defScreen = NSScreen.screens.dropFirst().first {
            Preferences.shared.targetDisplayName = defScreen.localizedName
            Preferences.shared.targetDisplayId = ScreenResolver.displayId(for: defScreen)
            logMessage("[app] startup: initialized default secondary display '\(defScreen.localizedName)'")
        }

        let targetName = Preferences.shared.targetDisplayName
        if let screen = ScreenResolver.resolveTargetScreen(named: targetName) {
            logMessage("[app] startup: target display '\(screen.localizedName)' found, frame=\(NSStringFromRect(screen.frame)), visible=\(NSStringFromRect(screen.visibleFrame))")
        } else {
            let names = NSScreen.screens.map { $0.localizedName }.joined(separator: ", ")
            logMessage("[app] startup: target display '\(targetName)' NOT connected. Available: [\(names)]")
        }

        toastManager.resolveMemberId = { [weak self] in
            if let explicit = Preferences.shared.doorayMemberId, !explicit.isEmpty {
                return explicit
            }
            return self?.doorayLogWatcher.lookupChannelId(forTitle: "Dooray! News")
        }
        toastManager.onSelectDisplayRequested = { [weak self] name, displayId in
            self?.applyDisplaySelection(name, displayId: displayId)
        }
        toastManager.onPromptCustomDisplayRequested = { [weak self] in
            self?.promptCustomDisplayName()
        }
        toastManager.onOpenSettingsMenuRequested = { [weak self] anchor in
            self?.openBoardSettingsMenu(from: anchor)
        }
        toastManager.onOpenFullDiskAccessRequested = { [weak self] in
            self?.openFullDiskAccessSettings()
        }
        toastManager.onTogglePauseRequested = { [weak self] in
            self?.togglePause()
        }
        toastManager.onHideBoardRequested = { [weak self] in
            self?.toggleHideBoard()
        }
        toastManager.onPauseStateTransitionRequested = { [weak self] in
            self?.handlePauseStateTransition()
        }
        toastManager.onActiveCountChanged = { [weak self] _ in
            self?.updateStatusIcon()
        }
        toastManager.onPromotedToMention = { [weak self] in
            self?.playHighPrioritySoundIfEnabled(priority: .mention, isTest: false)
            self?.updateStatusIcon()
        }
        toastManager.onResetFilterToAllRequested = { [weak self] in
            self?.resetFilterToAll()
        }
        toastManager.ensureBoardVisibleIfNeeded()
        rescheduleSnoozeTimerIfNeeded()
        startAutoExpireTimer()

        watcher.onStatusChange = { [weak self] status in
            self?.updateStatusIcon()
            self?.toastManager.updateWatcherStatus(status)
        }
        watcher.onNewNotifications = { [weak self] notifications in
            guard let self else { return }
            if Preferences.shared.isEffectivelyPaused {
                logMessage("[app] paused; ignoring \(notifications.count) notification(s)")
                return
            }
            var batchToShow: [DoorayNotification] = []
            var itemsToEnrich: [DoorayNotification] = []
            var highestBatchPriority: NotificationPriority?
            var hasNonTestBatchHighPriority = false

            for item in notifications {
                var enriched = item
                if enriched.channelId == nil {
                    enriched.channelId = self.doorayLogWatcher.lookupChannelId(forTitle: enriched.title)
                }
                if self.doorayLogWatcher.isAlreadyRead(
                    channelId: enriched.channelId,
                    title: enriched.title,
                    deliveredDate: enriched.deliveredDate
                ) {
                    let ts = toastTimeFormatter.string(from: enriched.deliveredDate)
                    logMessage("[app] skipped already-read delayed alert title='\(enriched.title)' delivered=\(ts)")
                    continue
                }
                if Preferences.shared.isMuted(enriched.title) {
                    logMessage("[board] muted title='\(enriched.title)'; skipping")
                    continue
                }
                if Preferences.shared.filterMode == .dmAndMentionOnly && !enriched.priority.isHighPriority {
                    let canPromoteViaMention = !Preferences.shared.mentionKeywords.isEmpty || Preferences.shared.includeChannelMention
                    if canPromoteViaMention && self.attachmentEnricher.shouldEnrich(enriched) {
                        var pendingItem = enriched
                        self.attachmentEnricher.enrich(pendingItem) { [weak self] att in
                            guard let self, let att else {
                                logMessage("[board] filtered out (\(pendingItem.priority.logLabel)) title='\(pendingItem.title)'")
                                return
                            }
                            let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
                            guard NotificationClassifier.containsMentionKeyword(in: combined) else {
                                logMessage("[board] filtered out (\(pendingItem.priority.logLabel)) title='\(pendingItem.title)'")
                                return
                            }
                            guard !Preferences.shared.isEffectivelyPaused,
                                  !Preferences.shared.isMuted(pendingItem.title),
                                  !self.doorayLogWatcher.isAlreadyRead(
                                      channelId: pendingItem.channelId,
                                      title: pendingItem.title,
                                      deliveredDate: pendingItem.deliveredDate
                                  ) else {
                                return
                            }
                            pendingItem.attachment = att
                            pendingItem.priority = .mention
                            logMessage("[enrich] promoted filtered bot message to mention via attachment title='\(pendingItem.title)'")
                            self.toastManager.show(pendingItem)
                            self.playHighPrioritySoundIfEnabled(priority: .mention, isTest: false)
                        }
                    } else {
                        batchToShow.append(enriched)
                    }
                    continue
                }

                batchToShow.append(enriched)
                if !enriched.isTest && enriched.priority.isHighPriority {
                    hasNonTestBatchHighPriority = true
                    if highestBatchPriority == nil || enriched.priority < highestBatchPriority! {
                        highestBatchPriority = enriched.priority
                    }
                }
                if self.attachmentEnricher.shouldEnrich(enriched) {
                    itemsToEnrich.append(enriched)
                }
            }

            if !batchToShow.isEmpty {
                self.toastManager.showBatch(batchToShow)
            }
            if hasNonTestBatchHighPriority, let prio = highestBatchPriority {
                self.playHighPrioritySoundIfEnabled(priority: prio, isTest: false)
            }
            for item in itemsToEnrich {
                let notifId = item.id
                self.attachmentEnricher.enrich(item) { [weak self] att in
                    guard let self, let att else { return }
                    self.toastManager.applyAttachment(notificationId: notifId, attachment: att)
                }
            }
        }
        let initialLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        watcher.setLowPowerMode(initialLowPower)
        doorayLogWatcher.setLowPowerMode(initialLowPower)
        watcher.start()

        doorayLogWatcher.onChannelMappingDiscovered = { [weak self] title, channelId in
            guard let self else { return }
            let newlyBackfilled = self.toastManager.backfillChannelId(title: title, channelId: channelId)
            for item in newlyBackfilled where self.attachmentEnricher.shouldEnrich(item) {
                let notifId = item.id
                self.attachmentEnricher.enrich(item) { [weak self] att in
                    guard let self, let att else { return }
                    self.toastManager.applyAttachment(notificationId: notifId, attachment: att)
                }
            }
        }
        doorayLogWatcher.onChannelRead = { [weak self] channelId, titles in
            self?.toastManager.markChannelRead(channelId: channelId, knownTitles: titles)
        }
        doorayLogWatcher.onAllRead = { [weak self] in
            self?.toastManager.markAllRead()
        }
        doorayLogWatcher.start()

        focusWatcher.onFocusStateChanged = { [weak self] isActive in
            guard let self else { return }
            Preferences.shared.isMacOSFocusCurrentlyActive = isActive
            if !isActive {
                Preferences.shared.focusSyncOverrideUntil = nil
            }
            if self.lastFocusActiveLogState != isActive {
                self.lastFocusActiveLogState = isActive
                logMessage("[app] macOS Focus active=\(isActive) (sync=\(Preferences.shared.syncWithMacOSFocus))")
            }
            self.handlePauseStateTransition()
        }
        focusWatcher.start()
        Preferences.shared.isMacOSFocusCurrentlyActive = focusWatcher.isFocusActive
        lastFocusActiveLogState = focusWatcher.isFocusActive
        lastEffectivePauseState = Preferences.shared.isEffectivelyPaused

        hotKeyManager.onToggleHideBoard = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked,
                  Preferences.shared.displayStyle == .dedicatedBoard else { return }
            self.toggleHideBoard()
        }
        hotKeyManager.onTogglePause = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked else { return }
            self.togglePause()
        }
        hotKeyManager.onClearBoard = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked else { return }
            self.dismissAllToasts()
        }
        hotKeyManager.onUndoDismissed = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked,
                  Preferences.shared.displayStyle == .dedicatedBoard else { return }
            self.restoreLastDismissedMenu()
        }
        hotKeyManager.onOpenTopPriorityRoom = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked else { return }
            if self.toastManager.openTopPriorityRoom() {
                self.updateStatusIcon()
            }
        }
        if Preferences.shared.enableGlobalHotKeys {
            hotKeyManager.registerAll()
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let target = Preferences.shared.targetDisplayName
            if let screen = ScreenResolver.resolveTargetScreen(named: target) {
                logMessage("[screen] parameters changed: target '\(screen.localizedName)' frame=\(NSStringFromRect(screen.frame))")
            } else {
                logMessage("[screen] parameters changed: target '\(target)' disconnected")
            }
            self.toastManager.relayoutIfNeeded()
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            logMessage("[app] system woke from sleep; refreshing board and clock")
            self.watcher.setDisplaySleeping(false)
            self.doorayLogWatcher.setDisplaySleeping(false)
            self.toastManager.setDisplaySleeping(false)
            if Preferences.shared.syncWithMacOSFocus {
                self.focusWatcher.checkNow()
            }
            self.handlePauseStateTransition()
            self.toastManager.pruneExpiredNotifications()
            self.toastManager.wakeDueSnoozedGroups()
            self.toastManager.relayoutIfNeeded()
            self.toastManager.refreshClock()
        }

        sleepDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.watcher.setDisplaySleeping(true)
            self.doorayLogWatcher.setDisplaySleeping(true)
            self.toastManager.setDisplaySleeping(true)
        }

        wakeDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.watcher.setDisplaySleeping(false)
            self.doorayLogWatcher.setDisplaySleeping(false)
            self.toastManager.setDisplaySleeping(false)
            if Preferences.shared.syncWithMacOSFocus {
                self.focusWatcher.checkNow()
            }
            self.handlePauseStateTransition()
            self.toastManager.pruneExpiredNotifications()
            self.toastManager.wakeDueSnoozedGroups()
            self.toastManager.relayoutIfNeeded()
            self.toastManager.refreshClock()
        }

        clockChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.handlePauseStateTransition()
            self.toastManager.wakeDueSnoozedGroups()
            self.toastManager.refreshClock()
        }

        tzChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.handlePauseStateTransition()
            self.toastManager.refreshClock()
        }

        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.toastManager.setScreenLocked(true)
        }

        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenUnlocked()
        }

        sessionResignObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.toastManager.setScreenLocked(true)
        }

        sessionBecomeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenUnlocked()
        }

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            logMessage("[app] accessibility display options changed; refreshing appearance")
            self?.toastManager.refreshAppearance()
        }

        powerObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            self.watcher.setLowPowerMode(isLowPower)
            self.doorayLogWatcher.setLowPowerMode(isLowPower)
            self.toastManager.refreshAppearance()
            logMessage("[app] low power mode = \(isLowPower)")
        }

        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self, weak pressureSource] in
            guard let self, let source = pressureSource else { return }
            let isCritical = source.data.contains(.critical)
            self.attachmentEnricher.purgeCachesOnMemoryPressure(critical: isCritical)
            self.toastManager.purgeCachesOnMemoryPressure(critical: isCritical)
            logMessage("[app] memory pressure handled (critical=\(isCritical))")
        }
        pressureSource.resume()
        self.memoryPressureSource = pressureSource

        distObserver = DistributedNotificationCenter.default().addObserver(
            forName: Constants.testNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let title = (info?["title"] as? String) ?? "Dooray 테스트 알림"
            let body = (info?["body"] as? String) ?? "지정한 모니터에서 두레이 신규 알림이 정상 표시됩니다."
            let subtitle = info?["subtitle"] as? String
            let channelId = info?["channelId"] as? String
            let attTitle = (info?["attachmentTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attText = (info?["attachmentText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attColor = (info?["attachmentColor"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attLink = (info?["attachmentLink"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attachment: NotificationAttachment?
            if (attTitle?.isEmpty == false) || (attText?.isEmpty == false) {
                attachment = NotificationAttachment(
                    title: attTitle?.isEmpty == false ? attTitle : nil,
                    text: attText?.isEmpty == false ? attText : nil,
                    titleLink: attLink?.isEmpty == false ? attLink : nil,
                    colorHex: attColor?.isEmpty == false ? attColor : nil
                )
            } else {
                attachment = nil
            }
            let testItem = DoorayNotification(
                recId: 0,
                title: title,
                subtitle: subtitle,
                body: body,
                deliveredDate: Date(),
                isTest: true,
                channelId: channelId,
                attachment: attachment
            )
            self?.toastManager.show(testItem, bypassFilter: true)
        }

        clearObserver = DistributedNotificationCenter.default().addObserver(
            forName: Constants.clearNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.toastManager.dismissAll()
        }

        simulateReadObserver = DistributedNotificationCenter.default().addObserver(
            forName: Constants.simulateReadNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            if let all = info?["all"] as? Bool, all {
                self?.doorayLogWatcher.recordSimulatedRead(channelId: nil)
                self?.toastManager.markAllRead(includeTest: true)
            } else if let chId = info?["channelId"] as? String, !chId.isEmpty {
                self?.doorayLogWatcher.recordSimulatedRead(channelId: chId)
                self?.toastManager.markChannelRead(channelId: chId, knownTitles: [])
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        autoExpireTimer?.invalidate()
        autoExpireTimer = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let sleepDisplayObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepDisplayObserver)
        }
        if let wakeDisplayObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeDisplayObserver)
        }
        if let clockChangeObserver {
            NotificationCenter.default.removeObserver(clockChangeObserver)
        }
        if let tzChangeObserver {
            NotificationCenter.default.removeObserver(tzChangeObserver)
        }
        if let lockObserver {
            DistributedNotificationCenter.default().removeObserver(lockObserver)
        }
        if let unlockObserver {
            DistributedNotificationCenter.default().removeObserver(unlockObserver)
        }
        if let sessionResignObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sessionResignObserver)
        }
        if let sessionBecomeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sessionBecomeObserver)
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
        if let powerObserver {
            NotificationCenter.default.removeObserver(powerObserver)
        }
        if let distObserver {
            DistributedNotificationCenter.default().removeObserver(distObserver)
        }
        if let clearObserver {
            DistributedNotificationCenter.default().removeObserver(clearObserver)
        }
        if let simulateReadObserver {
            DistributedNotificationCenter.default().removeObserver(simulateReadObserver)
        }
        watcher.stop()
        doorayLogWatcher.stop()
        focusWatcher.stop()
        toastManager.stop()
        hotKeyManager.unregisterAll()
    }

    private func handleScreenUnlocked() {
        toastManager.setScreenLocked(false)
        if Preferences.shared.syncWithMacOSFocus {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        toastManager.refreshClock()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        let tooltip: String
        var countTitle = ""
        let isBoardMode = Preferences.shared.displayStyle == .dedicatedBoard

        if Preferences.shared.isEffectivelyPaused {
            let onlyQuietOrFocus = !Preferences.shared.isPaused
                && (Preferences.shared.pausedUntil.map { $0 <= Date() } ?? true)
                && (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
            symbolName = onlyQuietOrFocus ? "moon.zzz" : "bell.slash"
            let badgeNum = toastManager.visibleCount
            let baseText = Preferences.shared.pauseStatusText ?? "일시정지됨"
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                let countDesc = isBoardMode ? "대화방 \(badgeNum)개" : "미확인 \(badgeNum)건"
                tooltip = "DoorayBoard (\(baseText) · \(countDesc))"
            } else {
                tooltip = "DoorayBoard (\(baseText))"
            }
        } else if watcher.status.isPermissionDenied {
            symbolName = "exclamationmark.triangle"
            tooltip = "DoorayBoard (전체 디스크 접근 권한 필요)"
        } else if isBoardMode && Preferences.shared.isBoardHidden {
            symbolName = "eye.slash"
            let badgeNum = toastManager.visibleCount
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                tooltip = "DoorayBoard (보드 숨김 · 대기 중 대화방 \(badgeNum)개)"
            } else {
                tooltip = "DoorayBoard (보드 숨김)"
            }
        } else {
            symbolName = "bell.badge"
            let badgeNum = toastManager.visibleCount
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                let p1Count = toastManager.visibleHighPriorityCount
                let countDesc = isBoardMode ? "대화방 \(badgeNum)개" : "미확인 \(badgeNum)건"
                tooltip = p1Count > 0
                    ? "DoorayBoard (\(countDesc) · 중요 \(p1Count)건)"
                    : "DoorayBoard (\(countDesc))"
            } else {
                tooltip = "DoorayBoard (감시 중)"
            }
        }

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip) {
            image.isTemplate = true
            button.image = image
            button.title = countTitle
            button.imagePosition = countTitle.isEmpty ? .imageOnly : .imageLeading
        } else {
            button.title = countTitle.isEmpty ? "D" : "D\(countTitle)"
        }
        button.toolTip = tooltip
    }

    private func playHighPrioritySoundIfEnabled(priority: NotificationPriority, isTest: Bool) {
        guard !isTest, priority.isHighPriority, Preferences.shared.playSoundOnHighPriority else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSoundDate) >= 2.0 else { return }
        lastSoundDate = now
        if let sound = NSSound(named: NSSound.Name("Glass")) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    private func startAutoExpireTimer() {
        autoExpireTimer?.invalidate()
        autoExpireTickCount = 0
        let timer = Timer(timeInterval: 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.toastManager.pruneExpiredNotifications()
            self.toastManager.wakeDueSnoozedGroups()
            if Preferences.shared.syncWithMacOSFocus {
                self.focusWatcher.checkNow()
            }
            if Preferences.shared.hasExpiredPauseTimer
                || Preferences.shared.isEffectivelyPaused != self.lastEffectivePauseState {
                self.handlePauseStateTransition()
            }
            self.autoExpireTickCount += 1
            if self.autoExpireTickCount >= 60 {
                self.autoExpireTickCount = 0
                rotateAppLogIfNeeded()
            }
        }
        timer.tolerance = 5.0
        RunLoop.main.add(timer, forMode: .common)
        autoExpireTimer = timer
    }

    private func rescheduleSnoozeTimerIfNeeded() {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        guard !Preferences.shared.isPaused else {
            return
        }
        let now = Date()
        var candidates: [Date] = []
        if let until = Preferences.shared.pausedUntil {
            if until <= now {
                Preferences.shared.pausedUntil = nil
            } else {
                candidates.append(until)
            }
        }
        if let overrideUntil = Preferences.shared.quietHoursOverrideUntil {
            if overrideUntil <= now {
                Preferences.shared.quietHoursOverrideUntil = nil
            } else {
                candidates.append(overrideUntil)
            }
        }
        if let focusOverrideUntil = Preferences.shared.focusSyncOverrideUntil {
            if focusOverrideUntil <= now {
                Preferences.shared.focusSyncOverrideUntil = nil
            } else {
                candidates.append(focusOverrideUntil)
            }
        }
        if let nextQuiet = Preferences.shared.quietHoursOption.nextTransitionDate(after: now) {
            candidates.append(nextQuiet)
        }
        guard let nextTarget = candidates.min() else {
            return
        }
        let remaining = max(1.0, nextTarget.timeIntervalSinceNow)
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            self?.handlePauseStateTransition()
        }
        RunLoop.main.add(timer, forMode: .common)
        snoozeTimer = timer
    }

    private func handlePauseStateTransition() {
        let now = Date()
        var expiredAny = false
        if !Preferences.shared.isPaused {
            if let until = Preferences.shared.pausedUntil, until <= now {
                Preferences.shared.pausedUntil = nil
                expiredAny = true
            }
            if let overrideUntil = Preferences.shared.quietHoursOverrideUntil, overrideUntil <= now {
                Preferences.shared.quietHoursOverrideUntil = nil
                expiredAny = true
            }
            if let focusOverrideUntil = Preferences.shared.focusSyncOverrideUntil, focusOverrideUntil <= now {
                Preferences.shared.focusSyncOverrideUntil = nil
                expiredAny = true
            }
        }
        lastEffectivePauseState = Preferences.shared.isEffectivelyPaused
        rescheduleSnoozeTimerIfNeeded()
        updateStatusIcon()
        toastManager.refreshPauseState()
        if expiredAny {
            logMessage("[app] pause/snooze timer transitioned (paused=\(Preferences.shared.isEffectivelyPaused))")
        }
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        populateMenu(menu)
    }

    private func openBoardSettingsMenu(from anchorView: NSView) {
        let menu = NSMenu()
        populateMenu(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchorView)
        (anchorView as? PillActionButton)?.syncHoverFromCursor()
        toastManager.syncBoardHeaderHover()
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let targetName = Preferences.shared.targetDisplayName
        let resolvedScreen = ScreenResolver.resolveTargetScreen(named: targetName)
        let monitorText: String
        if let s = resolvedScreen {
            let w = Int(s.frame.width)
            let h = Int(s.frame.height)
            monitorText = "모니터: \(s.localizedName) (연결됨 · \(w)×\(h))"
        } else {
            monitorText = "모니터: \(targetName) (미연결)"
        }
        let monitorItem = NSMenuItem(title: monitorText, action: nil, keyEquivalent: "")
        monitorItem.isEnabled = false
        menu.addItem(monitorItem)

        let watcherItem = NSMenuItem(title: watcher.status.menuDescription, action: nil, keyEquivalent: "")
        watcherItem.isEnabled = false
        menu.addItem(watcherItem)

        if watcher.status.isPermissionDenied {
            let fdaItem = NSMenuItem(
                title: "전체 디스크 접근 권한 설정 열기",
                action: #selector(openFullDiskAccessSettings),
                keyEquivalent: ""
            )
            fdaItem.target = self
            menu.addItem(fdaItem)
        }

        menu.addItem(.separator())

        let showHints = Preferences.shared.enableGlobalHotKeys
        let p1Items = toastManager.activeHighPriorityItems
        if !p1Items.isEmpty {
            let p1Hint = showHints ? " (⌃⌥⌘O)" : ""
            let p1Header = NSMenuItem(title: "⚡ 중요 알림 바로 이동 (\(toastManager.totalHighPriorityRoomCount))\(p1Hint)", action: nil, keyEquivalent: "")
            p1Header.isEnabled = false
            menu.addItem(p1Header)
            for p1 in p1Items {
                let tag = p1.priority == .mention ? "@멘션" : "DM"
                let snippetText = p1.snippet.isEmpty ? "" : " — \(String(p1.snippet.prefix(26)))"
                let item = NSMenuItem(
                    title: "[\(tag)] \(p1.title)\(snippetText)",
                    action: #selector(jumpToGroupMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = p1.id.uuidString
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let testItem = NSMenuItem(title: "테스트 알림 보내기", action: #selector(sendTestToast), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)

        let replayItem = NSMenuItem(title: "최근 알림 다시 보기", action: #selector(replayLatest), keyEquivalent: "")
        replayItem.target = self
        replayItem.isEnabled = (watcher.latestNotification != nil)
        menu.addItem(replayItem)

        let dismissed = toastManager.dismissedHistory
        if Preferences.shared.displayStyle == .dedicatedBoard, let latestDismissed = dismissed.first {
            let undoHint = showHints ? " (⌃⌥⌘Z)" : ""
            let undoTitle = "↩ 방금 닫은 카드 되돌리기 (\(String(latestDismissed.title.prefix(24))))\(undoHint)"
            let undoItem = NSMenuItem(title: undoTitle, action: #selector(restoreLastDismissedMenu), keyEquivalent: "")
            undoItem.target = self
            menu.addItem(undoItem)

            let historyMenu = NSMenu()
            for entry in dismissed {
                let timeText = toastTimeFormatter.string(from: entry.latestDate)
                let label = "\(entry.title) (\(entry.messages.count)건 · \(timeText))"
                let item = NSMenuItem(title: label, action: #selector(restoreDismissedMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id.uuidString
                historyMenu.addItem(item)
            }
            let historyRoot = NSMenuItem(title: "최근 닫은 알림 (\(dismissed.count))", action: nil, keyEquivalent: "")
            historyRoot.submenu = historyMenu
            menu.addItem(historyRoot)
        }

        let snoozed = toastManager.snoozedCards.sorted { $0.wakeAt < $1.wakeAt }
        if !snoozed.isEmpty {
            let snoozedMenu = NSMenu()
            for entry in snoozed {
                let timeStr = ContextualSnoozeHelper.formatWakeTime(entry.wakeAt)
                let item = NSMenuItem(
                    title: "\(entry.group.title) (\(timeStr) 복귀 · 지금 보기)",
                    action: #selector(wakeSnoozedFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.group.id.uuidString
                snoozedMenu.addItem(item)
            }
            if snoozed.count > 1 {
                snoozedMenu.addItem(.separator())
                let wakeAllItem = NSMenuItem(title: "모든 보류 알림 지금 보기", action: #selector(wakeAllSnoozedFromMenu), keyEquivalent: "")
                wakeAllItem.target = self
                snoozedMenu.addItem(wakeAllItem)
            }
            let snoozedRoot = NSMenuItem(title: "⏰ 보류 중인 알림 (\(snoozed.count))", action: nil, keyEquivalent: "")
            snoozedRoot.submenu = snoozedMenu
            menu.addItem(snoozedRoot)
        }

        let clearHint = showHints ? " (⌃⌥⌘C)" : ""
        let clearMenuTitle: String
        if toastManager.hasPinnedGroups && toastManager.hasUnpinnedGroups {
            clearMenuTitle = "고정 제외 알림 지우기\(clearHint)"
        } else if toastManager.hasPinnedGroups {
            clearMenuTitle = "고정 포함 알림 지우기\(clearHint)"
        } else {
            clearMenuTitle = "표시 중인 알림 모두 지우기\(clearHint)"
        }
        let dismissAllItem = NSMenuItem(title: clearMenuTitle, action: #selector(dismissAllToasts), keyEquivalent: "")
        dismissAllItem.target = self
        dismissAllItem.isEnabled = (toastManager.visibleCount > 0)
        menu.addItem(dismissAllItem)

        menu.addItem(.separator())

        if Preferences.shared.displayStyle == .dedicatedBoard {
            let hideHint = showHints ? " (⌃⌥⌘B)" : ""
            let hideTitle = (Preferences.shared.isBoardHidden ? "👁 보드 다시 보이기" : "보드 일시 숨기기") + hideHint
            let hideItem = NSMenuItem(title: hideTitle, action: #selector(toggleHideBoard), keyEquivalent: "")
            hideItem.target = self
            hideItem.state = Preferences.shared.isBoardHidden ? .on : .off
            menu.addItem(hideItem)
        }

        // Pause / Snooze submenu
        let pauseMenu = NSMenu()
        let isEffectivelyPaused = Preferences.shared.isEffectivelyPaused
        if isEffectivelyPaused {
            let resumeTitle = (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
                ? "▶ 1시간 동안 알림 재개"
                : "▶ 지금 재개"
            let resumeItem = NSMenuItem(title: resumeTitle, action: #selector(resumePauseMenu), keyEquivalent: "")
            resumeItem.target = self
            pauseMenu.addItem(resumeItem)
            pauseMenu.addItem(.separator())
        }
        for (label, mins) in [("15분 일시정지", 15), ("30분 일시정지", 30), ("1시간 일시정지", 60)] {
            let item = NSMenuItem(title: label, action: #selector(snoozeMinutesMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mins
            pauseMenu.addItem(item)
        }
        pauseMenu.addItem(.separator())
        let manualPauseItem = NSMenuItem(title: "직접 해제할 때까지", action: #selector(toggleManualPauseMenu), keyEquivalent: "")
        manualPauseItem.target = self
        manualPauseItem.state = Preferences.shared.isPaused ? .on : .off
        pauseMenu.addItem(manualPauseItem)

        pauseMenu.addItem(.separator())
        let quietMenu = NSMenu()
        for opt in QuietHoursOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectQuietHours(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.quietHoursOption == opt) ? .on : .off
            quietMenu.addItem(item)
        }
        let quietRootTitle = Preferences.shared.quietHoursOption == .off
            ? "방해 금지 스케줄"
            : "방해 금지 스케줄 (\(Preferences.shared.quietHoursOption.displayTitle))"
        let quietRoot = NSMenuItem(title: quietRootTitle, action: nil, keyEquivalent: "")
        quietRoot.submenu = quietMenu
        pauseMenu.addItem(quietRoot)

        pauseMenu.addItem(.separator())
        let focusSyncItem = NSMenuItem(
            title: "macOS 집중 모드(방해 금지) 자동 연동",
            action: #selector(toggleSyncWithMacOSFocus),
            keyEquivalent: ""
        )
        focusSyncItem.target = self
        focusSyncItem.state = Preferences.shared.syncWithMacOSFocus ? .on : .off
        pauseMenu.addItem(focusSyncItem)

        let pauseTitle: String
        if let text = Preferences.shared.pauseStatusText {
            pauseTitle = text + (showHints ? " (⌃⌥⌘P)" : "")
        } else {
            pauseTitle = "일시정지" + (showHints ? " (⌃⌥⌘P)" : "")
        }
        let pauseRoot = NSMenuItem(title: pauseTitle, action: nil, keyEquivalent: "")
        pauseRoot.submenu = pauseMenu
        menu.addItem(pauseRoot)

        // Filter submenu
        let filterMenu = NSMenu()
        for mode in FilterMode.allCases {
            let item = NSMenuItem(title: mode.displayTitle, action: #selector(selectFilterMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (Preferences.shared.filterMode == mode) ? .on : .off
            filterMenu.addItem(item)
        }
        filterMenu.addItem(.separator())
        let channelMentionItem = NSMenuItem(
            title: "@Channel / @All도 멘션 포함",
            action: #selector(toggleChannelMention),
            keyEquivalent: ""
        )
        channelMentionItem.target = self
        channelMentionItem.state = Preferences.shared.includeChannelMention ? .on : .off
        filterMenu.addItem(channelMentionItem)

        let keywords = Preferences.shared.mentionKeywords
        let kwSummary = keywords.isEmpty ? "미설정" : keywords.joined(separator: ", ")
        let kwItem = NSMenuItem(
            title: "멘션 키워드 설정... (\(kwSummary))",
            action: #selector(promptMentionKeywords),
            keyEquivalent: ""
        )
        kwItem.target = self
        filterMenu.addItem(kwItem)

        filterMenu.addItem(.separator())
        let soundItem = NSMenuItem(
            title: "중요 알림(@멘션 · DM) 사운드 재생",
            action: #selector(togglePlaySoundOnHighPriority),
            keyEquivalent: ""
        )
        soundItem.target = self
        soundItem.state = Preferences.shared.playSoundOnHighPriority ? .on : .off
        filterMenu.addItem(soundItem)

        let filterRoot = NSMenuItem(title: "알림 필터", action: nil, keyEquivalent: "")
        filterRoot.submenu = filterMenu
        menu.addItem(filterRoot)

        // Auto-expire submenu
        let expireMenu = NSMenu()
        for opt in AutoExpireOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectAutoExpire(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.autoExpireOption == opt) ? .on : .off
            expireMenu.addItem(item)
        }
        expireMenu.addItem(.separator())
        let keepP1Item = NSMenuItem(
            title: "P1 (@멘션 · DM)은 자동 정리 제외",
            action: #selector(toggleKeepHighPriorityOnAutoExpire),
            keyEquivalent: ""
        )
        keepP1Item.target = self
        keepP1Item.state = Preferences.shared.keepHighPriorityOnAutoExpire ? .on : .off
        expireMenu.addItem(keepP1Item)
        let expireRootTitle = Preferences.shared.autoExpireOption == .off
            ? "오래된 알림 자동 정리"
            : "오래된 알림 자동 정리 (\(Preferences.shared.autoExpireOption.displayTitle))"
        let expireRoot = NSMenuItem(title: expireRootTitle, action: nil, keyEquivalent: "")
        expireRoot.submenu = expireMenu
        menu.addItem(expireRoot)

        // Muted rooms submenu
        let muteMenu = NSMenu()
        let mutedList = Array(Preferences.shared.mutedTitles).sorted()
        if mutedList.isEmpty {
            let emptyItem = NSMenuItem(title: "숨긴 대화방 없음", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            muteMenu.addItem(emptyItem)
        } else {
            for title in mutedList {
                let item = NSMenuItem(title: "\(title) (해제)", action: #selector(unmuteRoomMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = title
                item.state = .on
                muteMenu.addItem(item)
            }
        }
        let unmutedRecent = toastManager.recentTitles.filter { !Preferences.shared.isMuted($0) }
        if !unmutedRecent.isEmpty {
            muteMenu.addItem(.separator())
            let recentMuteSub = NSMenu()
            for title in unmutedRecent {
                let item = NSMenuItem(title: title, action: #selector(muteRoomMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = title
                recentMuteSub.addItem(item)
            }
            let recentMuteRoot = NSMenuItem(title: "최근 대화방 숨기기", action: nil, keyEquivalent: "")
            recentMuteRoot.submenu = recentMuteSub
            muteMenu.addItem(recentMuteRoot)
        }
        let muteRootTitle = mutedList.isEmpty ? "숨긴 대화방 관리" : "숨긴 대화방 관리 (\(mutedList.count))"
        let muteRoot = NSMenuItem(title: muteRootTitle, action: nil, keyEquivalent: "")
        muteRoot.submenu = muteMenu
        menu.addItem(muteRoot)

        // Display style submenu
        let styleMenu = NSMenu()
        for style in DisplayStyle.allCases {
            let item = NSMenuItem(title: style.displayTitle, action: #selector(selectDisplayStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = (Preferences.shared.displayStyle == style) ? .on : .off
            styleMenu.addItem(item)
        }
        let styleRoot = NSMenuItem(title: "표시 방식", action: nil, keyEquivalent: "")
        styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        // Font scale submenu (board mode)
        let fontMenu = NSMenu()
        for opt in FontScaleOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectFontScale(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.fontScale == opt) ? .on : .off
            fontMenu.addItem(item)
        }
        let fontRoot = NSMenuItem(title: "보드 글자 크기", action: nil, keyEquivalent: "")
        fontRoot.submenu = fontMenu
        fontRoot.isEnabled = (Preferences.shared.displayStyle == .dedicatedBoard)
        menu.addItem(fontRoot)

        // Backdrop opacity submenu (board mode)
        let opacityMenu = NSMenu()
        for opt in BackdropOpacityOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectBackdropOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.backdropOpacity == opt) ? .on : .off
            opacityMenu.addItem(item)
        }
        let opacityRoot = NSMenuItem(title: "보드 배경 투명도", action: nil, keyEquivalent: "")
        opacityRoot.submenu = opacityMenu
        opacityRoot.isEnabled = (Preferences.shared.displayStyle == .dedicatedBoard)
        menu.addItem(opacityRoot)

        let dimStandbyItem = NSMenuItem(
            title: "대기 화면 어둡게 (눈부심 방지)",
            action: #selector(toggleDimStandbyMode),
            keyEquivalent: ""
        )
        dimStandbyItem.target = self
        dimStandbyItem.state = Preferences.shared.dimStandbyMode ? .on : .off
        dimStandbyItem.isEnabled = (Preferences.shared.displayStyle == .dedicatedBoard)
        menu.addItem(dimStandbyItem)

        let sharePrivacyItem = NSMenuItem(
            title: "화면 공유·녹화에서 보드 숨기기",
            action: #selector(toggleHideFromScreenSharing),
            keyEquivalent: ""
        )
        sharePrivacyItem.target = self
        sharePrivacyItem.state = Preferences.shared.hideFromScreenSharing ? .on : .off
        menu.addItem(sharePrivacyItem)

        let hotKeyItem = NSMenuItem(
            title: "글로벌 단축키 사용 (⌃⌥⌘B/P/C/Z/O)",
            action: #selector(toggleEnableGlobalHotKeys),
            keyEquivalent: ""
        )
        hotKeyItem.target = self
        hotKeyItem.state = Preferences.shared.enableGlobalHotKeys ? .on : .off
        menu.addItem(hotKeyItem)

        // Duration submenu (banner mode only)
        let durationMenu = NSMenu()
        let durations: [(String, Double)] = [
            ("4초", 4.0),
            ("6초", 6.0),
            ("10초", 10.0),
            ("직접 닫을 때까지", 0.0),
        ]
        for (label, sec) in durations {
            let item = NSMenuItem(title: label, action: #selector(selectDuration(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sec
            item.state = (Preferences.shared.toastDuration == sec) ? .on : .off
            durationMenu.addItem(item)
        }
        let durationRoot = NSMenuItem(title: "표시 시간 (배너 전용)", action: nil, keyEquivalent: "")
        durationRoot.submenu = durationMenu
        durationRoot.isEnabled = (Preferences.shared.displayStyle == .banner)
        menu.addItem(durationRoot)

        // Position submenu (banner mode only)
        let posMenu = NSMenu()
        for pos in ToastPosition.allCases {
            let item = NSMenuItem(title: pos.displayTitle, action: #selector(selectPosition(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pos.rawValue
            item.state = (Preferences.shared.toastPosition == pos) ? .on : .off
            posMenu.addItem(item)
        }
        let posRoot = NSMenuItem(title: "배너 표시 위치", action: nil, keyEquivalent: "")
        posRoot.submenu = posMenu
        posRoot.isEnabled = (Preferences.shared.displayStyle == .banner)
        menu.addItem(posRoot)

        // Target display submenu
        let screenMenu = NSMenu()
        let resolvedId = resolvedScreen.flatMap { ScreenResolver.displayId(for: $0) }
        for (idx, screen) in NSScreen.screens.enumerated() {
            let w = Int(screen.frame.width)
            let h = Int(screen.frame.height)
            let mainTag = (idx == 0) ? " · 주 모니터" : ""
            let dispId = ScreenResolver.displayId(for: screen)
            let item = NSMenuItem(
                title: "\(screen.localizedName) (\(w)×\(h)\(mainTag))",
                action: #selector(selectDisplay(_:)),
                keyEquivalent: ""
            )
            item.target = self
            var payload: [String: Any] = ["name": screen.localizedName]
            if let dispId { payload["id"] = dispId }
            item.representedObject = payload
            let isMatched: Bool
            if let dispId, let resolvedId {
                isMatched = (dispId == resolvedId)
            } else {
                isMatched = (screen.localizedName == resolvedScreen?.localizedName)
            }
            item.state = isMatched ? .on : .off
            screenMenu.addItem(item)
        }
        screenMenu.addItem(.separator())
        let customDisplayItem = NSMenuItem(
            title: "모니터 이름 직접 입력...",
            action: #selector(promptCustomDisplayName),
            keyEquivalent: ""
        )
        customDisplayItem.target = self
        screenMenu.addItem(customDisplayItem)
        let screenRoot = NSMenuItem(title: "대상 모니터", action: nil, keyEquivalent: "")
        screenRoot.submenu = screenMenu
        menu.addItem(screenRoot)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "종료", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    private func unhideBoardIfNeeded() {
        if Preferences.shared.displayStyle == .dedicatedBoard && Preferences.shared.isBoardHidden {
            Preferences.shared.isBoardHidden = false
            updateStatusIcon()
            toastManager.ensureBoardVisibleIfNeeded()
        }
    }

    @objc private func sendTestToast() {
        unhideBoardIfNeeded()
        let item = DoorayNotification(
            recId: 0,
            title: "Dooray 테스트 알림",
            subtitle: "Dooray Messenger",
            body: "지정한 모니터에서 두레이 신규 알림이 정상 표시됩니다.",
            deliveredDate: Date(),
            isTest: true
        )
        toastManager.show(item, bypassFilter: true)
    }

    @objc private func replayLatest() {
        guard let latest = watcher.latestNotification else { return }
        unhideBoardIfNeeded()
        var replayed = latest
        if replayed.channelId == nil {
            replayed.channelId = doorayLogWatcher.lookupChannelId(forTitle: replayed.title)
        }
        if replayed.attachment == nil {
            replayed.attachment = toastManager.cachedAttachment(forNotificationId: replayed.id)
        }
        replayed.priority = NotificationClassifier.classify(
            title: replayed.title,
            rawBody: replayed.cleanBody,
            parsedSender: replayed.sender
        )
        if replayed.priority != .mention, let att = replayed.attachment {
            let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
            if NotificationClassifier.containsMentionKeyword(in: combined) {
                replayed.priority = .mention
            }
        }
        toastManager.show(replayed, bypassFilter: true)
        if replayed.attachment == nil && attachmentEnricher.shouldEnrich(replayed) {
            let notifId = replayed.id
            attachmentEnricher.enrich(replayed, bypassAttemptCache: true) { [weak self] att in
                guard let self, let att else { return }
                self.toastManager.applyAttachment(notificationId: notifId, attachment: att)
            }
        }
    }

    @objc private func dismissAllToasts() {
        toastManager.dismissVisible()
    }

    @objc private func toggleHideBoard() {
        guard Preferences.shared.displayStyle == .dedicatedBoard else { return }
        Preferences.shared.isBoardHidden.toggle()
        updateStatusIcon()
        toastManager.ensureBoardVisibleIfNeeded()
        logMessage("[app] isBoardHidden = \(Preferences.shared.isBoardHidden)")
    }

    @objc private func toggleDimStandbyMode() {
        Preferences.shared.dimStandbyMode.toggle()
        toastManager.refreshAppearance()
        logMessage("[app] dimStandbyMode = \(Preferences.shared.dimStandbyMode)")
    }

    @objc private func toggleSyncWithMacOSFocus() {
        Preferences.shared.syncWithMacOSFocus.toggle()
        if !Preferences.shared.syncWithMacOSFocus {
            Preferences.shared.focusSyncOverrideUntil = nil
        } else {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        logMessage("[app] syncWithMacOSFocus = \(Preferences.shared.syncWithMacOSFocus)")
    }

    @objc private func toggleHideFromScreenSharing() {
        Preferences.shared.hideFromScreenSharing.toggle()
        toastManager.refreshSharingType()
        logMessage("[app] hideFromScreenSharing = \(Preferences.shared.hideFromScreenSharing)")
    }

    @objc private func toggleEnableGlobalHotKeys() {
        Preferences.shared.enableGlobalHotKeys.toggle()
        if Preferences.shared.enableGlobalHotKeys {
            hotKeyManager.registerAll()
        } else {
            hotKeyManager.unregisterAll()
        }
        logMessage("[app] enableGlobalHotKeys = \(Preferences.shared.enableGlobalHotKeys)")
    }

    @objc private func restoreLastDismissedMenu() {
        guard !toastManager.dismissedHistory.isEmpty else { return }
        unhideBoardIfNeeded()
        if let title = toastManager.restoreLastDismissed() {
            updateStatusIcon()
            logMessage("[app] restored last dismissed card '\(title)'")
        }
    }

    @objc private func restoreDismissedMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        unhideBoardIfNeeded()
        if let title = toastManager.restoreDismissed(id: id) {
            updateStatusIcon()
            logMessage("[app] restored dismissed card '\(title)'")
        }
    }

    @objc private func wakeSnoozedFromMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        unhideBoardIfNeeded()
        toastManager.wakeSnoozedGroup(id: id)
    }

    @objc private func wakeAllSnoozedFromMenu() {
        unhideBoardIfNeeded()
        toastManager.wakeAllSnoozedGroups()
    }

    @objc private func jumpToGroupMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        toastManager.activateGroupOrBanner(id: id)
        updateStatusIcon()
    }

    @objc private func selectQuietHours(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = QuietHoursOption(rawValue: raw) else { return }
        Preferences.shared.quietHoursOption = opt
        Preferences.shared.quietHoursOverrideUntil = nil
        handlePauseStateTransition()
        logMessage("[app] quietHours = \(opt.rawValue)")
    }

    @objc private func togglePause() {
        if Preferences.shared.isEffectivelyPaused {
            Preferences.shared.resumeFromPause()
        } else {
            Preferences.shared.isPaused = true
            Preferences.shared.pausedUntil = nil
        }
        handlePauseStateTransition()
        logMessage("[app] isPaused = \(Preferences.shared.isEffectivelyPaused)")
    }

    @objc private func resumePauseMenu() {
        Preferences.shared.resumeFromPause()
        handlePauseStateTransition()
        logMessage("[app] resumed from pause")
    }

    @objc private func toggleManualPauseMenu() {
        if Preferences.shared.isPaused {
            Preferences.shared.isPaused = false
        } else {
            Preferences.shared.isPaused = true
            Preferences.shared.pausedUntil = nil
        }
        handlePauseStateTransition()
        logMessage("[app] manual pause toggled (isPaused=\(Preferences.shared.isPaused))")
    }

    @objc private func snoozeMinutesMenu(_ sender: NSMenuItem) {
        guard let mins = sender.representedObject as? Int, mins > 0 else { return }
        Preferences.shared.snooze(minutes: mins)
        handlePauseStateTransition()
        logMessage("[app] snoozed for \(mins) minute(s)")
    }

    @objc private func togglePlaySoundOnHighPriority() {
        Preferences.shared.playSoundOnHighPriority.toggle()
        logMessage("[app] playSoundOnHighPriority = \(Preferences.shared.playSoundOnHighPriority)")
    }

    @objc private func selectAutoExpire(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let opt = AutoExpireOption(rawValue: raw) else { return }
        Preferences.shared.autoExpireOption = opt
        toastManager.pruneExpiredNotifications()
        logMessage("[app] autoExpireMinutes = \(opt.rawValue)")
    }

    @objc private func toggleKeepHighPriorityOnAutoExpire() {
        Preferences.shared.keepHighPriorityOnAutoExpire.toggle()
        toastManager.pruneExpiredNotifications()
        logMessage("[app] keepHighPriorityOnAutoExpire = \(Preferences.shared.keepHighPriorityOnAutoExpire)")
    }

    @objc private func selectFontScale(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = FontScaleOption(rawValue: raw) else { return }
        Preferences.shared.fontScale = opt
        toastManager.refreshAppearance()
        logMessage("[app] fontScale = \(opt.rawValue)")
    }

    @objc private func selectBackdropOpacity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = BackdropOpacityOption(rawValue: raw) else { return }
        Preferences.shared.backdropOpacity = opt
        toastManager.refreshAppearance()
        logMessage("[app] backdropOpacity = \(opt.rawValue)")
    }

    @objc private func selectFilterMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = FilterMode(rawValue: raw) else { return }
        Preferences.shared.filterMode = mode
        toastManager.applyFilterChanges()
        logMessage("[app] filterMode = \(mode.rawValue)")
    }

    private func resetFilterToAll() {
        Preferences.shared.filterMode = .priorityAll
        toastManager.applyFilterChanges()
        logMessage("[app] filterMode = priorityAll (via board pill)")
    }

    @objc private func toggleChannelMention() {
        Preferences.shared.includeChannelMention.toggle()
        toastManager.reclassifyAllAndRefresh()
        logMessage("[app] includeChannelMention = \(Preferences.shared.includeChannelMention)")
    }

    @objc private func promptMentionKeywords() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "멘션 키워드 설정"
        alert.informativeText = "본인 멘션으로 강조(P1)할 키워드를 쉼표(,)로 구분해 입력하세요.\n비워두면 직접 멘션 감지를 비활성화합니다.\n예: @홍길동, @닉네임, 긴급"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.stringValue = Preferences.shared.mentionKeywords.joined(separator: ", ")
        input.placeholderString = "예: @홍길동, @닉네임, 긴급"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        if alert.runModal() == .alertFirstButtonReturn {
            let parsed = input.stringValue
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            Preferences.shared.mentionKeywords = parsed
            toastManager.reclassifyAllAndRefresh()
            logMessage("[app] updated mentionKeywords count=\(parsed.count)")
        }
    }

    @objc private func muteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        toastManager.muteRoom(title: title)
        toastManager.relayoutIfNeeded()
    }

    @objc private func unmuteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        Preferences.shared.unmuteTitle(title)
        toastManager.relayoutIfNeeded()
        logMessage("[app] unmuted room '\(title)'")
    }

    @objc private func selectDisplayStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = DisplayStyle(rawValue: raw) else { return }
        Preferences.shared.displayStyle = style
        if style == .dedicatedBoard {
            Preferences.shared.isBoardHidden = false
        }
        toastManager.switchDisplayStyle()
        updateStatusIcon()
        logMessage("[app] displayStyle = \(style.rawValue)")
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        guard let sec = sender.representedObject as? Double else { return }
        Preferences.shared.toastDuration = sec
        logMessage("[app] toastDuration = \(sec)s")
    }

    @objc private func selectPosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pos = ToastPosition(rawValue: raw) else { return }
        Preferences.shared.toastPosition = pos
        toastManager.relayoutIfNeeded()
        logMessage("[app] toastPosition = \(pos.rawValue)")
    }

    @objc private func selectDisplay(_ sender: NSMenuItem) {
        if let info = sender.representedObject as? [String: Any],
           let name = info["name"] as? String {
            let dispId = info["id"] as? UInt32
            applyDisplaySelection(name, displayId: dispId)
            return
        }
        guard let name = sender.representedObject as? String else { return }
        applyDisplaySelection(name, displayId: nil)
    }

    private func applyDisplaySelection(_ name: String, displayId: UInt32? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Preferences.shared.targetDisplayName = trimmed
        Preferences.shared.targetDisplayId = displayId
        toastManager.relayoutIfNeeded()
        logMessage("[app] targetDisplayName = \(trimmed) (id=\(displayId.map(String.init) ?? "none"))")
    }

    @objc private func promptCustomDisplayName() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "대상 모니터 지정"
        alert.informativeText = "알림 보드를 띄울 모니터 이름(또는 일부 문자열)을 입력하세요.\n예: TYPE-C, DELL U2723QE, HP E243i"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "적용")
        alert.addButton(withTitle: "취소")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = Preferences.shared.targetDisplayName
        input.placeholderString = "예: TYPE-C"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        if alert.runModal() == .alertFirstButtonReturn {
            applyDisplaySelection(input.stringValue, displayId: nil)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - CLI & Entrypoint

private struct CLIOptions {
    var showHelp = false
    var showVersion = false
    var showStatus = false
    var sendTest = false
    var clear = false
    var title: String?
    var body: String?
    var channelId: String?
    var attachmentTitle: String?
    var attachmentText: String?
    var attachmentColor: String?
    var attachmentLink: String?
    var display: String?
    var simulateReadChannel: String?
    var simulateReadAll = false
    var probeEnrichChannel: String?
}

private func printCLIUsage() {
    print("""
    DoorayBoard \(Constants.appVersion) — Dedicated macOS notification board for Dooray Messenger

    Usage:
      DoorayBoard [options]

    Options:
      --display <name>             Temporarily target a display by name or substring
      --send-test                  Send a test notification to the running instance
        --title <text>             Notification title
        --body <text>              Notification body
        --channel-id <id>          Channel ID for grouping / deep link
        --attachment-title <text>  Attachment card title
        --attachment-text <text>   Attachment card body preview
        --attachment-color <hex>   Attachment accent color (e.g. #6a7dd0)
        --attachment-link <url>    Attachment clickable URL (http/https)
      --clear                      Clear all cards from the board
      --simulate-read-channel <id> Simulate reading a channel (auto-dismiss test)
      --simulate-read-all          Simulate marking all channels read
      --probe-enrich <channelId>   Probe latest attachment block via Dooray WAPI
      --status                     Print diagnostic summary (no PII/cookies) and exit
      -v, --version                Print version and exit
      -h, --help                   Show this help message and exit
    """)
}

private func parseCLIArguments() -> CLIOptions {
    let args = CommandLine.arguments
    var opts = CLIOptions()

    func requireValue(for flag: String, index: inout Int) -> String {
        guard index + 1 < args.count else {
            fputs("Error: Missing value for \(flag)\n", stderr)
            exit(2)
        }
        index += 1
        return args[index]
    }

    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            opts.showHelp = true
        case "-v", "--version":
            opts.showVersion = true
        case "--status":
            opts.showStatus = true
        case "--send-test":
            opts.sendTest = true
        case "--clear":
            opts.clear = true
        case "--title":
            opts.title = requireValue(for: arg, index: &i)
        case "--body":
            opts.body = requireValue(for: arg, index: &i)
        case "--channel-id":
            opts.channelId = requireValue(for: arg, index: &i)
        case "--attachment-title":
            opts.attachmentTitle = requireValue(for: arg, index: &i)
        case "--attachment-text":
            opts.attachmentText = requireValue(for: arg, index: &i)
        case "--attachment-color":
            opts.attachmentColor = requireValue(for: arg, index: &i)
        case "--attachment-link":
            opts.attachmentLink = requireValue(for: arg, index: &i)
        case "--display":
            opts.display = requireValue(for: arg, index: &i)
        case "--simulate-read-channel":
            opts.simulateReadChannel = requireValue(for: arg, index: &i)
        case "--simulate-read-all":
            opts.simulateReadAll = true
        case "--probe-enrich":
            opts.probeEnrichChannel = requireValue(for: arg, index: &i)
        case let x where x.hasPrefix("-psn_"):
            break
        default:
            fputs("Error: Unknown option '\(arg)'. Run with --help for usage.\n", stderr)
            exit(2)
        }
        i += 1
    }
    return opts
}

private var lockFD: Int32 = -1

private enum LockAcquireResult {
    case acquired
    case alreadyRunning
    case failed(Int32)
}

private func acquireSingleInstanceLock() -> LockAcquireResult {
    let fd = open(Constants.lockFilePath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    guard fd >= 0 else {
        return .failed(errno)
    }
    var st = stat()
    if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_uid != getuid() {
        close(fd)
        return .failed(EPERM)
    }
    _ = fchmod(fd, 0o600)
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let err = errno
        close(fd)
        if err == EWOULDBLOCK || err == EAGAIN {
            return .alreadyRunning
        }
        return .failed(err)
    }
    lockFD = fd
    let pidStr = "\(getpid())\n"
    ftruncate(fd, 0)
    _ = pidStr.withCString { write(fd, $0, strlen($0)) }
    return .acquired
}

#if !DOORAYBOARD_TESTING
private let cli = parseCLIArguments()

if cli.showHelp {
    printCLIUsage()
    exit(0)
}

if cli.showVersion {
    print("DoorayBoard \(Constants.appVersion)")
    exit(0)
}

if cli.showStatus {
    let prefs = Preferences.shared
    if case .active = FocusModeWatcher.readCurrentFocusState() {
        prefs.isMacOSFocusCurrentlyActive = true
    } else {
        prefs.isMacOSFocusCurrentlyActive = false
    }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: Constants.bundleID)
        .filter { $0.processIdentifier != getpid() }
    let pidsText = running.isEmpty ? "none" : running.map { "\($0.processIdentifier)" }.joined(separator: ", ")
    let targetName = prefs.targetDisplayName
    let resolved = ScreenResolver.resolveTargetScreen(named: targetName)
    let screens = NSScreen.screens.enumerated().map { idx, s in
        let tag = idx == 0 ? "primary" : "secondary"
        return "\(s.localizedName) (\(Int(s.frame.width))x\(Int(s.frame.height)), \(tag))"
    }
    let lastWatcherLine: String = {
        guard let data = FileManager.default.contents(atPath: Constants.appLogFilePath) else {
            return "(log unavailable)"
        }
        let text = String(decoding: data, as: UTF8.self)
        let matching = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0.contains("[watcher] status ->") || $0.contains("[watcher] DB access OK") }
        return matching.last ?? "(no watcher status logged yet)"
    }()
    print("DoorayBoard \(Constants.appVersion)")
    print("runningPids: \(pidsText)")
    print("displayStyle: \(prefs.displayStyle.rawValue)")
    print("boardHidden: \(prefs.isBoardHidden)")
    print("targetDisplay: \(targetName) -> \(resolved.map { $0.localizedName } ?? "disconnected")")
    print("connectedDisplays: \(screens.isEmpty ? "none" : screens.joined(separator: "; "))")
    print("filterMode: \(prefs.filterMode.rawValue) (includeChannelMention=\(prefs.includeChannelMention))")
    print("mentionKeywordsCount: \(prefs.mentionKeywords.count)")
    print("mutedRoomsCount: \(prefs.mutedTitles.count)")
    print("pauseState: \(prefs.isEffectivelyPaused ? (prefs.pauseStatusText ?? "paused") : "active")")
    print("quietHours: \(prefs.quietHoursOption.rawValue) (active=\(prefs.isQuietHoursActive))")
    print("autoExpire: \(prefs.autoExpireOption.displayTitle) (keepP1=\(prefs.keepHighPriorityOnAutoExpire))")
    print("appearance: fontScale=\(prefs.fontScale.rawValue), backdropOpacity=\(prefs.backdropOpacity.rawValue), dimStandby=\(prefs.dimStandbyMode)")
    print("focusSync: \(prefs.syncWithMacOSFocus) (macOSFocus=\(prefs.isMacOSFocusCurrentlyActive))")
    print("hideFromScreenSharing: \(prefs.hideFromScreenSharing)")
    print("globalHotKeys: \(prefs.enableGlobalHotKeys)")
    print("lowPowerMode: \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
    print("playSoundOnHighPriority: \(prefs.playSoundOnHighPriority)")
    print("lastWatcherStatus: \(lastWatcherLine)")
    exit(0)
}

if cli.clear {
    DistributedNotificationCenter.default().postNotificationName(
        Constants.clearNotificationName,
        object: nil,
        userInfo: nil,
        deliverImmediately: true
    )
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    print("Sent clear command to running DoorayBoard instance.")
    exit(0)
}

if cli.simulateReadAll || cli.simulateReadChannel != nil {
    var userInfo: [AnyHashable: Any] = [:]
    if cli.simulateReadAll {
        userInfo["all"] = true
    } else if let chId = cli.simulateReadChannel {
        userInfo["channelId"] = chId
    }
    DistributedNotificationCenter.default().postNotificationName(
        Constants.simulateReadNotificationName,
        object: nil,
        userInfo: userInfo,
        deliverImmediately: true
    )
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    print("Sent simulate-read command to running DoorayBoard instance.")
    exit(0)
}

if let probeChannel = cli.probeEnrichChannel {
    let enricher = DoorayAttachmentEnricher()
    if let res = enricher.probeLatestAttachment(channelId: probeChannel) {
        print("channelId: \(probeChannel)")
        print("summary: \(res.summary)")
        print("attachment.title: \(res.attachment.title ?? "(none)")")
        print("attachment.text: \(res.attachment.text ?? "(none)")")
        print("attachment.color: \(res.attachment.colorHex ?? "(none)")")
        exit(0)
    } else {
        fputs("Failed to probe attachment for channelId=\(probeChannel)\n", stderr)
        exit(1)
    }
}

if cli.sendTest {
    var userInfo: [AnyHashable: Any] = [:]
    if let title = cli.title { userInfo["title"] = title }
    if let body = cli.body { userInfo["body"] = body }
    if let channelId = cli.channelId { userInfo["channelId"] = channelId }
    if let attTitle = cli.attachmentTitle { userInfo["attachmentTitle"] = attTitle }
    if let attText = cli.attachmentText { userInfo["attachmentText"] = attText }
    if let attColor = cli.attachmentColor { userInfo["attachmentColor"] = attColor }
    if let attLink = cli.attachmentLink { userInfo["attachmentLink"] = attLink }
    DistributedNotificationCenter.default().postNotificationName(
        Constants.testNotificationName,
        object: nil,
        userInfo: userInfo,
        deliverImmediately: true
    )
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    print("Sent test notification to running DoorayBoard instance.")
    exit(0)
}

if let display = cli.display, !display.isEmpty {
    Preferences.shared.cliDisplayOverride = display
}

switch acquireSingleInstanceLock() {
case .acquired:
    break
case .alreadyRunning:
    logMessage("[app] another instance is already running; exiting")
    exit(0)
case .failed(let code):
    logMessage("[app] failed to acquire single-instance lock at \(Constants.lockFilePath) (errno=\(code))")
    exit(1)
}

rotateAppLogIfNeeded()

private var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        logMessage("[app] received termination signal (\(sig)); shutting down cleanly")
        NSApp.terminate(nil)
    }
    src.resume()
    signalSources.append(src)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
#else
runDoorayBoardTestHarness()
#endif
