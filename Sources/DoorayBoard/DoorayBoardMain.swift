import AppKit
import Darwin
import DoorayBoardAdapters
import DoorayBoardCore
import DoorayBoardUI
import Foundation

/// `NSRunningApplication.launchDate` is nil for a process that launchd started, such as the login agent.
private func processStartDate(_ pid: pid_t) -> Date? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
}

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
    let ownPID = getpid()
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.bundleID)
        .filter { $0.processIdentifier != ownPID }
    let pidValues = running.map(\.processIdentifier)
    let applicationsInstallationPIDs = running.compactMap { app -> pid_t? in
        guard let bundleURL = app.bundleURL, bundleURL.isFileURL,
              bundleURL.path == "/Applications/DoorayBoard.app" else { return nil }
        return app.processIdentifier
    }

    let displays = ScreenBridge.descriptors()
    // A separate CLI invocation cannot see the running app's in-memory --display override.
    let displayScope = "savedSettingsOnly"
    // Use real labels for matching, but do not echo host-like labels in diagnostics.
    func diagnosticDisplayName(_ name: String) -> String {
        if name.contains("://")
            || name.contains(#/[\p{L}\p{N}_-]+(?:[.\u{3002}\u{FF0E}\u{FF61}][\p{L}\p{N}_-]+)+/#)
            || name.contains(#/(?:[0-9A-Fa-f]{0,4}:){2,}[0-9A-Fa-f]{0,4}/#) {
            return "(name hidden)"
        }
        return name
    }
    let targetName = diagnosticDisplayName(settings.targetDisplayName ?? ScreenMatcher.defaultDisplayName(from: displays))
    let resolvedName = ScreenMatcher.resolveTargetDisplay(
        named: settings.targetDisplayName,
        preferredDisplayId: settings.targetDisplayId,
        preferredDisplayUUID: settings.targetDisplayUUID,
        in: displays
    ).map { diagnosticDisplayName($0.name) }

    let appLogPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath)
    let run = ConsoleLogger.currentRun(at: appLogPath, runningPIDs: pidValues,
                                       launchedAt: running.compactMap { $0.launchDate ?? processStartDate($0.processIdentifier) }.min())
    let latest = run.latestEvents
    let lastWatcherLine = latest["watcher"] ?? "(no watcher status logged yet)"
    let lastThreadWatcherLine = latest["thread-watcher"] ?? "(no thread-watcher activity logged yet)"
    let lastThreadSocketLine = latest["thread-socket"] ?? "(no thread socket status logged yet)"
    let lastThreadSocketReceive = latest["thread-socket-rx"] ?? "(no socket event logged yet)"
    let lastDoorayLogLine = latest["dooray-log"] ?? "(no dooray-log activity logged yet)"

    let messengerLogPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.doorayLogFileRelativePath)
    let messengerLogExists = FileManager.default.fileExists(atPath: messengerLogPath)
    let readSync = ReadSyncSource.resolve(
        isRunning: !running.isEmpty, messengerLogExists: messengerLogExists,
        latestSocketEvent: latest["thread-socket"], latestDirectoryEvent: latest["read-sync"]
    )
    let roomDirectory = RoomDirectoryCounts(latestDirectoryEvent: latest["read-sync"])
    // Banner-only mode records the same deliveries under its own category.
    let roomless = run.fieldCounts(
        category: settings.displayMode == .dedicatedBoard ? "board" : "toast", event: "accepted", field: "room"
    )
    let unknownTitleCount = roomless["unknownTitle", default: 0]
    let sharedTitleCount = roomless["sharedTitle", default: 0]
    let unverifiedTitleCount = roomless["unverifiedTitle", default: 0]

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
    let activeTempMuteCount = settings.activeTemporaryMuteCount(at: now)

    let loginManager = ServiceManagementLoginItemManager()

    if jsonOutput {
        let payload: [String: Any] = [
            "version": AppConstants.appVersion,
            "runningPids": pidValues,
            "applicationsInstallationPids": applicationsInstallationPIDs,
            "isRunning": !pidValues.isEmpty,
            "displayStyle": settings.displayMode.rawValue,
            "boardHidden": settings.isBoardHidden,
            "targetDisplay": targetName,
            "resolvedDisplay": resolvedName ?? NSNull(),
            "displayScope": displayScope,
            "connectedDisplays": displays.map { d in
                [
                    "name": diagnosticDisplayName(d.name),
                    "width": Int(d.frame.width),
                    "height": Int(d.frame.height),
                    "isPrimary": d.isPrimary,
                ]
            },
            "filterMode": settings.filterMode.rawValue,
            "includeChannelMention": settings.includeChannelMention,
            "mentionKeywordsCount": settings.mentionKeywords.count,
            "mutedKeywordsCount": settings.mutedKeywords.count,
            "mutedRoomsCount": settings.hiddenRoomRuleCount,
            "vipRoomsCount": settings.vipChannelTitles.count,
            "privacyMode": settings.privacyModeEnabled,
            "temporaryMutedRooms": activeTempMuteCount,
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
            "hotKeysEnabled": settings.enableGlobalHotKeys,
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
            "readSync": readSync.rawValue,
            "messengerLog": messengerLogExists ? "present" : "missing",
            "roomDirectory": roomDirectory.map {
                ["rooms": $0.rooms, "untitledRooms": $0.untitledRooms, "unnamedDirect": $0.unnamedDirect] as Any
            } ?? NSNull(),
            "deliveriesWithoutRoom": [
                "unknownTitle": unknownTitleCount, "sharedTitle": sharedTitleCount, "unverifiedTitle": unverifiedTitleCount,
            ],
            "lastWatcherStatus": lastWatcherLine,
            "lastThreadWatcherStatus": lastThreadWatcherLine,
            "lastThreadSocketStatus": lastThreadSocketLine,
            "lastThreadSocketReceive": lastThreadSocketReceive,
            "lastDoorayLogStatus": lastDoorayLogLine,
        ]
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
           let jsonText = String(data: jsonData, encoding: .utf8) {
            print(jsonText)
        }
        return
    }

    func pidList(_ pids: [pid_t]) -> String {
        pids.isEmpty ? "none" : pids.map(String.init).joined(separator: ", ")
    }
    print("DoorayBoard \(AppConstants.appVersion)")
    print("runningPids: \(pidList(pidValues))")
    print("applicationsInstallationPids: \(pidList(applicationsInstallationPIDs))")
    print("displayStyle: \(settings.displayMode.rawValue)")
    print("boardHidden: \(settings.isBoardHidden)")
    print("targetDisplay: \(targetName) -> \(resolvedName ?? "disconnected")")
    print("displayScope: \(displayScope) (live --display override not reported)")
    let screens = displays.map { d in
        let tag = d.isPrimary ? "primary" : "secondary"
        return "\(diagnosticDisplayName(d.name)) (\(Int(d.frame.width))x\(Int(d.frame.height)), \(tag))"
    }
    print("connectedDisplays: \(screens.isEmpty ? "none" : screens.joined(separator: "; "))")
    print("filterMode: \(settings.filterMode.rawValue) (includeChannelMention=\(settings.includeChannelMention))")
    print("mentionKeywordsCount: \(settings.mentionKeywords.count)")
    print("mutedKeywordsCount: \(settings.mutedKeywords.count)")
    print("mutedRoomsCount: \(settings.hiddenRoomRuleCount)")
    print("vipRoomsCount: \(settings.vipChannelTitles.count)")
    print("privacyMode: \(settings.privacyModeEnabled)")
    print("temporaryMutedRooms: \(activeTempMuteCount)")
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
    print("readSync: \(readSync.rawValue) (messengerLog=\(messengerLogExists ? "present" : "missing"))"
        + (readSync == .stopped ? " · 읽은 대화방의 카드가 자동으로 정리되지 않습니다" : ""))
    print("roomDirectory: " + (roomDirectory.map {
        "rooms=\($0.rooms) untitledRooms=\($0.untitledRooms) unnamedDirect=\($0.unnamedDirect)"
    } ?? "(no room list logged yet)"))
    print("deliveriesWithoutRoom: unknownTitle=\(unknownTitleCount) sharedTitle=\(sharedTitleCount) unverifiedTitle=\(unverifiedTitleCount)")
    print("lastWatcherStatus: \(lastWatcherLine)")
    print("lastThreadWatcherStatus: \(lastThreadWatcherLine)")
    print("lastThreadSocketStatus: \(lastThreadSocketLine)")
    print("lastThreadSocketReceive: \(lastThreadSocketReceive)")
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

        if cli.dryRun {
            print("DRY-RUN remote=\(remoteCommands) clear=\(cli.clear) simulateRead=\(cli.dryRunSimulateReadScope) sendTest=\(cli.sendTest)")
            exit(0)
        }

        if cli.hasRemoteAction {
            for cmd in remoteCommands {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(AppConstants.remoteControlNotificationName),
                    object: nil,
                    userInfo: ["command": cmd],
                    deliverImmediately: true
                )
            }
            if !remoteCommands.isEmpty {
                print("Posted remote command request(s) [\(remoteCommands.joined(separator: ", "))]; receipt not confirmed.")
            }

            if cli.clear {
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(AppConstants.clearNotificationName),
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                print("Posted clear request; receipt not confirmed.")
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
                print("Posted simulate-read request; receipt not confirmed.")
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
                print("Posted test notification request; receipt not confirmed.")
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

        let lock = SingleInstanceLock()
        switch lock.acquire() {
        case .acquired:
            instanceLock = lock
        case .alreadyRunning:
            let logger = ConsoleLogger()
            logger.log("app", "alreadyRunning")
            logger.flush()
            exit(0)
        case .failed(let code):
            let logger = ConsoleLogger()
            logger.log("app", "lockFailed", level: .error, fields: ["errno": .number(code)])
            logger.flush()
            exit(1)
        }

        if let display = cli.display {
            settingsStore.update { $0.cliDisplayOverride = display }
        }

        let appLogPath = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath)
        let logger = ConsoleLogger(filePath: appLogPath)
        logger.log("app", "started", fields: ["version": .code(AppConstants.appVersion), "pid": .number(getpid())])

        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                logger.log("app", "terminating", fields: ["signal": .number(sig)])
                NSApp.terminate(nil)
            }
            src.resume()
            signalSources.append(src)
        }

        let app = DoorayBoardApplication.shared
        let delegate = AppDelegate(settingsStore: settingsStore, logger: logger)
        activeDelegate = delegate
        app.delegate = delegate
        app.run()
    }
}
