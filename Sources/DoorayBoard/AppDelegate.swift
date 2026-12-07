import AppKit
import DoorayBoardAdapters
import DoorayBoardCore
import DoorayBoardUI
import Foundation

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settingsStore: UserDefaultsSettingsStore
    private let clock: SystemClock
    private let calendar: SystemCalendar
    private let scheduler: DispatchScheduler
    private let logger: ConsoleLogger
    private let workspace: MacWorkspaceAdapter
    private let deepLinkResolver: DoorayDeepLinkResolver
    private let watcher: UserNotedWatcher
    private let doorayLogWatcher: DoorayLogWatcher
    private let focusWatcher: FocusModeWatcher
    private let attachmentEnricher: DoorayAttachmentEnricher
    private let hotKeyManager: GlobalHotKeyManager
    private let engine: BoardEngine
    private let overlayCoordinator: OverlayCoordinator

    private var statusItem: NSStatusItem?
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
    private var lastFocusActiveLogState = false
    private var lastEffectivePauseState = false

    public init(
        settingsStore: UserDefaultsSettingsStore = UserDefaultsSettingsStore(),
        logger: ConsoleLogger = ConsoleLogger()
    ) {
        let clock = SystemClock()
        let calendar = SystemCalendar()
        let scheduler = DispatchScheduler(queue: .main)
        let workspace = MacWorkspaceAdapter()
        let deepLinkResolver = DoorayDeepLinkResolver()
        let doorayLogWatcher = DoorayLogWatcher(
            clock: clock,
            settingsStore: settingsStore,
            logger: logger
        )
        let watcher = UserNotedWatcher(
            clock: clock,
            logger: logger,
            settingsStore: settingsStore
        )
        let focusWatcher = FocusModeWatcher(clock: clock, logger: logger)
        let attachmentEnricher = DoorayAttachmentEnricher(
            deepLinkResolver: deepLinkResolver,
            clock: clock,
            logger: logger,
            mentionNormalizer: { DoorayTextNormalizer.normalizeMentions($0) },
            isBotLike: { NotificationClassifier.isBotLike(title: $0.title, parsedSender: $0.sender) }
        )
        let engine = BoardEngine(
            clock: clock,
            calendar: calendar,
            settingsStore: settingsStore,
            scheduler: scheduler,
            deepLinkResolver: deepLinkResolver,
            workspace: workspace,
            readSyncWatcher: doorayLogWatcher,
            logger: logger
        )
        let hotKeyManager = GlobalHotKeyManager(
            settingsStore: settingsStore,
            logger: logger,
            isScreenLocked: { engine.snapshot.isScreenLocked }
        )
        let overlayCoordinator = OverlayCoordinator(
            settingsProvider: { settingsStore.load() },
            mentionMatcher: MentionHighlighter(),
            snoozeOptionsProvider: { ContextualSnoozeHelper.options(now: clock.now(), calendar: calendar.calendar) },
            nowProvider: { clock.now() },
            calendar: calendar.calendar,
            onActivationAction: { action in
                switch action {
                case .openDeepLink(let url), .openExternalURL(let url):
                    _ = workspace.openURL(url)
                case .activateMessenger:
                    workspace.activateDoorayMessenger()
                }
            },
            onPlayHighPrioritySound: {
                workspace.playHighPrioritySound()
            }
        )

        self.settingsStore = settingsStore
        self.clock = clock
        self.calendar = calendar
        self.scheduler = scheduler
        self.logger = logger
        self.workspace = workspace
        self.deepLinkResolver = deepLinkResolver
        self.watcher = watcher
        self.doorayLogWatcher = doorayLogWatcher
        self.focusWatcher = focusWatcher
        self.attachmentEnricher = attachmentEnricher
        self.hotKeyManager = hotKeyManager
        self.engine = engine
        self.overlayCoordinator = overlayCoordinator
        super.init()
    }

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

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateStatusIcon()

        let displays = ScreenBridge.descriptors()
        let currentSettings = settingsStore.load()
        if currentSettings.targetDisplayName == nil,
           currentSettings.cliDisplayOverride == nil,
           displays.count > 1,
           let defDisplay = displays.dropFirst().first {
            settingsStore.update { settings in
                settings.targetDisplayName = defDisplay.name
                settings.targetDisplayId = defDisplay.displayId
            }
            logger.log("[app] startup: initialized default secondary display '\(defDisplay.name)'")
        }

        let updatedSettings = settingsStore.load()
        let targetName = updatedSettings.cliDisplayOverride
            ?? updatedSettings.targetDisplayName
            ?? ScreenMatcher.defaultDisplayName(from: displays)
        if let resolved = ScreenMatcher.resolveTargetDisplay(
            named: targetName,
            preferredDisplayId: updatedSettings.effectiveTargetDisplayId,
            in: displays
        ) {
            let rect = NSRect(x: resolved.frame.x, y: resolved.frame.y, width: resolved.frame.width, height: resolved.frame.height)
            let vis = NSRect(x: resolved.visibleFrame.x, y: resolved.visibleFrame.y, width: resolved.visibleFrame.width, height: resolved.visibleFrame.height)
            logger.log("[app] startup: target display '\(resolved.name)' found, frame=\(NSStringFromRect(rect)), visible=\(NSStringFromRect(vis))")
        } else {
            let names = displays.map(\.name).joined(separator: ", ")
            logger.log("[app] startup: target display '\(targetName)' NOT connected. Available: [\(names)]")
        }

        wireEngineAndOverlay()

        if updatedSettings.displayMode == .dedicatedBoard {
            applyEffects([.renderBoard(engine.snapshot)])
        }
        rescheduleSnoozeTimerIfNeeded()
        startAutoExpireTimer()

        let initialLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        watcher.setLowPowerMode(initialLowPower)
        doorayLogWatcher.setLowPowerMode(initialLowPower)
        watcher.start()
        doorayLogWatcher.start()

        focusWatcher.start()
        let initialFocus = focusWatcher.isFocusActive
        settingsStore.update { $0.isMacOSFocusActive = initialFocus }
        lastFocusActiveLogState = initialFocus
        lastEffectivePauseState = settingsStore.load().isEffectivelyPaused(at: clock.now(), calendar: calendar.calendar)

        if settingsStore.load().enableGlobalHotKeys {
            hotKeyManager.registerAll()
        }

        installSystemObservers()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        autoExpireTimer?.invalidate()
        autoExpireTimer = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil

        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let sleepDisplayObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepDisplayObserver) }
        if let wakeDisplayObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeDisplayObserver) }
        if let clockChangeObserver { NotificationCenter.default.removeObserver(clockChangeObserver) }
        if let tzChangeObserver { NotificationCenter.default.removeObserver(tzChangeObserver) }
        if let lockObserver { DistributedNotificationCenter.default().removeObserver(lockObserver) }
        if let unlockObserver { DistributedNotificationCenter.default().removeObserver(unlockObserver) }
        if let sessionResignObserver { NSWorkspace.shared.notificationCenter.removeObserver(sessionResignObserver) }
        if let sessionBecomeObserver { NSWorkspace.shared.notificationCenter.removeObserver(sessionBecomeObserver) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
        if let distObserver { DistributedNotificationCenter.default().removeObserver(distObserver) }
        if let clearObserver { DistributedNotificationCenter.default().removeObserver(clearObserver) }
        if let simulateReadObserver { DistributedNotificationCenter.default().removeObserver(simulateReadObserver) }

        watcher.stop()
        doorayLogWatcher.stop()
        focusWatcher.stop()
        overlayCoordinator.stop()
        hotKeyManager.unregisterAll()
    }

    // MARK: - Wiring

    private func wireEngineAndOverlay() {
        engine.onScheduledEffects = { [weak self] effects in
            DispatchQueue.main.async {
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
        overlayCoordinator.onCardTogglePin = { [weak self] id in
            guard let self else { return }
            self.applyEffects(self.engine.togglePin(cardId: id))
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
        overlayCoordinator.onPromptCustomDisplay = { [weak self] in
            self?.promptCustomDisplayName()
        }
        overlayCoordinator.onOpenSettingsMenu = { [weak self] anchor in
            self?.openBoardSettingsMenu(from: anchor)
        }
        overlayCoordinator.onOpenFullDiskAccess = { [weak self] in
            self?.openFullDiskAccessSettings()
        }
        overlayCoordinator.onTogglePause = { [weak self] in
            self?.togglePause()
        }
        overlayCoordinator.onResetFilterToAll = { [weak self] in
            self?.resetFilterToAll()
        }
        overlayCoordinator.onPauseStateTransition = { [weak self] in
            self?.handlePauseStateTransition()
        }
        overlayCoordinator.onUndoDismissed = { [weak self] in
            self?.restoreLastDismissedMenu()
        }
        overlayCoordinator.onClearAll = { [weak self] in
            self?.dismissAllToasts()
        }

        watcher.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                guard let self else { return }
                switch event {
                case .statusChanged(let status):
                    self.applyEffects(self.engine.updateWatcherStatus(status))
                    self.updateStatusIcon()
                case .notifications(let items):
                    self.applyEffects(self.engine.showBatch(items, bypassFilter: false))
                }
            }
        }

        doorayLogWatcher.onEvent = { [weak self] event in
            DispatchQueue.main.async {
                guard let self else { return }
                switch event {
                case .channelMappingDiscovered(let title, let channelId):
                    let (_, effects) = self.engine.backfillChannelId(title: title, channelId: channelId)
                    self.applyEffects(effects)
                case .channelRead(let channelId, let knownTitles):
                    self.applyEffects(self.engine.markChannelRead(channelId: channelId, knownTitles: knownTitles))
                case .allRead:
                    self.applyEffects(self.engine.markAllRead(includeTest: false))
                }
            }
        }

        focusWatcher.onFocusStateChanged = { [weak self] isActive in
            DispatchQueue.main.async {
                guard let self else { return }
                self.settingsStore.update { settings in
                    settings.isMacOSFocusActive = isActive
                    if !isActive {
                        settings.focusSyncOverrideUntil = nil
                    }
                }
                if self.lastFocusActiveLogState != isActive {
                    self.lastFocusActiveLogState = isActive
                    let syncEnabled = self.settingsStore.load().syncWithMacOSFocus
                    self.logger.log("[app] macOS Focus active=\(isActive) (sync=\(syncEnabled))")
                }
                self.handlePauseStateTransition()
            }
        }

        hotKeyManager.onAction = { [weak self] action in
            DispatchQueue.main.async {
                guard let self, !self.engine.snapshot.isScreenLocked else { return }
                let mode = self.settingsStore.load().displayMode
                switch action {
                case .toggleHideBoard:
                    guard mode == .dedicatedBoard else { return }
                    self.toggleHideBoard()
                case .togglePause:
                    self.togglePause()
                case .clearBoard:
                    self.dismissAllToasts()
                case .undoDismissed:
                    guard mode == .dedicatedBoard else { return }
                    self.restoreLastDismissedMenu()
                case .openTopPriorityRoom:
                    let (activated, effects) = self.engine.openTopPriorityCard(optionPressed: false)
                    if activated {
                        self.applyEffects(effects)
                        self.updateStatusIcon()
                    }
                }
            }
        }
    }

    private func applyEffects(_ effects: [BoardEffect]) {
        guard !effects.isEmpty else { return }
        overlayCoordinator.apply(effects)
        for effect in effects {
            switch effect {
            case .requestAttachmentEnrichment(let notification, let channelId):
                attachmentEnricher.enrich(notification: notification, channelId: channelId) { [weak self] notifId, att in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        let resolvedAtt = att ?? NotificationAttachment(title: nil, text: nil, titleLink: nil, colorHex: nil)
                        let (_, applyAttEffects) = self.engine.applyAttachment(notificationId: notifId, attachment: resolvedAtt)
                        self.applyEffects(applyAttEffects)
                    }
                }
            case .notifyActiveCountChanged, .notifyPromotedToMention:
                updateStatusIcon()
            case .renderBoard, .showBanner, .dismissBanner, .dismissAllBanners, .executeActivation, .playHighPrioritySound, .scheduleNextSnoozeWake:
                break
            }
        }
    }

    // MARK: - System Observers

    private func installSystemObservers() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let settings = self.settingsStore.load()
                let displays = ScreenBridge.descriptors()
                let target = settings.cliDisplayOverride
                    ?? settings.targetDisplayName
                    ?? ScreenMatcher.defaultDisplayName(from: displays)
                if let resolved = ScreenMatcher.resolveTargetDisplay(
                    named: target,
                    preferredDisplayId: settings.effectiveTargetDisplayId,
                    in: displays
                ) {
                    let rect = NSRect(x: resolved.frame.x, y: resolved.frame.y, width: resolved.frame.width, height: resolved.frame.height)
                    self.logger.log("[screen] parameters changed: target '\(resolved.name)' frame=\(NSStringFromRect(rect))")
                } else {
                    self.logger.log("[screen] parameters changed: target '\(target)' disconnected")
                }
                self.overlayCoordinator.relayoutIfNeeded()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logger.log("[app] system woke from sleep; refreshing board and clock")
                self.handleDisplayOrSystemWake()
            }
        }

        sleepDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.watcher.setDisplaySleeping(true)
                self.doorayLogWatcher.setDisplaySleeping(true)
                self.applyEffects(self.engine.setDisplaySleeping(true))
                self.overlayCoordinator.setDisplaySleeping(true)
            }
        }

        wakeDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleDisplayOrSystemWake()
            }
        }

        clockChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handlePauseStateTransition()
                self.applyEffects(self.engine.wakeDueSnoozedCards())
                self.overlayCoordinator.refreshClock()
            }
        }

        tzChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.handlePauseStateTransition()
                self.overlayCoordinator.refreshClock()
            }
        }

        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.overlayCoordinator.setScreenLocked(true)
                self.applyEffects(self.engine.setScreenLocked(true))
            }
        }

        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenUnlocked()
            }
        }

        sessionResignObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.overlayCoordinator.setScreenLocked(true)
                self.applyEffects(self.engine.setScreenLocked(true))
            }
        }

        sessionBecomeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenUnlocked()
            }
        }

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logger.log("[app] accessibility display options changed; refreshing appearance")
                self.overlayCoordinator.refreshAppearance()
            }
        }

        powerObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                self.watcher.setLowPowerMode(isLowPower)
                self.doorayLogWatcher.setLowPowerMode(isLowPower)
                self.overlayCoordinator.refreshAppearance()
                self.logger.log("[app] low power mode = \(isLowPower)")
            }
        }

        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self, weak pressureSource] in
            MainActor.assumeIsolated {
                guard let self, let source = pressureSource else { return }
                let isCritical = source.data.contains(.critical)
                self.attachmentEnricher.purgeCachesOnMemoryPressure(critical: isCritical)
                self.engine.purgeCachesOnMemoryPressure(critical: isCritical)
                self.logger.log("[app] memory pressure handled (critical=\(isCritical))")
            }
        }
        pressureSource.resume()
        self.memoryPressureSource = pressureSource

        distObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppConstants.testNotificationName),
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
            MainActor.assumeIsolated {
                guard let self else { return }
                let settings = self.settingsStore.load()
                let testItem = NotificationClassifier.makeNotification(
                    recId: 0,
                    title: title,
                    subtitle: subtitle,
                    body: body,
                    deliveredDate: self.clock.now(),
                    isTest: true,
                    channelId: channelId,
                    attachment: attachment,
                    rule: settings.mentionRule
                )
                self.logger.log("[cli] received test notification title='\(title)' channelId=\(channelId ?? "nil") prio=\(testItem.priority.logLabel)")
                self.applyEffects(self.engine.show(testItem, bypassFilter: true))
            }
        }

        clearObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppConstants.clearNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logger.log("[cli] received clear command; dismissing all cards")
                self.applyEffects(self.engine.dismissAll())
            }
        }

        simulateReadObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppConstants.simulateReadNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let all = (note.userInfo?["all"] as? Bool) == true
            let channelId = note.userInfo?["channelId"] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                if all {
                    self.logger.log("[cli] simulate-read-all received")
                    self.doorayLogWatcher.recordSimulatedRead(channelId: nil)
                    self.applyEffects(self.engine.markAllRead(includeTest: true))
                } else if let channelId, !channelId.isEmpty {
                    self.logger.log("[cli] simulate-read-channel received channelId=\(channelId)")
                    self.doorayLogWatcher.recordSimulatedRead(channelId: channelId)
                    self.applyEffects(self.engine.markChannelRead(channelId: channelId, knownTitles: []))
                }
            }
        }
    }

    private func handleDisplayOrSystemWake() {
        watcher.setDisplaySleeping(false)
        doorayLogWatcher.setDisplaySleeping(false)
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

    private func handleScreenUnlocked() {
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

    // MARK: - Status Item & Timers

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let settings = settingsStore.load()
        let now = clock.now()
        let cal = calendar.calendar
        let isBoardMode = settings.displayMode == .dedicatedBoard
        let badgeNum = engine.visibleCount
        let watcherStatus = engine.snapshot.watcherStatus

        let symbolName: String
        let tooltip: String
        var countTitle = ""

        if settings.isEffectivelyPaused(at: now, calendar: cal) {
            let onlyQuietOrFocus = !settings.isPaused
                && (settings.pausedUntil.map { $0 <= now } ?? true)
                && (settings.isQuietHoursActive(at: now, calendar: cal) || settings.isFocusSyncPauseActive(at: now))
            symbolName = onlyQuietOrFocus ? "moon.zzz" : "bell.slash"
            let baseText = settings.pauseStatusText(at: now, calendar: cal) ?? "일시정지됨"
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                let countDesc = isBoardMode ? "대화방 \(badgeNum)개" : "미확인 \(badgeNum)건"
                tooltip = "DoorayBoard (\(baseText) · \(countDesc))"
            } else {
                tooltip = "DoorayBoard (\(baseText))"
            }
        } else if watcherStatus.isPermissionDenied {
            symbolName = "exclamationmark.triangle"
            tooltip = "DoorayBoard (전체 디스크 접근 권한 필요)"
        } else if isBoardMode && settings.isBoardHidden {
            symbolName = "eye.slash"
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                tooltip = "DoorayBoard (보드 숨김 · 대기 중 대화방 \(badgeNum)개)"
            } else {
                tooltip = "DoorayBoard (보드 숨김)"
            }
        } else {
            symbolName = "bell.badge"
            if badgeNum > 0 {
                countTitle = " \(badgeNum)"
                let p1Count = engine.visibleHighPriorityCount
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

    private func startAutoExpireTimer() {
        autoExpireTimer?.invalidate()
        autoExpireTickCount = 0
        let timer = Timer(timeInterval: 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.applyEffects(self.engine.pruneExpiredNotifications())
                self.applyEffects(self.engine.wakeDueSnoozedCards())
                let settings = self.settingsStore.load()
                if settings.syncWithMacOSFocus {
                    self.focusWatcher.checkNow()
                }
                let now = self.clock.now()
                let cal = self.calendar.calendar
                if settings.hasExpiredPauseTimer(at: now)
                    || settings.isEffectivelyPaused(at: now, calendar: cal) != self.lastEffectivePauseState {
                    self.handlePauseStateTransition()
                }
                self.autoExpireTickCount += 1
                if self.autoExpireTickCount >= 60 {
                    self.autoExpireTickCount = 0
                    let logPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath)
                    let logger = self.logger
                    DispatchQueue.global(qos: .utility).async {
                        AppLogRotator.rotateIfNeeded(path: logPath, logger: logger)
                    }
                }
            }
        }
        timer.tolerance = 5.0
        RunLoop.main.add(timer, forMode: .common)
        autoExpireTimer = timer
    }

    private func rescheduleSnoozeTimerIfNeeded() {
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        let now = clock.now()
        let cal = calendar.calendar
        let settings = settingsStore.update { s in
            if !s.isPaused {
                if let until = s.pausedUntil, until <= now { s.pausedUntil = nil }
                if let ov = s.quietHoursOverrideUntil, ov <= now { s.quietHoursOverrideUntil = nil }
                if let fov = s.focusSyncOverrideUntil, fov <= now { s.focusSyncOverrideUntil = nil }
            }
        }
        guard !settings.isPaused else { return }

        var candidates: [Date] = []
        if let until = settings.pausedUntil { candidates.append(until) }
        if let ov = settings.quietHoursOverrideUntil { candidates.append(ov) }
        if let fov = settings.focusSyncOverrideUntil { candidates.append(fov) }
        if let nextQuiet = settings.quietHoursOption.nextTransitionDate(after: now, calendar: cal) {
            candidates.append(nextQuiet)
        }
        guard let nextTarget = candidates.min() else { return }

        let remaining = max(1.0, nextTarget.timeIntervalSince(now))
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handlePauseStateTransition()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        snoozeTimer = timer
    }

    private func handlePauseStateTransition() {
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
        lastEffectivePauseState = effectivePaused
        rescheduleSnoozeTimerIfNeeded()
        updateStatusIcon()
        overlayCoordinator.refreshPauseState()
        if expiredAny {
            logger.log("[app] pause/snooze timer transitioned (paused=\(effectivePaused))")
        }
    }

    // MARK: - NSMenuDelegate

    public func menuWillOpen(_ menu: NSMenu) {
        populateMenu(menu)
    }

    private func openBoardSettingsMenu(from anchorView: NSView) {
        let menu = NSMenu()
        populateMenu(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: anchorView)
        (anchorView as? PillActionButton)?.syncHoverFromCursor()
        overlayCoordinator.syncBoardHeaderHover()
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()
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

        let monitorText: String
        if let d = resolvedDisplay {
            monitorText = "모니터: \(d.name) (연결됨 · \(Int(d.frame.width))×\(Int(d.frame.height)))"
        } else {
            monitorText = "모니터: \(targetName) (미연결)"
        }
        let monitorItem = NSMenuItem(title: monitorText, action: nil, keyEquivalent: "")
        monitorItem.isEnabled = false
        menu.addItem(monitorItem)

        let watcherItem = NSMenuItem(title: snapshot.watcherStatus.menuDescription, action: nil, keyEquivalent: "")
        watcherItem.isEnabled = false
        menu.addItem(watcherItem)

        if snapshot.watcherStatus.isPermissionDenied {
            let fdaItem = NSMenuItem(
                title: "전체 디스크 접근 권한 설정 열기",
                action: #selector(openFullDiskAccessSettings),
                keyEquivalent: ""
            )
            fdaItem.target = self
            menu.addItem(fdaItem)
        }

        menu.addItem(.separator())

        let showHints = settings.enableGlobalHotKeys
        let p1Items = engine.activeHighPriorityItems
        if !p1Items.isEmpty {
            let p1Hint = showHints ? " (⌃⌥⌘O)" : ""
            let p1Header = NSMenuItem(title: "⚡ 중요 알림 바로 이동 (\(engine.totalHighPriorityRoomCount))\(p1Hint)", action: nil, keyEquivalent: "")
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
        replayItem.isEnabled = (engine.hasLatestNotification || watcher.latestNotification != nil)
        menu.addItem(replayItem)

        let dismissed = snapshot.dismissedHistory
        if settings.displayMode == .dedicatedBoard, let latestDismissed = dismissed.first {
            let undoHint = showHints ? " (⌃⌥⌘Z)" : ""
            let undoTitle = "↩ 방금 닫은 카드 되돌리기 (\(String(latestDismissed.title.prefix(24))))\(undoHint)"
            let undoItem = NSMenuItem(title: undoTitle, action: #selector(restoreLastDismissedMenu), keyEquivalent: "")
            undoItem.target = self
            menu.addItem(undoItem)

            let historyMenu = NSMenu()
            for entry in dismissed {
                let timeText = BoardFormatters.formatTime(entry.latestDate ?? now, calendar: cal)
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

        let snoozed = snapshot.snoozedCards.sorted { $0.wakeAt < $1.wakeAt }
        if !snoozed.isEmpty {
            let snoozedMenu = NSMenu()
            for entry in snoozed {
                let timeStr = ContextualSnoozeHelper.formatWakeTime(entry.wakeAt, relativeTo: now, calendar: cal)
                let item = NSMenuItem(
                    title: "\(entry.card.title) (\(timeStr) 복귀 · 지금 보기)",
                    action: #selector(wakeSnoozedFromMenu(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.card.id.uuidString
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

        let hasPinned = settings.displayMode == .dedicatedBoard && snapshot.cards.contains(where: \.isPinned)
        let hasUnpinned = settings.displayMode == .dedicatedBoard && snapshot.cards.contains(where: { !$0.isPinned })
        let clearHint = showHints ? " (⌃⌥⌘C)" : ""
        let clearMenuTitle: String
        if hasPinned && hasUnpinned {
            clearMenuTitle = "고정 제외 알림 지우기\(clearHint)"
        } else if hasPinned {
            clearMenuTitle = "고정 포함 알림 지우기\(clearHint)"
        } else {
            clearMenuTitle = "표시 중인 알림 모두 지우기\(clearHint)"
        }
        let dismissAllItem = NSMenuItem(title: clearMenuTitle, action: #selector(dismissAllToasts), keyEquivalent: "")
        dismissAllItem.target = self
        dismissAllItem.isEnabled = (engine.visibleCount > 0)
        menu.addItem(dismissAllItem)

        menu.addItem(.separator())

        if settings.displayMode == .dedicatedBoard {
            let hideHint = showHints ? " (⌃⌥⌘B)" : ""
            let hideTitle = (settings.isBoardHidden ? "👁 보드 다시 보이기" : "보드 일시 숨기기") + hideHint
            let hideItem = NSMenuItem(title: hideTitle, action: #selector(toggleHideBoard), keyEquivalent: "")
            hideItem.target = self
            hideItem.state = settings.isBoardHidden ? .on : .off
            menu.addItem(hideItem)
        }

        // Pause / Snooze submenu
        let pauseMenu = NSMenu()
        if settings.isEffectivelyPaused(at: now, calendar: cal) {
            let isQuietOrFocus = settings.isQuietHoursActive(at: now, calendar: cal) || settings.isFocusSyncPauseActive(at: now)
            let resumeTitle = isQuietOrFocus ? "▶ 1시간 동안 알림 재개" : "▶ 지금 재개"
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
        manualPauseItem.state = settings.isPaused ? .on : .off
        pauseMenu.addItem(manualPauseItem)

        pauseMenu.addItem(.separator())
        let quietMenu = NSMenu()
        for opt in QuietHoursOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectQuietHours(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (settings.quietHoursOption == opt) ? .on : .off
            quietMenu.addItem(item)
        }
        let quietRootTitle = settings.quietHoursOption == .off
            ? "방해 금지 스케줄"
            : "방해 금지 스케줄 (\(settings.quietHoursOption.displayTitle))"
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
        focusSyncItem.state = settings.syncWithMacOSFocus ? .on : .off
        pauseMenu.addItem(focusSyncItem)

        let pauseTitle: String
        if let text = settings.pauseStatusText(at: now, calendar: cal) {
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
            item.state = (settings.filterMode == mode) ? .on : .off
            filterMenu.addItem(item)
        }
        filterMenu.addItem(.separator())
        let channelMentionItem = NSMenuItem(
            title: "@Channel / @All도 멘션 포함",
            action: #selector(toggleChannelMention),
            keyEquivalent: ""
        )
        channelMentionItem.target = self
        channelMentionItem.state = settings.includeChannelMention ? .on : .off
        filterMenu.addItem(channelMentionItem)

        let keywords = settings.mentionKeywords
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
        soundItem.state = settings.playSoundOnHighPriority ? .on : .off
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
            item.state = (settings.autoExpireOption == opt) ? .on : .off
            expireMenu.addItem(item)
        }
        expireMenu.addItem(.separator())
        let keepP1Item = NSMenuItem(
            title: "P1 (@멘션 · DM)은 자동 정리 제외",
            action: #selector(toggleKeepHighPriorityOnAutoExpire),
            keyEquivalent: ""
        )
        keepP1Item.target = self
        keepP1Item.state = settings.keepHighPriorityOnAutoExpire ? .on : .off
        expireMenu.addItem(keepP1Item)
        let expireRootTitle = settings.autoExpireOption == .off
            ? "오래된 알림 자동 정리"
            : "오래된 알림 자동 정리 (\(settings.autoExpireOption.displayTitle))"
        let expireRoot = NSMenuItem(title: expireRootTitle, action: nil, keyEquivalent: "")
        expireRoot.submenu = expireMenu
        menu.addItem(expireRoot)

        // Hidden channels submenu
        let muteMenu = NSMenu()
        let mutedList = Array(settings.hiddenChannelTitles).sorted()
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
        let unmutedRecent = engine.recentTitles.filter { !settings.hiddenChannelTitles.contains($0) }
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
        for style in DisplayMode.allCases {
            let item = NSMenuItem(title: style.displayTitle, action: #selector(selectDisplayStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = (settings.displayMode == style) ? .on : .off
            styleMenu.addItem(item)
        }
        let styleRoot = NSMenuItem(title: "표시 방식", action: nil, keyEquivalent: "")
        styleRoot.submenu = styleMenu
        menu.addItem(styleRoot)

        // Font scale submenu
        let fontMenu = NSMenu()
        for opt in FontScaleOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectFontScale(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (settings.fontScale == opt) ? .on : .off
            fontMenu.addItem(item)
        }
        let fontRoot = NSMenuItem(title: "보드 글자 크기", action: nil, keyEquivalent: "")
        fontRoot.submenu = fontMenu
        fontRoot.isEnabled = (settings.displayMode == .dedicatedBoard)
        menu.addItem(fontRoot)

        // Backdrop opacity submenu
        let opacityMenu = NSMenu()
        for opt in BackdropOpacityOption.allCases {
            let item = NSMenuItem(title: opt.displayTitle, action: #selector(selectBackdropOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = opt.rawValue
            item.state = (settings.backdropOpacity == opt) ? .on : .off
            opacityMenu.addItem(item)
        }
        let opacityRoot = NSMenuItem(title: "보드 배경 투명도", action: nil, keyEquivalent: "")
        opacityRoot.submenu = opacityMenu
        opacityRoot.isEnabled = (settings.displayMode == .dedicatedBoard)
        menu.addItem(opacityRoot)

        let dimStandbyItem = NSMenuItem(
            title: "대기 화면 어둡게 (눈부심 방지)",
            action: #selector(toggleDimStandbyMode),
            keyEquivalent: ""
        )
        dimStandbyItem.target = self
        dimStandbyItem.state = settings.dimStandbyMode ? .on : .off
        dimStandbyItem.isEnabled = (settings.displayMode == .dedicatedBoard)
        menu.addItem(dimStandbyItem)

        let sharePrivacyItem = NSMenuItem(
            title: "화면 공유·녹화에서 보드 숨기기",
            action: #selector(toggleHideFromScreenSharing),
            keyEquivalent: ""
        )
        sharePrivacyItem.target = self
        sharePrivacyItem.state = settings.hideFromScreenSharing ? .on : .off
        menu.addItem(sharePrivacyItem)

        let hotKeyItem = NSMenuItem(
            title: "글로벌 단축키 사용 (⌃⌥⌘B/P/C/Z/O)",
            action: #selector(toggleEnableGlobalHotKeys),
            keyEquivalent: ""
        )
        hotKeyItem.target = self
        hotKeyItem.state = settings.enableGlobalHotKeys ? .on : .off
        menu.addItem(hotKeyItem)

        let deepLinkClickItem = NSMenuItem(
            title: "카드 클릭 시 대화방 딥링크 이동 (재로딩 발생)",
            action: #selector(toggleUseDeepLinkOnCardClick),
            keyEquivalent: ""
        )
        deepLinkClickItem.target = self
        deepLinkClickItem.state = settings.useDeepLinkOnCardClick ? .on : .off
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
            item.state = (settings.toastDuration == sec) ? .on : .off
            durationMenu.addItem(item)
        }
        let durationRoot = NSMenuItem(title: "표시 시간 (배너 전용)", action: nil, keyEquivalent: "")
        durationRoot.submenu = durationMenu
        durationRoot.isEnabled = (settings.displayMode == .banner)
        menu.addItem(durationRoot)

        // Position submenu (banner mode only)
        let posMenu = NSMenu()
        for pos in BannerPosition.allCases {
            let item = NSMenuItem(title: pos.displayTitle, action: #selector(selectPosition(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pos.rawValue
            item.state = (settings.bannerPosition == pos) ? .on : .off
            posMenu.addItem(item)
        }
        let posRoot = NSMenuItem(title: "배너 표시 위치", action: nil, keyEquivalent: "")
        posRoot.submenu = posMenu
        posRoot.isEnabled = (settings.displayMode == .banner)
        menu.addItem(posRoot)

        // Target display submenu
        let screenMenu = NSMenu()
        let resolvedId = resolvedDisplay?.displayId
        for display in displays {
            let w = Int(display.frame.width)
            let h = Int(display.frame.height)
            let mainTag = display.isPrimary ? " · 주 모니터" : ""
            let item = NSMenuItem(
                title: "\(display.name) (\(w)×\(h)\(mainTag))",
                action: #selector(selectDisplay(_:)),
                keyEquivalent: ""
            )
            item.target = self
            let payload: [String: Any] = ["name": display.name, "id": display.displayId]
            item.representedObject = payload
            let isMatched: Bool = resolvedId.map { $0 == display.displayId } ?? (display.name == resolvedDisplay?.name)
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

    // MARK: - Menu Actions

    @objc private func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            _ = workspace.openURL(url)
        }
    }

    private func unhideBoardIfNeeded() {
        let settings = settingsStore.load()
        if settings.displayMode == .dedicatedBoard && settings.isBoardHidden {
            applyEffects(engine.setBoardHidden(false))
            updateStatusIcon()
        }
    }

    @objc private func sendTestToast() {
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

    @objc private func replayLatest() {
        let effects = engine.replayLatest()
        if !effects.isEmpty {
            applyEffects(effects)
            return
        }
        if let fallback = watcher.latestNotification {
            let current = settingsStore.load()
            if current.displayMode == .dedicatedBoard && current.isBoardHidden {
                applyEffects(engine.setBoardHidden(false))
            }
            applyEffects(engine.show(fallback, bypassFilter: true))
        }
    }

    @objc private func dismissAllToasts() {
        applyEffects(engine.dismissVisible())
    }

    @objc private func toggleHideBoard() {
        let current = settingsStore.load()
        guard current.displayMode == .dedicatedBoard else { return }
        let nextHidden = !current.isBoardHidden
        applyEffects(engine.setBoardHidden(nextHidden))
        updateStatusIcon()
        logger.log("[app] isBoardHidden = \(nextHidden)")
    }

    @objc private func toggleDimStandbyMode() {
        let updated = settingsStore.update { $0.dimStandbyMode.toggle() }
        overlayCoordinator.refreshAppearance()
        logger.log("[app] dimStandbyMode = \(updated.dimStandbyMode)")
    }

    @objc private func toggleSyncWithMacOSFocus() {
        let updated = settingsStore.update { settings in
            settings.syncWithMacOSFocus.toggle()
            if !settings.syncWithMacOSFocus {
                settings.focusSyncOverrideUntil = nil
            }
        }
        if updated.syncWithMacOSFocus {
            focusWatcher.checkNow()
        }
        handlePauseStateTransition()
        logger.log("[app] syncWithMacOSFocus = \(updated.syncWithMacOSFocus)")
    }

    @objc private func toggleHideFromScreenSharing() {
        let updated = settingsStore.update { $0.hideFromScreenSharing.toggle() }
        overlayCoordinator.refreshSharingType()
        logger.log("[app] hideFromScreenSharing = \(updated.hideFromScreenSharing)")
    }

    @objc private func toggleEnableGlobalHotKeys() {
        let updated = settingsStore.update { $0.enableGlobalHotKeys.toggle() }
        if updated.enableGlobalHotKeys {
            hotKeyManager.registerAll()
        } else {
            hotKeyManager.unregisterAll()
        }
        logger.log("[app] enableGlobalHotKeys = \(updated.enableGlobalHotKeys)")
    }

    @objc private func toggleUseDeepLinkOnCardClick() {
        let updated = settingsStore.update { $0.useDeepLinkOnCardClick.toggle() }
        overlayCoordinator.refreshAppearance()
        logger.log("[app] useDeepLinkOnCardClick = \(updated.useDeepLinkOnCardClick)")
    }

    @objc private func restoreLastDismissedMenu() {
        guard !engine.snapshot.dismissedHistory.isEmpty else { return }
        unhideBoardIfNeeded()
        let (title, effects) = engine.restoreLastDismissed()
        applyEffects(effects)
        if let title {
            updateStatusIcon()
            logger.log("[app] restored last dismissed card '\(title)'")
        }
    }

    @objc private func restoreDismissedMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        unhideBoardIfNeeded()
        let (title, effects) = engine.restoreDismissed(cardId: id)
        applyEffects(effects)
        if let title {
            updateStatusIcon()
            logger.log("[app] restored dismissed card '\(title)'")
        }
    }

    @objc private func wakeSnoozedFromMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        unhideBoardIfNeeded()
        applyEffects(engine.wakeSnoozedCard(cardId: id))
    }

    @objc private func wakeAllSnoozedFromMenu() {
        unhideBoardIfNeeded()
        applyEffects(engine.wakeAllSnoozedCards())
    }

    @objc private func jumpToGroupMenu(_ sender: NSMenuItem) {
        guard let uuidStr = sender.representedObject as? String,
              let id = UUID(uuidString: uuidStr) else { return }
        let optionPressed = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        applyEffects(engine.activateCard(cardId: id, optionPressed: optionPressed))
        updateStatusIcon()
    }

    @objc private func selectQuietHours(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = QuietHoursOption(rawValue: raw) else { return }
        settingsStore.update { settings in
            settings.quietHoursOption = opt
            settings.quietHoursOverrideUntil = nil
        }
        handlePauseStateTransition()
        logger.log("[app] quietHours = \(opt.rawValue)")
    }

    @objc private func togglePause() {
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
        logger.log("[app] isPaused = \(updated.isEffectivelyPaused(at: now, calendar: cal))")
    }

    @objc private func resumePauseMenu() {
        let now = clock.now()
        let cal = calendar.calendar
        settingsStore.update { settings in
            settings.resumeFromPause(at: now, calendar: cal)
        }
        handlePauseStateTransition()
        logger.log("[app] resumed from pause")
    }

    @objc private func toggleManualPauseMenu() {
        let updated = settingsStore.update { settings in
            if settings.isPaused {
                settings.isPaused = false
            } else {
                settings.isPaused = true
                settings.pausedUntil = nil
            }
        }
        handlePauseStateTransition()
        logger.log("[app] manual pause toggled (isPaused=\(updated.isPaused))")
    }

    @objc private func snoozeMinutesMenu(_ sender: NSMenuItem) {
        guard let mins = sender.representedObject as? Int, mins > 0 else { return }
        let now = clock.now()
        settingsStore.update { settings in
            settings.isPaused = false
            settings.pausedUntil = now.addingTimeInterval(TimeInterval(mins * 60))
        }
        handlePauseStateTransition()
        logger.log("[app] snoozed for \(mins) minute(s)")
    }

    @objc private func togglePlaySoundOnHighPriority() {
        let updated = settingsStore.update { $0.playSoundOnHighPriority.toggle() }
        logger.log("[app] playSoundOnHighPriority = \(updated.playSoundOnHighPriority)")
    }

    @objc private func selectAutoExpire(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
              let opt = AutoExpireOption(rawValue: raw) else { return }
        settingsStore.update { $0.autoExpireOption = opt }
        applyEffects(engine.pruneExpiredNotifications())
        logger.log("[app] autoExpireMinutes = \(opt.rawValue)")
    }

    @objc private func toggleKeepHighPriorityOnAutoExpire() {
        let updated = settingsStore.update { $0.keepHighPriorityOnAutoExpire.toggle() }
        applyEffects(engine.pruneExpiredNotifications())
        logger.log("[app] keepHighPriorityOnAutoExpire = \(updated.keepHighPriorityOnAutoExpire)")
    }

    @objc private func selectFontScale(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = FontScaleOption(rawValue: raw) else { return }
        settingsStore.update { $0.fontScale = opt }
        overlayCoordinator.refreshAppearance()
        logger.log("[app] fontScale = \(opt.rawValue)")
    }

    @objc private func selectBackdropOpacity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let opt = BackdropOpacityOption(rawValue: raw) else { return }
        settingsStore.update { $0.backdropOpacity = opt }
        overlayCoordinator.refreshAppearance()
        logger.log("[app] backdropOpacity = \(opt.rawValue)")
    }

    @objc private func selectFilterMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = FilterMode(rawValue: raw) else { return }
        settingsStore.update { $0.filterMode = mode }
        applyEffects(engine.applyFilterChanges())
        logger.log("[app] filterMode = \(mode.rawValue)")
    }

    private func resetFilterToAll() {
        settingsStore.update { $0.filterMode = .priorityAll }
        applyEffects(engine.applyFilterChanges())
        logger.log("[app] filterMode = priorityAll (via board pill)")
    }

    @objc private func toggleChannelMention() {
        let updated = settingsStore.update { $0.includeChannelMention.toggle() }
        applyEffects(engine.reclassifyAll())
        logger.log("[app] includeChannelMention = \(updated.includeChannelMention)")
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
        input.stringValue = settingsStore.load().mentionKeywords.joined(separator: ", ")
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
            settingsStore.update { $0.mentionKeywords = parsed }
            applyEffects(engine.reclassifyAll())
            logger.log("[app] updated mentionKeywords count=\(parsed.count)")
        }
    }

    @objc private func muteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        applyEffects(engine.hideChannel(title: title))
        overlayCoordinator.relayoutIfNeeded()
    }

    @objc private func unmuteRoomMenu(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String else { return }
        settingsStore.update { _ = $0.hiddenChannelTitles.remove(title) }
        overlayCoordinator.relayoutIfNeeded()
        logger.log("[app] unmuted room '\(title)'")
    }

    @objc private func selectDisplayStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = DisplayMode(rawValue: raw) else { return }
        applyEffects(engine.setDisplayMode(mode))
        updateStatusIcon()
        logger.log("[app] displayStyle = \(mode.rawValue)")
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        guard let sec = sender.representedObject as? Double else { return }
        settingsStore.update { $0.toastDuration = sec }
        overlayCoordinator.refreshAppearance()
        logger.log("[app] toastDuration = \(sec)s")
    }

    @objc private func selectPosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pos = BannerPosition(rawValue: raw) else { return }
        settingsStore.update { $0.bannerPosition = pos }
        overlayCoordinator.refreshAppearance()
        logger.log("[app] toastPosition = \(pos.rawValue)")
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
        settingsStore.update { settings in
            settings.targetDisplayName = trimmed
            settings.targetDisplayId = displayId
            settings.cliDisplayOverride = nil
        }
        overlayCoordinator.relayoutIfNeeded()
        logger.log("[app] targetDisplayName = \(trimmed) (id=\(displayId.map(String.init) ?? "none"))")
    }

    @objc private func promptCustomDisplayName() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "대상 모니터 지정"
        alert.informativeText = "알림 보드를 띄울 모니터 이름(또는 일부 문자열)을 입력하세요.\n예: TYPE-C, DELL U2723QE, HP E243i"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "적용")
        alert.addButton(withTitle: "취소")

        let displays = ScreenBridge.descriptors()
        let currentTarget = settingsStore.load().targetDisplayName
            ?? ScreenMatcher.defaultDisplayName(from: displays)
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = currentTarget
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
