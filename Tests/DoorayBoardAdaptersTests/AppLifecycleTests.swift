import Foundation
import Testing

// Keep compiler and GUI fixture processes from competing with one another.
// Every case runs in a fresh process and home, sharing only its executable.
#if compiler(>=6.1)
@Suite(.serialized, LifecycleFixtureScope())
#else
@Suite(.serialized)
#endif
struct AppLifecycleTests {
    @Test func automaticMigrationPreservesCustomLaunchAgent() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let status = try await LifecycleFixture.run(URL(fileURLWithPath: "/bin/bash"), arguments: [
            root.appendingPathComponent("test-lifecycle.sh").path, "install-launchagent", "migrate-custom",
        ])
        #expect(status == 0, "A user-defined restart interval must survive automatic migration")
    }

    @Test func staleLaunchAgentPlistDoesNotSuppressRelaunch() async throws {
        try await runFixture(.updateRelaunch)
    }

    @Test func runAtLoadWithoutKeepAliveDoesNotSuppressRelaunch() async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: ["--restart-policy"])
    }

    @Test func restartRejectsOwningKeepAliveJobWithUnverifiedProgram() async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: ["--restart-program"])
    }

    @Test func stalledLaunchAgentStdoutDoesNotSuppressRelaunch() async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: ["--stalled-stdout"])
    }

    @Test func relaunchTimeoutShowsManualRestartGuidanceWithoutOpeningBundle() async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: ["--parent-timeout"])
    }

    @Test func settingsRestartRejectsReplacedInstallEvenWithKeepAlive() async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: ["--settings-stale-target"])
    }

    @Test(arguments: [
        "--settings-replaced-executable", "--settings-overwritten-executable",
        "--fallback-replaced-executable", "--fallback-overwritten-executable",
    ])
    func restartRejectsExecutableChangedBeforeConfirmation(change: String) async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: [change])
    }

    @Test(arguments: [
        "--install-during-managed-lookup", "--install-during-fallback-lookup",
        "--failed-install-during-managed-lookup", "--failed-install-during-fallback-lookup",
    ])
    func restartLookupDoesNotInterruptNewerInstall(mode: String) async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: [mode])
    }

    @Test(arguments: [
        "--helper-stale-target", "--helper-stale-metadata", "--helper-wrong-type",
        "--helper-replaced-executable", "--helper-overwritten-executable",
        "--helper-lf-CFBundleIdentifier", "--helper-lf-CFBundleShortVersionString",
        "--helper-lf-CFBundleVersion", "--helper-lf-CFBundleExecutable",
    ])
    func relaunchHelperRejectsTargetChangedAfterHandoff(change: String) async throws {
        try await runFixture(.updateRelaunch, fixtureArguments: [change])
    }

    @Test func screenLockDismissesQuickControl() async throws {
        try await runFixture(.screenLock)
    }

    @Test func accessibilityChangeRefreshesStatusIconWithoutNewDelivery() async throws {
        try await runFixture(.accessibilityStatusIcon)
    }

    @Test func pausedStatusIconAnnouncesPermissionDenial() async throws {
        try await runFixture(.accessibilityStatusIcon, fixtureArguments: ["--paused-permission"])
    }

    private func runFixture(_ fixture: LifecycleFixture, fixtureArguments: [String] = []) async throws {
        try await withTempDirectoryAsync { home in
            #if compiler(>=6.1)
            let cache = try #require(LifecycleFixtureScope.cache)
            let runner = try await cache.executable(for: fixture)
            #else
            let runner = try await fixture.compile(in: home)
            #endif
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = home.path
            environment["CFFIXED_USER_HOME"] = home.path
            let status = try await LifecycleFixture.run(
                runner, arguments: [home.path] + fixtureArguments, environment: environment
            )
            #expect(status == 0, "\(fixture.rawValue) fixture failed: \(fixtureArguments)")
        }
    }
}

#if compiler(>=6.1)
private struct LifecycleFixtureScope: SuiteTrait, TestScoping {
    @TaskLocal static var cache: LifecycleFixtureCache?
    var isRecursive: Bool { false }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await withTempDirectoryAsync { directory in
            try await Self.$cache.withValue(LifecycleFixtureCache(directory: directory)) {
                try await function()
            }
        }
    }
}

private actor LifecycleFixtureCache {
    private let directory: URL
    private var builds: [LifecycleFixture: Task<URL, any Error>] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    func executable(for fixture: LifecycleFixture) async throws -> URL {
        if let build = builds[fixture] { return try await build.value }
        let directory = directory.appendingPathComponent(fixture.rawValue, isDirectory: true)
        let build = Task { try await fixture.compile(in: directory) }
        builds[fixture] = build
        return try await build.value
    }
}
#endif

private enum LifecycleFixture: String, Sendable {
    case updateRelaunch = "UpdateRelaunch"
    case screenLock = "ScreenLock"
    case accessibilityStatusIcon = "AccessibilityStatusIcon"

    func compile(in directory: URL) async throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources/DoorayBoard")
        let build = try FixtureProducts.directory()
        let fixture = root.appendingPathComponent("Tests/Fixtures/\(rawValue).swift")
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let runner = directory.appendingPathComponent("fixture")
        // SwiftPM passes the checkout identity, not the manifest's display name.
        let packageName = root.lastPathComponent.lowercased()
            .replacingOccurrences(of: "[^a-z0-9_]", with: "_", options: .regularExpression)
        var arguments = ["swiftc", "-j", "1", "-whole-module-optimization", "-swift-version", "6", "-warnings-as-errors",
                         "-package-name", packageName,
                         "-I", build.path, "-I", build.appendingPathComponent("Modules").path,
                         "-lsqlite3", "-o", runner.path]
        let delegate = sources.appendingPathComponent("AppDelegate.swift")
        if self == .accessibilityStatusIcon {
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
        let status = try await Self.run(URL(fileURLWithPath: "/usr/bin/xcrun"), arguments: arguments)
        try #require(status == 0, "Could not compile \(rawValue) fixture")
        return runner
    }

    private static let processQueue = DispatchQueue(label: "AppLifecycleTests.process", qos: .utility)

    static func run(_ executable: URL, arguments: [String], environment: [String: String]? = nil) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            processQueue.async {
                continuation.resume(with: Result {
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments
                    process.environment = environment
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus
                })
            }
        }
    }
}
