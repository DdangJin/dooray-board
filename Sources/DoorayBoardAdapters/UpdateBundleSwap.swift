import CryptoKit
import Darwin
import Foundation

public enum UpdateExecutableEvidence {
    public static func token(at executable: URL) -> String? {
        let path = executable.path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var initial = stat()
        guard fstat(fd, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG else { return nil }

        var digest = SHA256()
        var remaining = initial.st_size
        while remaining > 0 {
            guard let bytes = try? handle.read(upToCount: Int(min(remaining, 65_536))), !bytes.isEmpty else {
                return nil
            }
            digest.update(data: bytes)
            remaining -= Int64(bytes.count)
        }

        // Match the identity fields read by stat in the detached helper. Check
        // the opened file and the current pathname before accepting its bytes.
        var current = stat()
        guard lstat(path, &current) == 0, current.st_mode & S_IFMT == S_IFREG,
              current.st_dev == initial.st_dev, current.st_ino == initial.st_ino,
              current.st_birthtimespec.tv_sec == initial.st_birthtimespec.tv_sec,
              current.st_size == initial.st_size,
              current.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec,
              current.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec,
              access(path, X_OK) == 0 else { return nil }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        return "\(initial.st_dev):\(initial.st_ino):\(initial.st_birthtimespec.tv_sec):\(hash)"
    }
}

final class UpdateBundleSwap {
    typealias Rename = (URL, URL, UInt32) throws -> Void

    // Event-only descriptors can become invalid when another writer removes the directory.
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private let target: URL
    private let originalFD: Int32

    init(at target: URL) throws {
        self.target = target
        // Pin the original inode across download and staging, so deleting it
        // cannot let a replacement inherit the same device and inode numbers.
        let descriptor = open(target.path, Self.directoryFlags)
        if descriptor < 0 {
            let failure = errno
            guard failure == ENOENT else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure))
            }
        }
        originalFD = descriptor
    }

    deinit {
        if originalFD >= 0 { close(originalFD) }
    }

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
        let birthSecond: Int

        init(_ entry: stat) {
            device = entry.st_dev
            inode = entry.st_ino
            birthSecond = entry.st_birthtimespec.tv_sec
        }

        // Match /usr/bin/stat -f '%d:%i:%B' in the detached restart helper.
        var restartToken: String { "\(device):\(inode):\(birthSecond)" }

        init?(at path: URL) {
            var entry = stat()
            guard lstat(path.path, &entry) == 0 else { return nil }
            self.init(entry)
        }
    }

    /// Preparation failed, but a subprocess may still be using the workspace.
    struct UnfinishedPreparation: Error {
        let cause: any Error
    }

    /// Returns the published identity, the workspace if retained, and the preparation result.
    func install<Prepared>(
        rename: Rename = renameItem,
        validateStaged: ((URL, Prepared) throws -> Void)? = nil,
        validateExisting: (URL) throws -> Void,
        prepare: (URL) throws -> Prepared
    ) throws -> (identity: String, retainedWorkspace: URL?, prepared: Prepared) {
        let workspace = target.deletingLastPathComponent()
            .appendingPathComponent(".DoorayBoard.update.\(UUID().uuidString)", isDirectory: true)
        guard mkdir(workspace.path, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let staged = workspace.appendingPathComponent(target.lastPathComponent, isDirectory: true)
        let fm = FileManager.default
        let identity: String
        let prepared: Prepared
        do {
            prepared = try prepare(staged)
            identity = try publish(staged, rename: rename, validateStaged: { try validateStaged?(staged, prepared) },
                                   validateExisting: validateExisting)
        } catch let failure as UnfinishedPreparation {
            throw failure.cause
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
            return (identity, nil, prepared)
        } catch {
            var entry = stat()
            return (identity, lstat(workspace.path, &entry) == -1 && errno == ENOENT ? nil : workspace, prepared)
        }
    }

    @discardableResult
    func publish(
        _ staged: URL,
        rename: Rename = renameItem,
        validateStaged: (() throws -> Void)? = nil,
        validateExisting: (URL) throws -> Void
    ) throws -> String {
        // build.sh holds this same directory lock through verification and rollback.
        let directory = open(target.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(directory) }
        guard flock(directory, LOCK_EX) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        let stagedFD = open(staged.path, Self.directoryFlags)
        guard stagedFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(stagedFD) }
        let update = try Self.identity(of: stagedFD)

        if originalFD < 0 {
            // A destination absent at the start may only be filled if it is
            // still empty; the exclusive rename checks that atomically.
            try validateStaged?()
            do {
                try rename(staged, target, UInt32(RENAME_EXCL))
            } catch let failure as NSError where failure.domain == NSPOSIXErrorDomain && failure.code == Int(EEXIST) {
                throw Conflict(recoveryDirectory: nil)
            }
            guard Identity(at: target) == update else { throw Conflict(recoveryDirectory: nil) }
            return update.restartToken
        }
        let existing = try Self.identity(of: originalFD)
        guard Identity(at: target) == existing else { throw Conflict(recoveryDirectory: nil) }

        try validateExisting(target)
        try validateStaged?()
        try rename(staged, target, UInt32(RENAME_SWAP))

        let workspace = staged.deletingLastPathComponent()
        guard let displaced = Identity(at: staged), Identity(at: target) == update else {
            throw Conflict(recoveryDirectory: workspace)
        }
        guard displaced == existing else {
            let restored = Self.restoreDisplaced(staged, at: target, update: update, rename: rename)
            throw Conflict(recoveryDirectory: restored ? nil : workspace)
        }
        return update.restartToken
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
