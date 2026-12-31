import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class OverlayCoordinator: OverlayCoordinatorProtocol {
    var logger: (any LoggerPort)?
    private var interruptBoardMeasurement: (@Sendable () -> Void)?
    private var sampledGeometry: (frame: NSRect, scale: CGFloat)?
    private var releaseCheck: Task<Void, Never>?
    private let margin: CGFloat = 16
    private let gap: CGFloat = 10

    private var bannerDeliveries: [DoorayNotification] = []
    private var activeBanners: [BannerPanel] = []
    private weak var snoozingBanner: BannerPanel?
    private var fadingBanners: [ObjectIdentifier: BannerPanel] = [:]
    private var bannerDisplayMissing = false
    var bannerSummarizer: (any MessageSummarizerPort)?
    private var applyingEffects = false
    private weak var expandedBanner: BannerPanel?
    private var expandedDisplayID: UInt32?
    private var expansionClickMonitor: ExpansionClickMonitor?
    private weak var outsideClickExpansion: BannerPanel?

    private final class ExpansionClickMonitor {
        private let tokens: [Any]

        init(_ tokens: [Any]) {
            self.tokens = tokens
        }

        deinit {
            if Thread.isMainThread {
                tokens.forEach(NSEvent.removeMonitor)
            } else {
                nonisolated(unsafe) let tokens = self.tokens
                DispatchQueue.main.async {
                    tokens.forEach(NSEvent.removeMonitor)
                }
            }
        }
    }
    // VO-Shift-F5 can target any visible banner, not just the one announced by the menu.
    private var navigationPanels: [BannerPanel] = []
    private weak var navigationTarget: BannerPanel?
    private let pendingFocus = WorkItemBox()
    private var boardPanel: DedicatedBoardPanel?
    private var renderingBoard = false
    private var pendingBoardRender: Bool?
    private var boardRenderCancelled = false
    private var boardWindowUsedDisplayOverride = false
    private struct BoardWindowPlacement {
        let target: DisplayDescriptor
        let frame: DisplayRect
        let referenceVisibleFrame: DisplayRect

        init(target: DisplayDescriptor, frame: DisplayRect, referenceVisibleFrame: DisplayRect? = nil) {
            self.target = target
            self.frame = frame
            self.referenceVisibleFrame = referenceVisibleFrame ?? target.visibleFrame
        }
    }

    // The intended frame and its reference display survive temporary fits and panel teardown.
    private var boardWindowPlacement: BoardWindowPlacement?
    private var boardWindowLayoutDeferred = false
    var automaticallyPersistsWindowPlacement = true
    private var observedDisplays: [DisplayDescriptor]?
    private var latestSnapshot: BoardSnapshot = BoardSnapshot()
    private var isScreenLocked = false
    private var isDisplaySleeping = false

    private let displaysProvider: @MainActor () -> [DisplayDescriptor]
    private let settingsProvider: () -> SettingsSnapshot
    private let presenter: any BoardPresenterProtocol
    private let bannerPresenter: any BannerPresenterProtocol
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let mentionMatcher: any MentionRangeMatching
    private let snoozeOptionsProvider: @MainActor () -> [(title: String, wakeAt: Date)]
    private let nowProvider: () -> Date
    private let bannerUptimeProvider: () -> TimeInterval
    private let calendar: Calendar

    public var onActivationAction: ((ActivationAction) -> Bool)?
    var cardRoomOpening: ((UUID) -> CardRoomOpening)?
    var onBannerActivationSucceeded: ((UUID) -> Void)?
    var onReadCardActivationSucceeded: ((UUID) -> Void)?
    public var onPlayHighPrioritySound: (() -> Void)?
    public var onBannerDismissed: ((DoorayNotification) -> Void)?
    var onHideBannerStack: (() -> Void)?
    public var onBannerActivated: ((DoorayNotification, Bool) -> Void)?

    // Board interaction hooks for AppDelegate / Engine wiring
    public var onCardActivate: ((UUID, Bool) -> Void)?
    public var onCardDismiss: ((UUID) -> Void)?
    var resolveRoomRuleTarget: (DoorayNotification) -> RoomRuleTarget? = RoomRuleSelection.target
    var onChannelMute: ((RoomRuleTarget) -> Void)?
    var onChannelMuteTemporarily: ((RoomRuleTarget, TimeInterval) -> Void)?
    var onChannelUnmute: ((RoomRuleTarget) -> Void)?
    var onChannelUnmuteTemporary: ((RoomRuleTarget) -> Void)?
    public var onCardTogglePin: ((UUID) -> Void)?
    public var onCardSnooze: ((UUID, SnoozeSchedule) -> Void)?
    public var onWakeSnoozedCard: ((UUID) -> Void)?
    public var onWakeAllSnoozed: (() -> Void)?
    public var onDismissBotCards: (() -> Void)?
    public var onHideBoard: (() -> Void)?
    public var onSelectDisplay: ((DisplayDescriptor) -> Void)?
    public var onSelectBoardPlacement: ((BoardPlacement) -> Void)?
    public var onToggleBoardWindowAlwaysOnTop: (() -> Void)?
    public var onPromptCustomDisplay: (() -> Void)?
    public var onOpenSettingsMenu: ((NSView) -> Void)?
    public var onOpenMessenger: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var onPauseDuration: ((Int) -> Void)?
    public var onTogglePrivacyMode: (() -> Void)?
    public var onToggleVIPChannel: ((RoomRuleTarget) -> Void)?
    public var onResetFilterToAll: (() -> Void)?
    public var onCycleFilterMode: (() -> Void)?
    public var onPauseStateTransition: (() -> Void)?
    public var onUndoDismissed: (() -> Void)?
    var onRecallBoardNotification: ((UUID) -> Void)?
    public var onRestoreDismissedCard: ((UUID) -> Void)?
    public var onShowCatchUpArrivals: (() -> Void)?
    public var onClearAll: ((Bool) -> Void)?
    /// Window-mode frame and reference visible area, plus the holding display when it changed.
    public var onBoardWindowFrameCommitted: ((_ frame: DisplayRect, _ referenceVisibleFrame: DisplayRect?, _ movedToDisplay: DisplayDescriptor?) -> Void)?
    /// Board menu / VoiceOver requests; the session coordinator answers with `resetBoardWindowFrame()` /
    /// `stepResizeBoardWindow(grow:)`.
    public var onResetBoardWindowFrame: (() -> Void)?
    public var onStepResizeBoardWindow: ((_ grow: Bool) -> Void)?

    public var activeBannerCount: Int { bannerDisplayMissing ? 0 : activeBanners.count }
    var isBoardPresented: Bool { boardPanel?.isVisible == true }
    var presentedBannerDeliveries: [DoorayNotification] {
        activeBanners.filter(\.isVisible).flatMap(\.groupedNotifications)
    }
    func topmostBannerId(position: BannerPosition) -> UUID? {
        // Match the direction of layoutBanners, independent of in-flight window animations.
        let panel = position == .bottomRight
            ? activeBanners.first(where: \.isVisible)
            : activeBanners.last(where: \.isVisible)
        return panel?.notification.id
    }
    public func beginBannerNavigation() -> PillActionButton? {
        if navigationPanels.isEmpty {
            guard let panel = activeBanners.last(where: { $0.navigationButton != nil }) else { return nil }
            navigationTarget = panel
            // Include already-presented overflow so it can return during navigation, but defer new arrivals.
            navigationPanels = activeBanners.filter { !$0.awaitingPresentation }
            for panel in navigationPanels { panel.beginNavigation() }
        }
        guard let target = navigationTarget?.navigationButton else {
            endBannerNavigation()
            return nil
        }
        // Activation can be declined. Never leave timers and new arrivals suspended.
        let expiry = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.endBannerNavigation() }
        }
        pendingFocus.replace(with: expiry)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: expiry)
        return target
    }

    public var bannerAccessibilityFocus: PillActionButton? {
        pendingFocus.isPending ? nil : navigationTarget?.navigationButton
    }

    public func takeBannerFocusTarget(applicationActive: Bool) -> PillActionButton? {
        guard applicationActive, pendingFocus.isPending else { return nil }
        pendingFocus.cancel()
        guard let button = bannerAccessibilityFocus else {
            endBannerNavigation()
            return nil
        }
        return button
    }

    public func endBannerNavigation() {
        guard !navigationPanels.isEmpty else { return }
        finishNavigation()
        relayoutIfNeeded()
    }

    private func finishNavigation() {
        pendingFocus.cancel()
        let panels = navigationPanels
        navigationPanels = []
        navigationTarget = nil
        for panel in panels { panel.endNavigation() }
    }

    private func retireBanner(_ panel: BannerPanel) {
        panel.discardSummary(using: bannerSummarizer, repaint: false)
        let wasExpanded = expandedBanner === panel
        if wasExpanded { clearExpansion() }
        activeBanners.removeAll { $0 === panel }
        panel.showNavigationEnd { [weak self, weak panel] in
            guard panel?.navigating == true else { return }
            self?.endBannerNavigation()
        }
    }

    public var boardPanelForTesting: DedicatedBoardPanel? { boardPanel }
    public var activeBannerPanelsForTesting: [BannerPanel] { activeBanners }
    public private(set) var bannerReassertCountForTesting: Int = 0

    public init(
        displaysProvider: (@MainActor () -> [DisplayDescriptor])? = nil,
        settingsProvider: @escaping () -> SettingsSnapshot = { SettingsSnapshot() },
        presenter: any BoardPresenterProtocol = DefaultBoardPresenter(),
        bannerPresenter: any BannerPresenterProtocol = DefaultBannerPresenter(),
        motionInputProvider: (@MainActor () -> AccessibilityMotionInput)? = nil,
        mentionMatcher: any MentionRangeMatching = DefaultMentionRangeMatcher(),
        snoozeOptionsProvider: (@MainActor () -> [(title: String, wakeAt: Date)])? = nil,
        nowProvider: @escaping () -> Date = { Date() },
        bannerUptimeProvider: @escaping () -> TimeInterval = { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 },
        calendar: Calendar = .autoupdatingCurrent,
        onActivationAction: ((ActivationAction) -> Bool)? = nil,
        onPlayHighPrioritySound: (() -> Void)? = nil
    ) {
        self.displaysProvider = displaysProvider ?? { ScreenBridge.descriptors() }
        self.settingsProvider = settingsProvider
        self.presenter = presenter
        self.bannerPresenter = bannerPresenter
        self.motionInputProvider = motionInputProvider ?? { SystemAccessibilityMotionReader.current() }
        self.mentionMatcher = mentionMatcher
        self.snoozeOptionsProvider = snoozeOptionsProvider ?? { BoardFormatters.contextualSnoozeOptions(now: nowProvider(), calendar: calendar) }
        self.nowProvider = nowProvider
        self.bannerUptimeProvider = bannerUptimeProvider
        self.calendar = calendar
        self.onActivationAction = onActivationAction
        self.onPlayHighPrioritySound = onPlayHighPrioritySound
    }

    public func apply(_ effects: [BoardEffect]) {
        let nested = applyingEffects
        applyingEffects = true
        defer {
            applyingEffects = nested
            if !nested { refreshBannerSummaries() }
        }
        var needsReconciliation = false
        var needsLayout = false
        let lastRenderIdx = effects.lastIndex {
            if case .renderBoard = $0 { return true }
            return false
        }
        for (idx, effect) in effects.enumerated() {
            switch effect {
            case .renderBoard(let snapshot):
                latestSnapshot = snapshot
                if idx == lastRenderIdx {
                    renderBoardIfEligible()
                }

            case .showBanner(let notification):
                guard !isScreenLocked, !latestSnapshot.isScreenLocked else { continue }
                closeBoardPanel()
                let finish = logger?.beginMemoryMeasurement(.bannerShow)
                defer { finish?() }
                var arrivingID: UUID?
                if let idx = bannerDeliveries.firstIndex(where: { $0.id == notification.id }) {
                    bannerDeliveries[idx] = notification
                } else {
                    bannerDeliveries.append(notification)
                    arrivingID = notification.id
                }
                reconcileBanners(arrivingID: arrivingID)
                needsReconciliation = false
                needsLayout = true

            case .updateBanner(let notification):
                guard !isScreenLocked, !latestSnapshot.isScreenLocked,
                      let idx = bannerDeliveries.firstIndex(where: { $0.id == notification.id }) else { continue }
                bannerDeliveries[idx] = notification
                needsReconciliation = true

            case .replaceBannerReceiptRow(let id, let replacements):
                guard !isScreenLocked, !latestSnapshot.isScreenLocked,
                      let idx = bannerDeliveries.firstIndex(where: { $0.id == id }) else { continue }
                bannerDeliveries.replaceSubrange(idx...idx, with: replacements)
                needsReconciliation = true

            case .dismissBanner(let id):
                if let idx = bannerDeliveries.firstIndex(where: { $0.id == id }) {
                    bannerDeliveries.remove(at: idx)
                    needsReconciliation = true
                }

            case .dismissAllBanners:
                dismissAllBanners(animated: true)
                needsReconciliation = false

            case .executeActivation(let action):
                _ = onActivationAction?(action)

            case .executeReadCardActivation(let action, let id):
                if onActivationAction?(action) == true { onReadCardActivationSucceeded?(id) }

            case .executeBannerActivation(let action, let id):
                guard onActivationAction?(action) == true else { break }
                if navigationPanels.contains(where: { $0.containsNotification(id: id) }) {
                    finishNavigation()
                }
                onBannerActivationSucceeded?(id)

            case .playHighPrioritySound:
                onPlayHighPrioritySound?()

            case .requestAttachmentEnrichment,
                 .scheduleNextSnoozeWake,
                 .notifyActiveCountChanged,
                 .requestCardSummary,
                 .cancelCardSummary:
                break
            }
        }
        if needsReconciliation {
            let finish = logger?.beginMemoryMeasurement(.bannerUpdate)
            reconcileBanners()
            finish?()
        }
        if needsReconciliation || needsLayout { relayoutIfNeeded() }
    }

    public func setScreenLocked(_ locked: Bool) {
        setScreenLocked(locked, renderIfEligible: true)
    }

    public func setScreenLocked(_ locked: Bool, renderIfEligible: Bool) {
        guard isScreenLocked != locked else { return }
        isScreenLocked = locked
        latestSnapshot.isScreenLocked = locked
        if locked {
            closeBoardPanel()
            dismissAllBanners(animated: false)
        } else if renderIfEligible {
            renderBoardIfEligible()
        }
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        if sleeping {
            boardPanel?.suspendInput()
            boardPanel?.orderOut(nil)
            interruptBoardSampling()
        }
        boardPanel?.setDisplaySleeping(sleeping)
        if sleeping {
            finishFadingBanners()
            finishNavigation()
            clearExpansion()
        }
        for panel in activeBanners {
            panel.setDisplaySleeping(sleeping)
            if sleeping { panel.orderOut(nil) }
        }
        if !sleeping, !activeBanners.isEmpty {
            relayoutIfNeeded()
        } else {
            refreshBannerSummaries()
        }
    }

    public func stop() {
        boardRenderCancelled = true
        pendingBoardRender = nil
        closeBoardPanel()
        boardWindowPlacement = nil
        boardWindowUsedDisplayOverride = false
        interruptBoardSampling()
        releaseCheck?.cancel()
        releaseCheck = nil
        dismissAllBanners(animated: false)
    }

    public func refreshAppearance() {
        let settings = settingsProvider()
        // Don't repaint a window that's already closing; remove its unmasked surface immediately.
        if settings.masksNotificationContent || (!fadingBanners.isEmpty && MotionPolicy.shouldReduceMotion(input: motionInputProvider())) {
            finishFadingBanners()
        }
        if !activeBanners.isEmpty, MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            for panel in activeBanners { panel.cancelArrival() }
        }
        boardPanel?.refreshAppearance(settings: settings)
        for panel in activeBanners {
            panel.updateSettings(settings, updateFrameImmediately: false)
        }
        if !activeBanners.isEmpty {
            relayoutIfNeeded()
        }
    }

    func refreshOpenActionLabels() {
        expandedBanner?.refreshOpenActionTitle()
        boardPanel?.refreshOpenActionHints()
    }

    public func refreshSharingType() {
        let hide = settingsProvider().hideFromScreenSharing
        boardPanel?.updateSharingType(hideFromScreenSharing: hide)
        for panel in activeBanners {
            panel.updateSharingType(hideFromScreenSharing: hide)
        }
        for panel in fadingBanners.values {
            panel.updateSharingType(hideFromScreenSharing: hide)
        }
        for panel in navigationPanels where !activeBanners.contains(where: { $0 === panel }) {
            panel.updateSharingType(hideFromScreenSharing: hide)
        }
    }

    func updateBoardShortcutHints(enabled: Bool) {
        boardPanel?.updateShortcutHints(enabled: enabled)
    }

    public func syncBoardHeaderHover() {
        boardPanel?.syncHeaderHoverFromCursor()
    }

    public func refreshClock() {
        boardPanel?.refreshClock()
        for panel in activeBanners {
            panel.refreshClock()
        }
    }

    public func refreshPauseState() {
        boardPanel?.refreshPauseState(settings: settingsProvider())
    }

    public func showCatchUpToast(count: Int) {
        guard count > 0 else { return }
        boardPanel?.showCatchUpToast(count: count) { [weak self] in
            self?.onShowCatchUpArrivals?()
        }
    }

    public func refreshBoardIfEligible() {
        renderBoardIfEligible()
    }

    func refreshBoardRecall(from snapshot: BoardSnapshot) {
        guard snapshot.displayMode == .dedicatedBoard, !snapshot.isScreenLocked, !snapshot.isBoardHidden,
              let boardPanel else { return }
        latestSnapshot.recentNotifications = snapshot.recentNotifications
        boardPanel.refreshRecallHistory(snapshot.recentNotifications)
    }

    public func bringBannersToFrontIfNeeded() {
        guard !isScreenLocked, !latestSnapshot.isScreenLocked, !isDisplaySleeping,
              !activeBanners.isEmpty, navigationPanels.isEmpty else { return }
        bannerReassertCountForTesting += 1
        for panel in activeBanners where !panel.isSpaceHidden {
            panel.ensureAlwaysOnTop()
        }
    }

    func prioritizeSpaceHiddenBanner(id: UUID) {
        guard let index = activeBanners.firstIndex(where: { $0.isSpaceHidden && $0.containsNotification(id: id) }) else { return }
        // Layout sheds the oldest panels first. Move the panel, not its deliveries or its timer.
        activeBanners.append(activeBanners.remove(at: index))
        if navigationPanels.isEmpty { clearExpansion() }
    }

    package func currentDisplays() -> [DisplayDescriptor] {
        observedDisplays ?? displaysProvider()
    }

    func withCurrentDisplays(_ update: ([DisplayDescriptor]) -> Void) {
        let previous = observedDisplays
        let displays = currentDisplays()
        observedDisplays = displays
        defer { observedDisplays = previous }
        update(displays)
    }

    private var displayChangePending = false

    func prepareForDisplayObservation(pending: Bool = false) {
        displayChangePending = pending
        finishFadingBanners()
        boardPanel?.suspendInput()
        for panel in activeBanners {
            panel.suspendInput()
            panel.cancelArrival()
        }
        for panel in navigationPanels {
            panel.suspendInput()
            panel.cancelArrival()
        }
    }

    func prepareForDisplayProfileChange() {
        finishFadingBanners()
        clearExpansion()
        finishNavigation()
        let settings = settingsProvider()
        if boardPanel?.placement != .fullScreen || settings.boardPlacement != .fullScreen
            || settings.displayMode != .dedicatedBoard || settings.isBoardHidden
            || isScreenLocked || isDisplaySleeping || resolveTargetDisplay(settings: settings) == nil {
            closeBoardPanel()
        }
        boardWindowLayoutDeferred = false
        boardWindowPlacement = nil
        boardWindowUsedDisplayOverride = false
        for panel in activeBanners {
            panel.setSpaceHidden(true)
            panel.orderOut(nil)
        }
    }

    public func relayoutIfNeeded() {
        relayoutIfNeeded(persistWindowPlacement: automaticallyPersistsWindowPlacement)
    }

    func relayoutIfNeeded(persistWindowPlacement: Bool) {
        let settings = settingsProvider()
        if settings.displayMode == .dedicatedBoard {
            renderBoardIfEligible(persistWindowPlacement: persistWindowPlacement)
        }
        // Arrivals can still be reconciled after the sleep notification, but only wake can present them.
        guard !isDisplaySleeping, !displayChangePending, !activeBanners.isEmpty || !navigationPanels.isEmpty else { return }
        guard let display = resolveTargetDisplay(settings: settings) else {
            bannerDisplayMissing = true
            for panel in activeBanners {
                panel.setSpaceHidden(true)
                panel.orderOut(nil)
            }
            clearExpansion()
            finishNavigation()
            return
        }
        bannerDisplayMissing = false
        layoutBanners(in: display, settings: settings)
    }

    // MARK: - Board Panel Management

    private func resolveTargetDisplay(settings: SettingsSnapshot) -> DisplayDescriptor? {
        resolveTargetDisplay(settings: settings, displays: currentDisplays())
    }

    private func resolveTargetDisplay(settings: SettingsSnapshot, displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        ScreenMatcher.resolveTargetDisplay(for: settings, in: displays)
    }

    func resolvesToSameSavedDisplay(_ old: SettingsSnapshot, _ new: SettingsSnapshot) -> Bool {
        let displays = currentDisplays()
        var old = old
        old.cliDisplayOverride = nil
        guard let oldDisplay = resolveTargetDisplay(settings: old, displays: displays),
              let newDisplay = resolveTargetDisplay(settings: new, displays: displays) else { return false }
        return BoardWindowGeometry.isSameDisplay(oldDisplay, newDisplay)
    }

    private func renderBoardIfEligible(persistWindowPlacement: Bool? = nil) {
        pendingBoardRender = persistWindowPlacement ?? automaticallyPersistsWindowPlacement
        guard !renderingBoard else { return }
        renderingBoard = true
        defer { renderingBoard = false }
        while let persist = pendingBoardRender {
            pendingBoardRender = nil
            boardRenderCancelled = false
            renderBoard(latestSnapshot, persistWindowPlacement: persist)
        }
    }

    private func renderBoard(_ snapshot: BoardSnapshot, persistWindowPlacement: Bool) {
        let settings = settingsProvider()
        let shouldShow = !isScreenLocked
            && !snapshot.isScreenLocked
            && settings.displayMode == .dedicatedBoard
            && snapshot.displayMode == .dedicatedBoard
            && !snapshot.isBoardHidden
            && !settings.isBoardHidden

        let displays = currentDisplays()
        guard shouldShow, let display = resolveTargetDisplay(settings: settings, displays: displays),
              display.frame.width > 0, display.frame.height > 0, display.frame.width.isFinite,
              display.frame.height.isFinite, display.frame.x.isFinite, display.frame.y.isFinite else {
            closeBoardPanel()
            return
        }

        dismissAllBanners(animated: false)

        // The sleep snapshot may arrive before the separate sleep callback.
        // Cancel an interrupted gesture before reading the panel's frame or interaction state.
        let sleeping = isDisplaySleeping || snapshot.isDisplaySleeping
        guard !sleeping || boardPanel != nil else { return }
        if sleeping {
            boardPanel?.suspendInput()
            boardPanel?.orderOut(nil)
            interruptBoardSampling()
        }
        boardPanel?.setDisplaySleeping(sleeping)

        boardWindowLayoutDeferred = false
        let placement = settings.boardPlacement
        let boardRect: NSRect
        var placedFrameToPersist: DisplayRect?
        switch placement {
        case .fullScreen:
            boardWindowPlacement = nil
            boardRect = NSRect(displayRect: display.frame)
        case .window:
            if let existing = boardPanel, existing.isWindowInteractionActive {
                // Keep the live frame until mouse-up, even if the press hasn't become a drag.
                boardWindowLayoutDeferred = boardWindowPlacement?.target != display
                boardRect = existing.frame
            } else {
                let usesDisplayOverride = settings.cliDisplayOverride != nil
                let returningToSavedPlacement = boardWindowUsedDisplayOverride && !usesDisplayOverride
                let previous = boardWindowPlacement.flatMap {
                    !returningToSavedPlacement && BoardWindowGeometry.isSameDisplay($0.target, display) ? $0 : nil
                }
                // Resolve from saved settings when leaving the temporary display, not from its visible frame.
                let current = previous?.frame ?? boardPanel.flatMap { panel -> DisplayRect? in
                    guard panel.placement == .window, !returningToSavedPlacement else { return nil }
                    return DisplayRect(nsRect: panel.frame)
                }
                boardWindowUsedDisplayOverride = usesDisplayOverride
                let reference = previous?.referenceVisibleFrame ?? (current == nil && !usesDisplayOverride
                    ? settings.boardWindowReferenceVisibleFrame : nil)
                let intended = current ?? settings.boardWindowFrame
                if let intended, let reference,
                   Self.losesVisibleArea(intended, from: reference, to: display.visibleFrame) {
                    // Keep the reference geometry until the original placement is usable again.
                    boardWindowPlacement = BoardWindowPlacement(target: display, frame: intended, referenceVisibleFrame: reference)
                    boardRect = NSRect(displayRect: BoardWindowGeometry.clamped(intended, into: display.visibleFrame))
                } else {
                    let resolved = BoardWindowGeometry.resolvePlacement(
                        current: current,
                        saved: settings.boardWindowFrame,
                        target: display,
                        displays: displays
                    )
                    let commitsPlacement = resolved.shouldPersist && !usesDisplayOverride && observedDisplays == nil
                        && persistWindowPlacement
                    // A temporary recenter must not become the starting frame for the next screen observation.
                    let intendedFrame = (resolved.shouldPersist && !commitsPlacement ? intended : nil)
                        ?? resolved.unclippedFrame ?? resolved.frame
                    boardWindowPlacement = BoardWindowPlacement(
                        target: display,
                        frame: intendedFrame,
                        referenceVisibleFrame: intended == intendedFrame ? reference : nil
                    )
                    boardRect = NSRect(displayRect: resolved.frame)
                    if commitsPlacement { placedFrameToPersist = resolved.frame }
                }
            }
        }

        let changingPlacement = boardPanel.map { $0.placement != placement } ?? false
        let changingFrame = boardPanel?.frame != boardRect
        if changingPlacement || changingFrame { interruptBoardSampling() }
        let opening = boardPanel == nil
        let finish = logger?.beginMemoryMeasurement(opening ? .boardOpen : .boardRender)
        defer {
            finish?()
            if opening {
                sampleBoardGeometry(.boardOpenFollowUp)
            } else if changingPlacement, boardPanel?.placement == placement {
                sampleBoardGeometry(placement == .fullScreen ? .boardFullScreenSettle : .boardWindowSettle)
            } else {
                sampleBoardGeometry(.boardRelayoutFollowUp)
            }
        }
        let wasVisible = boardPanel?.isVisible == true
        let panel = boardPanel ?? makeBoardPanel(frame: boardRect, settings: settings)
        guard !boardRenderCancelled, pendingBoardRender == nil, boardPanel === panel else { return }
        panel.applyPlacement(placement, alwaysOnTop: settings.boardWindowAlwaysOnTop)
        panel.updateSharingType(hideFromScreenSharing: settings.hideFromScreenSharing)
        panel.update(frame: boardRect, snapshot: snapshot, settings: settings,
                     highlightedCardId: snapshot.highlightedCardId, pulseHighPriority: snapshot.pulseHighPriority)
        guard !boardRenderCancelled, pendingBoardRender == nil, boardPanel === panel,
              !sleeping, !isDisplaySleeping, !displayChangePending,
              !panel.isRetired, !isScreenLocked, !latestSnapshot.isScreenLocked,
              !latestSnapshot.isBoardHidden, latestSnapshot.displayMode == .dedicatedBoard else { return }
        latestSnapshot.highlightedCardId = nil
        latestSnapshot.pulseHighPriority = false
        // A normal-level board must not jump above other windows on every update.
        if placement == .fullScreen || !panel.isVisible {
            panel.showWithoutActivating()
        } else {
            panel.resumeInputIfPresented()
        }
        guard !boardRenderCancelled, pendingBoardRender == nil, boardPanel === panel else { return }
        if !wasVisible, panel.isVisible {
            logger?.log("board", "presented")
        }
        if let placedFrameToPersist {
            onBoardWindowFrameCommitted?(placedFrameToPersist, display.visibleFrame, nil)
        }
    }

    private static func losesVisibleArea(_ frame: DisplayRect, from previous: DisplayRect, to current: DisplayRect) -> Bool {
        guard previous != current else { return false }
        // Preserve deliberate overhang: only test the part of the window the display used to show.
        let previouslyVisible = NSRect(displayRect: frame).intersection(NSRect(displayRect: previous))
        return !previouslyVisible.isEmpty && !NSRect(displayRect: current).contains(previouslyVisible)
    }

    private func makeBoardPanel(frame: NSRect, settings: SettingsSnapshot) -> DedicatedBoardPanel {
        let panel = DedicatedBoardPanel(
            frame: frame,
            settings: settings,
            presenter: presenter,
            mentionMatcher: mentionMatcher,
            motionInputProvider: motionInputProvider,
            snoozeOptionsProvider: snoozeOptionsProvider,
            displaysProvider: { [weak self] in self?.currentDisplays() ?? [] },
            nowProvider: nowProvider,
            calendar: calendar
        )
        if boardRenderCancelled {
            panel.close()
            return panel
        }
        boardPanel = panel
        wireBoardCallbacks(panel)
        return panel
    }

    private func wireBoardCallbacks(_ panel: DedicatedBoardPanel) {
        panel.onCardActivate = { [weak self] id, opt in self?.onCardActivate?(id, opt) }
        panel.cardRoomOpening = cardRoomOpening
        panel.onCardDismiss = { [weak self] id in self?.onCardDismiss?(id) }
        panel.resolveRoomRuleTarget = resolveRoomRuleTarget
        panel.onChannelMute = { [weak self] target in self?.onChannelMute?(target) }
        panel.onChannelMuteTemporarily = { [weak self] target, dur in self?.onChannelMuteTemporarily?(target, dur) }
        panel.onChannelUnmute = { [weak self] target in self?.onChannelUnmute?(target) }
        panel.onChannelUnmuteTemporary = { [weak self] target in self?.onChannelUnmuteTemporary?(target) }
        panel.onCardTogglePin = { [weak self] id in self?.onCardTogglePin?(id) }
        panel.onCardSnooze = { [weak self] id, schedule in self?.onCardSnooze?(id, schedule) }
        panel.onWakeSnoozedCard = { [weak self] id in self?.onWakeSnoozedCard?(id) }
        panel.onWakeAllSnoozed = { [weak self] in self?.onWakeAllSnoozed?() }
        panel.onCardOpenLink = { [weak self] _, url in self?.apply([.executeActivation(.openExternalURL(url))]) }
        panel.onDismissBotCards = { [weak self] in self?.onDismissBotCards?() }
        panel.onHideBoard = { [weak self] in self?.onHideBoard?() }
        panel.onSelectDisplay = { [weak self] display in self?.onSelectDisplay?(display) }
        panel.onSelectBoardPlacement = { [weak self] placement in self?.onSelectBoardPlacement?(placement) }
        panel.onToggleBoardWindowAlwaysOnTop = { [weak self] in self?.onToggleBoardWindowAlwaysOnTop?() }
        panel.onPromptCustomDisplay = { [weak self] in self?.onPromptCustomDisplay?() }
        panel.onOpenSettingsMenu = { [weak self] anchor in self?.onOpenSettingsMenu?(anchor) }
        panel.onOpenMessenger = { [weak self] in self?.onOpenMessenger?() }
        panel.onTogglePause = { [weak self] in self?.onTogglePause?() }
        panel.onPauseDuration = { [weak self] mins in self?.onPauseDuration?(mins) }
        panel.onTogglePrivacyMode = { [weak self] in self?.onTogglePrivacyMode?() }
        panel.onToggleVIPChannel = { [weak self] target in self?.onToggleVIPChannel?(target) }
        panel.onResetFilterToAll = { [weak self] in self?.onResetFilterToAll?() }
        panel.onCycleFilterMode = { [weak self] in self?.onCycleFilterMode?() }
        panel.onPauseStateTransition = { [weak self] in self?.onPauseStateTransition?() }
        panel.onUndoDismissed = { [weak self] in self?.onUndoDismissed?() }
        panel.onRecallNotification = { [weak self] id in self?.onRecallBoardNotification?(id) }
        panel.onRestoreDismissedCard = { [weak self] id in self?.onRestoreDismissedCard?(id) }
        panel.onClearAll = { [weak self] includePinned in self?.onClearAll?(includePinned) }
        panel.onWindowFrameCommitted = { [weak self] frame, wasMove in
            self?.handleBoardWindowFrameCommitted(frame, wasMove: wasMove)
        }
        panel.onWindowPressReleased = { [weak self] in
            guard let self, boardWindowLayoutDeferred else { return }
            renderBoardIfEligible(persistWindowPlacement: false)
        }
        panel.onResetWindowFrame = { [weak self] in self?.onResetBoardWindowFrame?() }
        panel.onStepResizeWindow = { [weak self] grow in self?.onStepResizeBoardWindow?(grow) }
    }

    /// Window mode: recenters the board at the default size on the target display and commits that frame.
    public func resetBoardWindowFrame() {
        applyBoardWindowFrame { _, visibleFrame in BoardWindowGeometry.defaultFrame(in: visibleFrame) }
    }

    /// Window mode: grows or shrinks the board one step, clamped to the target display, and commits the frame.
    public func stepResizeBoardWindow(grow: Bool) {
        applyBoardWindowFrame { current, visibleFrame in
            BoardWindowGeometry.stepResized(
                current ?? BoardWindowGeometry.defaultFrame(in: visibleFrame),
                grow: grow,
                in: visibleFrame
            )
        }
    }

    private func applyBoardWindowFrame(_ makeFrame: (DisplayRect?, DisplayRect) -> DisplayRect) {
        let settings = settingsProvider()
        guard settings.boardPlacement == .window,
              boardPanel?.isWindowInteractionActive != true,
              let display = resolveTargetDisplay(settings: settings, displays: currentDisplays()) else { return }
        let windowPanel = boardPanel.flatMap { $0.placement == .window ? $0 : nil }
        let current = windowPanel.map { DisplayRect(nsRect: $0.frame) } ?? settings.boardWindowFrame
        let frame = makeFrame(current, display.visibleFrame)
        boardWindowPlacement = BoardWindowPlacement(target: display, frame: frame)
        boardWindowUsedDisplayOverride = settings.cliDisplayOverride != nil
        if let windowPanel, current != frame {
            interruptBoardSampling()
            windowPanel.updateBoardFrame(NSRect(displayRect: frame))
            sampleBoardGeometry(.boardRelayoutFollowUp)
        }
        if settings.cliDisplayOverride == nil {
            onBoardWindowFrameCommitted?(frame, display.visibleFrame, nil)
        }
    }

    private func handleBoardWindowFrameCommitted(_ frame: NSRect, wasMove: Bool) {
        boardWindowLayoutDeferred = false
        defer { sampleBoardGeometry(.boardRelayoutFollowUp) }
        let settings = settingsProvider()
        let displays = currentDisplays()
        let target = resolveTargetDisplay(settings: settings, displays: displays)
        let rect = DisplayRect(nsRect: frame)
        boardWindowUsedDisplayOverride = settings.cliDisplayOverride != nil
        if wasMove,
           let holder = BoardWindowGeometry.holdingDisplay(for: rect, in: displays),
           target.map({ BoardWindowGeometry.isSameDisplay($0, holder) }) != true {
            boardWindowPlacement = BoardWindowPlacement(target: holder, frame: rect)
            onBoardWindowFrameCommitted?(rect, holder.visibleFrame, holder)
            return
        }
        guard let target else {
            boardWindowPlacement = nil
            if wasMove && !boardWindowUsedDisplayOverride {
                onBoardWindowFrameCommitted?(rect, nil, nil)
            }
            return
        }

        let intended: DisplayRect
        let visible: DisplayRect
        let reference: DisplayRect
        if let previous = boardWindowPlacement?.target,
           BoardWindowGeometry.isSameDisplay(previous, target),
           Self.losesVisibleArea(rect, from: previous.visibleFrame, to: target.visibleFrame) {
            // Fit after the drag, but keep the user's placement in the bounds it was made in.
            intended = rect
            visible = BoardWindowGeometry.clamped(rect, into: target.visibleFrame)
            reference = previous.visibleFrame
        } else {
            // Only a move can retarget the board. Fit a resize whose overlap would make the
            // next layout treat it as belonging to another display.
            if !wasMove && !boardWindowUsedDisplayOverride,
               BoardWindowGeometry.holdingDisplay(for: rect, in: displays)
                   .map({ BoardWindowGeometry.isSameDisplay($0, target) }) != true {
                intended = BoardWindowGeometry.clamped(rect, into: target.visibleFrame)
            } else {
                intended = rect
            }
            visible = intended
            reference = target.visibleFrame
        }
        boardWindowPlacement = BoardWindowPlacement(target: target, frame: intended, referenceVisibleFrame: reference)
        if visible != rect {
            boardPanel?.updateBoardFrame(NSRect(displayRect: visible))
        }
        if !boardWindowUsedDisplayOverride {
            onBoardWindowFrameCommitted?(intended, reference, nil)
        }
    }

    private func sampleBoardGeometry(_ operation: MemoryOperation) {
        guard let logger, let panel = boardPanel, !isDisplaySleeping, !latestSnapshot.isDisplaySleeping,
              !panel.isWindowInteractionActive else { return }
        // AppKit may already have moved the panel before the display notification arrives.
        let frame = panel.frame
        let scale = panel.backingScaleFactor
        if operation == .boardRelayoutFollowUp, let previous = sampledGeometry,
           previous.frame == frame, previous.scale == scale { return }
        interruptBoardSampling()
        guard let interrupt = logger.beginMemoryMeasurement(operation) else { return }
        sampledGeometry = (frame, scale)
        interruptBoardMeasurement = interrupt
        let pixels = panel.convertToBacking(NSRect(origin: .zero, size: frame.size))
        logger.log("board", "placementGeometry", level: .debug, fields: [
            "placement": .code(panel.placement.rawValue), "widthPx": .number(Int(pixels.width.rounded())),
            "heightPx": .number(Int(pixels.height.rounded())),
            "windowNumber": .number(panel.windowNumber), "ignoresMouseEvents": .bool(panel.ignoresMouseEvents),
            "x": .number(Int(frame.minX.rounded())), "y": .number(Int(frame.minY.rounded())),
            "width": .number(Int(frame.width.rounded())), "height": .number(Int(frame.height.rounded())),
        ])
    }

    private func interruptBoardSampling() {
        interruptBoardMeasurement?()
        interruptBoardMeasurement = nil
        sampledGeometry = nil
    }

    private func closeBoardPanel() {
        boardWindowLayoutDeferred = false
        guard let panel = boardPanel, !panel.isRetired else { return }
        panel.retireInput()
        panel.onWindowFrameCommitted = nil
        panel.onWindowPressReleased = nil
        panel.onResetWindowFrame = nil
        panel.onStepResizeWindow = nil
        panel.onSelectDisplay = nil
        panel.onSelectBoardPlacement = nil
        panel.onToggleBoardWindowAlwaysOnTop = nil
        panel.onPromptCustomDisplay = nil
        panel.cancelWindowInteraction()
        guard boardPanel === panel else { return }
        interruptBoardSampling()
        let probe = logger.map { _ in DedicatedBoardPanel.ReleaseProbe(panel) }
        let finish = logger?.beginMemoryMeasurement(.boardClose)
        let number = panel.windowNumber
        boardPanel = nil
        panel.orderOut(nil)
        logger?.log("board", "withdrawn", level: .debug, fields: [
            "windowNumber": .number(number), "isVisible": .bool(panel.isVisible),
            "ignoresMouseEvents": .bool(panel.ignoresMouseEvents),
        ])
        panel.close()
        finish?()
        if !isDisplaySleeping, !latestSnapshot.isDisplaySleeping {
            interruptBoardMeasurement = logger?.beginMemoryMeasurement(.boardCloseFollowUp)
        }
        releaseCheck?.cancel()
        guard let probe else { return }
        releaseCheck = Task { @MainActor [weak self] in
            for seconds in [10, 30] {
                do { try await Task.sleep(for: .seconds(seconds == 10 ? 10 : 20)) }
                catch { return }
                guard !Task.isCancelled, let self else { return }
                self.logger?.log("board", "releaseCheck", level: .debug, fields: [
                    "delaySeconds": .number(seconds), "panelAlive": .bool(probe.panelAlive),
                    "totalCards": .number(probe.totalCards), "liveCards": .number(probe.liveCards),
                    "reopened": .bool(self.boardPanel != nil),
                ])
            }
        }
    }

    // MARK: - Banner Panel Management

    private var summariesAllowed: Bool {
        let settings = settingsProvider()
        return settings.displayMode == .banner && settings.enableOnDeviceSummary && !settings.masksNotificationContent
            && !isScreenLocked && !latestSnapshot.isScreenLocked && !isDisplaySleeping
            && !settings.isEffectivelyPaused(at: nowProvider(), calendar: calendar)
            && bannerSummarizer?.isAvailable == true && bannerSummarizer?.isThrottled == false
    }

    func cancelBannerSummaries() {
        var resized = false
        for panel in activeBanners where panel.summaryInput != nil || panel.summaryResult != nil {
            let previous = panel.cardSize
            panel.discardSummary(using: bannerSummarizer)
            if previous != panel.cardSize { resized = true }
        }
        if resized {
            let nested = applyingEffects
            applyingEffects = true
            relayoutIfNeeded()
            applyingEffects = nested
        }
    }

    func refreshBannerSummaries() {
        guard !activeBanners.isEmpty else { return }
        guard let port = bannerSummarizer, summariesAllowed else {
            cancelBannerSummaries()
            return
        }
        for panel in activeBanners {
            guard panel.isVisible, !panel.isSpaceHidden, !panel.awaitingPresentation, panel.canExpand else {
                panel.discardSummary(using: port)
                continue
            }
            guard panel.summaryNeedsRefresh else { continue }
            let input = panel.makeSummaryInput()
            let changed = panel.summaryInput != input || panel.summaryLatestID != panel.displayMessages.last?.id
            if changed { panel.cancelSummaryRequest(using: port) }
            panel.acceptSummaryInput(input)
            guard changed, let card = input else { continue }
            let generation = UUID().uuidString
            panel.summaryGeneration = generation
            port.summarizeWithOutcome(card: card, fingerprint: generation) { [weak self, weak panel] id, fingerprint, outcome in
                DispatchQueue.main.async { [weak self, weak panel] in
                    guard let self, let panel, self.activeBanners.contains(where: { $0 === panel }),
                          panel.summaryCardID == id, generation == fingerprint,
                          panel.summaryGeneration == generation else { return }
                    panel.summaryGeneration = nil
                    guard self.summariesAllowed, panel.summaryLatestID == panel.displayMessages.last?.id,
                          panel.summaryInput == card, panel.makeSummaryInput() == card else {
                        panel.discardSummary(using: self.bannerSummarizer)
                        return
                    }
                    // Keep the accepted input even on failure: only a change should retry it.
                    guard case let .success(result) = outcome,
                          let text = CardSummaryPolicy.sanitizeSummary(result.text) else { return }
                    let size = panel.cardSize
                    panel.displaySummary(CardSummaryResult(text: text, actionTag: CardSummaryPolicy.bannerActionTag(result.actionTag)))
                    if size != panel.cardSize { self.relayoutIfNeeded() }
                }
            }
        }
    }

    private func reconcileBanners(arrivingID: UUID? = nil) {
        let groups = BoardEngine.groupBanners(bannerDeliveries)
        let settings = settingsProvider()
        var matches = Array<BannerPanel?>(repeating: nil, count: groups.count)
        var available = activeBanners

        func containsDelivery(_ panel: BannerPanel, from group: [DoorayNotification]) -> Bool {
            group.contains { item in
                panel.groupedNotifications.contains { $0.id == item.id || $0.containsReceipt(id: item.id) }
            }
        }

        // Reuse a conversation's panel to keep its controls, scroll position and timer.
        for index in groups.indices {
            if let match = available.firstIndex(where: { containsDelivery($0, from: groups[index]) }) {
                matches[index] = available.remove(at: match)
            }
        }

        var newPanels: [BannerPanel] = []
        for index in groups.indices where matches[index] == nil {
            let group = groups[index]
            let panel = makeBannerPanel(group[0], settings: settings)
            panel.awaitingPresentation = true
            panel.setDisplaySleeping(isDisplaySleeping)
            matches[index] = panel
            newPanels.append(panel)
        }
        for panel in available {
            if panel.navigating && panel.isVisible && panel !== snoozingBanner { retireBanner(panel) }
            else { dismiss(panel, animated: false, relayout: false) }
        }

        for (group, match) in zip(groups, matches) {
            guard let panel = match, panel.groupedNotifications != group else { continue }
            let arrival = group.first { $0.id == arrivingID && !panel.containsNotification(id: $0.id) }
            let previousCount = panel.coalescedMessageCount
            panel.replaceBannerGroup(group, settings: settings, animatingArrival: arrival != nil && !isDisplaySleeping)
            if let arrival {
                logger?.log("toast", "coalesced", fields: arrival.logFields)
                if panel.coalescedMessageCount > previousCount {
                    panel.scheduleDismiss(after: settings.toastDuration)
                }
            }
        }
        activeBanners.append(contentsOf: newPanels)
    }

    private func dismissFromUser(_ panel: BannerPanel) {
        // Detach before synchronously sending feedback to Core, not as an external read.
        let ids = Set(panel.groupedNotifications.map(\.id))
        bannerDeliveries.removeAll { ids.contains($0.id) }
        dismiss(panel, animated: true, relayout: false)
        reconcileBanners()
        relayoutIfNeeded()
    }

    private func requestSnooze(_ panel: BannerPanel, schedule: SnoozeSchedule) {
        guard activeBanners.contains(where: { $0 === panel }) else { return }
        // Core can reject an expired schedule. Only its dismissal effects may remove the panel.
        snoozingBanner = panel
        defer { snoozingBanner = nil }
        onCardSnooze?(panel.notification.id, schedule)
    }

    private func makeBannerPanel(_ notification: DoorayNotification, settings: SettingsSnapshot) -> BannerPanel {
        let snoozeHandler: ((BannerPanel) -> Void)? = onCardSnooze != nil ? { [weak self] p in
            self?.requestSnooze(p, schedule: .after(30 * 60))
        } : nil

        let panel = BannerPanel(
            notification: notification,
            settings: settings,
            mentionMatcher: mentionMatcher,
            motionInputProvider: motionInputProvider,
            presenter: bannerPresenter,
            snoozeOptionsProvider: snoozeOptionsProvider,
            nowProvider: nowProvider,
            uptimeProvider: bannerUptimeProvider,
            calendar: calendar,
            onSnoozeRequested: snoozeHandler
        )
        panel.logger = logger
        panel.cardRoomOpening = cardRoomOpening
        panel.onHideBannerStackRequested = { [weak self, weak panel] in
            guard let self, let panel, self.activeBanners.contains(where: { $0 === panel }) else { return }
            self.onHideBannerStack?()
        }
        panel.onToggleExpansionRequested = { [weak self] panel in
            self?.toggleBannerExpansion(panel)
        }
        panel.onDismissRequested = { [weak self] p in
            guard let self, self.activeBanners.contains(where: { $0 === p }) else { return }
            self.dismissFromUser(p)
            self.onBannerDismissed?(p.notification)
        }
        panel.onActivateRequested = { [weak self] p, optionPressed in
            guard let self, self.activeBanners.contains(where: { $0 === p }) else { return }
            self.onBannerActivated?(p.notification, optionPressed)
        }
        panel.onSnoozeScheduleRequested = onCardSnooze != nil ? { [weak self] p, schedule in
            self?.requestSnooze(p, schedule: schedule)
        } : nil
        panel.resolveRoomRuleTarget = resolveRoomRuleTarget
        panel.onMuteChannelRequested = onChannelMute != nil ? { [weak self] p, target in
            guard let self, self.activeBanners.contains(where: { $0 === p }) else { return }
            if p.navigating { self.endBannerNavigation() }
            self.onChannelMute?(target)
        } : nil
        panel.onMuteChannelTemporarilyRequested = onChannelMuteTemporarily != nil ? { [weak self] p, target, duration in
            guard let self, self.activeBanners.contains(where: { $0 === p }) else { return }
            if p.navigating { self.endBannerNavigation() }
            self.onChannelMuteTemporarily?(target, duration)
        } : nil
        panel.onToggleVIPRequested = onToggleVIPChannel != nil ? { [weak self] p, target in
            guard let self, self.activeBanners.contains(where: { $0 === p }) else { return }
            self.onToggleVIPChannel?(target)
        } : nil
        panel.onOpenAttachmentLinkRequested = { [weak self] p, url in
            guard let self, self.activeBanners.contains(where: { $0 === p }) else { return }
            self.apply([.executeBannerActivation(.openExternalURL(url), notificationId: p.notification.id)])
        }

        return panel
    }

    private func toggleBannerExpansion(_ panel: BannerPanel) {
        guard panel.isVisible, activeBanners.contains(where: { $0 === panel }) else { return }
        let settings = settingsProvider()
        guard settings.displayMode == .banner, !settings.masksNotificationContent, !isDisplaySleeping,
              !isScreenLocked, !latestSnapshot.isScreenLocked, panel.canExpand,
              let display = resolveTargetDisplay(settings: settings) else { return }

        let wasExpanded = expandedBanner === panel
        clearExpansion()
        if !wasExpanded {
            expandedBanner = panel
            expandedDisplayID = display.displayId
            installExpansionClickMonitor()
        }
        layoutBanners(in: display, settings: settings)
    }

    private func clearExpansion() {
        let panel = expandedBanner
        expandedBanner = nil
        expandedDisplayID = nil
        outsideClickExpansion = nil
        expansionClickMonitor = nil
        panel?.setExpanded(false, maxHeight: 0)
    }

    var isMonitoringBannerExpansion: Bool { expansionClickMonitor != nil }

    private func installExpansionClickMonitor() {
        let down: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let up: NSEvent.EventTypeMask = [.leftMouseUp, .rightMouseUp, .otherMouseUp]
        let global = NSEvent.addGlobalMonitorForEvents(matching: down) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.expandedBanner, !panel.isMenuTracking,
                      !panel.frame.contains(NSEvent.mouseLocation) else { return }
                self.collapseAfterOutsideClick(panel)
            }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: [down, up]) { [weak self] event in
            self?.handleBannerExpansionClick(event) ?? event
        }
        expansionClickMonitor = ExpansionClickMonitor([global, local].compactMap { $0 })
    }

    func handleBannerExpansionClick(_ event: NSEvent) -> NSEvent {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            outsideClickExpansion = nil
            guard let panel = expandedBanner, !panel.isMenuTracking, event.window !== panel else { return event }
            if event.window is BannerPanel {
                // Moving the stack now could change what the sibling hits on mouseUp.
                outsideClickExpansion = panel
            } else {
                collapseAfterOutsideClick(panel)
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let panel = outsideClickExpansion, let monitor = expansionClickMonitor else { return event }
            outsideClickExpansion = nil
            DispatchQueue.main.async { [weak self, weak panel, weak monitor] in
                guard let self, let panel, let monitor, self.expansionClickMonitor === monitor else { return }
                self.collapseAfterOutsideClick(panel)
            }
        default:
            break
        }
        return event
    }

    private func collapseAfterOutsideClick(_ panel: BannerPanel) {
        guard expandedBanner === panel, !panel.isMenuTracking,
              !activeBanners.contains(where: \.isMenuTracking) else { return }
        clearExpansion()
        relayoutIfNeeded()
    }

    private func layoutBanners(in display: DisplayDescriptor, settings: SettingsSnapshot) {
        defer { if !applyingEffects { refreshBannerSummaries() } }
        if let expandedBanner,
           !expandedBanner.canExpand || settings.masksNotificationContent || settings.displayMode != .banner
            || expandedDisplayID != display.displayId {
            clearExpansion()
        }
        let navigating = !navigationPanels.isEmpty
        let candidates = navigating ? navigationPanels : activeBanners
        var expanded = expandedBanner
        let availableHeight = max(1, CGFloat(display.visibleFrame.height) - 2 * margin)
        let heightLimit = 480 * max(1, CGFloat(settings.fontScaleMultiplier))

        // Measure the natural stack first. Compaction is temporary, not a property of a banner's contents.
        for panel in candidates {
            panel.setAvailableWidth(CGFloat(display.visibleFrame.width))
            // A retired VoiceOver target has no messages left to render.
            if !panel.groupedNotifications.isEmpty { panel.setCompact(false) }
        }
        var siblingsHeight = candidates.reduce(CGFloat.zero) { height, panel in
            panel === expanded ? height : height + panel.cardSize.height
        } + gap * CGFloat(max(0, candidates.count - 1))
        var minimumExpandedHeight = min(heightLimit, expanded?.expansionMinimumHeight ?? 0)

        if navigating || expanded == nil {
            // Sacrifice decoration/detail before hiding a banner or shrinking the expanded list.
            for panel in candidates where panel !== expanded && !panel.groupedNotifications.isEmpty {
                guard siblingsHeight + minimumExpandedHeight > availableHeight else { break }
                let naturalHeight = panel.cardSize.height
                panel.setCompact(true)
                siblingsHeight -= naturalHeight - panel.cardSize.height
            }
        }

        if let panel = expanded, let target = navigationTarget, target !== panel,
           target.cardSize.height + gap + minimumExpandedHeight > availableHeight {
            // The current VoiceOver target takes precedence if it cannot share the display with the list.
            clearExpansion()
            expanded = nil
            minimumExpandedHeight = 0
            panel.setCompact(true)
            siblingsHeight += panel.cardSize.height
        }

        let retainedPanel = navigationTarget ?? expanded ?? candidates.last
        var visible: [BannerPanel] = []
        for panel in candidates {
            if panel !== retainedPanel && panel !== expanded
                && siblingsHeight + minimumExpandedHeight > availableHeight {
                siblingsHeight -= panel.cardSize.height + gap
                if panel.groupedNotifications.isEmpty {
                    // An unfocused end control that no longer fits cannot be restored as a message panel.
                    navigationPanels.removeAll { $0 === panel }
                    panel.endNavigation()
                } else if !panel.isSpaceHidden {
                    panel.setSpaceHidden(true)
                    panel.orderOut(nil)
                }
            } else {
                visible.append(panel)
            }
        }
        expanded?.setExpanded(true, maxHeight: min(heightLimit, max(1, availableHeight - siblingsHeight)))

        for panel in visible where panel.isSpaceHidden { panel.setSpaceHidden(false) }
        let frames = computeBannerFrames(for: visible, in: display.visibleFrame, position: settings.bannerPosition)
        for (panel, frame) in zip(visible, frames) {
            panel.applyMeasuredFrame(frame, display: panel.isVisible)
        }
        for panel in visible {
            guard !displayChangePending, !isDisplaySleeping, !isScreenLocked else { return }
            if panel.awaitingPresentation {
                panel.awaitingPresentation = false
                showArrivingBanner(panel, duration: settings.toastDuration, animated: expanded == nil)
            } else {
                if !panel.isVisible { panel.showWithoutActivating() }
                else { panel.resumeInputIfPresented() }
                panel.syncHoverFromCursor()
            }
        }
    }

    private func showArrivingBanner(_ panel: BannerPanel, duration: Double, animated: Bool) {
        let fadeIn = animated && shouldAnimateBanners(to: [panel.frame])
        let generation = fadeIn ? panel.beginArrival() : nil
        panel.alphaValue = fadeIn ? 0 : 1
        panel.showWithoutActivating()
        if let generation {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }, completionHandler: { [weak self, weak panel] in
                MainActor.assumeIsolated {
                    guard let self, let panel, !self.displayChangePending,
                          self.activeBanners.contains(where: { $0 === panel })
                            || self.navigationPanels.contains(where: { $0 === panel }) else { return }
                    panel.finishArrival(generation)
                }
            })
        }
        panel.syncHoverFromCursor()
        didPresent(panel, duration: duration)
    }

    private func didPresent(_ panel: BannerPanel, duration: Double) {
        if panel.isVisible {
            let notification = panel.notification
            logger?.log("toast", "presented", fields: [
                "priority": .code(notification.priority.logLabel),
                "threadId": .id(notification.thread?.channelId),
                "seq": .number(notification.channelSeq),
            ])
        }
        panel.startPresentationLifetime(duration: duration)
    }

    private func dismissAllBanners(animated: Bool) {
        if !animated { finishFadingBanners() }
        bannerDeliveries.removeAll()
        bannerDisplayMissing = false
        clearExpansion()
        finishNavigation()
        let copy = activeBanners
        for panel in copy {
            dismiss(panel, animated: animated, relayout: false)
        }
    }

    private func dismiss(_ panel: BannerPanel, animated: Bool, relayout: Bool = true) {
        guard let idx = activeBanners.firstIndex(where: { $0 === panel }) else { return }
        if panel.navigating {
            if panel.isSpaceHidden { navigationPanels.removeAll { $0 === panel } }
            else { finishNavigation() }
        }
        panel.discardSummary(using: bannerSummarizer, repaint: false)
        panel.markClosing()
        if expandedBanner === panel { clearExpansion() }
        activeBanners.remove(at: idx)

        // If siblings will move into this spot, remove the old surface before placing them.
        if animated && panel.isVisible && (!relayout || activeBanners.isEmpty)
            && shouldAnimateBanners(to: [panel.frame]) {
            let id = ObjectIdentifier(panel)
            fadingBanners[id] = panel
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self, weak panel, logger] in
                MainActor.assumeIsolated {
                    guard let panel else { return }
                    if let self, self.fadingBanners.removeValue(forKey: id) == nil { return }
                    Self.closeBanner(panel, logger: logger)
                }
            })
        } else {
            Self.closeBanner(panel, logger: logger)
        }
        if relayout { relayoutIfNeeded() }
    }

    private func finishFadingBanners() {
        let panels = fadingBanners.values
        fadingBanners.removeAll()
        for panel in panels { Self.closeBanner(panel, logger: logger) }
    }

    private static func closeBanner(_ panel: BannerPanel, logger: (any LoggerPort)?) {
        let finish = logger?.beginMemoryMeasurement(.bannerClose)
        defer { finish?() }
        panel.orderOut(nil)
        panel.close()
    }

    /// Window animations only advance on a connected display, so frames off every screen (an unplugged monitor) are applied directly.
    private func shouldAnimateBanners(to frames: [NSRect]) -> Bool {
        guard !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) else { return false }
        let screens = NSScreen.screens.map(\.frame)
        return frames.allSatisfy { frame in screens.contains { $0.intersects(frame) } }
    }

    private func computeBannerFrames(
        for panels: [BannerPanel],
        in visibleFrame: DisplayRect,
        position: BannerPosition
    ) -> [NSRect] {
        let vf = NSRect(
            x: visibleFrame.x,
            y: visibleFrame.y,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
        var result = Array(repeating: NSRect.zero, count: panels.count)
        let bottom = position == .bottomRight
        var cursorY = bottom ? vf.minY + margin : vf.maxY - margin
        for i in panels.indices.reversed() {
            let size = panels[i].cardSize
            let horizontalMargin = min(margin, max(0, vf.width - size.width))
            let x: CGFloat
            switch position {
            case .topRight, .bottomRight: x = vf.maxX - size.width - horizontalMargin
            case .topLeft: x = vf.minX + horizontalMargin
            case .topCenter: x = vf.midX - size.width / 2
            }
            let y = bottom ? cursorY : cursorY - size.height
            result[i] = NSRect(origin: NSPoint(x: x, y: y), size: size)
            cursorY += (bottom ? 1 : -1) * (size.height + gap)
        }
        return result
    }
}
