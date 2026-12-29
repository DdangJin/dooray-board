import AppKit
import DoorayBoardCore
import Foundation

// MARK: - Positioning & View-Model State

public enum QuickControlLayout {
    public static let defaultPanelWidth: CGFloat = 352

    public static func panelFrame(
        anchorRect: NSRect,
        panelSize: NSSize,
        visibleFrame: NSRect
    ) -> NSRect {
        let inset = visibleFrame.insetBy(dx: 8, dy: 8)
        let safe = (inset.width > 40 && inset.height > 40) ? inset : visibleFrame

        let rawX = anchorRect.maxX - panelSize.width
        let minX = safe.minX
        let maxX = max(minX, safe.maxX - panelSize.width)
        let clampedX = min(maxX, max(minX, rawX))

        let belowY = anchorRect.minY - panelSize.height - 6
        let aboveY = anchorRect.maxY + 6
        let minY = safe.minY
        let maxY = max(minY, safe.maxY - panelSize.height)
        let preferredY = belowY < minY && aboveY <= maxY ? aboveY : belowY
        let clampedY = min(maxY, max(minY, preferredY))

        return NSRect(x: clampedX, y: clampedY, width: panelSize.width, height: panelSize.height)
    }
}

public struct QuickControlState: Sendable {
    public var settings: SettingsSnapshot
    public var connectionStatus: ServerConnectionStatus
    public var displays: [DisplayDescriptor]
    public var resolvedDisplay: DisplayDescriptor?
    var canResetBoardWindowFrame: Bool { settings.boardPlacement == .window && resolvedDisplay != nil }
    public var targetDisplayName: String
    public var highPriorityItems: [HighPriorityMenuItem]
    private let totalHighPriorityRoomCount: Int?
    var highPriorityRoomCount: Int { totalHighPriorityRoomCount ?? highPriorityItems.count }
    public var recentItems: [RecentNotificationMenuItem]
    var bannerReplayAllCount = 0
    public var dismissedHistory: [ChannelCard]
    public var snoozedCards: [SnoozedCard]
    public var recentTitles: [String]
    var recentTitleRuleSources: [String: BoardEngine.RoomMuteSource] = [:]
    var settingsThreadParents: [String: String] = [:]
    var mutedConversationTitles: [String: String] = [:]
    public var visibleCount: Int
    public var pausedArrivalCount: Int
    public var pausedCatchUpSummary: String?
    public var hasPinnedCards: Bool
    public var hasUnpinnedCards: Bool
    public var isSummarizerAvailable: Bool
    public var summarizerAvailability: SummarizerAvailability
    public var updateStatus: AppUpdateStatus
    var restartableInstalledUpdate: AppUpdateInstallResult?
    var isFocusAccessDenied = false
    public var loginItemState: LoginItemMenuState?
    public var appVersion: String
    public var now: Date
    public var calendar: Calendar

    public init(
        settings: SettingsSnapshot,
        connectionStatus: ServerConnectionStatus,
        displays: [DisplayDescriptor],
        resolvedDisplay: DisplayDescriptor?,
        targetDisplayName: String,
        highPriorityItems: [HighPriorityMenuItem],
        totalHighPriorityRoomCount: Int? = nil,
        recentItems: [RecentNotificationMenuItem],
        dismissedHistory: [ChannelCard],
        snoozedCards: [SnoozedCard],
        recentTitles: [String],
        visibleCount: Int,
        pausedArrivalCount: Int = 0,
        pausedCatchUpSummary: String? = nil,
        hasPinnedCards: Bool,
        hasUnpinnedCards: Bool,
        isSummarizerAvailable: Bool,
        summarizerAvailability: SummarizerAvailability? = nil,
        updateStatus: AppUpdateStatus,
        loginItemState: LoginItemMenuState?,
        appVersion: String,
        now: Date,
        calendar: Calendar
    ) {
        self.settings = settings
        self.connectionStatus = connectionStatus
        self.displays = displays
        self.resolvedDisplay = resolvedDisplay
        self.targetDisplayName = targetDisplayName
        self.highPriorityItems = highPriorityItems
        self.totalHighPriorityRoomCount = totalHighPriorityRoomCount
        self.recentItems = recentItems
        self.dismissedHistory = dismissedHistory
        self.snoozedCards = snoozedCards
        self.recentTitles = recentTitles
        self.visibleCount = visibleCount
        self.pausedArrivalCount = pausedArrivalCount
        self.pausedCatchUpSummary = pausedCatchUpSummary
        self.hasPinnedCards = hasPinnedCards
        self.hasUnpinnedCards = hasUnpinnedCards
        self.isSummarizerAvailable = isSummarizerAvailable
        self.summarizerAvailability = summarizerAvailability ?? (isSummarizerAvailable ? .available : .unsupportedOS)
        self.updateStatus = updateStatus
        self.loginItemState = loginItemState
        self.appVersion = appVersion
        self.now = now
        self.calendar = calendar
    }
}

package enum QuickControlShortcut: Hashable {
    case important(UUID)
    case recent(UUID)
}

@MainActor
public struct QuickControlCallbacks {
    public var onTogglePause: () -> Void = {}
    public var onResumePause: () -> Void = {}
    public var onSnoozeMinutes: (Int) -> Void = { _ in }
    public var onToggleHideBoard: () -> Void = {}
    public var onTogglePrivacyMode: () -> Void = {}
    public var onSelectFilterMode: (FilterMode) -> Void = { _ in }
    public var onToggleOnDeviceSummary: () -> Void = {}
    package var openingForShortcut: (QuickControlShortcut) -> CardRoomOpening? = { _ in nil }
    package var onOpenShortcut: (QuickControlShortcut, CardRoomOpening, Bool) -> Bool = { _, _, _ in false }
    public var onReplayLatest: () -> Void = {}
    public var onReplayNotification: (UUID) -> Void = { _ in }
    public var onReplayAllDisappeared: () -> Void = {}
    public var onDismissVisible: (Bool) -> Void = { _ in }
    package var onUndoDismissed: (UUID) -> Bool = { _ in false }
    public var onWakeSnoozedCard: (UUID) -> Void = { _ in }
    public var onWakeAllSnoozed: () -> Void = {}
    public var onShowPausedArrivals: () -> Void = {}
    public var onSelectDisplayMode: (DisplayMode) -> Void = { _ in }
    public var onSelectBoardPlacement: (BoardPlacement) -> Void = { _ in }
    public var onToggleBoardWindowAlwaysOnTop: () -> Void = {}
    public var onResetBoardWindowFrame: () -> Void = {}
    public var onSelectFontScalePercent: (Int) -> Void = { _ in }
    public var onSelectDuration: (Double) -> Void = { _ in }
    public var onSelectBannerPosition: (BannerPosition) -> Void = { _ in }
    public var onSelectDisplay: (String, UInt32?, String?) -> Void = { _, _, _ in }
    public var onPromptCustomDisplay: () -> Void = {}
    public var onOpenMessenger: () -> Void = {}
    public var onOpenSettingsWindow: () -> Void = {}
    public var onPresentUpdate: () -> Void = {}
    public var onQuit: () -> Void = {}

    public init() {}
}

// MARK: - Non-Activating Quick Control Popover Panel

private final class EventMonitorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var monitors: [Any] = []

    func set(_ newMonitors: [Any]) {
        lock.lock()
        let old = monitors
        monitors = newMonitors
        lock.unlock()
        removeMonitors(old)
    }

    func clear() {
        set([])
    }

    private func removeMonitors(_ items: [Any]) {
        guard !items.isEmpty else { return }
        if Thread.isMainThread {
            for item in items {
                NSEvent.removeMonitor(item)
            }
        } else {
            nonisolated(unsafe) let toRemove = items
            DispatchQueue.main.async {
                for item in toRemove {
                    NSEvent.removeMonitor(item)
                }
            }
        }
    }
}

private final class EscapeCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancel: (() -> Void)?

    func replace(with next: (() -> Void)?) {
        lock.lock()
        let old = cancel
        cancel = next
        lock.unlock()
        old?()
    }

    func clear() {
        replace(with: nil)
    }
}

@MainActor
public final class QuickControlPanel: NonActivatingOverlayPanel {
    static let importantRowLimit = 3
    static let recentRowLimit = 20

    private var callbacks: QuickControlCallbacks
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let nowProvider: () -> Date
    private let registerEscapeDismiss: ((@escaping @MainActor () -> Void) -> (() -> Void))?
    private let onDismissCallback: (() -> Void)?

    private var currentState: QuickControlState? {
        didSet {
            if let menu = openSnoozedMenu, let before = oldValue, let after = currentState,
               before.settings.masksNotificationContent != after.settings.masksNotificationContent
                || !before.snoozedCards.elementsEqual(after.snoozedCards, by: { $0.card.id == $1.card.id }) {
                openSnoozedMenu = nil
                if after.settings.masksNotificationContent && !before.settings.masksNotificationContent {
                    menu.withdrawNotificationContent()
                } else {
                    menu.cancelTrackingWithoutAnimation()
                }
            }
        }
    }
    private weak var openSnoozedMenu: NSMenu?
    private var currentAnchorRect: NSRect = .zero
    private var currentVisibleFrameOverride: NSRect?
    private var isRecentDrawerExpanded = false
    private var savedRecentDrawerScrollY: CGFloat = 0
    private var savedPanelScrollY: CGFloat = 0
    private weak var recentDrawerScrollView: NSScrollView?
    private weak var panelFallbackScrollView: NSScrollView?
    private weak var monitorButton: PillActionButton?
    private weak var snoozedMenuButton: PillActionButton?
    private var isPopupMenuOpen = false
    private var isShown = false
    private var shortcutSession: UInt64 = 0
    private var recentDrawerSession: UInt64 = 0
    private var isUsingScrollFallback = false
    private var hasOpaqueBgTint = false

    private let monitorBox = EventMonitorBox()
    private let escapeCancelBox = EscapeCancelBox()
    private var escapeDismissGeneration: UInt64 = 0

    private var persistentShellView: NSView?
    private var persistentSurfaceContainer: NSView?
    private var persistentSurfaceHost: NSView?
    private var lastRenderKey: RenderKey?

