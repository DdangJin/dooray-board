import Darwin
import Foundation

enum UpdateBundleSwap {
    typealias Rename = (URL, URL, UInt32) throws -> Void

    struct Conflict: LocalizedError {
        let recoveryDirectory: URL?

        var errorDescription: String? {
            let message = "업데이트 중 설치 경로의 항목이 바뀌어 설치를 중단했습니다."
            guard let recoveryDirectory else { return message }
            return "\(message) 보관한 파일은 \(recoveryDirectory.path) 폴더에서 확인하세요."
        }
    }

    private struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ entry: stat) {
            device = entry.st_dev
            inode = entry.st_ino
        }

        init?(at path: URL) {
            var entry = stat()
            guard lstat(path.path, &entry) == 0 else { return nil }
            self.init(entry)
        }
    }

    /// Returns the private workspace if publication succeeded but cleanup left it behind.
    static func install(
        at target: URL,
        rename: Rename = renameItem,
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
            try publish(staged, at: target, rename: rename, validateExisting: validateExisting)
        } catch let conflict as Conflict where conflict.recoveryDirectory != nil {
            throw conflict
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

    static func publish(
        _ staged: URL,
        at target: URL,
        rename: Rename = renameItem,
        validateExisting: (URL) throws -> Void
    ) throws {
        // build.sh holds this same directory lock through verification and rollback.
        let directory = open(target.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // Keep both inodes alive even if another process removes their names.
        let directoryFlags = O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let stagedFD = open(staged.path, directoryFlags)
        guard stagedFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(stagedFD) }
        let update = try identity(of: stagedFD)

        let existingFD = open(target.path, directoryFlags)
        if existingFD < 0 {
            let failure = errno
            guard failure == ENOENT else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
            }
            // Only an absent destination allows publication without validation.
            try rename(staged, target, UInt32(RENAME_EXCL))
            guard Identity(at: target) == update else { throw Conflict(recoveryDirectory: nil) }
            return
        }
        defer { close(existingFD) }
        let existing = try identity(of: existingFD)

        try validateExisting(target)
        try rename(staged, target, UInt32(RENAME_SWAP))

        let workspace = staged.deletingLastPathComponent()
        guard let displaced = Identity(at: staged), Identity(at: target) == update else {
            throw Conflict(recoveryDirectory: workspace)
        }
        guard displaced == existing else {
            let restored = restoreDisplaced(staged, at: target, update: update, rename: rename)
            throw Conflict(recoveryDirectory: restored ? nil : workspace)
        }
    }

    private static func restoreDisplaced(_ staged: URL, at target: URL, update: Identity, rename: Rename) -> Bool {
        let withdrawn = staged.deletingLastPathComponent()
            .appendingPathComponent(".withdrawn-update.\(UUID().uuidString)", isDirectory: true)
        let exclusive = UInt32(RENAME_EXCL)
        do {
            // A second exchange could silently displace a new arrival. Withdraw
            // to a private name, check what was moved, then restore exclusively.
            try rename(target, withdrawn, exclusive)
            guard Identity(at: withdrawn) == update else {
                try? rename(withdrawn, target, exclusive)
                return false
            }
            try rename(staged, target, exclusive)
            return true
        } catch {
            return false
        }
    }

    private static func identity(of descriptor: Int32) throws -> Identity {
        var entry = stat()
        guard fstat(descriptor, &entry) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return Identity(entry)
    }

    private static func renameItem(_ from: URL, _ to: URL, _ flags: UInt32) throws {
        guard renamex_np(from.path, to.path, flags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
