import AppKit
import Carbon
import DoorayBoardCore
import Foundation
import SQLite3

// MARK: - Read-Only SQLite & In-Memory Cookie Backup Probes

public enum ReadOnlySQLiteProbe {
    public enum OpenProbeResult: Equatable, Sendable {
        case ok
        case permissionDenied(rc: Int32)
        case error(rc: Int32)
    }

    public static func canOpenReadOnly(at path: String) -> OpenProbeResult {
        if access(path, R_OK) != 0 {
            let err = errno
            if err == EACCES || err == EPERM {
                return .permissionDenied(rc: SQLITE_CANTOPEN)
            }
            return .error(rc: err)
        }
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        defer {
            if let db { sqlite3_close(db) }
        }
        if rc == SQLITE_OK {
            return .ok
        }
        if rc == SQLITE_CANTOPEN || rc == SQLITE_PERM || rc == SQLITE_AUTH {
            return .permissionDenied(rc: rc)
        }
        return .error(rc: rc)
    }

    /// Clones a SQLite database strictly in-memory (:memory:) with zero temp files written to disk.
    public static func queryValueInMemoryBackup(
        dbPath: String,
        sql: String,
        bindings: [String]
    ) -> String? {
        var sourceDB: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &sourceDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let sourceDB else {
            if let sourceDB { sqlite3_close(sourceDB) }
            return nil
        }
        defer { sqlite3_close(sourceDB) }

        var memoryDB: OpaquePointer?
        guard sqlite3_open(":memory:", &memoryDB) == SQLITE_OK, let memoryDB else {
            if let memoryDB { sqlite3_close(memoryDB) }
            return nil
        }
        defer { sqlite3_close(memoryDB) }

        guard let backup = sqlite3_backup_init(memoryDB, "main", sourceDB, "main") else {
            return nil
        }
        let stepRC = sqlite3_backup_step(backup, -1)
        let finishRC = sqlite3_backup_finish(backup)
        guard stepRC == SQLITE_DONE, finishRC == SQLITE_OK else {
            return nil
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(memoryDB, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (idx, param) in bindings.enumerated() {
            sqlite3_bind_text(stmt, Int32(idx + 1), param, -1, transient)
        }

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr)
    }
}

// MARK: - Stage 2 Adapter Skeletons (Full implementation in Stage 3 Worker 2)

public final class UserNotedWatcherSkeleton: NotificationWatcherPort {
    public private(set) var currentStatus: WatcherStatus = .initializing
    public var onEvent: ((NotificationFeedEvent) -> Void)?

    public init() {}

    public func start() {}
    public func stop() {}
    public func setDisplaySleeping(_ sleeping: Bool) { _ = sleeping }
    public func setLowPowerMode(_ enabled: Bool) { _ = enabled }
}

public final class DoorayLogWatcherSkeleton: ReadSyncWatcherPort {
    public private(set) var activeChannelId: String?
    public var onEvent: ((ReadSyncEvent) -> Void)?

    public init() {}

    public func start() {}
    public func stop() {}
    public func setDisplaySleeping(_ sleeping: Bool) { _ = sleeping }
    public func setLowPowerMode(_ enabled: Bool) { _ = enabled }
    public func lookupChannelId(forTitle title: String) -> String? {
        _ = title
        return nil
    }
    public func isAlreadyRead(channelId: String?, title: String, deliveredDate: Date) -> Bool {
        _ = (channelId, title, deliveredDate)
        return false
    }
    public func recordSimulatedRead(channelId: String?) { _ = channelId }
}

public final class FocusModeWatcherSkeleton: FocusModeWatcherPort {
    public private(set) var isFocusActive: Bool = false
    public var onFocusStateChanged: ((Bool) -> Void)?

    public init() {}

    public func start() {}
    public func stop() {}
    public func checkNow() {}
}

public struct DoorayDeepLinkResolverSkeleton: DeepLinkResolverPort {
    public var apiHost: String? { nil }

    public init() {}

    public func buildChannelURL(channelId: String?, memberId: String?) -> URL? {
        _ = (channelId, memberId)
        return nil
    }
}

public final class DoorayAttachmentEnricherSkeleton: AttachmentEnricherPort {
    public init() {}

    public func shouldEnrich(_ notification: DoorayNotification) -> Bool {
        notification.priority == .bot
    }

    public func enrich(
        notification: DoorayNotification,
        channelId: String,
        completion: @escaping @Sendable (UUID, NotificationAttachment?) -> Void
    ) {
        _ = channelId
        completion(notification.id, nil)
    }

    public func probeLatestAttachment(channelId: String) -> (summary: String, attachment: NotificationAttachment)? {
        _ = channelId
        return nil
    }

    public func purgeCachesOnMemoryPressure(critical: Bool) {
        _ = critical
    }
}

public final class GlobalHotKeyManagerSkeleton: HotKeyPort {
    public var onAction: ((HotKeyAction) -> Void)?

    public init() {}

    public func registerAll() {}
    public func unregisterAll() {}
}

public struct MacWorkspaceAdapterSkeleton: WorkspacePort {
    public init() {}

    public func isDoorayMessengerRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.doorayBundleID).isEmpty
    }

    public func activateDoorayMessenger() {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: AppConstants.doorayBundleID)
        if let app = running.first {
            app.activate()
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: AppConstants.doorayAppPath))
        }
    }

    public func openURL(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    public func accessibilityMotionInput() -> AccessibilityMotionInput {
        AccessibilityMotionInput(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        )
    }

    public func playHighPrioritySound() {
        NSSound(named: NSSound.Name("Glass"))?.play()
    }
}
