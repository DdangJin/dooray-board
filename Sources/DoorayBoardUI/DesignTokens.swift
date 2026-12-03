import AppKit
import DoorayBoardCore
import Foundation

// MARK: - CardScale Sizing Metrics

public struct AttachmentSizingMetrics: Equatable, Sendable {
    public let titleSize: CGFloat
    public let textSize: CGFloat
    public let textMaxLines: Int
    public let verticalPadding: CGFloat
}

public extension CardScale {
    func titleFontSize(multiplier: Double = 1.0, isDense: Bool = false) -> CGFloat {
        let base: CGFloat
        if isDense {
            base = 15
        } else {
            switch self {
            case .hero: base = 30
            case .large: base = 21
            case .medium: base = 19
            case .compact: base = 16
            }
        }
        return round(base * CGFloat(multiplier))
    }

    var titleMaxLines: Int { 1 }

    func subtitleFontSize(multiplier: Double = 1.0, isDense: Bool = false) -> CGFloat {
        let base: CGFloat
        if isDense {
            base = 11
        } else {
            switch self {
            case .hero: base = 18
            case .large: base = 15
            case .medium: base = 13
            case .compact: base = 12
            }
        }
        return round(base * CGFloat(multiplier))
    }

    func bodyFontSize(multiplier: Double = 1.0, isDense: Bool = false) -> CGFloat {
        let base: CGFloat
        if isDense {
            base = 13
        } else {
            switch self {
            case .hero: base = 22
            case .large: base = 17
            case .medium: base = 15
            case .compact: base = 14
            }
        }
        return round(base * CGFloat(multiplier))
    }

    func bodyMaxLines(isDense: Bool = false) -> Int {
        if isDense { return 3 }
        switch self {
        case .hero: return 6
        case .large: return 7
        case .medium: return 4
        case .compact: return 4
        }
    }

    func timeFontSize(multiplier: Double = 1.0, isDense: Bool = false) -> CGFloat {
        let base: CGFloat
        if isDense {
            base = 11
        } else {
            switch self {
            case .hero: base = 16
            case .large: base = 13
            case .medium, .compact: base = 12
            }
        }
        return round(base * CGFloat(multiplier))
    }

    var padding: CGFloat {
        switch self {
        case .hero: return 28
        case .large: return 20
        case .medium: return 16
        case .compact: return 14
        }
    }

    var stackSpacing: CGFloat {
        switch self {
        case .hero: return 12
        case .large: return 9
        case .medium: return 6
        case .compact: return 5
        }
    }

    func maxMessagesToShow(isDense: Bool = false) -> Int {
        if isDense { return 1 }
        switch self {
        case .hero, .large: return 3
        case .medium, .compact: return 2
        }
    }

    func attachmentMetrics(
        isPrimary: Bool,
        messageCount: Int,
        multiplier: Double = 1.0,
        isDense: Bool = false
    ) -> AttachmentSizingMetrics {
        let titleBaseSize: CGFloat
        let textBaseSize: CGFloat
        let textMaxLinesSingle: Int
        let vPad: CGFloat

        if isDense {
            titleBaseSize = 11.5
            textBaseSize = 11
            textMaxLinesSingle = 1
            vPad = 5
        } else {
            switch self {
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
            }
        }

        let titleSize = round((isPrimary ? titleBaseSize : max(10.5, titleBaseSize - 2)) * CGFloat(multiplier))
        let textSize = round((isPrimary ? textBaseSize : max(10.0, textBaseSize - 1.5)) * CGFloat(multiplier))
        let textMaxLines = (messageCount == 1) ? textMaxLinesSingle : (isPrimary ? 2 : 1)
        return AttachmentSizingMetrics(
            titleSize: titleSize,
            textSize: textSize,
            textMaxLines: textMaxLines,
            verticalPadding: vPad
        )
    }
}

// MARK: - Explicit Light-Mode-Safe HUD Colors

public enum BoardColors {
    public static let textPrimary = NSColor.white

    public static func textWhite(alpha: CGFloat) -> NSColor {
        NSColor.white.withAlphaComponent(alpha)
    }

    public static func senderColor(priority: PriorityTier, isPrimary: Bool = true) -> NSColor {
        if priority == .mention {
            return NSColor.systemOrange.blended(withFraction: 0.35, of: .white) ?? NSColor.white
        }
        return NSColor(calibratedRed: 0.56, green: 0.80, blue: 1.0, alpha: isPrimary ? 0.96 : 0.78)
    }

