import AppKit
import DoorayBoardCore
import Foundation

/// Host-only actions provided by `AppDelegate` (or test hosts) for platform dialogs and process lifecycle.
@MainActor
public struct ControlSurfaceHostActions {
    public var onPromptCustomDisplay: (() -> Void)?
    public var onOpenSettingsWindow: (() -> Void)?
    public var onPresentUpdate: (() -> Void)?
    public var onToggleLaunchAtLogin: (() -> Void)?
    public var onCheckForUpdates: (() -> Void)?
    public var onRestartUpdatedApp: ((AppUpdateInstallResult) -> Void)?
    public var onOpenFullDiskAccess: (() -> Void)?
    public var onOpenLogFile: (() -> Void)?
    public var onQuit: (() -> Void)?

    public init(
        onPromptCustomDisplay: (() -> Void)? = nil,
        onOpenSettingsWindow: (() -> Void)? = nil,
        onPresentUpdate: (() -> Void)? = nil,
        onToggleLaunchAtLogin: (() -> Void)? = nil,
        onCheckForUpdates: (() -> Void)? = nil,
        onRestartUpdatedApp: ((AppUpdateInstallResult) -> Void)? = nil,
        onOpenFullDiskAccess: (() -> Void)? = nil,
        onOpenLogFile: (() -> Void)? = nil,
        onQuit: (() -> Void)? = nil
    ) {
        self.onPromptCustomDisplay = onPromptCustomDisplay
        self.onOpenSettingsWindow = onOpenSettingsWindow
        self.onPresentUpdate = onPresentUpdate
        self.onToggleLaunchAtLogin = onToggleLaunchAtLogin
        self.onCheckForUpdates = onCheckForUpdates
        self.onRestartUpdatedApp = onRestartUpdatedApp
        self.onOpenFullDiskAccess = onOpenFullDiskAccess
        self.onOpenLogFile = onOpenLogFile
        self.onQuit = onQuit
    }
}

extension AppSessionCoordinator {
    /// Builds the single authoritative `QuickControlState` consumed by both `QuickControlPanel` and `SettingsWindowController`.
    public func buildQuickControlState(
        displays: [DisplayDescriptor] = ScreenBridge.descriptors(),
        appVersion: String = AppConstants.appVersion
    ) -> QuickControlState {
        let settings = settingsStore.load()
        let now = clock.now()
        let cal = calendar.calendar
        let snapshot = engine.snapshot
        let targetName = settings.cliDisplayOverride ?? settings.targetDisplayName
        let resolvedDisplay = ScreenMatcher.resolveTargetDisplay(for: settings, in: displays)
        let summarizerAvailability = summarizer?.availability ?? .unsupportedOS

        let recent = recentHistoryForControls()
        let recentRooms = engine.recentTitleRuleState(settings: settings)
        let highPriority = engine.highPriorityNavigation
        var state = QuickControlState(
            settings: settings,
            watcherStatus: snapshot.watcherStatus,
            displays: displays,
            resolvedDisplay: resolvedDisplay,
            targetDisplayName: targetName ?? ScreenMatcher.defaultDisplayName(from: displays),
            highPriorityItems: highPriority.items,
            totalHighPriorityRoomCount: highPriority.totalCount,
            recentItems: recent.items,
            dismissedHistory: snapshot.dismissedHistory,
            snoozedCards: snapshot.snoozedCards.sorted { $0.wakeAt < $1.wakeAt },
            recentTitles: recentRooms.titles,
            visibleCount: engine.visibleStatusCount,
            pausedArrivalCount: snapshot.pausedArrivalCount,
            pausedCatchUpSummary: snapshot.pausedCatchUpSummary,
            hasPinnedCards: snapshot.cards.contains(where: { $0.isPinned }),
            hasUnpinnedCards: snapshot.cards.contains(where: { !$0.isPinned }),
            isSummarizerAvailable: summarizerAvailability.isAvailable,
            summarizerAvailability: summarizerAvailability,
            updateStatus: updateStatus,
            loginItemState: loginItemMenuState(),
            appVersion: appVersion,
            now: now,
            calendar: cal
        )
        state.restartableInstalledUpdate = restartableInstalledUpdate
        state.bannerReplayAllCount = recent.bannerReplayAllCount
        state.recentTitleRuleSources = recentRooms.sources
        state.settingsThreadParents = engine.settingsThreadParents
        if !settings.masksNotificationContent && (!settings.hiddenChannelIds.isEmpty || !settings.mutedUntilByChannelId.isEmpty) {
            state.mutedConversationTitles = engine.mutedConversationTitles
        }
        return state
    }

