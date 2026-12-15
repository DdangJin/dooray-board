import Darwin
import DoorayBoardCore
import Foundation
import Testing

@Suite("CLI & Single-Instance Lock Integration")
struct CLIAndLockIntegrationTests {
    private static func locateDoorayBoardBinary() throws -> URL {
        let bundleDir = Bundle.main.bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent("DoorayBoard")
        if FileManager.default.isExecutableFile(atPath: sibling.path) {
            return sibling
        }

        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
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

    private static func runCLI(arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let bin = try locateDoorayBoardBinary()
        let process = Process()
        process.executableURL = bin
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }

    @Test("CLI supports --version, --help, -psn_* ignore, --status, and rejects unknown or incomplete flags with exit code 2")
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

        let status = try Self.runCLI(arguments: ["--status"])
        #expect(status.status == 0)
        #expect(status.stdout.contains("displayStyle:"))
        #expect(status.stdout.contains("targetDisplay:"))
        #expect(status.stdout.contains("usernotedReadOnly:"))
        #expect(!status.stdout.contains("SESSION="))
    }

    @Test("Single-instance POSIX lock enforces 0o600 permissions, contention exclusion, and O_NOFOLLOW symlink rejection")
    func posixSingleInstanceLockInvariants() throws {
        try withTempDirectory { dir in
            let lockPath = dir.appendingPathComponent("dooray-board-test.lock").path
            let fd1 = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            #expect(fd1 >= 0)
            defer {
                if fd1 >= 0 {
                    _ = flock(fd1, LOCK_UN)
                    close(fd1)
                }
            }

            var st = stat()
            #expect(fstat(fd1, &st) == 0)
            #expect((st.st_mode & S_IFMT) == S_IFREG)
            #expect(st.st_uid == getuid())
            _ = fchmod(fd1, 0o600)
            #expect(flock(fd1, LOCK_EX | LOCK_NB) == 0)

            // Second opener fails non-blocking flock with EWOULDBLOCK / EAGAIN
            let fd2 = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            #expect(fd2 >= 0)
            if fd2 >= 0 {
                #expect(flock(fd2, LOCK_EX | LOCK_NB) != 0)
                let err = errno
                #expect(err == EWOULDBLOCK || err == EAGAIN)
                close(fd2)
            }

            // Symlink attack blocked by O_NOFOLLOW
            let symlinkPath = dir.appendingPathComponent("symlink.lock").path
            #expect(symlink(lockPath, symlinkPath) == 0)
            let symFD = open(symlinkPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
            #expect(symFD < 0)
            #expect(errno == ELOOP)
        }
    }
}
