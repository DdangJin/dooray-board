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
        var st = stat()
        if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_uid != getuid() {
            close(fd)
            return .failed(EPERM)
        }
        _ = fchmod(fd, 0o600)
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return .alreadyRunning
            }
            return .failed(err)
        }
        lockFD = fd
        let pidStr = "\(getpid())\n"
        ftruncate(fd, 0)
        _ = pidStr.withCString { write(fd, $0, strlen($0)) }
        return .acquired
    }

    public func release() {
        guard lockFD >= 0 else { return }
        _ = flock(lockFD, LOCK_UN)
        close(lockFD)
        lockFD = -1
    }
}
