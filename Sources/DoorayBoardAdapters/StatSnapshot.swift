import Darwin
import DoorayBoardCore
import Foundation

public struct StatSnapshot: Equatable, Sendable {
    public let exists: Bool
    public let mtimeSec: Int
    public let mtimeNsec: Int
    public let size: Int64
    public let inode: UInt64

    public init(exists: Bool, mtimeSec: Int, mtimeNsec: Int, size: Int64, inode: UInt64) {
        self.exists = exists
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
        self.size = size
        self.inode = inode
    }

    public static func capture(path: String) -> StatSnapshot {
        var st = stat()
        if stat(path, &st) != 0 {
            return StatSnapshot(exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0, inode: 0)
        }
        return from(statBuffer: st)
    }

    public static func capture(fileDescriptor fd: Int32) -> StatSnapshot {
        var st = stat()
        if fstat(fd, &st) != 0 {
            return StatSnapshot(exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0, inode: 0)
        }
        return from(statBuffer: st)
    }

    private static func from(statBuffer st: stat) -> StatSnapshot {
        StatSnapshot(
            exists: true,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            size: st.st_size,
            inode: st.st_ino
        )
    }
}

public enum AppLogRotator {
    public static func rotateIfNeeded(
        path: String = (NSHomeDirectory() as NSString).appendingPathComponent(AppConstants.appLogFileRelativePath),
        maxBytes: UInt64 = 5 * 1024 * 1024,
        keepBytes: Int = 256 * 1024,
        logger: (any LoggerPort)? = nil
    ) {
        let snap = StatSnapshot.capture(path: path)
        guard snap.exists else { return }
        let size = UInt64(max(0, snap.size))
        guard size > maxBytes else { return }

        guard let fh = FileHandle(forUpdatingAtPath: path) else { return }
        defer { try? fh.close() }
        do {
            let clampedKeep = UInt64(max(0, keepBytes))
            let offset = size > clampedKeep ? size - clampedKeep : 0
            try fh.seek(toOffset: offset)
            var tailData = try fh.readToEnd() ?? Data()
            // Advance past the first newline when seeking mid-file so UTF-8 lines stay intact.
            if offset > 0 {
                if let newlineIndex = tailData.firstIndex(of: 0x0A), newlineIndex + 1 < tailData.count {
                    tailData = Data(tailData[(newlineIndex + 1)...])
                } else {
                    tailData = Data()
                }
            }
            try fh.truncate(atOffset: 0)
            try fh.seek(toOffset: 0)
            try fh.write(contentsOf: tailData)
            logger?.log("[app] trimmed app log from \(size) bytes to \(tailData.count) bytes")
        } catch {
            logger?.log("[app] failed to rotate app log: \(error)")
        }
    }
}

/// Shared read-only kqueue directory monitor used by OS watchers.
/// All methods must be invoked on the owning serial `queue`.
final class DirectoryEventMonitor {
    private let path: String
    private let queue: DispatchQueue
    private let onEvent: () -> Void
    private let onOpenFailure: ((Int32) -> Void)?

    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var isActive = false

    var isWatching: Bool { source != nil }

    init(
        path: String,
        queue: DispatchQueue,
        onEvent: @escaping () -> Void,
        onOpenFailure: ((Int32) -> Void)? = nil
    ) {
        self.path = path
        self.queue = queue
        self.onEvent = onEvent
        self.onOpenFailure = onOpenFailure
    }

    func start() {
        isActive = true
        ensureWatching()
    }

    func ensureWatching() {
        guard isActive, source == nil else { return }
        let openedFD = open(path, O_EVTONLY)
        guard openedFD >= 0 else {
            onOpenFailure?(errno)
            return
        }
        fd = openedFD
        let newSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: openedFD,
            eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
            queue: queue
        )
        newSource.setEventHandler { [weak self, weak newSource] in
            guard let self, self.isActive else { return }
            if let newSource {
                let flags = newSource.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.source = nil
                    self.fd = -1
                    newSource.cancel()
                    self.ensureWatching()
                }
            }
            self.onEvent()
        }
        newSource.setCancelHandler {
            close(openedFD)
        }
        source = newSource
        newSource.resume()
    }

    func stop() {
        isActive = false
        if let activeSource = source {
            source = nil
            fd = -1
            activeSource.cancel()
        } else if fd >= 0 {
            close(fd)
            fd = -1
        }
    }
}

/// Shared read-only kqueue file-vnode monitor used by OS watchers to detect in-place writes/extends immediately.
/// All methods must be invoked on the owning serial `queue`.
final class FileEventMonitor {
    private let path: String
    private let queue: DispatchQueue
    private let onEvent: () -> Void

    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var isActive = false

    var isWatching: Bool { source != nil }

    init(
        path: String,
        queue: DispatchQueue,
        onEvent: @escaping () -> Void
    ) {
        self.path = path
        self.queue = queue
        self.onEvent = onEvent
    }

    func start() {
        isActive = true
        ensureWatching()
    }

    func ensureWatching() {
        guard isActive, source == nil else { return }
        let openedFD = open(path, O_EVTONLY)
        guard openedFD >= 0 else { return }
        fd = openedFD
        let newSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: openedFD,
            eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke],
            queue: queue
        )
        newSource.setEventHandler { [weak self, weak newSource] in
            guard let self, self.isActive else { return }
            if let newSource {
                let flags = newSource.data
                if flags.contains(.delete) || flags.contains(.revoke) || flags.contains(.rename) {
                    self.source = nil
                    self.fd = -1
                    newSource.cancel()
                    self.ensureWatching()
                }
            }
            self.onEvent()
        }
        newSource.setCancelHandler {
            close(openedFD)
        }
        source = newSource
        newSource.resume()
    }

    func reset() {
        if let activeSource = source {
            source = nil
            fd = -1
            activeSource.cancel()
        } else if fd >= 0 {
            close(fd)
            fd = -1
        }
        if isActive {
            ensureWatching()
        }
    }

    func stop() {
        isActive = false
        if let activeSource = source {
            source = nil
            fd = -1
            activeSource.cancel()
        } else if fd >= 0 {
            close(fd)
            fd = -1
        }
    }
}
