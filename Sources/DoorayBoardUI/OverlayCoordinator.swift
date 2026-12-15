import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class OverlayCoordinator: OverlayCoordinatorProtocol {
    private let maxVisibleBanners = 4
    private let margin: CGFloat = 16
    private let gap: CGFloat = 10

    private var activeBanners: [BannerPanel] = []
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

    public var activeBannerCount: Int { activeBanners.count }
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

            case .dismissBanner(let id):
                if let panel = activeBanners.first(where: { $0.notification.id == id }) {
                    dismiss(panel, animated: true)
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
        guard !isScreenLocked, !latestSnapshot.isScreenLocked, !activeBanners.isEmpty else { return }
        bannerReassertCountForTesting += 1
        for panel in activeBanners {
            panel.ensureAlwaysOnTop()
        }
    }

    public func relayoutIfNeeded() {
        if settingsProvider().displayMode == .dedicatedBoard {
            renderBoardIfEligible(latestSnapshot)
        }

        guard !activeBanners.isEmpty else { return }
        let settings = settingsProvider()
        guard let display = resolveTargetDisplay(settings: settings) else {
            dismissAllBanners(animated: false)
            return
        }

        let frames = computeBannerFrames(
            for: activeBanners,
            in: display.visibleFrame,
            position: settings.bannerPosition
        )
        if MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
            for (idx, panel) in activeBanners.enumerated() where idx < frames.count {
                panel.setFrame(frames[idx], display: true)
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                for (idx, panel) in activeBanners.enumerated() where idx < frames.count {
                    panel.animator().setFrame(frames[idx], display: true)
                }
            }
        }
        for panel in activeBanners {
            panel.syncHoverFromCursor()
            panel.ensureAlwaysOnTop()
        }
    }

    // MARK: - Board Panel Management

    private func resolveTargetDisplay(settings: SettingsSnapshot) -> DisplayDescriptor? {
        let displays = displaysProvider()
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

        guard shouldShow, let display = resolveTargetDisplay(settings: settings) else {
            closeBoardPanel()
            return
        }

        dismissAllBanners(animated: false)

        let screenRect = NSRect(
            x: display.frame.x,
            y: display.frame.y,
            width: display.frame.width,
            height: display.frame.height
        )

        if let existing = boardPanel {
            existing.updateSharingType(hideFromScreenSharing: settings.hideFromScreenSharing)
            existing.update(
                frame: screenRect,
                snapshot: snapshot,
                settings: settings,
                highlightedCardId: snapshot.highlightedCardId,
                pulseHighPriority: snapshot.pulseHighPriority
            )
            existing.showWithoutActivating()
            latestSnapshot.highlightedCardId = nil
            latestSnapshot.pulseHighPriority = false
            return
        }

        let panel = DedicatedBoardPanel(
            frame: screenRect,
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

        if let existingPanel = activeBanners.first(where: { $0.notification.id == notification.id }) {
            existingPanel.update(with: notification, settings: settings)
            relayoutIfNeeded()
            existingPanel.ensureAlwaysOnTop()
            existingPanel.scheduleDismiss(after: settings.toastDuration)
            return
        }

        while activeBanners.count >= maxVisibleBanners {
            var victimIdx = 0
            for idx in activeBanners.indices {
                if activeBanners[idx].notification.priority > activeBanners[victimIdx].notification.priority {
                    victimIdx = idx
                }
            }
            dismiss(activeBanners[victimIdx], animated: false, relayout: false)
        }

        let snoozeHandler: ((BannerPanel) -> Void)? = onCardSnooze != nil ? { [weak self] p in
            self?.onCardSnooze?(p.notification.id, 30 * 60)
            self?.dismiss(p, animated: true)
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
        panel.onDismissRequested = { [weak self] p in
            self?.onBannerDismissed?(p.notification)
            self?.dismiss(p, animated: true)
        }
        panel.onActivateRequested = { [weak self] p, optionPressed in
            self?.onBannerActivated?(p.notification, optionPressed)
            self?.dismiss(p, animated: true)
        }
        panel.onSnoozeDurationRequested = onCardSnooze != nil ? { [weak self] p, duration in
            self?.onCardSnooze?(p.notification.id, duration)
            self?.dismiss(p, animated: true)
        } : nil
        panel.onMuteChannelRequested = onChannelMute != nil ? { [weak self] p in
            self?.onChannelMute?(p.notification.title)
        } : nil
        panel.onMuteChannelTemporarilyRequested = onChannelMuteTemporarily != nil ? { [weak self] p, duration in
            self?.onChannelMuteTemporarily?(p.notification.title, duration)
        } : nil
        panel.onToggleVIPRequested = onToggleVIPChannel != nil ? { [weak self] p in
            self?.onToggleVIPChannel?(p.notification.title)
        } : nil
        panel.onOpenAttachmentLinkRequested = { [weak self] p, url in
            guard let self else { return }
            if let onCardOpenLink = self.onCardOpenLink {
                onCardOpenLink(p.notification.id, url)
            } else {
                self.onActivationAction?(.openExternalURL(url))
            }
            self.dismiss(p, animated: true)
        }

        activeBanners.append(panel)

        let frames = computeBannerFrames(
            for: activeBanners,
            in: display.visibleFrame,
            position: settings.bannerPosition
        )
        guard let newFrame = frames.last else { return }

        if MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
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

        panel.scheduleDismiss(after: settings.toastDuration)
    }

    private func dismissAllBanners(animated: Bool) {
        let copy = activeBanners
        for panel in copy {
            dismiss(panel, animated: animated, relayout: false)
        }
    }

    private func dismiss(_ panel: BannerPanel, animated: Bool, relayout: Bool = true) {
        guard let idx = activeBanners.firstIndex(where: { $0 === panel }) else { return }
        panel.markClosing()
        activeBanners.remove(at: idx)

        let finishClose: @MainActor () -> Void = {
            panel.orderOut(nil)
            panel.close()
        }

        if animated && !MotionPolicy.shouldReduceMotion(input: motionInputProvider()) {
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
