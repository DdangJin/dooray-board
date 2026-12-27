import Darwin
import Foundation

public enum LockAcquireResult: Equatable, Sendable {
    case acquired
    case alreadyRunning
    case failed(Int32)
}

public final class SingleInstanceLock {
    public static var defaultLockFilePath: String {
        "/tmp/dooray-board-\(getuid()).lock"
    }

    private let lockPath: String
    private let persistentLockPath: String?
    private var lockFD: Int32 = -1
    private var persistentLockFD: Int32 = -1

    public convenience init(lockPath: String = SingleInstanceLock.defaultLockFilePath) {
        self.init(
            lockPath: lockPath,
            persistentLockPath: lockPath == Self.defaultLockFilePath
                ? NSHomeDirectory() + "/.io.github.ddangjin.dooray-board.lock"
                : nil
        )
    }

    init(lockPath: String, persistentLockPath: String?) {
        self.lockPath = lockPath
        self.persistentLockPath = persistentLockPath
    }

    deinit {
        release()
    }

    public func acquire() -> LockAcquireResult {
        if lockFD >= 0 {
            return .acquired
        }
        // flock follows the inode, not the pathname. Take the lock outside
        // /tmp first so contenders cannot proceed after temporary-file cleanup.
        if let persistentLockPath {
            let result = Self.acquireFile(at: persistentLockPath, into: &persistentLockFD)
            guard result == .acquired else { return result }
        }

        let result = Self.acquireFile(at: lockPath, into: &lockFD)
        if result != .acquired { release() }
        return result
    }

    private static func acquireFile(at path: String, into lockFD: inout Int32) -> LockAcquireResult {
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            return .failed(errno)
        }
        var st = stat()
        if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_uid != getuid() || st.st_nlink != 1 {
            close(fd)
            return .failed(EPERM)
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return .alreadyRunning
            }
            return .failed(err)
        }
        _ = fchmod(fd, 0o600)
        lockFD = fd
        return .acquired
    }

    public func release() {
        // Closing releases flock; neither pathname is removed on shutdown.
        if lockFD >= 0 {
            close(lockFD)
            lockFD = -1
        }
        if persistentLockFD >= 0 {
            close(persistentLockFD)
            persistentLockFD = -1
        }
    }
}
