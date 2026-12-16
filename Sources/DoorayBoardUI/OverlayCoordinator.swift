import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class OverlayCoordinator: OverlayCoordinatorProtocol {
    var logger: (any LoggerPort)?
    private let maxVisibleBanners = 4
    private let margin: CGFloat = 16
    private let gap: CGFloat = 10

    private var activeBanners: [BannerPanel] = []
    // VO-Shift-F5 can target any visible banner, not just the one announced by the menu.
    private var navigationPanels: [BannerPanel] = []
    private let pendingFocus = WorkItemBox()
    private var boardPanel: DedicatedBoardPanel?
    private var latestSnapshot: BoardSnapshot = BoardSnapshot()
    private var isScreenLocked = false
    private var isDisplaySleeping = false

    private let displaysProvider: @MainActor () -> [DisplayDescriptor]
    private let settingsProvider: () -> SettingsSnapshot
    private let presenter: any BoardPresenterProtocol
    private let bannerPresenter: any BannerPresenterProtocol
    private let motionInputProvider: @MainActor () -> AccessibilityMotionInput
    private let mentionMatcher: any MentionRangeMatching
    private let snoozeOptionsProvider: @MainActor () -> [(title: String, duration: TimeInterval)]
    private let nowProvider: () -> Date
    private let calendar: Calendar

    public var onActivationAction: ((ActivationAction) -> Void)?
    public var onPlayHighPrioritySound: (() -> Void)?
    public var onBannerDismissed: ((DoorayNotification) -> Void)?
    public var onBannerActivated: ((DoorayNotification, Bool) -> Void)?

    // Board interaction hooks for AppDelegate / Engine wiring
    public var onCardActivate: ((UUID, Bool) -> Void)?
    public var onCardDismiss: ((UUID) -> Void)?
    public var onChannelMute: ((String) -> Void)?
    public var onChannelMuteTemporarily: ((String, TimeInterval) -> Void)?
    public var onChannelUnmute: ((String) -> Void)?
    public var onChannelUnmuteTemporary: ((String) -> Void)?
    public var onCardTogglePin: ((UUID) -> Void)?
    public var onCardSnooze: ((UUID, TimeInterval) -> Void)?
    public var onWakeSnoozedCard: ((UUID) -> Void)?
    public var onWakeAllSnoozed: (() -> Void)?
    public var onCardOpenLink: ((UUID, URL) -> Void)?
    public var onDismissBotCards: (() -> Void)?
    public var onHideBoard: (() -> Void)?
    public var onSelectDisplay: ((String, UInt32?) -> Void)?
    public var onSelectBoardPlacement: ((BoardPlacement) -> Void)?
    public var onToggleBoardWindowAlwaysOnTop: (() -> Void)?
    public var onPromptCustomDisplay: (() -> Void)?
    public var onOpenSettingsMenu: ((NSView) -> Void)?
    public var onOpenFullDiskAccess: (() -> Void)?
    public var onTogglePause: (() -> Void)?
    public var onPauseDuration: ((Int) -> Void)?
    public var onTogglePrivacyMode: (() -> Void)?
    public var onToggleVIPChannel: ((String) -> Void)?
    public var onResetFilterToAll: (() -> Void)?
    public var onCycleFilterMode: (() -> Void)?
    public var onPauseStateTransition: (() -> Void)?
    public var onUndoDismissed: (() -> Void)?
    public var onShowCatchUpArrivals: (() -> Void)?
    public var onClearAll: (() -> Void)?
    /// Window-mode frame to persist, plus the display now holding it when that differs from the target display.
    public var onBoardWindowFrameCommitted: ((DisplayRect, DisplayDescriptor?) -> Void)?
    /// Board menu / VoiceOver requests; the session coordinator answers with `resetBoardWindowFrame()` /
    /// `stepResizeBoardWindow(grow:)`.
    public var onResetBoardWindowFrame: (() -> Void)?
    public var onStepResizeBoardWindow: ((_ grow: Bool) -> Void)?

    public var activeBannerCount: Int { activeBanners.count }
    public func beginBannerNavigation() -> PillActionButton? {
        if navigationPanels.isEmpty {
            navigationPanels = activeBanners.filter(\.isVisible)
            for panel in navigationPanels.dropLast() {
                _ = panel.beginNavigation()
            }
        }
        guard let target = navigationPanels.last?.beginNavigation() else {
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
        pendingFocus.isPending ? nil : navigationPanels.last?.navigationButton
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
        for panel in panels { panel.endNavigation() }
    }

    private func retireBanner(_ panel: BannerPanel) {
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
        snoozeOptionsProvider: (@MainActor () -> [(title: String, duration: TimeInterval)])? = nil,
        nowProvider: @escaping () -> Date = { Date() },
        calendar: Calendar = .autoupdatingCurrent,
        onActivationAction: ((ActivationAction) -> Void)? = nil,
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
        self.calendar = calendar
        self.onActivationAction = onActivationAction
        self.onPlayHighPrioritySound = onPlayHighPrioritySound
    }

    public func apply(_ effects: [BoardEffect]) {
        let lastRenderIdx = effects.lastIndex {
            if case .renderBoard = $0 { return true }
            return false
        }
        for (idx, effect) in effects.enumerated() {
            switch effect {
            case .renderBoard(let snapshot):
                latestSnapshot = snapshot
                if idx == lastRenderIdx {
                    renderBoardIfEligible(snapshot)
                }

            case .showBanner(let notification):
                showBanner(notification)

            case .updateBanner(let notification):
                guard !isScreenLocked, !latestSnapshot.isScreenLocked,
                      let panel = activeBanners.first(where: { $0.containsNotification(id: notification.id) }) else { continue }
                let previousSize = panel.cardSize
                panel.update(with: notification, settings: settingsProvider(), applyFrame: false)
                if panel.cardSize != previousSize {
                    relayoutIfNeeded()
                }

            case .dismissBanner(let id):
                if let panel = activeBanners.first(where: { $0.containsNotification(id: id) }) {
                    if panel.removeNotification(id: id) {
                        relayoutIfNeeded()
                    } else if panel.navigating {
                        retireBanner(panel)
                    } else {
                        dismiss(panel, animated: true)
                    }
                }

            case .dismissAllBanners:
                dismissAllBanners(animated: true)

            case .executeActivation(let action):
                onActivationAction?(action)

            case .playHighPrioritySound:
                onPlayHighPrioritySound?()

            case .requestAttachmentEnrichment,
                 .scheduleNextSnoozeWake,
                 .notifyActiveCountChanged,
                 .notifyPromotedToMention,
                 .requestCardSummary,
                 .cancelCardSummary:
                break
            }
        }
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
            renderBoardIfEligible(latestSnapshot)
        }
    }

    public func setDisplaySleeping(_ sleeping: Bool) {
        guard isDisplaySleeping != sleeping else { return }
        isDisplaySleeping = sleeping
        boardPanel?.setDisplaySleeping(sleeping)
    }

    public func stop() {
        closeBoardPanel()
        dismissAllBanners(animated: false)
    }

    public func refreshAppearance() {
        let settings = settingsProvider()
        boardPanel?.refreshAppearance(settings: settings)
        let hasBanners = !activeBanners.isEmpty
        for panel in activeBanners {
            panel.updateSettings(settings, updateFrameImmediately: !hasBanners)
        }
        if hasBanners {
            relayoutIfNeeded()
        }
    }

    public func refreshSharingType() {
        let hide = settingsProvider().hideFromScreenSharing
        boardPanel?.updateSharingType(hideFromScreenSharing: hide)
        for panel in activeBanners {
            panel.updateSharingType(hideFromScreenSharing: hide)
        }
    }

    public func syncBoardHeaderHover() {
        boardPanel?.syncHeaderHoverFromCursor()
    }

    public func refreshClock() {
        boardPanel?.refreshClock()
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
        renderBoardIfEligible(latestSnapshot)
    }

    public func bringBannersToFrontIfNeeded() {
        guard !isScreenLocked, !latestSnapshot.isScreenLocked, !activeBanners.isEmpty,
              navigationPanels.isEmpty else { return }
        bannerReassertCountForTesting += 1
        for panel in activeBanners {
            panel.ensureAlwaysOnTop()
        }
    }

    public func relayoutIfNeeded() {
        if settingsProvider().displayMode == .dedicatedBoard {
            renderBoardIfEligible(latestSnapshot)
        }

        let panels = navigationPanels.isEmpty ? activeBanners : navigationPanels
        guard !panels.isEmpty else { return }
        let settings = settingsProvider()
        guard let display = resolveTargetDisplay(settings: settings) else {
            dismissAllBanners(animated: false)
            return
        }

        let frames = computeBannerFrames(
            for: panels,
            in: display.visibleFrame,
            position: settings.bannerPosition
        )
        if !shouldAnimateBanners(to: frames) {
            for (idx, panel) in panels.enumerated() {
                panel.setFrame(frames[idx], display: true)
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (idx, panel) in panels.enumerated() {
                    if panel.awaitingPresentation {
                        panel.setFrame(frames[idx], display: false)
                    } else {
                        panel.animator().setFrame(frames[idx], display: true)
                    }
                }
            }
        }
        for panel in panels {
            if panel.awaitingPresentation {
                panel.awaitingPresentation = false
                panel.showWithoutActivating()
                didPresent(panel, duration: settings.toastDuration)
            } else {
                panel.ensureAlwaysOnTop()
            }
            panel.syncHoverFromCursor()
        }
    }

    // MARK: - Board Panel Management

    private func resolveTargetDisplay(settings: SettingsSnapshot) -> DisplayDescriptor? {
        resolveTargetDisplay(settings: settings, displays: displaysProvider())
    }

    private func resolveTargetDisplay(settings: SettingsSnapshot, displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        guard !displays.isEmpty else { return nil }
        let targetName = settings.cliDisplayOverride
            ?? settings.targetDisplayName
            ?? ScreenMatcher.defaultDisplayName(from: displays)
        return ScreenMatcher.resolveTargetDisplay(
            named: targetName,
            preferredDisplayId: settings.effectiveTargetDisplayId,
            in: displays
        )
    }

    private func renderBoardIfEligible(_ snapshot: BoardSnapshot) {
        let settings = settingsProvider()
        let shouldShow = !isScreenLocked
            && !snapshot.isScreenLocked
            && settings.displayMode == .dedicatedBoard
            && snapshot.displayMode == .dedicatedBoard
            && !snapshot.isBoardHidden
            && !settings.isBoardHidden

        let displays = displaysProvider()
        guard shouldShow, let display = resolveTargetDisplay(settings: settings, displays: displays) else {
            closeBoardPanel()
            return
        }

        dismissAllBanners(animated: false)

        let placement = settings.boardPlacement
        let boardRect: NSRect
        var placedFrameToPersist: NSRect?
        switch placement {
        case .fullScreen:
            boardRect = NSRect(displayRect: display.frame)
        case .window:
            if let existing = boardPanel, existing.isWindowInteractionActive {
                // Never fight an in-flight user drag/resize; its end commits the frame and target display.
                boardRect = existing.frame
            } else {
                let current = boardPanel.flatMap { $0.placement == .window ? DisplayRect(nsRect: $0.frame) : nil }
                let resolved = BoardWindowGeometry.resolvePlacement(
                    current: current,
                    saved: settings.boardWindowFrame,
                    target: display,
                    displays: displays
                )
                boardRect = NSRect(displayRect: resolved.frame)
                if resolved.shouldPersist {
                    placedFrameToPersist = boardRect
                }
            }
        }

        let wasVisible = boardPanel?.isVisible == true
        if let existing = boardPanel {
            existing.applyPlacement(placement, alwaysOnTop: settings.boardWindowAlwaysOnTop)
            existing.updateSharingType(hideFromScreenSharing: settings.hideFromScreenSharing)
            existing.update(
                frame: boardRect,
                snapshot: snapshot,
                settings: settings,
                highlightedCardId: snapshot.highlightedCardId,
                pulseHighPriority: snapshot.pulseHighPriority
            )
            // A normal-level window must not jump above the user's other windows on every board update.
            if placement == .fullScreen || !existing.isVisible {
                existing.showWithoutActivating()
            }
            latestSnapshot.highlightedCardId = nil
            latestSnapshot.pulseHighPriority = false
        } else {
            showNewBoardPanel(frame: boardRect, snapshot: snapshot, settings: settings)
        }

        if !wasVisible, boardPanel?.isVisible == true {
            logger?.log("board", "presented")
        }
        if let placedFrameToPersist {
            onBoardWindowFrameCommitted?(DisplayRect(nsRect: placedFrameToPersist), nil)
        }
    }

    private func showNewBoardPanel(frame: NSRect, snapshot: BoardSnapshot, settings: SettingsSnapshot) {
        let panel = DedicatedBoardPanel(
            frame: frame,
            settings: settings,
            presenter: presenter,
            mentionMatcher: mentionMatcher,
            motionInputProvider: motionInputProvider,
            snoozeOptionsProvider: snoozeOptionsProvider,
            displaysProvider: displaysProvider,
            nowProvider: nowProvider,
            calendar: calendar
        )
        wireBoardCallbacks(panel)
        panel.applyPlacement(settings.boardPlacement, alwaysOnTop: settings.boardWindowAlwaysOnTop)
        panel.setDisplaySleeping(isDisplaySleeping || snapshot.isDisplaySleeping)
        panel.update(
            snapshot: snapshot,
            settings: settings,
            highlightedCardId: snapshot.highlightedCardId,
            pulseHighPriority: snapshot.pulseHighPriority
        )
        panel.showWithoutActivating()
        boardPanel = panel
        latestSnapshot.highlightedCardId = nil
        latestSnapshot.pulseHighPriority = false
    }

    private func wireBoardCallbacks(_ panel: DedicatedBoardPanel) {
        panel.onCardActivate = { [weak self] id, opt in self?.onCardActivate?(id, opt) }
        panel.onCardDismiss = { [weak self] id in self?.onCardDismiss?(id) }
        panel.onChannelMute = { [weak self] title in self?.onChannelMute?(title) }
        panel.onChannelMuteTemporarily = { [weak self] title, dur in self?.onChannelMuteTemporarily?(title, dur) }
        panel.onChannelUnmute = { [weak self] title in self?.onChannelUnmute?(title) }
        panel.onChannelUnmuteTemporary = { [weak self] title in self?.onChannelUnmuteTemporary?(title) }
        panel.onCardTogglePin = { [weak self] id in self?.onCardTogglePin?(id) }
        panel.onCardSnooze = { [weak self] id, dur in self?.onCardSnooze?(id, dur) }
        panel.onWakeSnoozedCard = { [weak self] id in self?.onWakeSnoozedCard?(id) }
        panel.onWakeAllSnoozed = { [weak self] in self?.onWakeAllSnoozed?() }
        panel.onCardOpenLink = { [weak self] id, url in self?.onCardOpenLink?(id, url) }
        panel.onDismissBotCards = { [weak self] in self?.onDismissBotCards?() }
        panel.onHideBoard = { [weak self] in self?.onHideBoard?() }
        panel.onSelectDisplay = { [weak self] name, dispId in self?.onSelectDisplay?(name, dispId) }
        panel.onSelectBoardPlacement = { [weak self] placement in self?.onSelectBoardPlacement?(placement) }
        panel.onToggleBoardWindowAlwaysOnTop = { [weak self] in self?.onToggleBoardWindowAlwaysOnTop?() }
        panel.onPromptCustomDisplay = { [weak self] in self?.onPromptCustomDisplay?() }
        panel.onOpenSettingsMenu = { [weak self] anchor in self?.onOpenSettingsMenu?(anchor) }
        panel.onOpenFullDiskAccess = { [weak self] in self?.onOpenFullDiskAccess?() }
        panel.onTogglePause = { [weak self] in self?.onTogglePause?() }
        panel.onPauseDuration = { [weak self] mins in self?.onPauseDuration?(mins) }
        panel.onTogglePrivacyMode = { [weak self] in self?.onTogglePrivacyMode?() }
        panel.onToggleVIPChannel = { [weak self] title in self?.onToggleVIPChannel?(title) }
        panel.onResetFilterToAll = { [weak self] in self?.onResetFilterToAll?() }
        panel.onCycleFilterMode = { [weak self] in self?.onCycleFilterMode?() }
        panel.onPauseStateTransition = { [weak self] in self?.onPauseStateTransition?() }
        panel.onUndoDismissed = { [weak self] in self?.onUndoDismissed?() }
        panel.onClearAll = { [weak self] in self?.onClearAll?() }
        panel.onWindowFrameCommitted = { [weak self] frame in self?.handleBoardWindowFrameCommitted(frame) }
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
              let display = resolveTargetDisplay(settings: settings, displays: displaysProvider()) else { return }
        let windowPanel = boardPanel.flatMap { $0.placement == .window ? $0 : nil }
        let current = windowPanel.map { DisplayRect(nsRect: $0.frame) } ?? settings.boardWindowFrame
        let frame = makeFrame(current, display.visibleFrame)
        windowPanel?.updateBoardFrame(NSRect(displayRect: frame))
        onBoardWindowFrameCommitted?(frame, nil)
    }

    private func handleBoardWindowFrameCommitted(_ frame: NSRect) {
        let displays = displaysProvider()
        let rect = DisplayRect(nsRect: frame)
        var movedToDisplay: DisplayDescriptor?
        if let holder = BoardWindowGeometry.holdingDisplay(for: rect, in: displays) {
            let target = resolveTargetDisplay(settings: settingsProvider(), displays: displays)
            if target.map({ !BoardWindowGeometry.isSameDisplay($0, holder) }) ?? true {
                movedToDisplay = holder
            }
        }
        onBoardWindowFrameCommitted?(rect, movedToDisplay)
    }

    private func closeBoardPanel() {
        guard let panel = boardPanel else { return }
        boardPanel = nil
        panel.orderOut(nil)
        panel.close()
    }

    // MARK: - Banner Panel Management

    private func showBanner(_ notification: DoorayNotification) {
        guard !isScreenLocked, !latestSnapshot.isScreenLocked else { return }
        let settings = settingsProvider()
        guard let display = resolveTargetDisplay(settings: settings) else { return }

        closeBoardPanel()

        if let existingPanel = activeBanners.first(where: { $0.containsNotification(id: notification.id) }) {
            existingPanel.update(with: notification, settings: settings)
            relayoutIfNeeded()
            existingPanel.ensureAlwaysOnTop()
            existingPanel.scheduleDismiss(after: settings.toastDuration)
            return
        }

        if let conversationPanel = activeBanners.first(where: { $0.isSameConversation(as: notification) }) {
            conversationPanel.coalesce(notification, settings: settings)
            logger?.log("toast", "coalesced", fields: notification.logFields)
            relayoutIfNeeded()
            conversationPanel.scheduleDismiss(after: settings.toastDuration)
            return
        }

        while activeBanners.count >= maxVisibleBanners {
            var victim = activeBanners[0]
            for candidate in activeBanners.dropFirst() {
                if candidate.navigating != victim.navigating {
                    if !candidate.navigating { victim = candidate }
                } else if candidate.notification.priority > victim.notification.priority {
                    victim = candidate
                }
            }
            if victim.navigating {
                retireBanner(victim)
            } else {
                dismiss(victim, animated: false, relayout: false)
            }
        }

        // A user action can synchronously emit dismissBanner. Detach the panel first
        // so that feedback isn't mistaken for a read arriving during navigation.
        let snoozeHandler: ((BannerPanel) -> Void)? = onCardSnooze != nil ? { [weak self] p in
            self?.dismiss(p, animated: true)
            self?.onCardSnooze?(p.notification.id, 30 * 60)
        } : nil

        let panel = BannerPanel(
            notification: notification,
            settings: settings,
            mentionMatcher: mentionMatcher,
            motionInputProvider: motionInputProvider,
            presenter: bannerPresenter,
            snoozeOptionsProvider: snoozeOptionsProvider,
            nowProvider: nowProvider,
            calendar: calendar,
            onSnoozeRequested: snoozeHandler
        )
        panel.logger = logger
        panel.onDismissRequested = { [weak self] p in
            self?.dismiss(p, animated: true)
            self?.onBannerDismissed?(p.notification)
        }
        panel.onActivateRequested = { [weak self] p, optionPressed in
            self?.dismiss(p, animated: true)
            self?.onBannerActivated?(p.notification, optionPressed)
        }
        panel.onSnoozeDurationRequested = onCardSnooze != nil ? { [weak self] p, duration in
            self?.dismiss(p, animated: true)
            self?.onCardSnooze?(p.notification.id, duration)
        } : nil
        panel.onMuteChannelRequested = onChannelMute != nil ? { [weak self] p in
            if p.navigating { self?.endBannerNavigation() }
            self?.onChannelMute?(p.notification.title)
        } : nil
        panel.onMuteChannelTemporarilyRequested = onChannelMuteTemporarily != nil ? { [weak self] p, duration in
            if p.navigating { self?.endBannerNavigation() }
            self?.onChannelMuteTemporarily?(p.notification.title, duration)
        } : nil
        panel.onToggleVIPRequested = onToggleVIPChannel != nil ? { [weak self] p in
            self?.onToggleVIPChannel?(p.notification.title)
        } : nil
        panel.onOpenAttachmentLinkRequested = { [weak self] p, url in
            guard let self else { return }
            self.dismiss(p, animated: true)
            if let onCardOpenLink = self.onCardOpenLink {
                onCardOpenLink(p.notification.id, url)
            } else {
                self.onActivationAction?(.openExternalURL(url))
            }
        }

        activeBanners.append(panel)
        // Ordering a new panel on screen redirects VoiceOver's default action even
        // when the original button has not moved. Keep it off screen until navigation ends.
        if !navigationPanels.isEmpty {
            panel.awaitingPresentation = true
            return
        }

        let frames = computeBannerFrames(
            for: activeBanners,
            in: display.visibleFrame,
            position: settings.bannerPosition
        )
        guard let newFrame = frames.last else { return }

        if !shouldAnimateBanners(to: frames) {
            for (idx, p) in activeBanners.enumerated() where idx < frames.count {
                p.setFrame(frames[idx], display: true)
            }
            panel.alphaValue = 1.0
            panel.showWithoutActivating()
        } else {
            let startOffset: CGFloat = (settings.bannerPosition == .bottomRight) ? -14 : 14
            let initialFrame = newFrame.offsetBy(dx: 0, dy: startOffset)

            panel.alphaValue = 0
            panel.setFrame(initialFrame, display: false)
            panel.showWithoutActivating()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (idx, p) in activeBanners.enumerated() where idx < frames.count {
                    p.animator().setFrame(frames[idx], display: true)
                }
                panel.animator().alphaValue = 1.0
            }
        }

        didPresent(panel, duration: settings.toastDuration)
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
        panel.scheduleDismiss(after: duration)
    }

    private func dismissAllBanners(animated: Bool) {
        finishNavigation()
        let copy = activeBanners
        for panel in copy {
            dismiss(panel, animated: animated, relayout: false)
        }
    }

    private func dismiss(_ panel: BannerPanel, animated: Bool, relayout: Bool = true) {
        guard let idx = activeBanners.firstIndex(where: { $0 === panel }) else { return }
        if panel.navigating { finishNavigation() }
        panel.markClosing()
        activeBanners.remove(at: idx)

        let finishClose: @MainActor () -> Void = {
            panel.orderOut(nil)
            panel.close()
        }

        if animated && !panel.awaitingPresentation && shouldAnimateBanners(to: [panel.frame]) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            }, completionHandler: {
                MainActor.assumeIsolated {
                    finishClose()
                }
            })
            if relayout { relayoutIfNeeded() }
        } else {
            finishClose()
            if relayout { relayoutIfNeeded() }
        }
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
            let x: CGFloat
            switch position {
            case .topRight, .bottomRight: x = vf.maxX - size.width - margin
            case .topLeft: x = vf.minX + margin
            case .topCenter: x = vf.midX - size.width / 2
            }
            let y = bottom ? cursorY : cursorY - size.height
            result[i] = NSRect(origin: NSPoint(x: x, y: y), size: size)
            cursorY += (bottom ? 1 : -1) * (size.height + gap)
        }
        return result
    }
}
