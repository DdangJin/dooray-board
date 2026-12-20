import DoorayBoardCore
import Foundation
import Testing

@Suite("CLI & Single-Instance Lock Integration")
struct CLIAndLockIntegrationTests {
    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func locateDoorayBoardBinary() throws -> URL {
        let bundleDir = Bundle.main.bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent("DoorayBoard")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }

        let candidates = [
            packageRoot.appendingPathComponent(".build/debug/DoorayBoard"),
            packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/DoorayBoard"),
            packageRoot.appendingPathComponent(".build/x86_64-apple-macosx/debug/DoorayBoard"),
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw NSError(domain: "CLIAndLockIntegrationTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "DoorayBoard executable not found in .build/debug",
        ])
    }

    static func runCLI(arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let bin = try locateDoorayBoardBinary()
        let process = Process()
        // Even if parsing accepts a bad command, block live IPC, network access, and file writes.
        let profile = "(version 1) (allow default) (deny mach-lookup) (deny network*) (deny file-write*)"
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile, bin.path] + arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try withTempDirectory { home in
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = home.path
            environment["CFFIXED_USER_HOME"] = home.path
            process.environment = environment
            process.currentDirectoryURL = home
            try process.run()
            process.waitUntilExit()
        }

        return (
            process.terminationStatus,
            String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
            String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    @Test("CLI supports help, version and status, and rejects invalid or conflicting options with exit code 2")
    func cliFlagsAndExitCodes() throws {
        let ver = try Self.runCLI(arguments: ["--version"])
        #expect(ver.status == 0)
        #expect(ver.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "DoorayBoard \(AppConstants.appVersion)")

        let help = try Self.runCLI(arguments: ["--help"])
        #expect(help.status == 0)
        #expect(help.stdout.contains("Usage:"))
        #expect(help.stdout.contains("--send-test"))
        #expect(help.stdout.contains("--simulate-read-channel"))

        let psn = try Self.runCLI(arguments: ["-psn_0_123456", "-v"])
        #expect(psn.status == 0)
        #expect(psn.stdout.contains(AppConstants.appVersion))

        let unknown = try Self.runCLI(arguments: ["--non-existent-flag"])
        #expect(unknown.status == 2)
        #expect(unknown.stderr.contains("Unknown option"))

        let missingVal = try Self.runCLI(arguments: ["--display"])
        #expect(missingVal.status == 2)
        #expect(missingVal.stderr.contains("Missing value"))

        for (arguments, flag) in [
            (["--send-test", "--body", "--dry-run"], "--body"),
            (["--title", "-h"], "--title"),
            (["--display", "--clear"], "--display"),
        ] {
            let missingBeforeOption = try Self.runCLI(arguments: arguments)
            #expect(missingBeforeOption.status == 2)
            #expect(missingBeforeOption.stderr.contains("Missing value for \(flag)"))
            #expect(missingBeforeOption.stdout.isEmpty)
        }

        let dryRun = try Self.runCLI(arguments: ["--send-test", "--body", "- 문장", "--dry-run"])
        #expect(dryRun.status == 0)
        #expect(dryRun.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "DRY-RUN remote=[] clear=false simulateRead=none sendTest=true")
        #expect(dryRun.stderr.isEmpty)

        let conflictingReads = try Self.runCLI(arguments: ["--simulate-read-all", "--simulate-read-channel", "demo"])
        #expect(conflictingReads.status == 2)
        #expect(conflictingReads.stdout.isEmpty)
        #expect(conflictingReads.stderr == "Error: --simulate-read-all and --simulate-read-channel cannot be used together.\n")

        let modes = [["--dry-run"], ["--status", "--json"], ["--probe-enrich", "demo"], ["--display", "Demo"]]
        for (index, mode) in modes.enumerated() {
            for otherMode in modes.dropFirst(index + 1) {
                let arguments = mode + otherMode
                let conflict = try Self.runCLI(arguments: arguments)
                #expect(conflict.status == 2, "Options: \(arguments)")
                let hasNoOutput = conflict.stdout.isEmpty
                #expect(hasNoOutput, "Options: \(arguments)")
                #expect(conflict.stderr == "Error: --status, --probe-enrich, --display and remote actions are mutually exclusive.\n",
                        "Options: \(arguments)")
            }
        }

        let conflictingRemoteAction = try Self.runCLI(arguments: ["--display", "Demo", "--pause"])
        #expect(conflictingRemoteAction.status == 2)
        #expect(conflictingRemoteAction.stdout.isEmpty)
        #expect(conflictingRemoteAction.stderr == "Error: --status, --probe-enrich, --display and remote actions are mutually exclusive.\n")

        let combinedRemoteActions = try Self.runCLI(arguments: ["--pause", "--hide", "--dry-run"])
        #expect(combinedRemoteActions.status == 0)
        #expect(combinedRemoteActions.stdout == "DRY-RUN remote=[\"pause\", \"hide\"] clear=false simulateRead=none sendTest=false\n")
        #expect(combinedRemoteActions.stderr.isEmpty)

        let status = try Self.runCLI(arguments: ["--status"])
        #expect(status.status == 0)
        for field in ["displayStyle:", "targetDisplay:", "usernotedReadOnly:"] {
            let hasField = status.stdout.contains(field)
            #expect(hasField, "Missing field \(field)")
        }
        let hasSessionValue = status.stdout.contains("SESSION=")
        #expect(!hasSessionValue)
    }

    @Test("Screenshot modes reject missing paths and conflicting options before creating files")
    func screenshotModeConflicts() throws {
        let binary = try Self.locateDoorayBoardBinary().deletingLastPathComponent()
            .appendingPathComponent("DoorayBoardScreenshots")
        for args in [["--generate-icon", "--output", "scratch"], ["--output", "example", "--generate-icon", "icons"],
                     ["--output", "--unknown"], ["--generate-icon"], ["--output", ""]] {
            try withTempDirectory { directory in
                let process = Process()
                process.executableURL = binary
                process.arguments = args
                process.currentDirectoryURL = directory
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                #expect(process.terminationStatus == 2)
                #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            }
        }
    }

    @Test("SingleInstanceLock reports contention, reopens after release, and rejects invalid paths")
    func posixSingleInstanceLockInvariants() throws {
        try withTempDirectory { dir in
            let main = dir.appendingPathComponent("main.swift")
            let executable = dir.appendingPathComponent("lock-test")
            try """
                import Darwin
                import Foundation

                func check(_ actual: Bool, _ message: String) {
                    guard actual else {
                        FileHandle.standardError.write(Data((message + "\\n").utf8))
                        exit(1)
                    }
                }

                let lockPath = CommandLine.arguments[1]
                let first = SingleInstanceLock(lockPath: lockPath)
                let second = SingleInstanceLock(lockPath: lockPath)
                check(first.acquire() == .acquired, "first acquisition")
                try check(
                    FileManager.default.attributesOfItem(atPath: lockPath)[.posixPermissions] as? Int == 0o600,
                    "lock permissions"
                )
                check(second.acquire() == .alreadyRunning, "contending acquisition")
                first.release()
                check(second.acquire() == .acquired, "acquisition after release")

                let symlinkPath = lockPath + ".symlink"
                check(symlink(lockPath, symlinkPath) == 0, "symlink fixture")
                check(SingleInstanceLock(lockPath: symlinkPath).acquire() == .failed(ELOOP), "symlink rejection")
                check(SingleInstanceLock(lockPath: lockPath + "/child").acquire() == .failed(ENOTDIR), "invalid path")
                """.write(to: main, atomically: true, encoding: .utf8)

            let compile = Process()
            compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compile.arguments = [
                "swiftc", "-warnings-as-errors",
                Self.packageRoot.appendingPathComponent("Sources/DoorayBoard/SingleInstanceLock.swift").path,
                main.path, "-o", executable.path,
            ]
            try compile.run()
            compile.waitUntilExit()
            try #require(compile.terminationStatus == 0)

            let run = Process()
            run.executableURL = executable
            run.arguments = [dir.appendingPathComponent("dooray-board-test.lock").path]
            try run.run()
            run.waitUntilExit()
            #expect(run.terminationStatus == 0)
        }
    }
}
