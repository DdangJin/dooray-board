import AppKit
import DoorayBoardCore
import Foundation

@MainActor
public final class AppSessionCoordinator {
    public let settingsStore: any SettingsStorePort
    public let clock: any ClockPort
    public let calendar: any CalendarPort
    public let logger: (any LoggerPort)?
    public let workspace: any WorkspacePort
    public let connectionStatus: any ConnectionStatusPort
    public let roomDirectory: any RoomDirectoryPort
    public let focusWatcher: any FocusModeWatcherPort
    public let attachmentEnricher: any AttachmentEnricherPort
    public let threadReplyWatcher: (any ThreadReplyWatcherPort)?
    private let roomFeed: (any RoomFeedPort)?
    public let summarizer: (any MessageSummarizerPort)?
    public let loginItemManager: (any LoginItemPort)?
    public let updater: (any AppUpdaterPort)?
    public let hotKeyManager: any HotKeyPort
    public let engine: BoardEngine
    public let overlayCoordinator: OverlayCoordinator

    public var onStatusIconNeedsUpdate: (() -> Void)?
    public var onOpeningDestinationsNeedUpdate: (() -> Void)?
    public var onRescheduleSnoozeTimer: (() -> Void)?
    public var onMaintenanceScheduleNeedsUpdate: (() -> Void)?
    public var onOpenSettingsMenu: ((NSView) -> Void)?
    public var onPromptCustomDisplay: (() -> Void)?
    public var onUpdateStatusChanged: ((AppUpdateStatus) -> Void)?
    public var onPausedCatchUpAvailable: ((Int) -> Void)?

    public private(set) var lastEffectivePauseState: Bool = false
    public private(set) var updateStatus: AppUpdateStatus = .idle
    public private(set) var updateInstallGeneration: UInt64 = 0
    private var updateCheckGeneration: UInt64 = 0
    private var updateCheckWaiters: [@MainActor (AppUpdateStatus) -> Void] = []
    private var updateCheckIsUserInitiated = false
    private var updateAwaitingRestart: AppUpdateInstallResult?

    var restartableInstalledUpdate: AppUpdateInstallResult? {
        // The bundle path can change while a newer install is replacing it.
        if case .installing = updateStatus { return nil }
        return updateAwaitingRestart
    }

    private var lastFocusActiveLogState: Bool = false
    private var lastFocusDeactivationCount: UInt64 = 0
    private var boardSummaryRequests: [UUID: UUID] = [:]
    private var attachmentRequestGeneration: UInt64 = 0

