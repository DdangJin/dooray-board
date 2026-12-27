import Darwin
import Foundation
import Testing
@testable import DoorayBoardAdapters
import DoorayBoardCore

struct UpdateBundleSwapTests {
    private enum CopyFailure: Error { case interrupted }

    @Test func nonwritableApplicationsDirectoryDoesNotOfferInPlaceUpdate() async throws {
        try await withTempDirectoryAsync { home in
            let fm = FileManager.default
            let parent = home.appendingPathComponent("Applications", isDirectory: true)
            let target = parent.appendingPathComponent("DoorayBoard.app", isDirectory: true)
            try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            let updater = GitHubReleaseUpdater(bundlePath: target.path, homeDirectory: home.path)
            try #require(updater.inPlaceInstallRefusal == nil)

            try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
            try #require(access(parent.path, W_OK) == -1 && errno == EACCES)
            do {
                _ = try UpdateBundleSwap(at: target).install(validateExisting: { _ in
                    Issue.record("Unexpected validation of a nonexistent installation")
                }) { _ in
                    Issue.record("Unexpected preparation in a nonwritable directory")
                }
                Issue.record("Expected workspace creation to be denied")
            } catch {
                let error = error as NSError
                #expect(error.domain == NSPOSIXErrorDomain && error.code == Int(EACCES))
            }
            #expect(updater.inPlaceInstallRefusal == .unwritableInstallDirectory)

            let release = AppReleaseInfo(tagName: "v1.99.0", version: "1.99.0",
                                         releasePageURL: URL(string: "https://github.com/example/repo/releases")!)
            let result = await withCheckedContinuation { continuation in
                updater.installUpdate(release: release) { continuation.resume(returning: $0) }
            }
            guard case .failure(let error) = result else {
                Issue.record("Expected install to be refused")
                return
            }
            #expect(error == .unwritableInstallDirectory)
            #expect(error.userMessage.contains("쓰기 권한"))
        }
    }

