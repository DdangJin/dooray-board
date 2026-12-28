import DoorayBoardAdapters
import DoorayBoardCore
import Foundation

@main
struct UpdateRelaunchFixture {
    private struct FixtureUpdater: AppUpdaterPort {
        let installed: AppUpdateInstallResult
        let failNewerInstall: Bool
        let currentVersion = "1.15.0"
        let inPlaceInstallRefusal: AppUpdateError? = nil

        func checkLatestRelease(
            completion: @escaping @Sendable (Result<AppReleaseInfo?, AppUpdateError>) -> Void
        ) {
            preconditionFailure("unexpected update check")
        }

        func installUpdate(
            release: AppReleaseInfo,
            completion: @escaping @Sendable (Result<AppUpdateInstallResult, AppUpdateError>) -> Void
        ) {
            if release.version == installed.installedVersion {
                completion(.success(installed))
            } else {
                precondition(release.version == "1.17.0")
                // Either fail without modifying the bundle or hold the second install.
                if failNewerInstall { completion(.failure(.installFailed("fixture failure"))) }
            }
        }
    }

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
        let loginItemManager = ServiceManagementLoginItemManager(homeDirectory: directory.path)
        precondition(loginItemManager.legacyLaunchAgentPath == nil, "an empty stale plist is not a configured job")