    public static func attachmentTitle(isPrimary: Bool = true) -> NSColor {
        NSColor(calibratedRed: 0.49, green: 0.74, blue: 1.0, alpha: isPrimary ? 0.98 : 0.78)
    }

    public static let mentionHighlightForeground: NSColor =
        NSColor.systemOrange.blended(withFraction: 0.25, of: .white) ?? NSColor.systemOrange

    public static let mentionHighlightBackground: NSColor =
        NSColor.systemOrange.withAlphaComponent(0.24)

    public static let oledBlack: NSColor = NSColor(calibratedWhite: 0.0, alpha: 1.0)

    public static func backdrop(opacity: BackdropOpacityOption, reduceTransparency: Bool) -> NSColor {
        let alpha: CGFloat = reduceTransparency ? 0.96 : CGFloat(opacity.alpha)
        return NSColor(calibratedWhite: 0.06, alpha: alpha)
    }

    public static func doorayAccent(from hexOrName: String?) -> NSColor {
        let rgb: DoorayBoardCore.RGBColor = DoorayColorParser.parse(hexOrName)
        return NSColor.fromDoorayRGB(rgb)
    }
}

// MARK: - Mention Matching & Attributed Text Builder

public struct DefaultMentionRangeMatcher: MentionRangeMatching, Sendable {
    public init() {}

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
        return (v >= 48 && v <= 57)
            || (v >= 65 && v <= 90)
            || (v >= 97 && v <= 122)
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

    public func matchRanges(in text: String, rule: MentionRule) -> [DoorayBoardCore.TextRange] {
        guard !text.isEmpty else { return [] }
        var ranges: [DoorayBoardCore.TextRange] = []

        for kw in rule.keywords {
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: trimmed, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                let nsRange = NSRange(found, in: text)
                ranges.append(DoorayBoardCore.TextRange(utf16Location: nsRange.location, utf16Length: nsRange.length))
                searchStart = found.upperBound
            }
        }

        if rule.includeChannelMention {
            for token in ["@channel", "@all"] {
                var searchStart = text.startIndex
                while searchStart < text.endIndex,
                      let found = text.range(of: token, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                    if Self.isTokenBoundary(text, range: found) {
                        let nsRange = NSRange(found, in: text)
                        ranges.append(DoorayBoardCore.TextRange(utf16Location: nsRange.location, utf16Length: nsRange.length))
                    }
                    searchStart = found.upperBound
                }
            }
        }

        return ranges
    }
}

public struct MentionAttributedTextBuilder: Sendable {
    private let matcher: any MentionRangeMatching
    private let rule: MentionRule

    public init(
        matcher: any MentionRangeMatching = DefaultMentionRangeMatcher(),
        rule: MentionRule = MentionRule()
    ) {
        self.matcher = matcher
        self.rule = rule
    }

    @MainActor
    public func attributedString(
        text: String,
        baseFont: NSFont,
        baseColor: NSColor,
        highlightColor: NSColor = BoardColors.mentionHighlightForeground,
        highlightBackground: NSColor? = BoardColors.mentionHighlightBackground
    ) -> NSAttributedString {
        let attr = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: baseFont,
                .foregroundColor: baseColor,
            ]
        )
        let ranges = matcher.matchRanges(in: text, rule: rule)
        if !ranges.isEmpty {
            let boldFont = NSFont.systemFont(ofSize: baseFont.pointSize, weight: .bold)
            var hlAttrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: highlightColor,
                .font: boldFont,
            ]
            if let highlightBackground {
                hlAttrs[.backgroundColor] = highlightBackground
            }
            for match in ranges {
                let nsRange = NSRange(location: match.utf16Location, length: match.utf16Length)
                if nsRange.location >= 0 && nsRange.length > 0 && nsRange.location + nsRange.length <= attr.length {
                    attr.addAttributes(hlAttrs, range: nsRange)
                }
            }
        }
        return attr
    }
}

// MARK: - Relative Time & Visual Decay