    @Test(arguments: [false, true])
    func failedCopyAndRetryPreserveEarlierRecoveryCopy(installed: Bool) throws {
        try withTempDirectory { parent in
            let target = parent.appendingPathComponent("DoorayBoard.app")
            let pid = ProcessInfo.processInfo.processIdentifier
            let backup = parent.appendingPathComponent(".DoorayBoard.app.old.\(pid)")
            try writeBundle("recovery", at: backup)
            if installed { try writeBundle("old", at: target) }

            #expect(throws: CopyFailure.interrupted) {
                _ = try UpdateBundleSwap(at: target).install(validateExisting: { _ in }) { staged in
                    try writeBundle("partial", at: staged)
                    throw CopyFailure.interrupted
                }
            }
            #expect(try readBundle(at: backup) == script("recovery"))
            if installed {
                #expect(try readBundle(at: target) == script("old"))
            } else {
                #expect(!FileManager.default.fileExists(atPath: target.path))
            }

            let (_, retained, _) = try UpdateBundleSwap(at: target).install(validateExisting: { _ in }) { staged in
                try writeBundle("new", at: staged)
            }
            #expect(retained == nil)
            #expect(try readBundle(at: target) == script("new"))
            #expect(try readBundle(at: backup) == script("recovery"))
        }
    }

    @Test func updateRefusesToDeleteBundleReplacedAfterValidation() throws {
        try withTempDirectory { parent in
            let target = parent.appendingPathComponent("DoorayBoard.app")
            let replacement = parent.appendingPathComponent("Replacement.app")
            try writeBundle("validated", at: target)
            try writeBundle("unrelated", at: replacement)
            var workspace: URL?
            do {
                _ = try UpdateBundleSwap(at: target).install(validateExisting: { existing in
                    try #require(try readBundle(at: existing) == script("validated"))
                    try exchange(existing, replacement)
                }) { staged in
                    workspace = staged.deletingLastPathComponent()
                    try writeBundle("update", at: staged)
                }
                Issue.record("Expected installation to reject the displaced bundle")
            } catch let conflict as UpdateBundleSwap.Conflict {
                #expect(conflict.recoveryDirectory == nil)
            }
            #expect(try readBundle(at: target) == script("unrelated"))
            #expect(try readBundle(at: replacement) == script("validated"))
            let attemptedWorkspace = try #require(workspace)
            #expect(!FileManager.default.fileExists(atPath: attemptedWorkspace.path))
        }
    }

    enum ArrivalPoint: CaseIterable { case afterExchange, beforeWithdrawal, beforeRestore }

    @Test(arguments: ArrivalPoint.allCases)
    func updateKeepsDisplacedBundleWhenAnotherOccupantAppearsDuringRecovery(arrival: ArrivalPoint) throws {
        try withTempDirectory { parent in
            let target = parent.appendingPathComponent("DoorayBoard.app")
            let replacement = parent.appendingPathComponent("Replacement.app")
            let arrivalBundle = parent.appendingPathComponent("Arrival.app")
            try writeBundle("validated", at: target)
            try writeBundle("displaced", at: replacement)
            try writeBundle("arrival", at: arrivalBundle)
            var staged: URL?
            var withdrawn: URL?
            var conflict: UpdateBundleSwap.Conflict?

            do {
                _ = try UpdateBundleSwap(at: target).install(rename: { from, to, flags in
                    if flags == UInt32(RENAME_SWAP) {
                        try rename(from, to, flags)
                        if arrival == .afterExchange { try exchange(target, arrivalBundle) }
                    } else if from == target {
                        withdrawn = to
                        if arrival == .beforeWithdrawal { try exchange(target, arrivalBundle) }
                        try rename(from, to, flags)
                    } else {
                        if arrival == .beforeRestore { try rename(arrivalBundle, target, UInt32(RENAME_EXCL)) }
                        try rename(from, to, flags)
                    }
                }, validateExisting: { existing in
                    try #require(try readBundle(at: existing) == script("validated"))
                    try exchange(existing, replacement)
                }) { destination in
                    staged = destination
                    try writeBundle("update", at: destination)
                }
            } catch let failure as UpdateBundleSwap.Conflict {
                conflict = failure
            }

            let displaced = try #require(staged)
            let recovery = try #require(conflict?.recoveryDirectory)
            #expect(recovery.path == displaced.deletingLastPathComponent().path)
            #expect(conflict?.localizedDescription.contains(recovery.path) == true)
            #expect(try readBundle(at: target) == script("arrival"))
            #expect(try readBundle(at: displaced) == script("displaced"))
            #expect(try readBundle(at: replacement) == script("validated"))
            if arrival == .beforeRestore {
                let savedUpdate = try #require(withdrawn)
                #expect(try readBundle(at: savedUpdate) == script("update"))
            } else {
                #expect(try readBundle(at: arrivalBundle) == script("update"))
            }
        }
    }

    @Test(arguments: [false, true])
    func reportsOnlyWorkspaceThatRemainsAfterSuccess(protectOldFiles: Bool) throws {
        try withTempDirectory { parent in
            let fm = FileManager.default
            let target = parent.appendingPathComponent("DoorayBoard.app")
            try writeBundle("old", at: target)
            let protectedPath = "Contents/MacOS"
            var workspace: URL?
            defer {
                if protectOldFiles {
                    for bundle in [target, workspace?.appendingPathComponent("DoorayBoard.app")].compactMap({ $0 }) {
                        let directory = bundle.appendingPathComponent(protectedPath)
                        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                    }
                }
            }
            if protectOldFiles {
                let directory = target.appendingPathComponent(protectedPath)
                try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
                try #require(access(directory.path, W_OK) == -1 && errno == EACCES)
            }

            let (_, reported, _) = try UpdateBundleSwap(at: target).install(validateExisting: { _ in }) { staged in
                workspace = staged.deletingLastPathComponent()
                try writeBundle("new", at: staged)
            }
            let attemptedWorkspace = try #require(workspace)
            #expect(try readBundle(at: target) == script("new"))
            #expect(fm.fileExists(atPath: attemptedWorkspace.path) == protectOldFiles)
            #expect(reported?.path == (protectOldFiles ? attemptedWorkspace.path : nil))
            if protectOldFiles {
                let attributes = try fm.attributesOfItem(atPath: attemptedWorkspace.path)
                #expect(attributes[.posixPermissions] as? Int == 0o700)
                #expect(try readBundle(at: attemptedWorkspace.appendingPathComponent("DoorayBoard.app")) == script("old"))
            }
        }
    }

    @Test func processExitAroundExchangeLeavesLaunchableBundle() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        try withTempDirectory { directory in
            let runner = directory.appendingPathComponent("swap-fixture")
            let compile = Process()
            compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compile.arguments = ["swiftc", "-warnings-as-errors", "-swift-version", "6", "-o", runner.path,
                                 root.appendingPathComponent("Sources/DoorayBoardAdapters/UpdateBundleSwap.swift").path,
                                 root.appendingPathComponent("Tests/Fixtures/UpdateBundleSwapFixture.swift").path]
            try compile.run()
            compile.waitUntilExit()
            try #require(compile.terminationStatus == 0)

            for point in ["before", "after"] {
                let parent = directory.appendingPathComponent(point)
                let target = parent.appendingPathComponent("DoorayBoard.app")
                let staged = parent.appendingPathComponent("staged.app")
                try writeBundle("old", at: target)
                try writeBundle("new", at: staged)
                let swap = Process()
                swap.executableURL = runner
                swap.arguments = [parent.path, point]
                try swap.run()
                swap.waitUntilExit()
                try #require(swap.terminationStatus == 75)

                let launch = Process()
                launch.executableURL = executable(in: target)
                let stdout = Pipe()
                launch.standardOutput = stdout
                try launch.run()
                launch.waitUntilExit()
                #expect(launch.terminationStatus == 0)
                let launchedVersion = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                #expect(launchedVersion == (point == "before" ? "old\n" : "new\n"))
                if point == "after" {
                    #expect(try readBundle(at: staged) == script("old"))
                }
            }
        }
    }

    private func exchange(_ first: URL, _ second: URL) throws {
        try rename(first, second, UInt32(RENAME_SWAP))
    }

    private func rename(_ first: URL, _ second: URL, _ flags: UInt32) throws {
        guard renamex_np(first.path, second.path, flags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func executable(in bundle: URL) -> URL {
        bundle.appendingPathComponent("Contents/MacOS/DoorayBoard")
    }

    private func writeBundle(_ version: String, at bundle: URL) throws {
        let file = executable(in: bundle)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try script(version).write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

    private func script(_ version: String) -> String {
        "#!/bin/bash\nprintf '%s\\n' '\(version)'\n"
    }

    private func readBundle(at bundle: URL) throws -> String {
        try String(contentsOf: executable(in: bundle), encoding: .utf8)
    }
}
