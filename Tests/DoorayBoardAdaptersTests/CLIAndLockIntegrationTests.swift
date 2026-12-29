import Darwin
import DoorayBoardCore
import Foundation
import Testing
@testable import DoorayBoardScreenshots

@Suite("CLI & Single-Instance Lock Integration")
struct CLIAndLockIntegrationTests {
    private static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func runCLI(arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        try runSandboxed(binary: FixtureProducts.executable("DoorayBoard"), arguments: arguments)
    }

    private static func runSandboxed(
        binary: URL, arguments: [String], in directory: URL? = nil,
        renderingIn output: URL? = nil, forbidReplacing protectedFile: URL? = nil,
        hardLinksUnavailable: Bool = false, allowMachLookup: Bool = true
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        // Screen capture needs AppKit services, but all writes stay under the synthetic fixture.
        var profile = "(version 1) (allow default) (deny network*) (deny file-write*)"
        if let output {
            func kernelPath(_ url: URL) throws -> String {
                guard let path = realpath(url.path, nil) else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                defer { free(path) }
                return String(cString: path)
            }
            profile += " (allow file-write* (subpath \(try kernelPath(output).debugDescription)))"
            if hardLinksUnavailable {
                profile += " (deny file-link (with errno ENOSYS))"
            }
            if let protectedFile {
                profile += " (deny file-write-unlink (literal \(try kernelPath(protectedFile).debugDescription)))"
            }
        }
        if output == nil || !allowMachLookup {
            // Even if parsing accepts a bad command, block live IPC.
            profile += " (deny mach-lookup)"
        }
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
        for field in ["displayStyle:", "targetDisplay:", "lastConnectionStatus:"] {
            let hasField = status.stdout.contains(field)
            #expect(hasField, "Missing field \(field)")
        }
        for field in ["usernotedReadOnly:", "deliveriesWithoutRoom:", "lastWatcherStatus:"] {
            let hasField = status.stdout.contains(field)
            #expect(!hasField, "Removed field \(field)")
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
        let binary = try FixtureProducts.executable("DoorayBoardScreenshots")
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
        let binary = try FixtureProducts.executable("DoorayBoardScreenshots")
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

    private static let iconFiles: [(name: String, pixels: Int)] = [
        ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32), ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256), ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512), ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
    ]

    @Test("Unsafe icon destinations leave all previous files untouched")
    func iconsetRejectsUnsafeDestinations() throws {
        let binary = try FixtureProducts.executable("DoorayBoardScreenshots")
        try withTempDirectory { directory in
            let files = FileManager.default
            let output = directory.appendingPathComponent("AppIcon.iconset")
            let blocked = output.appendingPathComponent("icon_512x512@2x.png")
            try files.createDirectory(at: blocked, withIntermediateDirectories: true)

            let names = Self.iconFiles.dropLast().map(\.name)
            for name in names { try Data(name.utf8).write(to: output.appendingPathComponent(name)) }
            let unrelated = output.appendingPathComponent("unrelated.txt")
            let marker = Data("keep".utf8)
            try marker.write(to: unrelated)

            let missing = directory.appendingPathComponent("missing.png")
            for target in [nil, unrelated, missing] as [URL?] {
                if let target { try files.createSymbolicLink(at: blocked, withDestinationURL: target) }
                let result = try Self.runSandboxed(
                    binary: binary, arguments: ["--generate-icon", output.path], in: directory, renderingIn: directory
                )
                #expect(result.status == 1)
                #expect(result.stdout.isEmpty)
                #expect(result.stderr.contains(blocked.lastPathComponent))
                let changed = try names.filter {
                    try Data(contentsOf: output.appendingPathComponent($0)) != Data($0.utf8)
                }
                #expect(changed.isEmpty, "Replaced PNGs: \(changed)")
                if let target {
                    #expect(try files.destinationOfSymbolicLink(atPath: blocked.path) == target.path)
                } else {
                    #expect(try files.contentsOfDirectory(atPath: blocked.path).isEmpty)
                }
                #expect(try Data(contentsOf: unrelated) == marker)
                #expect(Set(try files.contentsOfDirectory(atPath: output.path))
                    == Set(names + [blocked.lastPathComponent, unrelated.lastPathComponent]))
                try files.removeItem(at: blocked)
            }
            #expect(!files.fileExists(atPath: missing.path))

            let outputLink = directory.appendingPathComponent("linked.iconset")
            try files.createSymbolicLink(at: outputLink, withDestinationURL: output)
            let linked = try Self.runSandboxed(
                binary: binary, arguments: ["--generate-icon", outputLink.path], in: directory, renderingIn: directory
            )
            #expect(linked.status == 1)
            #expect(linked.stdout.isEmpty)
            #expect(linked.stderr.contains(outputLink.lastPathComponent))
            #expect(try files.destinationOfSymbolicLink(atPath: outputLink.path) == output.path)
            #expect(Set(try files.contentsOfDirectory(atPath: output.path)) == Set(names + [unrelated.lastPathComponent]))
            for name in names {
                #expect(try Data(contentsOf: output.appendingPathComponent(name)) == Data(name.utf8))
            }
            #expect(try Data(contentsOf: unrelated) == marker)
        }
    }

    @Test("Iconset publication replaces all ten PNGs or rolls back a late replacement failure")
    func iconsetPublishesCompleteSet() throws {
        let binary = try FixtureProducts.executable("DoorayBoardScreenshots")
        try withTempDirectory { directory in
            let files = FileManager.default
            let output = directory.appendingPathComponent("AppIcon.iconset")
            try files.createDirectory(at: output, withIntermediateDirectories: false)
            let destinations = Self.iconFiles.map { output.appendingPathComponent($0.name) }
            let originals = [destinations[0], destinations[4], destinations[9]]
            let marker = Data("keep".utf8)
            let unrelated = output.appendingPathComponent("unrelated.txt")
            for url in originals + [unrelated] { try marker.write(to: url) }

            let args = ["--generate-icon", output.lastPathComponent]
            let failed = try Self.runSandboxed(
                binary: binary, arguments: args, in: directory, renderingIn: directory,
                forbidReplacing: destinations[9]
            )
            #expect(failed.status == 1)
            #expect(failed.stdout.isEmpty)
            #expect(failed.stderr.contains("icon_512x512@2x.png: could not publish PNG"), "\(failed.stderr)")
            #expect(Set(try files.contentsOfDirectory(atPath: output.path))
                == Set((originals + [unrelated]).map(\.lastPathComponent)))
            for url in originals + [unrelated] { #expect(try Data(contentsOf: url) == marker) }

            let succeeded = try Self.runSandboxed(
                binary: binary, arguments: args, in: directory, renderingIn: directory
            )
            #expect(succeeded.status == 0, "\(succeeded.stderr)")
            #expect(succeeded.stdout.isEmpty)
            #expect(Set(try files.contentsOfDirectory(atPath: output.path))
                == Set((destinations + [unrelated]).map(\.lastPathComponent)))
            for (url, spec) in zip(destinations, Self.iconFiles) {
                let png = try Data(contentsOf: url)
                // PNG signature, first chunk length (13), IHDR type, then big-endian width and height.
                let size = [UInt8(0), 0, UInt8(spec.pixels >> 8), UInt8(truncatingIfNeeded: spec.pixels)]
                #expect(png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82] + size + size),
                        "\(url.lastPathComponent) is not a \(spec.pixels)×\(spec.pixels) PNG")
            }
            #expect(try Data(contentsOf: unrelated) == marker)
        }
    }

    private static let screenshotFiles = [
        "board-multi.png", "board-attachments.png", "board-hero.png", "board-standby.png",
        "banner-mode.png", "banner-expanded.png",
    ]

    @Test("Unsafe screenshot destinations leave the whole previous set untouched")
    func screenshotRejectsUnsafeDestinations() throws {
        let binary = try FixtureProducts.executable("DoorayBoardScreenshots")
        try withTempDirectory { directory in
            let files = FileManager.default
            let output = directory.appendingPathComponent("screenshots")
            try files.createDirectory(at: output, withIntermediateDirectories: false)
            let originals = Self.screenshotFiles.dropLast().map { output.appendingPathComponent($0) }
            let original = Data("original".utf8)
            for url in originals { try original.write(to: url) }

            let last = output.appendingPathComponent("banner-expanded.png")
            let referent = directory.appendingPathComponent("untouched.png")
            let missing = directory.appendingPathComponent("missing.png")
            try original.write(to: referent)
            try files.createDirectory(at: last, withIntermediateDirectories: false)
            for target in [nil, referent, missing] as [URL?] {
                if let target { try files.createSymbolicLink(at: last, withDestinationURL: target) }
                let result = try Self.runSandboxed(
                    binary: binary, arguments: ["--output", output.path], in: directory, renderingIn: directory
                )
                #expect(result.status == 1)
                #expect(result.stdout.isEmpty)
                #expect(result.stderr.contains("banner-expanded.png"))
                for url in originals {
                    #expect(try Data(contentsOf: url) == original, "\(url.lastPathComponent) was replaced")
                }
                if let target {
                    #expect(try files.destinationOfSymbolicLink(atPath: last.path) == target.path)
                } else {
                    #expect(try files.contentsOfDirectory(atPath: last.path).isEmpty)
                }
                #expect(Set(try files.contentsOfDirectory(atPath: output.path)) == Set(Self.screenshotFiles))
                try files.removeItem(at: last)
            }
            #expect(try Data(contentsOf: referent) == original)
            #expect(!files.fileExists(atPath: missing.path))

            let outputLink = directory.appendingPathComponent("linked-screenshots")
            try files.createSymbolicLink(at: outputLink, withDestinationURL: output)
            let linked = try Self.runSandboxed(
                binary: binary, arguments: ["--output", outputLink.path], in: directory, renderingIn: directory
            )
            #expect(linked.status == 1)
            #expect(linked.stdout.isEmpty)
            #expect(linked.stderr.contains("linked-screenshots"))
            #expect(try files.destinationOfSymbolicLink(atPath: outputLink.path) == output.path)
            #expect(Set(try files.contentsOfDirectory(atPath: output.path)) == Set(Self.screenshotFiles.dropLast()))
            for url in originals { #expect(try Data(contentsOf: url) == original) }
        }
    }

    @MainActor
    @Test("PNG publication replaces only the destination name of a hard link and restores it on failure",
          arguments: [false, true])
    func pngPublicationPreservesHardLinkPeers(lateFailure: Bool) throws {
        try withTempDirectory { directory in
            let files = FileManager.default
            let peer = directory.appendingPathComponent("peer.png")
            let linked = directory.appendingPathComponent("linked.png")
            let regular = directory.appendingPathComponent("regular.png")
            let final = directory.appendingPathComponent("final.png")
            let original = Data("linked original".utf8)
            let regularOriginal = Data("regular original".utf8)
            let rendered = Data("new render".utf8)
            try original.write(to: peer)
            try files.linkItem(at: peer, to: linked)
            try regularOriginal.write(to: regular)

            let names = [linked, regular, final].map(\.lastPathComponent)
            let publish = {
                try PNGPublication.publishPNGs(named: names, to: directory.path) { staging in
                    for name in lateFailure ? names.dropLast() : names[...] {
                        try staging.file(name).write(rendered)
                    }
                }
            }
            if lateFailure {
                do {
                    try publish()
                    Issue.record("Publication succeeded without the final staged PNG")
                } catch {
                    #expect(String(describing: error).contains("final.png: could not publish PNG"))
                }
                #expect(try Data(contentsOf: linked) == original)
                #expect(try Data(contentsOf: regular) == regularOriginal)
            } else {
                try publish()
                for url in [linked, regular, final] { #expect(try Data(contentsOf: url) == rendered) }
            }
            #expect(try Data(contentsOf: peer) == original)

            // If rollback recreated the bytes instead of restoring the entry,
            // an in-place edit through the peer would no longer reach it.
            let marker = Data("new peer bytes".utf8)
            try marker.write(to: peer)
            #expect(try Data(contentsOf: linked) == (lateFailure ? marker : rendered))
            let expectedNames = Set((lateFailure ? names.dropLast() : names[...]) + [peer.lastPathComponent])
            #expect(Set(try files.contentsOfDirectory(atPath: directory.path)) == expectedNames)
        }
    }

    @MainActor
    @Test("PNG publication does not replace a concurrent occupant",
          arguments: [false, true])
    func pngPublicationPreservesConcurrentArrival(previouslyOccupied: Bool) throws {
        try withTempDirectory { directory in
            let first = directory.appendingPathComponent("first.png")
            let second = directory.appendingPathComponent("second.png")
            let original = Data("previous generation".utf8)
            let arrived = Data("concurrent edit".utf8)
            try original.write(to: first)
            if previouslyOccupied { try original.write(to: second) }

            #expect(throws: (any Error).self) {
                try PNGPublication.publishPNGs(
                    named: [first.lastPathComponent, second.lastPathComponent], to: directory.path
                ) { staging in
                    for name in [first.lastPathComponent, second.lastPathComponent] {
                        try staging.file(name).write(Data("new render".utf8))
                    }
                    try arrived.write(to: second, options: .atomic)
                }
            }

            #expect(try Data(contentsOf: first) == original)
            #expect(try Data(contentsOf: second) == arrived)
            #expect(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
                == Set([first.lastPathComponent, second.lastPathComponent]))
        }
    }

    @MainActor
    @Test("PNG rollback leaves a newer occupant in place and keeps any original available for recovery",
          arguments: [false, true])
    func pngRollbackPreservesConcurrentArrival(previouslyOccupied: Bool) throws {
        try withTempDirectory { directory in
            let destination = directory.appendingPathComponent("updated.png")
            let name = destination.lastPathComponent
            let original = Data("previous generation".utf8)
            let rendered = Data("new render".utf8)
            let arrived = Data("concurrent edit".utf8)
            if previouslyOccupied { try original.write(to: destination) }

            var workspace: URL?
            do {
                try PNGPublication.publishPNGs(
                    named: [name, "trigger.png", "missing.png"], to: directory.path,
                    afterRename: { name, point in
                        if name == "trigger.png", point == .published {
                            try #require(Data(contentsOf: destination) == rendered)
                            try arrived.write(to: destination, options: .atomic)
                        }
                    }
                ) { staging in
                    workspace = staging.url
                    try staging.file(name).write(rendered)
                    try staging.file("trigger.png").write(rendered)
                }
                Issue.record("Publication succeeded without the final staged PNG")
            } catch {
                #expect(String(describing: error).contains("missing.png: could not publish PNG"))
                #expect(String(describing: error).contains("could not roll back \(name)") == previouslyOccupied)
            }

            let staging = try #require(workspace)
            if previouslyOccupied {
                let recovery = try #require(FileManager.default.contentsOfDirectory(atPath: staging.path).first {
                    $0.hasPrefix(".previous-\(name).")
                })
                #expect(try Data(contentsOf: staging.appendingPathComponent(recovery)) == original)
            } else {
                #expect(!FileManager.default.fileExists(atPath: staging.path))
            }
            #expect(try Data(contentsOf: destination) == arrived)
        }
    }

    @Test("PNG staging cleanup leaves an exchanged occupant and the moved workspace untouched",
          arguments: [false, true])
    func pngPublicationPreservesExchangedWorkspace(exchange: Bool) throws {
        enum RenderStopped: Error { case fixture }
        try withTempDirectory { directory in
            let files = FileManager.default
            let moved = directory.appendingPathComponent("moved-aside")
            let expected = Data("keep this user file".utf8)
            var replacement: URL?
            #expect(throws: RenderStopped.fixture) {
                try PNGPublication.publishPNGs(named: ["one.png"], to: directory.path) { staging in
                    try staging.file("one.png").write(Data("initial work".utf8))
                    if exchange {
                        try files.moveItem(at: staging.url, to: moved)
                        try files.createDirectory(at: staging.url, withIntermediateDirectories: false)
                        let userFile = staging.url.appendingPathComponent("user.txt")
                        try expected.write(to: userFile)
                        replacement = userFile
                    }
                    throw RenderStopped.fixture
                }
            }
            if exchange {
                let userFile = try #require(replacement)
                #expect((try? Data(contentsOf: userFile)) == expected)
                #expect(try Data(contentsOf: moved.appendingPathComponent("one.png")) == Data("initial work".utf8))
            } else {
                #expect(try files.contentsOfDirectory(atPath: directory.path).isEmpty)
            }
        }
    }

    @Test("Publication cannot read or write an exchanged staging path after a successful render")
    func pngPublicationRejectsExchangedWorkspace() throws {
        try withTempDirectory { directory in
            let files = FileManager.default
            let name = "first.png"
            let output = directory.appendingPathComponent(name)
            let moved = directory.appendingPathComponent("moved-aside")
            let original = Data("previous generation".utf8)
            let foreign = Data("unrelated occupant".utf8)
            let rendered = Data("new render".utf8)
            try original.write(to: output)

            var replacement: URL?
            #expect(throws: RenderFailure.self) {
                try PNGPublication.publishPNGs(named: [name], to: directory.path) { staging in
                    try files.moveItem(at: staging.url, to: moved)
                    try files.createDirectory(at: staging.url, withIntermediateDirectories: false)
                    let occupant = staging.url.appendingPathComponent(name)
                    try foreign.write(to: occupant)
                    replacement = occupant
                    try staging.file(name).write(rendered)
                }
            }
            let occupant = try #require(replacement)
            #expect(try Data(contentsOf: occupant) == foreign)
            #expect(try Data(contentsOf: moved.appendingPathComponent(name)) == rendered)
            #expect(try Data(contentsOf: output) == original)
        }
    }

    @Test("Interrupting a PNG replacement leaves an existing pathname and its verified original recoverable",
          arguments: ["prepared", "published"])
    func pngPublicationPreservesDestinationOnExit(stop: String) throws {
        try withTempDirectory { directory in
            let files = FileManager.default
            let output = directory.appendingPathComponent("output")
            try files.createDirectory(at: output, withIntermediateDirectories: false)
            let first = output.appendingPathComponent("first.png")
            let second = output.appendingPathComponent("second.png")
            let peer = directory.appendingPathComponent("peer.png")
            let original = Data("first original".utf8)
            let secondOriginal = Data("second original".utf8)
            try original.write(to: peer)
            try files.linkItem(at: peer, to: first)
            try secondOriginal.write(to: second)

            let fixture = directory.appendingPathComponent("fixture")
            let compiler = Process()
            compiler.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
            compiler.arguments = [
                "-swift-version", "6", "-warnings-as-errors", "-module-cache-path",
                directory.appendingPathComponent("modules").path, "-o", fixture.path,
                Self.packageRoot.appendingPathComponent("Sources/DoorayBoardScreenshots/PNGPublication.swift").path,
                Self.packageRoot.appendingPathComponent("Tests/Fixtures/PNGPublicationFixture.swift").path,
            ]
            try compiler.run()
            compiler.waitUntilExit()
            try #require(compiler.terminationStatus == 0)
            let child = try Self.runSandboxed(
                binary: fixture, arguments: [output.path, stop], in: directory, renderingIn: output, allowMachLookup: false
            )
            try #require(child.status == 75, "\(child.stderr)")

            let published = stop == "published"
            #expect((try? Data(contentsOf: first)) == (published ? Data("first render".utf8) : original))
            #expect(try Data(contentsOf: second) == secondOriginal)
            let retained = try files.contentsOfDirectory(atPath: output.path).filter { $0.hasPrefix(".doorayboard-pngs.") }
            try #require(retained.count == 1)
            let staging = output.appendingPathComponent(retained[0])
            let candidate = try #require(files.contentsOfDirectory(atPath: staging.path).first {
                $0.hasPrefix(".previous-first.png.")
            })
            let backup = staging.appendingPathComponent(candidate)
            // Same entry-identity comparison as the documented stat command.
            var info = stat()
            try #require(lstat(backup.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
            let identity = "\(info.st_dev).\(info.st_ino).\(info.st_birthtimespec.tv_sec)"
            #expect(candidate.hasSuffix(".\(identity)") == published)
            let recovered = directory.appendingPathComponent("recovered-first.png")
            try files.moveItem(at: published ? backup : first, to: recovered)
            #expect(try Data(contentsOf: recovered) == original)
            let editedPeer = Data("hard link still points to the original inode".utf8)
            try editedPeer.write(to: peer)
            #expect(try Data(contentsOf: recovered) == editedPeer)
        }
    }

    @Test("PNG exchange restores an occupant that arrives after destination inspection")
    func pngPublicationRestoresCapturedOccupant() throws {
        try withTempDirectory { directory in
            let destination = directory.appendingPathComponent("first.png")
            let original = Data("previous generation".utf8)
            let arrived = Data("replacement before exchange".utf8)
            try original.write(to: destination)
            #expect(throws: RenderFailure.self) {
                try PNGPublication.publishPNGs(
                    named: ["first.png"], to: directory.path, afterRename: { _, point in
                        if point == .prepared { try arrived.write(to: destination, options: .atomic) }
                    }
                ) { staging in
                    try staging.file("first.png").write(Data("new render".utf8))
                }
            }
            #expect(try Data(contentsOf: destination) == arrived)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["first.png"])
        }
    }

    @Test("PNG cleanup will not infer ownership of a replaced staged file by name")
    func pngPublicationPreservesReplacedStagedFile() throws {
        enum RenderStopped: Error { case fixture }
        try withTempDirectory { directory in
            let original = Data("user data".utf8)
            var userFile: URL?
            #expect(throws: RenderStopped.fixture) {
                try PNGPublication.publishPNGs(named: ["first.png"], to: directory.path) { staging in
                    try staging.file("first.png").write(Data("new render".utf8))
                    let replaced = staging.url.appendingPathComponent("first.png")
                    try original.write(to: replaced, options: .atomic)
                    userFile = replaced
                    throw RenderStopped.fixture
                }
            }
            let preserved = try #require(userFile)
            #expect(try Data(contentsOf: preserved) == original)
        }
    }

    @Test("Screenshot publication replaces all six PNGs or rolls back a late replacement failure",
          arguments: [false, true])
    func screenshotPublishesCompleteSet(hardLinksUnavailable: Bool) throws {
        let binary = try FixtureProducts.executable("DoorayBoardScreenshots")
        try withTempDirectory { directory in
            let files = FileManager.default
            let destinations = Self.screenshotFiles.map { directory.appendingPathComponent($0) }
            // Include both paths to be restored and paths that must remain absent.
            let originals = [destinations[0], destinations[2], destinations[5]]
            let original = Data("original".utf8)
            for url in originals { try original.write(to: url) }
            let unrelated = directory.appendingPathComponent("unrelated.txt")
            try original.write(to: unrelated)

            let failed = try Self.runSandboxed(
                binary: binary, arguments: ["--output", "."], in: directory, renderingIn: directory,
                forbidReplacing: destinations[5], hardLinksUnavailable: hardLinksUnavailable
            )
            #expect(failed.status == 1)
            #expect(failed.stdout.isEmpty)
            #expect(failed.stderr.contains("banner-expanded.png: could not publish PNG"), "\(failed.stderr)")
            #expect(Set(try files.contentsOfDirectory(atPath: directory.path))
                == Set((originals + [unrelated]).map(\.lastPathComponent)))
            for url in originals { #expect(try Data(contentsOf: url) == original) }

            let succeeded = try Self.runSandboxed(
                binary: binary, arguments: ["--output", "."], in: directory, renderingIn: directory,
                hardLinksUnavailable: hardLinksUnavailable
            )
            #expect(succeeded.status == 0, "\(succeeded.stderr)")
            #expect(succeeded.stdout.contains("Rendered 6 screenshots"))
            #expect(Set(try files.contentsOfDirectory(atPath: directory.path))
                == Set((destinations + [unrelated]).map(\.lastPathComponent)))
            for url in destinations {
                let data = try Data(contentsOf: url)
                #expect(data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]), "\(url.lastPathComponent) is not a PNG")
            }
            #expect(try Data(contentsOf: unrelated) == original)
        }
    }

    @Test("SingleInstanceLock reports contention, reopens after release, and rejects unsafe paths without modifying their targets")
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
                let persistentPath = CommandLine.arguments[2]
                let makeCurrent = {
                    SingleInstanceLock(lockPath: lockPath, persistentLockPath: persistentPath)
                }
                if CommandLine.arguments.count == 4 {
                    let result: LockAcquireResult
                    switch CommandLine.arguments[3] {
                    case "legacy":
                        result = SingleInstanceLock(lockPath: lockPath).acquire()
                    case "independent":
                        result = SingleInstanceLock(
                            lockPath: lockPath + ".other", persistentLockPath: persistentPath + ".other"
                        ).acquire()
                    default:
                        result = makeCurrent().acquire()
                    }
                    switch result {
                    case .acquired: exit(0)
                    case .alreadyRunning: exit(2)
                    case .failed(let error):
                        check(false, "child lock failure: \\(error)")
                        exit(1)
                    }
                }

                func childStatus(_ mode: String) throws -> Int32 {
                    let child = Process()
                    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                    child.arguments = [lockPath, persistentPath, mode]
                    try child.run()
                    child.waitUntilExit()
                    check(child.terminationReason == .exit, "child exited normally")
                    return child.terminationStatus
                }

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

                let originalFile = URL(fileURLWithPath: lockPath + ".unrelated")
                let originalContents = Data("unrelated fixture contents".utf8)
                try originalContents.write(to: originalFile)
                check(chmod(originalFile.path, 0o640) == 0, "unrelated file permissions fixture")
                let linkedLockPath = lockPath + ".linked"
                check(link(originalFile.path, linkedLockPath) == 0, "hard link fixture")

                let linkedLockResult = SingleInstanceLock(lockPath: linkedLockPath).acquire()
                try check(Data(contentsOf: originalFile) == originalContents, "hard link target contents changed")
                try check(
                    FileManager.default.attributesOfItem(atPath: originalFile.path)[.posixPermissions] as? Int == 0o640,
                    "hard link target permissions changed"
                )
                check(linkedLockResult == .failed(EPERM), "hard link rejection")

                try check(childStatus("current") == 2, "new process contends with legacy holder")
                second.release()

                let current = makeCurrent()
                check(current.acquire() == .acquired, "new process after legacy release")
                try check(childStatus("legacy") == 2, "legacy process contends with new holder")
                try check(childStatus("current") == 2, "new process contends before cleanup")
                try check(childStatus("independent") == 0, "unrelated lock remains available")
                check(unlink(lockPath) == 0, "temporary cleanup fixture")
                try check(childStatus("current") == 2, "new process contends after temporary path deletion")
                check(access(lockPath, F_OK) != 0 && errno == ENOENT, "contender does not recreate temporary path")
                current.release()
                try check(childStatus("current") == 0, "new process acquires after release despite cleanup")
                try check(childStatus("legacy") == 0, "legacy process acquires after release")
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
            run.arguments = [
                dir.appendingPathComponent("dooray-board-test.lock").path,
                dir.appendingPathComponent("dooray-board-persistent-test.lock").path,
            ]
            try run.run()
            run.waitUntilExit()
            #expect(run.terminationStatus == 0)
        }
    }
}
