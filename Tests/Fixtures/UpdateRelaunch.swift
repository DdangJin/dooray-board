import DoorayBoardAdapters
import DoorayBoardCore
import Foundation

@main
struct UpdateRelaunchFixture {
    @MainActor
    static func main() async throws {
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
        @Sendable func runLookup(_ process: Process, output: String) throws {
            // Feed synthetic job output through the real lookup without invoking launchctl.
            precondition(!Thread.isMainThread, "launchctl probing must not occupy the main thread")
            precondition(process.executableURL?.path == "/bin/launchctl")
            precondition(process.arguments == ["print", "gui/\(getuid())/\(AppConstants.bundleID)"])
            process.executableURL = URL(fileURLWithPath: "/usr/bin/printf")
            process.arguments = ["%s", output]
            try process.run()
        }
        func runHelper(_ process: Process) {
            precondition(process.executableURL?.path == "/bin/sh")
            precondition(process.arguments?.last == bundle, "helper must open the updated bundle")
            calls.append("helper")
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
        if CommandLine.arguments.contains("--stalled-stdout") {
            let completeLookingJob = launchdJob(pid: pid, properties: "keepalive | runatload")
            let releaseWriter = DispatchSemaphore(value: 0)
            let writerReleased = DispatchSemaphore(value: 0)
            try await app.relaunchAfterInAppUpdate(bundlePath: bundle, runLookup: { process in
                // Withhold EOF independently of the short-lived producer. A bounded
                // watchdog releases the descriptor even if the test regresses.
                let output = process.standardOutput as! Pipe
                let writer = fcntl(output.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 0)
                precondition(writer >= 0)
                DispatchQueue.global().async {
                    _ = releaseWriter.wait(timeout: .now() + .seconds(3))
                    _ = close(writer)
                    writerReleased.signal()
                }
                try runLookup(process, output: completeLookingJob)
                process.waitUntilExit() // Reap the producer before exercising the timeout; no signal is sent.
            }, runHelper: runHelper, terminate: terminate)
            let returnedBeforeEOF = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    let beforeEOF = writerReleased.wait(timeout: .now()) == .timedOut
                    if beforeEOF {
                        releaseWriter.signal()
                        writerReleased.wait()
                    }
                    continuation.resume(returning: beforeEOF)
                }
            }
            guard calls == ["helper", "terminate"], returnedBeforeEOF else {
                FileHandle.standardError.write(Data("Stalled launchctl stdout: expected helper and termination before EOF, got \(calls)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        if CommandLine.arguments.contains("--restart-policy") {
            let runAtLoadOnly = launchdJob(pid: pid, properties: "runatload | inferred program")
            try await app.relaunchAfterInAppUpdate(bundlePath: bundle, runLookup: { try runLookup($0, output: runAtLoadOnly) },
                                                   runHelper: runHelper, terminate: terminate)
            guard calls == ["helper", "terminate"] else {
                FileHandle.standardError.write(Data("RunAtLoad without KeepAlive: expected helper then terminate, got \(calls)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        try await app.relaunchAfterInAppUpdate(bundlePath: bundle, runLookup: { try runLookup($0, output: unrelated) },
                                               runHelper: runHelper, terminate: terminate)
        precondition(calls == ["helper", "terminate"], "a stale plist must not suppress restart")

        calls.removeAll()
        try await app.relaunchAfterInAppUpdate(bundlePath: bundle, runLookup: { try runLookup($0, output: otherPID) },
                                               runHelper: runHelper, terminate: terminate)
        precondition(calls == ["helper", "terminate"], "a loaded job with a different PID does not own this process")

        calls.removeAll()
        let current = launchdJob(pid: pid, properties: "keepalive | runatload | inferred program")
        try await app.relaunchAfterInAppUpdate(bundlePath: bundle, runLookup: { try runLookup($0, output: current) },
                                               runHelper: runHelper, terminate: terminate)
        precondition(calls == ["terminate"], "a managed instance should let launchd restart it")

        calls.removeAll()
        do {
            try await app.relaunchAfterInAppUpdate(bundlePath: bundle, runLookup: { try runLookup($0, output: unrelated) },
                                                   runHelper: { process in
                runHelper(process)
                throw HelperStartFailed()
            }, terminate: terminate)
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
        try await app.relaunchAfterInAppUpdate(bundlePath: bundle, runLookup: { try runLookup($0, output: unrelated) },
                                               runHelper: { process in
            precondition(process.executableURL?.path == "/bin/sh")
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