    public init(
        settingsStore: any SettingsStorePort,
        clock: any ClockPort,
        calendar: any CalendarPort,
        logger: (any LoggerPort)?,
        workspace: any WorkspacePort,
        connectionStatus: any ConnectionStatusPort,
        roomDirectory: any RoomDirectoryPort,
        focusWatcher: any FocusModeWatcherPort,
        attachmentEnricher: any AttachmentEnricherPort,
        threadReplyWatcher: (any ThreadReplyWatcherPort)? = nil,
        roomFeed: (any RoomFeedPort)? = nil,
        summarizer: (any MessageSummarizerPort)? = nil,
        loginItemManager: (any LoginItemPort)? = nil,
        updater: (any AppUpdaterPort)? = nil,
        hotKeyManager: any HotKeyPort,
        engine: BoardEngine,
        overlayCoordinator: OverlayCoordinator
    ) {
        self.settingsStore = settingsStore
        self.clock = clock
        self.calendar = calendar
        self.logger = logger
        self.workspace = workspace
        self.connectionStatus = connectionStatus
        self.roomDirectory = roomDirectory
        self.focusWatcher = focusWatcher
        self.attachmentEnricher = attachmentEnricher
        self.threadReplyWatcher = threadReplyWatcher
        self.roomFeed = roomFeed
        self.summarizer = summarizer
        self.loginItemManager = loginItemManager
        self.updater = updater
        self.hotKeyManager = hotKeyManager
        self.engine = engine
        self.overlayCoordinator = overlayCoordinator
        overlayCoordinator.logger = logger
        overlayCoordinator.bannerSummarizer = summarizer
        // A display profile stores intended placement, not passive display fitting.
        overlayCoordinator.automaticallyPersistsWindowPlacement = !(settingsStore is any DisplayProfileStorePort)
        self.lastEffectivePauseState = settingsStore.load().isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar)
    }

    nonisolated private static func dispatchToMain(_ block: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                block()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    block()
                }
            }
        }
    }

    public func wire() {
        self.lastEffectivePauseState = settingsStore.load().isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar)
        engine.onScheduledSnoozeWake = { [weak self] in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                if self.reconcileObservedFocusState() {
                    // A transition already handles due snoozes when presentation is allowed.
                    self.handlePauseStateTransition(refreshStatus: true)
                } else {
                    self.applyEffects(self.engine.wakeDueSnoozedCards())
                }
            }
        }

        overlayCoordinator.cardRoomOpening = { [engine] id in
            engine.cardRoomOpening(cardId: id)
        }
        overlayCoordinator.onActivationAction = { [workspace] action in
            switch action {
            case .openDeepLink(let url), .openExternalURL(let url):
                return workspace.openURL(url)
            case .activateMessenger:
                return workspace.activateDoorayMessenger()
            }
        }
        overlayCoordinator.onReadCardActivationSucceeded = { [weak self] id in
            guard let self else { return }
            self.applyAdmissionEffects(self.engine.readCardActivationDidSucceed(cardId: id))
        }
        overlayCoordinator.onBannerActivationSucceeded = { [weak self] id in
            self?.completeBannerActivation(notificationId: id)
        }
        overlayCoordinator.onHideBannerStack = { [weak self] in self?.setBannerStackHidden(true) }
        overlayCoordinator.onBannerDismissed = { [weak self] notif in
            guard let self else { return }
            self.applyAdmissionEffects(self.engine.dismissBanner(notificationId: notif.id))
        }
        overlayCoordinator.onBannerActivated = { [weak self] notif, optionPressed in
            guard let self else { return }
            self.applyEffects(self.engine.activateCard(cardId: notif.id, optionPressed: optionPressed))
        }
        overlayCoordinator.onCardActivate = { [weak self] id, optionPressed in
            guard let self else { return }
            self.applyEffects(self.engine.activateCard(cardId: id, optionPressed: optionPressed))
        }
        overlayCoordinator.onCardDismiss = { [weak self] id in
            guard let self else { return }
            self.applyAdmissionEffects(self.engine.dismissCard(cardId: id))
        }
        overlayCoordinator.resolveRoomRuleTarget = { [weak self] item in
            self?.engine.roomRuleTarget(for: item)
        }
        overlayCoordinator.onChannelMute = { [weak self] target in
            self?.muteRoom(target)
        }
        overlayCoordinator.onChannelMuteTemporarily = { [weak self] target, duration in
            self?.muteRoomTemporarily(target, duration: duration)
        }
        overlayCoordinator.onChannelUnmute = { [weak self] target in
            self?.undoRoomMute(target, temporarily: false)
        }
        overlayCoordinator.onChannelUnmuteTemporary = { [weak self] target in
            self?.undoRoomMute(target, temporarily: true)
        }
        overlayCoordinator.onCardTogglePin = { [weak self] id in
            guard let self else { return }
            self.applyAdmissionEffects(self.engine.togglePin(cardId: id))
            self.onStatusIconNeedsUpdate?()
        }
        overlayCoordinator.onCardSnooze = { [weak self] id, schedule in
            guard let self else { return }
            self.applyAdmissionEffects(self.engine.snoozeCard(cardId: id, schedule: schedule))
        }
        overlayCoordinator.onWakeSnoozedCard = { [weak self] id in
            guard let self else { return }
            self.applyEffects(self.engine.wakeSnoozedCard(cardId: id))
        }
        overlayCoordinator.onWakeAllSnoozed = { [weak self] in
            guard let self else { return }
            self.applyEffects(self.engine.wakeAllSnoozedCards())
        }
        overlayCoordinator.onDismissBotCards = { [weak self] in
            guard let self else { return }
            self.applyAdmissionEffects(self.engine.dismissBotCards())
        }
        overlayCoordinator.onHideBoard = { [weak self] in
            self?.toggleHideBoard()
        }
        overlayCoordinator.onSelectDisplay = { [weak self] display in
            self?.applyDisplaySelection(display.name, displayId: display.displayId, displayUUID: display.uuid)
        }
        overlayCoordinator.onSelectBoardPlacement = { [weak self] placement in
            self?.selectBoardPlacement(placement)
        }
        overlayCoordinator.onToggleBoardWindowAlwaysOnTop = { [weak self] in
            self?.toggleBoardWindowAlwaysOnTop()
        }
        overlayCoordinator.onPromptCustomDisplay = { [weak self] in
            self?.onPromptCustomDisplay?()
        }
        overlayCoordinator.onBoardWindowFrameCommitted = { [weak self] frame, referenceVisibleFrame, movedToDisplay in
            self?.commitBoardWindowFrame(frame, referenceVisibleFrame: referenceVisibleFrame, movedToDisplay: movedToDisplay)
        }
        overlayCoordinator.onResetBoardWindowFrame = { [weak self] in
            self?.resetBoardWindowFrame()
        }
        overlayCoordinator.onStepResizeBoardWindow = { [weak self] grow in
            self?.stepResizeBoardWindow(grow: grow)
        }
        overlayCoordinator.onOpenSettingsMenu = { [weak self] anchor in
            self?.onOpenSettingsMenu?(anchor)
        }
        overlayCoordinator.onOpenMessenger = { [workspace] in _ = workspace.activateDoorayMessenger() }
        overlayCoordinator.onTogglePause = { [weak self] in
            self?.togglePause()
        }
        overlayCoordinator.onPauseDuration = { [weak self] minutes in
            self?.pause(minutes: minutes)
        }
        overlayCoordinator.onTogglePrivacyMode = { [weak self] in
            self?.togglePrivacyMode()
        }
        overlayCoordinator.onToggleVIPChannel = { [weak self] target in
            self?.toggleVIPRoom(target)
        }
        overlayCoordinator.onResetFilterToAll = { [weak self] in
            self?.resetFilterToAll()
        }
        overlayCoordinator.onCycleFilterMode = { [weak self] in
            self?.cycleFilterMode()
        }
        overlayCoordinator.onPauseStateTransition = { [weak self] in
            self?.handlePauseStateTransition()
        }
        overlayCoordinator.onUndoDismissed = { [weak self] in
            self?.undoOrRecallLastDisappeared()
        }
        overlayCoordinator.onRecallBoardNotification = { [weak self] id in
            guard let self else { return }
            self.applyAdmissionEffects(self.engine.replayBoardHeaderNotification(id: id))
        }
        overlayCoordinator.onRestoreDismissedCard = { [weak self] id in
            self?.restoreDismissed(cardId: id)
        }
        overlayCoordinator.onShowCatchUpArrivals = { [weak self] in
            self?.showPausedArrivals()
        }
        overlayCoordinator.onClearAll = { [weak self] includePinned in
            self?.dismissVisible(includePinned: includePinned)
        }

        connectionStatus.onStatusChanged = { [weak self] _ in
            Self.dispatchToMain { [weak self] in self?.refreshConnectionStatus() }
        }
        refreshConnectionStatus()

        roomDirectory.onRoomsRead = { [weak self] receipts, tenantHost, accountGeneration, replacesDirectory in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.applyAdmissionEffects(self.engine.markRoomsRead(
                    receipts, tenantHost: tenantHost, accountGeneration: accountGeneration, replacesDirectory: replacesDirectory
                ))
            }
        }

        focusWatcher.onFocusStateChanged = { [weak self] _ in
            Self.dispatchToMain { [weak self] in
                guard let self, self.reconcileObservedFocusState() else { return }
                self.handlePauseStateTransition(refreshStatus: true)
            }
        }

        hotKeyManager.onAction = { [weak self] action in
            Self.dispatchToMain { [weak self] in
                self?.handleHotKeyAction(action)
            }
        }

        threadReplyWatcher?.onThreadsConfirmed = { [weak self] threads, tenantHost, accountGeneration in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.applyNotificationEffects {
                    self.engine.confirmThreads(threads, tenantHost: tenantHost, accountGeneration: accountGeneration)
                }
            }
        }
        let showServerMessages: @Sendable ([DoorayNotification]) -> Void = { [weak self] items in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.applyNotificationEffects { self.engine.showBatch(items, bypassFilter: false) }
            }
        }
        threadReplyWatcher?.onNotifications = showServerMessages
        roomFeed?.onNotifications = showServerMessages
        let applyMessageChange: @Sendable (MessageChange, String?, UInt64?) -> Void = { [weak self] change, tenantHost, accountGeneration in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.applyNotificationEffects {
                    self.engine.applyMessageChange(change, tenantHost: tenantHost, accountGeneration: accountGeneration)
                }
            }
        }
        threadReplyWatcher?.onMessageChange = applyMessageChange
        roomFeed?.onMessageChange = applyMessageChange
        threadReplyWatcher?.onThreadReadObserved = { [weak self] channelId, seq, tenantHost, accountGeneration in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.applyNotificationEffects {
                    self.engine.markThreadRead(
                        channelId: channelId, through: seq, tenantHost: tenantHost, accountGeneration: accountGeneration, isObserved: true
                    )
                }
            }
        }
        threadReplyWatcher?.onThreadReadThrough = { [weak self] channelId, seq, tenantHost, accountGeneration in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.applyNotificationEffects {
                    self.engine.markThreadRead(
                        channelId: channelId, through: seq, tenantHost: tenantHost, accountGeneration: accountGeneration
                    )
                }
            }
        }
    }

    // Focus can be published before its callback reaches MainActor. Reconcile
    // outside the engine lock, then let the whole mutation finish before resuming.
    func withObservedFocus(_ update: () -> Void) {
        let focusChanged = reconcileObservedFocusState()
        update()
        if focusChanged { handlePauseStateTransition(refreshStatus: true) }
    }

    private func applyAdmissionEffects(_ update: @autoclosure () -> [BoardEffect], refreshStatus: Bool = false) {
        withObservedFocus { applyEffects(update(), refreshStatus: refreshStatus) }
    }

    private func applyNotificationEffects(_ update: () -> [BoardEffect]) {
        withObservedFocus {
            let effects = update()
            refreshBoardRecallIfNeeded(after: effects)
            // Recent history and paused arrivals can change without an active-count effect.
            applyEffects(effects, refreshStatus: true)
        }
    }

    private func refreshBoardRecallIfNeeded(after effects: [BoardEffect]) {
        // Deliveries and enrichment can change recall without changing any card.
        if overlayCoordinator.isBoardPresented, !effects.contains(where: {
            if case .renderBoard = $0 { return true }
            return false
        }) {
            overlayCoordinator.refreshBoardRecall(from: engine.snapshot)
        }
    }

    public func initializeFocusState() {
        let syncEnabled = settingsStore.load().syncWithMacOSFocus
        focusWatcher.setSyncEnabled(syncEnabled)
        focusWatcher.start()
        let initialFocus = syncEnabled && focusWatcher.isFocusActive
        let updated = settingsStore.update { $0.isMacOSFocusActive = initialFocus }
        lastFocusActiveLogState = initialFocus
        let effectivePaused = updated.isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar)
        lastEffectivePauseState = effectivePaused
        if initialFocus {
            overlayCoordinator.refreshPauseState()
            onRescheduleSnoozeTimer?()
            onStatusIconNeedsUpdate?()
        }
    }

    private func completeBannerActivation(notificationId: UUID) {
        applyAdmissionEffects(engine.bannerActivationDidSucceed(notificationId: notificationId))
    }

    public func applyEffects(_ effects: [BoardEffect]) {
        applyEffects(effects, refreshStatus: false)
    }

    private func applyEffects(_ effects: [BoardEffect], refreshStatus: Bool) {
        guard !effects.isEmpty else {
            if refreshStatus { onStatusIconNeedsUpdate?() }
            return
        }
        overlayCoordinator.apply(effects)
        var statusNeedsUpdate = refreshStatus
        var queuedSummaries: [(card: ChannelCard, fingerprint: String, token: UUID)] = []
        let summarizerAvailable = (summarizer?.isAvailable == true) && !(summarizer?.isThrottled ?? false)
        var didChangeBoardOrBanners = false

        for effect in effects {
            switch effect {
            case .requestAttachmentEnrichment(let notification, let channelId):
                let generation = attachmentRequestGeneration
                attachmentEnricher.enrich(notification: notification, channelId: channelId) { [weak self] notifId, att in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self, self.attachmentRequestGeneration == generation else { return }
                            self.withObservedFocus {
                                let resolvedAtt = att ?? NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil)
                                let (_, applyAttEffects) = self.engine.applyAttachment(
                                    notificationId: notifId, channelId: channelId, attachment: resolvedAtt
                                )
                                if !applyAttEffects.isEmpty { self.refreshBoardRecallIfNeeded(after: applyAttEffects) }
                                self.applyEffects(applyAttEffects)
                            }
                        }
                    }
                }
            case .requestCardSummary(let card, let fingerprint):
                if summarizerAvailable {
                    let token = UUID()
                    boardSummaryRequests[card.id] = token
                    queuedSummaries.append((card: card, fingerprint: fingerprint, token: token))
                } else {
                    boardSummaryRequests.removeValue(forKey: card.id)
                    applyEffects(engine.applyCardSummary(cardId: card.id, fingerprint: fingerprint, summary: nil, isTransientFailure: true))
                }
            case .cancelCardSummary(let cardId):
                boardSummaryRequests.removeValue(forKey: cardId)
                summarizer?.cancelSummary(forCardId: cardId)
            case .notifyActiveCountChanged:
                statusNeedsUpdate = true
            case .renderBoard, .showBanner, .updateBanner, .replaceBannerReceiptRow, .dismissBanner, .dismissAllBanners:
                didChangeBoardOrBanners = true
            case .executeActivation, .executeBannerActivation, .executeReadCardActivation, .playHighPrioritySound, .scheduleNextSnoozeWake:
                break
            }
        }
        if statusNeedsUpdate {
            onStatusIconNeedsUpdate?()
        }
        if didChangeBoardOrBanners {
            rescheduleMaintenanceIfAwake()
        }

        if let summarizer, !queuedSummaries.isEmpty {
            let current = queuedSummaries.compactMap { request -> (cardId: UUID, fingerprint: String)? in
                guard boardSummaryRequests[request.card.id] == request.token else { return nil }
                return (cardId: request.card.id, fingerprint: request.fingerprint)
            }
            applyEffects(engine.markCardsSummarizing(current))
            for item in queuedSummaries where boardSummaryRequests[item.card.id] == item.token {
                summarizer.summarizeWithOutcome(card: item.card, fingerprint: item.fingerprint) { [weak self, token = item.token] cardId, fp, outcome in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            // The same input can recur after a cancellation; only its current submission can finish it.
                            guard let self, self.boardSummaryRequests[cardId] == token else { return }
                            self.boardSummaryRequests.removeValue(forKey: cardId)
                            let summaryEffects: [BoardEffect]
                            switch outcome {
                            case .success(let res):
                                summaryEffects = self.engine.applyCardSummary(
                                    cardId: cardId,
                                    fingerprint: fp,
                                    summary: res.text,
                                    actionTag: res.actionTag,
                                    isTransientFailure: false
                                )
                            case .transientSkip:
                                summaryEffects = self.engine.applyCardSummary(
                                    cardId: cardId,
                                    fingerprint: fp,
                                    summary: nil,
                                    actionTag: nil,
                                    isTransientFailure: true
                                )
                            case .failed, .timedOut:
                                summaryEffects = self.engine.applyCardSummary(
                                    cardId: cardId,
                                    fingerprint: fp,
                                    summary: nil,
                                    actionTag: nil,
                                    isTransientFailure: false,
                                    timedOut: outcome == .timedOut
                                )
                            }
                            self.applyEffects(summaryEffects)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Event Handlers

    // Callbacks can arrive out of order, so read the status instead of trusting the one they carry.
    private func refreshConnectionStatus() {
        applyEffects(engine.updateConnectionStatus(connectionStatus.currentStatus), refreshStatus: true)
    }

    @discardableResult
    private func reconcileObservedFocusState() -> Bool {
        let settings = settingsStore.load()
        guard settings.syncWithMacOSFocus else { return false }
        // Use the latest state without losing an intervening deactivation.
        let observation = focusWatcher.focusObservation
        let isActive = observation.isActive
        let focusChanged = settings.isMacOSFocusActive != isActive
        let endedFocus = observation.deactivationCount != lastFocusDeactivationCount || (focusChanged && !isActive)
        lastFocusDeactivationCount = observation.deactivationCount
        guard focusChanged || (endedFocus && settings.focusSyncOverrideUntil != nil) else { return false }
        settingsStore.update { settings in
            settings.isMacOSFocusActive = isActive
            if endedFocus { settings.focusSyncOverrideUntil = nil }
        }
        if lastFocusActiveLogState != isActive {
            lastFocusActiveLogState = isActive
            logger?.log("app", "focusChanged", fields: ["active": .bool(isActive), "syncEnabled": .bool(settings.syncWithMacOSFocus)])
        }
        return true
    }

    public func handleHotKeyAction(_ action: HotKeyAction) {
        guard !engine.snapshot.isScreenLocked else { return }
        let settings = settingsStore.load()
        switch action {
        case .toggleHideBoard:
            if settings.displayMode == .dedicatedBoard {
                toggleHideBoard()
            } else {
                selectDisplayMode(.dedicatedBoard)
            }
        case .togglePause:
            togglePause()
        case .clearBoard:
            dismissVisible()
        case .undoDismissed:
            undoOrRecallLastDisappeared()
        case .openTopPriorityRoom:
            let (activated, effects) = engine.openTopPriorityCard(
                topmostBannerId: settings.displayMode == .banner
                    ? overlayCoordinator.topmostBannerId(position: settings.bannerPosition)
                    : nil
            )
            if activated {
                applyEffects(effects)
                onStatusIconNeedsUpdate?()
            }
        }
    }

    // MARK: - System Lifecycle Handlers

    private enum DisplayObservation {
        case startup, change, resume
    }

    private var observingDisplays = false
    private var displayChangePending = false
    private var unlockPending = false
    private var wakePending = false

    package func handleDisplayConfigurationChange() {
        guard observingDisplays || !engine.snapshot.isDisplaySleeping else { return }
        applyDisplayConfiguration(.change)
    }

    private func applyDisplayConfiguration(_ initial: DisplayObservation) {
        if observingDisplays {
            displayChangePending = true
            overlayCoordinator.prepareForDisplayObservation(pending: true)
            return
        }
        observingDisplays = true
        defer { observingDisplays = false }
        var observation = initial
        repeat {
            displayChangePending = false
            let unlock = unlockPending
            let wake = wakePending
            unlockPending = false
            wakePending = false
            overlayCoordinator.prepareForDisplayObservation()
            overlayCoordinator.withCurrentDisplays { displays in
                updateDisplayProfile(observation, displays: displays)
                if unlock { finishUnlock() }
                if wake { finishWake() }
            }
            // Only the outer scope can release the cached display list.
            observation = unlockPending || wakePending ? .resume : .change
        } while displayChangePending
    }

    private func updateDisplayProfile(_ observation: DisplayObservation, displays: [DisplayDescriptor]) {
        withObservedFocus {
            let effects = engine.activateDisplayProfile(for: displays)
            syncTargetDisplayIdentity(with: displays)
            if observation != .resume { logDisplayResolution(observation, displays: displays) }
            guard let effects else {
                if observation != .resume {
                    overlayCoordinator.relayoutIfNeeded()
                    onStatusIconNeedsUpdate?()
                }
                return
            }
            overlayCoordinator.prepareForDisplayProfileChange()
            if !effects.isEmpty {
                applyEffects(effects, refreshStatus: true)
            } else if engine.snapshot.displayMode == .dedicatedBoard {
                applyEffects([.renderBoard(engine.snapshot)], refreshStatus: true)
            } else {
                overlayCoordinator.refreshAppearance()
                onStatusIconNeedsUpdate?()
            }
        }
    }

    private func logDisplayResolution(_ observation: DisplayObservation, displays: [DisplayDescriptor]) {
        guard let logger else { return }
        let startup = observation == .startup
        if let resolved = ScreenMatcher.resolveTargetDisplay(for: settingsStore.load(), in: displays) {
            logger.log("screen", startup ? "resolved" : "changed", fields: [
                "displayId": .number(resolved.displayId), "width": .number(Int(resolved.frame.width)),
                "height": .number(Int(resolved.frame.height)),
            ])
        } else {
            logger.log("screen", startup ? "unavailable" : "disconnected", level: .warning, fields: [
                "displayCount": .number(displays.count),
            ])
        }
    }

    public func initializeScreenPresentation(isScreenLocked: Bool) {
        if isScreenLocked { handleScreenLocked() }
        applyDisplayConfiguration(.startup)
    }

    public func handleScreenLocked() {
        overlayCoordinator.setScreenLocked(true)
        applyEffects(engine.setScreenLocked(true))
    }

    public func handleScreenUnlocked() {
        // Unlock may restore due snoozes before a queued Focus callback arrives.
        refreshSyncedFocusState()
        unlockPending = true
        applyDisplayConfiguration(.resume)
    }

    private func finishUnlock() {
        let effects = engine.setScreenLocked(false)
        overlayCoordinator.setScreenLocked(false, renderIfEligible: false)
        applyEffects(effects)
        if !effects.contains(where: { if case .renderBoard = $0 { return true }; return false }) {
            overlayCoordinator.relayoutIfNeeded()
        }
        handlePauseStateTransition()
        overlayCoordinator.refreshClock()
    }

    public func handleDisplaySleeping() {
        guard !engine.snapshot.isDisplaySleeping else { return }
        threadReplyWatcher?.setDisplaySleeping(true)
        focusWatcher.setDisplaySleeping(true)
        applyEffects(engine.setDisplaySleeping(true))
        overlayCoordinator.setDisplaySleeping(true)
    }

    public func handleDisplayOrSystemWake() {
        threadReplyWatcher?.setDisplaySleeping(false)
        focusWatcher.setDisplaySleeping(false)
        refreshSyncedFocusState()
        wakePending = true
        applyDisplayConfiguration(.resume)
    }

    private func finishWake() {
        let wasDisplaySleeping = engine.snapshot.isDisplaySleeping
        overlayCoordinator.setDisplaySleeping(false)
        applyEffects(engine.setDisplaySleeping(false))
        handlePauseStateTransition(refreshStatus: false)
        pruneExpiredNotifications()
        overlayCoordinator.relayoutIfNeeded()
        overlayCoordinator.refreshClock()
        // Recent rows distinguish visible banners from replay candidates after layout.
        onStatusIconNeedsUpdate?()
        if !wasDisplaySleeping {
            // A system wake may arrive without a preceding display-sleep event.
            rescheduleMaintenanceIfAwake()
        }
    }

    public func handleClockChanged() {
        // A wall-clock jump can cross an assertion's end before its timer fires.
        refreshSyncedFocusState()
        handlePauseStateTransition(refreshStatus: true)
        refreshCalendarLabels()
    }

    private func refreshSyncedFocusState() {
        guard settingsStore.load().syncWithMacOSFocus else { return }
        _ = focusWatcher.refreshFocusState()
        reconcileObservedFocusState()
    }

    public func handleTimeZoneChanged() {
        handlePauseStateTransition()
        refreshCalendarLabels()
    }

    private func refreshCalendarLabels() {
        overlayCoordinator.refreshClock()
        if settingsStore.load().nextTemporaryMuteExpiry != nil {
            onStatusIconNeedsUpdate?()
        }
        rescheduleMaintenanceIfAwake()
    }

    public func handleExternalWindowActivationOrSpaceChange() {
        overlayCoordinator.bringBannersToFrontIfNeeded()
        refreshOpeningDestinations()
    }

    private func refreshOpeningDestinations() {
        overlayCoordinator.refreshOpenActionLabels()
        onOpeningDestinationsNeedUpdate?()
    }

    public func handleLowPowerModeChanged(_ isLowPower: Bool) {
        overlayCoordinator.refreshAppearance()
        if !isLowPower {
            prewarmSummarizerIfEligible()
            let settings = settingsStore.load()
            if settings.enableOnDeviceSummary && settings.displayMode == .dedicatedBoard {
                applyEffects(engine.refreshSummariesForSettingsChange())
            }
        }
        logger?.log("app", "lowPowerModeChanged", fields: ["enabled": .bool(isLowPower)])
    }

    public func handleThermalStateChanged() {
        overlayCoordinator.refreshBannerSummaries()
        let info = ProcessInfo.processInfo
        guard !info.isLowPowerModeEnabled else { return }
        let thermal = info.thermalState
        guard thermal == .nominal || thermal == .fair else { return }
        prewarmSummarizerIfEligible()
        let settings = settingsStore.load()
        let shouldRefreshSummaries = settings.enableOnDeviceSummary && settings.displayMode == .dedicatedBoard
        if shouldRefreshSummaries {
            applyEffects(engine.refreshSummariesForSettingsChange())
        }
        logger?.log("app", "thermalStateRecovered", fields: [
            "state": .number(thermal.rawValue), "summariesRefreshed": .bool(shouldRefreshSummaries),
        ])
    }

    private func rescheduleMaintenanceIfAwake() {
        guard !engine.snapshot.isDisplaySleeping else { return }
        onMaintenanceScheduleNeedsUpdate?()
    }

    public func nextMaintenanceWakeDelay(now: Date? = nil) -> TimeInterval {
        let current = now ?? clock.now()
        let cal = calendar.calendar
        let settings = settingsStore.load()

        var candidates: [Date] = []
        if let autoExpireDate = engine.nextAutoExpireDate(settings: settings, now: current) {
            candidates.append(autoExpireDate.addingTimeInterval(1.0))
        }
        if let until = settings.nextTemporaryMuteExpiry {
            candidates.append(until)
        }
        if let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: current)) {
            candidates.append(tomorrow.addingTimeInterval(1.0))
        }
        let earliest = candidates
            .map { max(1.0, $0.timeIntervalSince(current)) }
            .min() ?? 3600.0
        return min(3600.0, earliest)
    }

    public func handleMemoryPressure(critical: Bool) {
        if critical {
            attachmentRequestGeneration &+= 1
            overlayCoordinator.cancelBannerSummaries()
            boardSummaryRequests.removeAll()
        }
        attachmentEnricher.purgeCachesOnMemoryPressure(critical: critical)
        threadReplyWatcher?.purgeCachesOnMemoryPressure(critical: critical)
        summarizer?.purgeCachesOnMemoryPressure(critical: critical)
        applyEffects(engine.purgeCachesOnMemoryPressure(critical: critical))
        if critical { onStatusIconNeedsUpdate?() }
        logger?.log("app", "memoryPressureHandled", level: .warning, fields: ["critical": .bool(critical)])
    }

    private func pruneExpiredNotifications() {
        // The displayed expiry can change at midnight even if the mute stays active.
        let hadTemporaryMutes = settingsStore.load().nextTemporaryMuteExpiry != nil
        applyAdmissionEffects(engine.pruneExpiredNotifications(), refreshStatus: hadTemporaryMutes)
    }

    public func handleAutoExpireTick() {
        pruneExpiredNotifications()
        let settings = settingsStore.load()
        if settings.syncWithMacOSFocus {
            focusWatcher.checkIfChanged()
        }
        let now = clock.now()
        let cal = calendar.calendar
        if settings.hasExpiredPauseTimer(at: now)
            || settings.isEffectivelyPaused(at: now, calendar: cal) != lastEffectivePauseState {
            handlePauseStateTransition()
        } else {
            applyAdmissionEffects(engine.wakeDueSnoozedCards())
        }
    }

    public func handlePauseStateTransition() {
        reconcileObservedFocusState()
        handlePauseStateTransition(refreshStatus: true)
    }

    private func handlePauseStateTransition(refreshStatus: Bool) {
        let now = clock.now()
        let cal = calendar.calendar
        var expiredAny = false
        let updated = settingsStore.update { settings in
            if !settings.isPaused {
                if let until = settings.pausedUntil, until <= now {
                    settings.pausedUntil = nil
                    expiredAny = true
                }
                if let ov = settings.quietHoursOverrideUntil, ov <= now {
                    settings.quietHoursOverrideUntil = nil
                    expiredAny = true
                }
                if let fov = settings.focusSyncOverrideUntil, fov <= now {
                    settings.focusSyncOverrideUntil = nil
                    expiredAny = true
                }
            }
        }
        let effectivePaused = updated.isEffectivelyPaused(at: now, calendar: cal)
        let wasEffectivelyPaused = lastEffectivePauseState
        lastEffectivePauseState = effectivePaused
        if !effectivePaused {
            applyEffects(engine.wakeDueSnoozedCards())
            if wasEffectivelyPaused && engine.snapshot.pausedArrivalCount > 0 {
                let count = engine.snapshot.pausedArrivalCount
                onPausedCatchUpAvailable?(count)
            }
        }
        onRescheduleSnoozeTimer?()
        if refreshStatus { onStatusIconNeedsUpdate?() }
        overlayCoordinator.refreshPauseState()
        overlayCoordinator.refreshBannerSummaries()
        if expiredAny {
            logger?.log("app", "pauseTimerExpired", fields: ["paused": .bool(effectivePaused)])
        }
    }

    // MARK: - Actions & CLI Commands

    public func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            _ = workspace.openURL(url)
        }
    }

    public func unhideBoardIfNeeded() {
        let settings = settingsStore.load()
        if settings.displayMode == .dedicatedBoard && settings.isBoardHidden {
            applyEffects(engine.setBoardHidden(false))
            onStatusIconNeedsUpdate?()
        }
    }

    public func sendTestToast() {
        unhideBoardIfNeeded()
        let settings = settingsStore.load()
        let item = NotificationClassifier.makeNotification(
            title: "Dooray 테스트 알림",
            subtitle: "Dooray Messenger",
            body: "지정한 모니터에서 두레이 신규 알림이 정상 표시됩니다.",
            deliveredDate: clock.now(),
            isTest: true,
            rule: settings.mentionRule
        )
        applyAdmissionEffects(engine.show(item, bypassFilter: true))
    }

    /// What the server supplied most recently, for recall of messages the board never showed.
    private var recentServerMessages: [DoorayNotification] {
        (roomFeed?.recentNotifications ?? []) + (threadReplyWatcher?.recentNotifications ?? [])
    }

    public func replayLatest() {
        withObservedFocus {
            let effects = engine.replayLatest(fallbackCandidates: recentServerMessages)
            if !effects.isEmpty { applyEffects(effects, refreshStatus: true) }
        }
    }

    public func replayNotification(id: UUID) {
        withObservedFocus {
            let effects = engine.replayNotification(id: id, fallbackCandidates: recentServerMessages)
            guard !effects.isEmpty else { return }
            if let bannerID = effects.lazy.compactMap({ effect -> UUID? in
                guard case .showBanner(let item) = effect, item.containsReceipt(id: id) else { return nil }
                return item.id
            }).first {
                overlayCoordinator.prioritizeSpaceHiddenBanner(id: bannerID)
            }
            applyEffects(effects, refreshStatus: true)
        }
    }

    public func replayAllDisappeared(maxCount: Int? = nil) {
        withObservedFocus {
            let effects = engine.replayAllDisappeared(maxCount: maxCount, fallbackCandidates: recentServerMessages)
            if !effects.isEmpty { applyEffects(effects, refreshStatus: true) }
        }
    }

    func recentHistoryForControls() -> (items: [RecentNotificationMenuItem], bannerReplayAllCount: Int) {
        engine.recentHistoryForControls(
            fallbackCandidates: recentServerMessages, presentedBanners: overlayCoordinator.presentedBannerDeliveries,
            isBoardPresented: overlayCoordinator.isBoardPresented
        )
    }

    public func recentNotificationMenuItems() -> [RecentNotificationMenuItem] {
        engine.recentHistory(
            fallbackCandidates: recentServerMessages, presentedBanners: overlayCoordinator.presentedBannerDeliveries,
            isBoardPresented: overlayCoordinator.isBoardPresented
        )
    }

    public func nextReplayableTitle() -> String? {
        engine.nextDisappearedReplayCandidate(fallbackCandidates: recentServerMessages)?.title
    }

    public func undoOrRecallLastDisappeared() {
        if settingsStore.load().displayMode == .dedicatedBoard && !engine.snapshot.dismissedHistory.isEmpty {
            restoreLastDismissed()
        } else {
            replayLatest()
        }
    }

    public func dismissVisible(includePinned: Bool = false) {
        applyAdmissionEffects(includePinned ? engine.clearBoard(includePinned: true) : engine.dismissVisible())
    }

    public func setBannerStackHidden(_ hidden: Bool) {
        applyEffects(engine.setBannerStackHidden(hidden))
        onStatusIconNeedsUpdate?()
    }

    public func toggleHideBoard() {
        updateBoardHidden(nil, logCategory: "app")
    }

    public func setBoardHidden(_ hidden: Bool) {
        updateBoardHidden(hidden, logCategory: "app")
    }

    private func updateBoardHidden(_ hidden: Bool?, logCategory: StaticString) {
        let current = settingsStore.load()
        guard current.displayMode == .dedicatedBoard else { return }
        let nextHidden = hidden ?? !current.isBoardHidden
        applyEffects(engine.setBoardHidden(nextHidden))
        onStatusIconNeedsUpdate?()
        logger?.log(logCategory, "boardHiddenChanged", fields: ["hidden": .bool(nextHidden)])
    }

    public func togglePrivacyMode() {
        updatePrivacyMode(nil, logCategory: "app")
    }

    public func setPrivacyMode(_ enabled: Bool) {
        updatePrivacyMode(enabled, logCategory: "app")
    }

    private func updatePrivacyMode(_ enabled: Bool?, logCategory: StaticString) {
        let updated = settingsStore.update { $0.privacyModeEnabled = enabled ?? !$0.privacyModeEnabled }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log(logCategory, "privacyModeChanged", fields: ["enabled": .bool(updated.privacyModeEnabled)])
    }

    func addVIPRoom(_ target: RoomRuleTarget) {
        withObservedFocus { finishVIPRoomChange(engine.addVIPChannel(target)) }
    }

    func removeVIPRule(_ target: RoomRuleTarget) {
        withObservedFocus { finishVIPRoomChange(engine.removeVIPRule(target)) }
    }

    public func toggleVIPRoom(_ target: RoomRuleTarget) {
        withObservedFocus { finishVIPRoomChange(engine.toggleVIPChannel(target)) }
        logger?.log("app", "vipRoomToggled")
    }

    private func finishVIPRoomChange(_ effects: [BoardEffect]) {
        guard !effects.isEmpty else { return }
        applyEffects(effects)
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
    }

    public func toggleDimStandbyMode() {
        let updated = settingsStore.update { $0.dimStandbyMode.toggle() }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "dimStandbyModeChanged", fields: ["enabled": .bool(updated.dimStandbyMode)])
    }

    public func toggleSyncWithMacOSFocus() {
        let updated = settingsStore.update { settings in
            settings.syncWithMacOSFocus.toggle()
            if !settings.syncWithMacOSFocus {
                settings.focusSyncOverrideUntil = nil
            }
        }
        focusWatcher.setSyncEnabled(updated.syncWithMacOSFocus)
        // Deliveries can already be queued ahead of the watcher's callback.
        refreshSyncedFocusState()
        handlePauseStateTransition()
        logger?.log("app", "focusSyncChanged", fields: ["enabled": .bool(updated.syncWithMacOSFocus)])
    }

    public func toggleHideFromScreenSharing() {
        let updated = settingsStore.update { $0.hideFromScreenSharing.toggle() }
        overlayCoordinator.refreshSharingType()
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "hideFromScreenSharingChanged", fields: ["enabled": .bool(updated.hideFromScreenSharing)])
    }

    public func toggleEnableGlobalHotKeys() {
        let updated = settingsStore.update { $0.enableGlobalHotKeys.toggle() }
        if updated.enableGlobalHotKeys {
            hotKeyManager.registerAll()
        } else {
            hotKeyManager.unregisterAll()
        }
        overlayCoordinator.updateBoardShortcutHints(enabled: updated.enableGlobalHotKeys)
        onStatusIconNeedsUpdate?()
        logger?.log("app", "globalHotKeysChanged", fields: ["enabled": .bool(updated.enableGlobalHotKeys)])
    }

    public func toggleUseDeepLinkOnCardClick() {
        let updated = settingsStore.update { $0.useDeepLinkOnCardClick.toggle() }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "deepLinkOnCardClickChanged", fields: ["enabled": .bool(updated.useDeepLinkOnCardClick)])
    }

    public func prewarmSummarizerIfEligible() {
        let settings = settingsStore.load()
        guard settings.enableOnDeviceSummary,
              settings.displayMode == .dedicatedBoard,
              !settings.isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar),
              !(summarizer?.isThrottled ?? false) else {
            return
        }
        summarizer?.prewarm()
    }

    public func toggleEnableOnDeviceSummary() {
        let updated = settingsStore.update { $0.enableOnDeviceSummary.toggle() }
        overlayCoordinator.refreshBannerSummaries()
        if updated.enableOnDeviceSummary && updated.displayMode == .dedicatedBoard {
            summarizer?.prewarm()
        }
        applyEffects(engine.refreshSummariesForSettingsChange())
        onStatusIconNeedsUpdate?()
        logger?.log("app", "onDeviceSummaryChanged", fields: ["enabled": .bool(updated.enableOnDeviceSummary)])
    }

    public func loginItemMenuState() -> LoginItemMenuState? {
        guard let mgr = loginItemManager else { return nil }
        return LoginItemPolicy.menuState(
            status: mgr.status,
            location: mgr.locationState,
            launchAgentConfigured: mgr.launchAgentConfigured
        )
    }

    @discardableResult
    public func toggleLaunchAtLogin() -> LoginItemToggleResult {
        guard let mgr = loginItemManager else {
            logger?.log("app", "launchAtLoginFailed", level: .error, fields: ["reason": "managerUnavailable"])
            return .failed("로그인 항목 관리자를 사용할 수 없습니다.")
        }
        if mgr.launchAgentConfigured {
            logger?.log("app", "launchAtLoginBlocked", level: .warning, fields: ["reason": "launchAgentConfigured"])
            return .managedByLaunchAgent
        }
        switch mgr.status {
        case .enabled:
            do {
                try mgr.unregister()
                let next = mgr.status
                logger?.log("app", "launchAtLoginUnregistered", fields: ["status": .code(next.rawValue)])
                return .updated(next)
            } catch {
                logger?.log("app", "launchAtLoginUnregisterFailed", level: .error, fields: ["code": .number((error as NSError).code)])
                return .failed(error.localizedDescription)
            }
        case .requiresApproval:
            mgr.openSystemSettingsLoginItems()
            logger?.log("app", "launchAtLoginApprovalRequested")
            return .requiresApproval
        case .notRegistered, .notFound:
            let location = mgr.locationState
            guard location.isEligible else {
                logger?.log("app", "launchAtLoginBlocked", level: .warning, fields: [
                    "reason": Self.loginItemLocationCode(location),
                ])
                return .blockedByLocation(location)
            }
            do {
                try mgr.register()
                let next = mgr.status
                logger?.log("app", "launchAtLoginRegistered", fields: ["status": .code(next.rawValue)])
                if next == .requiresApproval {
                    mgr.openSystemSettingsLoginItems()
                    return .requiresApproval
                }
                return .updated(next)
            } catch {
                logger?.log("app", "launchAtLoginRegisterFailed", level: .error, fields: ["code": .number((error as NSError).code)])
                return .failed(error.localizedDescription)
            }
        }
    }

    private static func loginItemLocationCode(_ location: LoginItemLocationState) -> LogValue {
        switch location {
        case .eligible: "eligible"
        case .translocated: "translocated"
        case .mountedVolume: "mountedVolume"
        case .outsideApplications: "outsideApplications"
        case .notAppBundle: "notAppBundle"
        }
    }

    public func restoreLastDismissed() {
        guard !engine.snapshot.dismissedHistory.isEmpty else { return }
        unhideBoardIfNeeded()
        let (title, effects) = engine.restoreLastDismissed()
        applyEffects(effects)
        if title != nil {
            onStatusIconNeedsUpdate?()
            logger?.log("app", "dismissedCardRestored", fields: ["source": "lastDismissed"])
        }
    }

    public func restoreDismissed(cardId: UUID) {
        guard engine.snapshot.dismissedHistory.contains(where: { $0.id == cardId }) else { return }
        unhideBoardIfNeeded()
        let (title, effects) = engine.restoreDismissed(cardId: cardId)
        applyEffects(effects)
        if title != nil {
            onStatusIconNeedsUpdate?()
            logger?.log("app", "dismissedCardRestored", fields: ["source": "selection"])
        }
    }

    public func wakeSnoozed(cardId: UUID) {
        unhideBoardIfNeeded()
        applyEffects(engine.wakeSnoozedCard(cardId: cardId))
    }

    public func wakeAllSnoozed() {
        unhideBoardIfNeeded()
        applyEffects(engine.wakeAllSnoozedCards())
    }

    public func showPausedArrivals() {
        withObservedFocus {
            let count = engine.snapshot.pausedArrivalCount
            let effects = engine.openPausedArrivals()
            if !effects.isEmpty {
                applyEffects(effects)
            } else {
                unhideBoardIfNeeded()
                applyEffects([.renderBoard(engine.snapshot)])
            }
            onStatusIconNeedsUpdate?()
            if count > 0 {
                logger?.log("app", "pausedArrivalsOpened", fields: ["count": .number(count)])
            }
        }
    }

    func quickControlOpening(for shortcut: QuickControlShortcut) -> CardRoomOpening? {
        quickControlCardID(for: shortcut).map { engine.cardRoomOpening(cardId: $0) }
    }

    func openQuickControlShortcut(
        _ shortcut: QuickControlShortcut, matching opening: CardRoomOpening, optionPressed: Bool
    ) -> Bool {
        guard !engine.snapshot.isScreenLocked else { return false }
        switch shortcut {
        case .important(let id):
            guard engine.activeHighPriorityItems.prefix(QuickControlPanel.importantRowLimit).contains(where: { $0.id == id })
            else { return false }
        case .recent(let id):
            guard recentHistoryForControls().items.prefix(QuickControlPanel.recentRowLimit).contains(where: {
                $0.id == id && $0.isCurrentlyVisible
            }) else { return false }
        }
        guard let cardID = quickControlCardID(for: shortcut) else { return false }
        let effects = engine.activateCard(cardId: cardID, optionPressed: optionPressed, matching: opening)
        applyEffects(effects)
        guard effects.contains(where: {
            switch $0 {
            case .executeActivation, .executeBannerActivation, .executeReadCardActivation: true
            default: false
            }
        }) else { return false }
        onStatusIconNeedsUpdate?()
        return true
    }

    private func quickControlCardID(for shortcut: QuickControlShortcut) -> UUID? {
        switch shortcut {
        case .important(let id): id
        case .recent(let id): engine.recentShortcutCardID(notificationID: id, displayMode: settingsStore.load().displayMode)
        }
    }

    public func selectQuietHours(_ opt: QuietHoursOption) {
        settingsStore.update { settings in
            settings.quietHoursOption = opt
            settings.quietHoursOverrideUntil = nil
        }
        handlePauseStateTransition()
        logger?.log("app", "quietHoursChanged", fields: ["mode": .code(opt.rawValue)])
    }

    public func updateCustomQuietHours(startMinute: Int, endMinute: Int, weekdaysOnly: Bool) {
        let clampedStart = max(0, min(1439, startMinute))
        let clampedEnd = max(0, min(1439, endMinute))
        settingsStore.update { settings in
            settings.customQuietStartMinute = clampedStart
            settings.customQuietEndMinute = clampedEnd
            settings.customQuietWeekdaysOnly = weekdaysOnly
            if settings.quietHoursOption == .custom {
                settings.quietHoursOverrideUntil = nil
            }
        }
        handlePauseStateTransition()
        logger?.log("app", "customQuietHoursChanged", fields: [
            "startMinute": .number(clampedStart), "endMinute": .number(clampedEnd), "weekdaysOnly": .bool(weekdaysOnly),
        ])
    }

    public func togglePause() {
        reconcileObservedFocusState()
        let now = clock.now()
        let cal = calendar.calendar
        let updated = settingsStore.update { settings in
            if settings.isEffectivelyPaused(at: now, calendar: cal) {
                settings.resumeFromPause(at: now, calendar: cal)
            } else {
                settings.isPaused = true
                settings.pausedUntil = nil
            }
        }
        handlePauseStateTransition()
        logger?.log("app", "pauseChanged", fields: ["paused": .bool(updated.isEffectivelyPaused(at: now, calendar: cal))])
    }

    public func resumePause() {
        reconcileObservedFocusState()
        let now = clock.now()
        let cal = calendar.calendar
        settingsStore.update { settings in
            settings.resumeFromPause(at: now, calendar: cal)
        }
        handlePauseStateTransition()
        logger?.log("app", "pauseResumed")
    }

    public func toggleManualPause() {
        let updated = settingsStore.update { settings in
            if settings.isPaused {
                settings.isPaused = false
            } else {
                settings.isPaused = true
                settings.pausedUntil = nil
            }
        }
        handlePauseStateTransition()
        logger?.log("app", "manualPauseChanged", fields: ["paused": .bool(updated.isPaused)])
    }

    public func snooze(minutes: Int) {
        guard minutes > 0 else { return }
        let now = clock.now()
        settingsStore.update { settings in
            settings.isPaused = false
            settings.pausedUntil = now.addingTimeInterval(TimeInterval(minutes * 60))
        }
        handlePauseStateTransition()
        logger?.log("app", "pauseSnoozed", fields: ["minutes": .number(minutes)])
    }

    public func pause(minutes: Int) {
        if minutes < 0 {
            settingsStore.update { settings in
                settings.isPaused = true
                settings.pausedUntil = nil
            }
            handlePauseStateTransition()
            logger?.log("app", "manualPauseChanged", fields: ["paused": .bool(true)])
            return
        }
        if minutes == 1440 {
            let now = clock.now()
            let cal = calendar.calendar
            let nextDay = cal.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
            let midnight = cal.startOfDay(for: nextDay)
            settingsStore.update { settings in
                settings.isPaused = false
                settings.pausedUntil = midnight
            }
            handlePauseStateTransition()
            logger?.log("app", "pausedUntilTomorrow")
            return
        }
        snooze(minutes: minutes)
    }

    public func togglePlaySoundOnHighPriority() {
        let updated = settingsStore.update { $0.playSoundOnHighPriority.toggle() }
        logger?.log("app", "highPrioritySoundChanged", fields: ["enabled": .bool(updated.playSoundOnHighPriority)])
    }

    public func selectAutoExpire(_ opt: AutoExpireOption) {
        settingsStore.update { $0.autoExpireOption = opt }
        pruneExpiredNotifications()
        rescheduleMaintenanceIfAwake()
        logger?.log("app", "autoExpireChanged", fields: ["minutes": .number(opt.rawValue)])
    }

    public func toggleKeepHighPriorityOnAutoExpire() {
        let updated = settingsStore.update { $0.keepHighPriorityOnAutoExpire.toggle() }
        pruneExpiredNotifications()
        rescheduleMaintenanceIfAwake()
        logger?.log("app", "keepHighPriorityOnAutoExpireChanged", fields: ["enabled": .bool(updated.keepHighPriorityOnAutoExpire)])
    }

    public func selectFontScalePercent(_ percent: Int) {
        let normalized = FontScale.normalized(percent)
        guard settingsStore.load().fontScalePercent != normalized else { return }
        settingsStore.update { $0.fontScalePercent = normalized }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "fontScaleChanged", fields: ["percent": .number(normalized)])
    }

    public func selectBackdropOpacity(_ opt: BackdropOpacityOption) {
        settingsStore.update { $0.backdropOpacity = opt }
        overlayCoordinator.refreshAppearance()
        logger?.log("app", "backdropOpacityChanged", fields: ["mode": .code(opt.rawValue)])
    }

    public func selectFilterMode(_ mode: FilterMode) {
        settingsStore.update { $0.filterMode = mode }
        applyAdmissionEffects(engine.applyFilterChanges())
        logger?.log("app", "filterModeChanged", fields: ["mode": .code(mode.rawValue)])
    }

    public func resetFilterToAll() {
        settingsStore.update { $0.filterMode = .priorityAll }
        applyAdmissionEffects(engine.applyFilterChanges())
        logger?.log("app", "filterModeChanged", fields: ["mode": "priorityAll", "source": "boardPill"])
    }

    public func cycleFilterMode() {
        let allModes = FilterMode.allCases
        let current = settingsStore.load().filterMode
        let next: FilterMode
        if let idx = allModes.firstIndex(of: current) {
            next = allModes[(idx + 1) % allModes.count]
        } else {
            next = .priorityAll
        }
        selectFilterMode(next)
    }

    public func toggleChannelMention() {
        let updated = settingsStore.update { $0.includeChannelMention.toggle() }
        applyAdmissionEffects(engine.reclassifyAll())
        overlayCoordinator.refreshAppearance()
        logger?.log("app", "channelMentionChanged", fields: ["enabled": .bool(updated.includeChannelMention)])
    }

    public func updateMentionKeywords(_ keywords: [String]) {
        settingsStore.update { $0.mentionKeywords = keywords }
        applyAdmissionEffects(engine.reclassifyAll())
        overlayCoordinator.refreshAppearance()
        logger?.log("app", "mentionKeywordsUpdated", fields: ["count": .number(keywords.count)])
    }

    public func updateMutedKeywords(_ keywords: [String]) {
        settingsStore.update { $0.mutedKeywords = keywords }
        applyAdmissionEffects(engine.applyFilterChanges())
        onStatusIconNeedsUpdate?()
        logger?.log("app", "mutedKeywordsUpdated", fields: ["count": .number(keywords.count)])
    }

    public func selectAlertSound(_ soundName: String) {
        let trimmed = soundName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "Glass" : trimmed
        settingsStore.update { $0.alertSoundName = resolved }
        workspace.playHighPrioritySound(named: resolved)
        logger?.log("app", "alertSoundChanged", fields: ["usesDefault": .bool(resolved == "Glass")])
    }

    public func muteRoom(_ target: RoomRuleTarget) {
        applyRoomMute(target)
    }

    public func muteRoomTemporarily(_ target: RoomRuleTarget, duration: TimeInterval) {
        applyRoomMute(target, duration: duration)
    }

    private func applyRoomMute(_ target: RoomRuleTarget, duration: TimeInterval? = nil) {
        withObservedFocus {
            let effects = engine.muteRoom(target, duration: duration)
            guard !effects.isEmpty else { return }
            applyEffects(effects)
            overlayCoordinator.relayoutIfNeeded()
        }
    }

    func unmuteAllRooms(for account: String) {
        guard engine.unmuteAllChannels(for: account) else { return }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        rescheduleMaintenanceIfAwake()
    }

    public func unmuteConversation(_ id: String, temporarily: Bool) {
        settingsStore.update {
            if temporarily { $0.mutedUntilByChannelId.removeValue(forKey: id) }
            else { $0.hiddenChannelIds.remove(id) }
        }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        if temporarily { rescheduleMaintenanceIfAwake() }
    }

    private func undoRoomMute(_ target: RoomRuleTarget, temporarily: Bool) {
        applyEffects(engine.undoRoomMute(target, temporarily: temporarily), refreshStatus: true)
        overlayCoordinator.relayoutIfNeeded()
        if temporarily { rescheduleMaintenanceIfAwake() }
        logger?.log("app", "roomMuteUndone", fields: ["temporary": .bool(temporarily)])
    }

    public func selectDisplayMode(_ mode: DisplayMode) {
        applyAdmissionEffects(engine.setDisplayMode(mode))
        onStatusIconNeedsUpdate?()
        logger?.log("app", "displayModeChanged", fields: ["mode": .code(mode.rawValue)])
    }

    public func switchDisplayMode() {
        applyAdmissionEffects(engine.switchDisplayMode())
        onStatusIconNeedsUpdate?()
        logger?.log("app", "displayModeChanged", fields: ["mode": .code(settingsStore.load().displayMode.rawValue)])
    }

    public func selectDuration(_ sec: Double) {
        settingsStore.update { $0.toastDuration = sec }
        overlayCoordinator.refreshAppearance()
        logger?.log("app", "bannerDurationChanged", fields: ["milliseconds": .number(Int64(exactly: (sec * 1000).rounded()))])
    }

    public func selectPosition(_ pos: BannerPosition) {
        settingsStore.update { $0.bannerPosition = pos }
        overlayCoordinator.refreshAppearance()
        logger?.log("app", "bannerPositionChanged", fields: ["position": .code(pos.rawValue)])
    }

    public func selectBoardPlacement(_ placement: BoardPlacement) {
        settingsStore.update { $0.boardPlacement = placement }
        unhideBoardIfNeeded()
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "boardPlacementChanged", fields: ["placement": .code(placement.rawValue)])
    }

    public func toggleBoardWindowAlwaysOnTop() {
        let updated = settingsStore.update { $0.boardWindowAlwaysOnTop.toggle() }
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "boardWindowAlwaysOnTopChanged", fields: ["enabled": .bool(updated.boardWindowAlwaysOnTop)])
    }

    /// Window-mode recovery: recenters the board at the default size on the target display and saves it.
    public func resetBoardWindowFrame() {
        if settingsStore.load().boardPlacement == .window {
            unhideBoardIfNeeded()
        }
        overlayCoordinator.resetBoardWindowFrame()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "boardWindowFrameReset")
    }

    /// Accessible window-mode resize step («창 크게» / «창 작게»); the new frame is saved.
    public func stepResizeBoardWindow(grow: Bool) {
        overlayCoordinator.stepResizeBoardWindow(grow: grow)
        logger?.log("app", "boardWindowResized", fields: ["direction": grow ? "grow" : "shrink"])
    }

    /// Saves the window-mode frame; when the user dragged the board onto another monitor, that monitor
    /// becomes the target display so banners and display menus follow the window.
    public func commitBoardWindowFrame(
        _ frame: DisplayRect, referenceVisibleFrame: DisplayRect?, movedToDisplay: DisplayDescriptor?
    ) {
        settingsStore.update { settings in
            settings.boardWindowFrame = frame
            settings.boardWindowReferenceVisibleFrame = referenceVisibleFrame
            if let movedToDisplay {
                settings.targetDisplayName = movedToDisplay.name
                settings.targetDisplayId = movedToDisplay.displayId
                settings.targetDisplayUUID = movedToDisplay.uuid
                settings.cliDisplayOverride = nil
            }
        }
        guard let movedToDisplay else { return }
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("app", "boardWindowMoved", fields: ["displayId": .number(movedToDisplay.displayId)])
    }

    /// Records the connected target's current ID and UUID, so settings saved before UUID support survive the
    /// next reconnect. Name-only selections stay name-only.
    public func syncTargetDisplayIdentity(with displays: [DisplayDescriptor]) {
        let settings = settingsStore.load()
        guard settings.targetDisplayId != nil,
              let display = ScreenMatcher.resolveTargetDisplay(
                named: settings.targetDisplayName, preferredDisplayId: settings.targetDisplayId,
                preferredDisplayUUID: settings.targetDisplayUUID, in: displays
              ),
              display.displayId != 0, let uuid = display.uuid, !uuid.isEmpty, !uuid.contains(","),
              settings.targetDisplayId != display.displayId || settings.targetDisplayUUID != uuid else { return }
        let updated = settingsStore.update { settings in
            settings.targetDisplayId = display.displayId
            settings.targetDisplayUUID = uuid
        }
        if updated.targetDisplayId == display.displayId, updated.targetDisplayUUID == uuid {
            logger?.log("screen", "identityUpdated", fields: ["displayId": .number(display.displayId)])
        }
    }

    public func applyDisplaySelection(
        _ name: String,
        displayId: UInt32? = nil,
        displayUUID: String? = nil
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settingsStore.update { settings in
            let oldSelection = settings.boardWindowReferenceVisibleFrame != nil
                && (settings.targetDisplayName != trimmed || settings.targetDisplayId != displayId
                    || settings.targetDisplayUUID != displayUUID) ? settings : nil
            settings.targetDisplayName = trimmed
            settings.targetDisplayId = displayId
            // Save the menu's physical identity; the numeric ID may have been reassigned while it was open.
            settings.targetDisplayUUID = displayUUID
            settings.cliDisplayOverride = nil
            if let oldSelection, !overlayCoordinator.resolvesToSameSavedDisplay(oldSelection, settings) {
                settings.boardWindowReferenceVisibleFrame = nil
            }
        }
        overlayCoordinator.relayoutIfNeeded(persistWindowPlacement: true)
        onStatusIconNeedsUpdate?()
        logger?.log("app", "targetDisplayChanged", fields: ["displayId": .number(displayId)])
    }

    // MARK: - Hybrid Updater (Default A: Notification + Link / Optional B: In-App Replace)

    private static func updateErrorCode(_ error: AppUpdateError) -> LogValue {
        switch error {
        case .network: "network"
        case .invalidResponse: "invalidResponse"
        case .missingAsset: "missingAsset"
        case .checksumMismatch: "checksumMismatch"
        case .invalidSignature: "invalidSignature"
        case .notEligibleBundlePath: "notEligibleBundlePath"
        case .unwritableInstallDirectory: "unwritableInstallDirectory"
        case .installFailed: "installFailed"
        }
    }

    private func setUpdateStatus(_ status: AppUpdateStatus) {
        updateStatus = status
        onUpdateStatusChanged?(status)
    }

    public func checkForUpdates(
        userInitiated: Bool = false,
        completion: (@MainActor (AppUpdateStatus) -> Void)? = nil
    ) {
        guard let updater else {
            let status = AppUpdateStatus.failed("업데이트 확인기를 사용할 수 없습니다.")
            if userInitiated {
                logger?.log("updater", "checkFailed", level: .warning, fields: ["reason": "updaterUnavailable"])
            }
            setUpdateStatus(status)
            completion?(status)
            return
        }
        switch updateStatus {
        case .checking:
            if let completion { updateCheckWaiters.append(completion) }
            updateCheckIsUserInitiated = updateCheckIsUserInitiated || userInitiated
            return
        case .installing:
            completion?(updateStatus)
            return
        case .idle, .upToDate, .updateAvailable, .restartRequired, .failed:
            break
        }

        updateCheckGeneration &+= 1
        let generation = updateCheckGeneration
        let currentVer = updater.currentVersion
        if let completion { updateCheckWaiters.append(completion) }
        updateCheckIsUserInitiated = userInitiated
        setUpdateStatus(.checking)
        guard generation == updateCheckGeneration else { return }
        updater.checkLatestRelease { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.updateCheckGeneration == generation,
                          case .checking = self.updateStatus else { return }

                    let nextStatus: AppUpdateStatus
                    switch result {
                    case .success(let release?) where self.updateAwaitingRestart.map({
                        AppUpdatePolicy.isNewer(remoteVersion: release.version, currentVersion: $0.installedVersion)
                    }) ?? true:
                        nextStatus = .updateAvailable(release)
                        self.logger?.log("updater", "releaseAvailable")
                    case .success:
                        nextStatus = self.updateAwaitingRestart.map(AppUpdateStatus.restartRequired)
                            ?? .upToDate(checkedVersion: currentVer)
                        if self.updateCheckIsUserInitiated, self.updateAwaitingRestart == nil {
                            self.logger?.log("updater", "upToDate")
                        }
                    case .failure(let error):
                        nextStatus = self.updateAwaitingRestart.map(AppUpdateStatus.restartRequired)
                            ?? .failed(error.userMessage)
                        if self.updateCheckIsUserInitiated {
                            self.logger?.log("updater", "checkFailed", level: .warning, fields: ["reason": Self.updateErrorCode(error)])
                        }
                    }
                    self.finishUpdateCheck(with: nextStatus)
                }
            }
        }
    }

    private func finishUpdateCheck(with status: AppUpdateStatus) {
        let waiters = updateCheckWaiters
        updateCheckWaiters = []
        setUpdateStatus(status)
        for waiter in waiters { waiter(status) }
    }

    @discardableResult
    public func openReleasePage(for release: AppReleaseInfo) -> Bool {
        let opened = workspace.openURL(release.releasePageURL)
        logger?.log("updater", "releasePageOpenCompleted", level: opened ? .info : .warning, fields: ["opened": .bool(opened)])
        return opened
    }

    public func installUpdateInApp(
        _ release: AppReleaseInfo,
        completion: @escaping @MainActor (Result<AppUpdateInstallResult, AppUpdateError>) -> Void
    ) {
        guard let updater else {
            let err = AppUpdateError.installFailed("업데이트 설치기를 사용할 수 없습니다.")
            logger?.log("updater", "installFailed", level: .error, fields: ["reason": "updaterUnavailable"])
            completion(.failure(err))
            return
        }
        if case .installing = updateStatus {
            completion(.failure(.installFailed("이미 업데이트가 진행 중입니다.")))
            return
        }

        if let installed = updateAwaitingRestart,
           !AppUpdatePolicy.isNewer(remoteVersion: release.version, currentVersion: installed.installedVersion) {
            completion(.success(installed))
            return
        }

        updateInstallGeneration &+= 1
        updateCheckGeneration &+= 1
        finishUpdateCheck(with: .installing(version: release.version))
        logger?.log("updater", "installStarted")
        updater.installUpdate(release: release) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch result {
                    case .success(let installed):
                        self.logger?.log("updater", "installSucceeded", fields: [
                            "requiresRelaunch": .bool(installed.requiresRelaunch),
                            "mayNeedTCCRegrant": .bool(installed.mayNeedTCCRegrant),
                        ])
                        self.updateAwaitingRestart = installed.requiresRelaunch ? installed : nil
                        self.setUpdateStatus(installed.requiresRelaunch
                            ? .restartRequired(installed)
                            : .upToDate(checkedVersion: installed.installedVersion))
                    case .failure(let error):
                        self.logger?.log("updater", "installFailed", level: .error, fields: ["reason": Self.updateErrorCode(error)])
                        // Keep the retry and release page available without discarding the installed update.
                        self.setUpdateStatus(.updateAvailable(release))
                    }
                    completion(result)
                }
            }
        }
    }

    public func handleTestNotification(
        title: String,
        body: String,
        subtitle: String?,
        channelId: String?,
        attachment: NotificationAttachment?
    ) {
        unhideBoardIfNeeded()
        let settings = settingsStore.load()
        let testItem = NotificationClassifier.makeNotification(
            title: title,
            subtitle: subtitle,
            body: body,
            deliveredDate: clock.now(),
            isTest: true,
            channelId: channelId,
            attachment: attachment,
            rule: settings.mentionRule
        )
        logger?.log("cli", "testNotificationReceived", fields: ["priority": .code(testItem.priority.logLabel)])
        applyAdmissionEffects(engine.show(testItem, bypassFilter: true))
    }

    public func handleClearCommand() {
        logger?.log("cli", "clearReceived")
        applyAdmissionEffects(engine.dismissActiveNotifications())
    }

    public func handleSimulateRead(all: Bool, channelId: String?) {
        if all {
            logger?.log("cli", "simulateReadReceived", fields: ["scope": "all"])
            threadReplyWatcher?.recordSimulatedReadOfAll(at: clock.now())
            applyAdmissionEffects(engine.markAllRead(includeTest: true))
        } else if let channelId, !channelId.isEmpty {
            logger?.log("cli", "simulateReadReceived", fields: ["scope": "channel"])
            let observation = roomDirectory.simulateRead()
            if let observation { threadReplyWatcher?.recordSimulatedRead(channelId: channelId, observation) }
            applyAdmissionEffects(engine.markSimulatedChannelRead(channelId: channelId, observation: observation))
        }
    }

    public func handleRemoteCommand(_ command: String) {
        switch command {
        case "pause":
            pause(minutes: -1)
        case "resume":
            resumePause()
        case "hide", "show":
            updateBoardHidden(command == "hide", logCategory: "remote")
        case "privacy:on", "privacy:off":
            updatePrivacyMode(command == "privacy:on", logCategory: "remote")
        case "privacy:toggle":
            togglePrivacyMode()
        default:
            logger?.log("remote", "commandIgnored", level: .warning, fields: ["reason": "unknownCommand"])
        }
    }
}
