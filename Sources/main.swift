import AppKit
import Foundation

// MARK: - CLI & Entrypoint

private struct CLIOptions {
    var showHelp = false
    var showVersion = false
    var showStatus = false
    var sendTest = false
    var clear = false
    var title: String?
    var body: String?
    var channelId: String?
    var attachmentTitle: String?
    var attachmentText: String?
    var attachmentColor: String?
    var attachmentLink: String?
    var display: String?
    var simulateReadChannel: String?
    var simulateReadAll = false
    var probeEnrichChannel: String?
}

private func printCLIUsage() {
    print("""
    DoorayBoard \(Constants.appVersion) — Dedicated macOS notification board for Dooray Messenger

    Usage:
      DoorayBoard [options]

    Options:
      --display <name>             Temporarily target a display by name or substring
      --send-test                  Send a test notification to the running instance
        --title <text>             Notification title
        --body <text>              Notification body
        --channel-id <id>          Channel ID for grouping / deep link
        --attachment-title <text>  Attachment card title
        --attachment-text <text>   Attachment card body preview
        --attachment-color <hex>   Attachment accent color (e.g. #6a7dd0)
        --attachment-link <url>    Attachment clickable URL (http/https)
      --clear                      Clear all cards from the board
      --simulate-read-channel <id> Simulate reading a channel (auto-dismiss test)
      --simulate-read-all          Simulate marking all channels read
      --probe-enrich <channelId>   Probe latest attachment block via Dooray WAPI
      --status                     Print diagnostic summary (no PII/cookies) and exit
      -v, --version                Print version and exit
      -h, --help                   Show this help message and exit
    """)
}

private func parseCLIArguments() -> CLIOptions {
    let args = CommandLine.arguments
    var opts = CLIOptions()

    func requireValue(for flag: String, index: inout Int) -> String {
        guard index + 1 < args.count else {
            fputs("Error: Missing value for \(flag)\n", stderr)
            exit(2)
        }
        index += 1
        return args[index]
    }

    var i = 1
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "-h", "--help":
            opts.showHelp = true
        case "-v", "--version":
            opts.showVersion = true
        case "--status":
            opts.showStatus = true
        case "--send-test":
            opts.sendTest = true
        case "--clear":
            opts.clear = true
        case "--title":
            opts.title = requireValue(for: arg, index: &i)
        case "--body":
            opts.body = requireValue(for: arg, index: &i)
        case "--channel-id":
            opts.channelId = requireValue(for: arg, index: &i)
        case "--attachment-title":
            opts.attachmentTitle = requireValue(for: arg, index: &i)
        case "--attachment-text":
            opts.attachmentText = requireValue(for: arg, index: &i)
        case "--attachment-color":
            opts.attachmentColor = requireValue(for: arg, index: &i)
        case "--attachment-link":
            opts.attachmentLink = requireValue(for: arg, index: &i)
        case "--display":
            opts.display = requireValue(for: arg, index: &i)
        case "--simulate-read-channel":
            opts.simulateReadChannel = requireValue(for: arg, index: &i)
        case "--simulate-read-all":
            opts.simulateReadAll = true
        case "--probe-enrich":
            opts.probeEnrichChannel = requireValue(for: arg, index: &i)
        case let x where x.hasPrefix("-psn_"):
            break
        default:
            fputs("Error: Unknown option '\(arg)'. Run with --help for usage.\n", stderr)
            exit(2)
        }
        i += 1
    }
    return opts
}

private var lockFD: Int32 = -1

private enum LockAcquireResult {
    case acquired
    case alreadyRunning
    case failed(Int32)
}

private func acquireSingleInstanceLock() -> LockAcquireResult {
    let fd = open(Constants.lockFilePath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    guard fd >= 0 else {
        return .failed(errno)
    }
    var st = stat()
    if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_uid != getuid() {
        close(fd)
        return .failed(EPERM)
    }
    _ = fchmod(fd, 0o600)
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let err = errno
        close(fd)
        if err == EWOULDBLOCK || err == EAGAIN {
            return .alreadyRunning
        }
        return .failed(err)
    }
    lockFD = fd
    let pidStr = "\(getpid())\n"
    ftruncate(fd, 0)
    _ = pidStr.withCString { write(fd, $0, strlen($0)) }
    return .acquired
}

#if !DOORAYBOARD_TESTING
private let cli = parseCLIArguments()

if cli.showHelp {
    printCLIUsage()
    exit(0)
}

if cli.showVersion {
    print("DoorayBoard \(Constants.appVersion)")
    exit(0)
}

