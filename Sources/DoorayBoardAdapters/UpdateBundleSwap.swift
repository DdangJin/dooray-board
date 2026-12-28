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

    static func canInstall(in directory: String) -> Bool {
        guard access(directory, W_OK | X_OK) == 0 else { return false }
        // Check that the directory can be opened for publication without taking
        // the lock here; another installer may temporarily hold it.
        let descriptor = openParentDirectory(directory)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    private static func openParentDirectory(_ path: String) -> Int32 {
        open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    }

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
        let target: URL
        let recoveryDirectory: URL?

        var errorDescription: String? {
            let message = "업데이트 중 설치 경로의 항목이 바뀌어 설치를 중단했습니다."
            guard let recoveryDirectory else { return message }
            return "\(message) 설치 위치 \(target.path)와 보관 폴더 \(recoveryDirectory.path)를 모두 확인하세요. 보관된 항목을 복원하려면 설치 위치에 남은 항목을 먼저 다른 곳에 보관하세요."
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
        let directory = Self.openParentDirectory(target.deletingLastPathComponent().path)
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
                throw Conflict(target: target, recoveryDirectory: nil)
            }
            guard Identity(at: target) == update else { throw Conflict(target: target, recoveryDirectory: nil) }
            return update.restartToken
        }
        let existing = try Self.identity(of: originalFD)
        guard Identity(at: target) == existing else { throw Conflict(target: target, recoveryDirectory: nil) }

        try validateExisting(target)
        try validateStaged?()
        guard Identity(at: target) == existing else { throw Conflict(target: target, recoveryDirectory: nil) }
        try rename(staged, target, UInt32(RENAME_SWAP))

        // Rename cannot check the inode atomically. If the exchange raced, keep
        // the displaced item: another exchange could move a new arrival, and
        // withdrawing the live item first would leave no app if interrupted.
        guard Identity(at: staged) == existing, Identity(at: target) == update else {
            throw Conflict(target: target, recoveryDirectory: staged.deletingLastPathComponent())
        }
        return update.restartToken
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
