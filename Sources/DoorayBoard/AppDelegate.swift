import AppKit
import CoreGraphics
import DoorayBoardAdapters
import DoorayBoardCore
import DoorayBoardUI
import Foundation

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let settingsStore: UserDefaultsSettingsStore
    let clock: any ClockPort
    let calendar: SystemCalendar
    let scheduler: DispatchScheduler
    let logger: ConsoleLogger
    let workspace: any WorkspacePort
    let deepLinkResolver: DoorayDeepLinkResolver
    let watcher: UserNotedWatcher
    let doorayLogWatcher: DoorayLogWatcher
    let focusWatcher: FocusModeWatcher
    let attachmentEnricher: DoorayAttachmentEnricher
    let threadReplyWatcher: DoorayThreadReplyWatcher
    let loginItemManager: any LoginItemPort
    let updater: any AppUpdaterPort
    let hotKeyManager: GlobalHotKeyManager
    let engine: BoardEngine
    let overlayCoordinator: OverlayCoordinator
    let sessionCoordinator: AppSessionCoordinator

    var statusItem: NSStatusItem?
    var quickControlPanel: QuickControlPanel?
    var settingsWindowController: SettingsWindowController?
    var deferredControlRefreshMask: Bool?
    var isPresentingManualUpdateResult = false
    var isPresentingUpdateRestart = false
    var lastStatusIconViewState: StatusIconViewState?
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
    private var activeAppObserver: NSObjectProtocol?
    private var activeSpaceObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var powerObserver: NSObjectProtocol?
    private var thermalObserver: NSObjectProtocol?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var distObserver: NSObjectProtocol?
    private var clearObserver: NSObjectProtocol?
    private var simulateReadObserver: NSObjectProtocol?
    private var remoteControlObserver: NSObjectProtocol?
    private var snoozeTimer: Timer?
    private let maintenanceTimer = MaintenanceTimer()
    private var updateCheckTimer: Timer?
    private var initialUpdateCheckWorkItem: DispatchWorkItem?

    public convenience init(
        settingsStore: UserDefaultsSettingsStore = UserDefaultsSettingsStore(),
        logger: ConsoleLogger = ConsoleLogger()
    ) {
        self.init(settingsStore: settingsStore, logger: logger, updater: GitHubReleaseUpdater(logger: logger))
    }

    init(
        settingsStore: UserDefaultsSettingsStore,
        logger: ConsoleLogger,
        updater: any AppUpdaterPort,
        clock: any ClockPort = SystemClock(),
        displaysProvider: (@MainActor () -> [DisplayDescriptor])? = nil,
        workspace: any WorkspacePort = MacWorkspaceAdapter(),
        loginItemManager: any LoginItemPort = ServiceManagementLoginItemManager(),
        summarizer: (any MessageSummarizerPort)? = nil
    ) {
        let readClock = ReadClock(clock: clock)
        let calendar = SystemCalendar()
        let scheduler = DispatchScheduler(queue: .main)
        let deepLinkResolver = DoorayDeepLinkResolver()
        let attachmentEnricher = DoorayAttachmentEnricher(
            deepLinkResolver: deepLinkResolver,
            clock: clock,
            logger: logger,
            mentionNormalizer: { DoorayTextNormalizer.normalizeMentions($0) },
            isBotLike: { NotificationClassifier.isBotLike(title: $0.title, parsedSender: $0.sender, rawBody: $0.cleanBody, isThread: $0.isThread) }
        )
        let watcher = UserNotedWatcher(
            clock: clock,
            logger: logger,
            settingsStore: settingsStore,
            apiHostProvider: { deepLinkResolver.apiHost },
            accountGenerationProvider: { attachmentEnricher.observedAccountGeneration }
        )
        let focusWatcher = FocusModeWatcher(clock: clock, logger: logger)
        let doorayLogWatcher = DoorayLogWatcher(
            clock: clock,
            readClock: readClock,
            settingsStore: settingsStore,
            logger: logger,
            apiHostProvider: { deepLinkResolver.apiHost },
            accountScopeProvider: { attachmentEnricher.observedLogAccount(forHost: $0) }
        )
        let notificationContext = MessengerNotificationContext()
        let pairing = DeliveryPairing(clock: clock, logger: logger)
        let threadReplyWatcher = DoorayThreadReplyWatcher(
            logsFetcher: attachmentEnricher,
            settingsStore: settingsStore,
            memberIdProvider: {
                DoorayMemberID.resolve(
                    configured: settingsStore.load().doorayMemberId, lookup: doorayLogWatcher.lookupChannelId(forTitle:)
                )
            },
            activeChannelIdProvider: { doorayLogWatcher.activeChannelId },
            clock: clock,
            readClock: readClock,
            calendar: calendar,
            logger: logger,
            eventStream: attachmentEnricher.makeThreadEventStream(),
            apiHostProvider: { deepLinkResolver.apiHost },
            accountGenerationProvider: { attachmentEnricher.observedAccountGeneration },
            notificationContext: notificationContext, pairing: pairing,
            matchesObservedViewer: { attachmentEnricher.matchesObservedThreadViewer(host: $0, memberId: $1) }
        )
        doorayLogWatcher.onThreadCandidates = { [weak threadReplyWatcher] ids, tenantHost in
            threadReplyWatcher?.seedThreadCandidates(ids, tenantHost: tenantHost)
        }
        doorayLogWatcher.onSeededTransitions = { [weak threadReplyWatcher] transitions, activeChannelId in
            threadReplyWatcher?.seedRecentTransitions(transitions, activeChannelId: activeChannelId)
        }
        let roomReadSynchronizer = RoomReadSynchronizer(
            fetcher: attachmentEnricher, clock: clock, logger: logger, directoryWatcher: doorayLogWatcher,
            notificationContext: notificationContext, pairing: pairing, calendar: calendar,
            accountGenerationProvider: { attachmentEnricher.confirmedRoomAccountGeneration(forHost: $0) },
            readClockGeneration: { doorayLogWatcher.captureReadClockGeneration() }
        ) { [weak doorayLogWatcher] rooms, update, tenantHost, accountGeneration, clockGeneration, isCurrent, published in
            guard let doorayLogWatcher else { published(.rejected); return }
            doorayLogWatcher.recordServerRooms(
                rooms, tenantHost: tenantHost, accountGeneration: accountGeneration, update: update,
                isCurrent: isCurrent, originatingClockGeneration: clockGeneration, published: published
            )
        }
        threadReplyWatcher.onRoomSyncSignal = { signal, tenantHost, socketMemberId in
            let generation: UInt64?
            switch signal {
            case .connected, .message:
                generation = socketMemberId.flatMap {
                    attachmentEnricher.confirmedRoomAccountGeneration(forHost: tenantHost, memberId: $0)
                }
            case .disconnected, .read, .renamed, .settingsChanged:
                generation = nil
            }
            roomReadSynchronizer.handle(signal, tenantHost: tenantHost, connectedAccountGeneration: generation)
        }
        roomReadSynchronizer.onThreadCandidates = { [weak threadReplyWatcher] ids, tenantHost in
            threadReplyWatcher?.seedThreadCandidates(ids, tenantHost: tenantHost)
        }
        let engine = BoardEngine(
            clock: clock,
            calendar: calendar,
            settingsStore: settingsStore,
            scheduler: scheduler,
            deepLinkResolver: deepLinkResolver,
            workspace: workspace,
            readSyncWatcher: doorayLogWatcher,
            activationAccountGeneration: { attachmentEnricher.confirmedRoomAccountGeneration(forHost: $0) },
            accountMemberId: { attachmentEnricher.confirmedMemberId(forHost: $0) },
            logger: logger
        )
        roomReadSynchronizer.retainedMessages = { [weak engine] in
            engine?.retainedMessageSequences(tenantHost: $0, accountGeneration: $1) ?? [:]
        }
        doorayLogWatcher.isConfirmedThread = { [weak threadReplyWatcher, weak engine] channelId, tenantHost, generation in
            // The watcher may already have dropped tracking. Neither lookup holds the log watcher's map lock.
            threadReplyWatcher?.isConfirmedThread(channelId: channelId, tenantHost: tenantHost) == true
                || engine?.hasRetainedVerifiedThread(channelId: channelId, tenantHost: tenantHost,
                                                     accountGeneration: generation) == true
        }
        threadReplyWatcher.needsInitialThreadRead = { id, seq, host, generation in
            engine.needsInitialThreadRead(channelId: id, through: seq, tenantHost: host, accountGeneration: generation)
        }
        let hotKeyManager = GlobalHotKeyManager(
            settingsStore: settingsStore,
            logger: logger,
            isScreenLocked: { engine.snapshot.isScreenLocked }
        )
        let overlayCoordinator = OverlayCoordinator(
            displaysProvider: displaysProvider,
            settingsProvider: { settingsStore.load() },
            mentionMatcher: MentionHighlighter(),
            snoozeOptionsProvider: { ContextualSnoozeHelper.options(now: clock.now(), calendar: calendar.calendar) },
            nowProvider: { clock.now() },
            calendar: calendar.calendar,
            onPlayHighPrioritySound: {
                workspace.playHighPrioritySound(named: settingsStore.load().alertSoundName)
            }
        )
        let sessionCoordinator = AppSessionCoordinator(
            settingsStore: settingsStore,
            clock: clock,
            calendar: calendar,
            logger: logger,
            workspace: workspace,
            watcher: watcher,
            doorayLogWatcher: doorayLogWatcher,
            focusWatcher: focusWatcher,
            attachmentEnricher: attachmentEnricher,
            threadReplyWatcher: threadReplyWatcher,
            roomFeed: roomReadSynchronizer,
            deliveryPairing: pairing,
            summarizer: summarizer ?? AppleIntelligenceSummarizer(logger: logger),
            loginItemManager: loginItemManager,
            updater: updater,
            hotKeyManager: hotKeyManager,
            engine: engine,
            overlayCoordinator: overlayCoordinator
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
        self.threadReplyWatcher = threadReplyWatcher
        self.loginItemManager = loginItemManager
        self.updater = updater
        self.hotKeyManager = hotKeyManager
        self.engine = engine
        self.overlayCoordinator = overlayCoordinator
        self.sessionCoordinator = sessionCoordinator
        super.init()
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "세부 설정…", action: #selector(openSettingsWindow), keyEquivalent: ",")
        appMenu.addItem(.separator())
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

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "윈도우")
        windowMenu.addItem(withTitle: "창 닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        BannerVoiceOverNavigation.didBecomeActive(overlayCoordinator)
        refreshControlSurfacesIfVisible()
    }

    public func applicationDidResignActive(_ notification: Notification) {
        overlayCoordinator.endBannerNavigation()
    }

    func handleScreenLocked() {
        quickControlPanel?.dismiss()
        sessionCoordinator.handleScreenLocked()
    }

    static func isSessionLocked(_ properties: [String: Any]?) -> Bool {
        guard let properties else { return true }
        // Quartz omits this field when the session is unlocked.
        return properties["CGSSessionScreenIsLocked"] as? Bool == true
            || properties[kCGSessionOnConsoleKey] as? Bool == false
    }

    private func handleSessionUnlockIfEligible() {
        guard !Self.isSessionLocked(CGSessionCopyCurrentDictionary() as? [String: Any]) else { return }
        sessionCoordinator.handleScreenUnlocked()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        logger.setMemoryMonitoring(true)
        NSApp.setActivationPolicy(.accessory)
        installMainMenu()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item
        updateStatusIcon()

        let displays = ScreenBridge.descriptors()
        let currentSettings = settingsStore.load()
        if currentSettings.targetDisplayName == nil,
           currentSettings.cliDisplayOverride == nil,
           displays.count > 1,
           let defDisplay = ScreenMatcher.defaultDisplay(from: displays) {
            settingsStore.update { settings in
                settings.targetDisplayName = defDisplay.name
                settings.targetDisplayId = defDisplay.displayId
                settings.targetDisplayUUID = defDisplay.uuid
            }
            logger.log("screen", "defaultSelected", fields: ["displayId": .number(defDisplay.displayId)])
        }

        sessionCoordinator.syncTargetDisplayIdentity(with: displays)
        if let resolved = ScreenMatcher.resolveTargetDisplay(for: settingsStore.load(), in: displays) {
            logger.log("screen", "resolved", fields: [
                "displayId": .number(resolved.displayId), "width": .number(Int(resolved.frame.width)),
                "height": .number(Int(resolved.frame.height)),
            ])
        } else {
            logger.log("screen", "unavailable", level: .warning, fields: ["displayCount": .number(displays.count)])
        }

        sessionCoordinator.onStatusIconNeedsUpdate = { [weak self] in
            self?.updateStatusIcon()
        }
        sessionCoordinator.onOpeningDestinationsNeedUpdate = { [weak self] in
            self?.quickControlPanel?.refreshShortcutOpenings()
        }
        sessionCoordinator.onRescheduleSnoozeTimer = { [weak self] in
            self?.rescheduleSnoozeTimerIfNeeded()
        }
        sessionCoordinator.onMaintenanceScheduleNeedsUpdate = { [weak self] in
            self?.scheduleMaintenanceTimer()
        }
        sessionCoordinator.onOpenSettingsMenu = { [weak self] anchor in
            self?.openBoardSettingsMenu(from: anchor)
        }
        sessionCoordinator.onPromptCustomDisplay = { [weak self] in
            self?.promptCustomDisplayName()
        }
        sessionCoordinator.onUpdateStatusChanged = { [weak self] _ in
            self?.updateStatusIcon()
        }
        sessionCoordinator.onPausedCatchUpAvailable = { [weak self] count in
            self?.overlayCoordinator.showCatchUpToast(count: count)
        }
        sessionCoordinator.wire()
        installSystemObservers()
        sessionCoordinator.initializeFocusState()
        sessionCoordinator.initializeScreenPresentation(
            isScreenLocked: Self.isSessionLocked(CGSessionCopyCurrentDictionary() as? [String: Any])
        )
        sessionCoordinator.prewarmSummarizerIfEligible()
        rescheduleSnoozeTimerIfNeeded()
        scheduleMaintenanceTimer()

        let initialLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        watcher.setLowPowerMode(initialLowPower)
        doorayLogWatcher.setLowPowerMode(initialLowPower)
        threadReplyWatcher.setLowPowerMode(initialLowPower)
        watcher.start()
        doorayLogWatcher.start()
        threadReplyWatcher.start()

        if settingsStore.load().enableGlobalHotKeys {
            hotKeyManager.registerAll()
        }

        startPassiveUpdateChecks()
    }

    public func applicationWillTerminate(_ notification: Notification) {
        logger.setMemoryMonitoring(false)
        snoozeTimer?.invalidate()
        snoozeTimer = nil
        maintenanceTimer.cancel()
        updateCheckTimer?.invalidate()
        updateCheckTimer = nil
        initialUpdateCheckWorkItem?.cancel()
        initialUpdateCheckWorkItem = nil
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
        if let activeAppObserver { NSWorkspace.shared.notificationCenter.removeObserver(activeAppObserver) }
        if let activeSpaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(activeSpaceObserver) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
        if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) }
        if let distObserver { DistributedNotificationCenter.default().removeObserver(distObserver) }
        if let clearObserver { DistributedNotificationCenter.default().removeObserver(clearObserver) }
        if let simulateReadObserver { DistributedNotificationCenter.default().removeObserver(simulateReadObserver) }
        if let remoteControlObserver { DistributedNotificationCenter.default().removeObserver(remoteControlObserver) }

        quickControlPanel?.dismiss()
        settingsWindowController?.close()
        watcher.stop()
        doorayLogWatcher.stop()
        threadReplyWatcher.stop()
        focusWatcher.stop()
        overlayCoordinator.stop()
        hotKeyManager.unregisterAll()
        logger.log("app", "stopped")
        logger.flush()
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
                let displays = ScreenBridge.descriptors()
                self.sessionCoordinator.syncTargetDisplayIdentity(with: displays)
                if let resolved = ScreenMatcher.resolveTargetDisplay(for: self.settingsStore.load(), in: displays) {
                    self.logger.log("screen", "changed", fields: [
                        "displayId": .number(resolved.displayId), "width": .number(Int(resolved.frame.width)),
                        "height": .number(Int(resolved.frame.height)),
                    ])
                } else {
                    self.logger.log("screen", "disconnected", level: .warning)
                }
                self.overlayCoordinator.relayoutIfNeeded()
                self.refreshControlSurfacesIfVisible()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logger.log("app", "woke")
                self.sessionCoordinator.handleDisplayOrSystemWake()
            }
        }

        sleepDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.maintenanceTimer.cancel()
                self.logger.setMemoryMonitoring(false)
                self.sessionCoordinator.handleDisplaySleeping()
            }
        }

        wakeDisplayObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.logger.setMemoryMonitoring(true)
                self?.sessionCoordinator.handleDisplayOrSystemWake()
            }
        }

        clockChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemClockDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.maintenanceTimer.cancel()
                self.sessionCoordinator.handleClockChanged()
            }
        }

        tzChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSSystemTimeZoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.handleTimeZoneChanged()
            }
        }

        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenLocked()
            }
        }

        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSessionUnlockIfEligible()
            }
        }

        sessionResignObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenLocked()
            }
        }

        sessionBecomeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSessionUnlockIfEligible()
            }
        }

        activeAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.handleExternalWindowActivationOrSpaceChange()
            }
        }

        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.handleExternalWindowActivationOrSpaceChange()
            }
        }

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.logger.log("screen", "accessibilityChanged")
                if !NSWorkspace.shared.isVoiceOverEnabled {
                    self.overlayCoordinator.endBannerNavigation()
                }
                self.overlayCoordinator.refreshAppearance()
                self.updateStatusIcon()
            }
        }

        powerObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                self?.sessionCoordinator.handleLowPowerModeChanged(isLowPower)
            }
        }

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.handleThermalStateChanged()
            }
        }

        let pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self, weak pressureSource] in
            MainActor.assumeIsolated {
                guard let self, let source = pressureSource else { return }
                self.sessionCoordinator.handleMemoryPressure(critical: source.data.contains(.critical))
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
                self?.sessionCoordinator.handleTestNotification(
                    title: title,
                    body: body,
                    subtitle: subtitle,
                    channelId: channelId,
                    attachment: attachment
                )
            }
        }

        clearObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppConstants.clearNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.handleClearCommand()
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
                self?.sessionCoordinator.handleSimulateRead(all: all, channelId: channelId)
            }
        }

        remoteControlObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppConstants.remoteControlNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let command = note.userInfo?["command"] as? String ?? ""
            MainActor.assumeIsolated {
                self?.sessionCoordinator.handleRemoteCommand(command)
            }
        }
    }

    // MARK: - Timers

    private func scheduleMaintenanceTimer() {
        guard !engine.snapshot.isDisplaySleeping else {
            maintenanceTimer.cancel()
            return
        }
        let now = clock.now()
        let wakeDelay = sessionCoordinator.nextMaintenanceWakeDelay(now: now)
        maintenanceTimer.schedule(now: now, wakeDelay: wakeDelay) { [weak self] in
            guard let self else { return }
            self.sessionCoordinator.handleAutoExpireTick()
            self.scheduleMaintenanceTimer()
        }
    }

    private func startPassiveUpdateChecks() {
        initialUpdateCheckWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.checkForUpdates(userInitiated: false)
            }
        }
        initialUpdateCheckWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: work)
        updateCheckTimer?.invalidate()
        let timer = Timer(timeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.checkForUpdates(userInitiated: false)
            }
        }
        timer.tolerance = 60.0
        RunLoop.main.add(timer, forMode: .common)
        updateCheckTimer = timer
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
        if let nextQuiet = settings.quietHoursOption.nextTransitionDate(
            after: now,
            calendar: cal,
            customStartMinute: settings.customQuietStartMinute,
            customEndMinute: settings.customQuietEndMinute,
            customWeekdaysOnly: settings.customQuietWeekdaysOnly
        ) {
            candidates.append(nextQuiet)
        }
        guard let nextTarget = candidates.min() else { return }

        let remaining = max(1.0, nextTarget.timeIntervalSince(now))
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sessionCoordinator.handlePauseStateTransition()
            }
        }
        timer.tolerance = min(5.0, max(0.5, remaining * 0.1))
        RunLoop.main.add(timer, forMode: .common)
        snoozeTimer = timer
    }
}
