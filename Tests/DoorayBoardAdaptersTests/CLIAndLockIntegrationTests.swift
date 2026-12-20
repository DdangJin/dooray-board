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
        try runSandboxed(binary: locateDoorayBoardBinary(), arguments: arguments)
    }

    private static func runSandboxed(
        binary: URL, arguments: [String], in directory: URL? = nil
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        // Even if parsing accepts a bad command, block live IPC, network access, and file writes.
        let profile = "(version 1) (allow default) (deny mach-lookup) (deny network*) (deny file-write*)"
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile, binary.path] + arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        func launch(in home: URL) throws {
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = home.path
            environment["CFFIXED_USER_HOME"] = home.path
            process.environment = environment
            process.currentDirectoryURL = home
            try process.run()
            process.waitUntilExit()
        }
        if let directory {
            try launch(in: directory)
        } else {
            try withTempDirectory { try launch(in: $0) }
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

    @Test("CLI rejects blank channel IDs and attachment styling without visible content")
    func cliRejectsUnusablePayloads() throws {
        let testCommand = ["--send-test", "--dry-run"]
        for (command, flag) in [
            (testCommand, "--channel-id"),
            (["--dry-run"], "--simulate-read-channel"),
            (["--dry-run"], "--probe-enrich"),
        ] {
            for value in ["", " \t\n"] {
                let result = try Self.runCLI(arguments: command + [flag, value])
                #expect(result.status == 2)
                #expect(result.stdout.isEmpty)
                #expect(result.stderr.contains("Invalid value") && result.stderr.contains(flag))
            }
        }

        let paddedID = try Self.runCLI(arguments: ["--simulate-read-channel", " demo-dm ", "--dry-run"])
        #expect(paddedID.status == 0)
        #expect(paddedID.stdout == "DRY-RUN remote=[] clear=false simulateRead=demo-dm sendTest=false\n")
        #expect(paddedID.stderr.isEmpty)

        for url in ["ftp://example.invalid/file", "relative/path", "https:///demo"] {
            let result = try Self.runCLI(arguments: testCommand + ["--attachment-title", "Demo", "--attachment-link", url])
            #expect(result.status == 2)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains("--attachment-link"))
        }
        let link = ["--attachment-link", "https://example.invalid/task"]
        let color = ["--attachment-color", "#6a7dd0"]
        for payload in [link, color, link + color + ["--attachment-title", " \t", "--attachment-text", "\n"]] {
            let result = try Self.runCLI(arguments: testCommand + payload)
            #expect(result.status == 2)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains("--attachment-title") && result.stderr.contains("--attachment-text"))
        }

        for content in [["--attachment-title", "Demo"], ["--attachment-text", "Demo"]] {
            let result = try Self.runCLI(arguments: testCommand + link + color + content)
            #expect(result.status == 0)
            #expect(result.stdout == "DRY-RUN remote=[] clear=false simulateRead=none sendTest=true\n")
            #expect(result.stderr.isEmpty)
        }
    }

    @Test("An explicit value can contain option-looking text without triggering a command")
    func cliLiteralDoubleDashText() throws {
        for argument in ["--body=-- next item", "--body=--pause"] {
            let result = try Self.runCLI(arguments: ["--send-test", argument, "--dry-run"])
            #expect(result.status == 0)
            #expect(result.stdout == "DRY-RUN remote=[] clear=false simulateRead=none sendTest=true\n")
            #expect(result.stderr.isEmpty)
        }

        for token in ["--unknown", "--attachment-text=demo"] {
            let result = try Self.runCLI(arguments: ["--send-test", "--body", token, "--dry-run"])
            #expect(result.status == 2)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains("Missing value for --body"))
        }
        let result = try Self.runCLI(arguments: ["--dry-run=--pause"])
        #expect(result.status == 2)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.contains("Unknown option"))
    }

    @Test("Screenshot output treats a single-dash filename as a path after --output")
    func screenshotDashPrefixedOutput() throws {
        let binary = try Self.locateDoorayBoardBinary().deletingLastPathComponent()
            .appendingPathComponent("DoorayBoardScreenshots")
        try withTempDirectory { directory in
            // An occupied path reaches directory creation without rendering the six images.
            let output = directory.appendingPathComponent("-draft")
            try Data("keep".utf8).write(to: output)
            let result = try Self.runSandboxed(binary: binary, arguments: ["--output", "-draft"], in: directory)
            #expect(result.status == 1)
            #expect(result.stderr.contains("-draft: could not create directory"))
            #expect(try Data(contentsOf: output) == Data("keep".utf8))
        }
    }

    @Test("Screenshot modes reject missing paths and conflicting options before creating files")
    func screenshotModeConflicts() throws {
        let binary = try Self.locateDoorayBoardBinary().deletingLastPathComponent()
            .appendingPathComponent("DoorayBoardScreenshots")
        try withTempDirectory { directory in
            for args in [["--generate-icon", "--output", "scratch"], ["--output", "example", "--generate-icon", "icons"],
                         ["--output", "--unknown"], ["--output", "--help"], ["--output", "-h"],
                         ["--generate-icon"], ["--output", ""], ["-draft"]] {
                let result = try Self.runSandboxed(binary: binary, arguments: args, in: directory)
                #expect(result.status == 2, "Options: \(args)")
                #expect(result.stdout.isEmpty)
                #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
            }
            for flag in ["--help", "-h"] {
                let result = try Self.runSandboxed(binary: binary, arguments: [flag], in: directory)
                #expect(result.status == 0)
                #expect(result.stdout.contains("Usage: DoorayBoardScreenshots"))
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
