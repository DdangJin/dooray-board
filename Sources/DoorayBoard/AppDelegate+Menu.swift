import AppKit
import DoorayBoardCore
import DoorayBoardUI
import Foundation

// MARK: - Status Bar Icon, Quick Control Panel & Right-Click Menu

extension AppDelegate {
    func updateStatusIcon() {
        guard let button = statusItem?.button else {
            refreshControlSurfacesIfVisible()
            return
        }
        let availableUpdateVersion: String?
        if case .updateAvailable(let release) = sessionCoordinator.updateStatus {
            availableUpdateVersion = release.version
        } else {
            availableUpdateVersion = nil
        }
        let snapshot = engine.snapshot
        let topUnreadTitles: [String]
        let highestPrio: PriorityTier?
        if snapshot.displayMode == .dedicatedBoard {
            topUnreadTitles = snapshot.cards.prefix(2).map(\.title)
            highestPrio = snapshot.cards.map(\.highestPriority).min()
        } else {
            let items = engine.activeHighPriorityItems
            topUnreadTitles = items.prefix(2).map(\.title)
            highestPrio = items.map(\.priority).min()
        }
        let viewState = StatusIconPresenter.build(
            settings: settingsStore.load(),
            watcherStatus: snapshot.watcherStatus,
            visibleCount: engine.visibleCount,
            visibleHighPriorityCount: engine.visibleHighPriorityCount,
            pausedArrivalCount: snapshot.pausedArrivalCount,
            now: clock.now(),
            calendar: calendar.calendar,
            availableUpdateVersion: availableUpdateVersion,
            highestPriority: highestPrio,
            topUnreadTitles: topUnreadTitles,
            differentiateWithoutColor: workspace.accessibilityMotionInput().differentiateWithoutColor
        )

        if viewState != lastStatusIconViewState {
            lastStatusIconViewState = viewState
            if let baseImage = NSImage(systemSymbolName: viewState.symbolName, accessibilityDescription: viewState.tooltip) {
                switch viewState.badgeTint {
                case .mention:
                    let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemOrange, .labelColor])
                    let img = baseImage.withSymbolConfiguration(cfg) ?? baseImage
                    img.isTemplate = false
                    button.image = img
                case .dm:
                    let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemBlue, .labelColor])
                    let img = baseImage.withSymbolConfiguration(cfg) ?? baseImage
                    img.isTemplate = false
                    button.image = img
                case .warning:
                    let cfg = NSImage.SymbolConfiguration(paletteColors: [.systemYellow, .labelColor])
                    let img = baseImage.withSymbolConfiguration(cfg) ?? baseImage
                    img.isTemplate = false
                    button.image = img
                case .neutral:
                    baseImage.isTemplate = true
                    button.image = baseImage
                }
                button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
                button.title = viewState.countTitle
                button.imagePosition = viewState.countTitle.isEmpty ? .imageOnly : .imageLeading
            } else {
                button.title = viewState.countTitle.isEmpty ? "D" : "D\(viewState.countTitle)"
            }
            button.toolTip = viewState.tooltip
        }
        if !isInsideControlAction {
            refreshControlSurfacesIfVisible()
        }
    }

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        let currentEvent = NSApp.currentEvent
        let isRightClick = currentEvent?.type == .rightMouseUp
            || currentEvent?.modifierFlags.contains(.control) == true

        if isRightClick {
            quickControlPanel?.dismiss()
            let menu = NSMenu()
            populateRightClickMenu(menu)
            statusItem?.menu = menu
            sender.performClick(nil)
            statusItem?.menu = nil
            return
        }

        let rectInWindow = sender.convert(sender.bounds, to: nil)
        let anchorScreenRect = sender.window?.convertToScreen(rectInWindow)
            ?? NSRect(x: 0, y: 0, width: 32, height: 24)
        toggleQuickControlPanel(anchorScreenRect: anchorScreenRect, anchorView: nil)
    }

    public func menuWillOpen(_ menu: NSMenu) {
        populateRightClickMenu(menu)
    }

    func openBoardSettingsMenu(from anchorView: NSView) {
        let rectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreenRect = anchorView.window?.convertToScreen(rectInWindow)
            ?? NSRect(x: 0, y: 0, width: 80, height: 28)
        toggleQuickControlPanel(anchorScreenRect: anchorScreenRect, anchorView: anchorView)
    }

    private func toggleQuickControlPanel(anchorScreenRect: NSRect, anchorView: NSView?) {
        if let existing = quickControlPanel, existing.isVisible {
            existing.dismiss()
            (anchorView as? PillActionButton)?.syncHoverFromCursor()
            overlayCoordinator.syncBoardHeaderHover()
            return
        }
        let state = buildQuickControlState()
        if quickControlPanel == nil {
            quickControlPanel = QuickControlPanel(
                callbacks: buildQuickControlCallbacks(),
                onDismiss: { [weak self] in
                    self?.overlayCoordinator.syncBoardHeaderHover()
                }
            )
        }
        quickControlPanel?.show(anchoredTo: anchorScreenRect, state: state)
        (anchorView as? PillActionButton)?.syncHoverFromCursor()
        overlayCoordinator.syncBoardHeaderHover()
    }

    func refreshControlSurfacesIfVisible() {
        let refreshQuick = quickControlPanel?.isVisible == true
        let refreshSettings = settingsWindowController?.window?.isVisible == true
        guard refreshQuick || refreshSettings else { return }
        let state = buildQuickControlState()
        if refreshQuick {
            quickControlPanel?.update(state: state)
        }
        if refreshSettings {
            settingsWindowController?.refresh(state: state)
        }
    }

    // MARK: - Compact Right-Click Context Menu

    private func populateRightClickMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = settingsStore.load()
        let now = clock.now()
        let cal = calendar.calendar
        let recentItems = sessionCoordinator.recentNotificationMenuItems()
        let disappearedCount = recentItems.filter { !$0.isCurrentlyVisible }.count

        menu.addItem(.sectionHeader(title: "DoorayBoard 빠른 작업"))

        let isPaused = settings.isEffectivelyPaused(at: now, calendar: cal)
        let pauseItem = makeSymbolMenuItem(
            title: isPaused ? "일시정지 해제" : "알림 일시정지",
            symbolName: isPaused ? "play.circle" : "pause.circle",
            action: #selector(togglePause),
            badge: isPaused ? NSMenuItemBadge(string: "중지됨") : nil
        )
        menu.addItem(pauseItem)

        let hideTitle = settings.isBoardHidden ? "보드 다시 보이기" : "보드 일시 숨김"
        let hideItem = makeSymbolMenuItem(
            title: hideTitle,
            symbolName: settings.isBoardHidden ? "eye" : "eye.slash",
            action: #selector(toggleHideBoard)
        )
        hideItem.isEnabled = (settings.displayMode == .dedicatedBoard)
        menu.addItem(hideItem)

        let replayBadge = disappearedCount > 0 ? NSMenuItemBadge(count: disappearedCount) : nil
        let replayItem = makeSymbolMenuItem(
            title: "최근 알림 다시 보기",
            symbolName: "arrow.counterclockwise.circle",
            action: #selector(replayLatest),
            badge: replayBadge
        )
        replayItem.isEnabled = !recentItems.isEmpty
        menu.addItem(replayItem)

        let clearItem = makeSymbolMenuItem(
            title: "표시 중인 알림 지우기",
            symbolName: "xmark.circle",
            action: #selector(dismissAllToasts)
        )
        clearItem.isEnabled = engine.visibleCount > 0
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let updateBadge: NSMenuItemBadge?
        if case .updateAvailable = sessionCoordinator.updateStatus {
            updateBadge = .updates(count: 1)
        } else {
            updateBadge = nil
        }
        let settingsItem = makeSymbolMenuItem(
            title: "세부 설정…",
            symbolName: "slider.horizontal.3",
            action: #selector(openSettingsWindow),
            keyEquivalent: ",",
            badge: updateBadge
        )
        menu.addItem(settingsItem)

        let testItem = makeSymbolMenuItem(
            title: "테스트 알림 보내기",
            symbolName: "bell.badge",
            action: #selector(sendTestToast)
        )
        menu.addItem(testItem)

        menu.addItem(.separator())

        let quitItem = makeSymbolMenuItem(
            title: "종료",
            symbolName: "power",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        menu.addItem(quitItem)
    }

    private func makeSymbolMenuItem(
        title: String,
        symbolName: String,
        action: Selector,
        keyEquivalent: String = "",
        badge: NSMenuItemBadge? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = self
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title) {
            image.isTemplate = true
            item.image = image
        }
        item.badge = badge
        return item
    }

    // MARK: - State & Callback Builders

    func buildQuickControlState() -> QuickControlState {
        let settings = settingsStore.load()
        let now = clock.now()
        let cal = calendar.calendar
        let snapshot = engine.snapshot
        let displays = ScreenBridge.descriptors()
        let targetName = settings.cliDisplayOverride
            ?? settings.targetDisplayName
            ?? ScreenMatcher.defaultDisplayName(from: displays)
        let resolvedDisplay = ScreenMatcher.resolveTargetDisplay(
            named: targetName,
            preferredDisplayId: settings.effectiveTargetDisplayId,
            in: displays
        )

        let summarizerAvailability = summarizer.availability
        return QuickControlState(
            settings: settings,
            watcherStatus: snapshot.watcherStatus,
            displays: displays,
            resolvedDisplay: resolvedDisplay,
            targetDisplayName: targetName,
            highPriorityItems: engine.activeHighPriorityItems,
            recentItems: sessionCoordinator.recentNotificationMenuItems(),
            dismissedHistory: snapshot.dismissedHistory,
            snoozedCards: snapshot.snoozedCards.sorted { $0.wakeAt < $1.wakeAt },
            recentTitles: engine.recentTitles,
            visibleCount: engine.visibleCount,
            pausedArrivalCount: snapshot.pausedArrivalCount,
            pausedCatchUpSummary: snapshot.pausedCatchUpSummary,
            hasPinnedCards: snapshot.cards.contains(where: { $0.isPinned }),
            hasUnpinnedCards: snapshot.cards.contains(where: { !$0.isPinned }),
            isSummarizerAvailable: summarizerAvailability.isAvailable,
            summarizerAvailability: summarizerAvailability,
            updateStatus: sessionCoordinator.updateStatus,
            loginItemState: sessionCoordinator.loginItemMenuState(),
            appVersion: AppConstants.appVersion,
            now: now,
            calendar: cal
        )
    }

    private func performControlAction(_ action: () -> Void) {
        let wasInside = isInsideControlAction
        isInsideControlAction = true
        action()
        isInsideControlAction = wasInside
        if !wasInside {
            refreshControlSurfacesIfVisible()
        }
    }

    func buildQuickControlCallbacks() -> QuickControlCallbacks {
        var callbacks = QuickControlCallbacks()
        callbacks.onTogglePause = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.togglePause() }
        }
        callbacks.onResumePause = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.resumePause() }
        }
        callbacks.onSnoozeMinutes = { [weak self] minutes in
            self?.performControlAction { self?.sessionCoordinator.snooze(minutes: minutes) }
        }
        callbacks.onToggleHideBoard = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleHideBoard() }
        }
        callbacks.onTogglePrivacyMode = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.togglePrivacyMode() }
        }
        callbacks.onSelectFilterMode = { [weak self] mode in
            self?.performControlAction { self?.sessionCoordinator.selectFilterMode(mode) }
        }
        callbacks.onToggleOnDeviceSummary = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleEnableOnDeviceSummary() }
        }
        callbacks.onActivateHighPriority = { [weak self] cardId, optionPressed in
            self?.performControlAction {
                self?.sessionCoordinator.activateCardFromMenu(cardId: cardId, optionPressed: optionPressed)
            }
        }
        callbacks.onReplayLatest = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.replayLatest() }
        }
        callbacks.onReplayNotification = { [weak self] id in
            self?.performControlAction { self?.sessionCoordinator.replayNotification(id: id) }
        }
        callbacks.onReplayAllDisappeared = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.replayAllDisappeared() }
        }
        callbacks.onDismissVisible = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.dismissVisible() }
        }
        callbacks.onRestoreLastDismissed = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.restoreLastDismissed() }
        }
        callbacks.onWakeSnoozedCard = { [weak self] id in
            self?.performControlAction { self?.sessionCoordinator.wakeSnoozed(cardId: id) }
        }
        callbacks.onWakeAllSnoozed = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.wakeAllSnoozed() }
        }
        callbacks.onShowPausedArrivals = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.showPausedArrivals() }
        }
        callbacks.onSelectDisplayMode = { [weak self] mode in
            self?.performControlAction { self?.sessionCoordinator.selectDisplayMode(mode) }
        }
        callbacks.onSelectFontScale = { [weak self] scale in
            self?.performControlAction { self?.sessionCoordinator.selectFontScale(scale) }
        }
        callbacks.onSelectDuration = { [weak self] seconds in
            self?.performControlAction { self?.sessionCoordinator.selectDuration(seconds) }
        }
        callbacks.onSelectBannerPosition = { [weak self] position in
            self?.performControlAction { self?.sessionCoordinator.selectPosition(position) }
        }
        callbacks.onSelectDisplay = { [weak self] name, displayId in
            self?.performControlAction {
                self?.sessionCoordinator.applyDisplaySelection(name, displayId: displayId)
            }
        }
        callbacks.onPromptCustomDisplay = { [weak self] in
            self?.performControlAction { self?.promptCustomDisplayName() }
        }
        callbacks.onOpenFullDiskAccess = { [weak self] in
            self?.sessionCoordinator.openFullDiskAccessSettings()
        }
        callbacks.onOpenSettingsWindow = { [weak self] in
            self?.openSettingsWindow()
        }
        callbacks.onPresentUpdate = { [weak self] in
            self?.presentAvailableUpdatePrompt()
        }
        callbacks.onQuit = { [weak self] in
            self?.quitApp()
        }
        return callbacks
    }

    func buildSettingsWindowCallbacks() -> SettingsWindowCallbacks {
        var callbacks = SettingsWindowCallbacks()
        callbacks.onSelectFilterMode = { [weak self] mode in
            self?.performControlAction { self?.sessionCoordinator.selectFilterMode(mode) }
        }
        callbacks.onToggleChannelMention = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleChannelMention() }
        }
        callbacks.onUpdateMentionKeywords = { [weak self] keywords in
            self?.performControlAction { self?.sessionCoordinator.updateMentionKeywords(keywords) }
        }
        callbacks.onUpdateMutedKeywords = { [weak self] keywords in
            self?.performControlAction { self?.sessionCoordinator.updateMutedKeywords(keywords) }
        }
        callbacks.onTogglePlaySound = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.togglePlaySoundOnHighPriority() }
        }
        callbacks.onSelectAlertSound = { [weak self] soundName in
            self?.performControlAction { self?.sessionCoordinator.selectAlertSound(soundName) }
        }
        callbacks.onToggleOnDeviceSummary = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleEnableOnDeviceSummary() }
        }
        callbacks.onSelectAutoExpire = { [weak self] option in
            self?.performControlAction { self?.sessionCoordinator.selectAutoExpire(option) }
        }
        callbacks.onToggleKeepP1AutoExpire = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleKeepHighPriorityOnAutoExpire() }
        }
        callbacks.onSelectQuietHours = { [weak self] option in
            self?.performControlAction { self?.sessionCoordinator.selectQuietHours(option) }
        }
        callbacks.onUpdateCustomQuietHours = { [weak self] start, end, weekdaysOnly in
            self?.performControlAction {
                self?.sessionCoordinator.updateCustomQuietHours(startMinute: start, endMinute: end, weekdaysOnly: weekdaysOnly)
            }
        }
        callbacks.onToggleFocusSync = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleSyncWithMacOSFocus() }
        }
        callbacks.onSelectDisplayMode = { [weak self] mode in
            self?.performControlAction { self?.sessionCoordinator.selectDisplayMode(mode) }
        }
        callbacks.onSelectDisplay = { [weak self] name, displayId in
            self?.performControlAction {
                self?.sessionCoordinator.applyDisplaySelection(name, displayId: displayId)
            }
        }
        callbacks.onPromptCustomDisplay = { [weak self] in
            self?.performControlAction { self?.promptCustomDisplayName() }
        }
        callbacks.onSelectFontScale = { [weak self] scale in
            self?.performControlAction { self?.sessionCoordinator.selectFontScale(scale) }
        }
        callbacks.onSelectBackdropOpacity = { [weak self] option in
            self?.performControlAction { self?.sessionCoordinator.selectBackdropOpacity(option) }
        }
        callbacks.onToggleDimStandby = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleDimStandbyMode() }
        }
        callbacks.onSelectDuration = { [weak self] seconds in
            self?.performControlAction { self?.sessionCoordinator.selectDuration(seconds) }
        }
        callbacks.onSelectBannerPosition = { [weak self] position in
            self?.performControlAction { self?.sessionCoordinator.selectPosition(position) }
        }
        callbacks.onToggleHideFromScreenSharing = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleHideFromScreenSharing() }
        }
        callbacks.onMuteRoom = { [weak self] title in
            self?.performControlAction { self?.sessionCoordinator.muteRoom(title: title) }
        }
        callbacks.onUnmuteRoom = { [weak self] title in
            self?.performControlAction { self?.sessionCoordinator.unmuteRoom(title: title) }
        }
        callbacks.onUnmuteTemporaryRoom = { [weak self] title in
            self?.performControlAction { self?.sessionCoordinator.unmuteTemporaryRoom(title: title) }
        }
        callbacks.onUnmuteAllRooms = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.unmuteAllRooms() }
        }
        callbacks.onToggleVIPRoom = { [weak self] title in
            self?.performControlAction { self?.sessionCoordinator.toggleVIPRoom(title: title) }
        }
        callbacks.onToggleGlobalHotKeys = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleEnableGlobalHotKeys() }
        }
        callbacks.onToggleDeepLinkOnCardClick = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.toggleUseDeepLinkOnCardClick() }
        }
        callbacks.onToggleLaunchAtLogin = { [weak self] in
            self?.performControlAction { self?.toggleLaunchAtLogin() }
        }
        callbacks.onCheckForUpdates = { [weak self] in
            self?.performControlAction { self?.checkForUpdatesManually() }
        }
        callbacks.onSendTestToast = { [weak self] in
            self?.performControlAction { self?.sessionCoordinator.sendTestToast() }
        }
        callbacks.onOpenFullDiskAccess = { [weak self] in
            self?.sessionCoordinator.openFullDiskAccessSettings()
        }
        callbacks.onOpenLogFile = {
            let logPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath)
            let url = URL(fileURLWithPath: logPath)
            if FileManager.default.fileExists(atPath: logPath) {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.open(url.deletingLastPathComponent())
            }
        }
        return callbacks
    }
}
