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
        case .hero: return 6
        case .large: return 4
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

    static let editedLabel: NSColor = NSColor.systemYellow.blended(withFraction: 0.35, of: .white) ?? .white
    static let deletedLabel: NSColor = NSColor.systemRed.blended(withFraction: 0.45, of: .white) ?? .white

    public static let oledBlack: NSColor = NSColor(calibratedWhite: 0.0, alpha: 1.0)

    public static func backdrop(opacity: BackdropOpacityOption, reduceTransparency: Bool) -> NSColor {
        let alpha: CGFloat = reduceTransparency ? 1.0 : CGFloat(opacity.alpha)
        return NSColor(calibratedWhite: 0.06, alpha: alpha)
    }

    public static func doorayAccent(from hexOrName: String?) -> NSColor {
        let rgb: DoorayBoardCore.RGBColor = DoorayColorParser.parse(hexOrName)
        return NSColor.fromDoorayRGB(rgb)
    }
}

// MARK: - Mention Matching & Attributed Text Builder

public typealias DefaultMentionRangeMatcher = MentionHighlighter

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

/// How much room a surface has for a message that was edited or deleted.
enum RevisedBodyLayout {
    /// The latest text comes first, because the end of the line may be cut off.
    case singleLine
    /// The original takes one line, so that a long one cannot push the latest text out of sight.
    case limited
    case full
}

extension MentionAttributedTextBuilder {
    /// The message as it was delivered, plus where it was forwarded from and what the sender changed since.
    /// `body` is what the surface shows of the delivered text; it is empty when a preview stands in for it.
    @MainActor
    func messageBody(
        _ message: DoorayNotification, body: String, layout: RevisedBodyLayout,
        baseFont: NSFont, baseColor: NSColor, highContrast: Bool
    ) -> NSAttributedString {
        let content = revisedBody(message, body: body, layout: layout, baseFont: baseFont, baseColor: baseColor, highContrast: highContrast)
        guard let origin = message.forwardedFrom, let label = message.forwardedLabel else { return content }
        let heading: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold),
            .foregroundColor: BoardColors.textWhite(alpha: highContrast ? 0.92 : 0.70),
        ]
        if layout == .singleLine, content.length > 0 {
            // A long room name must not push the message out of the line.
            let result = NSMutableAttributedString(string: "FW: ", attributes: heading)
            result.append(content)
            result.append(NSAttributedString(string: "  (\(origin))", attributes: heading))
            return result
        }
        let result = NSMutableAttributedString(string: label, attributes: heading)
        guard content.length > 0 else { return result }
        // With limited lines the original of an edit shares the one line that is cut off.
        let separator = layout == .limited && message.supersededBody != nil ? "  " : "\n"
        result.append(NSAttributedString(string: separator, attributes: heading))
        result.append(content)
        return result
    }

    @MainActor
    private func revisedBody(
        _ message: DoorayNotification, body: String, layout: RevisedBodyLayout,
        baseFont: NSFont, baseColor: NSColor, highContrast: Bool
    ) -> NSAttributedString {
        guard let revision = message.revision else {
            return attributedString(text: body, baseFont: baseFont, baseColor: baseColor)
        }
        let retired: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: BoardColors.textWhite(alpha: highContrast ? 0.88 : 0.62),
        ]
        func struck(_ text: String) -> NSAttributedString {
            NSAttributedString(string: text, attributes: retired.merging(
                [.strikethroughStyle: NSUnderlineStyle.single.rawValue], uniquingKeysWith: { $1 }
            ))
        }

        let result = NSMutableAttributedString(string: revision.label, attributes: [
            .font: NSFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold),
            .foregroundColor: revision.isDeleted ? BoardColors.deletedLabel : BoardColors.editedLabel,
        ])
        if !body.isEmpty {
            result.append(NSAttributedString(string: "  ", attributes: retired))
            result.append(revision.isDeleted ? struck(message.currentBody)
                : attributedString(text: message.currentBody, baseFont: baseFont, baseColor: baseColor))
        }
        guard !body.isEmpty, let before = message.supersededBody else { return result }

        let original = NSMutableAttributedString(string: "수정 전  ", attributes: retired)
        switch layout {
        case .singleLine:
            original.append(struck(before))
            result.append(NSAttributedString(string: "  (", attributes: retired))
            result.append(original)
            result.append(NSAttributedString(string: ")", attributes: retired))
            return result
        case .limited:
            original.append(struck(before.split(whereSeparator: \.isNewline).joined(separator: " ")))
        case .full:
            original.append(struck(before))
        }
        original.append(NSAttributedString(string: "\n", attributes: retired))
        original.append(result)
        return original
    }

    /// Keeps a forwarding heading or the original of an edit on one line once everything before it is in place.
    @MainActor
    static func truncatingFirstLine(in text: NSMutableAttributedString, of message: DoorayNotification) {
        guard message.supersededBody != nil || message.forwardedFrom != nil else { return }
        let lineBreak = (text.string as NSString).range(of: "\n")
        guard lineBreak.location != NSNotFound else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: NSMaxRange(lineBreak)))
    }
}

