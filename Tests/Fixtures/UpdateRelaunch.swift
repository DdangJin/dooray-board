import DoorayBoardAdapters
import DoorayBoardCore
import Foundation

@main
struct UpdateRelaunchFixture {
    @MainActor
    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let agents = directory.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        let plist = agents.appendingPathComponent("\(AppConstants.bundleID).plist")
        try Data().write(to: plist)
        let suite = "UpdateRelaunchFixture-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppDelegate(settingsStore: UserDefaultsSettingsStore(defaults: defaults),
                              logger: ConsoleLogger(filePath: directory.appendingPathComponent("app.log").path))
        let loginItemManager = ServiceManagementLoginItemManager(homeDirectory: directory.path)
        precondition(loginItemManager.legacyLaunchAgentPath == nil, "an empty stale plist is not a configured job")

        struct HelperStartFailed: Error {}
        let bundle = directory.appendingPathComponent("Updated DoorayBoard.app").path
        let pid = ProcessInfo.processInfo.processIdentifier
        var calls: [String] = []
        func run(_ process: Process, launchdOutput: String, helperFails: Bool = false) throws {
            switch process.executableURL?.path {
            case "/bin/launchctl":
                // Feed synthetic job output through the real lookup without invoking launchctl.
                process.executableURL = URL(fileURLWithPath: "/usr/bin/printf")
                process.arguments = ["%s", launchdOutput]
                try process.run()
            case "/bin/sh":
                precondition(process.arguments?.last == bundle, "helper must open the updated bundle")
                calls.append("helper")
                if helperFails { throw HelperStartFailed() }
            default:
                preconditionFailure("unexpected subprocess")
            }
        }

        let unrelated = "\(pid)\t0\tother.service\n"
        let otherPID = "\(pid + 1)\t0\t\(AppConstants.bundleID)\n"
        let terminate = { calls.append("terminate") }
        try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: unrelated) }, terminate: terminate)
        precondition(calls == ["helper", "terminate"], "a stale plist must not suppress restart")

        calls.removeAll()
        try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: otherPID) }, terminate: terminate)
        precondition(calls == ["helper", "terminate"], "a loaded job with a different PID does not own this process")

        calls.removeAll()
        let current = "\(pid)\t0\t\(AppConstants.bundleID)\n"
        try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: current) }, terminate: terminate)
        precondition(calls == ["terminate"], "a managed instance should let launchd restart it")

        calls.removeAll()
        do {
            try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: unrelated, helperFails: true) }, terminate: terminate)
            preconditionFailure("helper startup failure must be reported")
        } catch is HelperStartFailed {
            precondition(calls == ["helper"], "keep the current process alive when the helper fails")
        }
    }
}
