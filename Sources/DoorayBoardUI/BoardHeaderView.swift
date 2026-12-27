import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class BoardHeaderView: HoverTrackingHeaderView {
    public static let preferredHeight: CGFloat = 88

    private let divider = NSView()
    private var headerLeftStack: NSStackView!
    private var headerRightContainer: NSView!
    private var headerRightStack: NSStackView!
    private var statusStack: NSStackView!

    private let statusPill = NSView()
    private let statusPillLabel = NSTextField(labelWithString: "")
    private let watcherErrorPill = ClickablePillView()
    private let watcherErrorPillLabel = NSTextField(labelWithString: "")
    private let pausedPill = ClickablePillView()
    private let pausedPillLabel = NSTextField(labelWithString: "")
    private let snoozedPill = ClickablePillView()
    private let snoozedPillLabel = NSTextField(labelWithString: "")
    private let priorityPill = ClickablePillView()
    private let priorityPillLabel = NSTextField(labelWithString: "")
    private let filterPill = ClickablePillView()
    private let filterPillLabel = NSTextField(labelWithString: "")
    private let privacyPill = ClickablePillView()
    private let privacyPillLabel = NSTextField(labelWithString: "")
    private let headerClockLabel = NSTextField(labelWithString: "")

    private var pauseButton: PillActionButton!
    private var privacyButton: PillActionButton!
    private var filterCycleButton: PillActionButton!
    private var hideBoardButton: PillActionButton!
    private var displayButton: PillActionButton!
    private var displayButtonMaxWidthConstraint: NSLayoutConstraint?
    private var settingsButton: PillActionButton!
    private var undoButton: PillActionButton!
    private var clearAllButton: PillActionButton!
    private var clearIncludesPinned = false {
        didSet {
            if clearIncludesPinned != oldValue { clearAllButton.cancelPress() }
        }
    }

    private var currentSnoozedSummaries: [SnoozedCard] = []
    private var currentWakeTimeNow: Date = Date()
    private var currentCalendar: Calendar = .autoupdatingCurrent
    private var currentPrivacyModeEnabled = false
    private weak var openUnmaskedSnoozedMenu: NSMenu?
    private var isPausedCurrently = false
    private var pauseHelp = "알림 일시정지"
    private var lastReduceTransparency: Bool?
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput

    public var headerLeftFrame: NSRect { headerLeftStack.frame }
    public var headerRightFrame: NSRect { headerRightContainer?.frame ?? headerRightStack.frame }
    public var isPausedPillVisible: Bool { !pausedPill.isHidden }
    public var isHeaderClockHiddenForTesting: Bool { headerClockLabel.isHidden }
    public var statusTextForTesting: String { statusPillLabel.stringValue }
    public var pauseButtonForTesting: PillActionButton { pauseButton }
    public var filterCycleButtonHasActiveTintForTesting: Bool { filterCycleButton.hasAccentTintForTesting }
    public var filterCycleButtonForTesting: PillActionButton { filterCycleButton }
    public var hideBoardButtonForTesting: PillActionButton { hideBoardButton }
    public var privacyButtonForTesting: PillActionButton { privacyButton }
    public var privacyPillForTesting: ClickablePillView { privacyPill }
    public var isPrivacyPillVisibleForTesting: Bool { !privacyPill.isHidden }
    public var settingsButtonTitleForTesting: String { settingsButton.title }
    public var undoToolTipForTesting: String? { undoButton.toolTip }
    public var rightContainerTypeNameForTesting: String { String(describing: type(of: headerRightContainer!)) }

    func cancelUndoPress() {
        undoButton.cancelPress()
    }

    public var onHideBoard: (() -> Void)?
    public var onDisplayButtonTapped: ((NSView) -> Void)?
    public var onOpenSettingsMenu: ((NSView) -> Void)?
    public var onOpenFullDiskAccess: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var onPauseDuration: ((Int) -> Void)?
    public var onTogglePrivacyMode: (() -> Void)?
    public var onResetFilterToAll: (() -> Void)?
    public var onCycleFilterMode: (() -> Void)?
    public var onUndoDismissed: (() -> Void)?
    public var onClearAll: ((Bool) -> Void)?
    public var onJumpToHighPriority: (() -> Void)?
    public var onWakeSnoozedCard: ((UUID) -> Void)?
    public var onWakeAllSnoozed: (() -> Void)?

    public init(
        boardWidth: CGFloat,
        targetDisplayTitle: String,
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil
    ) {
        self.motionInputProvider = motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setupViews(boardWidth: boardWidth, targetDisplayTitle: targetDisplayTitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews(boardWidth: CGFloat, targetDisplayTitle: String) {
        wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.setAccessibilityElement(false)
        addSubview(divider)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = BoardFormatters.doorayAppIcon(size: NSSize(width: 28, height: 28))
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 6
        iconView.layer?.masksToBounds = true
        iconView.setAccessibilityElement(false)

        let titleLabel = NSTextField(labelWithString: "Dooray 알림")
        titleLabel.font = NSFont.systemFont(ofSize: 20, weight: .bold)
        titleLabel.textColor = BoardColors.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1

        configureHeaderPill(statusPill, label: statusPillLabel, horizontalInset: 0)
        statusPillLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        configureHeaderPill(watcherErrorPill, label: watcherErrorPillLabel)
        configureHeaderPill(pausedPill, label: pausedPillLabel)
        configureHeaderPill(snoozedPill, label: snoozedPillLabel)
        configureHeaderPill(priorityPill, label: priorityPillLabel)
        configureHeaderPill(filterPill, label: filterPillLabel)
        configureHeaderPill(privacyPill, label: privacyPillLabel)

        statusPillLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        filterPillLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 680), for: .horizontal)
        privacyPillLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 690), for: .horizontal)
        pausedPillLabel.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(rawValue: 700), for: .horizontal)
        priorityPillLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        snoozedPillLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        watcherErrorPillLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let headerLeft = NSStackView(views: [iconView, titleLabel])
        headerLeft.translatesAutoresizingMaskIntoConstraints = false
        headerLeft.orientation = .horizontal
        headerLeft.alignment = .centerY
        headerLeft.spacing = 10
        headerLeft.setHuggingPriority(.required, for: .horizontal)
        headerLeftStack = headerLeft

        let statusStack = NSStackView(views: [
            statusPill,
            watcherErrorPill,
            priorityPill,
            pausedPill,
            snoozedPill,
            filterPill,
            privacyPill,
        ])
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusStack.orientation = .horizontal
        statusStack.alignment = .centerY
        statusStack.spacing = boardWidth < 940 ? 6 : 8
        statusStack.detachesHiddenViews = true
        statusStack.setHuggingPriority(.required, for: .horizontal)
        self.statusStack = statusStack

        headerClockLabel.translatesAutoresizingMaskIntoConstraints = false
        headerClockLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        headerClockLabel.setContentHuggingPriority(.required, for: .horizontal)
        headerClockLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        pauseButton = PillActionButton(
            leadingSymbol: "pause.fill",
            fontSize: 12,
            iconSize: 11,
            height: 30,
            horizontalPadding: 9,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
            onTap: { [weak self] in
                guard let self else { return }
                if self.isPausedCurrently {
                    self.onTogglePause?()
                } else if self.onPauseDuration != nil {
                    let menu = self.buildPauseMenu()
                    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self.pauseButton)
                    self.pauseButton.syncHoverFromCursor()
                    self.syncHoverFromCursor()
                } else {
                    self.onTogglePause?()
                }
            }
        )

        privacyButton = PillActionButton(
            leadingSymbol: "lock.open",
            fontSize: 12,
            iconSize: 12,
            height: 30,
            horizontalPadding: 9,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
            toolTip: "프라이버시 모드 켜기 (메시지 내용 가리기)",
            onTap: { [weak self] in
                self?.onTogglePrivacyMode?()
            }
        )

        filterCycleButton = PillActionButton(
            leadingSymbol: "line.3.horizontal.decrease.circle",
            fontSize: 12,
            iconSize: 12,
            height: 30,
            horizontalPadding: 9,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
            toolTip: "필터 모드 순환 (전체 → 사람 대화만 → DM·멘션)",
            onTap: { [weak self] in
                self?.onCycleFilterMode?()
            }
        )

        hideBoardButton = PillActionButton(
            leadingSymbol: "eye.slash",
            fontSize: 12,
            iconSize: 12,
            height: 30,
            horizontalPadding: 9,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
            onTap: { [weak self] in
                self?.onHideBoard?()
            }
        )
        updateShortcutHints(enabled: false)

        displayButton = PillActionButton(
            title: targetDisplayTitle,
            leadingSymbol: "display",
            trailingSymbol: "chevron.down",
            fontSize: 12,
            iconSize: 12,
            height: 30,
            horizontalPadding: 11,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
            toolTip: "알림 보드를 표시할 모니터 변경",
            onTap: { [weak self] in
                guard let self else { return }
                self.onDisplayButtonTapped?(self.displayButton)
            }
        )

        settingsButton = PillActionButton(
            title: "설정",
            leadingSymbol: "gearshape.fill",
            fontSize: 12,
            iconSize: 12,
            height: 30,
            horizontalPadding: 11,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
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
            height: 30,
            horizontalPadding: 11,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
            toolTip: "보드에 표시 중인 알림 모두 지우기",
            onTap: { [weak self] in
                guard let self else { return }
                self.onClearAll?(self.clearIncludesPinned)
            }
        )

        undoButton = PillActionButton(
            leadingSymbol: "arrow.uturn.backward",
            fontSize: 12,
            iconSize: 12,
            height: 30,
            horizontalPadding: 9,
            cornerRadius: 15,
            baseAlpha: 0.12,
            hoverAlpha: 0.28,
            borderAlpha: 0.18,
            toolTip: "방금 닫은 카드 되돌리기",
            onTap: { [weak self] in
                self?.onUndoDismissed?()
            }
        )
        undoButton.isHidden = true

        let maxDispW = displayButton.widthAnchor.constraint(lessThanOrEqualToConstant: boardWidth < 1180 ? 140 : 210)
        self.displayButtonMaxWidthConstraint = maxDispW
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),
            maxDispW,
        ])

        let headerRight = NSStackView(views: [
            pauseButton,
            filterCycleButton,
            privacyButton,
            displayButton,
            hideBoardButton,
            settingsButton,
            undoButton,
            clearAllButton,
        ])
        let spacing: CGFloat = boardWidth < 940 ? 6 : 8
        headerRight.translatesAutoresizingMaskIntoConstraints = false
        headerRight.orientation = .horizontal
        headerRight.alignment = .centerY
        headerRight.spacing = spacing
        headerRight.setCustomSpacing(14, after: privacyButton)
        headerRight.setCustomSpacing(14, after: settingsButton)
        headerRight.detachesHiddenViews = true
        headerRight.setHuggingPriority(.required, for: .horizontal)
        self.headerRightStack = headerRight

        addSubview(headerLeft)
        addSubview(statusStack)
        addSubview(headerClockLabel)
        let motion = motionInputProvider()
        installHeaderRightContainer(reduceTransparency: motion.reduceTransparency, spacing: spacing)
        updateAppearance(motion)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.preferredHeight),

            headerLeft.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            headerLeft.topAnchor.constraint(equalTo: topAnchor, constant: 14),

            statusStack.leadingAnchor.constraint(equalTo: headerLeft.leadingAnchor),
            statusStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            statusStack.trailingAnchor.constraint(lessThanOrEqualTo: headerClockLabel.leadingAnchor, constant: -12),
            headerClockLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            headerClockLabel.centerYAnchor.constraint(equalTo: statusStack.centerYAnchor),

            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    private func installHeaderRightContainer(reduceTransparency: Bool, spacing: CGFloat) {
        headerRightStack.removeFromSuperview()
        headerRightContainer?.removeFromSuperview()
        let rightGroup = GlassSurfaceFactory.makeContainer(
            frame: .zero,
            spacing: spacing,
            reduceTransparency: reduceTransparency
        )
        rightGroup.container.translatesAutoresizingMaskIntoConstraints = false
        self.headerRightContainer = rightGroup.container
        self.lastReduceTransparency = reduceTransparency
        headerRightStack.autoresizingMask = []
        rightGroup.contentHost.addSubview(headerRightStack)
        addSubview(rightGroup.container)
        NSLayoutConstraint.activate([
            headerRightStack.leadingAnchor.constraint(equalTo: rightGroup.contentHost.leadingAnchor),
            headerRightStack.trailingAnchor.constraint(equalTo: rightGroup.contentHost.trailingAnchor),
            headerRightStack.topAnchor.constraint(equalTo: rightGroup.contentHost.topAnchor),
            headerRightStack.bottomAnchor.constraint(equalTo: rightGroup.contentHost.bottomAnchor),

            rightGroup.container.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            rightGroup.container.centerYAnchor.constraint(equalTo: headerLeftStack.centerYAnchor),
            headerLeftStack.trailingAnchor.constraint(lessThanOrEqualTo: rightGroup.container.leadingAnchor, constant: -12),
        ])
    }

    private func updateAppearance(_ motion: AccessibilityMotionInput) {
        let background = NSColor(white: 0.09, alpha: motion.reduceTransparency ? 1.0 : 0.86).cgColor
        let separator = BoardColors.textWhite(alpha: motion.increaseContrast ? 0.36 : 0.14).cgColor
        if layer?.backgroundColor != background {
            layer?.backgroundColor = background
        }
        if divider.layer?.backgroundColor != separator {
            divider.layer?.backgroundColor = separator
            headerClockLabel.textColor = BoardColors.textWhite(alpha: motion.increaseContrast ? 0.94 : 0.75)
        }
    }

    private func configureHeaderPill(_ container: NSView, label: NSTextField, horizontalInset: CGFloat = 9) {
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: horizontalInset),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -horizontalInset),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
        ])
    }

    func updateShortcutHints(enabled: Bool) {
        pauseButton.toolTip = enabled ? "\(pauseHelp) (⌃⌥⌘P)" : pauseHelp
        let hideShortcut = enabled ? "⌃⌥⌘B · " : ""
        hideBoardButton.toolTip = "보드 일시 숨기기 (\(hideShortcut)메뉴 막대에서 다시 보이기)"
    }

    public func update(
        cards: [ChannelCard],
        snoozedCards: [SnoozedCard],
        watcherStatus: WatcherStatus,
        undoTitle: String?,
        recallTitle: String? = nil,
        settings: SettingsSnapshot,
        targetDisplayTitle: String,
        boardWidth: CGFloat,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        undoThread: ThreadIdentity? = nil,
        recallThread: ThreadIdentity? = nil
    ) {
        self.currentSnoozedSummaries = snoozedCards.sorted { $0.wakeAt < $1.wakeAt }
        self.currentWakeTimeNow = now
        self.currentCalendar = calendar
        self.currentPrivacyModeEnabled = settings.masksNotificationContent
        if currentPrivacyModeEnabled, let menu = openUnmaskedSnoozedMenu {
            openUnmaskedSnoozedMenu = nil
            menu.cancelTrackingWithoutAnimation()
        }

        let motion = motionInputProvider()
        let rightSpacing: CGFloat = boardWidth < 940 ? 6 : 8
        if lastReduceTransparency != motion.reduceTransparency {
            installHeaderRightContainer(reduceTransparency: motion.reduceTransparency, spacing: rightSpacing)
        }

        let compactness = HeaderLayoutCompactness.forWidth(Double(boardWidth))
        let isNarrowHeader = (compactness != .full)
        let showsPrimaryActionTitles = boardWidth >= CGFloat(BoardWindowGeometry.minimumWidth)

        statusStack.spacing = rightSpacing
        headerRightStack.spacing = rightSpacing
        displayButtonMaxWidthConstraint?.constant = isNarrowHeader ? 140 : 210

        if compactness == .portrait {
            displayButton.setTitle(nil, toolTip: "알림 보드 모니터: \(targetDisplayTitle)")
        } else {
            displayButton.setTitle(targetDisplayTitle, toolTip: "알림 보드를 표시할 모니터 변경")
        }

        let hiddenCount = settings.hiddenRoomRuleCount
        if isNarrowHeader {
            settingsButton.setTitle(
                showsPrimaryActionTitles ? "설정" : (hiddenCount > 0 ? "\(hiddenCount)" : nil),
                toolTip: "필터 · 숨긴 대화방(\(hiddenCount)) · 표시 방식 설정"
            )
        } else {
            settingsButton.setTitle(
                hiddenCount > 0 ? "설정 · 숨김 \(hiddenCount)" : "설정",
                toolTip: "필터 · 숨긴 대화방 · 표시 방식 설정"
            )
        }

        if let undoTitle, !undoTitle.isEmpty {
            let title = ConversationLabel.title(undoTitle, thread: undoThread, masked: settings.masksNotificationContent)
            undoButton.isHidden = false
            undoButton.toolTip = "'\(title)' 되돌리기"
        } else if let recallTitle, !recallTitle.isEmpty {
            let title = ConversationLabel.title(recallTitle, thread: recallThread, masked: settings.masksNotificationContent)
            undoButton.isHidden = false
            undoButton.toolTip = "사라진 최근 알림 다시 보기: '\(title)' (계속 눌러 이전 알림 불러오기)"
        } else {
            undoButton.isHidden = true
            undoButton.toolTip = nil
        }

        updateAppearance(motion)
        let highContrast = motion.increaseContrast
        privacyButton.setLeadingSymbol(settings.privacyModeEnabled ? "lock.fill" : "lock.open", animated: false)
        privacyButton.setAccentTint(settings.privacyModeEnabled ? .systemIndigo : nil)
        privacyButton.toolTip = settings.privacyModeEnabled
            ? "프라이버시 모드 끄기"
            : "프라이버시 모드 켜기 (메시지 내용 가리기)"
        if settings.privacyModeEnabled {
            privacyPill.isHidden = false
            privacyPill.onTap = { [weak self] in
                self?.onTogglePrivacyMode?()
            }
            privacyPill.toolTip = "프라이버시 모드 켜짐 — 클릭하여 프라이버시 모드 끄기"
            privacyPill.layer?.backgroundColor = NSColor.systemIndigo.withAlphaComponent(highContrast ? 0.54 : 0.38).cgColor
            privacyPillLabel.textColor = BoardColors.textPrimary
            privacyPillLabel.stringValue = "내용 가림"
            privacyPill.accessibilityTitleOverride = "프라이버시 모드 켜짐"
        } else {
            privacyPill.isHidden = true
            privacyPill.onTap = nil
            privacyPill.toolTip = nil
            privacyPill.accessibilityTitleOverride = nil
        }

        if watcherStatus.isPermissionDenied {
            watcherErrorPill.isHidden = false
            watcherErrorPill.onTap = { [weak self] in
                self?.onOpenFullDiskAccess?()
            }
            watcherErrorPill.toolTip = "클릭하여 전체 디스크 접근 권한 설정 열기"
            watcherErrorPill.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(highContrast ? 0.44 : 0.28).cgColor
            watcherErrorPillLabel.textColor = NSColor.systemYellow
            watcherErrorPillLabel.stringValue = "권한 필요"
        } else if case .error = watcherStatus {
            watcherErrorPill.isHidden = false
            watcherErrorPill.onTap = nil
            watcherErrorPill.toolTip = "usernoted DB 감시 오류"
            watcherErrorPill.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(highContrast ? 0.44 : 0.28).cgColor
            watcherErrorPillLabel.textColor = BoardColors.textPrimary
            watcherErrorPillLabel.stringValue = "감시 오류"
        } else {
            watcherErrorPill.isHidden = true
            watcherErrorPill.onTap = nil
            watcherErrorPill.toolTip = nil
        }

        let isPausedNow = settings.isEffectivelyPaused(at: now, calendar: calendar)
        self.isPausedCurrently = isPausedNow
        let isAutomaticPause = settings.isQuietHoursActive(at: now, calendar: calendar)
            || settings.isFocusSyncPauseActive(at: now)
        pauseButton.setLeadingSymbol(isPausedNow ? "play.fill" : "pause.fill", animated: false)
        pauseButton.setAccentTint(isPausedNow ? .systemOrange : nil)
        pauseButton.setTitle(showsPrimaryActionTitles ? (isPausedNow ? "재개" : "일시정지") : nil)
        pauseHelp = isPausedNow
            ? (isAutomaticPause ? "일시정지됨 — 클릭하여 1시간 동안 알림 재개" : "일시정지됨 — 클릭하여 알림 재개")
            : "알림 일시정지"
        updateShortcutHints(enabled: settings.enableGlobalHotKeys)
        let filterHint: String = switch settings.filterMode {
        case .priorityAll: "현재 전체 표시 — 클릭하여 사람 대화만 보기"
        case .humanOnly: "현재 사람 대화만 — 클릭하여 DM·멘션만 보기"
        case .dmAndMentionOnly: "현재 DM·멘션만 — 클릭하여 전체 보기"
        }
        filterCycleButton.setTitle(showsPrimaryActionTitles ? "필터" : nil, toolTip: filterHint)
        filterCycleButton.setLeadingSymbol(
            settings.filterMode == .priorityAll ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
        )
        let activeFilterTint: NSColor? = switch settings.filterMode {
        case .priorityAll: nil
        case .humanOnly: .systemTeal
        case .dmAndMentionOnly: .systemPurple
        }
        filterCycleButton.setAccentTint(activeFilterTint)
        var totalMsgs = 0
        var mentionMsgCount = 0
        var dmMsgCount = 0
        for card in cards {
            totalMsgs += card.totalMessageCount
            let counts = card.highPriorityCounts
            mentionMsgCount += counts.mentions
            dmMsgCount += counts.directMessages
        }

        if !cards.isEmpty {
            statusPill.isHidden = false
            statusPillLabel.textColor = BoardColors.textPrimary
            statusPillLabel.stringValue = totalMsgs > cards.count
                ? "대화방 \(cards.count)개 · \(totalMsgs)건"
                : "대화방 \(cards.count)개"
            clearAllButton.isHidden = false
            let hasPinned = cards.contains { $0.isPinned }
            let hasUnpinned = cards.contains { !$0.isPinned }
            clearIncludesPinned = hasPinned && !hasUnpinned
            if hasPinned && hasUnpinned {
                clearAllButton.setLeadingSymbol("checkmark.circle")
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "고정 제외 지우기",
                    toolTip: "고정된 카드는 유지하고 나머지 알림만 지웁니다"
                )
            } else if hasPinned {
                clearAllButton.setLeadingSymbol("trash")
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "고정 포함 지우기",
                    toolTip: "남아 있는 고정 카드까지 모두 지웁니다"
                )
            } else {
                clearAllButton.setLeadingSymbol("trash")
                clearAllButton.setTitle(
                    isNarrowHeader ? nil : "모두 지우기",
                    toolTip: "보드에 표시 중인 알림 모두 지우기"
                )
            }
        } else {
            statusPill.isHidden = !watcherErrorPill.isHidden || isPausedNow
            statusPillLabel.textColor = BoardColors.textWhite(alpha: highContrast ? 0.94 : 0.76)
            statusPillLabel.stringValue = "알림 대기 중"
            clearAllButton.isHidden = true
        }
        // Hide redundant header clock while standby displays the large clock centerpiece.
        headerClockLabel.isHidden = cards.isEmpty

        if isPausedNow {
            pausedPill.isHidden = false
            pausedPill.onTap = { [weak self] in
                self?.onTogglePause?()
            }
            pausedPill.toolTip = isAutomaticPause ? "클릭하여 1시간 동안 알림 재개" : "클릭하여 알림 재개"
            pausedPill.layer?.backgroundColor = NSColor.systemYellow.withAlphaComponent(highContrast ? 0.42 : 0.26).cgColor
            pausedPillLabel.textColor = NSColor.systemYellow
            let pauseStatus = Self.strippingDecorativePrefix(
                settings.pauseStatusText(at: now, calendar: calendar) ?? "일시정지됨"
            )
            if compactness == .portrait, case .pausedUntil(let until) = settings.pauseState(at: now, calendar: calendar) {
                pausedPillLabel.stringValue = "\(BoardFormatters.formatTime(until, calendar: calendar))까지 정지"
            } else {
                pausedPillLabel.stringValue = pauseStatus
            }
            pausedPill.accessibilityTitleOverride = pauseStatus
        } else {
            pausedPill.isHidden = true
            pausedPill.onTap = nil
            pausedPill.toolTip = nil
            pausedPill.accessibilityTitleOverride = nil
        }

        let highMsgCount = mentionMsgCount + dmMsgCount
        if highMsgCount > 0 {
            let hasMention = mentionMsgCount > 0
            priorityPill.isHidden = false
            priorityPill.onTap = { [weak self] in
                self?.onJumpToHighPriority?()
            }
            priorityPill.toolTip = "첫 번째 중요 알림 카드로 이동"
            let priorityTint = hasMention ? NSColor.systemOrange : NSColor.systemBlue
            priorityPill.layer?.backgroundColor = priorityTint.withAlphaComponent(highContrast ? 0.60 : 0.40).cgColor
            priorityPillLabel.textColor = BoardColors.textPrimary
            if motion.differentiateWithoutColor {
                if mentionMsgCount > 0 && dmMsgCount > 0 {
                    priorityPillLabel.stringValue = "@멘션 \(mentionMsgCount) · DM \(dmMsgCount)"
                } else if mentionMsgCount > 0 {
                    priorityPillLabel.stringValue = "@멘션 \(mentionMsgCount)건"
                } else {
                    priorityPillLabel.stringValue = "DM \(dmMsgCount)건"
                }
            } else {
                priorityPillLabel.stringValue = "중요 \(highMsgCount)건"
            }
            priorityPill.accessibilityTitleOverride = priorityPillLabel.stringValue
        } else {
            priorityPill.isHidden = true
            priorityPill.onTap = nil
            priorityPill.toolTip = nil
            priorityPill.accessibilityTitleOverride = nil
        }

        switch settings.filterMode {
        case .priorityAll:
            filterPill.isHidden = true
            filterPill.onTap = nil
            filterPill.toolTip = nil
            filterPill.accessibilityTitleOverride = nil
        case .humanOnly:
            filterPill.isHidden = false
            filterPill.onTap = { [weak self] in
                self?.onResetFilterToAll?()
            }
            filterPill.toolTip = "클릭하여 전체 알림 보기로 전환"
            filterPill.layer?.backgroundColor = NSColor.systemTeal.withAlphaComponent(highContrast ? 0.54 : 0.38).cgColor
            filterPillLabel.textColor = BoardColors.textPrimary
            filterPillLabel.stringValue = isNarrowHeader ? "사람만" : "사람 대화만"
            filterPill.accessibilityTitleOverride = "필터: 사람 대화만 표시 중"
        case .dmAndMentionOnly:
            filterPill.isHidden = false
            filterPill.onTap = { [weak self] in
                self?.onResetFilterToAll?()
            }
            filterPill.toolTip = "클릭하여 전체 알림 보기로 전환"
            filterPill.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(highContrast ? 0.62 : 0.45).cgColor
            filterPillLabel.textColor = BoardColors.textPrimary
            filterPillLabel.stringValue = isNarrowHeader ? "DM·멘션" : "DM·멘션 집중"
            filterPill.accessibilityTitleOverride = "필터: DM 및 멘션만 표시 중"
        }

        if !currentSnoozedSummaries.isEmpty {
            snoozedPill.isHidden = false
            snoozedPill.onTap = { [weak self] in
                self?.showSnoozedMenu()
            }
            snoozedPill.toolTip = "임시 보류 중인 대화방 확인 및 즉시 다시 보기"
            snoozedPill.layer?.backgroundColor = NSColor.systemIndigo.withAlphaComponent(highContrast ? 0.48 : 0.32).cgColor
            snoozedPillLabel.textColor = BoardColors.textPrimary
            snoozedPillLabel.stringValue = "보류 \(currentSnoozedSummaries.count)건"
            snoozedPill.accessibilityTitleOverride = "임시 보류 중인 대화방 \(currentSnoozedSummaries.count)건"
        } else {
            snoozedPill.isHidden = true
            snoozedPill.onTap = nil
            snoozedPill.toolTip = nil
            snoozedPill.accessibilityTitleOverride = nil
        }

        updateClock(now: now, calendar: calendar)
    }

    public func updateClock(now: Date, calendar: Calendar = .autoupdatingCurrent) {
        self.currentWakeTimeNow = now
        self.currentCalendar = calendar
        headerClockLabel.stringValue = BoardFormatters.formatTime(now, calendar: calendar)
    }

    public func makePauseMenuForTesting() -> NSMenu {
        buildPauseMenu()
    }

    private func buildPauseMenu() -> NSMenu {
        let menu = NSMenu()
        let items: [(String, Int, String)] = [
            ("30분 일시정지", 30, "timer"),
            ("1시간 일시정지", 60, "clock.fill"),
            ("오늘 하루 일시정지", 1440, "moon.fill"),
            ("수동 일시정지", -1, "pause.fill"),
        ]
        for (title, mins, symbol) in items {
            let item = NSMenuItem(
                title: title,
                action: #selector(pauseDurationMenuItemTapped(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = mins
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
                item.image = img
            }
            menu.addItem(item)
        }
        return menu
    }

    @objc private func pauseDurationMenuItemTapped(_ sender: NSMenuItem) {
        if let onPauseDuration {
            onPauseDuration(sender.tag)
        } else {
            onTogglePause?()
        }
    }

    /// VoiceOver actions on the display button (where display options live); empty removes them.
    public func setDisplayAccessibilityActions(_ actions: [NSAccessibilityCustomAction]) {
        displayButton.setAccessibilityCustomActions(actions.isEmpty ? nil : actions)
    }

    public var displayAccessibilityActionsForTesting: [NSAccessibilityCustomAction] {
        displayButton.accessibilityCustomActions() ?? []
    }

    public func syncControlsHoverFromCursor() {
        pauseButton.syncHoverFromCursor()
        privacyButton.syncHoverFromCursor()
        filterCycleButton.syncHoverFromCursor()
        hideBoardButton.syncHoverFromCursor()
        displayButton.syncHoverFromCursor()
        settingsButton.syncHoverFromCursor()
        undoButton.syncHoverFromCursor()
        clearAllButton.syncHoverFromCursor()
        watcherErrorPill.syncHoverFromCursor()
        pausedPill.syncHoverFromCursor()
        snoozedPill.syncHoverFromCursor()
        priorityPill.syncHoverFromCursor()
        filterPill.syncHoverFromCursor()
        privacyPill.syncHoverFromCursor()
        syncHoverFromCursor()
    }

    public func buildSnoozedMenuForTesting() -> NSMenu {
        buildSnoozedMenu()
    }

    private func buildSnoozedMenu() -> NSMenu {
        let menu = NSMenu()
        for entry in currentSnoozedSummaries {
            let timeStr = BoardFormatters.formatWakeTime(entry.wakeAt, relativeTo: currentWakeTimeNow, calendar: currentCalendar)
            let displayTitle = ConversationLabel.title(entry.card.title, thread: entry.card.thread, masked: currentPrivacyModeEnabled)
            let item = NSMenuItem(
                title: "\(displayTitle) (\(timeStr) 복귀 · 지금 보기)",
                action: #selector(wakeSnoozedMenuItemTapped(_:)),
                keyEquivalent: ""
            )
            if let img = NSImage(systemSymbolName: "clock.fill", accessibilityDescription: nil) {
                item.image = img
            }
            item.target = self
            item.representedObject = entry.id.uuidString
            menu.addItem(item)
        }
        if currentSnoozedSummaries.count > 1 {
            menu.addItem(.separator())
            let allItem = NSMenuItem(
                title: "보류 중인 카드 모두 지금 다시 보기",
                action: #selector(wakeAllSnoozedMenuItemTapped),
                keyEquivalent: ""
            )
            allItem.target = self
            menu.addItem(allItem)
        }
        return menu
    }

    private func showSnoozedMenu() {
        let menu = buildSnoozedMenu()
        if !currentPrivacyModeEnabled { openUnmaskedSnoozedMenu = menu }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: snoozedPill)
        openUnmaskedSnoozedMenu = nil
        snoozedPill.syncHoverFromCursor()
        syncHoverFromCursor()
    }

    @objc private func wakeSnoozedMenuItemTapped(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String, let id = UUID(uuidString: str) else { return }
        onWakeSnoozedCard?(id)
    }

    @objc private func wakeAllSnoozedMenuItemTapped() {
        onWakeAllSnoozed?()
    }

    private static func strippingDecorativePrefix(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("⏸") || text.hasPrefix("🌙") else { return text }
        return String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