    private struct RenderKey: Equatable {
        var settings: SettingsSnapshot
        var connectionStatus: ServerConnectionStatus
        var displays: [DisplayDescriptor]
        var resolvedDisplay: DisplayDescriptor?
        var targetDisplayName: String
        var highPriorityItems: [HighPriorityMenuItem]
        var highPriorityRoomCount: Int
        var recentItems: [RecentNotificationMenuItem]
        var shortcutOpenings: [QuickControlShortcut: CardRoomOpening]
        var bannerReplayAllCount: Int
        var dismissedHistory: [ChannelCard]
        var snoozedCount: Int
        var recentTitles: [String]
        var visibleCount: Int
        var pausedArrivalCount: Int
        var pausedCatchUpSummary: String?
        var hasPinnedCards: Bool
        var hasUnpinnedCards: Bool
        var isSummarizerAvailable: Bool
        var summarizerAvailability: SummarizerAvailability
        var updateStatus: AppUpdateStatus
        var loginItemState: LoginItemMenuState?
        var appVersion: String
        var pauseState: AlertPauseState
        var resumesForOneHour: Bool
        var recentDrawerExpanded: Bool
        var reduceMotion: Bool
        var reduceTransparency: Bool
        var increaseContrast: Bool
        var anchorRect: NSRect
        var visibleFrameOverride: NSRect?
        var calendarId: Calendar.Identifier
        var timeZoneIdentifier: String

        init(
            state: QuickControlState,
            recentDrawerExpanded: Bool,
            shortcutOpenings: [QuickControlShortcut: CardRoomOpening],
            motion: AccessibilityMotionInput,
            anchorRect: NSRect,
            visibleFrameOverride: NSRect?
        ) {
            self.settings = state.settings
            self.connectionStatus = state.connectionStatus
            self.displays = state.displays
            self.resolvedDisplay = state.resolvedDisplay
            self.targetDisplayName = state.targetDisplayName
            self.highPriorityItems = state.highPriorityItems
            self.highPriorityRoomCount = state.highPriorityRoomCount
            self.recentItems = state.recentItems
            self.shortcutOpenings = shortcutOpenings
            self.bannerReplayAllCount = state.bannerReplayAllCount
            self.dismissedHistory = state.dismissedHistory
            self.snoozedCount = state.snoozedCards.count
            self.recentTitles = state.recentTitles
            self.visibleCount = state.visibleCount
            self.pausedArrivalCount = state.pausedArrivalCount
            self.pausedCatchUpSummary = state.pausedCatchUpSummary
            self.hasPinnedCards = state.hasPinnedCards
            self.hasUnpinnedCards = state.hasUnpinnedCards
            self.isSummarizerAvailable = state.isSummarizerAvailable
            self.summarizerAvailability = state.summarizerAvailability
            self.updateStatus = state.updateStatus
            self.loginItemState = state.loginItemState
            self.appVersion = state.appVersion
            let pauseState = state.settings.pauseState(at: state.now, calendar: state.calendar)
            self.pauseState = pauseState
            self.resumesForOneHour = pauseState != .active
                && (state.settings.isQuietHoursActive(at: state.now, calendar: state.calendar)
                    || state.settings.isFocusSyncPauseActive(at: state.now))
            self.recentDrawerExpanded = recentDrawerExpanded
            self.reduceMotion = motion.reduceMotion
            self.reduceTransparency = motion.reduceTransparency
            self.increaseContrast = motion.increaseContrast
            self.anchorRect = anchorRect
            self.visibleFrameOverride = visibleFrameOverride
            self.calendarId = state.calendar.identifier
            self.timeZoneIdentifier = state.calendar.timeZone.identifier
        }
    }
    private var persistentBgTintView: NSView?
    private var persistentBodyContainer: NSView?
    private var lastSurfaceReduceTransparency: Bool?

    private var toggleTiles: [QuickControlTile] = []
    private var segmentedRowLabels: [String] = []
    private weak var fontScaleStepper: FontScaleStepperControl?
    private var recallButton: PillActionButton?
    private var recentDrawerButton: PillActionButton?
    private var openSettingsButton: PillActionButton?
    private var closePanelButton: PillActionButton?
    private var switchToCurrentDisplayButton: PillActionButton?
    private var boardWindowResetButton: PillActionButton?
    private var highPriorityRows: [ClickableActionRow] = []
    private var recentActionRows: [ClickableActionRow] = []

    public private(set) var rebuildCountForTesting: Int = 0
    private var recentRowLabelsForTesting: [String] = []
    private var recentRowToolTipsStorage: [String?] = []
    private var highPriorityRowLabelsForTesting: [String] = []
    private weak var clearActionButton: PillActionButton?
    private weak var undoRecoveryActionButton: PillActionButton?

    public var isPanelVisibleForTesting: Bool { isShown }
    public var isRecentDrawerExpandedForTesting: Bool { isRecentDrawerExpanded }
    public var toggleTileTitlesForTesting: [String] { toggleTiles.map(\.tileTitleText) }
    public var toggleTileSubtitlesForTesting: [String] { toggleTiles.map(\.tileSubtitleText) }
    public var toggleTileSymbolNamesForTesting: [String] { toggleTiles.map(\.symbolNameForTesting) }
    public var toggleTileAccentColorsForTesting: [NSColor] { toggleTiles.map(\.accentColorForTesting) }
    public var highPriorityRowLabelsListForTesting: [String] { highPriorityRowLabelsForTesting }
    public var recentDrawerRowLabelsListForTesting: [String] { recentRowLabelsForTesting }
    public var recentRowToolTipsForTesting: [String?] { recentRowToolTipsStorage }
    public var clearButtonForTesting: PillActionButton? { clearActionButton }
    public var undoRecoveryButtonForTesting: PillActionButton? { undoRecoveryActionButton }
    public var segmentedRowLabelsForTesting: [String] { segmentedRowLabels }
    public var fontScaleStepperForTesting: FontScaleStepperControl? { fontScaleStepper }
    public var closeButtonForTesting: PillActionButton? { closePanelButton }
    public var boardWindowResetButtonForTesting: PillActionButton? { boardWindowResetButton }
    public var isUsingScrollFallbackForTesting: Bool { isUsingScrollFallback }
    public var hasOpaqueBgTintForTesting: Bool { hasOpaqueBgTint }
    public var surfaceIdentifierForTesting: ObjectIdentifier? {
        persistentSurfaceContainer.map { ObjectIdentifier($0) }
    }
    public var hasDisconnectedDisplayNoticeForTesting: Bool { switchToCurrentDisplayButton != nil }

    public func triggerSwitchToCurrentDisplayForTesting() {
        _ = switchToCurrentDisplayButton?.accessibilityPerformPress()
    }

    public func simulateTileTapForTesting(index: Int) {
        guard toggleTiles.indices.contains(index) else { return }
        toggleTiles[index].triggerTapForTesting()
    }

    public func simulateRecallTapForTesting() {
        _ = recallButton?.accessibilityPerformPress()
    }

    public func simulateRecentDrawerToggleForTesting() {
        _ = recentDrawerButton?.accessibilityPerformPress()
    }

    public func simulateOpenSettingsTapForTesting() {
        _ = openSettingsButton?.accessibilityPerformPress()
    }

    public func simulateHighPriorityTapForTesting(index: Int) {
        guard highPriorityRows.indices.contains(index) else { return }
        _ = highPriorityRows[index].accessibilityPerformPress()
    }

    public func simulateRecentRowTapForTesting(index: Int) {
        guard recentActionRows.indices.contains(index) else { return }
        _ = recentActionRows[index].accessibilityPerformPress()
    }

    public init(
        callbacks: QuickControlCallbacks,
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil,
        nowProvider: @escaping () -> Date = { Date() },
        registerEscapeDismiss: ((@escaping @MainActor () -> Void) -> (() -> Void))? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.callbacks = callbacks
        self.motionInputProvider = motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        self.nowProvider = nowProvider
        self.registerEscapeDismiss = registerEscapeDismiss
        self.onDismissCallback = onDismiss
        super.init(contentRect: NSRect(x: 0, y: 0, width: QuickControlLayout.defaultPanelWidth, height: 320))
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        self.hasShadow = true
        self.collectionBehavior = [.moveToActiveSpace, .ignoresCycle, .fullScreenAuxiliary]
        self.sharingType = .none
    }

    deinit {
        monitorBox.clear()
        escapeCancelBox.clear()
    }

    public func updateCallbacks(_ callbacks: QuickControlCallbacks) {
        self.callbacks = callbacks
        refreshShortcutOpenings()
    }

    public func refreshShortcutOpenings() {
        guard isShown, let state = currentState else { return }
        rebuildAndPosition(state: state)
    }

    public func show(
        anchoredTo anchorRectOnScreen: NSRect,
        state: QuickControlState,
        visibleFrameOverride: NSRect? = nil
    ) {
        currentAnchorRect = anchorRectOnScreen
        currentVisibleFrameOverride = visibleFrameOverride
        currentState = state
        self.sharingType = state.settings.hideFromScreenSharing ? .none : .readOnly
        rebuildAndPosition(state: state)
        installDismissMonitors()
        isShown = true
        installEscapeDismiss()
        showWithoutActivating()
    }

    public func update(state: QuickControlState) {
        currentState = state
        self.sharingType = state.settings.hideFromScreenSharing ? .none : .readOnly
        guard isShown else { return }
        rebuildAndPosition(state: state)
    }

    public func dismiss() {
        removeDismissMonitors()
        removeEscapeDismiss()
        savedRecentDrawerScrollY = 0
        savedPanelScrollY = 0
        recentDrawerScrollView = nil
        panelFallbackScrollView = nil
        lastRenderKey = nil
        guard isShown else { return }
        isShown = false
        shortcutSession &+= 1
        orderOut(nil)
        onDismissCallback?()
    }

    private func installEscapeDismiss() {
        removeEscapeDismiss()
        guard isShown, let registerEscapeDismiss else { return }
        let generation = escapeDismissGeneration
        let cancel = registerEscapeDismiss { [weak self] in
            // A hotkey accepted before cancellation can still reach the main queue.
            guard let self, self.escapeDismissGeneration == generation else { return }
            self.dismiss()
        }
        escapeCancelBox.replace(with: cancel)
    }

    private func removeEscapeDismiss() {
        escapeDismissGeneration &+= 1
        escapeCancelBox.clear()
    }

    // MARK: - Layout & Rendering