        struct HelperStartFailed: Error {}
        let bundleURL = directory.appendingPathComponent("Applications With Spaces/DoorayBoard.app")
        let bundle = bundleURL.path
        let version = "1.16.0"
        let executable = bundleURL.appendingPathComponent("Contents/MacOS/DoorayBoard")
        let originalExecutable = Data("original".utf8)
        func writeMetadata(change: (inout [String: Any]) -> Void = { _ in }) throws {
            var plist: [String: Any] = [
                "CFBundleIdentifier": AppConstants.bundleID, "CFBundleShortVersionString": version,
                "CFBundleVersion": version, "CFBundleExecutable": "DoorayBoard",
            ]
            change(&plist)
            let metadata = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            try metadata.write(to: bundleURL.appendingPathComponent("Contents/Info.plist"))
        }
        func createBundle() throws {
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try originalExecutable.write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            try writeMetadata()
        }
        try createBundle()
        var entry = stat()
        precondition(lstat(bundle, &entry) == 0)
        let installed = AppUpdateInstallResult(
            installedVersion: version, bundlePath: bundle,
            bundleFileIdentity: "\(entry.st_dev):\(entry.st_ino):\(entry.st_birthtimespec.tv_sec)",
            executableEvidence: UpdateExecutableEvidence.token(at: executable)!
        )
        let mode = CommandLine.arguments.dropFirst(2).first ?? ""
        let failNewerInstall = mode.hasPrefix("--failed-install-during-")
        let app = AppDelegate(settingsStore: UserDefaultsSettingsStore(defaults: defaults),
                              logger: ConsoleLogger(filePath: directory.appendingPathComponent("app.log").path),
                              updater: FixtureUpdater(installed: installed, failNewerInstall: failNewerInstall))
        func replaceBundle() throws {
            try FileManager.default.moveItem(at: bundleURL, to: bundleURL.appendingPathExtension("moved"))
            try createBundle()
        }
        func changeExecutable(overwrite: Bool) throws {
            var previous = stat()
            precondition(lstat(executable.path, &previous) == 0)
            if overwrite {
                let writer = try FileHandle(forWritingTo: executable)
                defer { try! writer.close() }
                try writer.write(contentsOf: Data("modified".utf8))
            } else {
                let replacement = executable.appendingPathExtension("replacement")
                try originalExecutable.write(to: replacement)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: replacement.path)
                precondition(rename(replacement.path, executable.path) == 0)
            }
            var changed = stat()
            precondition(lstat(executable.path, &changed) == 0)
            precondition((changed.st_ino == previous.st_ino) == overwrite && changed.st_size == previous.st_size)
        }
        let releasePage = URL(string: "https://github.com/example/repo/releases")!
        let release = AppReleaseInfo(
            tagName: "v\(version)", version: version, releasePageURL: releasePage,
            dmgDownloadURL: releasePage.appendingPathComponent("DoorayBoard.dmg"),
            dmgFilename: "DoorayBoard.dmg",
            sha256SumsURL: releasePage.appendingPathComponent("SHA256SUMS.txt")
        )
        func prompt(refusal: AppUpdateError?) -> (allowsInPlaceInstall: Bool, informativeText: String) {
            AppDelegate.updateChoiceContent(for: release, currentVersion: "1.15.0", refusal: refusal, bundlePath: bundle)
        }
        let eligiblePrompt = prompt(refusal: nil)
        precondition(eligiblePrompt.allowsInPlaceInstall)
        precondition(eligiblePrompt.informativeText.contains(bundle),
                     "the update prompt must identify the current app in the user's Applications folder")
        let permissionPrompt = prompt(refusal: .unwritableInstallDirectory)
        precondition(!permissionPrompt.allowsInPlaceInstall && permissionPrompt.informativeText.contains("쓰기 권한"))
        precondition(permissionPrompt.informativeText.contains("읽기"))
        let locationPrompt = prompt(refusal: .notEligibleBundlePath)
        precondition(!locationPrompt.allowsInPlaceInstall && locationPrompt.informativeText.contains("~/Applications"))
        precondition(!locationPrompt.informativeText.contains("쓰기 권한"))
        precondition(permissionPrompt.informativeText.contains("GitHub 릴리즈 페이지"))
        precondition(locationPrompt.informativeText.contains("GitHub 릴리즈 페이지"))
        let pid = ProcessInfo.processInfo.processIdentifier
        var calls: [String] = []
        @Sendable func runLookup(_ process: Process, output: String) throws {
            // Feed synthetic job output through the real lookup without invoking launchctl.
            precondition(!Thread.isMainThread, "launchctl probing must not occupy the main thread")
            precondition(process.executableURL?.path == "/bin/launchctl")
            precondition(process.arguments == ["print", "gui/\(getuid())/\(AppConstants.bundleID)"])
            process.executableURL = URL(fileURLWithPath: "/usr/bin/printf")
            process.arguments = ["%s", output]
            try process.run() // The production lookup must observe both EOF and successful exit.
        }
        func runHelper(_ process: Process) {
            precondition(process.executableURL?.path == "/bin/bash")
            precondition(process.arguments?[4] == bundle, "helper must open the updated bundle")
            calls.append("helper")
        }

        let unrelated = ""
        func launchdJob(pid: Int32, properties: String, program: String? = nil, argumentsOnly: Bool = false) -> String {
            let declaredProgram = argumentsOnly ? "" : "\tprogram = \(program ?? executable.path)\n"
            return """
            gui/\(getuid())/\(AppConstants.bundleID) = {
            \(declaredProgram)\targuments = {
            \t\t\(executable.path)
            \t}
            \tpid = \(pid)
            \tproperties = \(properties)
            }
            """
        }
        let otherPID = launchdJob(pid: pid + 1, properties: "keepalive | runatload")
        let terminate = { calls.append("terminate") }
        let current = launchdJob(pid: pid, properties: "keepalive | runatload | inferred program")
        let duringManagedLookup = mode.hasSuffix("-during-managed-lookup")
        if duringManagedLookup || mode.hasSuffix("-during-fallback-lookup") {
            let coordinator = app.sessionCoordinator
            let page = URL(string: "https://example.invalid/releases")!
            let first = AppReleaseInfo(tagName: "v\(version)", version: version, releasePageURL: page)
            let newer = AppReleaseInfo(tagName: "v1.17.0", version: "1.17.0", releasePageURL: page)
            let result = await withCheckedContinuation { continuation in
                coordinator.installUpdateInApp(first) { continuation.resume(returning: $0) }
            }
            precondition(result == .success(installed) && coordinator.updateStatus == .restartRequired(installed))
            let output = duringManagedLookup ? current : unrelated
            var blocked = false
            do {
                try await app.relaunchAfterInAppUpdate(installed, runLookup: { process in
                    // Check before synchronously entering the main queue, not after.
                    precondition(!Thread.isMainThread, "launchctl probing must not occupy the main thread")
                    let completed = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async {
                        coordinator.installUpdateInApp(newer) { result in
                            precondition(failNewerInstall && result == .failure(.installFailed("fixture failure")))
                            precondition(coordinator.updateStatus == .updateAvailable(newer))
                            completed.signal()
                        }
                        precondition(coordinator.updateStatus == .installing(version: newer.version))
                        if !failNewerInstall { completed.signal() }
                    }
                    precondition(completed.wait(timeout: .now() + .seconds(30)) == .success,
                                 "the newer install did not reach the expected state during lookup")
                    try runLookup(process, output: output)
                }, runHelper: runHelper, terminate: terminate)
            } catch {
                blocked = true
            }
            let expectedStatus: AppUpdateStatus = failNewerInstall ? .updateAvailable(newer) : .installing(version: newer.version)
            guard blocked, calls.isEmpty, coordinator.updateStatus == expectedStatus else {
                FileHandle.standardError.write(Data("Restart was not invalidated by newer install during lookup: \(calls)\n".utf8))
                exit(EXIT_FAILURE)
            }
            if failNewerInstall {
                try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: output) },
                                                       runHelper: runHelper, terminate: terminate)
                precondition(calls == (duringManagedLookup ? ["terminate"] : ["helper", "terminate"]),
                             "a fresh restart request must work after a newer install fails")
            }
            return
        }
        if mode == "--restart-program" {
            let launcher = directory.appendingPathComponent("missing-launcher").path
            precondition(!FileManager.default.fileExists(atPath: launcher))
            let unsupported = launchdJob(pid: pid, properties: "keepalive | runatload", program: launcher)
            do {
                try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: unsupported) },
                                                       runHelper: runHelper, terminate: terminate)
                FileHandle.standardError.write(Data("Restart trusted the missing launcher instead of validating the declared program: \(calls)\n".utf8))
                exit(EXIT_FAILURE)
            } catch {
                precondition(calls.isEmpty, "an unsupported owning job must block helper launch and termination")
            }
            let argumentsOnly = launchdJob(pid: pid, properties: "keepalive | runatload | inferred program", argumentsOnly: true)
            try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: argumentsOnly) },
                                                   runHelper: runHelper, terminate: terminate)
            precondition(calls == ["terminate"], "the first argument identifies the program if none was declared")
            return
        }
        if CommandLine.arguments.contains("--settings-stale-target") {
            // A different installation at the remembered path may declare the same ID and version.
            try replaceBundle()
            do {
                try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: current) },
                                                       runHelper: runHelper, terminate: terminate)
            } catch {
                precondition(calls.isEmpty, "must keep the running app alive when the installed target changed")
                return
            }
            FileHandle.standardError.write(Data("Settings restart accepted a replaced bundle: \(calls)\n".utf8))
            exit(EXIT_FAILURE)
        }
        if let change = CommandLine.arguments.last, change.hasPrefix("--settings-") || change.hasPrefix("--fallback-") {
            try changeExecutable(overwrite: change.contains("overwritten"))
            let output = change.hasPrefix("--settings-") ? current : unrelated
            do {
                try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: output) },
                                                       runHelper: runHelper, terminate: terminate)
            } catch {
                precondition(calls.isEmpty, "must keep the running app alive when the installed executable changed")
                return
            }
            FileHandle.standardError.write(Data("Restart accepted a changed executable: \(calls)\n".utf8))
            exit(EXIT_FAILURE)
        }
        if CommandLine.arguments.contains("--stalled-stdout") {
            let completeLookingJob = launchdJob(pid: pid, properties: "keepalive | runatload")
            let writerStarted = DispatchSemaphore(value: 0)
            let releaseWriter = DispatchSemaphore(value: 0)
            let (writerResult, writerFinished) = AsyncStream<Bool>.makeStream()
            do {
                defer { releaseWriter.signal() }
                try await app.relaunchAfterInAppUpdate(installed, runLookup: { process in
                    // Withhold EOF independently of the short-lived producer. A bounded
                    // watchdog releases the descriptor even if the test regresses.
                    let output = process.standardOutput as! Pipe
                    let writer = fcntl(output.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 0)
                    precondition(writer >= 0)
                    writerStarted.signal()
                    DispatchQueue.global().async {
                        let releasedByTest = releaseWriter.wait(timeout: .now() + .seconds(30)) == .success
                        _ = close(writer)
                        writerFinished.yield(releasedByTest)
                        writerFinished.finish()
                    }
                    try runLookup(process, output: completeLookingJob)
                }, runHelper: runHelper, terminate: terminate)
                precondition(writerStarted.wait(timeout: .now()) == .success, "expected a real lookup with stdout held open")
            }
            var writer = writerResult.makeAsyncIterator()
            let returnedBeforeEOF = await writer.next()
            guard calls == ["helper", "terminate"], returnedBeforeEOF == true else {
                FileHandle.standardError.write(Data("Stalled launchctl stdout: expected helper and termination before EOF, got \(calls)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        if CommandLine.arguments.contains("--restart-policy") {
            let runAtLoadOnly = launchdJob(pid: pid, properties: "runatload | inferred program")
            try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: runAtLoadOnly) },
                                                   runHelper: runHelper, terminate: terminate)
            guard calls == ["helper", "terminate"] else {
                FileHandle.standardError.write(Data("RunAtLoad without KeepAlive: expected helper then terminate, got \(calls)\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        if mode.isEmpty {
            try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: unrelated) },
                                                   runHelper: runHelper, terminate: terminate)
            precondition(calls == ["helper", "terminate"], "a stale plist must not suppress restart")

            calls.removeAll()
            try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: otherPID) },
                                                   runHelper: runHelper, terminate: terminate)
            precondition(calls == ["helper", "terminate"], "a loaded job with a different PID does not own this process")

            calls.removeAll()
            try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: current) },
                                                   runHelper: runHelper, terminate: terminate)
            precondition(calls == ["terminate"], "a managed instance should let launchd restart it")

            calls.removeAll()
            do {
                try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: unrelated) },
                                                       runHelper: { process in
                    runHelper(process)
                    throw HelperStartFailed()
                }, terminate: terminate)
                preconditionFailure("helper startup failure must be reported")
            } catch is HelperStartFailed {
                precondition(calls == ["helper"], "keep the current process alive when the helper fails")
            }
        }

        let parentTimesOut = CommandLine.arguments.contains("--parent-timeout")
        let helperTargetReplaced = CommandLine.arguments.contains("--helper-stale-target")
        let helperExecutableOverwritten = CommandLine.arguments.contains("--helper-overwritten-executable")
        let helperExecutableChanged = helperExecutableOverwritten || CommandLine.arguments.contains("--helper-replaced-executable")
        let unrelatedIdentifier = CommandLine.arguments.contains("--helper-stale-metadata")
        let wrongType = CommandLine.arguments.contains("--helper-wrong-type")
        let newlineKey = CommandLine.arguments.first { $0.hasPrefix("--helper-lf-") }?.dropFirst("--helper-lf-".count)
        let helperMetadataChanged = unrelatedIdentifier || wrongType || newlineKey != nil
        let targetChanged = helperTargetReplaced || helperMetadataChanged || helperExecutableChanged
        precondition(mode.isEmpty || parentTimesOut || targetChanged, "unrecognized fixture mode: \(mode)")
        let parentMarker = directory.appendingPathComponent("parent-running")
        try Data().write(to: parentMarker)
        let fakeOpen = directory.appendingPathComponent("fake-open")
        try "#!/bin/bash\nprintf '%s\\n' \"$1\"\nexit 23\n".write(to: fakeOpen, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeOpen.path)
        let gate = Pipe()
        // Use files so child exit never depends on draining a pipe after the wait.
        let attemptedBundle = directory.appendingPathComponent("helper.stdout")
        let guidance = directory.appendingPathComponent("helper.stderr")
        try Data().write(to: attemptedBundle)
        try Data().write(to: guidance)
        let (shellExit, shellFinished) = AsyncStream<Int32>.makeStream()
        var helper: Process?
        var handedOff = false
        defer {
            if !handedOff { try? gate.fileHandleForWriting.close() }
        }
        try await app.relaunchAfterInAppUpdate(installed, runLookup: { try runLookup($0, output: unrelated) },
                                               runHelper: { process in
            precondition(process.executableURL?.path == "/bin/bash")
            var arguments = process.arguments!
            // Run the helper with a synthetic parent and no live process or UI operations.
            arguments[1] = """
                IFS= read -r released || exit 98
                parent_marker=$7
                kill() { [ -f "$parent_marker" ]; }
                parent_polls=0
                wait_for_parent() {
                    parent_polls=$((parent_polls + 1))
                    [ "$parent_polls" -le 100 ] || exit 97
                }
                show_alert() {
                    for arg do last=$arg; done
                    printf 'alert:%s\\n' "$last" >&2
                }
                """ + "\n" + arguments[1]
                    .replacingOccurrences(of: "/usr/bin/open", with: "\"$8\"")
                    .replacingOccurrences(of: "/usr/bin/osascript", with: "show_alert")
                    .replacingOccurrences(of: "/bin/sleep", with: "wait_for_parent")
            arguments += [parentMarker.path, fakeOpen.path]
            process.arguments = arguments
            process.standardInput = gate
            process.standardOutput = try FileHandle(forWritingTo: attemptedBundle)
            process.standardError = try FileHandle(forWritingTo: guidance)
            process.terminationHandler = { child in
                shellFinished.yield(child.terminationStatus)
                shellFinished.finish()
            }
            try process.run()
            helper = process
        }, terminate: {
            precondition(helper != nil, "the helper must start before handing off the installed target")
            if helperTargetReplaced { try! replaceBundle() }
            if helperExecutableChanged { try! changeExecutable(overwrite: helperExecutableOverwritten) }
            if helperMetadataChanged {
                try! writeMetadata { plist in
                    if let newlineKey {
                        let key = String(newlineKey)
                        plist[key] = (plist[key] as! String) + "\n"
                    } else if wrongType {
                        plist["CFBundleIdentifier"] = Data(AppConstants.bundleID.utf8)
                    } else {
                        plist["CFBundleIdentifier"] = "com.example.other-app"
                    }
                }
            }
            if !parentTimesOut { try! FileManager.default.removeItem(at: parentMarker) }
            gate.fileHandleForWriting.write(Data("start helper\n".utf8))
            gate.fileHandleForWriting.closeFile()
            handedOff = true
        })
        guard let helper, handedOff else { preconditionFailure("expected the fallback restart helper and handoff") }
        var shell = shellExit.makeAsyncIterator()
        guard let status = await shell.next() else { preconditionFailure("missing helper exit status") }
        precondition(helper.terminationReason == .exit, "the helper must exit normally")
        let openedBundle = try String(contentsOf: attemptedBundle, encoding: .utf8)
        let diagnostic = try String(contentsOf: guidance, encoding: .utf8)
        if targetChanged {
            guard openedBundle.isEmpty, status != 0,
                  diagnostic.contains("설치 위치"), diagnostic.contains("alert:\(bundle)\n"),
                  !diagnostic.contains("직접 열어 주세요") else {
                FileHandle.standardError.write(Data("Helper must not open or recommend opening the replaced bundle; opened: \(String(reflecting: openedBundle)), stderr: \(String(reflecting: diagnostic))\n".utf8))
                exit(EXIT_FAILURE)
            }
            return
        }
        precondition(openedBundle == (parentTimesOut ? "" : "\(bundle)\n"),
                     "the helper must attempt to open the updated bundle only after its parent exits")
        if status == 0 || !diagnostic.contains("직접 열어 주세요") || !diagnostic.contains("alert:\(bundle)\n") {
            let reason = parentTimesOut ? "parent timeout" : "open failure"
            let failure = "Expected manual restart guidance after \(reason); helper exit \(status), stderr: \(String(reflecting: diagnostic))\n"
            FileHandle.standardError.write(Data(failure.utf8))
            exit(EXIT_FAILURE)
        }
    }
}
