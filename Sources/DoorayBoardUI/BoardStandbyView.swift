import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class BoardStandbyView: NSView {
    private let iconView = NSImageView()
    private let clockLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let stack = NSStackView()
    private var fdaButton: PillActionButton?
    private var resumeButton: PillActionButton?
    private var wakeAllButton: PillActionButton?
    private var resetFilterButton: PillActionButton?
    private weak var actionButton: PillActionButton?

    private var centerXConstraint: NSLayoutConstraint!
    private var centerYConstraint: NSLayoutConstraint!

    private var currentWatcherStatus: WatcherStatus = .initializing
    private var currentSnoozedCards: [SnoozedCard] = []
    private var currentSettings: SettingsSnapshot = SettingsSnapshot()

    public var onOpenFullDiskAccess: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var onWakeAllSnoozed: (() -> Void)?
    public var onResetFilterToAll: (() -> Void)?

    public var subtitleMaximumNumberOfLinesForTesting: Int { subtitleLabel.maximumNumberOfLines }
    public var clockFontSizeForTesting: CGFloat { clockLabel.font?.pointSize ?? 0 }

    public var currentPixelShiftOffset: NSPoint {
        NSPoint(x: centerXConstraint.constant, y: centerYConstraint.constant)
    }

    public init(
        watcherStatus: WatcherStatus,
        snoozedCards: [SnoozedCard],
        settings: SettingsSnapshot,
        dailySummary: String?,
        isDimStandby: Bool,
        pixelShiftOffset: DisplayPoint,
        motionInput: AccessibilityMotionInput,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        onOpenFullDiskAccess: (() -> Void)? = nil,
        onTogglePause: (() -> Void)? = nil,
        onWakeAllSnoozed: (() -> Void)? = nil,
        onResetFilterToAll: (() -> Void)? = nil
    ) {
        self.onOpenFullDiskAccess = onOpenFullDiskAccess
        self.onTogglePause = onTogglePause
        self.onWakeAllSnoozed = onWakeAllSnoozed
        self.onResetFilterToAll = onResetFilterToAll
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        buildUI(
            watcherStatus: watcherStatus,
            snoozedCards: snoozedCards,
            settings: settings,
            dailySummary: dailySummary,
            isDimStandby: isDimStandby,
            pixelShiftOffset: pixelShiftOffset,
            motionInput: motionInput,
            now: now,
            calendar: calendar
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildUI(
        watcherStatus: WatcherStatus,
        snoozedCards: [SnoozedCard],
        settings: SettingsSnapshot,
        dailySummary: String?,
        isDimStandby: Bool,
        pixelShiftOffset: DisplayPoint,
        motionInput: AccessibilityMotionInput,
        now: Date,
        calendar: Calendar
    ) {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = BoardFormatters.doorayAppIcon(size: NSSize(width: 52, height: 52))
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 12
        iconView.layer?.masksToBounds = true
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 52),
            iconView.heightAnchor.constraint(equalToConstant: 52),
        ])

        clockLabel.stringValue = BoardFormatters.formatTime(now, calendar: calendar)
        clockLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 56, weight: .light)

        dateLabel.stringValue = BoardFormatters.formatKoreanDate(now, calendar: calendar)
        dateLabel.font = NSFont.systemFont(ofSize: 18, weight: .regular)

        subtitleLabel.usesSingleLineMode = false
        subtitleLabel.lineBreakMode = .byWordWrapping
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.alignment = .center
        subtitleLabel.preferredMaxLayoutWidth = 480
        subtitleLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        summaryLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        summaryLabel.textColor = BoardColors.textWhite(alpha: 0.55)

        let fda = PillActionButton(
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
        let resume = PillActionButton(
            title: "알림 재개",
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
        let wakeAll = PillActionButton(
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
        let resetFilter = PillActionButton(
            title: "필터 초기화",
            leadingSymbol: "line.3.horizontal.decrease.circle",
            fontSize: 13,
            iconSize: 12,
            height: 32,
            horizontalPadding: 14,
            cornerRadius: 10,
            baseAlpha: 0.20,
            hoverAlpha: 0.32,
            borderAlpha: 0.38,
            toolTip: "전체 알림 보기로 전환",
            onTap: { [weak self] in
                self?.onResetFilterToAll?()
            }
        )
        self.fdaButton = fda
        self.resumeButton = resume
        self.wakeAllButton = wakeAll
        self.resetFilterButton = resetFilter

        for view in [iconView, clockLabel, dateLabel, subtitleLabel, summaryLabel] {
            stack.addArrangedSubview(view)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.detachesHiddenViews = true
        stack.spacing = 8
        stack.setCustomSpacing(12, after: iconView)
        stack.setCustomSpacing(16, after: dateLabel)
        stack.setCustomSpacing(14, after: summaryLabel)

        addSubview(stack)
        centerXConstraint = stack.centerXAnchor.constraint(equalTo: centerXAnchor, constant: 0)
        centerYConstraint = stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -6)
        NSLayoutConstraint.activate([centerXConstraint, centerYConstraint])

        configure(
            watcherStatus: watcherStatus,
            snoozedCards: snoozedCards,
            settings: settings,
            dailySummary: dailySummary,
            isDimStandby: isDimStandby,
            pixelShiftOffset: pixelShiftOffset,
            motionInput: motionInput,
            now: now,
            calendar: calendar
        )
    }

    public func configure(
        watcherStatus: WatcherStatus,
        snoozedCards: [SnoozedCard],
        settings: SettingsSnapshot,
        dailySummary: String?,
        isDimStandby: Bool,
        pixelShiftOffset: DisplayPoint,
        motionInput: AccessibilityMotionInput,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) {
        self.currentWatcherStatus = watcherStatus
        self.currentSnoozedCards = snoozedCards
        self.currentSettings = settings

        clockLabel.stringValue = BoardFormatters.formatTime(now, calendar: calendar)
        dateLabel.stringValue = BoardFormatters.formatKoreanDate(now, calendar: calendar)
        let mult = CGFloat(settings.fontScale.multiplier)
        clockLabel.font = NSFont.monospacedDigitSystemFont(ofSize: round(56 * mult), weight: .light)
        dateLabel.font = NSFont.systemFont(ofSize: round(18 * mult), weight: .regular)
        subtitleLabel.font = NSFont.systemFont(ofSize: round(15 * mult), weight: .medium)
        summaryLabel.font = NSFont.systemFont(ofSize: round(12.5 * mult), weight: .regular)

        let isPaused = settings.isEffectivelyPaused(at: now, calendar: calendar)
        let (statusMsg, statusColor) = Self.resolvedStatusTextAndColor(
            watcherStatus: watcherStatus,
            snoozedCards: snoozedCards,
            settings: settings,
            now: now,
            calendar: calendar
        )
        subtitleLabel.stringValue = statusMsg
        subtitleLabel.textColor = statusColor

        summaryLabel.stringValue = dailySummary ?? ""
        summaryLabel.isHidden = (dailySummary ?? "").isEmpty

        let activeCTA: PillActionButton?
        if watcherStatus.isPermissionDenied {
            activeCTA = fdaButton
        } else if isPaused {
            let autoQuiet = settings.isQuietHoursActive(at: now, calendar: calendar)
                || settings.isFocusSyncPauseActive(at: now)
            resumeButton?.setTitle(autoQuiet ? "1시간 알림 재개" : "알림 재개")
            activeCTA = resumeButton
        } else if settings.filterMode != .priorityAll {
            activeCTA = resetFilterButton
        } else if !snoozedCards.isEmpty {
            activeCTA = wakeAllButton
        } else {
            activeCTA = nil
        }
        for candidate in [fdaButton, resumeButton, wakeAllButton, resetFilterButton].compactMap({ $0 }) {
            if candidate === activeCTA {
                if candidate.superview !== stack {
                    stack.addArrangedSubview(candidate)
                }
                candidate.isHidden = false
            } else if candidate.superview === stack {
                stack.removeArrangedSubview(candidate)
                candidate.removeFromSuperview()
            }
        }
        actionButton = activeCTA

        applyDimAndShift(isDimStandby: isDimStandby, pixelShiftOffset: pixelShiftOffset, motionInput: motionInput)
    }

    private static func resolvedStatusTextAndColor(
        watcherStatus: WatcherStatus,
        snoozedCards: [SnoozedCard],
        settings: SettingsSnapshot,
        now: Date,
        calendar: Calendar
    ) -> (String, NSColor) {
        let isPaused = settings.isEffectivelyPaused(at: now, calendar: calendar)
        if watcherStatus.isPermissionDenied {
            return ("전체 디스크 접근 권한을 허용해 주세요", .systemYellow)
        } else if case .error(let msg) = watcherStatus {
            return ("알림 감시 오류: \(msg)", .systemRed)
        } else if isPaused {
            let statusMsg: String
            switch settings.pauseState(at: now, calendar: calendar) {
            case .manualPaused:
                statusMsg = "알림이 일시정지되었습니다"
            case .pausedUntil(let until):
                statusMsg = "\(BoardFormatters.formatTime(until, calendar: calendar))까지 알림이 일시정지되었습니다"
            case .focusSyncPaused:
                statusMsg = "macOS 집중 모드가 활성화되어 알림이 일시정지되었습니다"
            case .quietHoursPaused:
                statusMsg = "방해 금지 시간 중입니다 (\(settings.quietHoursOption.displayTitle))"
            case .active:
                statusMsg = "알림이 일시정지되었습니다"
            }
            return (statusMsg, .systemYellow)
        } else if watcherStatus == .appNotFound {
            return ("두레이 앱 알림 기록 대기 중", BoardColors.textWhite(alpha: 0.58))
        } else if !snoozedCards.isEmpty, let earliest = snoozedCards.map(\.wakeAt).min() {
            let wakeText = BoardFormatters.formatWakeTime(earliest, relativeTo: now, calendar: calendar)
            let mins = max(1, Int(ceil(earliest.timeIntervalSince(now) / 60.0)))
            let statusMsg = mins <= 180
                ? "임시 보류 중인 알림 \(snoozedCards.count)건 (약 \(mins)분 뒤 · \(wakeText) 복귀)"
                : "임시 보류 중인 알림 \(snoozedCards.count)건 (\(wakeText) 복귀)"
            return (statusMsg, NSColor.systemIndigo.blended(withFraction: 0.45, of: .white) ?? BoardColors.textPrimary)
        } else if settings.filterMode == .humanOnly {
            return ("사람 대화 알림 대기 중 (BOT 제외)", BoardColors.textWhite(alpha: 0.58))
        } else if settings.filterMode == .dmAndMentionOnly {
            return ("1:1 DM · @멘션 알림 대기 중", BoardColors.textWhite(alpha: 0.58))
        } else {
            return ("새로운 두레이 알림 대기 중", BoardColors.textWhite(alpha: 0.55))
        }
    }

    public func updateClock(
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        dailySummary: String?,
        isDimStandby: Bool,
        pixelShiftOffset: DisplayPoint,
        motionInput: AccessibilityMotionInput
    ) {
        clockLabel.stringValue = BoardFormatters.formatTime(now, calendar: calendar)
        dateLabel.stringValue = BoardFormatters.formatKoreanDate(now, calendar: calendar)
        let mult = CGFloat(currentSettings.fontScale.multiplier)
        clockLabel.font = NSFont.monospacedDigitSystemFont(ofSize: round(56 * mult), weight: .light)
        dateLabel.font = NSFont.systemFont(ofSize: round(18 * mult), weight: .regular)
        subtitleLabel.font = NSFont.systemFont(ofSize: round(15 * mult), weight: .medium)
        summaryLabel.font = NSFont.systemFont(ofSize: round(12.5 * mult), weight: .regular)
        let (statusMsg, statusColor) = Self.resolvedStatusTextAndColor(
            watcherStatus: currentWatcherStatus,
            snoozedCards: currentSnoozedCards,
            settings: currentSettings,
            now: now,
            calendar: calendar
        )
        subtitleLabel.stringValue = statusMsg
        subtitleLabel.textColor = statusColor
        if let dailySummary, !dailySummary.isEmpty {
            summaryLabel.stringValue = dailySummary
            summaryLabel.isHidden = false
        } else {
            summaryLabel.stringValue = ""
            summaryLabel.isHidden = true
        }
        applyDimAndShift(isDimStandby: isDimStandby, pixelShiftOffset: pixelShiftOffset, motionInput: motionInput)
    }

    public func applyDimAndShift(
        isDimStandby: Bool,
        pixelShiftOffset: DisplayPoint,
        motionInput: AccessibilityMotionInput
    ) {
        if isDimStandby {
            if motionInput.increaseContrast {
                iconView.alphaValue = 0.72
                clockLabel.textColor = BoardColors.textWhite(alpha: 0.76)
                dateLabel.textColor = BoardColors.textWhite(alpha: 0.72)
                subtitleLabel.alphaValue = 0.78
                summaryLabel.textColor = BoardColors.textWhite(alpha: 0.72)
                actionButton?.alphaValue = 0.78
            } else {
                iconView.alphaValue = 0.45
                clockLabel.textColor = BoardColors.textWhite(alpha: 0.42)
                dateLabel.textColor = BoardColors.textWhite(alpha: 0.30)
                subtitleLabel.alphaValue = 0.48
                summaryLabel.textColor = BoardColors.textWhite(alpha: 0.36)
                actionButton?.alphaValue = 0.52
            }
        } else {
            iconView.alphaValue = 1.0
            clockLabel.textColor = BoardColors.textPrimary
            dateLabel.textColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.88 : 0.65)
            subtitleLabel.alphaValue = 1.0
            summaryLabel.textColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.88 : 0.55)
            actionButton?.alphaValue = 1.0
        }

        if isDimStandby && !MotionPolicy.shouldReduceMotion(input: motionInput) {
            let clampedX = max(-OLEDPixelShift.maxShiftPoints, min(OLEDPixelShift.maxShiftPoints, pixelShiftOffset.x))
            let clampedY = max(-OLEDPixelShift.maxShiftPoints, min(OLEDPixelShift.maxShiftPoints, pixelShiftOffset.y))
            centerXConstraint.constant = CGFloat(clampedX)
            centerYConstraint.constant = CGFloat(clampedY)
        } else {
            centerXConstraint.constant = 0
            centerYConstraint.constant = -6
        }
    }
}