    private func rebuildAndPosition(state: QuickControlState) {
        self.sharingType = state.settings.hideFromScreenSharing ? .none : .readOnly
        let motion = motionInputProvider()
        var shortcutOpenings: [QuickControlShortcut: CardRoomOpening] = [:]
        for item in state.highPriorityItems.prefix(Self.importantRowLimit) {
            let shortcut = QuickControlShortcut.important(item.id)
            shortcutOpenings[shortcut] = callbacks.openingForShortcut(shortcut)
        }
        if isRecentDrawerExpanded {
            for item in state.recentItems.prefix(Self.recentRowLimit) where item.isCurrentlyVisible {
                let shortcut = QuickControlShortcut.recent(item.id)
                shortcutOpenings[shortcut] = callbacks.openingForShortcut(shortcut)
            }
        }
        let renderKey = RenderKey(
            state: state,
            recentDrawerExpanded: isRecentDrawerExpanded,
            shortcutOpenings: shortcutOpenings,
            motion: motion,
            anchorRect: currentAnchorRect,
            visibleFrameOverride: currentVisibleFrameOverride
        )
        if lastRenderKey == renderKey {
            return
        }
        lastRenderKey = renderKey
        rebuildCountForTesting += 1

        if let sv = recentDrawerScrollView {
            savedRecentDrawerScrollY = sv.contentView.bounds.origin.y
        }
        if let panelSV = panelFallbackScrollView {
            savedPanelScrollY = panelSV.contentView.bounds.origin.y
        }
        recentDrawerScrollView = nil
        panelFallbackScrollView = nil

        let width = QuickControlLayout.defaultPanelWidth

        toggleTiles.removeAll()
        segmentedRowLabels.removeAll()
        highPriorityRows.removeAll()
        recentActionRows.removeAll()
        highPriorityRowLabelsForTesting.removeAll()
        recentRowLabelsForTesting.removeAll()
        recentRowToolTipsStorage.removeAll()
        recallButton = nil
        recentDrawerButton = nil
        openSettingsButton = nil
        closePanelButton = nil
        switchToCurrentDisplayButton = nil
        boardWindowResetButton = nil
        monitorButton = nil
        snoozedMenuButton = nil
        clearActionButton = nil
        undoRecoveryActionButton = nil

        let rootStack = NSStackView()
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 10

        rootStack.addArrangedSubview(buildHeaderRow(state: state, increaseContrast: motion.increaseContrast))
        rootStack.addArrangedSubview(
            buildStatusSummary(state: state, pauseState: renderKey.pauseState, increaseContrast: motion.increaseContrast)
        )

        if state.resolvedDisplay == nil, !state.displays.isEmpty {
            rootStack.addArrangedSubview(buildDisconnectedDisplayNotice(state: state))
        }

        if case .updateAvailable(let release) = state.updateStatus {
            rootStack.addArrangedSubview(
                buildUpdateAvailableNotice(release: release, increaseContrast: motion.increaseContrast)
            )
        }

        if state.pausedArrivalCount > 0 {
            rootStack.addArrangedSubview(
                buildPausedCatchUpNotice(
                    count: state.pausedArrivalCount,
                    summary: state.pausedCatchUpSummary,
                    displayMode: state.settings.displayMode,
                    masksNotificationContent: state.settings.masksNotificationContent
                )
            )
        }

        if !state.highPriorityItems.isEmpty {
            rootStack.addArrangedSubview(buildHighPrioritySection(
                state: state, openings: shortcutOpenings, increaseContrast: motion.increaseContrast
            ))
        }

        let alertHeading = sectionHeading("알림 제어", increaseContrast: motion.increaseContrast)
        rootStack.addArrangedSubview(alertHeading)
        rootStack.setCustomSpacing(5, after: alertHeading)
        let isPaused = renderKey.pauseState != .active
        rootStack.addArrangedSubview(buildToggleGrid(state: state, isPaused: isPaused, increaseContrast: motion.increaseContrast))
        rootStack.addArrangedSubview(
            buildQuickPauseRow(isPaused: isPaused, resumesForOneHour: renderKey.resumesForOneHour, increaseContrast: motion.increaseContrast)
        )

        let historyHeading = sectionHeading("알림 기록", increaseContrast: motion.increaseContrast)
        rootStack.addArrangedSubview(historyHeading)
        rootStack.setCustomSpacing(5, after: historyHeading)
        rootStack.addArrangedSubview(buildRecoveryRow(state: state))

        var recentDrawerBuild: (rootContainer: NSView, outer: NSStackView, scrollContainer: NSScrollView?, listStack: NSStackView)?
        if isRecentDrawerExpanded && !state.recentItems.isEmpty {
            let built = buildRecentDrawerComponents(
                state: state,
                openings: shortcutOpenings,
                increaseContrast: motion.increaseContrast,
                inlineList: false
            )
            recentDrawerBuild = built
            rootStack.addArrangedSubview(built.rootContainer)
        }

        let hasSecondaryUndo = (state.settings.displayMode == .dedicatedBoard && !state.dismissedHistory.isEmpty)
        if hasSecondaryUndo || !state.snoozedCards.isEmpty {
            rootStack.addArrangedSubview(buildSecondaryRecoveryRow(state: state))
        }

        let displayHeading = buildDisplayHeading(state: state, increaseContrast: motion.increaseContrast)
        rootStack.addArrangedSubview(displayHeading)
        rootStack.setCustomSpacing(5, after: displayHeading)
        rootStack.addArrangedSubview(buildAdaptiveControls(state: state, increaseContrast: motion.increaseContrast))
        rootStack.addArrangedSubview(makeSeparator(increaseContrast: motion.increaseContrast))
        rootStack.addArrangedSubview(buildFooterRow())

        for sub in rootStack.arrangedSubviews {
            sub.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
        }

        let measureHost = NSView(frame: NSRect(x: 0, y: 0, width: width - 28, height: 1200))
        measureHost.addSubview(rootStack)
        let wConstraint = rootStack.widthAnchor.constraint(equalToConstant: width - 28)
        wConstraint.isActive = true
        measureHost.layoutSubtreeIfNeeded()
        let naturalHeight = max(240, ceil(rootStack.fittingSize.height + 24))
        wConstraint.isActive = false
        rootStack.removeFromSuperview()

        let targetVisible = resolvedVisibleFrame(for: currentAnchorRect)
        let maxAllowedHeight = max(260, floor(targetVisible.height - 24))
        let needsScrollFallback = naturalHeight > maxAllowedHeight
        isUsingScrollFallback = needsScrollFallback
        var effectiveNaturalHeight = naturalHeight
        if needsScrollFallback {
            if let built = recentDrawerBuild, let scrollView = built.scrollContainer {
                // Promote existing listStack directly into outer without rebuilding every Recent row
                built.listStack.removeFromSuperview()
                if let svIdx = built.outer.arrangedSubviews.firstIndex(of: scrollView) {
                    built.outer.removeArrangedSubview(scrollView)
                    scrollView.removeFromSuperview()
                    built.outer.insertArrangedSubview(built.listStack, at: svIdx)
                } else {
                    built.outer.insertArrangedSubview(built.listStack, at: 0)
                }
                built.listStack.widthAnchor.constraint(equalTo: built.outer.widthAnchor).isActive = true
                savedRecentDrawerScrollY = 0
                recentDrawerScrollView = nil
            }
            measureHost.addSubview(rootStack)
            wConstraint.isActive = true
            measureHost.layoutSubtreeIfNeeded()
            effectiveNaturalHeight = max(naturalHeight, ceil(rootStack.fittingSize.height + 24))
            wConstraint.isActive = false
            rootStack.removeFromSuperview()
        }
        let clampedHeight = min(effectiveNaturalHeight, maxAllowedHeight)

        let panelSize = NSSize(width: width, height: clampedHeight)
        let usingNativeGlass: Bool = {
            #if canImport(FoundationModels)
            if !motion.reduceTransparency, #available(macOS 26.0, *) {
                return true
            }
            #endif
            return false
        }()

        let shell: NSView
        let bgTint: NSView
        let bodyContainer: NSView
        if let existingShell = persistentShellView,
           let existingSurface = persistentSurfaceContainer,
           let existingBg = persistentBgTintView,
           let existingBody = persistentBodyContainer,
           lastSurfaceReduceTransparency == motion.reduceTransparency {
            shell = existingShell
            bgTint = existingBg
            bodyContainer = existingBody
            existingShell.frame = NSRect(origin: .zero, size: panelSize)
            existingSurface.frame = NSRect(origin: .zero, size: panelSize)
            for sub in existingBody.subviews {
                sub.removeFromSuperview()
            }
        } else {
            let newShell = NSView(frame: NSRect(origin: .zero, size: panelSize))
            newShell.wantsLayer = true

            let (surface, contentHost) = GlassSurfaceFactory.makeSurface(
                frame: NSRect(origin: .zero, size: panelSize),
                cornerRadius: 14,
                tintColor: NSColor(calibratedWhite: 0.08, alpha: 0.56),
                reduceTransparency: motion.reduceTransparency,
                fallbackMaterial: .popover
            )
            surface.translatesAutoresizingMaskIntoConstraints = false
            newShell.addSubview(surface)

            let newBgTint = NSView(frame: NSRect(origin: .zero, size: panelSize))
            newBgTint.translatesAutoresizingMaskIntoConstraints = false
            newBgTint.wantsLayer = true
            newBgTint.layer?.cornerRadius = 14
            newBgTint.layer?.cornerCurve = .continuous
            newBgTint.layer?.masksToBounds = true
            contentHost.addSubview(newBgTint)

            let newBody = NSView()
            newBody.translatesAutoresizingMaskIntoConstraints = false
            newBgTint.addSubview(newBody)

            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: newShell.leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: newShell.trailingAnchor),
                surface.topAnchor.constraint(equalTo: newShell.topAnchor),
                surface.bottomAnchor.constraint(equalTo: newShell.bottomAnchor),