if cli.showStatus {
    let prefs = Preferences.shared
    if case .active = FocusModeWatcher.readCurrentFocusState() {
        prefs.isMacOSFocusCurrentlyActive = true
    } else {
        prefs.isMacOSFocusCurrentlyActive = false
    }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: Constants.bundleID)
        .filter { $0.processIdentifier != getpid() }
    let pidsText = running.isEmpty ? "none" : running.map { "\($0.processIdentifier)" }.joined(separator: ", ")
    let targetName = prefs.targetDisplayName
    let resolved = ScreenResolver.resolveTargetScreen(named: targetName)
    let screens = NSScreen.screens.enumerated().map { idx, s in
        let tag = idx == 0 ? "primary" : "secondary"
        return "\(s.localizedName) (\(Int(s.frame.width))x\(Int(s.frame.height)), \(tag))"
    }
    let lastWatcherLine: String = {
        guard let data = FileManager.default.contents(atPath: Constants.appLogFilePath) else {
            return "(log unavailable)"
        }
        let text = String(decoding: data, as: UTF8.self)
        let matching = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0.contains("[watcher] status ->") || $0.contains("[watcher] DB access OK") }
        return matching.last ?? "(no watcher status logged yet)"
    }()
    print("DoorayBoard \(Constants.appVersion)")
    print("runningPids: \(pidsText)")
    print("displayStyle: \(prefs.displayStyle.rawValue)")
    print("boardHidden: \(prefs.isBoardHidden)")
    print("targetDisplay: \(targetName) -> \(resolved.map { $0.localizedName } ?? "disconnected")")
    print("connectedDisplays: \(screens.isEmpty ? "none" : screens.joined(separator: "; "))")
    print("filterMode: \(prefs.filterMode.rawValue) (includeChannelMention=\(prefs.includeChannelMention))")
    print("mentionKeywordsCount: \(prefs.mentionKeywords.count)")
    print("mutedRoomsCount: \(prefs.mutedTitles.count)")
    print("pauseState: \(prefs.isEffectivelyPaused ? (prefs.pauseStatusText ?? "paused") : "active")")
    print("quietHours: \(prefs.quietHoursOption.rawValue) (active=\(prefs.isQuietHoursActive))")
    print("autoExpire: \(prefs.autoExpireOption.displayTitle) (keepP1=\(prefs.keepHighPriorityOnAutoExpire))")
    print("appearance: fontScale=\(prefs.fontScale.rawValue), backdropOpacity=\(prefs.backdropOpacity.rawValue), dimStandby=\(prefs.dimStandbyMode)")
    print("focusSync: \(prefs.syncWithMacOSFocus) (macOSFocus=\(prefs.isMacOSFocusCurrentlyActive))")
    print("hideFromScreenSharing: \(prefs.hideFromScreenSharing)")
    print("globalHotKeys: \(prefs.enableGlobalHotKeys)")
    print("lowPowerMode: \(ProcessInfo.processInfo.isLowPowerModeEnabled)")
    print("playSoundOnHighPriority: \(prefs.playSoundOnHighPriority)")
    print("lastWatcherStatus: \(lastWatcherLine)")
    exit(0)
}

if cli.clear {
    DistributedNotificationCenter.default().postNotificationName(
        Constants.clearNotificationName,
        object: nil,
        userInfo: nil,
        deliverImmediately: true
    )
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    print("Sent clear command to running DoorayBoard instance.")
    exit(0)
}

if cli.simulateReadAll || cli.simulateReadChannel != nil {
    var userInfo: [AnyHashable: Any] = [:]
    if cli.simulateReadAll {
        userInfo["all"] = true
    } else if let chId = cli.simulateReadChannel {
        userInfo["channelId"] = chId
    }
    DistributedNotificationCenter.default().postNotificationName(
        Constants.simulateReadNotificationName,
        object: nil,
        userInfo: userInfo,
        deliverImmediately: true
    )
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    print("Sent simulate-read command to running DoorayBoard instance.")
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

if cli.sendTest {
    var userInfo: [AnyHashable: Any] = [:]
    if let title = cli.title { userInfo["title"] = title }
    if let body = cli.body { userInfo["body"] = body }
    if let channelId = cli.channelId { userInfo["channelId"] = channelId }
    if let attTitle = cli.attachmentTitle { userInfo["attachmentTitle"] = attTitle }
    if let attText = cli.attachmentText { userInfo["attachmentText"] = attText }
    if let attColor = cli.attachmentColor { userInfo["attachmentColor"] = attColor }
    if let attLink = cli.attachmentLink { userInfo["attachmentLink"] = attLink }
    DistributedNotificationCenter.default().postNotificationName(
        Constants.testNotificationName,
        object: nil,
        userInfo: userInfo,
        deliverImmediately: true
    )
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    print("Sent test notification to running DoorayBoard instance.")
    exit(0)
}

if let display = cli.display, !display.isEmpty {
    Preferences.shared.cliDisplayOverride = display
}

switch acquireSingleInstanceLock() {
case .acquired:
    break
case .alreadyRunning:
    logMessage("[app] another instance is already running; exiting")
    exit(0)
case .failed(let code):
    logMessage("[app] failed to acquire single-instance lock at \(Constants.lockFilePath) (errno=\(code))")
    exit(1)
}

rotateAppLogIfNeeded()

private var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        logMessage("[app] received termination signal (\(sig)); shutting down cleanly")
        NSApp.terminate(nil)
    }
    src.resume()
    signalSources.append(src)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
#else
runDoorayBoardTestHarness()
#endif
