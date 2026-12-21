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
        let bundle = directory.appendingPathComponent("Applications/DoorayBoard.app").path
        let prompt = AppDelegate.inAppUpdateDestinationDescription(bundlePath: bundle)
        precondition(prompt.contains(bundle), "the update prompt must identify the current app in the user's Applications folder")
        let pid = ProcessInfo.processInfo.processIdentifier
        var calls: [String] = []
        func run(_ process: Process, launchdOutput: String, helperFails: Bool = false) throws {
            switch process.executableURL?.path {
            case "/bin/launchctl":
                // Feed synthetic job output through the real lookup without invoking launchctl.
                precondition(process.arguments == ["print", "gui/\(getuid())/\(AppConstants.bundleID)"])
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

        let unrelated = ""
        func launchdJob(pid: Int32, properties: String) -> String {
            """
            gui/\(getuid())/\(AppConstants.bundleID) = {
                pid = \(pid)
                properties = \(properties)
            }
            """
        }
        let otherPID = launchdJob(pid: pid + 1, properties: "keepalive | runatload")
        let terminate = { calls.append("terminate") }
        if CommandLine.arguments.contains("--restart-policy") {
            let runAtLoadOnly = launchdJob(pid: pid, properties: "runatload | inferred program")
            try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: runAtLoadOnly) }, terminate: terminate)
            guard calls == ["helper", "terminate"] else {
                FileHandle.standardError.write(Data("RunAtLoad without KeepAlive: expected helper then terminate, got \(calls)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: unrelated) }, terminate: terminate)
        precondition(calls == ["helper", "terminate"], "a stale plist must not suppress restart")

        calls.removeAll()
        try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: otherPID) }, terminate: terminate)
        precondition(calls == ["helper", "terminate"], "a loaded job with a different PID does not own this process")

        calls.removeAll()
        let current = launchdJob(pid: pid, properties: "keepalive | runatload | inferred program")
        try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: current) }, terminate: terminate)
        precondition(calls == ["terminate"], "a managed instance should let launchd restart it")

        calls.removeAll()
        do {
            try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { try run($0, launchdOutput: unrelated, helperFails: true) }, terminate: terminate)
            preconditionFailure("helper startup failure must be reported")
        } catch is HelperStartFailed {
            precondition(calls == ["helper"], "keep the current process alive when the helper fails")
        }

        let parentTimesOut = CommandLine.arguments.contains("--parent-timeout")
        let parentMarker = directory.appendingPathComponent("parent-running")
        try Data().write(to: parentMarker)
        let fakeOpen = directory.appendingPathComponent("fake-open")
        try "#!/bin/bash\nprintf '%s\\n' \"$1\"\nexit 23\n".write(to: fakeOpen, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeOpen.path)
        let gate = Pipe()
        let attemptedBundle = Pipe()
        let guidance = Pipe()
        var shell: Process?
        try app.relaunchAfterInAppUpdate(bundlePath: bundle, run: { process in
            guard process.executableURL?.path == "/bin/sh" else {
                try run(process, launchdOutput: unrelated)
                return
            }
            var arguments = process.arguments!
            // Run the helper with a synthetic parent and no live process or UI operations.
            arguments[1] = """
                IFS= read -r released || exit 98
                parent_marker=$3
                kill() { [ -f "$parent_marker" ]; }
                wait_for_parent() { :; }
                show_alert() {
                    for arg do last=$arg; done
                    printf 'alert:%s\\n' "$last" >&2
                }
                """ + "\n" + arguments[1]
                    .replacingOccurrences(of: "/usr/bin/open", with: "\"$4\"")
                    .replacingOccurrences(of: "/usr/bin/osascript", with: "show_alert")
                    .replacingOccurrences(of: "/bin/sleep", with: "wait_for_parent")
            arguments += [parentMarker.path, fakeOpen.path]
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = arguments
            process.standardInput = gate
            process.standardOutput = attemptedBundle
            process.standardError = guidance
            try process.run()
            shell = process
        }, terminate: {
            if !parentTimesOut { try! FileManager.default.removeItem(at: parentMarker) }
            gate.fileHandleForWriting.write(Data("start helper\n".utf8))
            gate.fileHandleForWriting.closeFile()
        })
        let child = shell!
        child.waitUntilExit()
        let openedBundle = String(decoding: attemptedBundle.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        precondition(openedBundle == (parentTimesOut ? "" : "\(bundle)\n"),
                     "the helper must attempt to open the updated bundle only after its parent exits")
        let diagnostic = String(decoding: guidance.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if child.terminationStatus == 0 || !diagnostic.contains("직접 열어 주세요") || !diagnostic.contains("alert:\(bundle)\n") {
            let reason = parentTimesOut ? "parent timeout" : "open failure"
            let failure = "Expected manual restart guidance after \(reason); helper exit \(child.terminationStatus), stderr: \(String(reflecting: diagnostic))\n"
            FileHandle.standardError.write(Data(failure.utf8))
            exit(EXIT_FAILURE)
        }
    }
}
