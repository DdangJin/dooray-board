import Darwin
import Foundation

enum UpdateBundleSwap {
    static func install(at target: URL, prepare: (URL) throws -> Void) throws {
        let workspace = target.deletingLastPathComponent()
            .appendingPathComponent(".DoorayBoard.update.\(UUID().uuidString)", isDirectory: true)
        guard mkdir(workspace.path, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // Only this attempt's workspace is ours to delete. It holds the displaced
        // bundle after exchange, and cannot collide with an earlier recovery copy.
        defer { try? FileManager.default.removeItem(at: workspace) }

        let staged = workspace.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        try prepare(staged)
        try publish(staged, at: target)
    }

    static func publish(_ staged: URL, at target: URL) throws {
        // build.sh holds this same directory lock through verification and rollback.
        let directory = open(target.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // If a target exists, publish both names in one syscall. Never move the
        // installed app out of the way first, even if the volume cannot exchange.
        guard renamex_np(staged.path, target.path, UInt32(RENAME_SWAP)) != 0 else { return }
        let failure = errno
        guard failure == ENOENT else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
        }

        // Recover a missing installation without clobbering a concurrent arrival.
        guard renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
