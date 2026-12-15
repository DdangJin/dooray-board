import AppKit
import Darwin
import DoorayBoardAdapters
import DoorayBoardCore
import DoorayBoardUI
import Foundation

@MainActor
private func printStatus(settingsStore: UserDefaultsSettingsStore, jsonOutput: Bool) {
    let clock = SystemClock()
    let cal = SystemCalendar().calendar
    let now = clock.now()

    let focusActive: Bool = {
        let path = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.dndAssertionsRelativePath)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
        if case .active = FocusModeWatcher.parseAssertionsData(data, now: now) {
            return true
        }
        return false
    }()

    var settings = settingsStore.load()
    settings.isMacOSFocusActive = focusActive
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.bundleID)
        .filter { $0.processIdentifier != getpid() }
    let pidsText = running.isEmpty ? "none" : running.map { "\($0.processIdentifier)" }.joined(separator: ", ")

    let displays = ScreenBridge.descriptors()
    let targetName = settings.cliDisplayOverride
        ?? settings.targetDisplayName
        ?? ScreenMatcher.defaultDisplayName(from: displays)
    let resolved = ScreenMatcher.resolveTargetDisplay(
        named: targetName,
        preferredDisplayId: settings.effectiveTargetDisplayId,
        in: displays
    )
    let screens = displays.map { d in
        let tag = d.isPrimary ? "primary" : "secondary"
        return "\(d.name) (\(Int(d.frame.width))x\(Int(d.frame.height)), \(tag))"
    }

    let appLogPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath)
    let logTailLines: [String] = {
        guard let fh = FileHandle(forReadingAtPath: appLogPath) else {
            return []
        }
        defer { try? fh.close() }
        let fileSize = (try? fh.seekToEnd()) ?? 0
        let tailBytes: UInt64 = 64 * 1024
        if fileSize > tailBytes {
            try? fh.seek(toOffset: fileSize - tailBytes)
        } else {
            try? fh.seek(toOffset: 0)
        }
        guard let data = try? fh.readToEnd(), !data.isEmpty else {
            return []
        }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }()
    let lastWatcherLine = logTailLines
        .filter { $0.contains("[watcher] status ->") || $0.contains("[watcher] DB access OK") }
        .last ?? "(no watcher status logged yet)"
    let lastThreadWatcherLine = logTailLines
        .filter { $0.contains("[thread-watcher] baselined") || $0.contains("[thread-watcher] detected") || $0.contains("[thread-watcher] remote read") }
        .last ?? "(no thread-watcher activity logged yet)"
    let lastThreadSocketLine = logTailLines.last { $0.contains("] [thread-socket] ") }
        ?? "(no thread socket status logged yet)"
    let lastDoorayLogLine = logTailLines
        .filter { $0.contains("[dooray-log]") }
        .last ?? "(no dooray-log activity logged yet)"

    let userNotedPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.userNotedDBRelativePath)
    let userNotedProbe = ReadOnlySQLiteProbe.canOpenReadOnly(at: userNotedPath)
    let userNotedStatus: String = {
        switch userNotedProbe {
        case .ok: return "ok"
        case .permissionDenied(let rc): return "permissionDenied(rc=\(rc))"
        case .error(let rc): return "error(rc=\(rc))"
        }
    }()

    let pauseLabel = settings.isEffectivelyPaused(at: now, calendar: cal)
        ? (settings.pauseStatusText(at: now, calendar: cal) ?? "paused")
        : "active"

    let summarizerAvailability = AppleIntelligenceSummarizer().availability
    let deepLinkHost = DoorayDeepLinkResolver().apiHost
    let hasSessionCookie = DoorayAttachmentEnricher().hasSessionCookie(forHost: deepLinkHost)
    let activeTempMutes = settings.activeTemporaryMutes(at: now)

    let loginManager = ServiceManagementLoginItemManager()
    let pidValues = running.map { Int($0.processIdentifier) }

    if jsonOutput {
        let payload: [String: Any] = [
            "version": AppConstants.appVersion,
            "runningPids": pidValues,
            "isRunning": !pidValues.isEmpty,
            "displayStyle": settings.displayMode.rawValue,
            "boardHidden": settings.isBoardHidden,
            "targetDisplay": targetName,
            "resolvedDisplay": resolved?.name ?? NSNull(),
            "connectedDisplays": displays.map { d in
                [
                    "name": d.name,
                    "width": Int(d.frame.width),
                    "height": Int(d.frame.height),
                    "isPrimary": d.isPrimary,
                ]
            },
            "filterMode": settings.filterMode.rawValue,
            "includeChannelMention": settings.includeChannelMention,
            "mentionKeywordsCount": settings.mentionKeywords.count,
            "mutedKeywordsCount": settings.mutedKeywords.count,
            "mutedRoomsCount": settings.hiddenChannelTitles.count,
            "vipRoomsCount": settings.vipChannelTitles.count,
            "privacyMode": settings.privacyModeEnabled,
            "temporaryMutedRooms": activeTempMutes.count,
            "pauseState": pauseLabel,
            "isEffectivelyPaused": settings.isEffectivelyPaused(at: now, calendar: cal),
            "quietHours": settings.quietHoursOption.rawValue,
            "quietHoursActive": settings.isQuietHoursActive(at: now, calendar: cal),
            "customQuietStartMinute": settings.customQuietStartMinute,
            "customQuietEndMinute": settings.customQuietEndMinute,
            "customQuietWeekdaysOnly": settings.customQuietWeekdaysOnly,
            "autoExpire": settings.autoExpireOption.displayTitle,
            "keepHighPriorityOnAutoExpire": settings.keepHighPriorityOnAutoExpire,
            "alertSoundName": settings.alertSoundName,
            "fontScalePercent": settings.fontScalePercent,
            "backdropOpacity": settings.backdropOpacity.rawValue,
            "dimStandby": settings.dimStandbyMode,
            "focusSync": settings.syncWithMacOSFocus,
            "macOSFocusActive": settings.isMacOSFocusActive,
            "hideFromScreenSharing": settings.hideFromScreenSharing,
            "globalHotKeys": settings.enableGlobalHotKeys,
            "useDeepLinkOnCardClick": settings.useDeepLinkOnCardClick,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "playSoundOnHighPriority": settings.playSoundOnHighPriority,
            "onDeviceSummary": settings.enableOnDeviceSummary,
            "summarizerAvailable": summarizerAvailability.isAvailable,
            "summarizerDetail": summarizerAvailability.userDescription,
            "wapiHost": deepLinkHost == nil ? "missing" : "configured",
            "sessionCookie": hasSessionCookie ? "present" : "missing",
            "launchAtLogin": loginManager.status.rawValue,
            "legacyLaunchAgent": loginManager.legacyLaunchAgentPath != nil,
            "usernotedReadOnly": userNotedStatus,
            "lastWatcherStatus": lastWatcherLine,
            "lastThreadWatcherStatus": lastThreadWatcherLine,
            "lastThreadSocketStatus": lastThreadSocketLine,
            "lastDoorayLogStatus": lastDoorayLogLine,
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let jsonText = String(data: jsonData, encoding: .utf8) {
            print(jsonText)
        }
        return
    }

    print("DoorayBoard \(AppConstants.appVersion)")
    print("runningPids: \(pidsText)")
    print("displayStyle: \(settings.displayMode.rawValue)")
    print("boardHidden: \(settings.isBoardHidden)")
    print("targetDisplay: \(targetName) -> \(resolved?.name ?? "disconnected")")
    print("connectedDisplays: \(screens.isEmpty ? "none" : screens.joined(separator: "; "))")
    print("filterMode: \(settings.filterMode.rawValue) (includeChannelMention=\(settings.includeChannelMention))")
    print("mentionKeywordsCount: \(settings.mentionKeywords.count)")
    print("mutedKeywordsCount: \(settings.mutedKeywords.count)")
    print("mutedRoomsCount: \(settings.hiddenChannelTitles.count)")
    print("vipRoomsCount: \(settings.vipChannelTitles.count)")
    print("privacyMode: \(settings.privacyModeEnabled)")
    print("temporaryMutedRooms: \(activeTempMutes.count)")
    print("pauseState: \(pauseLabel)")
    print("quietHours: \(settings.quietHoursOption.rawValue) (active=\(settings.isQuietHoursActive(at: now, calendar: cal)), custom=\(settings.customQuietStartMinute)-\(settings.customQuietEndMinute) weekdaysOnly=\(settings.customQuietWeekdaysOnly))")
    print("autoExpire: \(settings.autoExpireOption.displayTitle) (keepP1=\(settings.keepHighPriorityOnAutoExpire))")
    print("alertSound: \(settings.alertSoundName)")
    print("appearance: fontScale=\(FontScale.displayText(forPercent: settings.fontScalePercent)), backdropOpacity=\(settings.backdropOpacity.rawValue), dimStandby=\(settings.dimStandbyMode)")
    print("focusSync: \(settings.syncWithMacOSFocus) (macOSFocus=\(settings.isMacOSFocusActive))")
    print("hideFromScreenSharing: \(settings.hideFromScreenSharing)")
    print("globalHotKeys: \(settings.enableGlobalHotKeys)")
    print("hotKeysEnabled: \(settings.enableGlobalHotKeys)")
    print("useDeepLinkOnCardClick: \(settings.useDeepLinkOnCardClick)")
    print("lowPowerMode: \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
    print("playSoundOnHighPriority: \(settings.playSoundOnHighPriority)")
    print("onDeviceSummary: \(settings.enableOnDeviceSummary) (available=\(summarizerAvailability.isAvailable))")
    print("summarizerDetail: \(summarizerAvailability.userDescription)")
    print("wapiHost: \(deepLinkHost == nil ? "missing" : "configured")")
    print("sessionCookie: \(hasSessionCookie ? "present" : "missing")")
    print("launchAtLogin: \(loginManager.status.rawValue) (legacyLaunchAgent=\(loginManager.legacyLaunchAgentPath != nil))")
    print("usernotedReadOnly: \(userNotedStatus)")
    print("lastWatcherStatus: \(lastWatcherLine)")
    print("lastThreadWatcherStatus: \(lastThreadWatcherLine)")
    print("lastThreadSocketStatus: \(lastThreadSocketLine)")
    print("lastDoorayLogStatus: \(lastDoorayLogLine)")
}

@main
@MainActor
struct DoorayBoardMain {
    private static var signalSources: [DispatchSourceSignal] = []
    private static var instanceLock: SingleInstanceLock?
    private static var activeDelegate: AppDelegate?

    static func main() {
        let cli: CLIOptions
        switch CLIParser.parse(CommandLine.arguments) {
        case .success(let parsed):
            cli = parsed
        case .failure(let err):
            fputs("\(err.message)\n", stderr)
            exit(2)
        }

        if cli.showHelp {
            print(CLIParser.usageText)
            exit(0)
        }

        if cli.showVersion {
            print("DoorayBoard \(AppConstants.appVersion)")
            exit(0)
        }

        let settingsStore = UserDefaultsSettingsStore()

        if cli.showStatus {
            printStatus(settingsStore: settingsStore, jsonOutput: cli.jsonOutput)
            exit(0)
        }

        var remoteCommands: [String] = []
        if cli.pause { remoteCommands.append("pause") }
        if cli.resume { remoteCommands.append("resume") }
        if cli.hide { remoteCommands.append("hide") }
        if cli.show { remoteCommands.append("show") }
        if let privacy = cli.privacyAction {
            remoteCommands.append("privacy:\(privacy.rawValue)")
        }
        let hasSimulateRead = cli.simulateReadAll || cli.simulateReadChannel != nil
        let hasAnyRemoteAction = !remoteCommands.isEmpty || cli.clear || hasSimulateRead || cli.sendTest

        if cli.dryRun {
            print("DRY-RUN remote=\(remoteCommands) clear=\(cli.clear) simulateRead=\(cli.simulateReadAll ? "all" : (cli.simulateReadChannel ?? "none")) sendTest=\(cli.sendTest)")
            exit(0)
        }

        if hasAnyRemoteAction {
            for cmd in remoteCommands {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(AppConstants.remoteControlNotificationName),
                    object: nil,
                    userInfo: ["command": cmd],
                    deliverImmediately: true
                )
            }
            if !remoteCommands.isEmpty {
                print("Sent remote command(s) [\(remoteCommands.joined(separator: ", "))] to running DoorayBoard instance.")
            }

            if cli.clear {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(AppConstants.clearNotificationName),
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                print("Sent clear command to running DoorayBoard instance.")
            }

            if hasSimulateRead {
                var userInfo: [AnyHashable: Any] = [:]
                if cli.simulateReadAll {
                    userInfo["all"] = true
                } else if let chId = cli.simulateReadChannel {
                    userInfo["channelId"] = chId
                }
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(AppConstants.simulateReadNotificationName),
                    object: nil,
                    userInfo: userInfo,
                    deliverImmediately: true
                )
                print("Sent simulate-read command to running DoorayBoard instance.")
            }

            if cli.sendTest {
                var userInfo: [AnyHashable: Any] = [:]
                if let title = cli.title { userInfo["title"] = title }
                if let subtitle = cli.subtitle { userInfo["subtitle"] = subtitle }
                if let body = cli.body { userInfo["body"] = body }
                if let channelId = cli.channelId { userInfo["channelId"] = channelId }
                if let attTitle = cli.attachmentTitle { userInfo["attachmentTitle"] = attTitle }
                if let attText = cli.attachmentText { userInfo["attachmentText"] = attText }
                if let attColor = cli.attachmentColor { userInfo["attachmentColor"] = attColor }
                if let attLink = cli.attachmentLink { userInfo["attachmentLink"] = attLink }
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(AppConstants.testNotificationName),
                    object: nil,
                    userInfo: userInfo,
                    deliverImmediately: true
                )
                print("Sent test notification to running DoorayBoard instance.")
            }

            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            exit(0)
        }

        if let probeChannel = cli.probeEnrichChannel {
            let enricher = DoorayAttachmentEnricher()
            if let res = enricher.probeLatestAttachment(channelId: probeChannel) {
                print("channelId: \(probeChannel)")
                print("summary: \(res.summary)")
                print("attachment.title: \(res.attachment.title ?? "(none)")")
                print("attachment.text: \(res.attachment.text ?? "(none)")")
                print("attachment.color: \(res.attachment.colorHex ?? "(none)")")
                exit(0)
            } else {
                fputs("Failed to probe attachment for channelId=\(probeChannel)\n", stderr)
                exit(1)
            }
        }

        let logger = ConsoleLogger()
        let lock = SingleInstanceLock()
        switch lock.acquire() {
        case .acquired:
            instanceLock = lock
        case .alreadyRunning:
            logger.log("[app] another instance is already running; exiting")
            logger.flush()
            exit(0)
        case .failed(let code):
            logger.log("[app] failed to acquire single-instance lock at \(SingleInstanceLock.defaultLockFilePath) (errno=\(code))")
            logger.flush()
            exit(1)
        }

        if let display = cli.display, !display.isEmpty {
            settingsStore.update { $0.cliDisplayOverride = display }
        }

        let appLogPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath)
        DispatchQueue.global(qos: .utility).async {
            AppLogRotator.rotateIfNeeded(path: appLogPath, logger: logger)
        }

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                logger.log("[app] received termination signal (\(sig)); shutting down cleanly")
                NSApp.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }

        let app = NSApplication.shared
        let delegate = AppDelegate(settingsStore: settingsStore, logger: logger)
        activeDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}
