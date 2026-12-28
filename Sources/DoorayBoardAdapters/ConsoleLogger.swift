import CryptoKit
import Darwin
import DoorayBoardCore
import Foundation
import os

enum ReadSyncReadiness: CaseIterable {
    case server, messengerLog

    var category: StaticString {
        switch self {
        case .server: "read-sync-server"
        case .messengerLog: "read-sync-log"
        }
    }

    static func source(for category: String) -> Self? {
        switch category {
        case Self.server.category.description: .server
        case Self.messengerLog.category.description: .messengerLog
        default: nil
        }
    }

    func record(_ ready: Bool) -> LogEvent {
        LogEvent(category, ready ? "ready" : "unavailable")
    }

    static func messengerLogReady(in file: FileHandle) -> LogEvent? {
        guard let fingerprint = fileFingerprint(file) else { return nil }
        return LogEvent(Self.messengerLog.category, "ready", fields: ["fileFingerprint": .code(fingerprint)])
    }

    fileprivate static func fileFingerprint(_ file: FileHandle) -> String? {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { return nil }
        // Compare the descriptor that supplied the record with the file currently at the log path.
        // Birth time distinguishes inode reuse; appends and permission changes do not change it.
        let identity = "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        var digest = SHA256()
        digest.update(data: Data(identity.utf8))
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public final class ConsoleLogger: @unchecked Sendable, LoggerPort {
    private let queue = DispatchQueue(label: "io.github.ddangjin.dooray-board.logger", qos: .utility)
    private let memory = OperationMemoryMeter()
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSXXX"
        return formatter
    }()
    private var loggers: [String: os.Logger] = [:]
    private var file: FileHandle?
    private var size: UInt64 = 0
    private let maxBytes: UInt64
    private let keepBytes: Int
    private let filePath: String?
    private let launchSuffix: String
    private let retryClock: @Sendable () -> DispatchTime
    private let write: @Sendable (FileHandle, Data) throws -> Void
    private static let retrySeconds = 30
    private static let diagnosticsReadLimit: UInt64 = 512 * 1024
    private var retryAfter: DispatchTime?
    private var pendingLaunch: (String, Date)?
    private var readSyncReadiness: [ReadSyncReadiness: (String, Date)] = [:]
    private var readinessRefreshOffset: UInt64 = 0

    public convenience init(filePath: String? = nil, maxBytes: UInt64 = 5 * 1024 * 1024, keepBytes: Int = 256 * 1024) {
        self.init(filePath: filePath, maxBytes: maxBytes, keepBytes: keepBytes, retryClock: { .now() })
    }

    package convenience init(filePath: String, launchContext: LaunchContext?) {
        self.init(filePath: filePath, launchContext: launchContext, retryClock: { .now() })
    }

    init(filePath: String?, maxBytes: UInt64 = 5 * 1024 * 1024, keepBytes: Int = 256 * 1024,
         launchContext: LaunchContext? = nil, retryClock: @escaping @Sendable () -> DispatchTime,
         write: @escaping @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) {
        self.filePath = filePath
        launchSuffix = launchContext.map { " |run=\($0.launchID)" } ?? ""
        self.retryClock = retryClock
        self.write = write
        self.maxBytes = maxBytes
        self.keepBytes = max(0, keepBytes)
        if let filePath {
            queue.async { self.openFile(filePath) }
        }
    }

    public func setMemoryMonitoring(_ enabled: Bool) {
        if enabled {
            memory.startMonitoring { [weak self] event in self?.log(event) }
        } else {
            memory.stopMonitoring()
        }
    }

    public func beginMemoryMeasurement(_ operation: MemoryOperation) -> (@Sendable () -> Void)? {
        memory.begin(operation) { [weak self] event in self?.log(event) }
    }

    public func log(_ event: LogEvent) {
        log(event, at: Date())
    }

    func log(_ event: LogEvent, at timestamp: Date) {
        queue.async {
            let message = self.publish(event)
            if let deadline = self.retryAfter, let path = self.filePath, self.retryClock() >= deadline {
                self.openFile(path)
            }
            let isLaunch = event.category == "app" && event.name == "started"
            if isLaunch {
                self.pendingLaunch = (message, timestamp)
                self.readSyncReadiness.removeAll()
            }
            let readiness = ReadSyncReadiness.source(for: event.category)
            if let readiness { self.readSyncReadiness[readiness] = (message, timestamp) }
            guard let file = self.file else { return }
            do {
                // Keep the launch boundary across failed writes, not an unbounded event backlog.
                if let (launch, date) = self.pendingLaunch {
                    try self.append(launch, at: date, to: file)
                    self.pendingLaunch = nil
                    self.readinessRefreshOffset = self.size
                }
                if !isLaunch { try self.append(message, at: timestamp, to: file) }
                if self.retryAfter != nil {
                    // Opening can succeed while the disk is still full. Confirm an actual write first.
                    let recovered = LogEvent("logging", "recovered")
                    try self.appendReadSyncReadiness(to: file, excluding: readiness)
                    try self.append(recovered.message, at: Date(), to: file)
                    self.retryAfter = nil
                    self.publish(recovered)
                }
                try self.rotateIfNeeded(file)
                if !self.readSyncReadiness.isEmpty, self.size - self.readinessRefreshOffset >= Self.diagnosticsReadLimit / 2 {
                    try self.appendReadSyncReadiness(to: file, excluding: readiness)
                }
            } catch {
                self.fileFailed("writeFailed", error: error)
            }
        }
    }

    public func flush() { queue.sync {} }

    @discardableResult
    private func publish(_ event: LogEvent) -> String {
        let logger: os.Logger
        if let existing = loggers[event.category] {
            logger = existing
        } else {
            logger = os.Logger(subsystem: AppConstants.bundleID, category: event.category)
            loggers[event.category] = logger
        }
        let type: OSLogType = switch event.level {
        case .debug: .debug
        case .info: .info
        case .warning: .default
        case .error: .error
        }
        let message = event.message
        logger.log(level: type, "\(message, privacy: .public)")
        return message
    }

    private static func handle(_ path: String, writing: Bool) -> FileHandle? {
        let mode = writing ? O_RDWR | O_APPEND | O_CREAT : O_RDONLY
        let fd = open(path, mode | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1,
              !writing || fchmod(fd, 0o600) == 0 else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func fileFailed(_ reason: StaticString, error: Error? = nil) {
        file = nil
        retryAfter = retryClock() + .seconds(Self.retrySeconds)
        publish(LogEvent("logging", reason, level: .error, fields: [
            "code": .number(error.map { ($0 as NSError).code }), "retrySeconds": .number(Self.retrySeconds),
        ]))
    }

    private func openFile(_ path: String) {
        guard let handle = Self.handle(path, writing: true) else {
            fileFailed("openFailed")
            return
        }
        do {
            size = try handle.seekToEnd()
            // A truncated identifier can still parse as a different, valid identifier.
            var end = size
            while end > 0 {
                let count = Int(min(end, 4096))
                end -= UInt64(count)
                try handle.seek(toOffset: end)
                guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
                    throw CocoaError(.fileReadUnknown)
                }
                if let newline = bytes.lastIndex(of: 0x0a) {
                    end += UInt64(newline + 1)
                    break
                }
            }
            if end != size {
                try handle.truncate(atOffset: end)
                size = end
            }
            try rotateIfNeeded(handle)
            file = handle
        } catch {
            fileFailed("setupFailed", error: error)
        }
    }

    private func append(_ message: String, at timestamp: Date, to file: FileHandle) throws {
        let data = Data("[\(formatter.string(from: timestamp))] \(message)\(launchSuffix)\n".utf8)
        try write(file, data)
        size += UInt64(data.count)
    }

    // Keep the same inode for tail -f. Rotation and writes must never run concurrently.
    private func rotateIfNeeded(_ file: FileHandle) throws {
        guard size > maxBytes, size > UInt64(keepBytes) else { return }
        let previous = size
        try file.seek(toOffset: size - UInt64(keepBytes) - 1)
        let tail = try file.readToEnd() ?? Data()
        let first = tail.firstIndex(of: 0x0a).map { $0 + 1 } ?? tail.endIndex
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: tail[first...])
        size = UInt64(tail.endIndex - first)
        let event = LogEvent("logging", "rotated", fields: ["previousBytes": .number(previous), "keptBytes": .number(size)])
        try append(publish(event), at: Date(), to: file)
        try appendReadSyncReadiness(to: file)
    }

    // Refresh only the latest transition for each source with its original timestamp,
    // before new events push it beyond the diagnostic tail.
    private func appendReadSyncReadiness(to file: FileHandle, excluding: ReadSyncReadiness? = nil) throws {
        for source in ReadSyncReadiness.allCases where source != excluding {
            if let (event, timestamp) = readSyncReadiness[source] {
                try append(event, at: timestamp, to: file)
            }
        }
        readinessRefreshOffset = size
    }

    /// Local file metadata: a PID alone can be reused, and wall-clock time can move backwards.
    package struct LaunchContext: Sendable {
        fileprivate let launchID: String

        init(bootSession: UUID, pid: pid_t, startTicks: UInt64) {
            launchID = "\(bootSession.uuidString).\(pid).\(startTicks)"
        }

        private static let bootSession: UUID? = {
            var bytes = [UInt8](repeating: 0, count: 37) // UUID text and its NUL terminator.
            var size = bytes.count
            let result = bytes.withUnsafeMutableBytes { sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0) }
            guard result == 0, size == bytes.count else { return nil }
            return UUID(uuidString: String(decoding: bytes.dropLast(), as: UTF8.self))
        }()

        package static func capture(pid: pid_t) -> Self? {
            guard pid > 0, let bootSession else { return nil }
            var usage = rusage_info_v0()
            let result = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V0, $0) }
            }
            guard result == 0, usage.ri_proc_start_abstime > 0 else { return nil }
            return Self(bootSession: bootSession, pid: pid, startTicks: usage.ri_proc_start_abstime)
        }
    }

    /// The structured records of one run, newest first.
    public struct RunRecords: Sendable {
        fileprivate let records: [(category: Substring, event: Substring, line: Substring)]

        /// The newest record of each category that reports a status.
        public var latestEvents: [String: String] {
            var result: [String: String] = [:]
            for record in records {
                let category = String(record.category)
                guard result[category] == nil else { continue }
                switch category {
                case "watcher" where record.event == "status", "thread-watcher", "thread-socket", "thread-socket-rx", "dooray-log",
                     "read-sync" where record.event.hasPrefix("directory"):
                    result[category] = String(record.line)
                default: break
                }
            }
            return result
        }

        /// Uses this run's readiness for the current server connection and the currently readable messenger log.
        public func readSyncSource(isRunning: Bool, messengerLogPath: String) -> ReadSyncSource {
            guard isRunning else { return .notRunning }
            let serverReady = records.first { $0.category == ReadSyncReadiness.server.category.description }?.event == "ready"
            let messengerLog = records.first { $0.category == ReadSyncReadiness.messengerLog.category.description }
            let messengerLogReady: Bool
            if let messengerLog, messengerLog.event == "ready",
               let file = DoorayLogWatcher.openRegularLog(atPath: messengerLogPath),
               let fingerprint = ReadSyncReadiness.fileFingerprint(file) {
                messengerLogReady = messengerLog.line.split(separator: " ").contains("fileFingerprint=\(fingerprint)")
            } else {
                messengerLogReady = false
            }
            return .resolve(isRunning: true, serverReady: serverReady, messengerLogReady: messengerLogReady)
        }

        /// Counts the records of one event across the given categories by the value of one field.
        public func fieldCounts(category categories: String..., event: String, field: String) -> [String: Int] {
            let prefix = field + "="
            var counts: [String: Int] = [:]
            for record in records where record.event == event && categories.contains(where: { $0 == record.category }) {
                guard let fieldValue = record.line.split(separator: " ").first(where: { $0.hasPrefix(prefix) }) else { continue }
                counts[String(fieldValue.dropFirst(prefix.count)), default: 0] += 1
            }
            return counts
        }
    }

    public static func latestEvents(at path: String, runningPIDs: [Int32]? = nil, launchedAt: Date? = nil) -> [String: String] {
        currentRun(at: path, runningPIDs: runningPIDs, launchedAt: launchedAt).latestEvents
    }

    /// Reads standalone log files, including legacy records with no per-launch metadata.
    public static func currentRun(at path: String, runningPIDs: [Int32]? = nil, launchedAt: Date? = nil) -> RunRecords {
        readRun(at: path, runningPIDs: runningPIDs, launchedAt: launchedAt)
    }

    /// Live status never falls back to timestamps when it cannot prove which process wrote a record.
    package static func currentRun(at path: String, launches: [LaunchContext]) -> RunRecords {
        readRun(at: path, launchTokens: Set(launches.map { $0.launchID[...] }))
    }

    private static func readRun(
        at path: String, launchTokens: Set<Substring>? = nil, runningPIDs: [Int32]? = nil, launchedAt: Date? = nil
    ) -> RunRecords {
        let none = RunRecords(records: [])
        if launchTokens?.isEmpty == true { return none }
        if let runningPIDs, runningPIDs.isEmpty || launchedAt == nil { return none }
        guard let file = handle(path, writing: false), let end = try? file.seekToEnd() else { return none }
        // Read one byte before the budget only to determine whether the first record is complete.
        let limit = diagnosticsReadLimit
        let offset = end > limit ? end - limit - 1 : 0
        guard (try? file.seek(toOffset: offset)) != nil,
              let data = try? file.read(upToCount: Int(end - offset)),
              let newline = data.lastIndex(of: 0x0a) else { return none }
        var first = data.startIndex
        if end > limit {
            guard let boundary = data.firstIndex(of: 0x0a), boundary < newline else { return none }
            first = boundary + 1
        }
        let isAtOrAfterLaunch: ((Substring) -> Bool)? = launchedAt.map { launch in
            // Compare in whole milliseconds: the parsed Date can be a fraction below the encoded millisecond.
            let cutoffMillis = floor(launch.timeIntervalSinceReferenceDate * 1_000)
            let parser = ISO8601DateFormatter()
            parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return { line in
                guard let end = line.firstIndex(of: "]"),
                      let date = parser.date(from: String(line[..<end].dropFirst())) else { return false }
                return (date.timeIntervalSinceReferenceDate * 1_000).rounded() >= cutoffMillis
            }
        }
        let record = #/^(?<line>\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]{12}(?:Z|[+-][0-9]{2}:[0-9]{2})\] \[(?<category>[a-z-]+)\] level=(?:debug|info|warning|error) event=(?<event>[a-zA-Z0-9_-]+)(?: [A-Za-z0-9_-]+=[a-zA-Z0-9_.-]+)*)(?: \|run=(?<launch>[A-F0-9-]{36}\.[1-9][0-9]*\.[1-9][0-9]*))?$/#
        var records: [(category: Substring, event: Substring, line: Substring)] = []
        var matchedLaunch: Substring?
        for line in String(decoding: data[first..<newline], as: UTF8.self).split(separator: "\n").reversed() {
            guard let match = line.wholeMatch(of: record) else { continue }
            if let launchTokens {
                guard let launch = match.launch, matchedLaunch.map({ $0 == launch }) ?? launchTokens.contains(launch) else { continue }
                matchedLaunch = launch
            } else if let launch = match.launch {
                guard runningPIDs == nil else { return none }
                guard matchedLaunch == launch || (matchedLaunch == nil && records.isEmpty) else { break }
                matchedLaunch = launch
            } else if matchedLaunch != nil {
                break
            }
            if match.category == "app", match.event == "started" {
                if let runningPIDs {
                    let fields = line.split(separator: " ")
                    guard runningPIDs.contains(where: { fields.contains("pid=\($0)") }),
                          isAtOrAfterLaunch?(line) == true else { return none }
                }
                return RunRecords(records: records)
            }
            records.append((match.category, match.event, match.line))
        }
        // Only legacy log inspection uses the timestamp cutoff when the marker was lost.
        guard runningPIDs != nil else { return RunRecords(records: records) }
        return RunRecords(records: records.filter { isAtOrAfterLaunch?($0.line) == true })
    }
}
