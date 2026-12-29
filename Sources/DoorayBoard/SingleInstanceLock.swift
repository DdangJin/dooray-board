import Darwin
import Foundation

public enum LockAcquireResult: Equatable, Sendable {
    case acquired
    case alreadyRunning
    case failed(Int32)
}

public final class SingleInstanceLock {
    public static var defaultLockFilePath: String {
        NSHomeDirectory() + "/.io.github.ddangjin.dooray-board.lock"
    }

    private let lockPath: String
    private var lockFD: Int32 = -1

    public init(lockPath: String = SingleInstanceLock.defaultLockFilePath) {
        self.lockPath = lockPath
    }

    deinit {
        release()
    }

    public func acquire() -> LockAcquireResult {
        if lockFD >= 0 {
            return .acquired
        }
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else {
            return .failed(errno)
        }
        defer {
            if lockFD < 0 { close(fd) }
        }

        var opened = stat()
        guard fstat(fd, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
              opened.st_uid == getuid(), opened.st_nlink == 1 else {
            return .failed(EPERM)
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            return err == EWOULDBLOCK || err == EAGAIN ? .alreadyRunning : .failed(err)
        }

        // flock follows the inode. Refuse a path replaced while we were acquiring it.
        var current = stat()
        guard lstat(lockPath, &current) == 0 else { return .failed(errno) }
        guard current.st_dev == opened.st_dev, current.st_ino == opened.st_ino,
              current.st_uid == opened.st_uid, current.st_nlink == 1 else {
            return .failed(EPERM)
        }
        guard fchmod(fd, 0o600) == 0 else { return .failed(errno) }

        lockFD = fd
        return .acquired
    }

    public func release() {
        // Closing releases flock. Do not unlink the shared pathname.
        if lockFD >= 0 {
            close(lockFD)
            lockFD = -1
        }
    }
}
