import Foundation
import Testing

struct AppLifecycleTests {
    @Test func legacyLoginMigrationRequiresLoadedJobIdentity() throws {
        try runFixture("LegacyLoginMigration")
    }

    @Test func staleLaunchAgentPlistDoesNotSuppressRelaunch() throws {
        try runFixture("UpdateRelaunch")
    }

    @Test func runAtLoadWithoutKeepAliveDoesNotSuppressRelaunch() throws {
        try runFixture("UpdateRelaunch", fixtureArguments: ["--restart-policy"])
    }

    @Test func restartRejectsOwningKeepAliveJobWithUnverifiedProgram() throws {
        try runFixture("UpdateRelaunch", fixtureArguments: ["--restart-program"])
    }

    @Test func stalledLaunchAgentStdoutDoesNotSuppressRelaunch() throws {
        try runFixture("UpdateRelaunch", fixtureArguments: ["--stalled-stdout"])
    }

    @Test func relaunchTimeoutShowsManualRestartGuidanceWithoutOpeningBundle() throws {
        try runFixture("UpdateRelaunch", fixtureArguments: ["--parent-timeout"])
    }

    @Test func settingsRestartRejectsReplacedInstallEvenWithKeepAlive() throws {
        try runFixture("UpdateRelaunch", fixtureArguments: ["--settings-stale-target"])
    }

    @Test(arguments: [
        "--settings-replaced-executable", "--settings-overwritten-executable",
        "--fallback-replaced-executable", "--fallback-overwritten-executable",
    ])
    func restartRejectsExecutableChangedBeforeConfirmation(change: String) throws {
        try runFixture("UpdateRelaunch", fixtureArguments: [change])
    }

    @Test(arguments: [
        "--install-during-managed-lookup", "--install-during-fallback-lookup",
        "--failed-install-during-managed-lookup", "--failed-install-during-fallback-lookup",
    ])
    func restartLookupDoesNotInterruptNewerInstall(mode: String) throws {
        try runFixture("UpdateRelaunch", fixtureArguments: [mode])
    }

    @Test(arguments: [
        "--helper-stale-target", "--helper-stale-metadata", "--helper-wrong-type",
        "--helper-replaced-executable", "--helper-overwritten-executable",
        "--helper-lf-CFBundleIdentifier", "--helper-lf-CFBundleShortVersionString",
        "--helper-lf-CFBundleVersion", "--helper-lf-CFBundleExecutable",
    ])
    func relaunchHelperRejectsTargetChangedAfterHandoff(change: String) throws {
        try runFixture("UpdateRelaunch", fixtureArguments: [change])
    }

    @Test func screenLockDismissesQuickControl() throws {
        try runFixture("ScreenLock")
    }

    @Test func accessibilityChangeRefreshesStatusIconWithoutNewDelivery() throws {
        try runFixture("AccessibilityStatusIcon", alongsideDelegate: true)
    }

    @Test func pausedStatusIconAnnouncesPermissionDenial() throws {
        try runFixture("AccessibilityStatusIcon", alongsideDelegate: true, fixtureArguments: ["--paused-permission"])
    }

    private func runFixture(
        _ name: String,
        alongsideDelegate: Bool = false,
        fixtureArguments: [String] = []
    ) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources/DoorayBoard")
        let build = try FixtureProducts.directory()
        let fixture = root.appendingPathComponent("Tests/Fixtures/\(name).swift")
        let fm = FileManager.default
        try withTempDirectory { directory in
            let runner = directory.appendingPathComponent("fixture")
            // Parameterized fixtures already compile in parallel. Avoid spawning a frontend
            // per source file in every process while other tests have live request deadlines.
            var arguments = ["swiftc", "-j", "1", "-whole-module-optimization", "-swift-version", "6", "-warnings-as-errors",
                             "-I", build.path, "-I", build.appendingPathComponent("Modules").path,
                             "-lsqlite3", "-o", runner.path]
            let delegate = sources.appendingPathComponent("AppDelegate.swift")
            if alongsideDelegate {
                // Same-file fixture may call private observer installation without starting live watchers.
                let combined = directory.appendingPathComponent("AppDelegateFixture.swift")
                let delegateCode = try String(contentsOf: delegate, encoding: .utf8)
                let fixtureCode = try String(contentsOf: fixture, encoding: .utf8)
                try (delegateCode + "\n" + fixtureCode).write(to: combined, atomically: true, encoding: .utf8)
                arguments.append(combined.path)
            } else {
                arguments += [delegate.path, fixture.path]
            }
            for file in ["AppDelegate+Actions.swift", "AppDelegate+Menu.swift", "BannerVoiceOverNavigation.swift",
                         "MaintenanceTimer.swift"] {
                arguments.append(sources.appendingPathComponent(file).path)
            }
            for target in ["DoorayBoardAdapters", "DoorayBoardUI", "DoorayBoardCore"] {
                let archive = build.appendingPathComponent("lib\(target).a")
                if fm.fileExists(atPath: archive.path) {
                    arguments.append(archive.path)
                } else {
                    let objects = try fm.contentsOfDirectory(at: build.appendingPathComponent("\(target).build"), includingPropertiesForKeys: nil)
                    arguments.append(contentsOf: objects.filter { $0.pathExtension == "o" }.map(\.path))
                }
            }
            let compile = Process()
            compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compile.arguments = arguments
            try compile.run()
            compile.waitUntilExit()
            try #require(compile.terminationStatus == 0, "Could not compile \(name) fixture")

            let process = Process()
            process.executableURL = runner
            process.arguments = [directory.path] + fixtureArguments
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = directory.path
            environment["CFFIXED_USER_HOME"] = directory.path
            process.environment = environment
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "\(name) fixture failed")
        }
    }
}
