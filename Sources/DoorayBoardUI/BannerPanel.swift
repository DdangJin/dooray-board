import AppKit
import DoorayBoardCore
import Foundation

@MainActor
private final class BannerProgressTrackView: NSView {
    let fillView = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 1.25
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        fillView.wantsLayer = true
        fillView.layer?.cornerRadius = 1.25
        fillView.layer?.anchorPoint = CGPoint(x: 0, y: 0.5)
        addSubview(fillView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let w = bounds.width
        let h = bounds.height
        fillView.layer?.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        fillView.layer?.position = CGPoint(x: 0, y: h * 0.5)
        CATransaction.commit()
    }
}

@MainActor
public final class BannerPanel: NonActivatingOverlayPanel {
    /// The displayed notification: the newest coalesced message, carrying the group's highest priority.
    public private(set) var notification: DoorayNotification
    /// Every notification coalesced into this banner, in arrival order.
    public private(set) var groupedNotifications: [DoorayNotification]
    private(set) var displayMessages: [DoorayNotification]
    public private(set) var cardSize: NSSize

    private var settings: SettingsSnapshot
    private let mentionMatcher: any MentionRangeMatching
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let presenter: any BannerPresenterProtocol
    private let snoozeOptionsProvider: @MainActor () -> [(title: String, wakeAt: Date)]
    private let nowProvider: () -> Date
    private let uptimeProvider: () -> TimeInterval
    private let calendar: Calendar

    private let dismissTimer = MainActorTimerBox()
    private weak var copyButton: PillActionButton?
    private weak var persistentCardView: BannerCardView?
    var logger: (any LoggerPort)? {
        didSet { persistentCardView?.logger = logger }
    }
    private var persistentCountBox: NSView?
    private var persistentCountLabel: NSTextField?
    private var persistentSurfaceContainer: NSView?
    private var persistentContentHost: NSView?
    private var lastReduceTransparency: Bool?
    private var persistentSurfaceIsNativeGlass = false
    private var persistentThreadBadgeBox: NSView?
    private var persistentThreadBadgeLabel: NSTextField?
    private var persistentTitleLabel: NSTextField?
    private var persistentTimeLabel: NSTextField?
    private var persistentBadgeBox: NSView?
    private var persistentBadgeLabel: NSTextField?
    private var persistentHeaderRow: NSStackView?
    private var persistentHeaderMetaRow: NSStackView?
    private var persistentHeaderStack: NSStackView?
    private var persistentSnoozeButton: PillActionButton?
    private var persistentCloseButton: PillActionButton?
    private var persistentSubtitleLabel: NSTextField?
    private var persistentBodyLabel: NSTextField?
    private var contextLabel: NSTextField?
    private(set) var collapsedSummary: BannerSummaryView?
    var visibleActionTag: String? { collapsedSummary?.isHidden == false ? summaryResult?.actionTag : nil }
    private var displayedSummary: (result: CardSummaryResult, input: ChannelCard?)?
    var summaryResult: CardSummaryResult? { displayedSummary?.result }
    let summaryCardID = UUID()
    private(set) var summaryInput: ChannelCard?
    private(set) var summaryLatestID: UUID?
    var summaryGeneration: String?
    private(set) var summaryNeedsRefresh = true

    func acceptSummaryInput(_ input: ChannelCard?) {
        summaryNeedsRefresh = false
        summaryInput = input
        summaryLatestID = displayMessages.last?.id
    }
    var contextText: String? { contextLabel?.isHidden == false ? contextLabel?.stringValue : nil }

    func cancelSummaryRequest(using port: (any MessageSummarizerPort)?) {
        guard summaryGeneration != nil else { return }
        summaryGeneration = nil
        port?.cancelSummary(forCardId: summaryCardID)
    }

    func discardSummary(using port: (any MessageSummarizerPort)?, repaint: Bool = true) {
        cancelSummaryRequest(using: port)
        summaryNeedsRefresh = true
        summaryInput = nil
        summaryLatestID = nil
        if repaint && !groupedNotifications.isEmpty { displaySummary(nil) }
        else { displayedSummary = nil }
    }

    package func displaySummary(_ result: CardSummaryResult?) {
        guard !isClosing else { return }
        let previous = summaryResult
        displayedSummary = result.map { (result: $0, input: summaryInput) }
        guard previous != result else { return }
        render(applyFrame: onToggleExpansionRequested == nil)
    }
    private var persistentMediaPreview: BannerMediaPreviewView?
    private var persistentAttBox: ClickableAttachmentBox?
    private var persistentAttBar: NSView?
    private var persistentAttTitleLabel: NSTextField?
    private var persistentAttTextLabel: NSTextField?
    private var collapsedAttachmentURL: URL? {
        didSet {
            // Rebinding cancels a press. Keep the binding while a repaint preserves its URL.
            guard oldValue != collapsedAttachmentURL, let box = persistentAttBox else { return }
            guard let url = collapsedAttachmentURL else {
                box.onTap = nil
                box.toolTip = nil
                return
            }
            box.toolTip = "클릭하여 브라우저에서 열기: \(url.absoluteString)"
            box.onTap = { [weak self] in
                guard let self, !self.isClosing else { return }
                self.onOpenAttachmentLinkRequested?(self, url)
            }
        }
    }
    private var progressTrackView: BannerProgressTrackView?
    private var progressFillView: NSView?
    private var hasDismissLifetime = false
    private var currentDuration: Double = 0
    private var totalDismissDuration: Double = 0
    private var remainingDismissDuration: Double = 0
    private var dismissStartedAt: TimeInterval?
    private var pausedProgressFraction: Double = 1.0
    private let copyFeedbackWorkItem = WorkItemBox()
    package var copyFeedbackDuration: TimeInterval = 1.3
    private var isHovered = false
    private var hoverPinnedForTesting = false
    private var isContextMenuOpen = false
    private weak var trackingContextMenu: NSMenu?
    private var isOrderedOut = false
    private var isClosing = false
    private var isDisplaySleeping = false
    var awaitingPresentation = false
    private var arrivalGeneration: UInt = 0
    private(set) var isArriving = false

    override var allowsOverlayInput: Bool {
        !awaitingPresentation && !isSpaceHidden && !isOrderedOut && !isDisplaySleeping && !isArriving
    }

    func beginArrival() -> UInt {
        suspendInput()
        arrivalGeneration &+= 1
        isArriving = true
        return arrivalGeneration
    }

    func finishArrival(_ generation: UInt) {
        guard isArriving, generation == arrivalGeneration, !isRetired else { return }
        isArriving = false
        resumeInputIfPresented()
    }

    func cancelArrival() {
        guard isArriving else { return }
        arrivalGeneration &+= 1
        isArriving = false
        if !isRetired { alphaValue = 1 }
    }
    private(set) var navigating = false
    private(set) var isExpanded = false
    private(set) var isSpaceHidden = false
    private var compact = false
    private var expansionLimit: CGFloat = 480
    private weak var appIcon: NSImageView?
    private var textColumnLeading: NSLayoutConstraint?
    private weak var textColumn: NSStackView?
    private weak var expansionColumn: NSStackView?
    private var listHeight: NSLayoutConstraint?
    private var messageList: BannerMessageListView?
    private var footer: NSStackView?
    private var openButton: PillActionButton?
    private var linkButton: PillActionButton?
    private var expandedAttachmentURL: URL? {
        didSet {
            if oldValue != expandedAttachmentURL { linkButton?.cancelPress() }
        }
    }
    private var chevron: NSImageView?
    private var layersBehind: [NSView] = []
    var onToggleExpansionRequested: ((BannerPanel) -> Void)?
    var isMenuTracking: Bool { isContextMenuOpen }
    var canExpand: Bool { !isClosing && !settings.masksNotificationContent && coalescedMessageCount > 1 }
    private var stackInset: CGFloat { canExpand && !isExpanded && !compact ? 8 : 0 }
    private var expandedChrome: CGFloat {
        Self.textTopInset + Self.textBottomInset + 2 * Self.textStackSpacing
            + ceil((persistentHeaderStack ?? persistentHeaderRow)?.fittingSize.height ?? 24) + ceil(footer?.fittingSize.height ?? 26)
    }
    var expansionMinimumHeight: CGFloat { expandedChrome + 96 }

    package func setExpanded(_ expanded: Bool, maxHeight: CGFloat) {
        guard !groupedNotifications.isEmpty else { return }
        let next = expanded && canExpand
        let changed = next != isExpanded
        guard changed || (next && expansionLimit != maxHeight) else { return }
        expansionLimit = maxHeight
        isExpanded = next
        if changed { syncPauseState() }
        render(applyFrame: onToggleExpansionRequested == nil)
        if changed { persistentContentHost?.layer?.removeAnimation(forKey: "coalesceFade") }
    }

    func setAvailableWidth(_ availableWidth: CGFloat) {
        let width = min(Self.cardWidth, availableWidth)
        guard cardSize.width != width else { return }
        cardSize.width = width
        appIcon?.isHidden = !showsAppIcon
        textColumnLeading?.constant = textLeadingInset
        if !groupedNotifications.isEmpty { render(applyFrame: false) }
    }

    func setCompact(_ value: Bool) {
        guard compact != value else { return }
        compact = value
        render(applyFrame: false)
    }

