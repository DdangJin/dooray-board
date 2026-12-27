import Darwin
import Foundation

enum UpdateBundleSwap {
    /// Returns the private workspace if publication succeeded but cleanup left it behind.
    static func install(
        at target: URL,
        validateExisting: (URL) throws -> Void,
        prepare: (URL) throws -> Void
    ) throws -> URL? {
        let workspace = target.deletingLastPathComponent()
            .appendingPathComponent(".DoorayBoard.update.\(UUID().uuidString)", isDirectory: true)
        guard mkdir(workspace.path, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let staged = workspace.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        let fm = FileManager.default
        do {
            try prepare(staged)
            try publish(staged, at: target, validateExisting: validateExisting)
        } catch {
            try? fm.removeItem(at: workspace)
            throw error
        }

        // Cleanup may delete only part of the displaced bundle. After publication,
        // report the enclosing workspace without turning success into a failure.
        do {
            try fm.removeItem(at: workspace)
            return nil
        } catch {
            var entry = stat()
            return lstat(workspace.path, &entry) == -1 && errno == ENOENT ? nil : workspace
        }
    }

    static func publish(_ staged: URL, at target: URL, validateExisting: (URL) throws -> Void) throws {
        // build.sh holds this same directory lock through verification and rollback.
        let directory = open(target.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // Inspect the destination after taking the same lock as other publishers.
        // lstat sees even dangling symbolic links, which do not belong to us.
        var entry = stat()
        let flags: UInt32
        if lstat(target.path, &entry) == 0 {
            guard (entry.st_mode & S_IFMT) == S_IFDIR else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTDIR))
            }
            try validateExisting(target)
            // Exchange names without ever making the installed path absent.
            flags = UInt32(RENAME_SWAP)
        } else {
            let failure = errno
            guard failure == ENOENT else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
            }
            // Recover an absent installation without clobbering an arrival.
            flags = UInt32(RENAME_EXCL)
        }

        guard renamex_np(staged.path, target.path, flags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
