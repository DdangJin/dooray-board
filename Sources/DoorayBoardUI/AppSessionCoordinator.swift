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
    public let watcher: any NotificationWatcherPort
    public let doorayLogWatcher: any ReadSyncWatcherPort
    public let focusWatcher: any FocusModeWatcherPort
    public let attachmentEnricher: any AttachmentEnricherPort
    public let threadReplyWatcher: (any ThreadReplyWatcherPort)?
    public let summarizer: (any MessageSummarizerPort)?
    public let loginItemManager: (any LoginItemPort)?
    public let updater: (any AppUpdaterPort)?
    public let hotKeyManager: any HotKeyPort
    public let engine: BoardEngine
    public let overlayCoordinator: OverlayCoordinator

    public var onStatusIconNeedsUpdate: (() -> Void)?
    public var onRescheduleSnoozeTimer: (() -> Void)?
    public var onMaintenanceScheduleNeedsUpdate: (() -> Void)?
    public var onOpenSettingsMenu: ((NSView) -> Void)?
    public var onPromptCustomDisplay: (() -> Void)?
    public var onUpdateStatusChanged: ((AppUpdateStatus) -> Void)?
    public var onPausedCatchUpAvailable: ((Int) -> Void)?

    public private(set) var lastEffectivePauseState: Bool = false
    public private(set) var updateStatus: AppUpdateStatus = .idle
    private var lastFocusActiveLogState: Bool = false

    public init(
        settingsStore: any SettingsStorePort,
        clock: any ClockPort,
        calendar: any CalendarPort,
        logger: (any LoggerPort)?,
        workspace: any WorkspacePort,
        watcher: any NotificationWatcherPort,
        doorayLogWatcher: any ReadSyncWatcherPort,
        focusWatcher: any FocusModeWatcherPort,
        attachmentEnricher: any AttachmentEnricherPort,
        threadReplyWatcher: (any ThreadReplyWatcherPort)? = nil,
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
        self.watcher = watcher
        self.doorayLogWatcher = doorayLogWatcher
        self.focusWatcher = focusWatcher
        self.attachmentEnricher = attachmentEnricher
        self.threadReplyWatcher = threadReplyWatcher
        self.summarizer = summarizer
        self.loginItemManager = loginItemManager
        self.updater = updater
        self.hotKeyManager = hotKeyManager
        self.engine = engine
        self.overlayCoordinator = overlayCoordinator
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
        engine.onScheduledEffects = { [weak self] effects in
            Self.dispatchToMain { [weak self] in
                self?.applyEffects(effects)
            }
        }

        overlayCoordinator.onBannerDismissed = { [weak self] notif in
            guard let self else { return }
            self.applyEffects(self.engine.dismissBanner(notificationId: notif.id))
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
            self.applyEffects(self.engine.dismissCard(cardId: id))
        }
        overlayCoordinator.onChannelMute = { [weak self] title in
            guard let self else { return }
            self.applyEffects(self.engine.hideChannel(title: title))
        }
        overlayCoordinator.onChannelMuteTemporarily = { [weak self] title, duration in
            self?.muteRoomTemporarily(title: title, duration: duration)
        }
        overlayCoordinator.onChannelUnmute = { [weak self] title in
            self?.undoMuteRoom(title: title)
        }
        overlayCoordinator.onChannelUnmuteTemporary = { [weak self] title in
            self?.undoTemporaryMuteRoom(title: title)
        }
        overlayCoordinator.onCardTogglePin = { [weak self] id in
            guard let self else { return }
            self.applyEffects(self.engine.togglePin(cardId: id))
            self.onStatusIconNeedsUpdate?()
        }
        overlayCoordinator.onCardSnooze = { [weak self] id, duration in
            guard let self else { return }
            self.applyEffects(self.engine.snoozeCard(cardId: id, duration: duration))
        }
        overlayCoordinator.onWakeSnoozedCard = { [weak self] id in
            guard let self else { return }
            self.applyEffects(self.engine.wakeSnoozedCard(cardId: id))
        }
        overlayCoordinator.onWakeAllSnoozed = { [weak self] in
            guard let self else { return }
            self.applyEffects(self.engine.wakeAllSnoozedCards())
        }
        overlayCoordinator.onCardOpenLink = { [weak self] id, url in
            guard let self else { return }
            self.applyEffects(self.engine.openAttachmentLink(cardId: id, url: url))
        }
        overlayCoordinator.onDismissBotCards = { [weak self] in
            guard let self else { return }
            self.applyEffects(self.engine.dismissBotCards())
        }
        overlayCoordinator.onHideBoard = { [weak self] in
            self?.toggleHideBoard()
        }
        overlayCoordinator.onSelectDisplay = { [weak self] name, dispId in
            self?.applyDisplaySelection(name, displayId: dispId)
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
        overlayCoordinator.onBoardWindowFrameCommitted = { [weak self] frame, movedToDisplay in
            self?.commitBoardWindowFrame(frame, movedToDisplay: movedToDisplay)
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
        overlayCoordinator.onOpenFullDiskAccess = { [weak self] in
            self?.openFullDiskAccessSettings()
        }
        overlayCoordinator.onTogglePause = { [weak self] in
            self?.togglePause()
        }
        overlayCoordinator.onPauseDuration = { [weak self] minutes in
            self?.pause(minutes: minutes)
        }
        overlayCoordinator.onTogglePrivacyMode = { [weak self] in
            self?.togglePrivacyMode()
        }
        overlayCoordinator.onToggleVIPChannel = { [weak self] title in
            self?.toggleVIPRoom(title: title)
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
        overlayCoordinator.onShowCatchUpArrivals = { [weak self] in
            self?.showPausedArrivals()
        }
        overlayCoordinator.onClearAll = { [weak self] in
            self?.dismissVisible()
        }

        watcher.onEvent = { [weak self] event in
            Self.dispatchToMain { [weak self] in
                self?.handleWatcherEvent(event)
            }
        }

        doorayLogWatcher.onEvent = { [weak self] event in
            Self.dispatchToMain { [weak self] in
                self?.handleReadSyncEvent(event)
            }
        }

        focusWatcher.onFocusStateChanged = { [weak self] isActive in
            Self.dispatchToMain { [weak self] in
                self?.handleFocusStateChanged(isActive)
            }
        }

        hotKeyManager.onAction = { [weak self] action in
            Self.dispatchToMain { [weak self] in
                self?.handleHotKeyAction(action)
            }
        }

        threadReplyWatcher?.onNotifications = { [weak self] items in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                let beforePaused = self.engine.snapshot.pausedArrivalCount
                self.applyEffects(self.engine.showBatch(items, bypassFilter: false))
                if self.engine.snapshot.pausedArrivalCount != beforePaused {
                    self.onStatusIconNeedsUpdate?()
                }
            }
        }
        threadReplyWatcher?.onThreadRead = { [weak self] channelId, knownTitles in
            Self.dispatchToMain { [weak self] in
                guard let self else { return }
                self.doorayLogWatcher.recordSimulatedRead(channelId: channelId)
                self.applyEffects(self.engine.markChannelRead(channelId: channelId, knownTitles: knownTitles))
            }
        }
    }

    public func initializeFocusState() {
        let initialFocus = focusWatcher.isFocusActive
        let updated = settingsStore.update { $0.isMacOSFocusActive = initialFocus }
        focusWatcher.setSyncEnabled(updated.syncWithMacOSFocus)
        lastFocusActiveLogState = initialFocus
        let effectivePaused = updated.isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar)
        lastEffectivePauseState = effectivePaused
        if initialFocus && updated.syncWithMacOSFocus {
            overlayCoordinator.refreshPauseState()
            onRescheduleSnoozeTimer?()
            onStatusIconNeedsUpdate?()
        }
    }

    public func applyEffects(_ effects: [BoardEffect]) {
        guard !effects.isEmpty else { return }
        overlayCoordinator.apply(effects)
        var summaryRequestsToMark: [(cardId: UUID, fingerprint: String)] = []
        var queuedSummaries: [(card: ChannelCard, fingerprint: String)] = []
        let summarizerAvailable = (summarizer?.isAvailable == true) && !(summarizer?.isThrottled ?? false)
        var didChangeBoardOrBanners = false

        for effect in effects {
            switch effect {
            case .requestAttachmentEnrichment(let notification, let channelId):
                attachmentEnricher.enrich(notification: notification, channelId: channelId) { [weak self] notifId, att in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            let resolvedAtt = att ?? NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil)
                            let (_, applyAttEffects) = self.engine.applyAttachment(notificationId: notifId, attachment: resolvedAtt)
                            self.applyEffects(applyAttEffects)
                        }
                    }
                }
            case .requestCardSummary(let card, let fingerprint):
                if summarizerAvailable {
                    summaryRequestsToMark.append((cardId: card.id, fingerprint: fingerprint))
                    queuedSummaries.append((card: card, fingerprint: fingerprint))
                } else {
                    applyEffects(engine.applyCardSummary(cardId: card.id, fingerprint: fingerprint, summary: nil, isTransientFailure: true))
                }
            case .cancelCardSummary(let cardId):
                summarizer?.cancelSummary(forCardId: cardId)
            case .notifyActiveCountChanged, .notifyPromotedToMention:
                onStatusIconNeedsUpdate?()
            case .renderBoard, .showBanner, .dismissBanner, .dismissAllBanners:
                didChangeBoardOrBanners = true
            case .executeActivation, .playHighPrioritySound, .scheduleNextSnoozeWake:
                break
            }
        }
        if didChangeBoardOrBanners {
            onMaintenanceScheduleNeedsUpdate?()
        }

        if let summarizer, summarizerAvailable, !queuedSummaries.isEmpty {
            applyEffects(engine.markCardsSummarizing(summaryRequestsToMark))
            for item in queuedSummaries {
                summarizer.summarizeWithOutcome(card: item.card, fingerprint: item.fingerprint) { [weak self] cardId, fp, outcome in
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            guard let self else { return }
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
                            case .failed:
                                summaryEffects = self.engine.applyCardSummary(
                                    cardId: cardId,
                                    fingerprint: fp,
                                    summary: nil,
                                    actionTag: nil,
                                    isTransientFailure: false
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

    public func handleWatcherEvent(_ event: NotificationFeedEvent) {
        switch event {
        case .statusChanged(let status):
            applyEffects(engine.updateWatcherStatus(status))
            onStatusIconNeedsUpdate?()
        case .notifications(let items):
            for item in items {
                let resolvedId = item.channelId ?? doorayLogWatcher.lookupChannelId(forTitle: item.title)
                threadReplyWatcher?.recordOSNotificationDelivered(
                    channelId: resolvedId,
                    title: item.title,
                    cleanBody: item.cleanBody,
                    deliveredDate: item.deliveredDate
                )
            }
            let beforePaused = engine.snapshot.pausedArrivalCount
            applyEffects(engine.showBatch(items, bypassFilter: false))
            if engine.snapshot.pausedArrivalCount != beforePaused {
                onStatusIconNeedsUpdate?()
            }
        }
    }

    public func handleReadSyncEvent(_ event: ReadSyncEvent) {
        switch event {
        case .channelMappingDiscovered(let title, let channelId):
            let (_, effects) = engine.backfillChannelId(title: title, channelId: channelId)
            applyEffects(effects)
        case .channelRead(let channelId, let knownTitles):
            threadReplyWatcher?.recordChannelRead(channelId: channelId)
            applyEffects(engine.markChannelRead(channelId: channelId, knownTitles: knownTitles))
        case .allRead:
            threadReplyWatcher?.recordAllRead()
            applyEffects(engine.markAllRead(includeTest: false))
        case .allReadBefore(let before):
            threadReplyWatcher?.recordAllRead()
            applyEffects(engine.markAllRead(includeTest: false, before: before))
        case .channelTransition(let transition):
            threadReplyWatcher?.recordChannelTransition(transition, activeChannelId: doorayLogWatcher.activeChannelId)
        case .unreadCountIncreased(let oldCount, let newCount):
            threadReplyWatcher?.recordUnreadCountIncreased(
                delta: max(1, newCount - oldCount),
                activeChannelId: doorayLogWatcher.activeChannelId
            )
        case .threadsOverviewUnreadDecreased:
            threadReplyWatcher?.recordThreadsOverviewUnreadDecreased()
        }
    }

    public func handleFocusStateChanged(_ isActive: Bool) {
        settingsStore.update { settings in
            settings.isMacOSFocusActive = isActive
            if !isActive {
                settings.focusSyncOverrideUntil = nil
            }
        }
        if lastFocusActiveLogState != isActive {
            lastFocusActiveLogState = isActive
            let syncEnabled = settingsStore.load().syncWithMacOSFocus
            logger?.log("[app] macOS Focus active=\(isActive) (sync=\(syncEnabled))")
        }
        handlePauseStateTransition()
    }

    public func handleHotKeyAction(_ action: HotKeyAction) {
        guard !engine.snapshot.isScreenLocked else { return }
        let mode = settingsStore.load().displayMode
        switch action {
        case .toggleHideBoard:
            if mode == .dedicatedBoard {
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
            let (activated, effects) = engine.openTopPriorityCard(optionPressed: false)
            if activated {
                applyEffects(effects)
                onStatusIconNeedsUpdate?()
            }
        }
    }

    // MARK: - System Lifecycle Handlers

    public func handleScreenLocked() {
        overlayCoordinator.setScreenLocked(true)
        applyEffects(engine.setScreenLocked(true))
    }

    public func handleScreenUnlocked() {
        let effects = engine.setScreenLocked(false)
        let hasRenderBoard = effects.contains {
            if case .renderBoard = $0 { return true }
            return false
        }
        overlayCoordinator.setScreenLocked(false, renderIfEligible: !hasRenderBoard)
        applyEffects(effects)
        if settingsStore.load().syncWithMacOSFocus {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        overlayCoordinator.refreshClock()
    }

    public func handleDisplaySleeping() {
        watcher.setDisplaySleeping(true)
        doorayLogWatcher.setDisplaySleeping(true)
        threadReplyWatcher?.setDisplaySleeping(true)
        focusWatcher.setDisplaySleeping(true)
        applyEffects(engine.setDisplaySleeping(true))
        overlayCoordinator.setDisplaySleeping(true)
    }

    public func handleDisplayOrSystemWake() {
        watcher.setDisplaySleeping(false)
        doorayLogWatcher.setDisplaySleeping(false)
        threadReplyWatcher?.setDisplaySleeping(false)
        focusWatcher.setDisplaySleeping(false)
        overlayCoordinator.setDisplaySleeping(false)
        applyEffects(engine.setDisplaySleeping(false))
        if settingsStore.load().syncWithMacOSFocus {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        applyEffects(engine.pruneExpiredNotifications())
        applyEffects(engine.wakeDueSnoozedCards())
        overlayCoordinator.relayoutIfNeeded()
        overlayCoordinator.refreshClock()
    }

    public func handleClockChanged() {
        handlePauseStateTransition()
        applyEffects(engine.wakeDueSnoozedCards())
        overlayCoordinator.refreshClock()
    }

    public func handleTimeZoneChanged() {
        handlePauseStateTransition()
        overlayCoordinator.refreshClock()
    }

    public func handleExternalWindowActivationOrSpaceChange() {
        overlayCoordinator.bringBannersToFrontIfNeeded()
    }

    public func handleLowPowerModeChanged(_ isLowPower: Bool) {
        watcher.setLowPowerMode(isLowPower)
        doorayLogWatcher.setLowPowerMode(isLowPower)
        threadReplyWatcher?.setLowPowerMode(isLowPower)
        overlayCoordinator.refreshAppearance()
        if !isLowPower {
            prewarmSummarizerIfEligible()
            let settings = settingsStore.load()
            if settings.enableOnDeviceSummary && settings.displayMode == .dedicatedBoard {
                applyEffects(engine.refreshSummariesForSettingsChange())
            }
        }
        logger?.log("[app] low power mode = \(isLowPower)")
    }

    public func handleThermalStateChanged() {
        let info = ProcessInfo.processInfo
        guard !info.isLowPowerModeEnabled else { return }
        let thermal = info.thermalState
        guard thermal == .nominal || thermal == .fair else { return }
        prewarmSummarizerIfEligible()
        let settings = settingsStore.load()
        if settings.enableOnDeviceSummary && settings.displayMode == .dedicatedBoard {
            applyEffects(engine.refreshSummariesForSettingsChange())
        }
        logger?.log("[app] thermal state cooled to \(thermal.rawValue); refreshed summaries")
    }

    public func nextMaintenanceWakeDelay(now: Date? = nil) -> TimeInterval {
        let current = now ?? clock.now()
        let cal = calendar.calendar
        let settings = settingsStore.load()

        var candidates: [Date] = []
        if let autoExpireDate = engine.nextAutoExpireDate(settings: settings, now: current) {
            candidates.append(autoExpireDate.addingTimeInterval(1.0))
        }
        for until in settings.mutedUntilByTitle.values {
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
        attachmentEnricher.purgeCachesOnMemoryPressure(critical: critical)
        threadReplyWatcher?.purgeCachesOnMemoryPressure(critical: critical)
        summarizer?.purgeCachesOnMemoryPressure(critical: critical)
        engine.purgeCachesOnMemoryPressure(critical: critical)
        logger?.log("[app] memory pressure handled (critical=\(critical))")
    }

    public func handleAutoExpireTick() {
        applyEffects(engine.pruneExpiredNotifications())
        applyEffects(engine.wakeDueSnoozedCards())
        let settings = settingsStore.load()
        if settings.syncWithMacOSFocus {
            focusWatcher.checkIfChanged()
        }
        let now = clock.now()
        let cal = calendar.calendar
        if settings.hasExpiredPauseTimer(at: now)
            || settings.isEffectivelyPaused(at: now, calendar: cal) != lastEffectivePauseState {
            handlePauseStateTransition()
        }
    }

    public func handlePauseStateTransition() {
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
        onStatusIconNeedsUpdate?()
        overlayCoordinator.refreshPauseState()
        if expiredAny {
            logger?.log("[app] pause/snooze timer transitioned (paused=\(effectivePaused))")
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
            recId: 0,
            title: "Dooray 테스트 알림",
            subtitle: "Dooray Messenger",
            body: "지정한 모니터에서 두레이 신규 알림이 정상 표시됩니다.",
            deliveredDate: clock.now(),
            isTest: true,
            rule: settings.mentionRule
        )
        applyEffects(engine.show(item, bypassFilter: true))
    }

    private var watcherFallbackCandidates: [DoorayNotification] {
        var items = watcher.recentNotifications
        if let latest = watcher.latestNotification,
           !items.contains(where: { $0.id == latest.id || (latest.recId > 0 && $0.recId == latest.recId) }) {
            items.insert(latest, at: 0)
        }
        if let threadItems = threadReplyWatcher?.recentNotifications, !threadItems.isEmpty {
            for t in threadItems {
                let duplicate = items.contains { existing in
                    if existing.id == t.id || (t.recId > 0 && existing.recId == t.recId) {
                        return true
                    }
                    let sameChannel: Bool = {
                        if let chA = t.channelId, !chA.isEmpty, let chB = existing.channelId, !chB.isEmpty {
                            return chA == chB
                        }
                        return ChannelTitleMatcher.titlesMatch(existing.title, t.title)
                    }()
                    guard sameChannel, abs(existing.deliveredDate.timeIntervalSince(t.deliveredDate)) <= 5.0 else {
                        return false
                    }
                    if existing.cleanBody == t.cleanBody { return true }
                    let isPhotoBoth = (existing.cleanBody.contains("사진을 보냈습니다") || existing.cleanBody.hasPrefix("[사진]"))
                        && (t.cleanBody.contains("사진을 보냈습니다") || t.cleanBody.hasPrefix("[사진]"))
                    let isFileBoth = (existing.cleanBody.contains("파일을 보냈습니다") || existing.cleanBody.hasPrefix("[파일]"))
                        && (t.cleanBody.contains("파일을 보냈습니다") || t.cleanBody.hasPrefix("[파일]"))
                    return isPhotoBoth || isFileBoth
                }
                if !duplicate {
                    items.append(t)
                }
            }
            items.sort { lhs, rhs in
                if lhs.deliveredDate != rhs.deliveredDate {
                    return lhs.deliveredDate > rhs.deliveredDate
                }
                return lhs.title < rhs.title
            }
        }
        return items
    }

    public func replayLatest() {
        let effects = engine.replayLatest(fallbackCandidates: watcherFallbackCandidates)
        if !effects.isEmpty {
            applyEffects(effects)
            onStatusIconNeedsUpdate?()
        }
    }

    public func replayNotification(id: UUID) {
        let effects = engine.replayNotification(id: id, fallbackCandidates: watcherFallbackCandidates)
        if !effects.isEmpty {
            applyEffects(effects)
            onStatusIconNeedsUpdate?()
        }
    }

    public func replayAllDisappeared(maxCount: Int = 5) {
        let effects = engine.replayAllDisappeared(maxCount: maxCount, fallbackCandidates: watcherFallbackCandidates)
        if !effects.isEmpty {
            applyEffects(effects)
            onStatusIconNeedsUpdate?()
        }
    }

    public func recentNotificationMenuItems() -> [RecentNotificationMenuItem] {
        engine.recentHistory(fallbackCandidates: watcherFallbackCandidates)
    }

    public func nextReplayableTitle() -> String? {
        engine.nextDisappearedReplayCandidate(fallbackCandidates: watcherFallbackCandidates)?.title
    }

    public func undoOrRecallLastDisappeared() {
        if settingsStore.load().displayMode == .dedicatedBoard && !engine.snapshot.dismissedHistory.isEmpty {
            restoreLastDismissed()
        } else {
            replayLatest()
        }
    }

    public func dismissVisible() {
        applyEffects(engine.dismissVisible())
    }

    public func toggleHideBoard() {
        let current = settingsStore.load()
        guard current.displayMode == .dedicatedBoard else { return }
        let nextHidden = !current.isBoardHidden
        applyEffects(engine.setBoardHidden(nextHidden))
        onStatusIconNeedsUpdate?()
        logger?.log("[app] isBoardHidden = \(nextHidden)")
    }

    public func togglePrivacyMode() {
        let updated = settingsStore.update { $0.privacyModeEnabled.toggle() }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] privacyModeEnabled = \(updated.privacyModeEnabled)")
    }

    public func toggleVIPRoom(title: String) {
        applyEffects(engine.toggleVIPChannel(title: title))
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] toggled VIP channel: \(title)")
    }

    public func toggleDimStandbyMode() {
        let updated = settingsStore.update { $0.dimStandbyMode.toggle() }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] dimStandbyMode = \(updated.dimStandbyMode)")
    }

    public func toggleSyncWithMacOSFocus() {
        let updated = settingsStore.update { settings in
            settings.syncWithMacOSFocus.toggle()
            if !settings.syncWithMacOSFocus {
                settings.focusSyncOverrideUntil = nil
            }
        }
        focusWatcher.setSyncEnabled(updated.syncWithMacOSFocus)
        if updated.syncWithMacOSFocus {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        logger?.log("[app] syncWithMacOSFocus = \(updated.syncWithMacOSFocus)")
    }

    public func toggleHideFromScreenSharing() {
        let updated = settingsStore.update { $0.hideFromScreenSharing.toggle() }
        overlayCoordinator.refreshSharingType()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] hideFromScreenSharing = \(updated.hideFromScreenSharing)")
    }

    public func toggleEnableGlobalHotKeys() {
        let updated = settingsStore.update { $0.enableGlobalHotKeys.toggle() }
        if updated.enableGlobalHotKeys {
            hotKeyManager.registerAll()
        } else {
            hotKeyManager.unregisterAll()
        }
        onStatusIconNeedsUpdate?()
        logger?.log("[app] enableGlobalHotKeys = \(updated.enableGlobalHotKeys)")
    }

    public func toggleUseDeepLinkOnCardClick() {
        let updated = settingsStore.update { $0.useDeepLinkOnCardClick.toggle() }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] useDeepLinkOnCardClick = \(updated.useDeepLinkOnCardClick)")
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
        if updated.enableOnDeviceSummary && updated.displayMode == .dedicatedBoard {
            summarizer?.prewarm()
        }
        applyEffects(engine.refreshSummariesForSettingsChange())
        onStatusIconNeedsUpdate?()
        logger?.log("[app] enableOnDeviceSummary = \(updated.enableOnDeviceSummary)")
    }

    public func loginItemMenuState() -> LoginItemMenuState? {
        guard let mgr = loginItemManager else { return nil }
        return LoginItemPolicy.menuState(
            status: mgr.status,
            location: mgr.locationState,
            hasLegacyLaunchAgent: mgr.legacyLaunchAgentPath != nil
        )
    }

    @discardableResult
    public func toggleLaunchAtLogin() -> LoginItemToggleResult {
        guard let mgr = loginItemManager else {
            return .failed("로그인 항목 관리자를 사용할 수 없습니다.")
        }
        switch mgr.status {
        case .enabled:
            do {
                try mgr.unregister()
                let next = mgr.status
                logger?.log("[app] launchAtLogin unregistered -> \(next.rawValue)")
                return .updated(next)
            } catch {
                logger?.log("[app] launchAtLogin unregister failed: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
        case .requiresApproval:
            mgr.openSystemSettingsLoginItems()
            logger?.log("[app] launchAtLogin requires approval; opened System Settings")
            return .requiresApproval
        case .notRegistered, .notFound:
            let location = mgr.locationState
            guard location.isEligible else {
                logger?.log("[app] launchAtLogin blocked by bundle location: \(location)")
                return .blockedByLocation(location)
            }
            if let legacyPath = mgr.legacyLaunchAgentPath {
                logger?.log("[app] launchAtLogin skipped; legacy LaunchAgent active at \(legacyPath)")
                return .legacyLaunchAgentActive(plistPath: legacyPath)
            }
            do {
                try mgr.register()
                let next = mgr.status
                logger?.log("[app] launchAtLogin registered -> \(next.rawValue)")
                if next == .requiresApproval {
                    mgr.openSystemSettingsLoginItems()
                    return .requiresApproval
                }
                return .updated(next)
            } catch {
                logger?.log("[app] launchAtLogin register failed: \(error.localizedDescription)")
                return .failed(error.localizedDescription)
            }
        }
    }

    public func restoreLastDismissed() {
        guard !engine.snapshot.dismissedHistory.isEmpty else { return }
        unhideBoardIfNeeded()
        let (title, effects) = engine.restoreLastDismissed()
        applyEffects(effects)
        if let title {
            onStatusIconNeedsUpdate?()
            logger?.log("[app] restored last dismissed card '\(title)'")
        }
    }

    public func restoreDismissed(cardId: UUID) {
        unhideBoardIfNeeded()
        let (title, effects) = engine.restoreDismissed(cardId: cardId)
        applyEffects(effects)
        if let title {
            onStatusIconNeedsUpdate?()
            logger?.log("[app] restored dismissed card '\(title)'")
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
            logger?.log("[app] opened paused catch-up arrivals (\(count))")
        }
    }

    public func activateCardFromMenu(cardId: UUID, optionPressed: Bool) {
        applyEffects(engine.activateCard(cardId: cardId, optionPressed: optionPressed))
        onStatusIconNeedsUpdate?()
    }

    public func activateRecentNotification(id: UUID, optionPressed: Bool = false) {
        applyEffects(engine.activateNotification(notificationId: id, fallbackCandidates: watcherFallbackCandidates, optionPressed: optionPressed))
        onStatusIconNeedsUpdate?()
    }

    public func selectQuietHours(_ opt: QuietHoursOption) {
        settingsStore.update { settings in
            settings.quietHoursOption = opt
            settings.quietHoursOverrideUntil = nil
        }
        handlePauseStateTransition()
        logger?.log("[app] quietHours = \(opt.rawValue)")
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
        logger?.log("[app] customQuietHours = \(clampedStart)-\(clampedEnd) weekdaysOnly=\(weekdaysOnly)")
    }

    public func togglePause() {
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
        logger?.log("[app] isPaused = \(updated.isEffectivelyPaused(at: now, calendar: cal))")
    }

    public func resumePause() {
        let now = clock.now()
        let cal = calendar.calendar
        settingsStore.update { settings in
            settings.resumeFromPause(at: now, calendar: cal)
        }
        handlePauseStateTransition()
        logger?.log("[app] resumed from pause")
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
        logger?.log("[app] manual pause toggled (isPaused=\(updated.isPaused))")
    }

    public func snooze(minutes: Int) {
        guard minutes > 0 else { return }
        let now = clock.now()
        settingsStore.update { settings in
            settings.isPaused = false
            settings.pausedUntil = now.addingTimeInterval(TimeInterval(minutes * 60))
        }
        handlePauseStateTransition()
        logger?.log("[app] snoozed for \(minutes) minute(s)")
    }

    public func pause(minutes: Int) {
        if minutes < 0 {
            settingsStore.update { settings in
                settings.isPaused = true
                settings.pausedUntil = nil
            }
            handlePauseStateTransition()
            logger?.log("[app] manual pause enabled via header pause menu")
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
            logger?.log("[app] paused for today until \(midnight)")
            return
        }
        snooze(minutes: minutes)
    }

    public func togglePlaySoundOnHighPriority() {
        let updated = settingsStore.update { $0.playSoundOnHighPriority.toggle() }
        logger?.log("[app] playSoundOnHighPriority = \(updated.playSoundOnHighPriority)")
    }

    public func selectAutoExpire(_ opt: AutoExpireOption) {
        settingsStore.update { $0.autoExpireOption = opt }
        applyEffects(engine.pruneExpiredNotifications())
        onMaintenanceScheduleNeedsUpdate?()
        logger?.log("[app] autoExpireMinutes = \(opt.rawValue)")
    }

    public func toggleKeepHighPriorityOnAutoExpire() {
        let updated = settingsStore.update { $0.keepHighPriorityOnAutoExpire.toggle() }
        applyEffects(engine.pruneExpiredNotifications())
        onMaintenanceScheduleNeedsUpdate?()
        logger?.log("[app] keepHighPriorityOnAutoExpire = \(updated.keepHighPriorityOnAutoExpire)")
    }

    public func selectFontScalePercent(_ percent: Int) {
        let normalized = FontScale.normalized(percent)
        guard settingsStore.load().fontScalePercent != normalized else { return }
        settingsStore.update { $0.fontScalePercent = normalized }
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] fontScalePercent = \(normalized)")
    }

    public func selectBackdropOpacity(_ opt: BackdropOpacityOption) {
        settingsStore.update { $0.backdropOpacity = opt }
        overlayCoordinator.refreshAppearance()
        logger?.log("[app] backdropOpacity = \(opt.rawValue)")
    }

    public func selectFilterMode(_ mode: FilterMode) {
        settingsStore.update { $0.filterMode = mode }
        applyEffects(engine.applyFilterChanges())
        logger?.log("[app] filterMode = \(mode.rawValue)")
    }

    public func resetFilterToAll() {
        settingsStore.update { $0.filterMode = .priorityAll }
        applyEffects(engine.applyFilterChanges())
        logger?.log("[app] filterMode = priorityAll (via board pill)")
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
        applyEffects(engine.reclassifyAll())
        overlayCoordinator.refreshAppearance()
        logger?.log("[app] includeChannelMention = \(updated.includeChannelMention)")
    }

    public func updateMentionKeywords(_ keywords: [String]) {
        settingsStore.update { $0.mentionKeywords = keywords }
        applyEffects(engine.reclassifyAll())
        overlayCoordinator.refreshAppearance()
        logger?.log("[app] updated mentionKeywords count=\(keywords.count)")
    }

    public func updateMutedKeywords(_ keywords: [String]) {
        settingsStore.update { $0.mutedKeywords = keywords }
        applyEffects(engine.applyFilterChanges())
        onStatusIconNeedsUpdate?()
        logger?.log("[app] updated mutedKeywords count=\(keywords.count)")
    }

    public func selectAlertSound(_ soundName: String) {
        let trimmed = soundName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "Glass" : trimmed
        settingsStore.update { $0.alertSoundName = resolved }
        workspace.playHighPrioritySound(named: resolved)
        logger?.log("[app] alertSoundName = \(resolved)")
    }

    public func muteRoom(title: String) {
        applyEffects(engine.hideChannel(title: title))
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
    }

    public func muteRoomTemporarily(title: String, duration: TimeInterval) {
        applyEffects(engine.muteChannelTemporarily(title: title, duration: duration))
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
    }

    public func unmuteTemporaryRoom(title: String) {
        applyEffects(engine.unmuteTemporaryChannel(title: title))
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
    }

    public func unmuteAllRooms() {
        applyEffects(engine.unmuteAllChannels())
        overlayCoordinator.refreshAppearance()
        onStatusIconNeedsUpdate?()
    }

    public func unmuteRoom(title: String) {
        settingsStore.update { _ = $0.hiddenChannelTitles.remove(title) }
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] unmuted room '\(title)'")
    }

    public func undoMuteRoom(title: String) {
        applyEffects(engine.undoMuteChannel(title: title))
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] undid mute for room '\(title)'")
    }

    public func undoTemporaryMuteRoom(title: String) {
        applyEffects(engine.undoTemporaryMuteChannel(title: title))
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] undid temporary mute for room '\(title)'")
    }

    public func selectDisplayMode(_ mode: DisplayMode) {
        applyEffects(engine.setDisplayMode(mode))
        onStatusIconNeedsUpdate?()
        logger?.log("[app] displayStyle = \(mode.rawValue)")
    }

    public func switchDisplayMode() {
        applyEffects(engine.switchDisplayMode())
        onStatusIconNeedsUpdate?()
        logger?.log("[app] switched displayStyle = \(settingsStore.load().displayMode.rawValue)")
    }

    public func selectDuration(_ sec: Double) {
        settingsStore.update { $0.toastDuration = sec }
        overlayCoordinator.refreshAppearance()
        logger?.log("[app] toastDuration = \(sec)s")
    }

    public func selectPosition(_ pos: BannerPosition) {
        settingsStore.update { $0.bannerPosition = pos }
        overlayCoordinator.refreshAppearance()
        logger?.log("[app] toastPosition = \(pos.rawValue)")
    }

    public func selectBoardPlacement(_ placement: BoardPlacement) {
        settingsStore.update { $0.boardPlacement = placement }
        unhideBoardIfNeeded()
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] boardPlacement = \(placement.rawValue)")
    }

    public func toggleBoardWindowAlwaysOnTop() {
        let updated = settingsStore.update { $0.boardWindowAlwaysOnTop.toggle() }
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] boardWindowAlwaysOnTop = \(updated.boardWindowAlwaysOnTop)")
    }

    /// Window-mode recovery: recenters the board at the default size on the target display and saves it.
    public func resetBoardWindowFrame() {
        if settingsStore.load().boardPlacement == .window {
            unhideBoardIfNeeded()
        }
        overlayCoordinator.resetBoardWindowFrame()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] board window frame reset")
    }

    /// Accessible window-mode resize step («창 크게» / «창 작게»); the new frame is saved.
    public func stepResizeBoardWindow(grow: Bool) {
        overlayCoordinator.stepResizeBoardWindow(grow: grow)
        logger?.log("[app] board window step resize (\(grow ? "grow" : "shrink"))")
    }

    /// Saves the window-mode frame; when the user dragged the board onto another monitor, that monitor
    /// becomes the target display so banners and display menus follow the window.
    public func commitBoardWindowFrame(_ frame: DisplayRect, movedToDisplay: DisplayDescriptor?) {
        settingsStore.update { settings in
            settings.boardWindowFrame = frame
            if let movedToDisplay {
                settings.targetDisplayName = movedToDisplay.name
                settings.targetDisplayId = movedToDisplay.displayId
                settings.cliDisplayOverride = nil
            }
        }
        guard let movedToDisplay else { return }
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] board window moved; targetDisplayName = \(movedToDisplay.name) (id=\(movedToDisplay.displayId))")
    }

    public func applyDisplaySelection(_ name: String, displayId: UInt32? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settingsStore.update { settings in
            settings.targetDisplayName = trimmed
            settings.targetDisplayId = displayId
            settings.cliDisplayOverride = nil
        }
        overlayCoordinator.relayoutIfNeeded()
        onStatusIconNeedsUpdate?()
        logger?.log("[app] targetDisplayName = \(trimmed) (id=\(displayId.map(String.init) ?? "none"))")
    }

    // MARK: - Hybrid Updater (Default A: Notification + Link / Optional B: In-App Replace)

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
            setUpdateStatus(status)
            completion?(status)
            return
        }
        switch updateStatus {
        case .checking, .installing:
            if userInitiated {
                completion?(updateStatus)
            }
            return
        case .idle, .upToDate, .updateAvailable, .failed:
            break
        }

        let currentVer = updater.currentVersion
        setUpdateStatus(.checking)
        updater.checkLatestRelease { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let nextStatus: AppUpdateStatus
                    switch result {
                    case .success(let release?):
                        nextStatus = .updateAvailable(release)
                        self.logger?.log("[updater] new release available: v\(release.version)")
                    case .success(nil):
                        nextStatus = .upToDate(checkedVersion: currentVer)
                        if userInitiated {
                            self.logger?.log("[updater] already up to date (v\(currentVer))")
                        }
                    case .failure(let error):
                        nextStatus = .failed(error.userMessage)
                        if userInitiated {
                            self.logger?.log("[updater] check error: \(error.userMessage)")
                        }
                    }
                    self.setUpdateStatus(nextStatus)
                    completion?(nextStatus)
                }
            }
        }
    }

    @discardableResult
    public func openReleasePage(for release: AppReleaseInfo) -> Bool {
        logger?.log("[updater] opening release page (Mode A) for v\(release.version)")
        return workspace.openURL(release.releasePageURL)
    }

    public func installUpdateInApp(
        _ release: AppReleaseInfo,
        completion: @escaping @MainActor (Result<AppUpdateInstallResult, AppUpdateError>) -> Void
    ) {
        guard let updater else {
            let err = AppUpdateError.installFailed("업데이트 설치기를 사용할 수 없습니다.")
            completion(.failure(err))
            return
        }
        setUpdateStatus(.installing(version: release.version))
        logger?.log("[updater] starting verified in-app install (Mode B) for v\(release.version)")
        updater.installUpdate(release: release) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch result {
                    case .success(let installed):
                        self.setUpdateStatus(.upToDate(checkedVersion: installed.installedVersion))
                    case .failure:
                        // Restore .updateAvailable so user can still use Mode A (release page)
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
            recId: 0,
            title: title,
            subtitle: subtitle,
            body: body,
            deliveredDate: clock.now(),
            isTest: true,
            channelId: channelId,
            attachment: attachment,
            rule: settings.mentionRule
        )
        logger?.log("[cli] received test notification title='\(title)' channelId=\(channelId ?? "nil") prio=\(testItem.priority.logLabel)")
        applyEffects(engine.show(testItem, bypassFilter: true))
    }

    public func handleClearCommand() {
        logger?.log("[cli] received clear command; dismissing all cards")
        applyEffects(engine.dismissAll())
    }

    public func handleSimulateRead(all: Bool, channelId: String?) {
        if all {
            logger?.log("[cli] simulate-read-all received")
            doorayLogWatcher.recordSimulatedRead(channelId: nil)
            threadReplyWatcher?.recordAllRead()
            applyEffects(engine.markAllRead(includeTest: true))
        } else if let channelId, !channelId.isEmpty {
            logger?.log("[cli] simulate-read-channel received channelId=\(channelId)")
            doorayLogWatcher.recordSimulatedRead(channelId: channelId)
            threadReplyWatcher?.recordChannelRead(channelId: channelId)
            applyEffects(engine.markChannelRead(channelId: channelId, knownTitles: []))
        }
    }

    public func handleRemoteCommand(_ command: String) {
        switch command {
        case "pause":
            pause(minutes: -1)
        case "resume":
            resumePause()
        case "hide":
            if settingsStore.load().displayMode == .dedicatedBoard {
                applyEffects(engine.setBoardHidden(true))
                onStatusIconNeedsUpdate?()
                logger?.log("[remote] board hidden")
            }
        case "show":
            if settingsStore.load().displayMode == .dedicatedBoard {
                applyEffects(engine.setBoardHidden(false))
                onStatusIconNeedsUpdate?()
                logger?.log("[remote] board shown")
            }
        case "privacy:on":
            settingsStore.update { $0.privacyModeEnabled = true }
            overlayCoordinator.refreshAppearance()
            onStatusIconNeedsUpdate?()
            logger?.log("[remote] privacyModeEnabled = true")
        case "privacy:off":
            settingsStore.update { $0.privacyModeEnabled = false }
            overlayCoordinator.refreshAppearance()
            onStatusIconNeedsUpdate?()
            logger?.log("[remote] privacyModeEnabled = false")
        case "privacy:toggle":
            togglePrivacyMode()
        default:
            logger?.log("[remote] unknown command ignored: \(command)")
        }
    }
}