    func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        if sleeping {
            suspendInput()
            cancelArrival()
        }
        syncPauseState()
    }

    func setSpaceHidden(_ hidden: Bool) {
        guard isSpaceHidden != hidden else { return }
        isSpaceHidden = hidden
        if hidden {
            suspendInput()
            cancelArrival()
        }
        syncPauseState()
        if hidden {
            releasePreview()
        } else {
            render(applyFrame: false)
        }
    }

    private func releasePreview() {
        persistentMediaPreview?.animates = false
        persistentMediaPreview?.update(data: nil, maxSize: mediaMaxSize)
    }

    private func toggleExpansion() {
        guard canExpand else { return }
        if let onToggleExpansionRequested { onToggleExpansionRequested(self) }
        else { setExpanded(!isExpanded, maxHeight: 480 * max(1, CGFloat(settings.fontScaleMultiplier))) }
    }

    private func clearExpansion() {
        isExpanded = false
        expandedAttachmentURL = nil
        listHeight?.isActive = false
        messageList?.clear()
        messageList?.removeFromSuperview()
        openButton?.cancelPress()
        footer?.removeFromSuperview()
        expansionColumn = nil
        persistentCardView?.messageList = nil
        persistentCardView?.isExpanded = false
    }

    var navigationButton: PillActionButton? {
        guard isVisible, let button = persistentCloseButton, button.isEnabled else { return nil }
        return button
    }

    func beginNavigation() {
        guard !navigating else { return }
        navigating = true
        handleHoverChanged(true)
    }

    func endNavigation() {
        navigating = false
        if groupedNotifications.isEmpty {
            markClosing()
            orderOut(nil)
            close()
        } else {
            syncHoverFromCursor()
        }
    }

    func showNavigationEnd(onFinish: @escaping () -> Void) {
        guard let button = persistentCloseButton, let card = persistentCardView else { return }
        // Reparenting the button invalidates the VoiceOver cursor even in the same panel.
        let wasExpanded = isExpanded
        displayedSummary = nil
        contextLabel?.stringValue = ""
        contextLabel?.isHidden = true
        collapsedSummary?.clear()
        groupedNotifications.removeAll()
        displayMessages.removeAll()
        clearExpansion()
        card.onToggleExpansion = nil
        onHideBannerStackRequested = nil
        card.messageCount = 0
        chevron?.isHidden = true
        layersBehind.forEach { $0.isHidden = true }
        isClosing = true
        trackingContextMenu?.cancelTracking()
        cancelTimer()
        persistentContentHost?.layer?.removeAllAnimations()
        persistentMediaPreview?.animates = false
        collapsedAttachmentURL = nil
        for view in (persistentHeaderRow?.arrangedSubviews ?? []) + (persistentHeaderMetaRow?.arrangedSubviews ?? [])
        where view !== button && view !== persistentTitleLabel {
            view.isHidden = true
        }
        persistentHeaderMetaRow?.isHidden = true
        let message = "알림이 사라졌습니다"
        let action = "탐색 끝내기"
        persistentTitleLabel?.stringValue = message
        persistentBodyLabel?.stringValue = action
        persistentBodyLabel?.isHidden = false
        persistentSubtitleLabel?.isHidden = true
        persistentAttBox?.isHidden = true
        persistentMediaPreview?.isHidden = true
        progressTrackView?.isHidden = true
        button.toolTip = "\(message) · \(action)"
        button.onTap = onFinish
        card.actionButtons = [button]
        card.attachmentBoxes.removeAll()
        card.onContextMenuRequested = nil
        card.onCopy = nil
        card.onSnooze = nil
        card.onActivate = nil
        card.onDismiss = onFinish
        card.accessibilitySummary = message
        if wasExpanded {
            cardSize.height = measuredCardHeight()
            persistentSurfaceContainer?.frame = NSRect(origin: .zero, size: cardSize)
        }
        card.layoutSubtreeIfNeeded()
        NSAccessibility.post(element: button, notification: .titleChanged)
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
            .announcement: "\(message). \(action)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    public var isContextMenuOpenForTesting: Bool { isContextMenuOpen }
    public func setContextMenuOpenForTesting(_ open: Bool) {
        if open {
            isContextMenuOpen = true
            handleHoverChanged(true)
        } else {
            isContextMenuOpen = false
            let inside = hoverPinnedForTesting || NSPointInRect(NSEvent.mouseLocation, self.frame)
            if isHovered != inside {
                handleHoverChanged(inside)
            }
        }
    }
    public func contextMenuForTesting() -> NSMenu { buildContextMenu() }
    package func setTrackingContextMenuForTesting(_ menu: NSMenu?) {
        trackingContextMenu = menu
    }

    public var isCopyFeedbackPendingForTesting: Bool { copyFeedbackWorkItem.isPending }
    public var hasDismissTimerForTesting: Bool { dismissTimer.isRunning }
    public var isProgressBarVisibleForTesting: Bool { !(progressTrackView?.isHidden ?? true) }
    public var hasGPUProgressAnimationForTesting: Bool {
        progressFillView?.layer?.animation(forKey: "countdownScale") != nil
    }
    public var progressRemainingFractionForTesting: Double { pausedProgressFraction }
    public var progressFillAlphaForTesting: CGFloat { progressFillView?.alphaValue ?? 1.0 }
    public private(set) var contentRebuildCountForTesting: Int = 0
    public private(set) var coalesceAnimationCountForTesting: Int = 0
    public var countBadgeTextForTesting: String? {
        guard let box = persistentCountBox, !box.isHidden else { return nil }
        return persistentCountLabel?.stringValue
    }
    public var accessibilitySummaryForTesting: String? { persistentCardView?.accessibilitySummary }
    /// Distance between the bottom of the laid-out text column and the card's bottom edge; negative means clipped.
    public var contentBottomInsetForTesting: CGFloat? {
        guard let host = persistentContentHost,
              let stack = textColumn else { return nil }
        host.layoutSubtreeIfNeeded()
        return stack.frame.minY
    }
    /// Text fields of the text column whose laid-out height is below what their content needs.
    public var compressedLabelsForTesting: [String] {
        let labels = [persistentTitleLabel, persistentSubtitleLabel, persistentBodyLabel, persistentAttTitleLabel, persistentAttTextLabel]
        persistentContentHost?.layoutSubtreeIfNeeded()
        return labels.compactMap { label -> String? in
            guard let label, label.window != nil, !label.isHidden, label.superview?.isHidden == false else { return nil }
            return label.frame.height + 0.5 < label.intrinsicContentSize.height ? label.stringValue : nil
        }
    }
    public var titleLabelIdentifierForTesting: ObjectIdentifier? {
        persistentTitleLabel.map(ObjectIdentifier.init)
    }
    public var titleTextForTesting: String? { persistentTitleLabel?.stringValue }
    public var titleWidthForTesting: CGFloat {
        persistentContentHost?.layoutSubtreeIfNeeded()
        return persistentTitleLabel?.frame.width ?? 0
    }
    public var layoutIssuesForTesting: [String] {
        guard let host = persistentContentHost else { return ["missing host"] }
        persistentCardView?.layoutSubtreeIfNeeded()
        return LayoutAudit.clippedViews(in: host, container: host)
    }
    public var isThreadBadgeVisibleForTesting: Bool { persistentThreadBadgeBox?.isHidden == false }
    public var accessibilityActionsForTesting: [String] {
        (persistentCardView?.accessibilityCustomActions() ?? []).map(\.name)
    }
    public var bodyTextForTesting: String? {
        guard let body = persistentBodyLabel, !body.isHidden else { return nil }
        return body.stringValue
    }
    public var subtitleTextForTesting: String? {
        guard let sub = persistentSubtitleLabel, !sub.isHidden else { return nil }
        return sub.stringValue
    }
    public var attachmentTitleForTesting: String? {
        guard let attBox = persistentAttBox, !attBox.isHidden else { return nil }
        return persistentAttTitleLabel?.stringValue
    }
    public var glassSurfaceIdentifierForTesting: ObjectIdentifier? {
        persistentSurfaceContainer.map { ObjectIdentifier($0) }
    }
    public func triggerCopyForTesting() { copyNotificationPayload() }
    public func setHoveredForTesting(_ hovered: Bool) {
        hoverPinnedForTesting = hovered
        handleHoverChanged(hovered)
    }

    var onHideBannerStackRequested: (() -> Void)? {
        didSet {
            persistentCardView?.onHideBannerStack = isClosing ? nil : onHideBannerStackRequested
            updateHeaderHelp()
        }
    }
    public var onDismissRequested: ((BannerPanel) -> Void)?
    public var onActivateRequested: ((BannerPanel, Bool) -> Void)?
    public var onOpenAttachmentLinkRequested: ((BannerPanel, URL) -> Void)?
    var cardRoomOpening: ((UUID) -> CardRoomOpening)?
    public var onSnoozeRequested: ((BannerPanel) -> Void)?
    public var onSnoozeScheduleRequested: ((BannerPanel, SnoozeSchedule) -> Void)?
    var resolveRoomRuleTarget: (DoorayNotification) -> RoomRuleTarget? = RoomRuleSelection.target
    public var onMuteChannelRequested: ((BannerPanel, RoomRuleTarget) -> Void)?
    public var onMuteChannelTemporarilyRequested: ((BannerPanel, RoomRuleTarget, TimeInterval) -> Void)?
    public var onToggleVIPRequested: ((BannerPanel, RoomRuleTarget) -> Void)?

    public static let cardWidth: CGFloat = 360
    public static var alwaysOnTopLevel: NSWindow.Level {
        NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
    }
    private static let minCardHeight: CGFloat = 78
    private static let maxCardHeight: CGFloat = 224
    private static let textTopInset: CGFloat = 12
    private static let textBottomInset: CGFloat = 14
    private static let textStackSpacing: CGFloat = 3
    private static let sideInset: CGFloat = 14
    private static let appIconSize: CGFloat = 38
    private static let appIconGap: CGFloat = 12

    // Keep the actions and their labels at full size; trade the decorative icon for room.
    private var showsAppIcon: Bool { cardSize.width == Self.cardWidth }
    private var textLeadingInset: CGFloat {
        Self.sideInset + (showsAppIcon ? Self.appIconSize + Self.appIconGap : 0)
    }
    private var textColumnWidth: CGFloat { max(1, cardSize.width - textLeadingInset - Self.sideInset) }
    private var mediaMaxSize: NSSize { NSSize(width: textColumnWidth, height: 112) }

    public init(
        notification: DoorayNotification,
        settings: SettingsSnapshot = SettingsSnapshot(),
        mentionMatcher: any MentionRangeMatching = DefaultMentionRangeMatcher(),
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil,
        presenter: any BannerPresenterProtocol = DefaultBannerPresenter(),
        snoozeOptionsProvider: (@MainActor () -> [(title: String, wakeAt: Date)])? = nil,
        nowProvider: @escaping () -> Date = { Date() },
        uptimeProvider: @escaping () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 },
        calendar: Calendar = .autoupdatingCurrent,
        onSnoozeRequested: ((BannerPanel) -> Void)? = nil
    ) {
        self.notification = notification
        self.groupedNotifications = [notification]
        self.displayMessages = [notification]
        self.settings = settings
        self.mentionMatcher = mentionMatcher
        self.motionInputProvider = motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        self.presenter = presenter
        self.snoozeOptionsProvider = snoozeOptionsProvider ?? { BoardFormatters.contextualSnoozeOptions(now: nowProvider(), calendar: calendar) }
        self.nowProvider = nowProvider
        self.uptimeProvider = uptimeProvider
        self.calendar = calendar
        self.onSnoozeRequested = onSnoozeRequested
        self.cardSize = NSSize(width: BannerPanel.cardWidth, height: BannerPanel.minCardHeight)

        super.init(contentRect: NSRect(origin: .zero, size: self.cardSize))

        self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        self.level = Self.alwaysOnTopLevel
        // AXFloatingWindow moves the VoiceOver cursor here on arrival, even from
        // another app. The panel still floats visually and never becomes key.
        setAccessibilitySubrole(.standardWindow)
        setAccessibilityTitle("DoorayBoard 알림")
        self.hasShadow = true
        self.isMovable = false
        self.acceptsMouseMovedEvents = true

        buildUI()
        applyMeasuredFrame(NSRect(origin: frame.origin, size: cardSize), display: false)
    }

    deinit {
        dismissTimer.invalidate()
        copyFeedbackWorkItem.cancel()
    }

    public func updateSharingType(hideFromScreenSharing: Bool) {
        settings.hideFromScreenSharing = hideFromScreenSharing
        sharingType = hideFromScreenSharing ? .none : .readOnly
    }

    public func ensureAlwaysOnTop() {
        guard !isClosing, !isRetired, isVisible, allowsOverlayInput else { return }
        let targetLevel = Self.alwaysOnTopLevel
        if level != targetLevel {
            level = targetLevel
        }
        showWithoutActivating()
    }

    func refreshClock() {
        updateHeaderTimestamp(for: notification)
        if isExpanded {
            messageList?.refreshTimestamps(messages: displayMessages, calendar: calendar)
        }
    }

    private func updateHeaderTimestamp(for message: DoorayNotification) {
        guard let label = persistentTimeLabel else { return }
        label.stringValue = message.isTest ? "테스트" : BoardFormatters.formatTime(message.deliveredDate, calendar: calendar)
        label.toolTip = BoardFormatters.formatFullDateTime(message.deliveredDate, calendar: calendar)
    }

    public func updateSettings(_ newSettings: SettingsSnapshot, updateFrameImmediately: Bool = true) {
        let previousDuration = self.settings.toastDuration
        if !dismissPaused { captureRemainingDismissTime() }
        self.settings = newSettings
        updateSharingType(hideFromScreenSharing: newSettings.hideFromScreenSharing)
        render(applyFrame: updateFrameImmediately)
        if previousDuration != newSettings.toastDuration || !hasDismissLifetime {
            scheduleDismiss(after: newSettings.toastDuration)
        } else if dismissPaused || totalDismissDuration == 0 {
            updateProgressBarForState(duration: totalDismissDuration, pausedOrDisabled: true)
        } else {
            startResumedDismiss(after: remainingDismissDuration, fromFraction: pausedProgressFraction)
        }
    }

    /// Replaces the coalesced notification with the same id, or restarts the group with `notification`.
    public func update(with notification: DoorayNotification, settings: SettingsSnapshot? = nil, applyFrame: Bool = true) {
        if let settings {
            self.settings = settings
            self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        }
        if let idx = groupedNotifications.firstIndex(where: { $0.id == notification.id }) {
            groupedNotifications[idx] = notification
        } else {
            groupedNotifications = [notification]
        }
        rebuildDisplayMessages()
        render(applyFrame: applyFrame)
    }

    public func containsNotification(id: UUID) -> Bool {
        groupedNotifications.contains { $0.id == id }
    }

    func replaceBannerGroup(_ group: [DoorayNotification], settings: SettingsSnapshot, animatingArrival: Bool) {
        self.settings = settings
        updateSharingType(hideFromScreenSharing: settings.hideFromScreenSharing)
        let previousCount = coalescedMessageCount
        groupedNotifications = group
        rebuildDisplayMessages()
        render(applyFrame: false)
        if animatingArrival && coalescedMessageCount > previousCount { animateInPlaceUpdate() }
    }

    /// Distinct messages coalesced into this banner; identical re-deliveries count once.
    public var coalescedMessageCount: Int {
        displayMessages.count
    }

    private func rebuildDisplayMessages() {
        let previousLatest = displayMessages.last
        var candidates: [Int64: [Int]] = [:]
        displayMessages.removeAll(keepingCapacity: true)
        // UUID is already unique in groupedNotifications. Only surviving representatives own keys.
        for message in groupedNotifications {
            if let seq = message.channelSeq, seq > 0 {
                guard candidates[seq]?.contains(where: { displayMessages[$0].isSameMessage(as: message) }) != true else { continue }
                candidates[seq, default: []].append(displayMessages.count)
            }
            displayMessages.append(message)
        }
        // Swift's stable sort preserves arrival order for identical delivery dates.
        displayMessages.sort { $0.deliveredDate < $1.deliveredDate }
        if var latest = displayMessages.last {
            latest.priority = groupedNotifications.lazy.map(\.priority).min() ?? latest.priority
            notification = latest
        }
        summaryNeedsRefresh = true
        guard let latest = displayMessages.last, let previousLatest,
              latest.id == previousLatest.id, latest.isSameConversation(as: previousLatest) else {
            // Even unchanged prompt text must not accept a result from another conversation.
            summaryLatestID = nil
            displayedSummary = nil
            return
        }
        if let displayedSummary, !canKeepSummary(from: displayedSummary.input) {
            self.displayedSummary = nil
        }
    }

    /// Adds a newer message of the same conversation and shows it in place of the previous one.
    public func coalesce(_ notification: DoorayNotification, settings: SettingsSnapshot? = nil, applyFrame: Bool = true) {
        if let settings {
            self.settings = settings
            self.sharingType = settings.hideFromScreenSharing ? .none : .readOnly
        }
        let previousCount = coalescedMessageCount
        if let idx = groupedNotifications.firstIndex(where: { $0.id == notification.id }) {
            groupedNotifications[idx] = notification
        } else {
            groupedNotifications.append(notification)
        }
        rebuildDisplayMessages()
        render(applyFrame: applyFrame)
        if coalescedMessageCount != previousCount {
            animateInPlaceUpdate()
        }
    }

    /// Drops one coalesced notification; returns false when none remain and the banner should close.
    public func removeNotification(id: UUID, applyFrame: Bool = true) -> Bool {
        guard let idx = groupedNotifications.firstIndex(where: { $0.id == id }) else { return true }
        groupedNotifications.remove(at: idx)
        rebuildDisplayMessages()
        guard !groupedNotifications.isEmpty else {
            if !navigating { clearExpansion() }
            return false
        }
        render(applyFrame: applyFrame)
        return true
    }

    private func animateInPlaceUpdate(duration: Double = 0.2) {
        guard !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) else { return }
        persistentContentHost?.wantsLayer = true
        guard let layer = persistentContentHost?.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "coalesceFade")
        coalesceAnimationCountForTesting += 1
    }

    private func render(applyFrame: Bool) {
        if settings.masksNotificationContent {
            trackingContextMenu?.withdrawNotificationContent()
            trackingContextMenu = nil
        }
        if isExpanded && !canExpand {
            clearExpansion()
            syncPauseState()
        }
        let oldFrame = self.frame
        buildUI()
        let newHeight = cardSize.height
        let deltaH = newHeight - oldFrame.height
        let newY = (self.settings.bannerPosition == .bottomRight)
            ? oldFrame.origin.y
            : oldFrame.origin.y - deltaH
        let updatedFrame = NSRect(
            x: oldFrame.origin.x,
            y: newY,
            width: cardSize.width,
            height: newHeight
        )
        if applyFrame { applyMeasuredFrame(updatedFrame, display: true) }

        if applyFrame && !hoverPinnedForTesting {
            let insideUpdated = updatedFrame.contains(NSEvent.mouseLocation)
            if isHovered != insideUpdated {
                handleHoverChanged(insideUpdated)
            }
        }
    }

    func startPresentationLifetime(duration: Double) {
        if hasDismissLifetime { syncPauseState() }
        else { scheduleDismiss(after: duration) }
    }

    public func scheduleDismiss(after duration: Double) {
        guard !awaitingPresentation else { return }
        hasDismissLifetime = true
        dismissTimer.invalidate()
        currentDuration = duration
        totalDismissDuration = max(0, duration)
        remainingDismissDuration = max(0, duration)
        pausedProgressFraction = duration > 0 ? 1.0 : 0.0
        dismissStartedAt = nil
        guard duration > 0, !dismissPaused else {
            updateProgressBarForState(duration: duration, pausedOrDisabled: true)
            return
        }
        startResumedDismiss(after: duration, fromFraction: 1.0)
    }

    private func startResumedDismiss(after duration: Double, fromFraction: Double) {
        dismissTimer.invalidate()
        guard !dismissPaused else {
            updateProgressBarForState(duration: totalDismissDuration, pausedOrDisabled: true)
            return
        }
        dismissStartedAt = uptimeProvider()
        remainingDismissDuration = duration
        pausedProgressFraction = min(1.0, max(0.0, fromFraction))
        startProgressAnimation(duration: duration, fromFraction: pausedProgressFraction)
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.onDismissRequested?(self)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dismissTimer.set(timer)
    }

    public func cancelDismissTimer() {
        dismissTimer.invalidate()
        dismissStartedAt = nil
        updateProgressBarForState(duration: currentDuration, pausedOrDisabled: true)
    }

    private func updateProgressBarForState(duration: Double, pausedOrDisabled: Bool) {
        guard let progressTrackView, let progressFillView else { return }
        if duration <= 0 {
            progressTrackView.isHidden = true
            progressFillView.layer?.removeAnimation(forKey: "countdownScale")
            return
        }
        progressTrackView.isHidden = false
        progressTrackView.alphaValue = 1.0
        progressFillView.alphaValue = pausedOrDisabled ? 0.45 : 1.0
        progressFillView.layer?.removeAnimation(forKey: "countdownScale")
        if pausedOrDisabled {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressFillView.layer?.transform = CATransform3DMakeScale(CGFloat(max(0.05, pausedProgressFraction)), 1, 1)
            CATransaction.commit()
        }
    }

    private func startProgressAnimation(duration: Double, fromFraction: Double) {
        guard let progressTrackView, let progressFillView, duration > 0 else {
            return
        }
        progressTrackView.isHidden = false
        progressFillView.alphaValue = 1.0
        if progressTrackView.bounds.width <= 0 {
            progressTrackView.layoutSubtreeIfNeeded()
        }
        progressFillView.layer?.removeAnimation(forKey: "countdownScale")

        if MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressFillView.layer?.transform = CATransform3DMakeScale(CGFloat(fromFraction), 1, 1)
            CATransaction.commit()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressFillView.layer?.transform = CATransform3DMakeScale(CGFloat(fromFraction), 1, 1)
        CATransaction.commit()

        let anim = CABasicAnimation(keyPath: "transform.scale.x")
        anim.fromValue = fromFraction
        anim.toValue = 0.0
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        progressFillView.layer?.add(anim, forKey: "countdownScale")
    }

    public func cancelTimer() {
        cancelDismissTimer()
        copyFeedbackWorkItem.cancel()
    }

    override public func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard Thread.isMainThread else { return super.accessibilityHitTest(point) }
        // AppKit can return the underlying NSImageCell even when its view is ignored.
        let hit = MainActor.assumeIsolated { () -> NSView? in
            guard let card = persistentCardView else { return nil }
            let local = convertPoint(fromScreen: point)
            return card.actionButtons.first { button in
                !button.isHiddenOrHasHiddenAncestor && button.bounds.contains(button.convert(local, from: nil))
            }
        }
        return hit ?? super.accessibilityHitTest(point)
    }

    public func markClosing() {
        retireInput()
        cancelArrival()
        onHideBannerStackRequested = nil
        clearExpansion()
        persistentMediaPreview?.animates = false
        isClosing = true
        trackingContextMenu?.cancelTracking()
        persistentCloseButton?.isEnabled = false
        cancelTimer()
    }

    public func syncHoverFromCursor() {
        let inside = NSPointInRect(NSEvent.mouseLocation, self.frame)
        if isHovered != inside {
            handleHoverChanged(inside)
        }
    }

    override public func orderFrontRegardless() {
        super.orderFrontRegardless()
        isOrderedOut = false
    }

    override public func orderOut(_ sender: Any?) {
        suspendInput()
        isOrderedOut = true
        cancelArrival()
        trackingContextMenu?.cancelTracking()
        super.orderOut(sender)
    }

    override public func close() {
        retireInput()
        markClosing()
        releasePreview()
        super.close()
    }

    // MARK: - Measurement & Layout Helpers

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

    private func buildUI() {
        if !canExpand { displayedSummary = nil }
        let rootRect = NSRect(origin: .zero, size: cardSize)
        let viewState = presenter.buildViewState(notification: notification, settings: settings)
        let motionInput = motionInputProvider()
        let mult = CGFloat(settings.fontScaleMultiplier)
        let mentionBuilder = MentionAttributedTextBuilder(
            matcher: mentionMatcher,
            rule: MentionRule(
                keywords: settings.mentionKeywords,
                includeChannelMention: settings.includeChannelMention
            )
        )

        let cardView: BannerCardView
        if let existingCardView = persistentCardView {
            cardView = existingCardView
        } else {
            let created = BannerCardView(frame: rootRect)
            created.wantsLayer = true
            created.cardRoomOpening = { [weak self] in self?.roomOpening ?? CardRoomOpening(click: false, optionClick: false) }
            created.motionInputProvider = { [weak self] in
                self?.motionInputProvider() ?? AccessibilityMotionInput()
            }
            created.onActivate = { [weak self] optionPressed in
                guard let self, !self.isClosing else { return }
                self.onActivateRequested?(self, optionPressed)
            }
            created.onDismiss = { [weak self] in
                guard let self, !self.isClosing else { return }
                self.onDismissRequested?(self)
            }
            created.makeRoomRuleAccessibilityActions = { [weak self] in self?.makeRoomRuleAccessibilityActions() ?? [] }
            created.onHoverChanged = { [weak self] hovered in
                self?.handleHoverChanged(hovered)
            }
            created.onContextMenuRequested = { [weak self] pt, view in
                self?.showContextMenu(at: pt, in: view)
            }
            persistentCardView = created
            cardView = created
        }
        cardView.onSnooze = onSnoozeRequested != nil ? { [weak self] in
            guard let self, !self.isClosing else { return }
            self.onSnoozeRequested?(self)
        } : nil
        let messageCount = coalescedMessageCount
        cardView.messageCount = messageCount
        cardView.onHideBannerStack = isClosing ? nil : onHideBannerStackRequested
        cardView.isExpanded = isExpanded
        cardView.onToggleExpansion = canExpand ? { [weak self] in self?.toggleExpansion() } : nil
        cardView.accessibilitySummary = messageCount > 1
            ? "\(viewState.accessibilityLabel), 새 메시지 \(messageCount)건"
            : viewState.accessibilityLabel
        cardView.attachmentBoxes.removeAll()
        cardView.actionButtons.removeAll()

        let priorityTint: NSColor?
        switch notification.priority {
        case .mention:
            priorityTint = NSColor.systemOrange.withAlphaComponent(0.14)
        case .dm:
            priorityTint = NSColor.systemBlue.withAlphaComponent(0.12)
        case .group, .bot:
            priorityTint = nil
        }

        let container: NSView
        let contentHost: NSView
        let isNativeGlass: Bool
        if let existingContainer = persistentSurfaceContainer,
           let existingHost = persistentContentHost,
           lastReduceTransparency == motionInput.reduceTransparency {
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *), let glass = existingContainer as? NSGlassEffectView {
                glass.tintColor = priorityTint
            }
            #endif
            container = existingContainer
            contentHost = existingHost
            isNativeGlass = persistentSurfaceIsNativeGlass
        } else {
            contentRebuildCountForTesting += 1
            collapsedAttachmentURL = nil
            persistentSurfaceContainer?.removeFromSuperview()
            let surface = GlassSurfaceFactory.makeSurface(
                frame: rootRect,
                cornerRadius: 16,
                tintColor: priorityTint,
                reduceTransparency: motionInput.reduceTransparency,
                fallbackMaterial: .hudWindow
            )
            container = surface.container
            contentHost = surface.contentHost
            let nativeGlass: Bool = {
                #if canImport(FoundationModels)
                if !motionInput.reduceTransparency, #available(macOS 26.0, *), container is NSGlassEffectView {
                    return true
                }
                #endif
                return false
            }()
            isNativeGlass = nativeGlass
            persistentSurfaceIsNativeGlass = nativeGlass
            if !nativeGlass {
                container.wantsLayer = true
                container.layer?.cornerRadius = 16
                container.layer?.cornerCurve = .continuous
                container.layer?.masksToBounds = true
            }
            cardView.addSubview(container)
            persistentSurfaceContainer = container
            persistentContentHost = contentHost
            lastReduceTransparency = motionInput.reduceTransparency

            let iconView = NSImageView()
            iconView.translatesAutoresizingMaskIntoConstraints = false
            iconView.image = BoardFormatters.doorayAppIcon(size: NSSize(width: Self.appIconSize, height: Self.appIconSize))
            iconView.isHidden = !showsAppIcon
            appIcon = iconView
            iconView.imageScaling = .scaleProportionallyUpOrDown
            iconView.wantsLayer = true
            iconView.layer?.cornerRadius = 9
            iconView.layer?.masksToBounds = true
            iconView.setAccessibilityElement(false)
            iconView.cell?.setAccessibilityElement(false)
            contentHost.addSubview(iconView)

            let threadBadgeBox = NSView()
            threadBadgeBox.translatesAutoresizingMaskIntoConstraints = false
            threadBadgeBox.wantsLayer = true
            threadBadgeBox.layer?.cornerRadius = 5
            threadBadgeBox.layer?.backgroundColor = NSColor.systemTeal.withAlphaComponent(0.86).cgColor
            let threadBadgeLbl = NSTextField(labelWithString: "글타래")
            threadBadgeLbl.translatesAutoresizingMaskIntoConstraints = false
            threadBadgeLbl.textColor = BoardColors.textPrimary
            threadBadgeLbl.setContentHuggingPriority(.required, for: .horizontal)
            threadBadgeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            threadBadgeBox.addSubview(threadBadgeLbl)
            NSLayoutConstraint.activate([
                threadBadgeLbl.leadingAnchor.constraint(equalTo: threadBadgeBox.leadingAnchor, constant: 5),
                threadBadgeLbl.trailingAnchor.constraint(equalTo: threadBadgeBox.trailingAnchor, constant: -5),
                threadBadgeLbl.topAnchor.constraint(equalTo: threadBadgeBox.topAnchor, constant: 1.5),
                threadBadgeLbl.bottomAnchor.constraint(equalTo: threadBadgeBox.bottomAnchor, constant: -1.5),
            ])
            threadBadgeBox.setContentHuggingPriority(.required, for: .horizontal)
            threadBadgeBox.setContentCompressionResistancePriority(.required, for: .horizontal)

            let badgeBox = NSView()
            badgeBox.translatesAutoresizingMaskIntoConstraints = false
            badgeBox.wantsLayer = true
            badgeBox.layer?.cornerRadius = 5
            let badgeLbl = NSTextField(labelWithString: "")
            badgeLbl.translatesAutoresizingMaskIntoConstraints = false
            badgeLbl.textColor = BoardColors.textPrimary
            badgeLbl.setContentHuggingPriority(.required, for: .horizontal)
            badgeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            badgeBox.addSubview(badgeLbl)
            NSLayoutConstraint.activate([
                badgeLbl.leadingAnchor.constraint(equalTo: badgeBox.leadingAnchor, constant: 5),
                badgeLbl.trailingAnchor.constraint(equalTo: badgeBox.trailingAnchor, constant: -5),
                badgeLbl.topAnchor.constraint(equalTo: badgeBox.topAnchor, constant: 1.5),
                badgeLbl.bottomAnchor.constraint(equalTo: badgeBox.bottomAnchor, constant: -1.5),
            ])
            badgeBox.setContentHuggingPriority(.required, for: .horizontal)
            badgeBox.setContentCompressionResistancePriority(.required, for: .horizontal)

            let titleLabel = NSTextField(labelWithString: "")
            titleLabel.textColor = BoardColors.textPrimary
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.maximumNumberOfLines = 1
            titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let timeLabel = NSTextField(labelWithString: "")
            timeLabel.textColor = BoardColors.textWhite(alpha: 0.65)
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
                toolTip: "메시지 복사",
                onTap: { [weak self] in
                    self?.copyNotificationPayload()
                }
            )
            bannerCopyButton.canPerformAction = { [weak self] in self?.canCopyContent == true }
            let bannerSnoozeButton = PillActionButton(
                leadingSymbol: "clock",
                iconSize: 9.5,
                height: 20,
                horizontalPadding: 5,
                cornerRadius: 10,
                baseAlpha: 0.12,
                hoverAlpha: 0.24,
                borderAlpha: 0.18,
                toolTip: "30분 뒤 다시 알림",
                onTap: { [weak self] in
                    guard let self, !self.isClosing else { return }
                    self.onSnoozeRequested?(self)
                }
            )
            let closeButton = PillActionButton(
                leadingSymbol: "xmark",
                iconSize: 11,
                height: 24,
                horizontalPadding: 6,
                cornerRadius: 12,
                baseAlpha: 0.20,
                hoverAlpha: 0.34,
                borderAlpha: 0.24,
                toolTip: "배너 닫기 · 좌우로 쓸거나 드래그",
                onTap: { [weak self] in
                    guard let self, !self.isClosing else { return }
                    self.onDismissRequested?(self)
                }
            )

            let countBox = NSView()
            countBox.translatesAutoresizingMaskIntoConstraints = false
            countBox.wantsLayer = true
            countBox.layer?.cornerRadius = 5
            let countLbl = NSTextField(labelWithString: "")
            countLbl.translatesAutoresizingMaskIntoConstraints = false
            countLbl.setContentHuggingPriority(.required, for: .horizontal)
            countLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            countBox.addSubview(countLbl)
            NSLayoutConstraint.activate([
                countLbl.leadingAnchor.constraint(equalTo: countBox.leadingAnchor, constant: 5),
                countLbl.trailingAnchor.constraint(equalTo: countBox.trailingAnchor, constant: -5),
                countLbl.topAnchor.constraint(equalTo: countBox.topAnchor, constant: 1.5),
                countLbl.bottomAnchor.constraint(equalTo: countBox.bottomAnchor, constant: -1.5),
            ])
            countBox.setContentHuggingPriority(.required, for: .horizontal)
            countBox.setContentCompressionResistancePriority(.required, for: .horizontal)
            countBox.setAccessibilityElement(false)
            countLbl.setAccessibilityElement(false)

            let arrow = NSImageView()
            arrow.setAccessibilityElement(false)
            arrow.imageScaling = .scaleProportionallyDown
            arrow.widthAnchor.constraint(equalToConstant: 12).isActive = true
            chevron = arrow
            let headerRow = NSStackView(views: [badgeBox, threadBadgeBox, titleLabel, countBox, arrow, timeLabel, bannerCopyButton, bannerSnoozeButton, closeButton])
            headerRow.orientation = .horizontal
            headerRow.alignment = .centerY
            headerRow.distribution = .fill
            headerRow.spacing = 6
            headerRow.detachesHiddenViews = true

            let headerMetaRow = NSStackView()
            headerMetaRow.orientation = .horizontal
            headerMetaRow.alignment = .centerY
            headerMetaRow.distribution = .fill
            headerMetaRow.spacing = 5
            headerMetaRow.detachesHiddenViews = true
            headerMetaRow.isHidden = true

            let headerStack = NSStackView(views: [headerRow, headerMetaRow])
            headerStack.orientation = .vertical
            headerStack.alignment = .leading
            headerStack.spacing = 4
            headerStack.detachesHiddenViews = true
            cardView.expansionHeader = headerStack

            let subtitleLabel = NSTextField(labelWithString: "")
            subtitleLabel.textColor = BoardColors.textWhite(alpha: 0.68)
            subtitleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.maximumNumberOfLines = 1
            subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let bodyLabel = NSTextField(wrappingLabelWithString: "")
            bodyLabel.usesSingleLineMode = false
            Self.configureLineLimitedLabel(bodyLabel, maxLines: 3)
            bodyLabel.isSelectable = false
            bodyLabel.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

            let attBox = ClickableAttachmentBox(isPrimary: true)
            attBox.layer?.cornerRadius = 6
            let bar = NSView()
            bar.translatesAutoresizingMaskIntoConstraints = false
            bar.wantsLayer = true
            attBox.addSubview(bar)

            let attTitleLbl = NSTextField(labelWithString: "")
            attTitleLbl.lineBreakMode = .byTruncatingTail
            attTitleLbl.maximumNumberOfLines = 1
            attTitleLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let attTextLbl = NSTextField(wrappingLabelWithString: "")
            attTextLbl.usesSingleLineMode = false
            Self.configureLineLimitedLabel(attTextLbl, maxLines: 2)
            attTextLbl.isSelectable = false
            attTextLbl.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

            let attStack = NSStackView(views: [attTitleLbl, attTextLbl])
            attStack.translatesAutoresizingMaskIntoConstraints = false
            attStack.orientation = .vertical
            attStack.alignment = .leading
            attStack.spacing = 2
            attStack.detachesHiddenViews = true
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

                attTitleLbl.widthAnchor.constraint(equalTo: attStack.widthAnchor),
                attTextLbl.widthAnchor.constraint(equalTo: attStack.widthAnchor),
            ])

            let mediaPreview = BannerMediaPreviewView()
            mediaPreview.imageScaling = .scaleProportionallyDown
            mediaPreview.isHidden = true
            mediaPreview.setAccessibilityElement(false)
            mediaPreview.setContentHuggingPriority(.required, for: .horizontal)
            mediaPreview.setContentHuggingPriority(.required, for: .vertical)
            mediaPreview.setContentCompressionResistancePriority(.required, for: .horizontal)
            mediaPreview.setContentCompressionResistancePriority(.required, for: .vertical)

            let context = NSTextField(labelWithString: "")
            context.maximumNumberOfLines = 1
            context.lineBreakMode = .byTruncatingTail
            context.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            contextLabel = context
            let summary = BannerSummaryView(frame: .zero)
            collapsedSummary = summary
            let textStack = NSStackView(views: [headerStack, subtitleLabel, context, summary, bodyLabel, mediaPreview, attBox])
            textColumn = textStack
            textStack.translatesAutoresizingMaskIntoConstraints = false
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = Self.textStackSpacing
            textStack.detachesHiddenViews = true
            contentHost.addSubview(textStack)

            let pTrack = BannerProgressTrackView()
            pTrack.translatesAutoresizingMaskIntoConstraints = false
            pTrack.layer?.backgroundColor = BoardColors.textWhite(alpha: 0.08).cgColor
            contentHost.addSubview(pTrack)
            self.progressTrackView = pTrack
            self.progressFillView = pTrack.fillView

            let leading = textStack.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: textLeadingInset)
            textColumnLeading = leading
            NSLayoutConstraint.activate([
                iconView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: Self.sideInset),
                iconView.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 14),
                iconView.widthAnchor.constraint(equalToConstant: Self.appIconSize),
                iconView.heightAnchor.constraint(equalToConstant: Self.appIconSize),

                leading,
                textStack.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -Self.sideInset),
                textStack.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: Self.textTopInset),
                textStack.bottomAnchor.constraint(lessThanOrEqualTo: contentHost.bottomAnchor, constant: -Self.textBottomInset),
                headerStack.widthAnchor.constraint(equalTo: textStack.widthAnchor),
                headerRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor),
                headerMetaRow.widthAnchor.constraint(lessThanOrEqualTo: headerStack.widthAnchor),
                subtitleLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
                context.widthAnchor.constraint(equalTo: textStack.widthAnchor),
                summary.widthAnchor.constraint(equalTo: textStack.widthAnchor),
                bodyLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
                attBox.widthAnchor.constraint(equalTo: textStack.widthAnchor),

                pTrack.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 12),
                pTrack.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -12),
                pTrack.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: -1),
                pTrack.heightAnchor.constraint(equalToConstant: 2.5),
            ])

            self.copyButton = bannerCopyButton
            self.persistentCountBox = countBox
            self.persistentCountLabel = countLbl
            self.persistentHeaderRow = headerRow
            self.persistentHeaderMetaRow = headerMetaRow
            self.persistentHeaderStack = headerStack
            self.persistentSnoozeButton = bannerSnoozeButton
            self.persistentCloseButton = closeButton
            self.persistentBadgeBox = badgeBox
            self.persistentBadgeLabel = badgeLbl
            self.persistentThreadBadgeBox = threadBadgeBox
            self.persistentThreadBadgeLabel = threadBadgeLbl
            self.persistentTitleLabel = titleLabel
            self.persistentTimeLabel = timeLabel
            self.persistentSubtitleLabel = subtitleLabel
            self.persistentBodyLabel = bodyLabel
            self.persistentMediaPreview = mediaPreview
            self.persistentAttBox = attBox
            self.persistentAttBar = bar
            self.persistentAttTitleLabel = attTitleLbl
            self.persistentAttTextLabel = attTextLbl
        }

        if isNativeGlass {
            if motionInput.increaseContrast {
                container.wantsLayer = true
                container.layer?.cornerRadius = 16
                container.layer?.cornerCurve = .continuous
                let borderColor: NSColor
                switch notification.priority {
                case .mention: borderColor = NSColor.systemOrange.withAlphaComponent(0.92)
                case .dm: borderColor = NSColor.systemBlue.withAlphaComponent(0.90)
                case .group, .bot: borderColor = BoardColors.textWhite(alpha: 0.44)
                }
                container.layer?.borderWidth = 1.4
                container.layer?.borderColor = borderColor.cgColor
            } else {
                container.layer?.borderWidth = 0
                container.layer?.borderColor = nil
            }
        } else {
            switch notification.priority {
            case .mention:
                container.layer?.borderWidth = 1.6
                container.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.85).cgColor
            case .dm:
                container.layer?.borderWidth = 1.4
                container.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.82).cgColor
            case .group, .bot:
                container.layer?.borderWidth = 1.0
                container.layer?.borderColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.36 : 0.22).cgColor
            }
        }

        chevron?.isHidden = !canExpand
        chevron?.image = canExpand ? NSImage(systemSymbolName: isExpanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil) : nil
        persistentHeaderRow?.spacing = canExpand ? 3 : 6
        let threadParts = notification.threadComponents
        if let titleLabel = persistentTitleLabel {
            titleLabel.stringValue = ChannelTitleFormatter.displayTitle(threadParts?.parentRoom ?? notification.title)
            titleLabel.font = NSFont.systemFont(ofSize: round(14 * mult), weight: .semibold)
        }
        if let countBox = persistentCountBox, let countLbl = persistentCountLabel {
            if messageCount > 1 {
                countBox.isHidden = false
                countBox.layer?.backgroundColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.34 : 0.18).cgColor
                countLbl.stringValue = "\(messageCount)건"
                countLbl.font = NSFont.monospacedDigitSystemFont(ofSize: round(10 * mult), weight: .bold)
                countLbl.textColor = BoardColors.textPrimary
            } else {
                countBox.isHidden = true
            }
        }
        updateHeaderTimestamp(for: notification)
        if let timeLabel = persistentTimeLabel {
            timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: round(11 * mult), weight: .regular)
            timeLabel.textColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.88 : 0.65)
        }
        let copyOffered = !isClosing && !settings.masksNotificationContent
        cardView.onCopy = copyOffered ? { [weak self] in
            self?.copyNotificationPayload(preferAttachmentLink: false) == true
        } : nil
        if let copyButton {
            copyButton.toolTip = notification.attachment?.validLinkURL != nil ? "첨부 링크 복사" : "메시지 복사"
            copyButton.isEnabled = copyOffered
        }
        var actionBtns: [PillActionButton] = []
        if let copyButton { actionBtns.append(copyButton) }
        if let persistentSnoozeButton, let headerRow = persistentHeaderRow {
            if onSnoozeRequested != nil {
                if persistentSnoozeButton.superview !== headerRow {
                    let closeIdx = persistentCloseButton.flatMap { headerRow.arrangedSubviews.firstIndex(of: $0) } ?? headerRow.arrangedSubviews.count
                    headerRow.insertArrangedSubview(persistentSnoozeButton, at: closeIdx)
                }
                persistentSnoozeButton.isHidden = false
                actionBtns.append(persistentSnoozeButton)
            } else if persistentSnoozeButton.superview === headerRow {
                headerRow.removeArrangedSubview(persistentSnoozeButton)
                persistentSnoozeButton.removeFromSuperview()
            }
        }
        if let persistentCloseButton { actionBtns.append(persistentCloseButton) }
        cardView.actionButtons = actionBtns

        if let badgeBox = persistentBadgeBox, let badgeLbl = persistentBadgeLabel {
            if notification.priority.isHighPriority, let badgeText = notification.priority.badgeText {
                badgeBox.isHidden = false
                let tint: NSColor = notification.priority == .mention ? .systemOrange : .systemBlue
                badgeBox.layer?.backgroundColor = tint.withAlphaComponent(motionInput.increaseContrast ? 0.12 : 0.23).cgColor
                badgeLbl.textColor = BoardColors.textPrimary
                badgeLbl.stringValue = badgeText
                badgeLbl.font = NSFont.systemFont(ofSize: round(9.5 * mult), weight: .bold)
            } else {
                badgeBox.isHidden = true
            }
        }
        if let threadBadgeBox = persistentThreadBadgeBox, let threadBadgeLbl = persistentThreadBadgeLabel {
            if notification.isThread {
                threadBadgeBox.isHidden = false
                threadBadgeLbl.font = NSFont.systemFont(ofSize: round(9.5 * mult), weight: .bold)
            } else {
                threadBadgeBox.isHidden = true
            }
        }
        relayoutHeaderRows(spacing: canExpand ? 3 : 6)

        let privacyMasked = settings.masksNotificationContent
        // A coalescing transition can still hold pixels from the previous, unmasked banner.
        if privacyMasked || MotionPolicy.shouldReduceMotion(input: motionInput) {
            contentHost.layer?.removeAnimation(forKey: "coalesceFade")
        }
        if let subtitleLabel = persistentSubtitleLabel {
            if let threadParts {
                subtitleLabel.isHidden = false
                if privacyMasked {
                    subtitleLabel.stringValue = "글타래"
                } else if let subtitle = notification.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !subtitle.isEmpty,
                          subtitle != threadParts.parentRoom,
                          subtitle != (notification.sender ?? "") {
                    subtitleLabel.stringValue = Self.singleLine("글타래 · \(threadParts.threadTopic) (\(subtitle))")
                } else {
                    subtitleLabel.stringValue = Self.singleLine("글타래 · \(threadParts.threadTopic)")
                }
                subtitleLabel.font = NSFont.systemFont(ofSize: round(12 * mult), weight: .medium)
                subtitleLabel.textColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.90 : 0.68)
            } else if !privacyMasked, let subtitle = notification.subtitle, !subtitle.isEmpty {
                subtitleLabel.isHidden = false
                subtitleLabel.stringValue = Self.singleLine(subtitle)
                subtitleLabel.font = NSFont.systemFont(ofSize: round(12 * mult), weight: .medium)
                subtitleLabel.textColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.90 : 0.68)
            } else {
                subtitleLabel.isHidden = true
            }
        }

        let grouped = messageCount > 1
        updateHeaderHelp()
        let mediaSize = grouped ? NSSize(width: textColumnWidth, height: 72) : mediaMaxSize
        persistentMediaPreview?.update(
            data: privacyMasked || isExpanded || compact ? nil : notification.attachment?.previewData,
            maxSize: mediaSize
        )
        let showContext = canExpand && !isExpanded && !compact
        if showContext, let summaryResult {
            collapsedSummary?.configure(summaryResult, width: textColumnWidth, fontScale: mult,
                                        highContrast: motionInput.increaseContrast, maxLines: 2)
            if let spoken = collapsedSummary?.accessibilityLabel() {
                cardView.accessibilitySummary = "\(spoken), \(cardView.accessibilitySummary)"
            }
        } else {
            collapsedSummary?.clear()
        }
        if let context = contextLabel {
            var line = ""
            if showContext && summaryResult == nil {
                let previous = displayMessages.dropLast()
                let media = notification.mediaKind != nil || notification.attachment?.previewData != nil
                let item = media ? previous.last { $0.mediaKind == nil && $0.attachment?.previewData == nil } : previous.last
                if let item {
                    let text = item.annotatedBody.isEmpty ? (item.attachment?.title ?? item.attachment?.text ?? "") : item.oneLineBody
                    line = (item.sender?.isEmpty == false ? "\(item.sender!): " : "") + Self.singleLine(text)
                }
            }
            context.font = .systemFont(ofSize: round(13 * mult), weight: .medium)
            context.textColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 1 : 0.82)
            context.stringValue = line
            context.isHidden = line.isEmpty
            if !line.isEmpty { cardView.accessibilitySummary = "\(line), \(cardView.accessibilitySummary)" }
        }
        persistentMediaPreview?.animates = persistentMediaPreview?.image != nil && !MotionPolicy.shouldReduceMotion(input: motionInput)
        let hasPreview = persistentMediaPreview?.image != nil
        let visibleBody = hasPreview && !notification.isCaptionedPhoto ? "" : notification.cleanBody
        let hasBannerBody = !visibleBody.isEmpty || notification.hasBodyAnnotation
            || ((!grouped || !hasPreview) && !(notification.sender ?? "").isEmpty)
        if let bodyLabel = persistentBodyLabel {
            bodyLabel.maximumNumberOfLines = compact || grouped ? 1 : 3
            if privacyMasked {
                bodyLabel.isHidden = false
                bodyLabel.attributedStringValue = NSAttributedString(
                    string: "새 알림",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: round(13 * mult), weight: .medium),
                        .foregroundColor: BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.92 : 0.78),
                    ]
                )
            } else if hasBannerBody {
                bodyLabel.isHidden = false
                let bodyFont = NSFont.systemFont(ofSize: round(13 * mult), weight: .regular)
                let bodyColor = BoardColors.textWhite(alpha: 0.92)
                let attrBody = NSMutableAttributedString()
                if let sender = notification.sender, !sender.isEmpty {
                    let senderColor = BoardColors.senderColor(priority: notification.priority, isPrimary: true)
                    let senderText = visibleBody.isEmpty && !notification.hasBodyAnnotation ? sender : "\(sender): "
                    attrBody.append(NSAttributedString(string: senderText, attributes: [
                        .font: NSFont.systemFont(ofSize: round(13 * mult), weight: .semibold),
                        .foregroundColor: senderColor,
                    ]))
                }
                let singleLine = bodyLabel.maximumNumberOfLines == 1
                if !visibleBody.isEmpty || notification.hasBodyAnnotation {
                    attrBody.append(mentionBuilder.messageBody(
                        notification, body: visibleBody, layout: singleLine ? .singleLine : .limited,
                        baseFont: bodyFont,
                        baseColor: bodyColor, highContrast: motionInput.increaseContrast
                    ))
                }
                if !singleLine { MentionAttributedTextBuilder.truncatingFirstLine(in: attrBody, of: notification) }
                bodyLabel.attributedStringValue = Self.limitingParagraphs(attrBody, to: bodyLabel.maximumNumberOfLines)
            } else {
                bodyLabel.isHidden = true
            }
        }

        if let attBox = persistentAttBox,
           let bar = persistentAttBar,
           let attTitleLbl = persistentAttTitleLabel,
           let attTextLbl = persistentAttTextLabel {
            if !privacyMasked, let att = notification.attachment, att.hasContent,
               att.title?.isEmpty == false || att.text?.isEmpty == false || att.extraCount > 0 || att.validLinkURL != nil {
                attBox.isHidden = false
                bar.layer?.backgroundColor = BoardColors.doorayAccent(from: att.colorHex).cgColor
                let linkURL = att.validLinkURL
                if let displayAttTitle = BannerPanel.formattedAttachmentTitle(for: att, linkURL: linkURL) {
                    attTitleLbl.isHidden = false
                    let titleFont = NSFont.systemFont(ofSize: round(12 * mult), weight: .semibold)
                    attTitleLbl.attributedStringValue = mentionBuilder.attributedString(
                        text: displayAttTitle,
                        baseFont: titleFont,
                        baseColor: BoardColors.attachmentTitle(isPrimary: true)
                    )
                } else {
                    attTitleLbl.isHidden = true
                }
                if let attText = att.text, !attText.isEmpty {
                    attTextLbl.isHidden = false
                    attTextLbl.maximumNumberOfLines = 2
                    let textFont = NSFont.systemFont(ofSize: round(11.5 * mult), weight: .regular)
                    attTextLbl.attributedStringValue = Self.limitingParagraphs(
                        mentionBuilder.attributedString(
                            text: attText,
                            baseFont: textFont,
                            baseColor: BoardColors.textWhite(alpha: 0.84)
                        ),
                        to: attTextLbl.maximumNumberOfLines
                    )
                } else {
                    attTextLbl.isHidden = true
                }

                var attParts: [String] = []
                if let attTitle = att.title, !attTitle.isEmpty { attParts.append(attTitle) }
                if let attText = att.text, !attText.isEmpty { attParts.append(attText) }
                if linkURL != nil { attParts.append("링크 열기") }
                attBox.accessibilitySummary = attParts.isEmpty ? nil : attParts.joined(separator: ", ")

                collapsedAttachmentURL = linkURL
                if linkURL != nil {
                    cardView.attachmentBoxes.append(attBox)
                }
            } else {
                attBox.isHidden = true
                collapsedAttachmentURL = nil
                attBox.accessibilitySummary = nil
            }
        }

        if privacyMasked {
            persistentAttTitleLabel?.stringValue = ""
            persistentAttTextLabel?.stringValue = ""
        }
        if compact && !privacyMasked, let text = notification.attachment?.text, !text.isEmpty {
            // The presenter already includes the title; retain the description when the box is hidden.
            cardView.accessibilitySummary += ", \(text)"
        }
        if isExpanded || compact {
            persistentSubtitleLabel?.isHidden = true
            persistentAttBox?.isHidden = true
            cardView.attachmentBoxes.removeAll()
            if isExpanded { persistentBodyLabel?.isHidden = true }
        }
        if isExpanded, let textColumn, expansionColumn !== textColumn {
            installExpansion(in: textColumn, card: cardView)
        }
        if isExpanded, let list = messageList, let footer {
            refreshOpenActionTitle()
            cardView.messageList = list
            list.update(messages: displayMessages, width: textColumnWidth, fontScale: mult,
                        calendar: calendar, mentionBuilder: mentionBuilder,
                        reduceMotion: MotionPolicy.shouldReduceMotion(input: motionInput), summary: summaryResult,
                        highContrast: motionInput.increaseContrast)
            listHeight?.isActive = true
            list.isHidden = false
            expandedAttachmentURL = notification.attachment?.validLinkURL
            linkButton?.isHidden = expandedAttachmentURL == nil
            footer.isHidden = false
            cardView.actionButtons.append(contentsOf: footer.arrangedSubviews.filter { !$0.isHidden })
        } else {
            clearExpansion()
        }

        if let pTrack = progressTrackView, let pFill = progressFillView {
            pTrack.isHidden = (settings.toastDuration <= 0)
            let fillColor: NSColor
            switch notification.priority {
            case .mention: fillColor = .systemOrange
            case .dm: fillColor = .systemBlue
            case .group, .bot: fillColor = BoardColors.textWhite(alpha: 0.45)
            }
            pFill.layer?.backgroundColor = fillColor.cgColor
        }

        cardSize.height = measuredCardHeight()
        // Reserve the natural height so restoring a hidden sibling never displaces the list.
        if isSpaceHidden { releasePreview() }
        if stackInset > 0 && layersBehind.isEmpty {
            for _ in 0..<2 {
                let layer = NSView()
                layer.setAccessibilityElement(false)
                layer.wantsLayer = true
                layer.layer?.cornerRadius = 14
                cardView.addSubview(layer, positioned: .below, relativeTo: container)
                layersBehind.append(layer)
            }
        }
        for (index, layer) in layersBehind.enumerated() {
            layer.isHidden = stackInset == 0
            layer.layer?.backgroundColor = NSColor(white: index == 0 ? 0.20 : 0.28, alpha: motionInput.reduceTransparency ? 1 : 0.85).cgColor
            layer.layer?.borderWidth = motionInput.increaseContrast ? 1.5 : 0.5
            layer.layer?.borderColor = BoardColors.textWhite(alpha: motionInput.increaseContrast ? 0.8 : 0.32).cgColor
        }

        if self.contentView !== cardView {
            self.contentView = cardView
        }
    }

    func applyMeasuredFrame(_ target: NSRect, display: Bool) {
        guard let card = persistentCardView, let surface = persistentSurfaceContainer else { return }
        card.layoutSubtreeIfNeeded()
        if frame != target { setFrame(target, display: false) }
        let bounds = card.bounds
        surface.frame = NSRect(x: 0, y: stackInset, width: bounds.width, height: bounds.height - stackInset)
        for (index, layer) in layersBehind.enumerated() {
            let offset = CGFloat(2 - index) * 4
            layer.frame = NSRect(x: offset, y: stackInset - offset, width: bounds.width - 2 * offset, height: 34)
        }
        if display { displayIfNeeded() }
    }

    private var roomOpening: CardRoomOpening {
        cardRoomOpening?(notification.id)
            ?? CardRoomOpening(click: settings.useDeepLinkOnCardClick, optionClick: !settings.useDeepLinkOnCardClick)
    }

    func refreshOpenActionTitle() {
        guard isExpanded, let openButton else { return }
        let title = BannerCardView.openActionTitle(for: roomOpening)
        guard openButton.title != title else { return }
        openButton.setTitle(title, toolTip: title)
        messageList?.toolTip = "클릭하여 \(title)"
    }

    private func installExpansion(in stack: NSStackView, card: BannerCardView) {
        expansionColumn = stack
        let list = messageList ?? BannerMessageListView(frame: .zero)
        list.card = card
        list.isHidden = false
        messageList = list
        list.removeFromSuperview()
        stack.addArrangedSubview(list)
        listHeight?.isActive = false
        listHeight = list.heightAnchor.constraint(equalToConstant: 96)
        list.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        if let footer {
            linkButton?.cancelPress()
            stack.addArrangedSubview(footer)
            return
        }

        let collapse = PillActionButton(title: "접기", leadingSymbol: "chevron.up", toolTip: "메시지 접기") { [weak self] in
            self?.toggleExpansion()
        }
        let open = PillActionButton(trailingSymbol: "arrow.up.right") { [weak card] in
            card?.onActivate?(false)
        }
        open.makePointerTap = { [weak self, weak card] in
            let opening = self?.roomOpening
            return { [weak self, weak card] flags in
                let optionPressed = flags.contains(.option)
                guard let self, self.isExpanded,
                      opening?.matches(self.roomOpening, optionPressed: optionPressed) == true else { return }
                card?.onActivate?(optionPressed)
            }
        }
        openButton = open
        let link = PillActionButton(leadingSymbol: "link", toolTip: "첨부 링크 열기") { [weak self] in
            guard let self, let url = self.expandedAttachmentURL else { return }
            self.onOpenAttachmentLinkRequested?(self, url)
        }
        linkButton = link
        let actions = NSStackView(views: [collapse, open, link])
        actions.detachesHiddenViews = true
        footer = actions
        stack.addArrangedSubview(actions)
    }

    /// Dooray thread titles carry the root message, often multi-line; header labels must stay one line or
    /// their required vertical compression resistance grows the window past `cardSize` into the next banner.
    private static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// A truncating line break mode turns cell wrapping off, which makes the label ignore `maximumNumberOfLines`
    /// and size to every line; word wrapping plus a truncated last line keeps soft wraps within the limit.
    private static func configureLineLimitedLabel(_ label: NSTextField, maxLines: Int) {
        label.lineBreakMode = .byWordWrapping
        label.cell?.truncatesLastVisibleLine = true
        label.maximumNumberOfLines = maxLines
    }

    /// `maximumNumberOfLines` does not cap hard line breaks in NSTextField's intrinsic height, so drop
    /// paragraphs that could never be visible and mark the cut with an ellipsis.
    private static func limitingParagraphs(_ text: NSAttributedString, to maxLines: Int) -> NSAttributedString {
        let string = text.string as NSString
        var paragraphEnds: [Int] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: [.byParagraphs, .substringNotRequired]) { _, range, _, stop in
            paragraphEnds.append(NSMaxRange(range))
            if paragraphEnds.count > maxLines { stop.pointee = true }
        }
        guard maxLines > 0, paragraphEnds.count > maxLines else { return text }
        let keptLength = paragraphEnds[maxLines - 1]
        let limited = NSMutableAttributedString(attributedString: text.attributedSubstring(from: NSRange(location: 0, length: keptLength)))
        let ellipsisAttributes = keptLength > 0 ? text.attributes(at: keptLength - 1, effectiveRange: nil) : [:]
        limited.append(NSAttributedString(string: "…", attributes: ellipsisAttributes))
        return limited
    }

    /// Height from the configured views' own line metrics, so the window never needs to grow to fit them.
    private func measuredCardHeight() -> CGFloat {
        if isExpanded, let list = messageList {
            let chrome = expandedChrome
            let limit = min(expansionLimit, 480 * max(1, CGFloat(settings.fontScaleMultiplier)))
            let viewport = max(0, min(limit - chrome, max(96, ceil(list.contentHeight))))
            listHeight?.constant = viewport
            return chrome + viewport
        }
        var rows: [CGFloat] = []
        if let headerContainer = persistentHeaderStack ?? persistentHeaderRow {
            rows.append(headerContainer.fittingSize.height)
        }
        if let subtitle = persistentSubtitleLabel, !subtitle.isHidden {
            rows.append(subtitle.intrinsicContentSize.height)
        }
        if let contextLabel, !contextLabel.isHidden {
            rows.append(contextLabel.intrinsicContentSize.height)
        }
        if let collapsedSummary, !collapsedSummary.isHidden { rows.append(collapsedSummary.intrinsicContentSize.height) }
        if let body = persistentBodyLabel, !body.isHidden {
            body.preferredMaxLayoutWidth = textColumnWidth
            rows.append(body.intrinsicContentSize.height)
        }
        let preview = persistentMediaPreview.flatMap { $0.isHidden ? nil : $0 }
        if let preview { rows.append(preview.intrinsicContentSize.height) }
        if let attBox = persistentAttBox, !attBox.isHidden {
            // attStack sits 3pt bar + 8pt + 8pt inside the column.
            persistentAttTextLabel?.preferredMaxLayoutWidth = textColumnWidth - 19
            persistentAttTitleLabel?.preferredMaxLayoutWidth = textColumnWidth - 19
            rows.append(attBox.fittingSize.height)
        }
        let stackHeight = rows.reduce(0) { $0 + ceil($1) } + Self.textStackSpacing * CGFloat(max(0, rows.count - 1))
        var contentHeight = Self.textTopInset + stackHeight + Self.textBottomInset
        let scaledMax = ceil(Self.maxCardHeight * max(1.0, CGFloat(settings.fontScaleMultiplier)))
        let limit = scaledMax - stackInset
        if contentHeight > limit, let summaryResult, let view = collapsedSummary, !view.isHidden {
            let before = ceil(view.intrinsicContentSize.height)
            view.configure(summaryResult, width: textColumnWidth, fontScale: CGFloat(settings.fontScaleMultiplier),
                           highContrast: motionInputProvider().increaseContrast, maxLines: 1)
            contentHeight -= before - ceil(view.intrinsicContentSize.height)
        }
        if contentHeight > limit, let box = persistentAttBox, !box.isHidden,
           let detail = persistentAttTextLabel, !detail.isHidden {
            let before = ceil(box.fittingSize.height)
            detail.maximumNumberOfLines = 1
            detail.attributedStringValue = Self.limitingParagraphs(detail.attributedStringValue, to: 1)
            contentHeight -= before - ceil(box.fittingSize.height)
        }
        if contentHeight > limit, let preview {
            let height = ceil(preview.intrinsicContentSize.height)
            let reduced = max(1, height - (contentHeight - limit))
            preview.update(data: notification.attachment?.previewData,
                           maxSize: NSSize(width: textColumnWidth, height: reduced))
            contentHeight -= height - ceil(preview.intrinsicContentSize.height)
        }
        return min(max(contentHeight, Self.minCardHeight), limit) + stackInset
    }

    private var hasPresentedContent: Bool {
        !isClosing && !isOrderedOut && !isSpaceHidden && !awaitingPresentation && !groupedNotifications.isEmpty
            && persistentCardView?.window === self
    }

    private var canCopyContent: Bool { hasPresentedContent && !settings.masksNotificationContent }

    @discardableResult
    private func copyNotificationPayload(preferAttachmentLink: Bool = true) -> Bool {
        guard canCopyContent else { return false }
        let link = preferAttachmentLink ? notification.attachment?.validLinkURL : nil
        let payload = link?.absoluteString ?? MessageCopy.text(for: notification, conversationTitle: notification.title)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(payload, forType: .string)
        applyCopyFeedback()
        return true
    }

    private func applyCopyFeedback() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
        copyFeedbackWorkItem.cancel()
        let animated = !MotionPolicy.shouldReduceMotion(input: motionInputProvider())
        copyButton?.setLeadingSymbol("checkmark", animated: animated)
        let restore = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.copyFeedbackWorkItem.cancel()
                let restoreAnimated = !MotionPolicy.shouldReduceMotion(input: self.motionInputProvider())
                self.copyButton?.setLeadingSymbol("doc.on.doc", animated: restoreAnimated)
            }
        }
        copyFeedbackWorkItem.replace(with: restore)
        DispatchQueue.main.asyncAfter(deadline: .now() + copyFeedbackDuration, execute: restore)
    }

    private func handleHoverChanged(_ hovered: Bool) {
        if !hovered && (isContextMenuOpen || navigating) {
            return
        }
        isHovered = hovered
        syncPauseState()
    }

    private var dismissPaused: Bool {
        isHovered || isContextMenuOpen || navigating || isExpanded || isSpaceHidden || isClosing
            || awaitingPresentation || isDisplaySleeping
    }

    private var elapsedDismissTime: TimeInterval {
        guard let started = dismissStartedAt else { return 0 }
        return uptimeProvider() - started
    }

    private func captureRemainingDismissTime() {
        guard dismissStartedAt != nil, totalDismissDuration > 0 else { return }
        remainingDismissDuration = max(0, remainingDismissDuration - elapsedDismissTime)
        pausedProgressFraction = min(1, remainingDismissDuration / totalDismissDuration)
    }

    private func syncPauseState() {
        if dismissPaused {
            captureRemainingDismissTime()
            cancelDismissTimer()
        } else if totalDismissDuration > 0 && !isClosing {
            startResumedDismiss(after: remainingDismissDuration, fromFraction: pausedProgressFraction)
        }
    }

    // MARK: - Context Menu (Board Parity)

    private func relayoutHeaderRows(spacing: CGFloat) {
        guard let headerRow = persistentHeaderRow,
              let metaRow = persistentHeaderMetaRow,
              let titleLabel = persistentTitleLabel else { return }
        let leadingMeta: [NSView] = [persistentBadgeBox, persistentThreadBadgeBox].compactMap { $0 }
        let trailingMeta: [NSView] = [persistentCountBox, chevron, persistentTimeLabel].compactMap { $0 }
        let allMeta = leadingMeta + trailingMeta
        let actionControls: [NSView] = [
            copyButton,
            onSnoozeRequested != nil ? persistentSnoozeButton : nil,
            persistentCloseButton,
        ].compactMap { $0 }

        var fixedWidth: CGFloat = 0
        var visibleFixedCount = 0
        for view in allMeta + actionControls where !view.isHidden {
            fixedWidth += ceil(view.fittingSize.width)
            visibleFixedCount += 1
        }
        let totalSpacing = spacing * CGFloat(visibleFixedCount)
        let minTitleWidth: CGFloat = 64
        let shouldSplit = (fixedWidth + totalSpacing + minTitleWidth) > textColumnWidth

        if shouldSplit {
            for view in allMeta where view.superview !== metaRow {
                if view.superview === headerRow { headerRow.removeArrangedSubview(view) }
                metaRow.addArrangedSubview(view)
            }
            for (index, view) in allMeta.enumerated()
            where index >= metaRow.arrangedSubviews.count || metaRow.arrangedSubviews[index] !== view {
                metaRow.removeArrangedSubview(view)
                metaRow.insertArrangedSubview(view, at: min(index, metaRow.arrangedSubviews.count))
            }
            metaRow.isHidden = allMeta.allSatisfy(\.isHidden)
        } else {
            metaRow.isHidden = true
            for view in leadingMeta {
                if view.superview === metaRow { metaRow.removeArrangedSubview(view) }
                if view.superview !== headerRow {
                    let titleIndex = headerRow.arrangedSubviews.firstIndex(of: titleLabel) ?? 0
                    headerRow.insertArrangedSubview(view, at: titleIndex)
                }
            }
            for view in trailingMeta.reversed() {
                if view.superview === metaRow { metaRow.removeArrangedSubview(view) }
                if view.superview !== headerRow {
                    let titleIndex = headerRow.arrangedSubviews.firstIndex(of: titleLabel) ?? 0
                    headerRow.insertArrangedSubview(view, at: min(titleIndex + 1, headerRow.arrangedSubviews.count))
                }
            }
            let expectedOrder = leadingMeta + [titleLabel] + trailingMeta
            for (index, view) in expectedOrder.enumerated()
            where index >= headerRow.arrangedSubviews.count || headerRow.arrangedSubviews[index] !== view {
                headerRow.removeArrangedSubview(view)
                headerRow.insertArrangedSubview(view, at: min(index, headerRow.arrangedSubviews.count))
            }
        }
    }

    private func updateHeaderHelp() {
        let toggle = canExpand ? (isExpanded ? "클릭하여 접기" : "클릭하여 펼치기") : nil
        let hide = onHideBannerStackRequested == nil ? nil : "배너를 위로 쓸거나 끌어 새 알림까지 모두 가리기"
        (persistentHeaderStack ?? persistentHeaderRow)?.toolTip = [toggle, hide].compactMap { $0 }.joined(separator: " · ")
    }

    private var vipActionTitle: String {
        VIPActionLabel.title(for: notification, settings: settings)
    }

    private func makeRoomRuleAccessibilityActions() -> [NSAccessibilityCustomAction] {
        guard hasPresentedContent, let selection = RoomRuleSelection(for: notification, using: resolveRoomRuleTarget) else { return [] }
        var actions: [NSAccessibilityCustomAction] = []
        if onToggleVIPRequested != nil {
            let actionTitle = vipActionTitle
            actions.append(NSAccessibilityCustomAction(name: actionTitle) { [weak self] in
                self?.toggleContextualVIP(selection, label: actionTitle) == true
            })
        }
        if onMuteChannelRequested != nil {
            actions.append(NSAccessibilityCustomAction(name: RoomRuleSelection.muteTitle(isThread: notification.isThread)) { [weak self] in
                self?.performRoomMute(selection) == true
            })
        }
        return actions
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let opening = roomOpening
        let openItem = NSMenuItem(
            title: BannerCardView.openActionTitle(for: opening), action: #selector(contextOpenBanner(_:)), keyEquivalent: ""
        )
        openItem.target = self
        openItem.representedObject = opening
        menu.addItem(openItem)

        func addCopyItem(_ title: String, action: Selector) {
            let item = NSMenuItem(title: title, action: canCopyContent ? action : nil, keyEquivalent: "")
            item.target = self
            item.isEnabled = canCopyContent
            menu.addItem(item)
        }

        addCopyItem("메시지 복사", action: #selector(contextCopyPayload))
        let mergedCount = coalescedMessageCount
        if mergedCount > 1 {
            addCopyItem("묶인 메시지 모두 복사 (\(mergedCount)건)", action: #selector(contextCopyCoalescedConversation))
        }
        if notification.attachment?.validLinkURL != nil {
            addCopyItem("첨부 링크 복사", action: #selector(contextCopyAttachmentLink))
        }

        let selection = RoomRuleSelection(for: notification, using: resolveRoomRuleTarget)
        if onToggleVIPRequested != nil, let selection {
            let vipItem = NSMenuItem(
                title: vipActionTitle,
                action: #selector(contextToggleVIP(_:)),
                keyEquivalent: ""
            )
            vipItem.target = self
            vipItem.representedObject = selection
            menu.addItem(vipItem)
        }

        if onSnoozeScheduleRequested != nil || onSnoozeRequested != nil {
            let snoozeRoot = NSMenuItem(title: "나중에 다시 보기", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            let presets: [(String, TimeInterval)] = [
                ("15분 뒤 다시 알림", 15 * 60),
                ("30분 뒤 다시 알림", 30 * 60),
                ("1시간 뒤 다시 알림", 60 * 60),
                ("3시간 뒤 다시 알림", 3 * 60 * 60),
            ]
            for (title, sec) in presets {
                let item = NSMenuItem(title: title, action: #selector(contextSnoozeScheduleSelected(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = SnoozeSchedule.after(sec)
                sub.addItem(item)
            }
            let contextual = snoozeOptionsProvider()
            if !contextual.isEmpty {
                sub.addItem(.separator())
                for entry in contextual {
                    let item = NSMenuItem(title: entry.title, action: #selector(contextSnoozeScheduleSelected(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = SnoozeSchedule.at(entry.wakeAt)
                    sub.addItem(item)
                }
            }
            snoozeRoot.submenu = sub
            menu.addItem(snoozeRoot)
        }

        if let selection, onMuteChannelRequested != nil {
            let muteItem = NSMenuItem(
                title: RoomRuleSelection.muteTitle(isThread: notification.isThread),
                action: #selector(contextMuteChannel(_:)),
                keyEquivalent: ""
            )
            muteItem.target = self
            muteItem.representedObject = selection
            menu.addItem(muteItem)
        }

        if let selection, onMuteChannelTemporarilyRequested != nil {
            let muteRoot = NSMenuItem(
                title: RoomRuleSelection.muteTitle(isThread: notification.isThread, temporarily: true),
                action: nil,
                keyEquivalent: ""
            )
            let muteSub = NSMenu()
            let mute1h = NSMenuItem(title: "1시간 동안 알림 끄기", action: #selector(contextMute1Hour(_:)), keyEquivalent: "")
            mute1h.target = self
            mute1h.representedObject = selection
            muteSub.addItem(mute1h)

            let mute8h = NSMenuItem(title: "오늘 하루 알림 끄기 (8시간)", action: #selector(contextMuteToday(_:)), keyEquivalent: "")
            mute8h.target = self
            mute8h.representedObject = selection
            muteSub.addItem(mute8h)

            muteRoot.submenu = muteSub
            menu.addItem(muteRoot)
        }

        menu.addItem(.separator())

        if onHideBannerStackRequested != nil {
            let hide = NSMenuItem(title: "새 알림까지 모두 가리기", action: #selector(contextHideBannerStack), keyEquivalent: "")
            hide.target = self
            menu.addItem(hide)
        }
        let dismissItem = NSMenuItem(title: "배너 닫기", action: #selector(contextDismissBanner), keyEquivalent: "")
        dismissItem.target = self
        menu.addItem(dismissItem)
        return menu
    }

    private func showContextMenu(at pt: NSPoint, in view: NSView) {
        guard !isClosing else { return }
        isContextMenuOpen = true
        handleHoverChanged(true)
        let menu = buildContextMenu()
        trackingContextMenu = menu
        menu.popUp(positioning: nil, at: pt, in: view)
        trackingContextMenu = nil
        isContextMenuOpen = false
        guard !isClosing else { return }
        syncHoverFromCursor()
    }

    @objc private func contextOpenBanner(_ sender: NSMenuItem) {
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        guard !isClosing, let opening = sender.representedObject as? CardRoomOpening,
              opening.matches(roomOpening, optionPressed: optionPressed) else { return }
        logger?.log("activate", "bannerOpenRequested", fields: ["input": "contextMenu"])
        onActivateRequested?(self, optionPressed)
    }

    @objc private func contextCopyPayload() {
        copyNotificationPayload(preferAttachmentLink: false)
    }

    @objc private func contextCopyCoalescedConversation() {
        guard canCopyContent else { return }
        let text = MessageCopy.conversation(displayMessages, title: notification.title, calendar: calendar)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        applyCopyFeedback()
    }

    @objc private func contextCopyAttachmentLink() {
        guard canCopyContent, let url = notification.attachment?.validLinkURL else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.absoluteString, forType: .string)
    }

    @discardableResult
    private func toggleContextualVIP(_ selection: RoomRuleSelection, label: String) -> Bool {
        guard let target = validatedRoomRuleTarget(selection), vipActionTitle == label,
              let toggle = onToggleVIPRequested else { return false }
        toggle(self, target)
        return true
    }

    @objc private func contextToggleVIP(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? RoomRuleSelection else { return }
        toggleContextualVIP(selection, label: sender.title)
    }

    @objc private func contextSnoozeScheduleSelected(_ sender: NSMenuItem) {
        guard !isClosing, let schedule = sender.representedObject as? SnoozeSchedule,
              schedule.wakeDate(relativeTo: nowProvider()) != nil else { return }
        if let onSnoozeScheduleRequested {
            onSnoozeScheduleRequested(self, schedule)
        } else if schedule == .after(30 * 60) {
            onSnoozeRequested?(self)
        }
    }

    private func validatedRoomRuleTarget(_ selection: RoomRuleSelection?) -> RoomRuleTarget? {
        guard hasPresentedContent else { return nil }
        return selection?.validatedTarget(for: notification, using: resolveRoomRuleTarget)
    }

    @discardableResult
    private func performRoomMute(_ selection: RoomRuleSelection?) -> Bool {
        guard let target = validatedRoomRuleTarget(selection), let mute = onMuteChannelRequested else { return false }
        mute(self, target)
        return true
    }

    @objc private func contextMuteChannel(_ sender: NSMenuItem) {
        performRoomMute(sender.representedObject as? RoomRuleSelection)
    }

    @objc private func contextMute1Hour(_ sender: NSMenuItem) {
        guard let target = validatedRoomRuleTarget(sender.representedObject as? RoomRuleSelection) else { return }
        onMuteChannelTemporarilyRequested?(self, target, 3600)
    }

    @objc private func contextMuteToday(_ sender: NSMenuItem) {
        guard let target = validatedRoomRuleTarget(sender.representedObject as? RoomRuleSelection) else { return }
        onMuteChannelTemporarilyRequested?(self, target, 8 * 3600)
    }

    @objc private func contextHideBannerStack() {
        guard !isClosing else { return }
        onHideBannerStackRequested?()
    }

    @objc private func contextDismissBanner() {
        guard !isClosing else { return }
        onDismissRequested?(self)
    }
}