public enum BoardTimeAndDecay {
    public static func formatRelativeTime(
        from date: Date,
        now: Date,
        calendar: Calendar = .current
    ) -> String {
        let diff = max(0, Int(now.timeIntervalSince(date)))
        if diff < 60 { return "방금 전" }
        if diff < 3600 { return "\(diff / 60)분 전" }
        if diff < 86400 { return "\(diff / 3600)시간 전" }
        let startOfToday = calendar.startOfDay(for: now)
        if let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday),
           calendar.isDate(date, inSameDayAs: startOfYesterday) {
            return "어제"
        }
        return "\(diff / 86400)일 전"
    }

    public static func formatCardTimeText(
        date: Date,
        priority: PriorityTier,
        earliestHighPriorityDate: Date? = nil,
        scale: CardScale,
        isTest: Bool,
        now: Date,
        calendar: Calendar = .current
    ) -> (text: String, isOverdue: Bool) {
        let rel = formatRelativeTime(from: date, now: now, calendar: calendar)
        let sameDay = calendar.isDate(date, inSameDayAs: now)
        let abs = sameDay
            ? BoardFormatters.formatTime(date, calendar: calendar)
            : BoardFormatters.formatShortDateTime(date, calendar: calendar)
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

    public static func visualDecayAlpha(
        latestDate: Date?,
        isPinned: Bool,
        highestPriority: PriorityTier,
        isHovered: Bool,
        increaseContrast: Bool,
        now: Date
    ) -> Double {
        if isHovered || isPinned || highestPriority.isHighPriority || increaseContrast {
            return 1.0
        }
        guard let latestDate else { return 1.0 }
        let age = now.timeIntervalSince(latestDate)
        if age < 900 { return 1.0 }
        if age < 3600 { return 0.84 }
        return 0.68
    }
}

// MARK: - OLED Pixel Shift (<= 12pt, 0 under Reduce Motion / Low Power)

public enum OLEDPixelShift {
    public static let maxShiftPoints: Double = 12.0

    public static let orbit: [DisplayPoint] = [
        DisplayPoint(x: 0, y: -6),
        DisplayPoint(x: 6, y: -8),
        DisplayPoint(x: 10, y: -4),
        DisplayPoint(x: 12, y: 0),
        DisplayPoint(x: 10, y: 5),
        DisplayPoint(x: 5, y: 8),
        DisplayPoint(x: 0, y: 6),
        DisplayPoint(x: -6, y: 4),
        DisplayPoint(x: -10, y: 0),
        DisplayPoint(x: -10, y: -5),
        DisplayPoint(x: -6, y: -9),
        DisplayPoint(x: -2, y: -8),
    ]

    public static func offset(
        isDimStandby: Bool,
        at now: Date,
        motionInput: AccessibilityMotionInput
    ) -> DisplayPoint {
        guard isDimStandby, !MotionPolicy.shouldReduceMotion(input: motionInput) else {
            return DisplayPoint(x: 0, y: 0)
        }
        let minuteBucket = Int(floor(now.timeIntervalSince1970 / 60.0))
        let count = orbit.count
        let index = ((minuteBucket % count) + count) % count
        return orbit[index]
    }
}

// MARK: - Formatting, Snooze Defaults, Icons & Motion Input

public enum BoardFormatters {
    private static let fullDateTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    private static let koreanDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "M월 d일 (E)"
        df.locale = Locale(identifier: "ko_KR")
        return df
    }()

    public static func formatTime(_ date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    public static func formatShortDateTime(_ date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(
            format: "%d/%d %02d:%02d",
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0
        )
    }

    public static func formatFullDateTime(_ date: Date) -> String {
        fullDateTimeFormatter.string(from: date)
    }

    public static func formatKoreanDate(_ date: Date) -> String {
        koreanDateFormatter.string(from: date)
    }

    public static func formatWakeTime(
        _ wakeAt: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDate(wakeAt, inSameDayAs: now) {
            return formatTime(wakeAt, calendar: calendar)
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)),
           calendar.isDate(wakeAt, inSameDayAs: tomorrow) {
            return "내일 \(formatTime(wakeAt, calendar: calendar))"
        }
        return formatShortDateTime(wakeAt, calendar: calendar)
    }

    public static func contextualSnoozeOptions(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [(title: String, duration: TimeInterval)] {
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

    @MainActor
    public static func doorayAppIcon(size: NSSize) -> NSImage {
        let base: NSImage
        if FileManager.default.fileExists(atPath: AppConstants.doorayAppPath) {
            base = NSWorkspace.shared.icon(forFile: AppConstants.doorayAppPath)
        } else {
            base = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "Dooray") ?? NSImage()
        }
        let copy = (base.copy() as? NSImage) ?? base
        copy.size = size
        return copy
    }
}

public enum SystemAccessibilityMotionReader {
    @MainActor
    public static func current() -> AccessibilityMotionInput {
        let workspace = NSWorkspace.shared
        return AccessibilityMotionInput(
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency
        )
    }
}
