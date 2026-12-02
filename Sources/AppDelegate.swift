import AppKit
import Foundation

// MARK: - AppDelegate & Menu Bar

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let watcher = UserNotedWatcher()
    private let doorayLogWatcher = DoorayLogWatcher()
    private let focusWatcher = FocusModeWatcher()
    private let hotKeyManager = GlobalHotKeyManager()
    private let attachmentEnricher = DoorayAttachmentEnricher()
    private let toastManager = ToastManager()
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var sleepDisplayObserver: NSObjectProtocol?
    private var wakeDisplayObserver: NSObjectProtocol?
    private var clockChangeObserver: NSObjectProtocol?
    private var tzChangeObserver: NSObjectProtocol?
    private var lockObserver: NSObjectProtocol?
    private var unlockObserver: NSObjectProtocol?
    private var sessionResignObserver: NSObjectProtocol?
    private var sessionBecomeObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var distObserver: NSObjectProtocol?
    private var clearObserver: NSObjectProtocol?
    private var simulateReadObserver: NSObjectProtocol?
    private var snoozeTimer: Timer?
    private var autoExpireTimer: Timer?
    private var autoExpireTickCount = 0
    private var lastSoundDate: Date = .distantPast
    private var lastFocusActiveLogState = false
    private var lastEffectivePauseState = false

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "편집")
        editMenu.addItem(withTitle: "실행 취소", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "오려두기", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "복사", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "붙여넣기", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "모두 선택", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()

        if !Preferences.shared.hasSavedTargetDisplay,
           Preferences.shared.cliDisplayOverride == nil,
           NSScreen.screens.count > 1,
           let defScreen = NSScreen.screens.dropFirst().first {
            Preferences.shared.targetDisplayName = defScreen.localizedName
            Preferences.shared.targetDisplayId = ScreenResolver.displayId(for: defScreen)
            logMessage("[app] startup: initialized default secondary display '\(defScreen.localizedName)'")
        }

        let targetName = Preferences.shared.targetDisplayName
        if let screen = ScreenResolver.resolveTargetScreen(named: targetName) {
            logMessage("[app] startup: target display '\(screen.localizedName)' found, frame=\(NSStringFromRect(screen.frame)), visible=\(NSStringFromRect(screen.visibleFrame))")
        } else {
            let names = NSScreen.screens.map { $0.localizedName }.joined(separator: ", ")
            logMessage("[app] startup: target display '\(targetName)' NOT connected. Available: [\(names)]")
        }

        toastManager.resolveMemberId = { [weak self] in
            if let explicit = Preferences.shared.doorayMemberId, !explicit.isEmpty {
                return explicit
            }
            return self?.doorayLogWatcher.lookupChannelId(forTitle: "Dooray! News")
        }
        toastManager.resolveActiveChannelId = { [weak self] in
            self?.doorayLogWatcher.activeChannelId
        }
        toastManager.onSelectDisplayRequested = { [weak self] name, displayId in
            self?.applyDisplaySelection(name, displayId: displayId)
        }
        toastManager.onPromptCustomDisplayRequested = { [weak self] in
            self?.promptCustomDisplayName()
        }
        toastManager.onOpenSettingsMenuRequested = { [weak self] anchor in
            self?.openBoardSettingsMenu(from: anchor)
        }
        toastManager.onOpenFullDiskAccessRequested = { [weak self] in
            self?.openFullDiskAccessSettings()
        }
        toastManager.onTogglePauseRequested = { [weak self] in
            self?.togglePause()
        }
        toastManager.onHideBoardRequested = { [weak self] in
            self?.toggleHideBoard()
        }
        toastManager.onPauseStateTransitionRequested = { [weak self] in
            self?.handlePauseStateTransition()
        }
        toastManager.onActiveCountChanged = { [weak self] _ in
            self?.updateStatusIcon()
        }
        toastManager.onPromotedToMention = { [weak self] in
            self?.playHighPrioritySoundIfEnabled(priority: .mention, isTest: false)
            self?.updateStatusIcon()
        }
        toastManager.onResetFilterToAllRequested = { [weak self] in
            self?.resetFilterToAll()
        }
        toastManager.ensureBoardVisibleIfNeeded()
        rescheduleSnoozeTimerIfNeeded()
        startAutoExpireTimer()

        watcher.onStatusChange = { [weak self] status in
            self?.updateStatusIcon()
            self?.toastManager.updateWatcherStatus(status)
        }
        watcher.onNewNotifications = { [weak self] notifications in
            guard let self else { return }
            if Preferences.shared.isEffectivelyPaused {
                logMessage("[app] paused; ignoring \(notifications.count) notification(s)")
                return
            }
            var batchToShow: [DoorayNotification] = []
            var itemsToEnrich: [DoorayNotification] = []
            var highestBatchPriority: NotificationPriority?
            var hasNonTestBatchHighPriority = false

            for item in notifications {
                var enriched = item
                if enriched.channelId == nil {
                    enriched.channelId = self.doorayLogWatcher.lookupChannelId(forTitle: enriched.title)
                }
                if self.doorayLogWatcher.isAlreadyRead(
                    channelId: enriched.channelId,
                    title: enriched.title,
                    deliveredDate: enriched.deliveredDate
                ) {
                    let ts = toastTimeFormatter.string(from: enriched.deliveredDate)
                    logMessage("[app] skipped already-read delayed alert title='\(enriched.title)' delivered=\(ts)")
                    continue
                }
                if Preferences.shared.isMuted(enriched.title) {
                    logMessage("[board] muted title='\(enriched.title)'; skipping")
                    continue
                }
                if Preferences.shared.filterMode == .dmAndMentionOnly && !enriched.priority.isHighPriority {
                    let canPromoteViaMention = !Preferences.shared.mentionKeywords.isEmpty || Preferences.shared.includeChannelMention
                    if canPromoteViaMention && self.attachmentEnricher.shouldEnrich(enriched) {
                        var pendingItem = enriched
                        self.attachmentEnricher.enrich(pendingItem) { [weak self] att in
                            guard let self, let att else {
                                logMessage("[board] filtered out (\(pendingItem.priority.logLabel)) title='\(pendingItem.title)'")
                                return
                            }
                            let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
                            guard NotificationClassifier.containsMentionKeyword(in: combined) else {
                                logMessage("[board] filtered out (\(pendingItem.priority.logLabel)) title='\(pendingItem.title)'")
                                return
                            }
                            guard !Preferences.shared.isEffectivelyPaused,
                                  !Preferences.shared.isMuted(pendingItem.title),
                                  !self.doorayLogWatcher.isAlreadyRead(
                                      channelId: pendingItem.channelId,
                                      title: pendingItem.title,
                                      deliveredDate: pendingItem.deliveredDate
                                  ) else {
                                return
                            }
                            pendingItem.attachment = att
                            pendingItem.priority = .mention
                            logMessage("[enrich] promoted filtered bot message to mention via attachment title='\(pendingItem.title)'")
                            self.toastManager.show(pendingItem)
                            self.playHighPrioritySoundIfEnabled(priority: .mention, isTest: false)
                        }
                    } else {
                        batchToShow.append(enriched)
                    }
                    continue
                }

                batchToShow.append(enriched)
                if !enriched.isTest && enriched.priority.isHighPriority {
                    hasNonTestBatchHighPriority = true
                    if highestBatchPriority == nil || enriched.priority < highestBatchPriority! {
                        highestBatchPriority = enriched.priority
                    }
                }
                if self.attachmentEnricher.shouldEnrich(enriched) {
                    itemsToEnrich.append(enriched)
                }
            }

            if !batchToShow.isEmpty {
                self.toastManager.showBatch(batchToShow)
            }
            if hasNonTestBatchHighPriority, let prio = highestBatchPriority {
                self.playHighPrioritySoundIfEnabled(priority: prio, isTest: false)
            }
            for item in itemsToEnrich {
                let notifId = item.id
                self.attachmentEnricher.enrich(item) { [weak self] att in
                    guard let self, let att else { return }
                    self.toastManager.applyAttachment(notificationId: notifId, attachment: att)
                }
            }
        }
        let initialLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        watcher.setLowPowerMode(initialLowPower)
        doorayLogWatcher.setLowPowerMode(initialLowPower)
        watcher.start()

        doorayLogWatcher.onChannelMappingDiscovered = { [weak self] title, channelId in
            guard let self else { return }
            let newlyBackfilled = self.toastManager.backfillChannelId(title: title, channelId: channelId)
            for item in newlyBackfilled where self.attachmentEnricher.shouldEnrich(item) {
                let notifId = item.id
                self.attachmentEnricher.enrich(item) { [weak self] att in
                    guard let self, let att else { return }
                    self.toastManager.applyAttachment(notificationId: notifId, attachment: att)
                }
            }
        }
        doorayLogWatcher.onChannelRead = { [weak self] channelId, titles in
            self?.toastManager.markChannelRead(channelId: channelId, knownTitles: titles)
        }
        doorayLogWatcher.onAllRead = { [weak self] in
            self?.toastManager.markAllRead()
        }
        doorayLogWatcher.start()

        focusWatcher.onFocusStateChanged = { [weak self] isActive in
            guard let self else { return }
            Preferences.shared.isMacOSFocusCurrentlyActive = isActive
            if !isActive {
                Preferences.shared.focusSyncOverrideUntil = nil
            }
            if self.lastFocusActiveLogState != isActive {
                self.lastFocusActiveLogState = isActive
                logMessage("[app] macOS Focus active=\(isActive) (sync=\(Preferences.shared.syncWithMacOSFocus))")
            }
            self.handlePauseStateTransition()
        }
        focusWatcher.start()
        Preferences.shared.isMacOSFocusCurrentlyActive = focusWatcher.isFocusActive
        lastFocusActiveLogState = focusWatcher.isFocusActive
        lastEffectivePauseState = Preferences.shared.isEffectivelyPaused

        hotKeyManager.onToggleHideBoard = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked,
                  Preferences.shared.displayStyle == .dedicatedBoard else { return }
            self.toggleHideBoard()
        }
        hotKeyManager.onTogglePause = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked else { return }
            self.togglePause()
        }
        hotKeyManager.onClearBoard = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked else { return }
            self.dismissAllToasts()
        }
        hotKeyManager.onUndoDismissed = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked,
                  Preferences.shared.displayStyle == .dedicatedBoard else { return }
            self.restoreLastDismissedMenu()
        }
        hotKeyManager.onOpenTopPriorityRoom = { [weak self] in
            guard let self, !self.toastManager.isScreenLocked else { return }
            if self.toastManager.openTopPriorityRoom() {
                self.updateStatusIcon()
            }
        }
        if Preferences.shared.enableGlobalHotKeys {
            hotKeyManager.registerAll()
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let target = Preferences.shared.targetDisplayName
            if let screen = ScreenResolver.resolveTargetScreen(named: target) {
                logMessage("[screen] parameters changed: target '\(screen.localizedName)' frame=\(NSStringFromRect(screen.frame))")
            } else {
                logMessage("[screen] parameters changed: target '\(target)' disconnected")
            }
            self.toastManager.relayoutIfNeeded()
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            logMessage("[app] system woke from sleep; refreshing board and clock")
            self.watcher.setDisplaySleeping(false)
            self.doorayLogWatcher.setDisplaySleeping(false)
            self.toastManager.setDisplaySleeping(false)
            if Preferences.shared.syncWithMacOSFocus {
                self.focusWatcher.checkNow()
            }
            self.handlePauseStateTransition()
            self.toastManager.pruneExpiredNotifications()
            self.toastManager.wakeDueSnoozedGroups()
            self.toastManager.relayoutIfNeeded()
            self.toastManager.refreshClock()
        }

        sleepDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.watcher.setDisplaySleeping(true)
            self.doorayLogWatcher.setDisplaySleeping(true)
            self.toastManager.setDisplaySleeping(true)
        }

        wakeDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.watcher.setDisplaySleeping(false)
            self.doorayLogWatcher.setDisplaySleeping(false)
            self.toastManager.setDisplaySleeping(false)
            if Preferences.shared.syncWithMacOSFocus {
                self.focusWatcher.checkNow()
            }
            self.handlePauseStateTransition()
            self.toastManager.pruneExpiredNotifications()
            self.toastManager.wakeDueSnoozedGroups()
            self.toastManager.relayoutIfNeeded()
            self.toastManager.refreshClock()
        }

        clockChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.handlePauseStateTransition()
            self.toastManager.wakeDueSnoozedGroups()
            self.toastManager.refreshClock()
        }

        tzChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.handlePauseStateTransition()
            self.toastManager.refreshClock()
        }

        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.toastManager.setScreenLocked(true)
        }

        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenUnlocked()
        }

        sessionResignObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.toastManager.setScreenLocked(true)
        }

        sessionBecomeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenUnlocked()
        }

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            logMessage("[app] accessibility display options changed; refreshing appearance")
            self?.toastManager.refreshAppearance()
        }

        powerObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            self.watcher.setLowPowerMode(isLowPower)
            self.doorayLogWatcher.setLowPowerMode(isLowPower)
            self.toastManager.refreshAppearance()
            logMessage("[app] low power mode = \(isLowPower)")
        }

        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self, weak pressureSource] in
            guard let self, let source = pressureSource else { return }
            let isCritical = source.data.contains(.critical)
            self.attachmentEnricher.purgeCachesOnMemoryPressure(critical: isCritical)
            self.toastManager.purgeCachesOnMemoryPressure(critical: isCritical)
            logMessage("[app] memory pressure handled (critical=\(isCritical))")
        }
        pressureSource.resume()
        self.memoryPressureSource = pressureSource

        distObserver = DistributedNotificationCenter.default().addObserver(
            forName: Constants.testNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            let title = (info?["title"] as? String) ?? "Dooray 테스트 알림"
            let body = (info?["body"] as? String) ?? "지정한 모니터에서 두레이 신규 알림이 정상 표시됩니다."
            let subtitle = info?["subtitle"] as? String
            let channelId = info?["channelId"] as? String
            let attTitle = (info?["attachmentTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attText = (info?["attachmentText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attColor = (info?["attachmentColor"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attLink = (info?["attachmentLink"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attachment: NotificationAttachment?
            if (attTitle?.isEmpty == false) || (attText?.isEmpty == false) {
                attachment = NotificationAttachment(
                    title: attTitle?.isEmpty == false ? attTitle : nil,
                    text: attText?.isEmpty == false ? attText : nil,
                    titleLink: attLink?.isEmpty == false ? attLink : nil,
                    colorHex: attColor?.isEmpty == false ? attColor : nil
                )
            } else {
                attachment = nil
            }
            let testItem = DoorayNotification(
                recId: 0,
                title: title,
                subtitle: subtitle,
                body: body,
                deliveredDate: Date(),
                isTest: true,
                channelId: channelId,
                attachment: attachment
            )
            self?.toastManager.show(testItem, bypassFilter: true)
        }

        clearObserver = DistributedNotificationCenter.default().addObserver(
            forName: Constants.clearNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.toastManager.dismissAll()
        }

        simulateReadObserver = DistributedNotificationCenter.default().addObserver(
            forName: Constants.simulateReadNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let info = note.userInfo
            if let all = info?["all"] as? Bool, all {
                self?.doorayLogWatcher.recordSimulatedRead(channelId: nil)
                self?.toastManager.markAllRead(includeTest: true)
            } else if let chId = info?["channelId"] as? String, !chId.isEmpty {
                self?.doorayLogWatcher.recordSimulatedRead(channelId: chId)
                self?.toastManager.markChannelRead(channelId: chId, knownTitles: [])
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        autoExpireTimer?.invalidate()
        autoExpireTimer = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        if let sleepDisplayObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepDisplayObserver)
        }
        if let wakeDisplayObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeDisplayObserver)
        }
        if let clockChangeObserver {
            NotificationCenter.default.removeObserver(clockChangeObserver)
        }
        if let tzChangeObserver {
            NotificationCenter.default.removeObserver(tzChangeObserver)
        }
        if let lockObserver {
            DistributedNotificationCenter.default().removeObserver(lockObserver)
        }
        if let unlockObserver {
            DistributedNotificationCenter.default().removeObserver(unlockObserver)
        }
        if let sessionResignObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sessionResignObserver)
        }
        if let sessionBecomeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sessionBecomeObserver)
        }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
        if let powerObserver {
            NotificationCenter.default.removeObserver(powerObserver)
        }
        if let distObserver {
            DistributedNotificationCenter.default().removeObserver(distObserver)
        }
        if let clearObserver {
            DistributedNotificationCenter.default().removeObserver(clearObserver)
        }
        if let simulateReadObserver {
            DistributedNotificationCenter.default().removeObserver(simulateReadObserver)
        }
        watcher.stop()
        doorayLogWatcher.stop()
        focusWatcher.stop()
        toastManager.stop()
        hotKeyManager.unregisterAll()
    }

    private func handleScreenUnlocked() {
        toastManager.setScreenLocked(false)
        if Preferences.shared.syncWithMacOSFocus {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        toastManager.refreshClock()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let symbolName: String
        let tooltip: String
        var countTitle = ""
        let isBoardMode = Preferences.shared.displayStyle == .dedicatedBoard

        if Preferences.shared.isEffectivelyPaused {
            let onlyQuietOrFocus = !Preferences.shared.isPaused
                && (Preferences.shared.pausedUntil.map { $0 <= Date() } ?? true)
                && (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
            symbolName = onlyQuietOrFocus ? "moon.zzz" : "bell.slash"
            let badgeNum = toastManager.visibleCount
            let baseText = Preferences.shared.pauseStatusText ?? "일시정지됨"
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                let countDesc = isBoardMode ? "대화방 \(badgeNum)개" : "미확인 \(badgeNum)건"
                tooltip = "DoorayBoard (\(baseText) · \(countDesc))"
            } else {
                tooltip = "DoorayBoard (\(baseText))"
            }
        } else if watcher.status.isPermissionDenied {
            symbolName = "exclamationmark.triangle"
            tooltip = "DoorayBoard (전체 디스크 접근 권한 필요)"
        } else if isBoardMode && Preferences.shared.isBoardHidden {
            symbolName = "eye.slash"
            let badgeNum = toastManager.visibleCount
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                tooltip = "DoorayBoard (보드 숨김 · 대기 중 대화방 \(badgeNum)개)"
            } else {
                tooltip = "DoorayBoard (보드 숨김)"
            }
        } else {
            symbolName = "bell.badge"
            let badgeNum = toastManager.visibleCount
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                let p1Count = toastManager.visibleHighPriorityCount
                let countDesc = isBoardMode ? "대화방 \(badgeNum)개" : "미확인 \(badgeNum)건"
                tooltip = p1Count > 0
                    ? "DoorayBoard (\(countDesc) · 중요 \(p1Count)건)"
                    : "DoorayBoard (\(countDesc))"
            } else {
                tooltip = "DoorayBoard (감시 중)"
            }
        }

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip) {
            image.isTemplate = true
            button.image = image
            button.title = countTitle
            button.imagePosition = countTitle.isEmpty ? .imageOnly : .imageLeading
        } else {
            button.title = countTitle.isEmpty ? "D" : "D\(countTitle)"
        }
        button.toolTip = tooltip
    }

    private func playHighPrioritySoundIfEnabled(priority: NotificationPriority, isTest: Bool) {
        guard !isTest, priority.isHighPriority, Preferences.shared.playSoundOnHighPriority else { return }
        let now = Date()
        guard now.timeIntervalSince(lastSoundDate) >= 2.0 else { return }
        lastSoundDate = now
        if let sound = NSSound(named: NSSound.Name("Glass")) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }

    private func startAutoExpireTimer() {
        autoExpireTimer?.invalidate()
        autoExpireTickCount = 0
        let timer = Timer(timeInterval: 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.toastManager.pruneExpiredNotifications()
            self.toastManager.wakeDueSnoozedGroups()
            if Preferences.shared.syncWithMacOSFocus {
                self.focusWatcher.checkNow()
            }
            if Preferences.shared.hasExpiredPauseTimer
                || Preferences.shared.isEffectivelyPaused != self.lastEffectivePauseState {
                self.handlePauseStateTransition()
            }
            self.autoExpireTickCount += 1
            if self.autoExpireTickCount >= 60 {
                self.autoExpireTickCount = 0
                rotateAppLogIfNeeded()
            }
        }
        timer.tolerance = 5.0
        RunLoop.main.add(timer, forMode: .common)
        autoExpireTimer = timer
    }

    private func rescheduleSnoozeTimerIfNeeded() {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        guard !Preferences.shared.isPaused else {
            return
        }
        let now = Date()
        var candidates: [Date] = []
        if let until = Preferences.shared.pausedUntil {
            if until <= now {
                Preferences.shared.pausedUntil = nil
            } else {
                candidates.append(until)
            }
        }
        if let overrideUntil = Preferences.shared.quietHoursOverrideUntil {
            if overrideUntil <= now {
                Preferences.shared.quietHoursOverrideUntil = nil
            } else {
                candidates.append(overrideUntil)
            }
        }
        if let focusOverrideUntil = Preferences.shared.focusSyncOverrideUntil {
            if focusOverrideUntil <= now {
                Preferences.shared.focusSyncOverrideUntil = nil
            } else {
                candidates.append(focusOverrideUntil)
            }
        }
        if let nextQuiet = Preferences.shared.quietHoursOption.nextTransitionDate(after: now) {
            candidates.append(nextQuiet)
        }
        guard let nextTarget = candidates.min() else {
            return
        }
        let remaining = max(1.0, nextTarget.timeIntervalSinceNow)
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            self?.handlePauseStateTransition()
        }
        RunLoop.main.add(timer, forMode: .common)
        snoozeTimer = timer
    }

    private func handlePauseStateTransition() {
        let now = Date()
        var expiredAny = false
        if !Preferences.shared.isPaused {
            if let until = Preferences.shared.pausedUntil, until <= now {
                Preferences.shared.pausedUntil = nil
                expiredAny = true
            }
            if let overrideUntil = Preferences.shared.quietHoursOverrideUntil, overrideUntil <= now {
                Preferences.shared.quietHoursOverrideUntil = nil
                expiredAny = true
            }
            if let focusOverrideUntil = Preferences.shared.focusSyncOverrideUntil, focusOverrideUntil <= now {
                Preferences.shared.focusSyncOverrideUntil = nil
                expiredAny = true
            }
        }
        lastEffectivePauseState = Preferences.shared.isEffectivelyPaused
        rescheduleSnoozeTimerIfNeeded()
        updateStatusIcon()
        toastManager.refreshPauseState()
        if expiredAny {
            logMessage("[app] pause/snooze timer transitioned (paused=\(Preferences.shared.isEffectivelyPaused))")
        }
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        populateMenu(menu)
    }

    private func openBoardSettingsMenu(from anchorView: NSView) {
        let menu = NSMenu()
        populateMenu(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchorView)
        (anchorView as? PillActionButton)?.syncHoverFromCursor()
        toastManager.syncBoardHeaderHover()
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let targetName = Preferences.shared.targetDisplayName
        let resolvedScreen = ScreenResolver.resolveTargetScreen(named: targetName)
        let monitorText: String
        if let s = resolvedScreen {
            let w = Int(s.frame.width)
            let h = Int(s.frame.height)
            monitorText = "모니터: \(s.localizedName) (연결됨 · \(w)×\(h))"
        } else {
            monitorText = "모니터: \(targetName) (미연결)"
        }
        let monitorItem = NSMenuItem(title: monitorText, action: nil, keyEquivalent: "")
        monitorItem.isEnabled = false
        menu.addItem(monitorItem)

        let watcherItem = NSMenuItem(title: watcher.status.menuDescription, action: nil, keyEquivalent: "")
        watcherItem.isEnabled = false
        menu.addItem(watcherItem)

        if watcher.status.isPermissionDenied {
            let fdaItem = NSMenuItem(
                title: "전체 디스크 접근 권한 설정 열기",
                action: #selector(openFullDiskAccessSettings),
                keyEquivalent: ""
            )
            fdaItem.target = self
            menu.addItem(fdaItem)
        }

        menu.addItem(.separator())

        let showHints = Preferences.shared.enableGlobalHotKeys
        let p1Items = toastManager.activeHighPriorityItems
        if !p1Items.isEmpty {
            let p1Hint = showHints ? " (⌃⌥⌘O)" : ""
            let p1Header = NSMenuItem(title: "⚡ 중요 알림 바로 이동 (\(toastManager.totalHighPriorityRoomCount))\(p1Hint)", action: nil, keyEquivalent: "")
            p1Header.isEnabled = false
            menu.addItem(p1Header)
            for p1 in p1Items {
                let tag = p1.priority == .mention ? "@멘션" : "DM"
                let snippetText = p1.snippet.isEmpty ? "" : " — \(String(p1.snippet.prefix(26)))"
                let item = NSMenuItem(
                    title: "[\(tag)] \(p1.title)\(snippetText)",
                    action: #selector(jumpToGroupMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = p1.id.uuidString
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let testItem = NSMenuItem(title: "테스트 알림 보내기", action: #selector(sendTestToast), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)

        let replayItem = NSMenuItem(title: "최근 알림 다시 보기", action: #selector(replayLatest), keyEquivalent: "")
        replayItem.target = self
        replayItem.isEnabled = (watcher.latestNotification != nil)
        menu.addItem(replayItem)

        let dismissed = toastManager.dismissedHistory
        if Preferences.shared.displayStyle == .dedicatedBoard, let latestDismissed = dismissed.first {
            let undoHint = showHints ? " (⌃⌥⌘Z)" : ""
            let undoTitle = "↩ 방금 닫은 카드 되돌리기 (\(String(latestDismissed.title.prefix(24))))\(undoHint)"
            let undoItem = NSMenuItem(title: undoTitle, action: #selector(restoreLastDismissedMenu), keyEquivalent: "")
            undoItem.target = self
            menu.addItem(undoItem)

            let historyMenu = NSMenu()
            for entry in dismissed {
                let timeText = toastTimeFormatter.string(from: entry.latestDate)
                let label = "\(entry.title) (\(entry.messages.count)건 · \(timeText))"
                let item = NSMenuItem(title: label, action: #selector(restoreDismissedMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry.id.uuidString
                historyMenu.addItem(item)
            }
            let historyRoot = NSMenuItem(title: "최근 닫은 알림 (\(dismissed.count))", action: nil, keyEquivalent: "")
            historyRoot.submenu = historyMenu
            menu.addItem(historyRoot)
        }

        let snoozed = toastManager.snoozedCards.sorted { $0.wakeAt < $1.wakeAt }
        if !snoozed.isEmpty {
            let snoozedMenu = NSMenu()
            for entry in snoozed {
                let timeStr = ContextualSnoozeHelper.formatWakeTime(entry.wakeAt)
                let item = NSMenuItem(
                    title: "\(entry.group.title) (\(timeStr) 복귀 · 지금 보기)",
                    action: #selector(wakeSnoozedFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.group.id.uuidString
                snoozedMenu.addItem(item)
            }
            if snoozed.count > 1 {
                snoozedMenu.addItem(.separator())
                let wakeAllItem = NSMenuItem(title: "모든 보류 알림 지금 보기", action: #selector(wakeAllSnoozedFromMenu), keyEquivalent: "")
                wakeAllItem.target = self
                snoozedMenu.addItem(wakeAllItem)
            }
            let snoozedRoot = NSMenuItem(title: "⏰ 보류 중인 알림 (\(snoozed.count))", action: nil, keyEquivalent: "")
            snoozedRoot.submenu = snoozedMenu
            menu.addItem(snoozedRoot)
        }

        let clearHint = showHints ? " (⌃⌥⌘C)" : ""
        let clearMenuTitle: String
        if toastManager.hasPinnedGroups && toastManager.hasUnpinnedGroups {
            clearMenuTitle = "고정 제외 알림 지우기\(clearHint)"
        } else if toastManager.hasPinnedGroups {
            clearMenuTitle = "고정 포함 알림 지우기\(clearHint)"
        } else {
            clearMenuTitle = "표시 중인 알림 모두 지우기\(clearHint)"
        }
        let dismissAllItem = NSMenuItem(title: clearMenuTitle, action: #selector(dismissAllToasts), keyEquivalent: "")
        dismissAllItem.target = self
        dismissAllItem.isEnabled = (toastManager.visibleCount > 0)
        menu.addItem(dismissAllItem)

        menu.addItem(.separator())

        if Preferences.shared.displayStyle == .dedicatedBoard {
            let hideHint = showHints ? " (⌃⌥⌘B)" : ""
            let hideTitle = (Preferences.shared.isBoardHidden ? "👁 보드 다시 보이기" : "보드 일시 숨기기") + hideHint
            let hideItem = NSMenuItem(title: hideTitle, action: #selector(toggleHideBoard), keyEquivalent: "")
            hideItem.target = self
            hideItem.state = Preferences.shared.isBoardHidden ? .on : .off
            menu.addItem(hideItem)
        }

        // Pause / Snooze submenu
        let pauseMenu = NSMenu()
        let isEffectivelyPaused = Preferences.shared.isEffectivelyPaused
        if isEffectivelyPaused {
            let resumeTitle = (Preferences.shared.isQuietHoursActive || Preferences.shared.isFocusSyncPauseActive)
                ? "▶ 1시간 동안 알림 재개"
                : "▶ 지금 재개"
            let resumeItem = NSMenuItem(title: resumeTitle, action: #selector(resumePauseMenu), keyEquivalent: "")
            resumeItem.target = self
            pauseMenu.addItem(resumeItem)
            pauseMenu.addItem(.separator())
        }
        for (label, mins) in [("15분 일시정지", 15), ("30분 일시정지", 30), ("1시간 일시정지", 60)] {
            let item = NSMenuItem(title: label, action: #selector(snoozeMinutesMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mins
            pauseMenu.addItem(item)
        }
        pauseMenu.addItem(.separator())
        let manualPauseItem = NSMenuItem(title: "직접 해제할 때까지", action: #selector(toggleManualPauseMenu), keyEquivalent: "")
        manualPauseItem.target = self
        manualPauseItem.state = Preferences.shared.isPaused ? .on : .off
        pauseMenu.addItem(manualPauseItem)

        pauseMenu.addItem(.separator())
        let quietMenu = NSMenu()
        for opt in QuietHoursOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectQuietHours(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.quietHoursOption == opt) ? .on : .off
            quietMenu.addItem(item)
        }
        let quietRootTitle = Preferences.shared.quietHoursOption == .off
            ? "방해 금지 스케줄"
            : "방해 금지 스케줄 (\(Preferences.shared.quietHoursOption.displayTitle))"
        let quietRoot = NSMenuItem(title: quietRootTitle, action: nil, keyEquivalent: "")
        quietRoot.submenu = quietMenu
        pauseMenu.addItem(quietRoot)

        pauseMenu.addItem(.separator())
        let focusSyncItem = NSMenuItem(
            title: "macOS 집중 모드(방해 금지) 자동 연동",
            action: #selector(toggleSyncWithMacOSFocus),
            keyEquivalent: ""
        )
        focusSyncItem.target = self
        focusSyncItem.state = Preferences.shared.syncWithMacOSFocus ? .on : .off
        pauseMenu.addItem(focusSyncItem)

        let pauseTitle: String
        if let text = Preferences.shared.pauseStatusText {
            pauseTitle = text + (showHints ? " (⌃⌥⌘P)" : "")
        } else {
            pauseTitle = "일시정지" + (showHints ? " (⌃⌥⌘P)" : "")
        }
        let pauseRoot = NSMenuItem(title: pauseTitle, action: nil, keyEquivalent: "")
        pauseRoot.submenu = pauseMenu
        menu.addItem(pauseRoot)

        // Filter submenu
        let filterMenu = NSMenu()
        for mode in FilterMode.allCases {
            let item = NSMenuItem(title: mode.displayTitle, action: #selector(selectFilterMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (Preferences.shared.filterMode == mode) ? .on : .off
            filterMenu.addItem(item)
        }
        filterMenu.addItem(.separator())
        let channelMentionItem = NSMenuItem(
            title: "@Channel / @All도 멘션 포함",
            action: #selector(toggleChannelMention),
            keyEquivalent: ""
        )
        channelMentionItem.target = self
        channelMentionItem.state = Preferences.shared.includeChannelMention ? .on : .off
        filterMenu.addItem(channelMentionItem)

        let keywords = Preferences.shared.mentionKeywords
        let kwSummary = keywords.isEmpty ? "미설정" : keywords.joined(separator: ", ")
        let kwItem = NSMenuItem(
            title: "멘션 키워드 설정... (\(kwSummary))",
            action: #selector(promptMentionKeywords),
            keyEquivalent: ""
        )
        kwItem.target = self
        filterMenu.addItem(kwItem)

        filterMenu.addItem(.separator())
        let soundItem = NSMenuItem(
            title: "중요 알림(@멘션 · DM) 사운드 재생",
            action: #selector(togglePlaySoundOnHighPriority),
            keyEquivalent: ""
        )
        soundItem.target = self
        soundItem.state = Preferences.shared.playSoundOnHighPriority ? .on : .off
        filterMenu.addItem(soundItem)

        let filterRoot = NSMenuItem(title: "알림 필터", action: nil, keyEquivalent: "")
        filterRoot.submenu = filterMenu
        menu.addItem(filterRoot)

        // Auto-expire submenu
        let expireMenu = NSMenu()
        for opt in AutoExpireOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectAutoExpire(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.autoExpireOption == opt) ? .on : .off
            expireMenu.addItem(item)
        }
        expireMenu.addItem(.separator())
        let keepP1Item = NSMenuItem(
            title: "P1 (@멘션 · DM)은 자동 정리 제외",
            action: #selector(toggleKeepHighPriorityOnAutoExpire),
            keyEquivalent: ""
        )
        keepP1Item.target = self
        keepP1Item.state = Preferences.shared.keepHighPriorityOnAutoExpire ? .on : .off
        expireMenu.addItem(keepP1Item)
        let expireRootTitle = Preferences.shared.autoExpireOption == .off
            ? "오래된 알림 자동 정리"
            : "오래된 알림 자동 정리 (\(Preferences.shared.autoExpireOption.displayTitle))"
        let expireRoot = NSMenuItem(title: expireRootTitle, action: nil, keyEquivalent: "")
        expireRoot.submenu = expireMenu
        menu.addItem(expireRoot)

        // Muted rooms submenu
        let muteMenu = NSMenu()
        let mutedList = Array(Preferences.shared.mutedTitles).sorted()
        if mutedList.isEmpty {
            let emptyItem = NSMenuItem(title: "숨긴 대화방 없음", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            muteMenu.addItem(emptyItem)
        } else {
            for title in mutedList {
                let item = NSMenuItem(title: "\(title) (해제)", action: #selector(unmuteRoomMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = title
                item.state = .on
                muteMenu.addItem(item)
            }
        }
        let unmutedRecent = toastManager.recentTitles.filter { !Preferences.shared.isMuted($0) }
        if !unmutedRecent.isEmpty {
            muteMenu.addItem(.separator())
            let recentMuteSub = NSMenu()
            for title in unmutedRecent {
                let item = NSMenuItem(title: title, action: #selector(muteRoomMenu(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = title
                recentMuteSub.addItem(item)
            }
            let recentMuteRoot = NSMenuItem(title: "최근 대화방 숨기기", action: nil, keyEquivalent: "")
            recentMuteRoot.submenu = recentMuteSub
            muteMenu.addItem(recentMuteRoot)
        }
        let muteRootTitle = mutedList.isEmpty ? "숨긴 대화방 관리" : "숨긴 대화방 관리 (\(mutedList.count))"
        let muteRoot = NSMenuItem(title: muteRootTitle, action: nil, keyEquivalent: "")
        muteRoot.submenu = muteMenu
        menu.addItem(muteRoot)

        // Display style submenu
        let styleMenu = NSMenu()
        for style in DisplayStyle.allCases {
            let item = NSMenuItem(title: style.displayTitle, action: #selector(selectDisplayStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = (Preferences.shared.displayStyle == style) ? .on : .off
            styleMenu.addItem(item)
        }
        let styleRoot = NSMenuItem(title: "표시 방식", action: nil, keyEquivalent: "")
        styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        // Font scale submenu (board mode)
        let fontMenu = NSMenu()
        for opt in FontScaleOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectFontScale(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.fontScale == opt) ? .on : .off
            fontMenu.addItem(item)
        }
        let fontRoot = NSMenuItem(title: "보드 글자 크기", action: nil, keyEquivalent: "")
        fontRoot.submenu = fontMenu
        fontRoot.isEnabled = (Preferences.shared.displayStyle == .dedicatedBoard)
        menu.addItem(fontRoot)

        // Backdrop opacity submenu (board mode)
        let opacityMenu = NSMenu()
        for opt in BackdropOpacityOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectBackdropOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (Preferences.shared.backdropOpacity == opt) ? .on : .off
            opacityMenu.addItem(item)
        }
        let opacityRoot = NSMenuItem(title: "보드 배경 투명도", action: nil, keyEquivalent: "")
        opacityRoot.submenu = opacityMenu
        opacityRoot.isEnabled = (Preferences.shared.displayStyle == .dedicatedBoard)
        menu.addItem(opacityRoot)

        let dimStandbyItem = NSMenuItem(
            title: "대기 화면 어둡게 (눈부심 방지)",
            action: #selector(toggleDimStandbyMode),
            keyEquivalent: ""
        )
        dimStandbyItem.target = self
        dimStandbyItem.state = Preferences.shared.dimStandbyMode ? .on : .off
        dimStandbyItem.isEnabled = (Preferences.shared.displayStyle == .dedicatedBoard)
        menu.addItem(dimStandbyItem)

        let sharePrivacyItem = NSMenuItem(
            title: "화면 공유·녹화에서 보드 숨기기",
            action: #selector(toggleHideFromScreenSharing),
            keyEquivalent: ""
        )
        sharePrivacyItem.target = self
        sharePrivacyItem.state = Preferences.shared.hideFromScreenSharing ? .on : .off
        menu.addItem(sharePrivacyItem)

        let hotKeyItem = NSMenuItem(
            title: "글로벌 단축키 사용 (⌃⌥⌘B/P/C/Z/O)",
            action: #selector(toggleEnableGlobalHotKeys),
            keyEquivalent: ""
        )
        hotKeyItem.target = self
        hotKeyItem.state = Preferences.shared.enableGlobalHotKeys ? .on : .off
        menu.addItem(hotKeyItem)

        let deepLinkClickItem = NSMenuItem(
            title: "카드 클릭 시 대화방 딥링크 이동 (재로딩 발생)",
            action: #selector(toggleUseDeepLinkOnCardClick),
            keyEquivalent: ""
        )
        deepLinkClickItem.target = self
        deepLinkClickItem.state = Preferences.shared.useDeepLinkOnCardClick ? .on : .off
        menu.addItem(deepLinkClickItem)

        // Duration submenu (banner mode only)
        let durationMenu = NSMenu()
        let durations: [(String, Double)] = [
            ("4초", 4.0),
            ("6초", 6.0),
            ("10초", 10.0),
            ("직접 닫을 때까지", 0.0),
        ]
        for (label, sec) in durations {
            let item = NSMenuItem(title: label, action: #selector(selectDuration(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = sec
            item.state = (Preferences.shared.toastDuration == sec) ? .on : .off
            durationMenu.addItem(item)
        }
        let durationRoot = NSMenuItem(title: "표시 시간 (배너 전용)", action: nil, keyEquivalent: "")
        durationRoot.submenu = durationMenu
        durationRoot.isEnabled = (Preferences.shared.displayStyle == .banner)
        menu.addItem(durationRoot)

        // Position submenu (banner mode only)
        let posMenu = NSMenu()
        for pos in ToastPosition.allCases {
            let item = NSMenuItem(title: pos.displayTitle, action: #selector(selectPosition(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pos.rawValue
            item.state = (Preferences.shared.toastPosition == pos) ? .on : .off
            posMenu.addItem(item)
        }
        let posRoot = NSMenuItem(title: "배너 표시 위치", action: nil, keyEquivalent: "")
        posRoot.submenu = posMenu
        posRoot.isEnabled = (Preferences.shared.displayStyle == .banner)
        menu.addItem(posRoot)

        // Target display submenu
        let screenMenu = NSMenu()
        let resolvedId = resolvedScreen.flatMap { ScreenResolver.displayId(for: $0) }
        for (idx, screen) in NSScreen.screens.enumerated() {
            let w = Int(screen.frame.width)
            let h = Int(screen.frame.height)
            let mainTag = (idx == 0) ? " · 주 모니터" : ""
            let dispId = ScreenResolver.displayId(for: screen)
            let item = NSMenuItem(
                title: "\(screen.localizedName) (\(w)×\(h)\(mainTag))",
                action: #selector(selectDisplay(_:)),
                keyEquivalent: ""
            )
            item.target = self
            var payload: [String: Any] = ["name": screen.localizedName]
            if let dispId { payload["id"] = dispId }
            item.representedObject = payload
            let isMatched: Bool
            if let dispId, let resolvedId {
                isMatched = (dispId == resolvedId)
            } else {
                isMatched = (screen.localizedName == resolvedScreen?.localizedName)
            }
            item.state = isMatched ? .on : .off
            screenMenu.addItem(item)
        }
        screenMenu.addItem(.separator())
        let customDisplayItem = NSMenuItem(
            title: "모니터 이름 직접 입력...",
            action: #selector(promptCustomDisplayName),
            keyEquivalent: ""
        )
        customDisplayItem.target = self
        screenMenu.addItem(customDisplayItem)
        let screenRoot = NSMenuItem(title: "대상 모니터", action: nil, keyEquivalent: "")
        screenRoot.submenu = screenMenu
        menu.addItem(screenRoot)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "종료", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    private func unhideBoardIfNeeded() {
        if Preferences.shared.displayStyle == .dedicatedBoard && Preferences.shared.isBoardHidden {
            Preferences.shared.isBoardHidden = false
            updateStatusIcon()
            toastManager.ensureBoardVisibleIfNeeded()
        }
    }

    @objc private func sendTestToast() {
        unhideBoardIfNeeded()
        let item = DoorayNotification(
            recId: 0,
            title: "Dooray 테스트 알림",
            subtitle: "Dooray Messenger",
            body: "지정한 모니터에서 두레이 신규 알림이 정상 표시됩니다.",
            deliveredDate: Date(),
            isTest: true
        )
        toastManager.show(item, bypassFilter: true)
    }

    @objc private func replayLatest() {
        guard let latest = watcher.latestNotification else { return }
        unhideBoardIfNeeded()
        var replayed = latest
        if replayed.channelId == nil {
            replayed.channelId = doorayLogWatcher.lookupChannelId(forTitle: replayed.title)
        }
        if replayed.attachment == nil {
            replayed.attachment = toastManager.cachedAttachment(forNotificationId: replayed.id)
        }
        replayed.priority = NotificationClassifier.classify(
            title: replayed.title,
            rawBody: replayed.cleanBody,
            parsedSender: replayed.sender
        )
        if replayed.priority != .mention, let att = replayed.attachment {
            let combined = [att.title ?? "", att.text ?? ""].joined(separator: "\n")
            if NotificationClassifier.containsMentionKeyword(in: combined) {
                replayed.priority = .mention
            }
        }
        toastManager.show(replayed, bypassFilter: true)
        if replayed.attachment == nil && attachmentEnricher.shouldEnrich(replayed) {
            let notifId = replayed.id
            attachmentEnricher.enrich(replayed, bypassAttemptCache: true) { [weak self] att in
                guard let self, let att else { return }
                self.toastManager.applyAttachment(notificationId: notifId, attachment: att)
            }
        }
    }

    @objc private func dismissAllToasts() {
        toastManager.dismissVisible()
    }

    @objc private func toggleHideBoard() {
        guard Preferences.shared.displayStyle == .dedicatedBoard else { return }
        Preferences.shared.isBoardHidden.toggle()
        updateStatusIcon()
        toastManager.ensureBoardVisibleIfNeeded()
        logMessage("[app] isBoardHidden = \(Preferences.shared.isBoardHidden)")
    }

    @objc private func toggleDimStandbyMode() {
        Preferences.shared.dimStandbyMode.toggle()
        toastManager.refreshAppearance()
        logMessage("[app] dimStandbyMode = \(Preferences.shared.dimStandbyMode)")
    }

    @objc private func toggleSyncWithMacOSFocus() {
        Preferences.shared.syncWithMacOSFocus.toggle()
        if !Preferences.shared.syncWithMacOSFocus {
            Preferences.shared.focusSyncOverrideUntil = nil
        } else {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        logMessage("[app] syncWithMacOSFocus = \(Preferences.shared.syncWithMacOSFocus)")
    }

    @objc private func toggleHideFromScreenSharing() {
        Preferences.shared.hideFromScreenSharing.toggle()
        toastManager.refreshSharingType()
        logMessage("[app] hideFromScreenSharing = \(Preferences.shared.hideFromScreenSharing)")
    }

    @objc private func toggleEnableGlobalHotKeys() {
        Preferences.shared.enableGlobalHotKeys.toggle()
        if Preferences.shared.enableGlobalHotKeys {
            hotKeyManager.registerAll()
        } else {
            hotKeyManager.unregisterAll()
        }
        logMessage("[app] enableGlobalHotKeys = \(Preferences.shared.enableGlobalHotKeys)")
    }

    @objc private func toggleUseDeepLinkOnCardClick() {
        Preferences.shared.useDeepLinkOnCardClick.toggle()
        toastManager.refreshAppearance()
        logMessage("[app] useDeepLinkOnCardClick = \(Preferences.shared.useDeepLinkOnCardClick)")
    }

    @objc private func restoreLastDismissedMenu() {
        guard !toastManager.dismissedHistory.isEmpty else { return }
        unhideBoardIfNeeded()
        if let title = toastManager.restoreLastDismissed() {
            updateStatusIcon()
            logMessage("[app] restored last dismissed card '\(title)'")
        }
    }

    @objc private func restoreDismissedMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        unhideBoardIfNeeded()
        if let title = toastManager.restoreDismissed(id: id) {
            updateStatusIcon()
            logMessage("[app] restored dismissed card '\(title)'")
        }
    }

    @objc private func wakeSnoozedFromMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        unhideBoardIfNeeded()
        toastManager.wakeSnoozedGroup(id: id)
    }

    @objc private func wakeAllSnoozedFromMenu() {
        unhideBoardIfNeeded()
        toastManager.wakeAllSnoozedGroups()
    }

    @objc private func jumpToGroupMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        toastManager.activateGroupOrBanner(id: id, optionPressed: optionPressed)
        updateStatusIcon()
    }

    @objc private func selectQuietHours(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = QuietHoursOption(rawValue: raw) else { return }
        Preferences.shared.quietHoursOption = opt
        Preferences.shared.quietHoursOverrideUntil = nil
        handlePauseStateTransition()
        logMessage("[app] quietHours = \(opt.rawValue)")
    }

    @objc private func togglePause() {
        if Preferences.shared.isEffectivelyPaused {
            Preferences.shared.resumeFromPause()
        } else {
            Preferences.shared.isPaused = true
            Preferences.shared.pausedUntil = nil
        }
        handlePauseStateTransition()
        logMessage("[app] isPaused = \(Preferences.shared.isEffectivelyPaused)")
    }

    @objc private func resumePauseMenu() {
        Preferences.shared.resumeFromPause()
        handlePauseStateTransition()
        logMessage("[app] resumed from pause")
    }

    @objc private func toggleManualPauseMenu() {
        if Preferences.shared.isPaused {
            Preferences.shared.isPaused = false
        } else {
            Preferences.shared.isPaused = true
            Preferences.shared.pausedUntil = nil
        }
        handlePauseStateTransition()
        logMessage("[app] manual pause toggled (isPaused=\(Preferences.shared.isPaused))")
    }

    @objc private func snoozeMinutesMenu(_ sender: NSMenuItem) {
        guard let mins = sender.representedObject as? Int, mins > 0 else { return }
        Preferences.shared.snooze(minutes: mins)
        handlePauseStateTransition()
        logMessage("[app] snoozed for \(mins) minute(s)")
    }

    @objc private func togglePlaySoundOnHighPriority() {
        Preferences.shared.playSoundOnHighPriority.toggle()
        logMessage("[app] playSoundOnHighPriority = \(Preferences.shared.playSoundOnHighPriority)")
    }

    @objc private func selectAutoExpire(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let opt = AutoExpireOption(rawValue: raw) else { return }
        Preferences.shared.autoExpireOption = opt
        toastManager.pruneExpiredNotifications()
        logMessage("[app] autoExpireMinutes = \(opt.rawValue)")
    }

    @objc private func toggleKeepHighPriorityOnAutoExpire() {
        Preferences.shared.keepHighPriorityOnAutoExpire.toggle()
        toastManager.pruneExpiredNotifications()
        logMessage("[app] keepHighPriorityOnAutoExpire = \(Preferences.shared.keepHighPriorityOnAutoExpire)")
    }

    @objc private func selectFontScale(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = FontScaleOption(rawValue: raw) else { return }
        Preferences.shared.fontScale = opt
        toastManager.refreshAppearance()
        logMessage("[app] fontScale = \(opt.rawValue)")
    }

    @objc private func selectBackdropOpacity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = BackdropOpacityOption(rawValue: raw) else { return }
        Preferences.shared.backdropOpacity = opt
        toastManager.refreshAppearance()
        logMessage("[app] backdropOpacity = \(opt.rawValue)")
    }

    @objc private func selectFilterMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = FilterMode(rawValue: raw) else { return }
        Preferences.shared.filterMode = mode
        toastManager.applyFilterChanges()
        logMessage("[app] filterMode = \(mode.rawValue)")
    }

    private func resetFilterToAll() {
        Preferences.shared.filterMode = .priorityAll
        toastManager.applyFilterChanges()
        logMessage("[app] filterMode = priorityAll (via board pill)")
    }

    @objc private func toggleChannelMention() {
        Preferences.shared.includeChannelMention.toggle()
        toastManager.reclassifyAllAndRefresh()
        logMessage("[app] includeChannelMention = \(Preferences.shared.includeChannelMention)")
    }

    @objc private func promptMentionKeywords() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "멘션 키워드 설정"
        alert.informativeText = "본인 멘션으로 강조(P1)할 키워드를 쉼표(,)로 구분해 입력하세요.\n비워두면 직접 멘션 감지를 비활성화합니다.\n예: @홍길동, @닉네임, 긴급"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "저장")
        alert.addButton(withTitle: "취소")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        input.stringValue = Preferences.shared.mentionKeywords.joined(separator: ", ")
        input.placeholderString = "예: @홍길동, @닉네임, 긴급"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        if alert.runModal() == .alertFirstButtonReturn {
            let parsed = input.stringValue
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            Preferences.shared.mentionKeywords = parsed
            toastManager.reclassifyAllAndRefresh()
            logMessage("[app] updated mentionKeywords count=\(parsed.count)")
        }
    }

    @objc private func muteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        toastManager.muteRoom(title: title)
        toastManager.relayoutIfNeeded()
    }

    @objc private func unmuteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        Preferences.shared.unmuteTitle(title)
        toastManager.relayoutIfNeeded()
        logMessage("[app] unmuted room '\(title)'")
    }

    @objc private func selectDisplayStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = DisplayStyle(rawValue: raw) else { return }
        Preferences.shared.displayStyle = style
        if style == .dedicatedBoard {
            Preferences.shared.isBoardHidden = false
        }
        toastManager.switchDisplayStyle()
        updateStatusIcon()
        logMessage("[app] displayStyle = \(style.rawValue)")
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        guard let sec = sender.representedObject as? Double else { return }
        Preferences.shared.toastDuration = sec
        logMessage("[app] toastDuration = \(sec)s")
    }

    @objc private func selectPosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pos = ToastPosition(rawValue: raw) else { return }
        Preferences.shared.toastPosition = pos
        toastManager.relayoutIfNeeded()
        logMessage("[app] toastPosition = \(pos.rawValue)")
    }

    @objc private func selectDisplay(_ sender: NSMenuItem) {
        if let info = sender.representedObject as? [String: Any],
           let name = info["name"] as? String {
            let dispId = info["id"] as? UInt32
            applyDisplaySelection(name, displayId: dispId)
            return
        }
        guard let name = sender.representedObject as? String else { return }
        applyDisplaySelection(name, displayId: nil)
    }

    private func applyDisplaySelection(_ name: String, displayId: UInt32? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Preferences.shared.targetDisplayName = trimmed
        Preferences.shared.targetDisplayId = displayId
        toastManager.relayoutIfNeeded()
        logMessage("[app] targetDisplayName = \(trimmed) (id=\(displayId.map(String.init) ?? "none"))")
    }

    @objc private func promptCustomDisplayName() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "대상 모니터 지정"
        alert.informativeText = "알림 보드를 띄울 모니터 이름(또는 일부 문자열)을 입력하세요.\n예: TYPE-C, DELL U2723QE, HP E243i"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "적용")
        alert.addButton(withTitle: "취소")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = Preferences.shared.targetDisplayName
        input.placeholderString = "예: TYPE-C"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        alert.window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 2)
        alert.window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        if alert.runModal() == .alertFirstButtonReturn {
            applyDisplaySelection(input.stringValue, displayId: nil)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

