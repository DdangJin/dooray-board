import Foundation
import Testing

struct AppLifecycleTests {
    @Test func staleLaunchAgentPlistDoesNotSuppressRelaunch() throws {
        try runFixture("UpdateRelaunch")
    }

    @Test func screenLockDismissesQuickControl() throws {
        try runFixture("ScreenLock")
    }

    private func runFixture(_ name: String) throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources/DoorayBoard")
        let build = root.appendingPathComponent(".build/debug")
        let fixture = root.appendingPathComponent("Tests/Fixtures/\(name).swift")
        let fm = FileManager.default
        try withTempDirectory { directory in
            let runner = directory.appendingPathComponent("fixture")
            var arguments = ["swiftc", "-swift-version", "6", "-warnings-as-errors",
                             "-I", build.path, "-I", build.appendingPathComponent("Modules").path,
                             "-lsqlite3", "-o", runner.path, fixture.path]
            for file in ["AppDelegate.swift", "AppDelegate+Actions.swift", "AppDelegate+Menu.swift", "BannerVoiceOverNavigation.swift"] {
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
            process.arguments = [directory.path]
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
