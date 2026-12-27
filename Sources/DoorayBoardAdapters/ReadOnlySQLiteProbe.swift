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
        let openRC = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        defer {
            if let db { sqlite3_close(db) }
        }
        // Opening a handle does not verify that SQLite can read the file.
        let rc = openRC == SQLITE_OK
            ? sqlite3_exec(db, "SELECT 1 FROM main.sqlite_master LIMIT 1", nil, nil, nil)
            : openRC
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
        sqlite3_busy_timeout(sourceDB, 500)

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
