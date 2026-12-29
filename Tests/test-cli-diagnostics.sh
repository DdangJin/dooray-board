#!/bin/bash
set -euo pipefail
case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# Exercise the command-line entry point with no AppKit, live notification center,
# process lookup, default preferences, or host probes. Exit returns to the harness.
{
    printf '%s\n' 'import DoorayBoardCore' 'import Foundation' 'import Darwin'
    awk '/^@MainActor$/ { actor = $0; next }
        /^private func printStatus\(/ { print actor; emit = 1 }
        emit && /^@main$/ { exit }
        emit {
            sub(/ConsoleLogger.LaunchContext.capture/, "fixtureLaunch")
            sub(/SystemClock\(\)/, "FixtureClock()")
            sub(/SystemCalendar\(\)/, "FixtureCalendar()")
            print
        }' Sources/DoorayBoard/DoorayBoardMain.swift
    printf '%s\n' 'enum DoorayLogWatcher {'
    sed -n '/^    static func openRegularLog(/,/^    }$/p' Sources/DoorayBoardAdapters/DoorayLogWatcher.swift
    printf '%s\n' '}'
    printf '%s\n' '@MainActor func handleRemoteOptions(_ cli: CLIOptions) {'
    awk '/^        var remoteCommands:/ { emit = 1 }
        /^        if let probeChannel/ { exit }
        emit && /RunLoop.current.run/ { next }
        emit { sub(/exit\(0\)/, "return"); print }' Sources/DoorayBoard/DoorayBoardMain.swift
    cat <<'SWIFT'
}

final class UserDefaultsSettingsStore: SettingsStorePort, @unchecked Sendable {
    private let lock = NSLock()
    private var saved: SettingsSnapshot
    init(saved: SettingsSnapshot) { self.saved = saved }
    func load() -> SettingsSnapshot { lock.withLock { saved } }
    func save(_ snapshot: SettingsSnapshot) { lock.withLock { saved = snapshot } }
    func update(_ mutate: (inout SettingsSnapshot) -> Void) -> SettingsSnapshot {
        lock.withLock {
            mutate(&saved)
            return saved
        }
    }
}
struct FixtureClock: ClockPort { func now() -> Date { Date(timeIntervalSince1970: 1_700_000_000) } }
struct FixtureCalendar: CalendarPort { let calendar = Calendar(identifier: .gregorian) }
@MainActor func NSHomeDirectory() -> String { Probe.profile }
struct FocusModeWatcher {
    enum State { case active, inactive }
    static func parseAssertionsData(_ data: Data, now: Date) -> State { .inactive }
}
func getpid() -> pid_t { 99 }
private let fixtureBoot = UUID()
@MainActor func fixtureLaunch(pid: pid_t) -> ConsoleLogger.LaunchContext {
    .init(bootSession: fixtureBoot, pid: pid, startTicks: 100)
}
@MainActor struct NSRunningApplication {
    let processIdentifier: pid_t
    let bundleURL: URL?
    static var running = [Self(processIdentifier: -1, bundleURL: nil)]
    static func runningApplications(withBundleIdentifier _: String) -> [Self] { running }
}
struct ProcessInfo {
    static let processInfo = Self()
    let isLowPowerModeEnabled = true
}
@MainActor enum ScreenBridge {
    static var connected: [DisplayDescriptor] = []
    static func descriptors() -> [DisplayDescriptor] { connected }
}
struct AppleIntelligenceSummarizer { let availability = SummarizerAvailability.unsupportedOS }
@MainActor struct DoorayDeepLinkResolver {
    static var configuredHost: String?
    var apiHost: String? { Self.configuredHost }
}
struct DoorayAttachmentEnricher {
    func hasSessionCookie(forHost host: String?) -> Bool { host == "inbox.example.invalid" }
}
struct ServiceManagementLoginItemManager {
    let status = LoginItemStatus.notRegistered
    let legacyLaunchAgentPath: String? = nil
}
@MainActor struct DistributedNotificationCenter {
    static func `default`() -> Self { Self() }
    func postNotificationName(_ name: Notification.Name, object: String?,
                              userInfo: [AnyHashable: Any]?, deliverImmediately: Bool) {
        Probe.posts.append((name.rawValue, userInfo))
    }
}
@MainActor enum Probe {
    static var posts: [(String, [AnyHashable: Any]?)] = []
    static var lines: [String] = []
    static var failures = 0
    static var profile = "/dev/null"
}
@MainActor func print(_ line: String) { Probe.lines.append(line) }
@MainActor func expect(_ condition: Bool, _ message: String) {
    guard !condition else { return }
    Swift.print("FAIL: \(message)")
    Probe.failures += 1
}
func parse(_ args: [String]) -> Result<CLIOptions, CLIParseError> { CLIParser.parse(["probe"] + args) }

for blank in ["", " \t\n", "\u{00a0}"] {
    expect(parse(["--display", blank]) == .failure(.invalidValue(flag: "--display", value: blank)),
           "blank display \(String(reflecting: blank)) must be rejected by the parser")
}
expect(parse(["--display"]) == .failure(.missingValue(flag: "--display")), "missing display value")
let display = try parse(["--display", "Override B"]).get().display
expect(display == "Override B", "named display is a valid startup override")

let studioBounds = DisplayRect(x: 0, y: 0, width: 1920, height: 1080)
let studio = DisplayDescriptor(displayId: 3, name: "Studio Display", frame: studioBounds,
                               visibleFrame: studioBounds, isPrimary: false)
for (input, normalized) in [("Studio Display", "Studio Display"), ("studio", "studio"),
                            (" Studio Display ", "Studio Display"), ("\tstudio\n", "studio")] {
    let name = try parse(["--display", input]).get().display
    expect(name == normalized,
           "display \(String(reflecting: input)) should parse as \(normalized), got \(String(reflecting: name))")
    let resolved = name.flatMap { ScreenMatcher.resolveTargetDisplay(named: $0, preferredDisplayId: nil, in: [studio]) }
    expect(resolved == studio,
           "display \(String(reflecting: input)) should resolve Studio Display, got \(String(reflecting: resolved?.name))")
}

for (args, scope) in [
    ([], "none"), (["--simulate-read-all"], "all"),
    (["--simulate-read-channel", " all "], #"channel:"all""#),
    (["--simulate-read-channel", "none"], #"channel:"none""#),
    (["--simulate-read-channel", "demo-dm"], "demo-dm"),
    (["--simulate-read-channel", "demo\troom\nnext"], #"channel:"demo\troom\nnext""#),
    (["--simulate-read-channel", "demo room"], #"channel:"demo room""#),
    (["--simulate-read-channel", "demo\u{2028}next"], #"channel:"demo\u{2028}next""#),
    (["--simulate-read-channel", #"channel:"all""#], #"channel:"channel:\"all\"""#),
] {
    Probe.lines.removeAll()
    handleRemoteOptions(try parse(["--dry-run"] + args).get())
    expect(Probe.lines == ["DRY-RUN remote=[] clear=false simulateRead=\(scope) sendTest=false"],
           "dry-run scope \(scope), got \(Probe.lines)")
}
expect(Probe.posts.isEmpty, "dry-run must not post")
Probe.lines.removeAll()
handleRemoteOptions(try parse(["--pause", "--hide", "--clear", "--simulate-read-channel", "all",
                              "--send-test", "--title", "Synthetic"]).get())
expect(Probe.posts.map { $0.0 } == [AppConstants.remoteControlNotificationName, AppConstants.remoteControlNotificationName,
                                    AppConstants.clearNotificationName, AppConstants.simulateReadNotificationName,
                                    AppConstants.testNotificationName], "post each request once in source order")
expect(Probe.posts.first?.1?["command"] as? String == "pause", "preserve remote command payload")
let read = Probe.posts.first { $0.0 == AppConstants.simulateReadNotificationName }?.1
expect(read?["channelId"] as? String == "all" && read?["all"] == nil, "post literal ID instead of all-read")
expect(Probe.lines == [
    "Posted remote command request(s) [pause, hide]; receipt not confirmed.",
    "Posted clear request; receipt not confirmed.",
    "Posted simulate-read request; receipt not confirmed.",
    "Posted test notification request; receipt not confirmed.",
], "report submission without claiming a recipient: \(Probe.lines)")

let bounds = DisplayRect(x: 0, y: 0, width: 800, height: 600)
let saved = DisplayDescriptor(displayId: 1, name: "Saved A", frame: bounds, visibleFrame: bounds, isPrimary: true)
let temporary = DisplayDescriptor(displayId: 2, name: "Override B", frame: bounds, visibleFrame: bounds, isPrimary: false)
let settings = SettingsSnapshot(targetDisplayName: saved.name, targetDisplayId: saved.displayId, cliDisplayOverride: display)
let store = UserDefaultsSettingsStore(saved: settings)

for (connected, resolution) in [([saved, temporary], saved.name), ([temporary], nil)] {
    ScreenBridge.connected = connected
    Probe.lines.removeAll()
    printStatus(settingsStore: store, jsonOutput: false)
    expect(Probe.lines.contains("targetDisplay: Saved A -> \(resolution ?? "disconnected")"), "text resolves saved display only")
    expect(Probe.lines.contains("wapiHost: missing") && Probe.lines.contains("sessionCookie: missing"),
           "text distinguishes an unconfigured host")
    expect(Probe.lines.contains("displayScope: savedSettingsOnly (live --display override not reported)"),
           "text identifies display lookup scope")
    Probe.lines.removeAll()
    printStatus(settingsStore: store, jsonOutput: true)
    let payload = try JSONSerialization.jsonObject(with: Data(Probe.lines.joined().utf8)) as? [String: Any]
    expect(payload?["targetDisplay"] as? String == saved.name, "legacy JSON target key shows saved display")
    expect(payload?["wapiHost"] as? String == "missing" && payload?["sessionCookie"] as? String == "missing",
           "JSON distinguishes an unconfigured host")
    expect(resolution.map { payload?["resolvedDisplay"] as? String == $0 } ?? (payload?["resolvedDisplay"] is NSNull),
           "legacy JSON resolution key is null when saved display is disconnected")
    expect(payload?["displayScope"] as? String == "savedSettingsOnly", "JSON identifies display lookup scope")
}
expect(store.load().cliDisplayOverride == temporary.name && store.load().targetDisplayName == saved.name,
       "status does not write or clear the temporary override")

let installationPath = "/Applications/DoorayBoard.app"
let installationURL = URL(fileURLWithPath: installationPath, isDirectory: true)
let otherPath = "/Users/synthetic/Applications/DoorayBoard.app"
let otherURL = URL(fileURLWithPath: otherPath, isDirectory: true)
let backupPath = "/Applications/DoorayBoard.app.backup"
let backupURL = URL(fileURLWithPath: backupPath, isDirectory: true)
let nonFileURL = URL(string: "https://example.com\(installationPath)")!
for (otherApps, matchingPIDs, allPIDs) in [
    ([], [], []),
    ([NSRunningApplication(processIdentifier: 10, bundleURL: otherURL)], [], [10]),
    ([
        NSRunningApplication(processIdentifier: 10, bundleURL: otherURL),
        NSRunningApplication(processIdentifier: 11, bundleURL: installationURL),
        NSRunningApplication(processIdentifier: 12, bundleURL: nil),
        NSRunningApplication(processIdentifier: 13, bundleURL: backupURL),
        NSRunningApplication(processIdentifier: 14, bundleURL: nonFileURL),
        NSRunningApplication(processIdentifier: 15, bundleURL: installationURL),
    ], [11, 15], [10, 11, 12, 13, 14, 15]),
] {
    // The diagnostic executable is itself from the installed bundle; it must not count.
    NSRunningApplication.running = otherApps + [NSRunningApplication(processIdentifier: getpid(), bundleURL: installationURL)]
    for json in [false, true] {
        Probe.lines.removeAll()
        printStatus(settingsStore: store, jsonOutput: json)
        let output = Probe.lines.joined(separator: "\n")
        for path in [installationPath, otherPath, backupPath] {
            expect(!output.contains(path) && !output.contains(path.replacingOccurrences(of: "/", with: "\\/")),
                   "process diagnostics must not disclose a bundle path")
        }
        if json {
            let payload = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
            expect(payload?["runningPids"] as? [Int] == allPIDs && payload?["isRunning"] as? Bool == !allPIDs.isEmpty,
                   "JSON keeps aggregate process diagnostics for \(allPIDs)")
            expect(payload?["applicationsInstallationPids"] as? [Int] == matchingPIDs,
                   "JSON identifies only processes from /Applications/DoorayBoard.app for \(allPIDs)")
        } else {
            func pidList(_ pids: [Int]) -> String {
                pids.isEmpty ? "none" : pids.map(String.init).joined(separator: ", ")
            }
            expect(Probe.lines.contains("runningPids: \(pidList(allPIDs))"), "text keeps aggregate PID list")
            expect(Probe.lines.contains("applicationsInstallationPids: \(pidList(matchingPIDs))"),
                   "text identifies only processes from /Applications/DoorayBoard.app for \(allPIDs)")
        }
    }
}

let unrelatedDisplay = DisplayDescriptor(displayId: 4, name: "Desk (otherhub:8443)", frame: bounds,
                                         visibleFrame: bounds, isPrimary: false)
DoorayDeepLinkResolver.configuredHost = "inbox.example.invalid"
let displayCases: [(name: String, connected: Bool, credential: Bool)] = [
    ("monitor.private.example", false, false),
    ("Desk (OPS.CORP:8443)", true, false),
    ("http://localhost/screen", false, false),
    ("Desk [2001:db8::2]", true, false),
    ("Desk (displayhub:8443)", true, false),
    ("lab-2:65535", false, false),
    ("Desk 12:34", true, false),
    ("Desk 16:9", true, false),
    ("Monitor: 4", true, false),
    ("A.1 — 192.0.2.5", true, false),
    ("https://example.invalid/panel?view=left", true, false),
    ("https://localhost:fixture-only@example.invalid/", true, true),
    ("https://example.invalid/?access_token=fixture-only", false, true),
    ("SESSION=fixture-only", true, true),
]
for (name, connected, credential) in displayCases {
    let display = DisplayDescriptor(displayId: 3, name: name, frame: bounds, visibleFrame: bounds, isPrimary: false)
    let store = UserDefaultsSettingsStore(saved: SettingsSnapshot(targetDisplayName: name))
    let disconnectedDisplays = [saved, unrelatedDisplay]
    ScreenBridge.connected = connected ? disconnectedDisplays + [display] : disconnectedDisplays
    let label = credential ? "(credential hidden)" : name

    Probe.lines.removeAll()
    printStatus(settingsStore: store, jsonOutput: false)
    expect(Probe.lines.contains("wapiHost: inbox.example.invalid") && Probe.lines.contains("sessionCookie: present"),
           "text reports the selected host and cookie presence only")
    expect(Probe.lines.contains { $0.hasPrefix("connectedDisplays: ") && $0.contains(unrelatedDisplay.name) },
           "text preserves address-shaped names of non-target displays")
    expect(!Probe.lines.contains { $0.contains("fixture-only") }, "text must not print credentials")
    expect(Probe.lines.contains("targetDisplay: \(label) -> \(connected ? label : "disconnected")"),
           "text reports the matching state and safe label for \(name)")
    if connected {
        expect(Probe.lines.contains { $0.hasPrefix("connectedDisplays: ") && $0.hasSuffix("; \(label) (800x600, secondary)") },
               "text retains connected display metadata and a safe label for \(name)")
    }

    Probe.lines.removeAll()
    printStatus(settingsStore: store, jsonOutput: true)
    let output = Probe.lines.joined()
    let payload = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any]
    expect(payload?["wapiHost"] as? String == "inbox.example.invalid" && payload?["sessionCookie"] as? String == "present",
           "JSON reports the selected host and cookie presence only")
    expect(!output.contains("fixture-only"), "JSON must not print credentials")
    expect(payload?["targetDisplay"] as? String == label, "JSON retains a safe target label for \(name)")
    expect(connected ? (payload?["resolvedDisplay"] as? String == label) : (payload?["resolvedDisplay"] is NSNull),
           "JSON retains the resolved label or disconnection for \(name)")
    let displays = payload?["connectedDisplays"] as? [[String: Any]]
    expect(displays?.first?["name"] as? String == saved.name, "JSON retains ordinary connected display names")
    expect(displays?[1]["name"] as? String == unrelatedDisplay.name, "JSON retains non-target display names")
    if connected {
        expect(displays?.last?["name"] as? String == label && displays?.last?["width"] as? Int == 800,
               "JSON retains connected display metadata and a safe label for \(name)")
    }
    expect(store.load().targetDisplayName == name, "status does not change the configured name")
}
DoorayDeepLinkResolver.configuredHost = nil
NSRunningApplication.running = [.init(processIdentifier: 55, bundleURL: installationURL)]
let home = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let messengerLog = home.appendingPathComponent(AppConstants.doorayLogFileRelativePath)
try FileManager.default.createDirectory(at: messengerLog.deletingLastPathComponent(), withIntermediateDirectories: true)
try Data("synthetic old record".utf8).write(to: messengerLog)
Probe.profile = home.path
let readinessLog = home.appendingPathComponent(AppConstants.appLogFileRelativePath)
try FileManager.default.createDirectory(at: readinessLog.deletingLastPathComponent(), withIntermediateDirectories: true)
let readinessLogger = ConsoleLogger(filePath: readinessLog.path, launchContext: fixtureLaunch(pid: 55))
readinessLogger.log("thread-socket", "pong", fields: [:])
let watchedFile = try FileHandle(forReadingFrom: messengerLog)
let messengerLogReady = ReadSyncReadiness.messengerLogReady(in: watchedFile)!
try watchedFile.close()

for source in [ReadSyncSource.stopped, .messengerLog] {
    readinessLogger.log(source == .messengerLog ? messengerLogReady : ReadSyncReadiness.messengerLog.record(false))
    readinessLogger.flush()
    Probe.lines.removeAll()
    printStatus(settingsStore: store, jsonOutput: false)
    expect(Probe.lines.contains { $0.hasPrefix("readSync: \(source.rawValue) (messengerLog=present)") },
           "text reports file presence separately from an active source in low-power mode")
    Probe.lines.removeAll()
    printStatus(settingsStore: store, jsonOutput: true)
    let readStatus = try JSONSerialization.jsonObject(with: Data(Probe.lines.joined().utf8)) as? [String: Any]
    expect(readStatus?["readSync"] as? String == source.rawValue && readStatus?["messengerLog"] as? String == "present",
           "JSON reports file presence separately from an active source in low-power mode")
}

// Cross the status read budget without approaching the logger's rotation limit.
@MainActor func checkReadiness(_ source: ReadSyncSource, _ scenario: String, statusVisible: Bool) throws {
    for json in [false, true] {
        Probe.lines.removeAll()
        printStatus(settingsStore: store, jsonOutput: json)
        if json {
            let status = try JSONSerialization.jsonObject(with: Data(Probe.lines.joined().utf8)) as? [String: Any]
            expect(status?["readSync"] as? String == source.rawValue, "\(scenario): JSON reports recorded readiness")
            let connection = status?["lastConnectionStatus"] as? String
            expect((connection?.hasSuffix("event=status state=connected") == true) == statusVisible,
                   "\(scenario): JSON does not expand the ordinary log read budget")
        } else {
            expect(Probe.lines.contains { $0.hasPrefix("readSync: \(source.rawValue) (messengerLog=present)") },
                   "\(scenario): text reports recorded readiness")
            expect(Probe.lines.contains { $0.hasPrefix("lastConnectionStatus:") && $0.hasSuffix("event=status state=connected") }
                   == statusVisible, "\(scenario): text does not expand the ordinary log read budget")
        }
    }
}

readinessLogger.log("app", "started", fields: ["pid": .number(55)])
readinessLogger.log("connection", "status", fields: ["state": "connected"])
readinessLogger.log(ReadSyncReadiness.server.record(true))
readinessLogger.log(messengerLogReady)
readinessLogger.flush()
try checkReadiness(.serverAndMessengerLog, "before the log budget", statusVisible: true)

let fields = Dictionary(uniqueKeysWithValues: (0..<20).map { ("count\($0)", LogValue.number(Int64.max)) })
let ordinaryEvent = LogEvent("board", "renderRequested", fields: fields)
@MainActor func fillLogBeyondDiagnosticBudget() throws {
    func logSize() throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: readinessLog.path)
        return attributes[.size] as? Int ?? 0
    }
    let before = try logSize()
    for _ in 0..<1_000 { readinessLogger.log(ordinaryEvent) }
    readinessLogger.flush()
    expect(try logSize() - before > 513 * 1024, "ordinary records exceed the diagnostic budget without rotating")
}

try fillLogBeyondDiagnosticBudget()
try checkReadiness(.serverAndMessengerLog, "after ordinary records age out", statusVisible: false)
readinessLogger.log(ReadSyncReadiness.server.record(false))
try fillLogBeyondDiagnosticBudget()
try checkReadiness(.messengerLog, "after server readiness is withdrawn", statusVisible: false)

let rotatedLog = messengerLog.appendingPathExtension("old")
try FileManager.default.moveItem(at: messengerLog, to: rotatedLog)
try Data("synthetic old record".utf8).write(to: messengerLog)
try checkReadiness(.stopped, "replacement before the watcher polls", statusVisible: false)
try FileManager.default.removeItem(at: messengerLog)
try FileManager.default.moveItem(at: rotatedLog, to: messengerLog)
try checkReadiness(.messengerLog, "original readable file", statusVisible: false)

NSRunningApplication.running = [.init(processIdentifier: 56, bundleURL: installationURL)]
try checkReadiness(.stopped, "previous run", statusVisible: false)

exit(Probe.failures == 0 ? 0 : 1)
SWIFT
} > "$work/main.swift"

swiftc -j 2 -swift-version 6 -warnings-as-errors -whole-module-optimization -package-name DoorayBoard \
    -emit-library -static -emit-module -module-name DoorayBoardCore \
    -emit-module-path "$work/DoorayBoardCore.swiftmodule" \
    Sources/DoorayBoardCore/*.swift -o "$work/libDoorayBoardCore.a"
swiftc -j 2 -swift-version 6 -warnings-as-errors -package-name DoorayBoard -I "$work" \
    "$work/main.swift" Sources/DoorayBoard/CLIOptions.swift Sources/DoorayBoardAdapters/ConsoleLogger.swift \
    Sources/DoorayBoardAdapters/SystemClock.swift Sources/DoorayBoardAdapters/OperationMemoryMeter.swift \
    "$work/libDoorayBoardCore.a" -o "$work/cli-probe"
"$work/cli-probe" "$work/profiles"