// MARK: - Relative Time & Visual Decay

public enum BoardTimeAndDecay {
    public static func formatRelativeTime(
        from date: Date,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent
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
        calendar: Calendar = .autoupdatingCurrent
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
    private final class FormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String: DateFormatter] = [:]

        func format(
            date: Date,
            format: String,
            localeIdentifier: String?,
            calendar: Calendar
        ) -> String {
            let key = "\(format)|\(calendar.timeZone.identifier)|\(localeIdentifier ?? "")|\(calendar.identifier)"
            return lock.withLock {
                let df: DateFormatter
                if let existing = storage[key] {
                    df = existing
                } else {
                    if storage.count >= 16 {
                        storage.removeAll()
                    }
                    let created = DateFormatter()
                    created.dateFormat = format
                    if let localeIdentifier {
                        created.locale = Locale(identifier: localeIdentifier)
                    }
                    created.calendar = calendar
                    created.timeZone = calendar.timeZone
                    storage[key] = created
                    df = created
                }
                return df.string(from: date)
            }
        }
    }

    private static let formatterCache = FormatterCache()
    @MainActor private static var cachedBaseDoorayIcon: NSImage?
    @MainActor private static var cachedDoorayAppExists: Bool?
    @MainActor private static var cachedSizedDoorayIcons: [String: NSImage] = [:]

    public static func formatTime(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    public static func formatShortDateTime(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(
            format: "%d/%d %02d:%02d",
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0
        )
    }

    public static func formatFullDateTime(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        formatterCache.format(date: date, format: "yyyy-MM-dd HH:mm:ss", localeIdentifier: nil, calendar: calendar)
    }

    public static func formatKoreanDate(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        formatterCache.format(date: date, format: "M월 d일 (E)", localeIdentifier: "ko_KR", calendar: calendar)
    }

    public static func formatWakeTime(
        _ wakeAt: Date,
        relativeTo now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        ContextualSnoozeHelper.formatWakeTime(wakeAt, relativeTo: now, calendar: calendar)
    }

    public static func contextualSnoozeOptions(
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> [(title: String, wakeAt: Date)] {
        ContextualSnoozeHelper.options(now: now, calendar: calendar)
    }

    @MainActor
    public static func doorayAppIcon(size: NSSize) -> NSImage {
        let sizeKey = "\(Int(round(size.width)))x\(Int(round(size.height)))"
        if let cachedSized = cachedSizedDoorayIcons[sizeKey] {
            return cachedSized
        }
        let base: NSImage
        let exists: Bool = {
            if let cached = cachedDoorayAppExists {
                return cached
            }
            let found = FileManager.default.fileExists(atPath: AppConstants.doorayAppPath)
            cachedDoorayAppExists = found
            return found
        }()
        if let cached = cachedBaseDoorayIcon {
            base = cached
        } else if exists {
            base = NSWorkspace.shared.icon(forFile: AppConstants.doorayAppPath)
            cachedBaseDoorayIcon = base
        } else {
            base = NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "Dooray") ?? NSImage()
            cachedBaseDoorayIcon = base
        }
        let copy = (base.copy() as? NSImage) ?? base
        copy.size = size
        if cachedSizedDoorayIcons.count >= 16 {
            cachedSizedDoorayIcons.removeAll()
        }
        cachedSizedDoorayIcons[sizeKey] = copy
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
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            differentiateWithoutColor: workspace.accessibilityDisplayShouldDifferentiateWithoutColor
        )
    }
}