    /// Builds canonical `QuickControlCallbacks` directly wired to this coordinator so production and E2E tests execute the same graph.
    public func buildQuickControlCallbacks(
        hostActions: ControlSurfaceHostActions = ControlSurfaceHostActions(),
        performAction: @escaping (() -> Void) -> Void = { action in action() }
    ) -> QuickControlCallbacks {
        var callbacks = QuickControlCallbacks()
        callbacks.onTogglePause = { [weak self] in
            performAction { self?.togglePause() }
        }
        callbacks.onResumePause = { [weak self] in
            performAction { self?.resumePause() }
        }
        callbacks.onSnoozeMinutes = { [weak self] minutes in
            performAction { self?.snooze(minutes: minutes) }
        }
        callbacks.onToggleHideBoard = { [weak self] in
            performAction { self?.toggleHideBoard() }
        }
        callbacks.onTogglePrivacyMode = { [weak self] in
            performAction { self?.togglePrivacyMode() }
        }
        callbacks.onSelectFilterMode = { [weak self] mode in
            performAction { self?.selectFilterMode(mode) }
        }
        callbacks.onToggleOnDeviceSummary = { [weak self] in
            performAction { self?.toggleEnableOnDeviceSummary() }
        }
        callbacks.openingForShortcut = { [weak self] shortcut in
            self?.quickControlOpening(for: shortcut)
        }
        callbacks.onOpenShortcut = { [weak self] shortcut, opening, optionPressed in
            var accepted = false
            performAction {
                accepted = self?.openQuickControlShortcut(shortcut, matching: opening, optionPressed: optionPressed) ?? false
            }
            return accepted
        }
        callbacks.onReplayLatest = { [weak self] in
            performAction { self?.replayLatest() }
        }
        callbacks.onReplayNotification = { [weak self] id in
            performAction { self?.replayNotification(id: id) }
        }
        callbacks.onReplayAllDisappeared = { [weak self] in
            performAction { self?.replayAllDisappeared() }
        }
        callbacks.onDismissVisible = { [weak self] includePinned in
            performAction { self?.dismissVisible(includePinned: includePinned) }
        }
        callbacks.onUndoDismissed = { [weak self] id in
            var accepted = false
            performAction {
                guard let self, self.settingsStore.load().displayMode == .dedicatedBoard,
                      self.engine.snapshot.dismissedHistory.first?.id == id else { return }
                self.restoreDismissed(cardId: id)
                accepted = true
            }
            return accepted
        }
        callbacks.onWakeSnoozedCard = { [weak self] id in
            performAction { self?.wakeSnoozed(cardId: id) }
        }
        callbacks.onWakeAllSnoozed = { [weak self] in
            performAction { self?.wakeAllSnoozed() }
        }
        callbacks.onShowPausedArrivals = { [weak self] in
            performAction { self?.showPausedArrivals() }
        }
        callbacks.onSelectDisplayMode = { [weak self] mode in
            performAction { self?.selectDisplayMode(mode) }
        }
        callbacks.onSelectBoardPlacement = { [weak self] placement in
            performAction { self?.selectBoardPlacement(placement) }
        }
        callbacks.onToggleBoardWindowAlwaysOnTop = { [weak self] in
            performAction { self?.toggleBoardWindowAlwaysOnTop() }
        }
        callbacks.onResetBoardWindowFrame = { [weak self] in
            performAction { self?.resetBoardWindowFrame() }
        }
        callbacks.onSelectFontScalePercent = { [weak self] percent in
            performAction { self?.selectFontScalePercent(percent) }
        }
        callbacks.onSelectDuration = { [weak self] seconds in
            performAction { self?.selectDuration(seconds) }
        }
        callbacks.onSelectBannerPosition = { [weak self] position in
            performAction { self?.selectPosition(position) }
        }
        callbacks.onSelectDisplay = { [weak self] name, displayId, displayUUID in
            performAction { self?.applyDisplaySelection(name, displayId: displayId, displayUUID: displayUUID) }
        }
        callbacks.onPromptCustomDisplay = { [weak self] in
            performAction {
                if let custom = hostActions.onPromptCustomDisplay {
                    custom()
                } else {
                    self?.onPromptCustomDisplay?()
                }
            }
        }
        callbacks.onOpenFullDiskAccess = { [weak self] in
            if let custom = hostActions.onOpenFullDiskAccess {
                custom()
            } else {
                self?.openFullDiskAccessSettings()
            }
        }
        callbacks.onOpenSettingsWindow = hostActions.onOpenSettingsWindow ?? {}
        callbacks.onPresentUpdate = hostActions.onPresentUpdate ?? {}
        callbacks.onQuit = hostActions.onQuit ?? {}
        return callbacks
    }