                newBgTint.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
                newBgTint.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
                newBgTint.topAnchor.constraint(equalTo: contentHost.topAnchor),
                newBgTint.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),

                newBody.leadingAnchor.constraint(equalTo: newBgTint.leadingAnchor, constant: 14),
                newBody.trailingAnchor.constraint(equalTo: newBgTint.trailingAnchor, constant: -14),
                newBody.topAnchor.constraint(equalTo: newBgTint.topAnchor, constant: 12),
                newBody.bottomAnchor.constraint(equalTo: newBgTint.bottomAnchor, constant: -12),
            ])

            persistentShellView = newShell
            persistentSurfaceContainer = surface
            persistentSurfaceHost = contentHost
            persistentBgTintView = newBgTint
            persistentBodyContainer = newBody
            lastSurfaceReduceTransparency = motion.reduceTransparency
            shell = newShell
            bgTint = newBgTint
            bodyContainer = newBody
        }

        if usingNativeGlass {
            // Preserve Liquid Glass depth on macOS 26+, adding a subtle hairline under Increase Contrast.
            bgTint.layer?.backgroundColor = NSColor.clear.cgColor
            bgTint.layer?.borderWidth = motion.increaseContrast ? 1.0 : 0
            bgTint.layer?.borderColor = motion.increaseContrast
                ? NSColor.white.withAlphaComponent(0.32).cgColor
                : nil
            hasOpaqueBgTint = false
        } else {
            bgTint.layer?.backgroundColor = NSColor(
                calibratedWhite: 0.07,
                alpha: motion.reduceTransparency ? 1.0 : 0.76
            ).cgColor
            bgTint.layer?.borderWidth = 1.0
            bgTint.layer?.borderColor = NSColor.white.withAlphaComponent(motion.increaseContrast ? 0.30 : 0.16).cgColor
            hasOpaqueBgTint = true
        }

        if needsScrollFallback {
            let panelScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width - 28, height: clampedHeight - 24))
            panelScroll.translatesAutoresizingMaskIntoConstraints = false
            panelScroll.drawsBackground = false
            panelScroll.hasVerticalScroller = true
            panelScroll.hasHorizontalScroller = false
            panelScroll.autohidesScrollers = true
            panelScroll.borderType = .noBorder

            let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: width - 28, height: effectiveNaturalHeight - 24))
            doc.translatesAutoresizingMaskIntoConstraints = false
            doc.addSubview(rootStack)
            panelScroll.documentView = doc
            bodyContainer.addSubview(panelScroll)

            NSLayoutConstraint.activate([
                panelScroll.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
                panelScroll.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
                panelScroll.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
                panelScroll.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),

                rootStack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                rootStack.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
                rootStack.topAnchor.constraint(equalTo: doc.topAnchor),
                rootStack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
                doc.widthAnchor.constraint(equalTo: panelScroll.contentView.widthAnchor),
            ])
            panelScroll.contentView.scroll(to: NSPoint(x: 0, y: min(savedPanelScrollY, max(0, (effectiveNaturalHeight - clampedHeight)))))
            panelScroll.reflectScrolledClipView(panelScroll.contentView)
            panelFallbackScrollView = panelScroll
        } else {
            savedPanelScrollY = 0
            bodyContainer.addSubview(rootStack)

            NSLayoutConstraint.activate([
                rootStack.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
                rootStack.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
                rootStack.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
                rootStack.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            ])
        }

        if contentView !== shell {
            contentView = shell
        }

        let targetFrame = QuickControlLayout.panelFrame(
            anchorRect: currentAnchorRect,
            panelSize: panelSize,
            visibleFrame: targetVisible
        )
        setFrame(targetFrame, display: true)
        layoutIfNeeded()
    }

    private func resolvedVisibleFrame(for anchor: NSRect) -> NSRect {
        if let override = currentVisibleFrameOverride {
            return override
        }
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        if let match = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return match.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 875)
    }

    // MARK: - Sections

    private func buildHeaderRow(state: QuickControlState, increaseContrast: Bool) -> NSView {
        let title = NSTextField(labelWithString: "빠른 제어판")
        title.font = .systemFont(ofSize: 19, weight: .bold)
        title.textColor = .white
        title.setContentHuggingPriority(.required, for: .horizontal)

        let isPrivate = state.settings.privacyModeEnabled
        let privacyBtn = PillActionButton(
            title: isPrivate ? "내용 가림 켜짐" : "내용 가리기",
            leadingSymbol: isPrivate ? "lock.fill" : "lock.open",
            fontSize: 11.5,
            iconSize: 11,
            height: 28,
            horizontalPadding: 9,
            cornerRadius: 14,
            baseAlpha: isPrivate ? 0.28 : 0.12,
            hoverAlpha: 0.32,
            borderAlpha: increaseContrast ? 0.38 : 0.22,
            toolTip: isPrivate ? "프라이버시 모드 끄기" : "프라이버시 모드 켜기",
            onTap: { [weak self] in self?.callbacks.onTogglePrivacyMode() }
        )
        if isPrivate { privacyBtn.setAccentTint(.systemIndigo) }

        let closeBtn = PillActionButton(
            leadingSymbol: "xmark",
            iconSize: 10,
            height: 28,
            horizontalPadding: 9,
            cornerRadius: 14,
            baseAlpha: 0.10,
            hoverAlpha: 0.24,
            borderAlpha: increaseContrast ? 0.32 : 0.16,
            toolTip: "닫기",
            onTap: { [weak self] in self?.dismiss() }
        )
        self.closePanelButton = closeBtn

        let row = NSStackView(views: [title, NSView(), privacyBtn, closeBtn])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func buildStatusSummary(
        state: QuickControlState,
        pauseState: AlertPauseState,
        increaseContrast: Bool
    ) -> NSView {
        let status: (title: String, symbol: String, color: NSColor)
        switch state.connectionStatus {
        case .connecting:
            status = ("두레이 서버에 연결 중", "clock", .systemGray)
        case .signedOut:
            status = ("두레이 메신저 로그인 필요", "exclamationmark.triangle.fill", .systemYellow)
        case .reconnecting:
            status = ("두레이 서버에 다시 연결 중", "exclamationmark.triangle.fill", .systemYellow)
        case .limited where pauseState == .active:
            status = ("1:1과 직접 멘션만 표시 중", "exclamationmark.triangle.fill", .systemYellow)
        case .connected, .limited:
            switch pauseState {
            case .active:
                status = ("알림 수신 중", "checkmark.circle.fill", .systemGreen)
            case .manualPaused:
                status = ("알림 일시정지 중", "pause.circle.fill", .systemOrange)
            case .pausedUntil(let until):
                let time = BoardFormatters.formatTime(until, calendar: state.calendar)
                status = ("\(time)까지 일시정지", "pause.circle.fill", .systemOrange)
            case .focusSyncPaused:
                status = ("macOS 집중 모드로 일시정지", "moon.fill", .systemOrange)
            case .quietHoursPaused:
                status = ("방해 금지 시간으로 일시정지", "moon.fill", .systemOrange)
            }
        }

        let surface = NSView()
        surface.translatesAutoresizingMaskIntoConstraints = false
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 12
        surface.layer?.cornerCurve = .continuous
        surface.layer?.backgroundColor = NSColor(calibratedWhite: 0.13, alpha: 1).cgColor
        surface.layer?.borderWidth = 1
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.36 : 0.13).cgColor

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        if let image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            icon.image = image.withSymbolConfiguration(config) ?? image
        }
        icon.contentTintColor = status.color
        icon.setAccessibilityElement(false)

        let title = NSTextField(labelWithString: status.title)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .white
        let displaySummary: String
        if state.settings.displayMode == .banner {
            displaySummary = "배너 모드 · 미확인 \(state.visibleCount)건"
        } else {
            let mode = state.settings.isBoardHidden ? "보드 숨김" : "전용 보드"
            displaySummary = "\(mode) · 대화방 \(state.visibleCount)개"
        }
        let count = NSTextField(labelWithString: displaySummary)
        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        count.textColor = BoardColors.textWhite(alpha: increaseContrast ? 0.95 : 0.77)

        for label in [title, count] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        let labels = NSStackView(views: [title, count])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [icon, labels])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        if state.connectionStatus == .signedOut {
            let openButton = PillActionButton(
                title: "메신저 열기",
                fontSize: 11.5,
                height: 28,
                horizontalPadding: 9,
                cornerRadius: 8,
                baseAlpha: 0.20,
                hoverAlpha: 0.32,
                borderAlpha: increaseContrast ? 0.52 : 0.32,
                toolTip: "두레이 메신저를 열어 로그인",
                onTap: { [weak self] in
                    self?.dismiss()
                    self?.callbacks.onOpenMessenger()
                }
            )
            openButton.setAccentTint(.systemYellow)
            row.addArrangedSubview(openButton)
        }

        surface.addSubview(row)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 24),
            icon.heightAnchor.constraint(equalToConstant: 24),
            row.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 11),
            row.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -11),
            row.topAnchor.constraint(equalTo: surface.topAnchor, constant: 9),
            row.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -9),
        ])
        return surface
    }

    private func sectionHeading(_ title: String, increaseContrast: Bool) -> NSTextField {
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = BoardColors.textWhite(alpha: increaseContrast ? 0.94 : 0.76)
        return heading
    }

    private func buildDisplayHeading(state: QuickControlState, increaseContrast: Bool) -> NSView {
        let title = sectionHeading("화면 설정", increaseContrast: increaseContrast)
        let monitorName = state.resolvedDisplay.map { ScreenBridge.selectionName(for: $0, among: state.displays) }
            ?? state.targetDisplayName
        let monitorBtn = PillActionButton(
            title: monitorName,
            leadingSymbol: "display",
            trailingSymbol: "chevron.down",
            fontSize: 11.5,
            iconSize: 11,
            height: 26,
            horizontalPadding: 8,
            cornerRadius: 8,
            baseAlpha: 0.12,
            hoverAlpha: 0.24,
            borderAlpha: increaseContrast ? 0.34 : 0.20,
            toolTip: "알림을 표시할 모니터 변경 · \(monitorName)",
            onTap: { [weak self] in
                guard let self, let current = self.currentState else { return }
                self.showDisplayMenu(state: current)
            }
        )
        monitorBtn.widthAnchor.constraint(lessThanOrEqualToConstant: 208).isActive = true
        self.monitorButton = monitorBtn

        let row = NSStackView(views: [title, NSView(), monitorBtn])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func buildDisconnectedDisplayNotice(state: QuickControlState) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 9
        box.layer?.cornerCurve = .continuous
        box.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.16).cgColor
        box.layer?.borderWidth = 1.0
        box.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.38).cgColor

        let lbl = NSTextField(labelWithString: "모니터 연결 끊김 (\(state.targetDisplayName))")
        lbl.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        lbl.textColor = NSColor.systemOrange.blended(withFraction: 0.35, of: .white) ?? .white
        lbl.lineBreakMode = .byTruncatingTail
        lbl.maximumNumberOfLines = 1
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let anchorCenter = NSPoint(x: currentAnchorRect.midX, y: currentAnchorRect.midY)
        let recoveryDisplay = state.displays.first { NSRect(displayRect: $0.frame).contains(anchorCenter) }
            ?? state.displays.first(where: { $0.isPrimary })
            ?? state.displays.first
        let switchBtn = PillActionButton(
            title: "현재 모니터로 전환",
            fontSize: 10.5,
            height: 22,
            horizontalPadding: 8,
            cornerRadius: 7,
            baseAlpha: 0.22,
            hoverAlpha: 0.36,
            borderAlpha: 0.36,
            toolTip: "연결된 모니터로 바로 전환합니다",
            onTap: { [weak self] in
                guard let recoveryDisplay else { return }
                self?.callbacks.onSelectDisplay(recoveryDisplay.name, recoveryDisplay.displayId, recoveryDisplay.uuid)
            }
        )
        self.switchToCurrentDisplayButton = switchBtn

        let row = NSStackView(views: [lbl, switchBtn])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        box.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
        ])
        return box
    }

    private func buildUpdateAvailableNotice(release: AppReleaseInfo, increaseContrast: Bool) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 9
        box.layer?.cornerCurve = .continuous
        box.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(increaseContrast ? 0.28 : 0.18).cgColor
        box.layer?.borderWidth = 1.0
        box.layer?.borderColor = NSColor.systemPurple.withAlphaComponent(increaseContrast ? 0.62 : 0.40).cgColor

        let lbl = NSTextField(labelWithString: "새 버전 DoorayBoard v\(release.version) 사용 가능")
        lbl.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        lbl.textColor = NSColor.systemPurple.blended(withFraction: 0.45, of: .white) ?? .white
        lbl.lineBreakMode = .byTruncatingTail
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let updBtn = PillActionButton(
            title: "v\(release.version) 업데이트",
            leadingSymbol: "sparkles",
            fontSize: 10.5,
            iconSize: 10,
            height: 22,
            horizontalPadding: 8,
            cornerRadius: 7,
            baseAlpha: 0.24,
            hoverAlpha: 0.38,
            borderAlpha: 0.42,
            toolTip: "새 버전 DoorayBoard v\(release.version) 업데이트",
            onTap: { [weak self] in
                self?.dismiss()
                self?.callbacks.onPresentUpdate()
            }
        )

        let row = NSStackView(views: [lbl, updBtn])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        box.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
        ])
        return box
    }

    private func buildPausedCatchUpNotice(
        count: Int,
        summary: String?,
        displayMode: DisplayMode,
        masksNotificationContent: Bool
    ) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 9
        box.layer?.cornerCurve = .continuous
        box.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.16).cgColor
        box.layer?.borderWidth = 1.0
        box.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.36).cgColor

        let lbl = NSTextField(labelWithString: "일시정지 중 도착한 알림 \(count)건")
        lbl.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        lbl.textColor = NSColor.systemBlue.blended(withFraction: 0.45, of: .white) ?? .white
        lbl.lineBreakMode = .byTruncatingTail
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textCol: NSView
        if masksNotificationContent {
            let subLbl = NSTextField(labelWithString: "내용 가림")
            subLbl.font = NSFont.systemFont(ofSize: 10, weight: .regular)
            subLbl.textColor = BoardColors.textWhite(alpha: 0.78)
            subLbl.lineBreakMode = .byTruncatingTail
            subLbl.maximumNumberOfLines = 1
            subLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let vStack = NSStackView(views: [lbl, subLbl])
            vStack.orientation = .vertical
            vStack.alignment = .leading
            vStack.spacing = 1
            textCol = vStack
        } else if let summary, !summary.isEmpty {
            let subLbl = NSTextField(labelWithString: summary)
            subLbl.font = NSFont.systemFont(ofSize: 10, weight: .regular)
            subLbl.textColor = BoardColors.textWhite(alpha: 0.78)
            subLbl.lineBreakMode = .byTruncatingTail
            subLbl.maximumNumberOfLines = 1
            subLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let vStack = NSStackView(views: [lbl, subLbl])
            vStack.orientation = .vertical
            vStack.alignment = .leading
            vStack.spacing = 1
            textCol = vStack
        } else {
            textCol = lbl
        }

        let showBtn = PillActionButton(
            title: "보기",
            fontSize: 10.5,
            height: 22,
            horizontalPadding: 8,
            cornerRadius: 7,
            baseAlpha: 0.22,
            hoverAlpha: 0.36,
            borderAlpha: 0.36,
            toolTip: displayMode == .dedicatedBoard
                ? "일시정지 중 도착한 알림을 보드에서 바로 확인합니다"
                : "일시정지 중 도착한 알림을 배너로 다시 확인합니다",
            onTap: { [weak self] in
                self?.dismiss()
                self?.callbacks.onShowPausedArrivals()
            }
        )

        let row = NSStackView(views: [textCol, showBtn])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        box.addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
        ])
        return box
    }

    private func buildHighPrioritySection(
        state: QuickControlState, openings: [QuickControlShortcut: CardRoomOpening], increaseContrast: Bool
    ) -> NSView {
        let box = NSStackView()
        box.translatesAutoresizingMaskIntoConstraints = false
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 4

        let shortcutHint = state.settings.enableGlobalHotKeys ? " (⌃⌥⌘O)" : ""
        let roomCount = state.highPriorityRoomCount
        let headerLabel = sectionHeading(
            "중요 알림 바로 이동 · 대화방 \(roomCount)개\(shortcutHint)",
            increaseContrast: increaseContrast
        )
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 4
        if let boltImg = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            let iv = NSImageView(image: boltImg.withSymbolConfiguration(cfg) ?? boltImg)
            iv.contentTintColor = .systemOrange
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.setAccessibilityElement(false)
            headerRow.addArrangedSubview(iv)
        }
        headerRow.addArrangedSubview(headerLabel)
        box.addArrangedSubview(headerRow)

        for item in state.highPriorityItems.prefix(Self.importantRowLimit) {
            let shortcut = QuickControlShortcut.important(item.id)
            let baseBadgeText = item.priority == .mention ? "@멘션" : "DM"
            let badgeText = item.thread == nil ? baseBadgeText : "\(baseBadgeText) · 글타래"
            let badgeColor: NSColor = item.priority == .mention ? .systemOrange : .systemBlue
            let masked = state.settings.masksNotificationContent
            let displayTitle = Self.conversationTitle(item.title, thread: item.thread, masked: masked)
            let rowTitle = masked || item.snippet.isEmpty ? displayTitle : "\(displayTitle) — \(item.snippet)"
            highPriorityRowLabelsForTesting.append(rowTitle)
            let row = ClickableActionRow(
                badgeText: badgeText,
                badgeColor: badgeColor,
                title: rowTitle,
                trailingText: nil,
                isActiveDot: false,
                increaseContrast: increaseContrast,
                toolTip: "클릭하여 두레이 메신저에서 열기",
                onTap: shortcutPress(shortcut, opening: openings[shortcut])
            )
            highPriorityRows.append(row)
            box.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        }
        let remainingRoomCount = roomCount - highPriorityRows.count
        if remainingRoomCount > 0 {
            let moreLbl = NSTextField(labelWithString: "대화방 \(remainingRoomCount)개 더")
            moreLbl.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
            moreLbl.textColor = BoardColors.textWhite(alpha: increaseContrast ? 0.80 : 0.56)
            box.addArrangedSubview(moreLbl)
        }
        return box
    }

    private static func conversationTitle(_ title: String, thread: ThreadIdentity?, masked: Bool) -> String {
        guard let thread else {
            return ChannelTitleMatcher.displayTitle(title, hidingThreadTopic: masked)
        }
        let parent = ChannelTitleMatcher.displayTitle(thread.parentRoom)
        return masked ? parent : "\(parent) · \(ChannelTitleMatcher.displayTitle(thread.topic))"
    }

    private func buildToggleGrid(state: QuickControlState, isPaused: Bool, increaseContrast: Bool) -> NSView {
        let pauseTile = QuickControlTile(
            title: isPaused ? "알림 정지 중" : "일시정지",
            subtitle: isPaused ? "다음: 알림 재개" : "재개할 때까지",
            symbolName: isPaused ? "play.fill" : "pause.fill",
            isActive: isPaused,
            accentColor: .systemOrange,
            increaseContrast: increaseContrast,
            toolTip: state.settings.enableGlobalHotKeys ? "알림 일시정지/재개 (⌃⌥⌘P)" : "알림 일시정지/재개",
            onTap: { [weak self] in
                self?.callbacks.onTogglePause()
            }
        )

        let isBoardMode = (state.settings.displayMode == .dedicatedBoard)
        let isHidden = state.settings.isBoardHidden
        let boardTitle: String
        let boardSubtitle: String
        let boardSymbol: String
        let boardActive: Bool
        let boardAccent: NSColor
        let boardTap: () -> Void
        if isBoardMode && !isHidden {
            boardTitle = "보드 표시 중"
            boardSubtitle = "다음: 보드 숨김"
            boardSymbol = "macwindow"
            boardActive = true
            boardAccent = .systemBlue
            boardTap = { [weak self] in self?.callbacks.onToggleHideBoard() }
        } else if isBoardMode {
            boardTitle = "보드 숨김"
            boardSubtitle = "다음: 배너 모드"
            boardSymbol = "eye.slash"
            boardActive = false
            boardAccent = .systemBlue
            boardTap = { [weak self] in self?.callbacks.onSelectDisplayMode(.banner) }
        } else {
            boardTitle = "배너 모드"
            boardSubtitle = "다음: 보드 표시"
            boardSymbol = "rectangle.topthird.inset.filled"
            boardActive = true
            boardAccent = .systemTeal
            boardTap = { [weak self] in self?.callbacks.onSelectDisplayMode(.dedicatedBoard) }
        }
        let boardTile = QuickControlTile(
            title: boardTitle,
            subtitle: boardSubtitle,
            symbolName: boardSymbol,
            isActive: boardActive,
            accentColor: boardAccent,
            increaseContrast: increaseContrast,
            toolTip: state.settings.enableGlobalHotKeys
                ? "보드 표시 중 → 보드 숨김 → 배너 모드 순으로 전환합니다 (보드 숨김 ⌃⌥⌘B)"
                : "보드 표시 중 → 보드 숨김 → 배너 모드 순으로 전환합니다",
            onTap: boardTap
        )

        let currentFilter = state.settings.filterMode
        let isFiltered = (currentFilter != .priorityAll)
        let filterTitle: String = switch currentFilter {
        case .priorityAll: "알림 필터"
        case .humanOnly: "사람 대화만"
        case .dmAndMentionOnly: "DM·멘션 집중"
        }
        let filterSubtitle: String = switch currentFilter {
        case .priorityAll: "전체 알림 표시"
        case .humanOnly: "켜짐 · 사람 대화만"
        case .dmAndMentionOnly: "켜짐 · DM·멘션만"
        }
        let nextFilter: FilterMode = switch currentFilter {
        case .priorityAll: .humanOnly
        case .humanOnly: .dmAndMentionOnly
        case .dmAndMentionOnly: .priorityAll
        }
        let filterTile = QuickControlTile(
            title: filterTitle,
            subtitle: filterSubtitle,
            symbolName: isFiltered ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle",
            isActive: isFiltered,
            accentColor: currentFilter == .humanOnly ? .systemTeal : .systemPurple,
            increaseContrast: increaseContrast,
            toolTip: "전체 → 사람 대화만 → DM·멘션 집중 순으로 전환합니다",
            onTap: { [weak self] in
                self?.callbacks.onSelectFilterMode(nextFilter)
            }
        )

        let aiOn = state.isSummarizerAvailable && state.settings.enableOnDeviceSummary
        let aiTile = QuickControlTile(
            title: "AI 요약",
            subtitle: state.summarizerAvailability.isAvailable
                ? (aiOn ? "켜짐" : "끔")
                : state.summarizerAvailability.userDescription,
            symbolName: "sparkles",
            isActive: aiOn,
            isEnabled: state.isSummarizerAvailable,
            accentColor: .systemPurple,
            increaseContrast: increaseContrast,
            toolTip: "온디바이스 Apple Intelligence 카드 요약 켜기/끄기",
            onTap: { [weak self] in
                self?.callbacks.onToggleOnDeviceSummary()
            }
        )

        toggleTiles = [pauseTile, boardTile, filterTile, aiTile]

        let topRow = NSStackView(views: [pauseTile, boardTile])
        topRow.orientation = .horizontal
        topRow.distribution = .fillEqually
        topRow.spacing = 8

        let bottomRow = NSStackView(views: [filterTile, aiTile])
        bottomRow.orientation = .horizontal
        bottomRow.distribution = .fillEqually
        bottomRow.spacing = 8

        let grid = NSStackView(views: [topRow, bottomRow])
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.orientation = .vertical
        grid.spacing = 8
        topRow.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        bottomRow.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
        return grid
    }

    private func buildQuickPauseRow(isPaused: Bool, resumesForOneHour: Bool, increaseContrast: Bool) -> NSView {
        var views: [NSView] = []
        if isPaused {
            let resumeBtn = PillActionButton(
                title: resumesForOneHour ? "1시간 재개" : "지금 재개",
                leadingSymbol: "play.fill",
                fontSize: 11,
                iconSize: 10,
                height: 26,
                horizontalPadding: 9,
                cornerRadius: 8,
                baseAlpha: 0.22,
                hoverAlpha: 0.34,
                borderAlpha: 0.36,
                toolTip: "알림 감시 즉시 재개",
                onTap: { [weak self] in
                    self?.callbacks.onResumePause()
                }
            )
            resumeBtn.setAccentTint(.systemBlue)
            views.append(resumeBtn)
        } else {
            let lbl = NSTextField(labelWithString: "일시정지 시간")
            lbl.font = .systemFont(ofSize: 12, weight: .medium)
            lbl.textColor = BoardColors.textWhite(alpha: increaseContrast ? 0.90 : 0.74)
            views.append(lbl)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        views.append(spacer)

        for (title, mins) in [("15분", 15), ("30분", 30), ("1시간", 60)] {
            let btn = PillActionButton(
                title: title,
                fontSize: 11,
                height: 26,
                horizontalPadding: 10,
                cornerRadius: 8,
                baseAlpha: 0.12,
                hoverAlpha: 0.24,
                borderAlpha: 0.20,
                toolTip: "\(title) 동안 알림 일시정지",
                onTap: { [weak self] in
                    self?.callbacks.onSnoozeMinutes(mins)
                }
            )
            views.append(btn)
        }

        let row = NSStackView(views: views)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func buildRecoveryRow(state: QuickControlState) -> NSView {
        let disappearedCount = state.recentItems.lazy.filter(\.isReplayLatestCandidate).count
        let hasRecent = !state.recentItems.isEmpty
        let canReplayLatest = state.settings.displayMode == .banner ? disappearedCount > 0 : hasRecent
        let recallTitle = disappearedCount > 0 ? "다시 보기 \(disappearedCount)건" : "다시 보기"

        let recallBtn = PillActionButton(
            title: recallTitle,
            leadingSymbol: "arrow.counterclockwise",
            fontSize: 11.5,
            iconSize: 11,
            height: 28,
            horizontalPadding: 10,
            cornerRadius: 8,
            baseAlpha: canReplayLatest ? 0.16 : 0.06,
            hoverAlpha: canReplayLatest ? 0.28 : 0.06,
            borderAlpha: canReplayLatest ? 0.28 : 0.10,
            toolTip: canReplayLatest ? "누를 때마다 사라진 최근 알림을 차례대로 다시 띄웁니다" : "다시 볼 최근 알림이 없습니다",
            onTap: canReplayLatest ? { [weak self] in
                self?.callbacks.onReplayLatest()
            } : nil
        )
        recallBtn.isEnabled = canReplayLatest
        if !canReplayLatest { recallBtn.alphaValue = 0.45 }
        self.recallButton = recallBtn

        let drawerBtn = PillActionButton(
            title: "최근 기록 \(state.recentItems.count)건",
            trailingSymbol: isRecentDrawerExpanded ? "chevron.up" : "chevron.down",
            fontSize: 11.5,
            iconSize: 10,
            height: 28,
            horizontalPadding: 10,
            cornerRadius: 8,
            baseAlpha: hasRecent ? (isRecentDrawerExpanded ? 0.28 : 0.14) : 0.06,
            hoverAlpha: hasRecent ? 0.30 : 0.06,
            borderAlpha: hasRecent ? 0.26 : 0.10,
            toolTip: "최근 알림 20건 목록 펼치기/접기",
            onTap: hasRecent ? { [weak self] in
                guard let self, let current = self.currentState else { return }
                self.isRecentDrawerExpanded.toggle()
                self.recentDrawerSession &+= 1
                self.rebuildAndPosition(state: current)
            } : nil
        )
        drawerBtn.isEnabled = hasRecent
        if !hasRecent { drawerBtn.alphaValue = 0.45 }
        self.recentDrawerButton = drawerBtn

        let canClear = state.visibleCount > 0
        let hasBoardPins = state.settings.displayMode == .dedicatedBoard && state.hasPinnedCards
        let isPinnedSelectiveClear = hasBoardPins && state.hasUnpinnedCards
        let includePinned = hasBoardPins && !state.hasUnpinnedCards
        let clearTitle = isPinnedSelectiveClear ? "고정 제외" : (includePinned ? "고정 포함" : "비우기")
        let clearToolTip: String
        if !canClear {
            clearToolTip = "표시 중인 알림이 없습니다"
        } else if includePinned {
            clearToolTip = "남아 있는 고정 카드까지 모두 지웁니다"
        } else {
            clearToolTip = "표시 중인 알림 지우기 (⌃⌥⌘C)"
        }
        let clearBtn = PillActionButton(
            title: clearTitle,
            leadingSymbol: isPinnedSelectiveClear ? "checkmark.circle" : "trash",
            fontSize: 11.5,
            iconSize: 11,
            height: 28,
            horizontalPadding: 10,
            cornerRadius: 8,
            baseAlpha: canClear ? 0.14 : 0.06,
            hoverAlpha: canClear ? 0.26 : 0.06,
            borderAlpha: canClear ? 0.22 : 0.10,
            toolTip: clearToolTip,
            onTap: canClear ? { [weak self] in
                self?.callbacks.onDismissVisible(includePinned)
            } : nil
        )
        clearBtn.isEnabled = canClear
        if !canClear { clearBtn.alphaValue = 0.45 }
        self.clearActionButton = clearBtn

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [recallBtn, drawerBtn, spacer, clearBtn])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func shortcutPress(_ shortcut: QuickControlShortcut, opening: CardRoomOpening?) -> (Bool) -> Bool {
        let session = shortcutSession
        let drawer = recentDrawerSession
        return { [weak self] optionPressed in
            guard let self, self.isShown, self.shortcutSession == session, let state = self.currentState else { return false }
            switch shortcut {
            case .important(let id):
                guard state.highPriorityItems.prefix(Self.importantRowLimit).contains(where: { $0.id == id })
                else { return false }
            case .recent(let id):
                guard self.isRecentDrawerExpanded, self.recentDrawerSession == drawer,
                      state.recentItems.prefix(Self.recentRowLimit).contains(where: { $0.id == id && $0.isCurrentlyVisible })
                else { return false }
            }
            guard let opening, self.callbacks.onOpenShortcut(shortcut, opening, optionPressed) else { return false }
            self.dismiss()
            return true
        }
    }

    private func recentReplayPress(id: UUID) -> (Bool) -> Bool {
        let session = shortcutSession
        let drawer = recentDrawerSession
        return { [weak self] _ in
            guard let self, self.isShown, self.shortcutSession == session,
                  self.isRecentDrawerExpanded, self.recentDrawerSession == drawer,
                  self.currentState?.recentItems.prefix(Self.recentRowLimit).contains(where: {
                      $0.id == id && !$0.isCurrentlyVisible
                  }) == true else { return false }
            self.callbacks.onReplayNotification(id)
            return true
        }
    }

    private func buildRecentDrawerComponents(
        state: QuickControlState,
        openings: [QuickControlShortcut: CardRoomOpening],
        increaseContrast: Bool,
        inlineList: Bool = false
    ) -> (rootContainer: NSView, outer: NSStackView, scrollContainer: NSScrollView?, listStack: NSStackView) {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        container.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.06).cgColor
        container.layer?.borderWidth = 1.0
        container.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor

        let listStack = NSStackView()
        listStack.translatesAutoresizingMaskIntoConstraints = false
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 4

        let entries = state.recentItems.prefix(Self.recentRowLimit)
        for entry in entries {
            let shortcut = QuickControlShortcut.recent(entry.id)
            let isThread = entry.thread != nil
            let badge: String
            let badgeColor: NSColor
            switch entry.priority {
            case .mention:
                let base = entry.priority.badgeText ?? "@멘션"
                badge = isThread ? "\(base) · 글타래" : base
                badgeColor = .systemOrange
            case .dm:
                let base = entry.priority.badgeText ?? "DM"
                badge = isThread ? "\(base) · 글타래" : base
                badgeColor = .systemBlue
            case .group:
                badge = isThread ? "글타래" : "일반"
                badgeColor = isThread ? .systemTeal : .systemGray
            case .bot:
                let base = entry.priority.badgeText ?? "BOT"
                badge = isThread ? "\(base) · 글타래" : base
                badgeColor = .systemTeal
            }
            let masked = state.settings.masksNotificationContent
            let displayTitle = Self.conversationTitle(entry.title, thread: entry.thread, masked: masked)
            let rowTitle: String
            if masked {
                rowTitle = displayTitle
            } else {
                let senderPrefix = (entry.sender?.isEmpty == false) ? "\(entry.sender!): " : ""
                let previewBody = "\(senderPrefix)\(entry.snippet)"
                let snippet = previewBody.isEmpty ? "" : " — \(String(previewBody.prefix(28)))"
                rowTitle = "\(displayTitle)\(snippet)"
            }
            recentRowLabelsForTesting.append(rowTitle)
            let rowToolTip = entry.isCurrentlyVisible
                ? "표시 중 — 클릭하여 두레이 메신저에서 열기"
                : (state.settings.displayMode == .dedicatedBoard ? "클릭하여 보드에 다시 표시" : "클릭하여 배너로 다시 표시")
            recentRowToolTipsStorage.append(rowToolTip)
            let timeText = BoardFormatters.formatTime(entry.deliveredDate, calendar: state.calendar)
            let row = ClickableActionRow(
                badgeText: badge,
                badgeColor: badgeColor,
                title: rowTitle,
                trailingText: timeText,
                isActiveDot: entry.isCurrentlyVisible,
                increaseContrast: increaseContrast,
                toolTip: rowToolTip,
                onTap: entry.isCurrentlyVisible
                    ? shortcutPress(shortcut, opening: openings[shortcut])
                    : recentReplayPress(id: entry.id)
            )
            recentActionRows.append(row)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }

        let outer = NSStackView()
        outer.translatesAutoresizingMaskIntoConstraints = false
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 6

        let scrollContainer: NSScrollView?
        if inlineList {
            outer.addArrangedSubview(listStack)
            listStack.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
            recentDrawerScrollView = nil
            scrollContainer = nil
        } else {
            let scroll = NSScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = entries.count > 5
            scroll.autohidesScrollers = true
            scroll.borderType = .noBorder

            let docView = FlippedView(frame: NSRect(x: 0, y: 0, width: QuickControlLayout.defaultPanelWidth - 44, height: 100))
            docView.translatesAutoresizingMaskIntoConstraints = false
            docView.addSubview(listStack)
            scroll.documentView = docView
            NSLayoutConstraint.activate([
                listStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
                listStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
                listStack.topAnchor.constraint(equalTo: docView.topAnchor),
                listStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
                docView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            ])
            docView.layoutSubtreeIfNeeded()
            let contentHeight = min(168, max(32, listStack.fittingSize.height))
            let maxScrollY = max(0, listStack.fittingSize.height - contentHeight)
            let clampedScrollY = max(0, min(savedRecentDrawerScrollY, maxScrollY))
            scroll.contentView.scroll(to: NSPoint(x: 0, y: clampedScrollY))
            scroll.reflectScrolledClipView(scroll.contentView)
            recentDrawerScrollView = scroll
            scrollContainer = scroll

            outer.addArrangedSubview(scroll)
            scroll.widthAnchor.constraint(equalTo: outer.widthAnchor).isActive = true
            scroll.heightAnchor.constraint(equalToConstant: contentHeight).isActive = true
        }

        let recallAllCount = state.settings.displayMode == .banner
            ? state.bannerReplayAllCount
            : min(state.recentItems.lazy.filter { !$0.isCurrentlyVisible }.count, 5)
        if recallAllCount >= 2 {
            let allBtn = PillActionButton(
                title: "사라진 최근 알림 모두 다시 보기 (\(recallAllCount)건)",
                leadingSymbol: "tray.and.arrow.up",
                fontSize: 11,
                iconSize: 11,
                height: 24,
                horizontalPadding: 10,
                cornerRadius: 7,
                baseAlpha: 0.16,
                hoverAlpha: 0.28,
                borderAlpha: 0.24,
                toolTip: "사라진 최근 알림 최대 \(recallAllCount)건을 한 번에 복원합니다",
                onTap: { [weak self] in
                    self?.callbacks.onReplayAllDisappeared()
                }
            )
            outer.addArrangedSubview(allBtn)
        }

        container.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            outer.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            outer.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            outer.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        return (container, outer, scrollContainer, listStack)
    }

    private func buildSecondaryRecoveryRow(state: QuickControlState) -> NSView {
        var views: [NSView] = []
        if state.settings.displayMode == .dedicatedBoard, let latest = state.dismissedHistory.first {
            let id = latest.id
            let session = shortcutSession
            let isStillOffered = { [weak self] in
                guard let self, self.isShown, self.isVisible, self.shortcutSession == session,
                      let state = self.currentState else { return false }
                return state.settings.displayMode == .dedicatedBoard && state.dismissedHistory.first?.id == id
            }
            let maskedTitle = ConversationLabel.title(latest.title, thread: latest.thread, masked: state.settings.masksNotificationContent)
            let undoBtn = PillActionButton(
                title: String(maskedTitle.prefix(14)),
                leadingSymbol: "arrow.uturn.backward",
                fontSize: 11,
                iconSize: 10.5,
                height: 24,
                horizontalPadding: 8,
                cornerRadius: 7,
                baseAlpha: 0.12,
                hoverAlpha: 0.24,
                borderAlpha: 0.20,
                toolTip: "방금 닫은 카드 되돌리기 (⌃⌥⌘Z)"
            )
            undoBtn.canPerformAction = isStillOffered
            undoBtn.performValidatedTap = { [weak self] in
                guard isStillOffered(), let self else { return false }
                return self.callbacks.onUndoDismissed(id)
            }
            self.undoRecoveryActionButton = undoBtn
            views.append(undoBtn)
        }
        if !state.snoozedCards.isEmpty {
            let snoozeBtn = PillActionButton(
                title: "보류 \(state.snoozedCards.count)건",
                leadingSymbol: "clock.fill",
                trailingSymbol: "chevron.down",
                fontSize: 11,
                iconSize: 10,
                height: 24,
                horizontalPadding: 8,
                cornerRadius: 7,
                baseAlpha: 0.14,
                hoverAlpha: 0.26,
                borderAlpha: 0.22,
                toolTip: "보류 중인 카드 목록 열기",
                onTap: { [weak self] in
                    guard let self, let current = self.currentState else { return }
                    self.showSnoozedMenu(state: current)
                }
            )
            self.snoozedMenuButton = snoozeBtn
            views.append(snoozeBtn)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        views.append(spacer)

        let row = NSStackView(views: views)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func buildAdaptiveControls(state: QuickControlState, increaseContrast: Bool) -> NSView {
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8

        let modeSeg = SegmentedPillControl(
            segments: [
                SegmentedPillControl.Segment(
                    title: "전용 보드",
                    isSelected: state.settings.displayMode == .dedicatedBoard,
                    toolTip: "지정 모니터에 항상 보드 표시",
                    onSelect: { [weak self] in self?.callbacks.onSelectDisplayMode(.dedicatedBoard) }
                ),
                SegmentedPillControl.Segment(
                    title: "배너",
                    isSelected: state.settings.displayMode == .banner,
                    toolTip: "알림 도착 시 토스트 배너 표시",
                    onSelect: { [weak self] in self?.callbacks.onSelectDisplayMode(.banner) }
                ),
            ],
            increaseContrast: increaseContrast
        )
        let modeRow = labeledControlRow(title: "표시 방식", control: modeSeg, increaseContrast: increaseContrast)
        segmentedRowLabels.append("표시 방식")
        stack.addArrangedSubview(modeRow)
        modeRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let fontStepper = FontScaleStepperControl(
            percent: state.settings.fontScalePercent,
            increaseContrast: increaseContrast,
            onChange: { [weak self] percent in self?.callbacks.onSelectFontScalePercent(percent) }
        )
        fontScaleStepper = fontStepper
        let fontRow = labeledControlRow(title: "글자 크기", control: fontStepper, increaseContrast: increaseContrast)

        if state.settings.displayMode == .dedicatedBoard {
            let isWindowMode = state.settings.boardPlacement == .window
            let placementSeg = SegmentedPillControl(
                segments: [
                    SegmentedPillControl.Segment(
                        title: BoardPlacement.fullScreen.displayTitle,
                        isSelected: !isWindowMode,
                        toolTip: "대상 모니터 전체에 보드 표시",
                        onSelect: { [weak self] in self?.callbacks.onSelectBoardPlacement(.fullScreen) }
                    ),
                    SegmentedPillControl.Segment(
                        title: BoardPlacement.window.displayTitle,
                        isSelected: isWindowMode,
                        toolTip: "크기 조절·드래그할 수 있는 창으로 표시",
                        onSelect: { [weak self] in self?.callbacks.onSelectBoardPlacement(.window) }
                    ),
                ],
                increaseContrast: increaseContrast
            )
            let placementRow = labeledControlRow(title: "보드 배치", control: placementSeg, increaseContrast: increaseContrast)
            segmentedRowLabels.append("보드 배치")
            stack.addArrangedSubview(placementRow)
            placementRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            if isWindowMode {
                let onTop = state.settings.boardWindowAlwaysOnTop
                let onTopSeg = SegmentedPillControl(
                    segments: [
                        SegmentedPillControl.Segment(
                            title: "끔",
                            isSelected: !onTop,
                            toolTip: "다른 앱 창에 가려질 수 있음",
                            onSelect: { [weak self] in
                                if onTop { self?.callbacks.onToggleBoardWindowAlwaysOnTop() }
                            }
                        ),
                        SegmentedPillControl.Segment(
                            title: "켬",
                            isSelected: onTop,
                            toolTip: "보드 창을 항상 다른 창 위에 표시",
                            onSelect: { [weak self] in
                                if !onTop { self?.callbacks.onToggleBoardWindowAlwaysOnTop() }
                            }
                        ),
                    ],
                    increaseContrast: increaseContrast
                )
                let onTopRow = labeledControlRow(title: "항상 위", control: onTopSeg, increaseContrast: increaseContrast)
                segmentedRowLabels.append("항상 위")
                stack.addArrangedSubview(onTopRow)
                onTopRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

                let resetBtn = PillActionButton(
                    title: "위치·크기 초기화",
                    leadingSymbol: "arrow.counterclockwise",
                    fontSize: 11,
                    iconSize: 10,
                    height: 24,
                    horizontalPadding: 9,
                    cornerRadius: 8,
                    baseAlpha: 0.12,
                    hoverAlpha: 0.24,
                    borderAlpha: 0.20,
                    toolTip: DedicatedBoardPanel.resetWindowFrameTitle,
                    onTap: { [weak self] in self?.callbacks.onResetBoardWindowFrame() }
                )
                resetBtn.isEnabled = state.canResetBoardWindowFrame
                boardWindowResetButton = resetBtn
                let resetSpacer = NSView()
                resetSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
                let resetControl = NSStackView(views: [resetBtn, resetSpacer])
                resetControl.orientation = .horizontal
                resetControl.alignment = .centerY
                let resetRow = labeledControlRow(title: "보드 창", control: resetControl, increaseContrast: increaseContrast)
                stack.addArrangedSubview(resetRow)
                resetRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }

            segmentedRowLabels.append("글자 크기")
            stack.addArrangedSubview(fontRow)
            fontRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        } else {
            let durSeg = SegmentedPillControl(
                segments: [
                    ("4초", 4.0),
                    ("6초", 6.0),
                    ("10초", 10.0),
                    ("유지", 0.0),
                ].map { label, sec in
                    SegmentedPillControl.Segment(
                        title: label,
                        isSelected: state.settings.toastDuration == sec,
                        onSelect: { [weak self] in self?.callbacks.onSelectDuration(sec) }
                    )
                },
                increaseContrast: increaseContrast
            )
            let durRow = labeledControlRow(title: "표시 시간", control: durSeg, increaseContrast: increaseContrast)
            segmentedRowLabels.append("표시 시간")
            stack.addArrangedSubview(durRow)
            durRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            segmentedRowLabels.append("글자 크기")
            stack.addArrangedSubview(fontRow)
            fontRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            let posSeg = SegmentedPillControl(
                segments: [
                    ("우상단", BannerPosition.topRight),
                    ("좌상단", BannerPosition.topLeft),
                    ("중앙", BannerPosition.topCenter),
                    ("우하단", BannerPosition.bottomRight),
                ].map { label, pos in
                    SegmentedPillControl.Segment(
                        title: label,
                        isSelected: state.settings.bannerPosition == pos,
                        onSelect: { [weak self] in self?.callbacks.onSelectBannerPosition(pos) }
                    )
                },
                increaseContrast: increaseContrast
            )
            let posRow = labeledControlRow(title: "표시 위치", control: posSeg, increaseContrast: increaseContrast)
            segmentedRowLabels.append("표시 위치")
            stack.addArrangedSubview(posRow)
            posRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func labeledControlRow(title: String, control: NSView, increaseContrast: Bool) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        label.textColor = BoardColors.textWhite(alpha: increaseContrast ? 0.92 : 0.78)
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.widthAnchor.constraint(equalToConstant: 64).isActive = true

        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.setAccessibilityTitleUIElement(label)

        let row = NSStackView(views: [label, control])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        return row
    }

    private func buildFooterRow() -> NSView {
        let settingsBtn = PillActionButton(
            title: "세부 설정…",
            leadingSymbol: "gearshape.fill",
            fontSize: 11.5,
            iconSize: 11,
            height: 26,
            horizontalPadding: 10,
            cornerRadius: 8,
            baseAlpha: 0.14,
            hoverAlpha: 0.26,
            borderAlpha: 0.22,
            toolTip: "필터 · 숨긴 대화방 · 단축키 · 로그인 항목 세부 설정 (⌘,)",
            onTap: { [weak self] in
                self?.dismiss()
                self?.callbacks.onOpenSettingsWindow()
            }
        )
        self.openSettingsButton = settingsBtn

        let quitBtn = PillActionButton(
            title: "종료",
            leadingSymbol: "power",
            fontSize: 11.5,
            iconSize: 11,
            height: 26,
            horizontalPadding: 10,
            cornerRadius: 8,
            baseAlpha: 0.10,
            hoverAlpha: 0.22,
            borderAlpha: 0.16,
            toolTip: "DoorayBoard 종료 (⌘Q)",
            onTap: { [weak self] in
                self?.dismiss()
                self?.callbacks.onQuit()
            }
        )
        let row = NSStackView(views: [settingsBtn, NSView(), quitBtn])
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func makeSeparator(increaseContrast: Bool) -> NSView {
        let sep = NSView()
        sep.translatesAutoresizingMaskIntoConstraints = false
        sep.wantsLayer = true
        sep.layer?.backgroundColor = NSColor.white.withAlphaComponent(increaseContrast ? 0.28 : 0.12).cgColor
        sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return sep
    }

    // MARK: - Child Pop-Up Menus (Guarded against self-dismiss)

    private func showDisplayMenu(state: QuickControlState) {
        let menu = NSMenu()
        for display in state.displays {
            let name = ScreenBridge.selectionName(for: display, among: state.displays)
            let mainTag = display.isPrimary ? " · 주 모니터" : ""
            let item = NSMenuItem(
                title: "\(name) (\(Int(display.frame.width))×\(Int(display.frame.height))\(mainTag))",
                action: #selector(displayMenuItemSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = display
            item.state = (state.resolvedDisplay == display) ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let customItem = NSMenuItem(title: "모니터 이름 직접 입력…", action: #selector(customDisplaySelected), keyEquivalent: "")
        customItem.target = self
        menu.addItem(customItem)

        isPopupMenuOpen = true
        removeEscapeDismiss()
        if let btn = monitorButton {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: btn)
            btn.syncHoverFromCursor()
        } else if let contentView {
            let anchorPt = NSPoint(x: frame.width - 148, y: frame.height - 38)
            menu.popUp(positioning: nil, at: anchorPt, in: contentView)
        }
        isPopupMenuOpen = false
        installEscapeDismiss()
    }

    private func showSnoozedMenu(state: QuickControlState) {
        let menu = NSMenu()
        let sorted = state.snoozedCards.sorted { $0.wakeAt < $1.wakeAt }
        let now = nowProvider()
        for entry in sorted {
            let timeStr = ContextualSnoozeHelper.formatWakeTime(entry.wakeAt, relativeTo: now, calendar: state.calendar)
            let displayTitle = ConversationLabel.title(entry.card.title, thread: entry.card.thread, masked: state.settings.masksNotificationContent)
            let item = NSMenuItem(
                title: "\(displayTitle) (\(timeStr) 복귀 · 지금 보기)",
                action: #selector(wakeSnoozedMenuItemSelected(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = entry.card.id.uuidString
            menu.addItem(item)
        }
        if sorted.count > 1 {
            menu.addItem(.separator())
            let allItem = NSMenuItem(title: "모든 보류 알림 지금 보기", action: #selector(wakeAllSnoozedSelected), keyEquivalent: "")
            allItem.target = self
            menu.addItem(allItem)
        }
        isPopupMenuOpen = true
        removeEscapeDismiss()
        openSnoozedMenu = menu
        if let btn = snoozedMenuButton {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: btn)
            btn.syncHoverFromCursor()
        } else if let contentView {
            menu.popUp(positioning: nil, at: NSPoint(x: 16, y: 120), in: contentView)
        }
        openSnoozedMenu = nil
        isPopupMenuOpen = false
        installEscapeDismiss()
    }

    @objc private func displayMenuItemSelected(_ sender: NSMenuItem) {
        guard let display = sender.representedObject as? DisplayDescriptor else { return }
        callbacks.onSelectDisplay(display.name, display.displayId, display.uuid)
    }

    @objc private func customDisplaySelected() {
        dismiss()
        callbacks.onPromptCustomDisplay()
    }

    @objc private func wakeSnoozedMenuItemSelected(_ sender: NSMenuItem) {
        guard let str = sender.representedObject as? String,
              let id = UUID(uuidString: str),
              currentState?.snoozedCards.contains(where: { $0.card.id == id }) == true else { return }
        callbacks.onWakeSnoozedCard(id)
    }

    @objc private func wakeAllSnoozedSelected() {
        callbacks.onWakeAllSnoozed()
    }

    // MARK: - Click-Outside & ESC Dismissal Monitors

    private func installDismissMonitors() {
        var newMonitors: [Any] = []

        let globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShown, !self.isPopupMenuOpen else { return }
                let pt = NSEvent.mouseLocation
                if !self.frame.contains(pt) && !self.currentAnchorRect.contains(pt) {
                    self.dismiss()
                }
            }
        }
        if let globalClickMonitor {
            newMonitors.append(globalClickMonitor)
        }

        let localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isShown, !self.isPopupMenuOpen else { return event }
            let screenPt = NSEvent.mouseLocation
            if !self.frame.contains(screenPt) && !self.currentAnchorRect.contains(screenPt) {
                self.dismiss()
            }
            return event
        }
        if let localClickMonitor {
            newMonitors.append(localClickMonitor)
        }

        let localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isShown else { return event }
            if event.keyCode == 53 { // Escape
                self.dismiss()
                return nil
            }
            return event
        }
        if let localKeyMonitor {
            newMonitors.append(localKeyMonitor)
        }

        monitorBox.set(newMonitors)
    }

    private func removeDismissMonitors() {
        monitorBox.clear()
    }
}

// MARK: - Clickable Action Row (for P1 Jump & Inline Recent History)

@MainActor
private final class ClickableActionRow: NSView {
    private let onTap: (Bool) -> Bool
    private var trackingArea: NSTrackingArea?
    private let increaseContrast: Bool
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }
    private let titleLabel = NSTextField(labelWithString: "")
    private let accessibilityText: String

    init(
        badgeText: String,
        badgeColor: NSColor,
        title: String,
        trailingText: String?,
        isActiveDot: Bool,
        increaseContrast: Bool,
        toolTip: String? = nil,
        onTap: @escaping (Bool) -> Bool
    ) {
        self.increaseContrast = increaseContrast
        self.onTap = onTap
        var parts = [badgeText, title]
        if isActiveDot {
            parts.append("표시 중")
        }
        if let trailingText, !trailingText.isEmpty {
            parts.append(trailingText)
        }
        self.accessibilityText = parts.joined(separator: ", ")
        super.init(frame: .zero)
        self.toolTip = toolTip
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true

        let badgeView = NSView()
        badgeView.translatesAutoresizingMaskIntoConstraints = false
        badgeView.wantsLayer = true
        badgeView.layer?.cornerRadius = 4
        badgeView.layer?.backgroundColor = badgeColor.withAlphaComponent(0.28).cgColor
        badgeView.setContentHuggingPriority(.required, for: .horizontal)
        badgeView.setContentCompressionResistancePriority(.required, for: .horizontal)

        let badgeLbl = NSTextField(labelWithString: badgeText)
        badgeLbl.translatesAutoresizingMaskIntoConstraints = false
        badgeLbl.font = NSFont.systemFont(ofSize: 9.5, weight: .bold)
        badgeLbl.textColor = badgeColor.blended(withFraction: 0.40, of: .white) ?? .white
        badgeLbl.setContentHuggingPriority(.required, for: .horizontal)
        badgeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        badgeView.addSubview(badgeLbl)
        NSLayoutConstraint.activate([
            badgeLbl.leadingAnchor.constraint(equalTo: badgeView.leadingAnchor, constant: 5),
            badgeLbl.trailingAnchor.constraint(equalTo: badgeView.trailingAnchor, constant: -5),
            badgeLbl.topAnchor.constraint(equalTo: badgeView.topAnchor, constant: 1.5),
            badgeLbl.bottomAnchor.constraint(equalTo: badgeView.bottomAnchor, constant: -1.5),
        ])

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = BoardColors.textWhite(alpha: increaseContrast ? 0.98 : 0.90)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var rowViews: [NSView] = [badgeView, titleLabel]
        if isActiveDot {
            let activeDot = NSView()
            activeDot.translatesAutoresizingMaskIntoConstraints = false
            activeDot.wantsLayer = true
            activeDot.layer?.cornerRadius = 3
            activeDot.layer?.backgroundColor = NSColor.systemGreen.cgColor
            NSLayoutConstraint.activate([
                activeDot.widthAnchor.constraint(equalToConstant: 6),
                activeDot.heightAnchor.constraint(equalToConstant: 6),
            ])
            rowViews.append(activeDot)
        }
        if let trailingText, !trailingText.isEmpty {
            let timeLbl = NSTextField(labelWithString: trailingText)
            timeLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            timeLbl.textColor = BoardColors.textWhite(alpha: 0.52)
            timeLbl.setContentHuggingPriority(.required, for: .horizontal)
            timeLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
            rowViews.append(timeLbl)
        }

        let stack = NSStackView(views: rowViews)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = 6
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        if isPressed {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        } else if isHovered {
            layer?.backgroundColor = NSColor.white.withAlphaComponent(0.11).cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let inside = reinstallHoverTrackingArea(&trackingArea)
        if isHovered != inside { isHovered = inside }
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
    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt) else { return }
        isPressed = true
    }
    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        guard wasPressed else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if bounds.contains(pt) {
            _ = onTap(event.modifierFlags.contains(.option))
        }
    }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { accessibilityText }
    override func accessibilityHelp() -> String? { toolTip }
    override func accessibilityPerformPress() -> Bool {
        onTap(false)
    }
}