    /// Builds canonical `SettingsWindowCallbacks` directly wired to this coordinator.
    public func buildSettingsWindowCallbacks(
        hostActions: ControlSurfaceHostActions = ControlSurfaceHostActions(),
        performAction: @escaping (@escaping () -> Void) -> Void = { action in action() }
    ) -> SettingsWindowCallbacks {
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectFilterMode = { [weak self] mode in
            performAction { self?.selectFilterMode(mode) }
        }
        callbacks.onToggleChannelMention = { [weak self] in
            performAction { self?.toggleChannelMention() }
        }
        callbacks.onUpdateMentionKeywords = { [weak self] keywords in
            performAction { self?.updateMentionKeywords(keywords) }
        }
        callbacks.onUpdateMutedKeywords = { [weak self] keywords in
            performAction { self?.updateMutedKeywords(keywords) }
        }
        callbacks.onTogglePlaySound = { [weak self] in
            performAction { self?.togglePlaySoundOnHighPriority() }
        }
        callbacks.onSelectAlertSound = { [weak self] soundName in
            performAction { self?.selectAlertSound(soundName) }
        }
        callbacks.onToggleOnDeviceSummary = { [weak self] in
            performAction { self?.toggleEnableOnDeviceSummary() }
        }
        callbacks.onSelectAutoExpire = { [weak self] option in
            performAction { self?.selectAutoExpire(option) }
        }
        callbacks.onToggleKeepP1AutoExpire = { [weak self] in
            performAction { self?.toggleKeepHighPriorityOnAutoExpire() }
        }
        callbacks.onSelectQuietHours = { [weak self] option in
            performAction { self?.selectQuietHours(option) }
        }
        callbacks.onUpdateCustomQuietHours = { [weak self] start, end, weekdaysOnly in
            performAction { self?.updateCustomQuietHours(startMinute: start, endMinute: end, weekdaysOnly: weekdaysOnly) }
        }
        callbacks.onToggleFocusSync = { [weak self] in
            performAction { self?.toggleSyncWithMacOSFocus() }
        }
        callbacks.onSelectDisplayMode = { [weak self] mode in
            performAction { self?.selectDisplayMode(mode) }
        }
        callbacks.onSelectDisplay = { [weak self] name, displayId, displayUUID in
            performAction { self?.applyDisplaySelection(name, displayId: displayId, displayUUID: displayUUID) }
        }
        callbacks.onPromptCustomDisplay = { [weak self] in
            performAction {
                if let custom = hostActions.onPromptCustomDisplay {
                    custom()
                } else {
                    self?.onPromptCustomDisplay?()
                }
            }
        }
        callbacks.onSelectBoardPlacement = { [weak self] placement in
            performAction { self?.selectBoardPlacement(placement) }
        }
        callbacks.onToggleBoardWindowAlwaysOnTop = { [weak self] in
            performAction { self?.toggleBoardWindowAlwaysOnTop() }
        }
        callbacks.onResetBoardWindowFrame = { [weak self] in
            performAction { self?.resetBoardWindowFrame() }
        }
        callbacks.onSelectFontScalePercent = { [weak self] percent in
            performAction { self?.selectFontScalePercent(percent) }
        }
        callbacks.onSelectBackdropOpacity = { [weak self] option in
            performAction { self?.selectBackdropOpacity(option) }
        }
        callbacks.onToggleDimStandby = { [weak self] in
            performAction { self?.toggleDimStandbyMode() }
        }
        callbacks.onSelectDuration = { [weak self] seconds in
            performAction { self?.selectDuration(seconds) }
        }
        callbacks.onSelectBannerPosition = { [weak self] position in
            performAction { self?.selectPosition(position) }
        }
        callbacks.onToggleHideFromScreenSharing = { [weak self] in
            performAction { self?.toggleHideFromScreenSharing() }
        }
        callbacks.onTogglePrivacyMode = { [weak self] in
            performAction { self?.togglePrivacyMode() }
        }
        callbacks.onMuteRoom = { [weak self] title in
            performAction { self?.muteRoom(title: title) }
        }
        callbacks.onUnmuteRoom = { [weak self] title in
            performAction { self?.unmuteRoom(title: title) }
        }
        callbacks.onUnmuteTemporaryRoom = { [weak self] title in
            performAction { self?.unmuteTemporaryRoom(title: title) }
        }
        callbacks.onUnmuteConversation = { [weak self] id, temporarily in
            performAction { self?.unmuteConversation(id, temporarily: temporarily) }
        }
        callbacks.onUnmuteAllRooms = { [weak self] in
            performAction { self?.unmuteAllRooms() }
        }
        callbacks.onAddVIPRoom = { [weak self] title in
            performAction { self?.addVIPRoom(title: title) }
        }
        callbacks.onSetRecentTitleRule = { [weak self] source, vip in
            performAction {
                guard let self else { return }
                self.withObservedFocus {
                    guard let effects = self.engine.applyRecentTitleRule(source, vip: vip) else { return }
                    if vip {
                        self.finishAddingVIPRoom(effects)
                    } else {
                        self.finishApplyingRoomMute(effects)
                    }
                }
            }
        }
        callbacks.onToggleVIPRoom = { [weak self] title in
            performAction { self?.removeVIPRule(title: title) }
        }
        callbacks.onToggleGlobalHotKeys = { [weak self] in
            performAction { self?.toggleEnableGlobalHotKeys() }
        }
        callbacks.onToggleDeepLinkOnCardClick = { [weak self] in
            performAction { self?.toggleUseDeepLinkOnCardClick() }
        }
        callbacks.onToggleLaunchAtLogin = { [weak self] in
            performAction {
                if let custom = hostActions.onToggleLaunchAtLogin {
                    custom()
                } else {
                    _ = self?.toggleLaunchAtLogin()
                }
            }
        }
        callbacks.onCheckForUpdates = { [weak self] in
            performAction {
                if let custom = hostActions.onCheckForUpdates {
                    custom()
                } else {
                    self?.checkForUpdates(userInitiated: true)
                }
            }
        }
        callbacks.onRestartUpdatedApp = { [weak self] in
            if let installed = self?.restartableInstalledUpdate {
                hostActions.onRestartUpdatedApp?(installed)
            }
        }
        callbacks.onSendTestToast = { [weak self] in
            performAction { self?.sendTestToast() }
        }
        callbacks.onOpenFullDiskAccess = { [weak self] in
            if let custom = hostActions.onOpenFullDiskAccess {
                custom()
            } else {
                self?.openFullDiskAccessSettings()
            }
        }
        callbacks.onOpenLogFile = hostActions.onOpenLogFile ?? {}
        return callbacks
    }
}
